import Foundation

/// Одно соединение с обходом и его результатами: страница, ссылка, цепочка или подробности по id. Для одного потока;
/// окно и выгрузки работают через `CrawlReader` и `CrawlExport`.
final class CrawlConnection {
    let results: CrawlResults
    let context: CrawlContext
    let decoder = JSONDecoder()
    private var statements: [String: (st: Statement, row: NamedRow)] = [:]

    init(_ results: CrawlResults, _ context: CrawlContext) {
        self.results = results
        self.context = context
    }

    /// Выполняет `body` на запросе и сбрасывает его: незакрытый запрос держал бы снимок файла, и -wal рос бы. Запросы готовятся один раз.
    func query<T>(_ sql: String, _ values: [Any?] = [], _ body: (NamedRow) throws -> T) throws -> T {
        let row: NamedRow
        if let known = statements[sql] { row = known.row } else {
            row = NamedRow(try results.db.prepare(sql))
            statements[sql] = (row.st, row)
        }
        row.st.bind(list: values)
        defer { row.st.reset() }
        return try body(row)
    }

    /// Все строки запроса.
    func each(_ sql: String, _ values: [Any?] = [], _ body: (NamedRow) throws -> Void) throws {
        try query(sql, values) { r in while try r.st.step() { try body(r) } }
    }

    /// Первая строка или nil.
    func first<T>(_ sql: String, _ values: [Any?] = [], _ body: (NamedRow) throws -> T?) throws -> T? {
        try query(sql, values) { r in try r.st.step() ? try body(r) : nil }
    }

    func count(_ sql: String, _ values: [Any?] = []) throws -> Int { try first(sql, values) { $0.st.int(0) } ?? 0 }

    // MARK: Страницы

    /// Страницы от `first` до `end` (не входит) по порядку id.
    func pages(_ sources: Set<String>, _ first: Int, _ end: Int, _ body: (PageFields) throws -> Void) throws {
        try each(PageFields.sql(sources, missing: context.missing) + "WHERE metrics.id >= ? AND metrics.id < ? ORDER BY metrics.id", [first, end]) {
            try body(PageFields(r: $0, context: context, decoder: decoder))
        }
    }

    func pageRow(_ id: Int32) throws -> PageRow? {
        try first(PageFields.sql(PageFields.rowSources, missing: context.missing) + "WHERE metrics.id = ?", [id]) {
            try PageFields(r: $0, context: context, decoder: decoder).pageRow()
        }
    }

    /// Адрес как в запросе; нет такого – пусто.
    func url(_ id: Int32) throws -> String { try first("SELECT url FROM urls WHERE id = ?", [id]) { $0.string("url") } ?? "" }

    func record(_ id: Int32) throws -> PageRecord? {
        try first("SELECT pages.*, urls.url FROM pages LEFT JOIN urls USING(id) WHERE id = ?", [id]) { try SchemaV2.page($0, decoder: decoder) }
    }

    func sitemapFiles(_ id: Int32) throws -> [String] {
        var files: [String] = []
        try each("SELECT file FROM sitemap_files WHERE id = ? ORDER BY rowid", [id]) { files.append($0.string("file") ?? "") }
        return files
    }

    // MARK: Цепочки

    /// Страница без содержимого: ответ и куда ведёт. `html` – только признак, что страница разобрана.
    func step(_ id: Int32) throws -> PageRecord? {
        try first("SELECT url, state, status, redirect_to, redirect_url, word_count FROM pages JOIN urls USING(id) WHERE id = ?", [id]) { r in
            var p = PageRecord(id: id, url: r.string("url") ?? "", state: r.string("state").flatMap(PageState.init(rawValue:)) ?? .failed)
            p.statusCode = r.int("status") ?? 0
            p.redirectTo = r.int("redirect_to").map(Int32.init)
            p.redirectURL = r.string("redirect_url")
            if r.int("word_count") != nil { p.html = HTMLInfo() }
            return p
        }
    }

    /// Ответ адреса; nil – не загружался.
    private func response(_ id: Int32) throws -> TargetResponse? {
        try first("SELECT state, status FROM pages WHERE id = ?", [id]) { r in
            TargetResponse(state: r.string("state").flatMap(PageState.init(rawValue:)) ?? .failed, status: r.int("status") ?? 0)
        }
    }

