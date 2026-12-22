import Foundation

// MARK: - Анкоры и ссылки на http (общие для P-18, № 107 и № 111)

/// Анкоры, которые ничего не говорят о цели ссылки. Один список на всё приложение: отчёт по весам (P-18),
/// проверка неинформативных анкоров (№ 107). Второй список не заводить.
public enum AnchorText {
    /// Список по умолчанию для `Thresholds.nonDescriptiveAnchors`: там он меняется в настройках (№ 107).
    /// shortcut: русские фразы – предположение, на реальном сайте не выверены (SCREAMING-FROG-REVIEW-2026-11-09.md),
    /// английские – по образцу Screaming Frog. Переделать после прогона на реальном сайте.
    public static let nonDescriptive = [
        "здесь", "тут", "подробнее", "читать далее", "читать дальше", "читать полностью", "узнать больше",
        "узнать подробнее", "далее", "дальше", "еще", "перейти", "ссылка", "по ссылке", "нажмите здесь",
        "кликните здесь", "жми",
        "click here", "click", "here", "more", "read more", "learn more", "continue", "continue reading",
        "go", "this", "link", "this link",
    ]

    static let edge = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)

    /// Для сравнения: нижний регистр, «ё» как «е», пробелы схлопнуты, по краям без знаков и стрелок («Подробнее →»).
    public static func normalized(_ anchor: String) -> String {
        let words = anchor.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.trimmingCharacters(in: edge)
    }

    /// Фразы из настроек в том же виде, что и анкоры: «Ещё…» в списке совпадёт с «еще» на странице.
    static func phrases(_ list: [String]) -> Set<String> { Set(list.map(normalized)).subtracting([""]) }
}

extension CrawlAnalyzer {
    /// Внутренняя ссылка на `http://` при обходе `https://`-сайта (№ 111, п. 2.7). Одно правило для отчёта
    /// по весам (P-18) и проверки `insecureLinks`. Оба адреса – из обхода, после нормализации: схема в нижнем регистре.
    public static func isInsecureLink(target: String, site: String) -> Bool {
        LinkChecks.Address(target).isInsecure(from: LinkChecks.Address(site))
    }
}

// MARK: - Отчёт по весам для списка URL (P-18)

/// Строка отчёта: адрес из списка и всё о его весе и входящих ссылках.
public struct WeightReportRow: Sendable {
    /// Адрес как в файле.
    public var input: String
    /// Адрес в обходе, пусто – не найден.
    public var url = ""
    public var note = ""
    public var status = ""
    public var weight: Double?
    public var rank: Int?
    public var depth: Int?
    public var inlinks: Int?
    public var uniqueInlinks: Int?
    public var contentDonors: Int?
    public var viaRedirect: Int?
    public var toHTTP: Int?
    public var emptyAnchors: Int?
    public var nonDescriptiveAnchors: Int?
    /// Главные доноры и их вклад в вес.
    public var topDonors: [(url: String, weight: Double)] = []
    public var anchors = ""
}

public enum WeightReport {
    public static let topDonorCount = 5
    public static let topAnchorCount = 10

