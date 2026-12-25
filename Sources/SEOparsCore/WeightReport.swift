import Foundation

// MARK: - Анкоры и ссылки на http (общие для P-18, № 107 и № 111)

/// Анкоры, которые ничего не говорят о цели ссылки. Один список на всё приложение: отчёт по весам (P-18),
/// проверка неинформативных анкоров (№ 107). Второй список не заводить.
public enum AnchorText {
    /// Список по умолчанию для `Thresholds.nonDescriptiveAnchors`: там он меняется в настройках (№ 107).
    /// shortcut: русские фразы – предположение, на реальном сайте не выверены (docs/SCREAMING-FROG-REVIEW-2026-11-09.md),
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
struct WeightReportRow: Sendable {
    /// Адрес как в файле.
    var input: String
    /// Адрес в обходе, пусто – не найден.
    var url = ""
    var note = ""
    var status = ""
    var weight: Double?
    var rank: Int?
    var depth: Int?
    var inlinks: Int?
    var uniqueInlinks: Int?
    var contentDonors: Int?
    var viaRedirect: Int?
    var toHTTP: Int?
    var emptyAnchors: Int?
    var nonDescriptiveAnchors: Int?
    /// Главные доноры и их вклад в вес.
    var topDonors: [(url: String, weight: Double)] = []
    var anchors = ""
}

public enum WeightReport {
    public static let topDonorCount = 5
    public static let topAnchorCount = 10