    func redirectChain(_ id: Int32) throws -> [RedirectStep] { try CrawlAnalyzer.redirectChain(from: id, page: step, url: url) }

    /// Страницы, с которых есть куда идти, – возможные строки `ChainRow`.
    static let chainStarts = """
        SELECT metrics.id AS id FROM metrics JOIN pages ON pages.id = metrics.id
        WHERE status BETWEEN 300 AND 399 OR (status = 200 AND word_count IS NOT NULL AND canonical_target <> metrics.id) ORDER BY metrics.id
        """

    func chainRow(_ id: Int32) throws -> ChainRow? {
        guard let start = try step(id) else { return nil }
        return try ChainRow.make(from: start, inlinks: count("SELECT inlinks FROM metrics WHERE id = ?", [id]), origin: context.origin, page: step,
                                 canonical: { try self.first("SELECT canonical_target FROM metrics WHERE id = ?", [$0]) { $0.int("canonical_target").map(Int32.init) } },
                                 url: url)
    }

    /// Редиректы по порядку id: все или один.
    static func redirects(one: Bool) -> String {
        "SELECT id, url, status, redirect_url, final_url, final_status, hops, loop, inlinks FROM redirects JOIN metrics USING(id) JOIN pages USING(id) "
            + "JOIN urls USING(id) \(one ? "WHERE id = ?" : "ORDER BY id")"
    }

    static func redirectRow(_ r: NamedRow) -> RedirectRow {
        func shown(_ name: String) -> String { r.string(name).map(URLNormalizer.display) ?? "" }
        return RedirectRow(id: Int32(r.int("id") ?? 0), url: shown("url"), status: r.int("status") ?? 0, target: shown("redirect_url"),
                           finalURL: shown("final_url"), finalStatus: r.int("final_status") ?? 0, hops: r.int("hops") ?? 1,
                           loop: r.int("loop") == 1 ? "петля" : "", inlinks: r.int("inlinks") ?? 0)
    }

    // MARK: Ссылки

    func outlinks(_ id: Int32) throws -> [LinkRecord] {
        var links: [LinkRecord] = []
        try query("SELECT target, anchor, rel, kind, zone, external FROM links WHERE source = ? ORDER BY rowid", [id]) { r in
            let st = r.st
            while try st.step() {
                links.append(LinkRecord(source: id, target: Int32(st.int(0)), anchor: st.string(1) ?? "", rel: RelFlags(rawValue: UInt8(st.int(2))),
                                        kind: LinkKind(rawValue: UInt8(st.int(3))) ?? .anchor, zone: LinkZone(rawValue: UInt8(st.int(4))) ?? .other,
                                        external: st.int(5) != 0))
            }
        }
        return links
    }

    /// Строки таблицы ссылок по `rowid`, в том же порядке.
    func linkRows(_ rows: [Int]) throws -> [LinkRow] {
        // Источник или цель у соседних строк обычно одни и те же.
        var known: [Int32: String] = [:]
        func shown(_ id: Int32) throws -> String {
            if let s = known[id] { return s }
            let s = URLNormalizer.display(try url(id))
            known[id] = s
            return s
        }
        return try rows.compactMap { row in
            try first("""
                SELECT source, target, anchor, rel, kind, zone, external, status, state FROM links LEFT JOIN pages ON pages.id = target WHERE links.rowid = ?
                """, [row]) { r in
                let source = Int32(r.int("source") ?? 0), target = Int32(r.int("target") ?? 0)
                let response = LinkTarget(state: r.string("state").flatMap(PageState.init(rawValue:)), status: r.int("status") ?? 0)
                return LinkRow(id: row, sourceId: source, targetId: target, source: try shown(source), target: try shown(target),
                               anchor: r.string("anchor") ?? "", kind: (LinkKind(rawValue: UInt8(r.int("kind") ?? 0)) ?? .anchor).title,
                               rel: RelFlags(rawValue: UInt8(r.int("rel") ?? 0)).title, zone: (LinkZone(rawValue: UInt8(r.int("zone") ?? 0)) ?? .other).title,
                               external: r.int("external") == 1, targetStatus: Int(response.status), targetStatusText: response.text)
            }
        }
    }