    /// Адреса из файла: по одному в строке, пустые строки и строки с «#» в начале пропускаются.
    public static func readList(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    /// Строки отчёта в порядке списка. Входящие считаются по внутренним ссылкам `<a>` (текстовым и картинкам)
    /// с других страниц; анкоры, «через редирект» и «на http» – и по ссылкам, которые доходят до страницы через редирект.
    public static func build(_ list: [String], data: CrawlData, analysis a: CrawlAnalysis) -> [WeightReportRow] {
        var idOfURL: [String: Int32] = [:]
        idOfURL.reserveCapacity(data.urls.count)
        for (i, u) in data.urls.enumerated() where !u.isEmpty { idOfURL[u] = Int32(i) }
        let normalizer = URLNormalizer(ignoredParams: data.config.ignoredParams)
        // Адрес без схемы дополняется схемой сайта: «site.ru/a» на http-сайте – http://site.ru/a.
        let site = data.startId.map { data.url($0) } ?? data.config.startURL
        let scheme = site.lowercased().hasPrefix("http://") ? "http://" : "https://"
        func lookup(_ s: String) -> Int32? {
            if let id = idOfURL[s] { return id }
            let lower = s.lowercased()
            let full = lower.hasPrefix("http://") || lower.hasPrefix("https://") ? s : scheme + s
            return normalizer.normalize(full).flatMap { idOfURL[$0] }
        }
        let ids = list.map(lookup)
        let wanted = Set(ids.compactMap { $0 })
        let stats = inbound(wanted, data: data, analysis: a)
        let total = a.pageRank?.graph.nodeCount

        return zip(list, ids).map { input, id in
            var r = WeightReportRow(input: input)
            guard let id else {
                r.note = "нет в обходе"
                return r
            }
            r.url = URLNormalizer.display(data.url(id))
            guard let p = data.page(id) else {
                r.note = "не загружалась"
                return r
            }
            switch p.state {
            case .blockedByRobots: r.status = "robots.txt"
            case .failed: r.status = "ошибка"
            case .fetched: r.status = String(p.statusCode)
            }
            if p.isRedirect {
                let final = a.redirects[id].map { URLNormalizer.display($0.finalURL) } ?? p.redirectURL.map(URLNormalizer.display) ?? ""
                r.note = "редирект на \(final): вес у конечной страницы"
            } else if a.pageRank == nil {
                r.note = "режим списка URL: вес не считается"
            }
            let m = a.metrics[id]
            r.weight = m?.weight
            r.rank = m?.weightRank
            if r.rank != nil, let total { r.note = r.note.isEmpty ? "из \(total) страниц с весом" : r.note }
            r.depth = m?.depth
            r.inlinks = m?.inlinks
            r.uniqueInlinks = m?.uniqueInlinks
            let s = stats[id] ?? Inbound()
            r.contentDonors = s.contentDonors.count
            r.viaRedirect = s.viaRedirect
            r.toHTTP = s.toHTTP
            r.emptyAnchors = s.empty
            r.nonDescriptiveAnchors = s.nonDescriptive
            r.anchors = anchorList(s.anchors)
            r.topDonors = topDonors(id, data: data, analysis: a)
            return r
        }
    }

    struct Inbound {
        var contentDonors: Set<Int32> = []
        var viaRedirect = 0
        var toHTTP = 0
        var empty = 0
        var nonDescriptive = 0
        /// Анкор после `AnchorText.normalized` → (как написан в первый раз, сколько раз).
        var anchors: [String: (text: String, count: Int)] = [:]
    }

    /// Один проход по ссылкам: для каждой нужной страницы – ссылки на неё и на редиректы, которые к ней ведут.
    static func inbound(_ wanted: Set<Int32>, data: CrawlData, analysis a: CrawlAnalysis) -> [Int32: Inbound] {
        var out: [Int32: Inbound] = [:]
        guard !wanted.isEmpty else { return out }
        let site = data.startId.map { data.url($0) } ?? data.config.startURL
        let phrases = AnchorText.phrases(data.config.thresholds.nonDescriptiveAnchors)
        func add(_ l: LinkRecord, to target: Int32, via: Bool) {
            guard l.source != target else { return }
            var s = out[target] ?? Inbound()
            if via { s.viaRedirect += 1 } else if l.zone == .content { s.contentDonors.insert(l.source) }
            if CrawlAnalyzer.isInsecureLink(target: data.url(l.target), site: site) { s.toHTTP += 1 }
            let key = AnchorText.normalized(l.anchor)
            if key.isEmpty { s.empty += 1 } else if phrases.contains(key) { s.nonDescriptive += 1 }
            let shown = l.anchor.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            s.anchors[key, default: (shown, 0)].count += 1
            out[target] = s
        }
        for l in data.links where (l.kind == .anchor || l.kind == .image) && !l.external {
            // Ссылка на редирект идёт в обе строки, если в списке и редирект, и его конечная страница.
            if wanted.contains(l.target) { add(l, to: l.target, via: false) }
            if data.page(l.target)?.isRedirect == true, let f = a.redirects[l.target]?.finalId, f != l.target, wanted.contains(f) {
                add(l, to: f, via: true)
            }
        }
        return out
    }

    /// «текст» ×N по убыванию числа, пустой анкор – «(пусто)»; после первых `topAnchorCount` – сколько ещё вариантов.
    static func anchorList(_ anchors: [String: (text: String, count: Int)]) -> String {
        let sorted = anchors.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.text < $1.text }
        var parts = sorted.prefix(topAnchorCount).map { ($0.text.isEmpty ? "(пусто)" : "«\($0.text)»") + " ×\($0.count)" }
        if sorted.count > topAnchorCount { parts.append("ещё \(sorted.count - topAnchorCount) вариантов") }
        return parts.joined(separator: " | ")
    }