    /// Адреса из файла: по одному в строке, пустые строки и строки с «#» в начале пропускаются.
    public static func readList(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    /// То же из файла, в любой кодировке: список из Excel бывает в windows-1251 и UTF-16 (P-747-37). Одна функция для окна, отчёта по весам и CLI.
    public static func readList(contentsOf file: URL) throws -> [String] {
        let text = HTMLTextDecoder.decode(try Data(contentsOf: file), contentType: nil).text
        // Нулевых символов в тексте не бывает: это .xlsx, другой двоичный файл или UTF-16 без BOM.
        if text.utf8.contains(0) { throw StoreError(description: "Это не текстовый файл: \(file.lastPathComponent). Нужны адреса по одному в строке") }
        return readList(text)
    }

    /// Строки отчёта в порядке списка. Входящие считаются по внутренним ссылкам `<a>` (текстовым и картинкам)
    /// с других страниц; анкоры, «через редирект» и «на http» – и по ссылкам, которые доходят до страницы через редирект.
    /// Входящие каждого адреса – по индексу цели, поэтому короткий список не читает все ссылки, а длинный – не больше двух раз.
    static func build(_ list: [String], _ c: CrawlConnection) throws -> [WeightReportRow] {
        let site = c.context.startURL.isEmpty ? c.context.config.startURL : c.context.startURL
        let candidates = list.map { spellings($0, site: site, c.context.config) }
        var idOfURL: [String: Int32?] = [:]
        for s in candidates.joined() { idOfURL[s] = .some(nil) }
        try c.query("SELECT id, url FROM urls ORDER BY id") { r in
            while try r.st.step() {
                let url = r.st.string(1) ?? ""
                if idOfURL[url] != nil { idOfURL[url] = Int32(r.st.int(0)) }
            }
        }
        var keys: [String: String] = [:]
        return try zip(list, candidates).map { input, candidates in
            guard let id = candidates.lazy.compactMap({ idOfURL[$0] ?? nil }).first else { return row(input, url: nil, page: nil) }
            let m = try c.results.metrics([id])[id]
            let (inbound, donors) = try inbound(id, c, site: site, hasWeight: m?.weightRank != nil, &keys)
            return row(input, url: try c.url(id), page: try c.step(id), redirect: try c.results.redirect(id), metrics: m, total: c.results.summary.graph?.pages,
                       inbound: inbound, topDonors: donors)
        }
    }

    /// Как искать адрес в обходе: сначала как написан, затем после нормализации. Адрес без схемы дополняется схемой сайта:
    /// «site.ru/a» на http-сайте – http://site.ru/a.
    static func spellings(_ s: String, site: String, _ config: CrawlConfig) -> [String] {
        let lower = s.lowercased()
        let full = lower.hasPrefix("http://") || lower.hasPrefix("https://") ? s : (site.lowercased().hasPrefix("http://") ? "http://" : "https://") + s
        return [s] + (URLNormalizer(config).normalize(full).map { [$0] } ?? [])
    }

    static func row(_ input: String, url: String?, page: PageRecord?, redirect: RedirectInfo? = nil, metrics m: PageMetrics? = nil, total: Int? = nil,
                            inbound s: Inbound = Inbound(), topDonors: [(url: String, weight: Double)] = []) -> WeightReportRow {
        var r = WeightReportRow(input: input)
        guard let url else {
            r.note = "нет в обходе"
            return r
        }
        r.url = URLNormalizer.display(url)
        guard let p = page else {
            r.note = "не загружалась"
            return r
        }
        switch p.state {
        case .blockedByRobots: r.status = "robots.txt"
        case .failed: r.status = "ошибка"
        case .fetched: r.status = String(p.statusCode)
        }
        if p.isRedirect {
            let final = redirect.map { URLNormalizer.display($0.finalURL) } ?? p.redirectURL.map(URLNormalizer.display) ?? ""
            r.note = "редирект на \(final): вес у конечной страницы"
        } else if total == nil {
            r.note = "режим списка URL: вес не считается"
        }
        r.weight = m?.weight
        r.rank = m?.weightRank
        if r.rank != nil, let total { r.note = r.note.isEmpty ? "из \(total) страниц с весом" : r.note }
        r.depth = m?.depth
        r.inlinks = m?.inlinks
        r.uniqueInlinks = m?.uniqueInlinks
        r.contentDonors = s.contentDonors.count
        r.viaRedirect = s.viaRedirect
        r.toHTTP = s.toHTTP
        r.emptyAnchors = s.empty
        r.nonDescriptiveAnchors = s.nonDescriptive
        r.anchors = anchorList(s.anchors)
        r.topDonors = topDonors
        return r
    }

    struct Inbound {
        var contentDonors: Set<Int32> = []
        var viaRedirect = 0
        var toHTTP = 0
        var empty = 0
        var nonDescriptive = 0
        /// Анкор после `AnchorText.normalized` → (как написан в первый раз, сколько раз).
        var anchors: [String: (text: String, count: Int)] = [:]

        /// Ссылка с другой страницы. `key` – анкор после `AnchorText.normalized`, `via` – пришла через редирект. Ссылки добавлять по порядку записи.
        mutating func add(source: Int32, zone: LinkZone, anchor: String, key: String, via: Bool, isInsecure: Bool, phrases: Set<String>) {
            if via { viaRedirect += 1 } else if zone == .content { contentDonors.insert(source) }
            if isInsecure { toHTTP += 1 }
            if key.isEmpty { empty += 1 } else if phrases.contains(key) { nonDescriptive += 1 }
            anchors[key, default: (anchor.split(whereSeparator: \.isWhitespace).joined(separator: " "), 0)].count += 1
        }
    }

    /// Входящие одной страницы по файлу: прямые и пришедшие через редирект вперемешку, по порядку записи (от него зависит, как написан анкор).
    /// Заодно доноры – `topDonors`: рёбра графа веса из этих же ссылок, по одному на страницу-источник, по самому короткому пути.
    /// `keys` – уже разобранные анкоры: у ссылок меню он один на всех страницах, а разбор дороже чтения ссылки.
    private static func inbound(_ id: Int32, _ c: CrawlConnection, site: String, hasWeight: Bool, _ keys: inout [String: String]) throws -> (Inbound, [(url: String, weight: Double)]) {
        var out = Inbound()
        var donors: [Int32: (weight: Double, outDegree: Int, hops: Int)] = [:]
        var insecure: [Int32: Bool] = [:]
        let phrases = AnchorText.phrases(c.context.thresholds.nonDescriptiveAnchors)
        try c.query("""
            SELECT source, target, zone, anchor, rel, metrics.weight, metrics.weight_rank, metrics.out_degree, pages.nofollow, redirects.hops
            FROM links LEFT JOIN metrics ON metrics.id = source LEFT JOIN pages ON pages.id = source LEFT JOIN redirects ON redirects.id = target
            WHERE target IN (SELECT ?1 UNION ALL SELECT id FROM redirects WHERE final_id = ?1 AND id <> ?1)
            AND source <> ?1 AND kind IN (0, 1) AND external = 0 AND links.rowid <= ?2 ORDER BY links.rowid
            """, [id, c.context.lastLink]) { r in
            let st = r.st
            while try st.step() {
                let source = Int32(st.int(0)), target = Int32(st.int(1)), via = target != id
                let isInsecure = try insecure[target] ?? CrawlAnalyzer.isInsecureLink(target: c.url(target), site: site)
                insecure[target] = isInsecure
                let anchor = st.string(3) ?? "", key = keys[anchor] ?? AnchorText.normalized(anchor)
                keys[anchor] = key
                out.add(source: source, zone: LinkZone(rawValue: UInt8(st.int(2))) ?? .other, anchor: anchor, key: key, via: via, isInsecure: isInsecure, phrases: phrases)
                // Редиректы и страницы с nofollow вес не передают.
                guard hasWeight, !st.isNull(6), st.int(8) == 0, RelFlags(rawValue: UInt8(st.int(4))).passesWeight else { continue }
                let hops = via ? min(255, max(1, st.int(9))) : 0
                if hops < donors[source]?.hops ?? .max { donors[source] = (st.double(5), st.int(7), hops) }
            }
        }
        let shares = donors.map { ($0.key, PageRank.damping * $0.value.weight / Double($0.value.outDegree) * PageRank.hopFactor[$0.value.hops]) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        return (out, try shares.prefix(topDonorCount).map { (URLNormalizer.display(try c.url($0.0)), $0.1) })
    }

    /// «текст» ×N по убыванию числа, пустой анкор – «(пусто)»; после первых `topAnchorCount` – сколько ещё вариантов.
    static func anchorList(_ anchors: [String: (text: String, count: Int)]) -> String {
        let sorted = anchors.values.sorted { $0.count != $1.count ? $0.count > $1.count : $0.text < $1.text }
        var parts = sorted.prefix(topAnchorCount).map { ($0.text.isEmpty ? "(пусто)" : "«\($0.text)»") + " ×\($0.count)" }
        if sorted.count > topAnchorCount { parts.append("ещё \(sorted.count - topAnchorCount) вариантов") }
        return parts.joined(separator: " | ")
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
}