    // MARK: Проблемы

    /// Подробности проверок по файлу. Страница – только с тем, что им нужно.
    func issueDetails() -> IssueDetails {
        /// Проверка спрашивает страницу и сразу же её метрики.
        var last: (id: Int32, page: PageRecord, metrics: PageMetrics)?
        func load(_ id: Int32) throws -> (id: Int32, page: PageRecord, metrics: PageMetrics)? {
            if last?.id == id { return last }
            guard let found = try facts(id) else { return nil }
            last = (id, found.0, found.1)
            return last
        }
        return IssueDetails(.init(page: { try load($0)?.page }, metrics: { try load($0)?.metrics }, url: url, outlinks: outlinks), context.thresholds)
    }

    private func facts(_ id: Int32) throws -> (PageRecord, PageMetrics)? {
        let sources: Set<String> = ["url", "state", "status", "truncated", "word_count", "total_words", "content_area_empty", "insecure_resources",
                                    "insecure_resource_samples", "fragment_links", "anchor_ids", "script_only_links", "anchor_targets", "script_count",
                                    "schema_faults", "jsonld_errors",
                                    "indexability", "out_internal", "out_external", "near_page", "near_percent"]
        return try first(PageFields.sql(sources, missing: context.missing) + "WHERE metrics.id = ?", [id]) { r in
            func list<T: Decodable>(_ name: String) throws -> [T] { try r.string(name).map { try decoder.decode([T].self, from: Data($0.utf8)) } ?? [] }
            var p = PageRecord(id: id, url: r.string("url") ?? "", state: r.string("state").flatMap(PageState.init(rawValue:)) ?? .failed)
            p.statusCode = r.int("status") ?? 0
            p.truncated = r.int("truncated") == 1
            if let words = r.int("word_count") {
                var h = HTMLInfo()
                h.wordCount = words
                h.totalWords = r.int("total_words")
                h.contentAreaIsEmpty = r.int("content_area_empty").map { $0 != 0 }
                h.insecureResources = r.int("insecure_resources")
                h.insecureResourceSamples = try list("insecure_resource_samples")
                h.fragmentLinks = try list("fragment_links")
                h.anchorIds = r.data("anchor_ids")
                h.scriptOnlyLinks = r.int("script_only_links")
                h.anchorTargets = r.int("anchor_targets")
                h.scriptCount = r.int("script_count")
                h.schemaFaults = try list("schema_faults")
                h.jsonLDErrors = try list("jsonld_errors")
                p.html = h
            }
            var m = PageMetrics()
            m.outInternal = r.int("out_internal") ?? 0
            m.outExternal = r.int("out_external") ?? 0
            m.indexability = Indexability(code: r.string("indexability") ?? "", status: p.statusCode)
            if let page = r.int("near_page"), let percent = r.int("near_percent"), percent >= context.thresholds.nearDuplicatePercent {
                m.nearDuplicate = NearDuplicate(page: Int32(page), percent: percent)
            }
            return (p, m)
        }
    }

    private static func quoted(_ heading: String) -> String { heading.isEmpty ? "(пустой)" : "«\(heading)»" }