    /// Доноры по вкладу в вес страницы: d × вес донора / число его уникальных целей, × 0,9 за каждый шаг
    /// редиректа. В тех же единицах, что «Вес».
    static func topDonors(_ id: Int32, data: CrawlData, analysis a: CrawlAnalysis) -> [(url: String, weight: Double)] {
        guard let pr = a.pageRank, let node = pr.graph.node(ofPage: id) else { return [] }
        let g = pr.graph
        let donors = (Int(g.inStart[node])..<Int(g.inStart[node + 1])).map { k -> (Int, Double) in
            let s = Int(g.from[k])
            return (s, PageRank.damping * pr.weight[s] / Double(g.outDegree[s]) * g.factor(k))
        }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : g.pages[$0.0] < g.pages[$1.0] }
        return donors.prefix(topDonorCount).map { (URLNormalizer.display(data.url(g.pages[$0.0])), $0.1) }
    }

    static func columns(scale: WeightScale, graphPages: Int) -> [CSVColumn<WeightReportRow>] {
        @Sendable func n(_ v: Int?) -> String { v.map(String.init) ?? "" }
        return [
            .init("URL из списка") { $0.input },
            .init("URL в обходе") { $0.url },
            .init("Примечание") { $0.note },
            .init("Код") { $0.status },
            .init(scale.columnTitle, byDelimiter: { r, d in r.weight.map { d.decimal(scale.format($0, pages: graphPages)) } ?? "" }),
            .init("Место среди всех страниц") { n($0.rank) },
            .init("Глубина") { n($0.depth) },
            .init("Входящие ссылки") { n($0.inlinks) },
            .init("Страниц-доноров") { n($0.uniqueInlinks) },
            .init("Доноров из контента") { n($0.contentDonors) },
            .init("Входящие через редирект") { n($0.viaRedirect) },
            .init("Входящие на http://") { n($0.toHTTP) },
            .init("Пустых анкоров") { n($0.emptyAnchors) },
            .init("Неинформативных анкоров") { n($0.nonDescriptiveAnchors) },
            .init("Топ-доноры (вклад в вес)", byDelimiter: { row, d in
                row.topDonors.map { "\($0.url) (\(d.decimal(scale.format($0.weight, pages: graphPages))))" }.joined(separator: " | ")
            }),
            .init("Анкоры") { $0.anchors },
        ]
    }

    /// Файл со списком → CSV. Возвращает число строк и сколько адресов не нашлось.
    @discardableResult
    public static func write(list: [String], data: CrawlData, analysis: CrawlAnalysis,
                             delimiter: CSVDelimiter = .semicolon, scale: WeightScale = .average, to url: URL) throws -> (rows: Int, notFound: Int) {
        let rows = build(list, data: data, analysis: analysis)
        try CSVWriter.write(rows, columns: columns(scale: scale, graphPages: analysis.pageRank?.graph.nodeCount ?? 0), delimiter: delimiter, to: url)
        return (rows.count, rows.filter { $0.url.isEmpty }.count)
    }
}
