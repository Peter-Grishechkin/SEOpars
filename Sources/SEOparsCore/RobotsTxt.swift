import Foundation

/// Сопоставление шаблонов robots.txt: `*` — любая последовательность, `$` в конце — конец адреса.
enum RobotsPattern {
    static func matches(pattern: String, path: String) -> Bool {
        var p = Array(normalize(pattern).utf8)
        let text = Array(path.utf8)
        var anchored = false
        if p.last == UInt8(ascii: "$") {
            anchored = true
            p.removeLast()
        }
        let parts = p.split(separator: UInt8(ascii: "*"), omittingEmptySubsequences: false).map(Array.init)
        guard let first = parts.first, text.starts(with: first) else { return false }
        var idx = first.count
        if parts.count == 1 { return anchored ? text.count == idx : true }
        for part in parts[1..<(parts.count - 1)] where !part.isEmpty {
            guard let found = find(part, in: text, from: idx) else { return false }
            idx = found + part.count
        }
        let last = parts[parts.count - 1]
        if anchored {
            return text.count - idx >= last.count && text.suffix(last.count).elementsEqual(last)
        }
        return last.isEmpty || find(last, in: text, from: idx) != nil
    }

    private static func find(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        guard needle.count <= hay.count - from else { return nil }
        var i = from
        while i + needle.count <= hay.count {
            if hay[i] == needle[0], hay[i..<(i + needle.count)].elementsEqual(needle) { return i }
            i += 1
        }
        return nil
    }

    /// Кириллицу в шаблоне кодируем так же, как в нормализованных URL.
    static func normalize(_ pattern: String) -> String {
        var out = ""
        for scalar in pattern.unicodeScalars {
            if scalar.isASCII, scalar != " " {
                out.unicodeScalars.append(scalar)
            } else {
                for b in String(scalar).utf8 { out += String(format: "%%%02X", b) }
            }
        }
        return URLNormalizer.normalizePercentEncoding(out)
    }
}

/// Разбор robots.txt: группы по User-agent, Allow/Disallow, Crawl-delay, Sitemap, Clean-param.
struct RobotsTxt: Sendable, Equatable {
    struct Rule: Sendable, Equatable {
        var allow: Bool
        var pattern: String
        /// Строка, как в robots.txt: `Disallow: /blocked/`.
        var line: String { (allow ? "Allow: " : "Disallow: ") + pattern }
    }

    struct Group: Sendable, Equatable {
        var agents: [String] = []
        var rules: [Rule] = []
        var crawlDelay: Double?
    }

    var groups: [Group] = []
    var sitemaps: [String] = []
    var cleanParams: [CleanParamRule] = []
    var raw: String = ""

    /// Больше этого числа секунд Crawl-delay не ждём (P-747-31). Час – заведомо больше любого осмысленного значения: занизить предел
    /// значило бы обходить сайт чаще, чем он просит. Нужен он, чтобы чужое число поместилось в `Int` и `Duration`.
    static let maxCrawlDelay: Double = 3600

    init() {}