    /// Значение в таблице проверки и в её CSV: подробности, а где их нет – то, на что проверка смотрела.
    func value(_ i: IssueID, _ r: PageRow, _ details: IssueDetails) throws -> String {
        if let text = try details.details(i, page: r.id) { return text }
        func html() throws -> HTMLInfo? { try record(r.id)?.html }
        /// Внутренние ссылки `<a>` страницы – как в счётчиках `StoreAnalyzer`.
        func own(_ matches: (LinkRecord) throws -> Bool) throws -> String {
            try details.targets(r.id) { l in try !l.external && (l.kind == .anchor || l.kind == .image) && matches(l) }
        }
        func listed(_ all: [String]) -> String { IssueDetails.list(all.count, Array(all.prefix(IssueDetails.maxShown)), of: all.count) }
        /// «5: a.jpg | b.jpg | ещё 2», повторы – один раз. Картинка прямо в коде (data:) – килобайты, хватит начала.
        func images(_ total: Int, _ samples: [String]) -> String {
            let names = samples.map { $0.isEmpty ? "(нет src)" : $0.hasPrefix("data:") ? $0.prefix(40) + "…" : $0 }
            var shown: [String] = []
            for name in names where shown.count < IssueDetails.maxShown && !shown.contains(name) { shown.append(name) }
            return IssueDetails.list(total, shown, of: shown.count + total - names.count(where: shown.contains))
        }
        switch i.group {
        case .title: return r.title.isEmpty ? "—" : "\(r.title) (\(r.titleLength))"
        case .description: return r.description.isEmpty ? "—" : "\(r.description) (\(r.descriptionLength))"
        case .h1, .headings:
            // Остальным хватает строки таблицы, заголовки страницы им читать незачем.
            let needsAll: Set<IssueID> = [.h1Multiple, .h1Empty, .h1TooLong, .h2TooLong, .headingSkippedLevel, .headingEmpty, .headingBeforeH1]
            let all = needsAll.contains(i) ? try html()?.headings ?? [] : []
            func long(_ level: Int, _ max: Int) -> String { listed(all.filter { $0.level == level && $0.text.count > max }.map { "\($0.text) (\($0.text.count))" }) }
            switch i {
            case .h1Multiple, .h1Empty: return listed(all.filter { $0.level == 1 }.map { Self.quoted($0.text) })
            case .h1TooLong: return long(1, context.thresholds.h1Max)
            case .h2TooLong: return long(2, context.thresholds.h2Max)
            case .h2Duplicate: return "\(r.h2) (\(r.h2.count))"
            case .h2Missing: return r.h2Count == 0 ? "H2: 0" : "только вне текста страницы: \(r.h2Count)"
            case .headingSkippedLevel: return listed(zip(all, all.dropFirst()).filter { $1.level > $0.level + 1 }.map { "H\($0.level) → H\($1.level) \(Self.quoted($1.text))" })
            case .headingEmpty:
                // Самого заголовка на странице не видно: место – по прошлому.
                return listed(all.indices.filter { all[$0].level > 1 && all[$0].text.isEmpty }.map { n in
                    "H\(all[n].level)" + (all[..<n].last { !$0.text.isEmpty }.map { " после «\($0.text)»" } ?? "")
                })
            case .headingBeforeH1: return listed(all.prefix { $0.level > 1 }.map { "H\($0.level) \(Self.quoted($0.text))" })
            default: return r.h1
            }
        case .responses:
            switch i {
            case .metaRefresh: return try html()?.metaRefreshSummary ?? ""
            case .nonHTMLContentType: return try record(r.id)?.headers["content-type"] ?? "заголовка нет"
            // Весь путь: по первому шагу не видно, на какой адрес ставить редирект.
            case .redirectChain, .redirectLoop: return try chainRow(r.id)?.path ?? ""
            default: return r.redirectTarget.isEmpty ? "\(r.statusText), \(r.responseMs) мс" : "→ \(r.redirectTarget)"
            }
        case .markup: return try html()?.headMarkupSummary ?? ""
        case .indexing:
            switch i {
            case .inMultipleSitemaps: return try sitemapFiles(r.id).map(URLNormalizer.display).joined(separator: " | ")
            case .canonicalMultipleSame, .canonicalMultipleDifferent:
                return try outlinks(r.id).filter { $0.kind == .canonical }.map { URLNormalizer.display(try url($0.target)) }.joined(separator: " | ")
            case .canonicalRelative: return (try html()?.canonicals ?? []).joined(separator: " | ")
            // У адреса поддомена правила нет: в обходе только robots.txt стартового хоста.
            case .blockedByRobots: return r.robotsRule.isEmpty ? r.indexability : r.robotsRule
            default: return r.canonicalState == "на другой" ? "\(r.indexability) → \(r.canonical)" : r.indexability
            }
        case .hreflang:
            switch i {
            // Язык – анкор такой ссылки. Правила – как у `StoreAnalyzer`.
            case .hreflangTargetNon200: return try details.targets(r.id, withAnchors: true) { try $0.kind == .hreflang && response($0.target)?.isWrongForHreflang ?? false }
            case .hreflangNoReturn:
                return try details.targets(r.id, withAnchors: true) { l in
                    guard l.kind == .hreflang, l.target != r.id, try step(l.target)?.isContentPage ?? false else { return false }
                    return try !outlinks(l.target).contains { $0.kind == .hreflang && $0.target == r.id }
                }
            default: return (try html()?.hreflang ?? []).map(\.lang).joined(separator: ", ")
            }
        case .links:
            switch i {
            // Сами ссылки, а не только их число: исправлять будут по этому списку.
            case .brokenInternalLinks: return try own { try response($0.target)?.isBroken ?? false }
            case .linksToRedirects: return try own { try response($0.target).map { $0.isRedirect && !$0.isBroken } ?? false }
            case .internalNofollow: return try own { $0.rel.contains(.nofollow) }
            // У тупика все внутренние исходящие – ссылки на себя.
            case .deepPages: return "кликов: \(r.depthText)"
            case .noInternalOutlinks: return "на себя: \(r.outInternal), внешних: \(r.outExternal)"
            default: return "входящих: \(r.inlinks), уникальных: \(r.uniqueInlinks)"
            }
        case .urls: return r.indexability
        case .content:
            switch i {
            case .imagesWithoutAlt: return images(r.imagesWithoutAlt, try html()?.imagesWithoutAltSamples ?? [])
            case .imagesEmptyAlt: return images(r.imagesEmptyAlt, try html()?.imagesEmptyAltSamples ?? [])
            case .imagesLongAlt:
                let max = context.thresholds.altMax
                return images(r.imagesLongAlt, (try html()?.longestAlts ?? []).filter { $0.length > max }.map { "\($0.src) (\($0.length))" })
            case .jsRenderedContent: return try html()?.jsRenderingSummary ?? ""
            default: return r.title
            }
        // Подробности есть у обеих проверок.
        case .schema: return r.schemaTypes
        }
    }
}

