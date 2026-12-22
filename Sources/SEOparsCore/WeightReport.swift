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
        let site = data.startId.map { data.url($0) } ?? data.config.startURL
        let ids = list.map { input in spellings(input, site: site, data.config).lazy.compactMap { idOfURL[$0] }.first }
        let stats = inbound(Set(ids.compactMap { $0 }), data: data, analysis: a)
        return zip(list, ids).map { input, id in
            guard let id else { return row(input, url: nil, page: nil) }
            return row(input, url: data.url(id), page: data.page(id), redirect: a.redirects[id], metrics: a.metrics[id], total: a.pageRank?.graph.nodeCount,
                       inbound: stats[id] ?? Inbound(), topDonors: topDonors(id, data: data, analysis: a))
        }
    }

    /// То же по файлу обхода. Входящие каждого адреса – по индексу цели, поэтому короткий список не читает все ссылки, а длинный – не больше двух раз.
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
    private static func spellings(_ s: String, site: String, _ config: CrawlConfig) -> [String] {
        let lower = s.lowercased()
        let full = lower.hasPrefix("http://") || lower.hasPrefix("https://") ? s : (site.lowercased().hasPrefix("http://") ? "http://" : "https://") + s
        return [s] + (URLNormalizer(config).normalize(full).map { [$0] } ?? [])
    }

    private static func row(_ input: String, url: String?, page: PageRecord?, redirect: RedirectInfo? = nil, metrics m: PageMetrics? = nil, total: Int? = nil,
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

    /// Один проход по ссылкам: для каждой нужной страницы – ссылки на неё и на редиректы, которые к ней ведут.
    static func inbound(_ wanted: Set<Int32>, data: CrawlData, analysis a: CrawlAnalysis) -> [Int32: Inbound] {
        var out: [Int32: Inbound] = [:]
        guard !wanted.isEmpty else { return out }
        let site = data.startId.map { data.url($0) } ?? data.config.startURL
        let phrases = AnchorText.phrases(data.config.thresholds.nonDescriptiveAnchors)
        func add(_ l: LinkRecord, to target: Int32, via: Bool) {
            guard l.source != target else { return }
            out[target, default: Inbound()].add(source: l.source, zone: l.zone, anchor: l.anchor, key: AnchorText.normalized(l.anchor), via: via,
                                                isInsecure: CrawlAnalyzer.isInsecureLink(target: data.url(l.target), site: site), phrases: phrases)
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