    init(text: String) {
        raw = text
        var current: Group?
        var lastWasAgent = false
        func closeGroup() {
            if let g = current { groups.append(g) }
            current = nil
        }
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine
            if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]) }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "user-agent":
                if !lastWasAgent { closeGroup(); current = Group() }
                current?.agents.append(value.lowercased())
                lastWasAgent = true
                continue
            case "allow", "disallow":
                if current != nil, !value.isEmpty {
                    current?.rules.append(Rule(allow: key == "allow", pattern: value))
                }
            case "crawl-delay":
                // `Double` понимает и «inf» с «nan».
                if let v = Double(value.replacingOccurrences(of: ",", with: ".")), v.isFinite, v >= 0 {
                    current?.crawlDelay = min(v, Self.maxCrawlDelay)
                }
            case "sitemap":
                if !value.isEmpty { sitemaps.append(value) }
            case "clean-param":
                let parts = value.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if let paramsPart = parts.first {
                    let params = paramsPart.split(separator: "&").map { String($0) }
                    let prefix = parts.count > 1 ? String(parts[1]) : ""
                    cleanParams.append(CleanParamRule(params: params, pathPrefix: prefix))
                }
            default:
                break
            }
            lastWasAgent = false
        }
        closeGroup()
    }

    /// Самая точная группа для робота: самое длинное имя агента, которое является началом токена.
    /// Если подходящей нет — группа `*`. Одноимённые группы объединяются.
    func group(for token: String) -> Group? {
        let token = token.lowercased()
        var bestAgent: String?
        for g in groups {
            for agent in g.agents where agent != "*" && token.hasPrefix(agent) {
                if bestAgent == nil || agent.count > bestAgent!.count { bestAgent = agent }
            }
        }
        let chosen = bestAgent ?? "*"
        let matching = groups.filter { $0.agents.contains(chosen) }
        guard !matching.isEmpty else { return nil }
        var merged = Group(agents: [chosen])
        for g in matching {
            merged.rules += g.rules
            if let d = g.crawlDelay { merged.crawlDelay = max(merged.crawlDelay ?? 0, d) }
        }
        return merged
    }

    /// Разрешён ли путь (путь + `?запрос`, в нормализованном виде). Побеждает самое длинное правило,
    /// при равенстве — Allow.
    func isAllowed(_ pathAndQuery: String, token: String) -> Bool {
        if pathAndQuery == "/robots.txt" { return true }
        return decisiveRule(pathAndQuery, token: token)?.rule.allow ?? true
    }

    /// Правило, которое решает, разрешён ли путь, и User-agent его группы. `nil` — ни одно правило не подошло.
    /// Длина – в октетах закодированного правила (RFC 9309, 2.2.2): буква кириллицы – шесть, как в адресе. Как считает Яндекс, не проверено.
    func decisiveRule(_ pathAndQuery: String, token: String) -> (rule: Rule, agent: String)? {
        guard let g = group(for: token) else { return nil }
        var best: Rule?, bestLen = -1
        for rule in g.rules where RobotsPattern.matches(pattern: rule.pattern, path: pathAndQuery) {
            let len = RobotsPattern.normalize(rule.pattern).utf8.count
            if len > bestLen || (len == bestLen && rule.allow) { (best, bestLen) = (rule, len) }
        }
        return best.map { ($0, g.agents.first ?? "*") }
    }

    /// Правило, запретившее адрес, с группой: «Disallow: /blocked/ (User-agent: *)». nil – адрес не запрещён.
    func blockingRule(for url: String, token: String) -> String? {
        let path = Self.pathAndQuery(of: url)
        guard !isAllowed(path, token: token), let (rule, agent) = decisiveRule(path, token: token) else { return nil }
        return "\(rule.line) (User-agent: \(agent))"
    }

    func crawlDelay(token: String) -> Double? { group(for: token)?.crawlDelay }

    /// Путь и запрос из нормализованного URL.
    static func pathAndQuery(of url: String) -> String {
        guard let r = url.range(of: "://") else { return "/" }
        let rest = url[r.upperBound...]
        guard let slash = rest.firstIndex(where: { $0 == "/" || $0 == "?" }) else { return "/" }
        let tail = String(rest[slash...])
        return tail.hasPrefix("?") ? "/" + tail : tail
    }
}

/// robots.txt, который не загрузился, когда других правил у обхода не было (P-747-32): страницы хоста обойдены без него. Лежит в `meta` файла обхода,
/// по схеме и хосту, даже пустым: значит, сбоев не было. Нет его – обход сделан в 0.15 или старше. Пишется и в режиме «Игнорировать»: запреты там
/// не действуют, но Clean-param и адреса sitemap неизвестны.
struct RobotsFailure: Codable, Sendable, Equatable {
    /// «код 503», «Тайм-аут».
    var reason: String
    /// Загрузился после «Продолжить»: без правил обойдена только часть страниц.
    var isResolved = false

    /// «robots.txt не загрузился (код 503)», стартовый сайт – первым. nil – сбоев не было.
    static func note(_ failures: [String: RobotsFailure], start: String?) -> String? {
        if failures.isEmpty { return nil }
        let sorted = failures.sorted { ($0.key == start ? 0 : 1, $0.key) < ($1.key == start ? 0 : 1, $1.key) }
        return sorted.prefix(3).map { origin, failure in
            "robots.txt" + (origin == start ? "" : " на \(URLNormalizer.display(origin))") + (failure.isResolved ? " сначала" : "") + " не загрузился (\(failure.reason))"
        }.joined(separator: "; ") + (sorted.count > 3 ? "; ещё сайтов: \(sorted.count - 3)" : "")
    }
}

extension RobotsMode {
    /// Что стало с запретами robots.txt в обходе – для ТЗ и сравнения: «соблюдались».
    func report(_ failures: [String: RobotsFailure] = [:], start: String? = nil) -> String {
        guard self != .ignore, let note = RobotsFailure.note(failures, start: start) else {
            return switch self {
            case .respect: "соблюдались"
            case .ignore: "не соблюдались"
            case .warn: "не соблюдались, закрытые страницы помечены"
            }
        }
        let never = start.flatMap { failures[$0] }?.isResolved == false
        let result = self == .warn ? "не соблюдались, закрытые страницы " + (never ? "не помечены" : "помечены не все") : never ? "не соблюдались" : "соблюдались не везде"
        return "\(result): \(note)"
    }
}