extension IssueID {
    /// Заголовок колонки со значением в таблице проверки и в её CSV (`CrawlConnection.value`).
    public var valueTitle: String {
        switch self {
        case .metaRefresh: return "Meta refresh"
        case .nonHTMLContentType: return "Content-Type"
        case .inMultipleSitemaps: return "Файлы sitemap"
        case .jsRenderedContent: return "Признаки"
        case .mixedContent: return "Ресурсы"
        case .nearDuplicateContent: return "Самая похожая страница"
        case .lowWordCount: return "Слова"
        case .urlTooLong: return "Длина"
        case .urlRepeatedSegment: return "Повтор"
        case .deepPages: return "Глубина"
        case .imagesWithoutAlt, .imagesEmptyAlt, .imagesLongAlt: return "Картинки"
        case .redirectChain, .redirectLoop: return "Цепочка"
        case .blockedByRobots: return "Правило robots.txt"
        case .canonicalMultipleSame, .canonicalMultipleDifferent, .canonicalRelative: return "Canonical"
        default: break
        }
        return switch group {
        case .title: "Title"
        case .description: "Description"
        case .h1: "H1"
        case .headings: [.h2Missing, .h2TooLong, .h2Duplicate].contains(self) ? "H2" : "Заголовки"
        case .responses: "Ответ"
        case .indexing: "Индексируемость"
        case .markup: "Разметка"
        case .hreflang: "hreflang"
        case .links: "Ссылки"
        case .urls: "Индексируемость"
        case .content: "Title"
        case .schema: "Микроразметка"
        }
    }
}

/// Ответ цели ссылки: 4 байта, чтобы держать на каждый адрес обхода.
struct LinkTarget: Sendable {
    /// nil – адрес не загружался.
    var state: PageState?
    var status: Int16

    init(state: PageState?, status: Int) { (self.state, self.status) = (state, Int16(truncatingIfNeeded: status)) }

    var text: String {
        switch state {
        case .blockedByRobots: "robots.txt"
        case .failed: "ошибка"
        case .fetched: String(status)
        case nil: ""
        }
    }
    private var response: TargetResponse? { state.map { TargetResponse(state: $0, status: Int(status)) } }
    var isBroken: Bool { response?.isBroken ?? false }
    var isRedirect: Bool { response?.isRedirect ?? false }
}
