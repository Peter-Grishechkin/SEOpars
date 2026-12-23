import Foundation

/// Чтение обхода и его результатов порциями – для окна (P-432). Вызывать не из главного потока: проще всего из `nonisolated async` функции,
/// тогда отмена `.task(id:)` доходит сама и прерывает устаревший запрос (`CancellationError`). Обращаться можно из нескольких потоков сразу.
///
/// Порядок страниц – список id (`order`): таблица держит только его, а строки берёт порциями (`rows`). После каждого анализа нужен новый
/// читатель: места и фильтры посчитаны по прежним результатам.
public final class CrawlReader: @unchecked Sendable {
    public let results: CrawlResults
    let context: CrawlContext
    private let lock = NSLock()
    /// Для коротких запросов, по очереди. У проходов по всему обходу соединения свои.
    private let main: CrawlConnection
    // Готовое, под `lock`: сортировка в другую сторону и смена фильтра файл заново не читают.
    private var allIds: [Int32]?
    private var pageRanks: [PageSortKey: [Int32]] = [:]
    private var filters: [PageFilter: [Bool]] = [:]
    private var lastSearch: (text: String, found: [Bool])?
    private var lastSchemaType: (name: String, found: [Bool])?
    private var urlRanks: [Int32]?
    private var anchorRanks: [Int64: Int32]?
    // Под `scanLock`: проходы по обходу, которые нужны и внутри `short`. Замок свой: пока идёт проход, порции строк читаются.
    let scanLock = NSLock()
    private var linkTargets: [LinkTarget]?
    var duplicateGroups: [IssueID: DuplicateGroups] = [:]

    public init(_ results: CrawlResults) throws {
        self.results = results
        context = try CrawlContext(results)
        main = CrawlConnection(try results.reopen(), context)
        main.reader = self
    }

    public var summary: AnalysisSummary { results.summary }
    public var config: CrawlConfig { context.config }
    /// Схема, хост и порт стартового адреса в читаемом виде, для `URLNormalizer.pathDisplay`.
    public var origin: String { context.origin }
    /// Страниц в таблице без фильтра.
    public var pageCount: Int { summary.pages }
    /// Стартовый адрес, как его обошли.
    public var startURL: String { context.startURL }
    /// Ссылок в обходе, всех видов.
    public var linkCount: Int { context.lastLink }

    func short<T>(_ body: (CrawlConnection) throws -> T) throws -> T { try lock.withLock { try body(main) } }
    /// Для запросов подольше: порции строк при прокрутке их не ждут.
    func separate() throws -> CrawlConnection {
        let c = CrawlConnection(try results.reopen(), context)
        c.reader = self
        return c
    }

    /// Берёт готовое или считает и запоминает.
    private func cached<T>(_ path: ReferenceWritableKeyPath<CrawlReader, T?>, _ make: () throws -> T) throws -> T {
        if let known = lock.withLock({ self[keyPath: path] }) { return known }
        let made = try make()
        lock.withLock { self[keyPath: path] = made }
        return made
    }

    // MARK: Проходы на всех ядрах

    /// Куски 0..<`count`, у каждого потока своё соединение. Отменённая задача останавливается на границе куска.
    func parallel<W>(_ count: Int, threads: Int = ProcessInfo.processInfo.activeProcessorCount, _ make: @Sendable (CrawlConnection) throws -> W, _ body: @Sendable (W, CrawlConnection, Int) throws -> Void) throws -> [W] {
        try Parallel.run(count, threads: threads, {
            let c = try separate()
            return (c, try make(c))
        }) { try body($0.1, $0.0, $1) }.map(\.1)
    }

    /// Строки таблицы по порядку id: `read` дописывает в массив свой диапазон id.
    func collect<T>(upTo last: Int, _ read: @Sendable (CrawlConnection, Range<Int>, inout [T]) throws -> Void) throws -> [T] {
        try Parallel.collect(ids: last, { try separate() }, read)
    }

    private func pages<T>(_ sources: Set<String>, _ value: @Sendable (PageFields) throws -> T) throws -> [T] {
        let values = try collect(upTo: context.lastURL) { c, range, out in try c.pages(sources, range.lowerBound, range.upperBound) { out.append(try value($0)) } }
        guard values.count == summary.pages else { throw StoreError(description: "Результаты анализа в файле обхода сменились, откройте обход заново") }
        return values
    }

    /// По каждому id из `urls`; на случай дыр – `none`.
    private func urls<T>(_ none: T, _ sql: String = "SELECT id, url FROM urls WHERE id >= ? AND id < ? ORDER BY id",
                         _ value: @Sendable (Statement) throws -> T) throws -> [T] where T: Sendable {
        try collect(upTo: context.lastURL) { c, range, out in
            let end = min(range.upperBound, self.context.lastURL + 1)
            try c.query(sql, [range.lowerBound, end]) { r in
                while try r.st.step() {
                    while range.lowerBound + out.count < r.st.int(0) { out.append(none) }
                    out.append(try value(r.st))
                }
            }
            while range.lowerBound + out.count < end { out.append(none) }
        }
    }

    // MARK: Таблицы страниц

    private func ids() throws -> [Int32] { try cached(\.allIds) { try pages([]) { $0.id } } }

    /// id страниц под фильтр, поиск и сортировку. `issue` – только страницы с этой проблемой, `schemaType` – с этим типом schema.org.
    /// Без сортировки и при равных значениях – по порядку id.
    public func order(filter: PageFilter = .all, search: String = "", issue: IssueID? = nil, schemaType: String? = nil, sort: [ColumnSort<PageColumn>] = []) throws -> [Int32] {
        try order(filter: filter, search: search, issue: issue, schemaType: schemaType, sortedBy: sort.map { ColumnSort(.column($0.column), descending: $0.descending) })
    }

    /// То же для таблицы «Страницы», где есть и свои поля (P-1066). `field` – номер поля для фильтров `fieldEmpty` и `fieldFilled`, nil – любое.
    public func order(filter: PageFilter = .all, search: String = "", issue: IssueID? = nil, schemaType: String? = nil, field: Int? = nil,
                      sortedBy sort: [ColumnSort<PageSortKey>]) throws -> [Int32] {
        let ids = try ids()
        var masks: [[Bool]] = []
        if let field, [.fieldEmpty, .fieldFilled].contains(filter) { masks.append(try values(ofField: field).map { $0.map(filter.matches) ?? false }) }
        else if filter != .all { masks.append(try mask(filter)) }
        let q = Self.normalized(search)
        if !q.isEmpty { masks.append(try found(q)) }
        if let issue {
            let with = Set(try separate().results.pages(with: issue))
            masks.append(ids.map(with.contains))
        }
        if let schemaType { masks.append(try found(schemaType: schemaType)) }
        let order = SortRanks.order(ids.count, by: try sort.map { (try ranks($0.column), $0.descending) })
        return order.compactMap { i in masks.allSatisfy { $0[Int(i)] } ? ids[Int(i)] : nil }
    }

    private func ranks(_ key: PageSortKey) throws -> [Int32] {
        if let known = lock.withLock({ pageRanks[key] }) { return known }
        let ranks = switch key {
        case .column(let column): SortRanks.of(try pages(column.sources) { try $0.key(column) })
        case .field(let i): FieldValue.ranks(try values(ofField: i).map { $0?.shown ?? "" })
        }
        lock.withLock { pageRanks[key] = ranks }
        return ranks
    }

    /// Своё поле всех страниц по порядку id; nil – страница без контента.
    private func values(ofField i: Int) throws -> [FieldValue?] {
        try pages(PageSortKey.field(i).sources) { p in try p.customFields().flatMap { $0.indices.contains(i) ? $0[i] : nil } }
    }

    private func mask(_ filter: PageFilter) throws -> [Bool] {
        if let known = lock.withLock({ filters[filter] }) { return known }
        let mask = try pages(filter.sources) { try $0.matches(filter) }
        lock.withLock { filters[filter] = mask }
        return mask
    }

    private func found(_ q: String) throws -> [Bool] {
        if let last = lock.withLock({ lastSearch }), last.text == q { return last.found }
        let found = try pages(["url", "title", "h1"]) { p in
            [p.url, p.r.string("title") ?? "", p.r.string("h1") ?? ""].contains { $0.lowercased().contains(q) }
        }
        lock.withLock { lastSearch = (q, found) }
        return found
    }

    private func found(schemaType: String) throws -> [Bool] {
        if let last = lock.withLock({ lastSchemaType }), last.name == schemaType { return last.found }
        let found = try pages(PageColumn.schemaTypes.sources) { $0.schemaTypes?.contains(schemaType) ?? false }
        lock.withLock { lastSchemaType = (schemaType, found) }
        return found
    }

    /// Типы schema.org в обходе для выбора в фильтре: сначала самые частые. Обход старше разметки – пусто.
    public func schemaTypes() throws -> [(name: String, pages: Int)] {
        guard !context.missing.contains("schema_types") else { return [] }
        var counts: [String: Int] = [:]
        try separate().each("""
            SELECT schema_types, COUNT(*) AS n FROM metrics JOIN pages USING(id) WHERE status = 200 AND word_count IS NOT NULL AND schema_types <> '' GROUP BY schema_types
            """) { r in
            let types = SchemaTypes(packed: r.string("schema_types") ?? "")
            for t in Set(types.jsonLD + types.microdata) { counts[t, default: 0] += r.int("n") ?? 0 }
        }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// Поиск без учёта регистра и пробелов по краям.
    static func normalized(_ search: String) -> String { search.trimmingCharacters(in: .whitespaces).lowercased() }

    /// Строки таблицы в том же порядке; страниц не из обхода нет.
    public func rows(_ ids: some Sequence<Int32>) throws -> [PageRow] { try short { c in try ids.compactMap { try c.pageRow($0) } } }

    /// Адрес как в запросе – для «Открыть в браузере»: у цели ссылки страницы может и не быть. Нет такого id – пусто.
    public func url(_ id: Int32) throws -> String { try short { try $0.url(id) } }

    /// Значения колонки `IssueID.valueTitle` в таблице проверки.
    public func values(of issue: IssueID, _ rows: [PageRow]) throws -> [String] {
        // До `short`: проход по обходу не держит другие порции строк.
        if issue.duplicate != nil { _ = try duplicates(issue) }
        if [.brokenInternalLinks, .linksToRedirects].contains(issue) { _ = try linkTargetsByURL() }
        return try short { c in
            let details = c.issueDetails()
            return try rows.map { try c.value(issue, $0, details) }
        }
    }

    // MARK: Инспектор

    /// Страница целиком, для инспектора.
    public struct PageDetails: Sendable {
        public var page: PageRecord
        public var metrics: PageMetrics
        /// Правило robots.txt, закрывшее страницу; пусто – не закрыта.
        public var robotsRule: String
        /// Цепочка редиректов, пусто – страница не редирект.
        public var redirects: [RedirectStep]
        public var inSitemap: Bool
        /// Файлы sitemap, в которых записан адрес, – как их запросил обходчик.
        public var sitemapFiles: [String]
        /// Адреса из `metrics`: canonical и самая похожая страница. nil – нет.
        public var canonicalURL: String?, nearDuplicateURL: String?
        /// Ответ на canonical; nil – адрес не загружался.
        public var canonicalState: PageState?
        public var canonicalStatus: Int
        /// Canonical ведёт на адрес, закрытый в robots.txt, – в том числе загруженный.
        public var canonicalIsClosed: Bool
        /// Ссылок всех видов, включая ссылки на себя: столько строк на вкладках «Входящие» и «Исходящие» (`metrics.inlinks` – только `<a>`
        /// с других страниц).
        public var incoming: Int, outgoing: Int
    }

    public func page(_ id: Int32) throws -> PageDetails? {
        try short { c in
            guard let page = try c.record(id), let m = try c.results.metrics([id])[id] else { return nil }
            let canonical = try m.canonicalTarget.flatMap { try c.record($0) }
            return PageDetails(
                page: page, metrics: m,
                robotsRule: context.robotsRule(page.robotsRule, page.state, page.url),
                redirects: try c.redirectChain(id), inSitemap: try c.count("SELECT COUNT(*) FROM sitemap WHERE id = ?", [id]) > 0, sitemapFiles: try c.sitemapFiles(id),
                canonicalURL: try m.canonicalTarget.map(c.url), nearDuplicateURL: try m.nearDuplicate.map { try c.url($0.page) },
                canonicalState: canonical?.state, canonicalStatus: canonical?.statusCode ?? 0, canonicalIsClosed: canonical?.isClosedByRobots ?? false,
                incoming: try c.count(Self.count(.incoming(id)), [id, context.lastLink]), outgoing: try c.count(Self.count(.outgoing(id)), [id, context.lastLink]))
        }
    }

    /// Какими словами ссылаются на страницу: разных анкоров и самые частые (`<a>`, включая картинки). На всех ядрах: у страницы из меню большого
    /// сайта входящих миллион.
    public func anchors(to id: Int32, top: Int) throws -> (distinct: Int, top: [(anchor: String, count: Int)]) {
        final class Anchors { var known: [Int64: (anchor: String, count: Int)] = [:] }
        var counts: [String: Int] = [:]
        for w in try scanLinks("anchor, kind", .incoming(id), { Anchors() }, { w, st in
            guard [LinkKind.anchor, .image].contains(LinkKind(rawValue: UInt8(st.int(1)))) else { return }
            w.known[SchemaV2.key(st.bytes(0)), default: (st.string(0) ?? "", 0)].count += 1
        }) {
            for a in w.known.values { counts[a.anchor.isEmpty ? "(пустой анкор)" : a.anchor, default: 0] += a.count }
        }
        let sorted = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return (counts.count, sorted.prefix(top).map { ($0.key, $0.value) })
    }

    // MARK: Редиректы и цепочки

    /// Таблица «Редиректы» целиком: строк столько же, сколько редиректов в обходе.
    public func redirectOrder(_ sort: [ColumnSort<RedirectColumn>] = []) throws -> [Int32] {
        var rows: [RedirectRow] = []
        try separate().each(CrawlConnection.redirects(one: false)) { rows.append(CrawlConnection.redirectRow($0)) }
        return SortRanks.order(rows.count, by: sort.map { s in (SortRanks.of(rows.map { $0.key(s.column) }), s.descending) }).map { rows[Int($0)].id }
    }

    public func redirectRows(_ ids: some Sequence<Int32>) throws -> [RedirectRow] {
        try short { c in try ids.compactMap { id in try c.first(CrawlConnection.redirects(one: true), [id]) { CrawlConnection.redirectRow($0) } } }
    }

    /// Таблица «Цепочки с canonical».
    public func chainOrder(_ sort: [ColumnSort<ChainColumn>] = []) throws -> [Int32] {
        var starts: [Int32] = []
        try separate().each(CrawlConnection.chainStarts) { starts.append(Int32($0.int("id") ?? 0)) }
        let ids = starts
        let rows: [ChainRow] = try Parallel.collect((ids.count + 999) / 1000, { try separate() }) { c, i, out in
            out += try ids[(i * 1000)..<min(ids.count, (i + 1) * 1000)].compactMap(c.chainRow)
        }
        return SortRanks.order(rows.count, by: sort.map { s in (SortRanks.of(rows.map { $0.key(s.column) }), s.descending) }).map { rows[Int($0)].id }
    }

    public func chainRows(_ ids: some Sequence<Int32>) throws -> [ChainRow] { try short { c in try ids.compactMap(c.chainRow) } }

    // MARK: Обзор

    /// Числа для «Обзора» и отчёта CLI.
    public struct Overview: Sendable {
        /// Классы ответов и подсказка про защиту от роботов. `queued` – адреса в очереди, которых ещё нет среди страниц.
        public var stats = CrawlStats()
        /// HTML-страниц с кодом 200.
        public var content = 0
        /// Внутренних `<a>`.
        public var internalLinks = 0
        /// Среднее время ответа, мс: по запрошенным страницам, без закрытых в robots.txt.
        public var responseMs = 0
        public var sitemapURLs = 0
        public var robotsText: String?
        /// «robots.txt не загрузился (код 503)»: страницы обойдены без его правил (P-747-32), здесь – обо всех хостах. nil – загрузился или его нет.
        public var robotsNote: String?
        /// robots.txt стартового сайта, как его показывает «Обзор»: текст или почему его нет. nil – до него обход не дошёл.
        public var robotsShown: String?
        /// Слова и хеши обхода – по всему тексту страницы, без области контента (P-5): обход старше 2026-12-21 или список исключений пуст.
        /// nil – страниц с HTML ещё нет.
        public var countsWholeText: Bool?
        /// Страниц, где весь текст в исключённых блоках и посчитан целиком.
        public var contentAreaEmpty = 0
        /// Из `content` закрыты noindex.
        public var noindex = 0

        /// Так закрывают стенды (P-1069): половина проверок смотрит только на индексируемые страницы и молчит. nil – не похоже.
        public var noindexNotice: String? {
            guard content > 0, noindex == content else { return nil }
            return "Все страницы закрыты noindex (\(noindex)): проверки дублей, входящих ссылок и отсутствия в sitemap по ним не считаются. Для стенда это обычно, "
                + "а перед запуском сайта noindex надо снять."
        }
    }

    public func overview() throws -> Overview {
        let c = try separate()
        var o = Overview()
        (o.robotsText, o.robotsNote) = (context.robotsText, context.robotsNote)
        o.robotsShown = context.robotsText.map { $0.isEmpty ? context.robotsNote(of: context.startOrigin) ?? "(пусто или не найден)" : $0 }
        o.stats = try CrawlStore.open(at: results.file, readOnly: true).stats()
        o.sitemapURLs = try c.count("SELECT COUNT(*) FROM sitemap")
        o.internalLinks = try c.count("SELECT SUM(out_internal) FROM metrics")
        var time = 0, requested = 0
        try c.pages(["state", "status", "noindex", "response_ms", "word_count", "total_words", "content_area_empty"], 0, .max) { f in
            try Task.checkCancellation()
            if f.state != .blockedByRobots {
                requested += 1
                time += f.r.int("response_ms") ?? 0
            }
            guard f.r.int("word_count") != nil else { return }
            if f.status == 200 {
                o.content += 1
                if f.r.int("noindex") == 1 { o.noindex += 1 }
            }
            if o.countsWholeText == nil { o.countsWholeText = f.r.int("total_words") == nil || context.config.contentExclusion.summary.isEmpty }
            if f.r.int("content_area_empty") == 1 { o.contentAreaEmpty += 1 }
        }
        o.responseMs = requested == 0 ? 0 : time / requested
        return o
    }
}

/// Колонки таблиц «Редиректы» и «Цепочки с canonical». Имена – как у полей строк.
public enum RedirectColumn: String, CaseIterable, Sendable { case url, status, target, finalURL, finalStatus, hops, loop, inlinks }
public enum ChainColumn: String, CaseIterable, Sendable { case url, path, redirects, canonicals, finalURL, finalStatus, loop, inlinks }

extension RedirectRow {
    func key(_ c: RedirectColumn) -> SortKey {
        switch c {
        case .url: .text(url)
        case .status: .number(status)
        case .target: .text(target)
        case .finalURL: .text(finalURL)
        case .finalStatus: .number(finalStatus)
        case .hops: .number(hops)
        case .loop: .text(loop)
        case .inlinks: .number(inlinks)
        }
    }
}

extension ChainRow {
    func key(_ c: ChainColumn) -> SortKey {
        switch c {
        case .url: .text(url)
        case .path: .text(path)
        case .redirects: .number(redirects)
        case .canonicals: .number(canonicals)
        case .finalURL: .text(finalURL)
        case .finalStatus: .number(finalStatus)
        case .loop: .text(loop)
        case .inlinks: .number(inlinks)
        }
    }
}

// MARK: - Ссылки

public enum LinkFilter: String, CaseIterable, Identifiable, Sendable {
    case internalLinks, all, external, broken, toRedirect, nofollow, nav, footer, content
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .internalLinks: "Внутренние"
        case .all: "Все"
        case .external: "Внешние"
        case .broken: "Битые (4xx, 5xx, нет ответа)"
        case .toRedirect: "На редирект"
        case .nofollow: "nofollow"
        case .nav: "Зона: меню и шапка"
        case .footer: "Зона: подвал"
        case .content: "Зона: контент"
        }
    }
}

/// Колонки таблиц ссылок. Имена – как у полей `LinkRow`.
public enum LinkColumn: String, CaseIterable, Sendable { case source, target, anchor, targetStatus, kind, rel, zone, place }

/// Какие ссылки показать и в каком порядке.
public struct LinkQuery: Hashable, Sendable {
    public enum Scope: Hashable, Sendable {
        case all
        /// Ссылки на страницу и со страницы, всех видов.
        case incoming(Int32), outgoing(Int32)

        /// Чем заполнить `CrawlReader.condition`.
        var page: [Int32] {
            switch self {
            case .all: []
            case .incoming(let id), .outgoing(let id): [id]
            }
        }
    }
    public var scope: Scope
    public var filter: LinkFilter
    public var search: String
    public var sort: [ColumnSort<LinkColumn>]

    public init(_ scope: Scope = .all, filter: LinkFilter = .all, search: String = "", sort: [ColumnSort<LinkColumn>] = []) {
        (self.scope, self.filter, self.search, self.sort) = (scope, filter, search, sort)
    }
}

/// Порция строк ссылок.
public struct LinkPage: Sendable {
    public var rows: [LinkRow]
    /// Сколько ссылок подходит под фильтр и поиск.
    public var matched: Int
    /// Откуда продолжать; nil – строк больше нет.
    public var next: LinkCursor?
}

public struct LinkCursor: Sendable, Hashable { var key: UInt128 }

extension CrawlReader {
    /// Первые `limit` ссылок под фильтр, поиск и сортировку, начиная после `after`, и сколько их всего. Порядок без сортировки и при равных
    /// значениях – порядок записи.
    public func links(_ query: LinkQuery, after: LinkCursor? = nil, limit: Int) throws -> LinkPage {
        let found = try linkKeys(query, after: after?.key, limit: limit)
        return LinkPage(rows: try short { try $0.linkRows(found.keys.map(Self.row)) }, matched: found.matched,
                        next: found.keys.count < limit ? nil : found.keys.last.map(LinkCursor.init))
    }

    /// Место ссылки в порядке `query`: места её значений по колонкам сортировки, в конце – `rowid`. Одним числом: так порция – это
    /// наименьшие числа после прошлой.
    static func row(_ key: UInt128) -> Int { Int(key & 0xffff_ffff) }

    static func count(_ scope: LinkQuery.Scope) -> String { "SELECT COUNT(*) FROM links WHERE \(condition(scope)) AND rowid <= ?" }
    static func condition(_ scope: LinkQuery.Scope) -> String {
        switch scope {
        case .all: "1"
        case .incoming: "target = ?"
        case .outgoing: "source = ?"
        }
    }

    func linkKeys(_ query: LinkQuery, after: UInt128?, limit: Int) throws -> (keys: [UInt128], matched: Int) {
        let page = query.scope.page
        // Без условий и сортировки порция лежит подряд, а число известно.
        if query.filter == .all, Self.normalized(query.search).isEmpty, query.sort.isEmpty {
            return try short { c in
                var keys: [UInt128] = []
                let sql = "SELECT rowid AS row FROM links WHERE \(Self.condition(query.scope)) AND rowid > ? AND rowid <= ? ORDER BY rowid LIMIT ?"
                try c.each(sql, page + [after.map(Self.row) ?? 0, context.lastLink, limit]) { keys.append(UInt128($0.st.int(0))) }
                return (keys, page.isEmpty ? context.lastLink : try c.count(Self.count(query.scope), page + [context.lastLink]))
            }
        }

        let match = try linkMatch(query)
        let place = try LinkPlace(query.sort.map { s in (try places(s.column, query.scope), s.descending) })

        let scans = try scanLinks("source, target, anchor, rel, kind, zone, external, rowid", query.scope, { LinkScan(match: match, place: place, after: after, limit: limit) }) {
            $0.add($1)
        }
        var smallest = Smallest(limit: limit)
        for s in scans { for k in s.smallest.keys { smallest.add(k) } }
        smallest.trim()
        return (smallest.keys, scans.reduce(0) { $0 + $1.matched })
    }

    /// Отбор по фильтру и поиску `query`.
    func linkMatch(_ query: LinkQuery) throws -> LinkMatch {
        let q = Self.normalized(query.search)
        return LinkMatch(filter: query.filter, search: q, targets: query.filter == .broken || query.filter == .toRedirect ? try linkTargetsByURL() : [],
                         urls: q.isEmpty ? [] : try urls(false) { URLNormalizer.display($0.string(1) ?? "").lowercased().contains(q) })
    }

    /// Все ссылки `scope`, кусками по `rowid` на всех ядрах. Он есть и в индексах по источнику и цели, поэтому так же делится миллион входящих страницы
    /// из меню.
    private func scanLinks<W>(_ columns: String, _ scope: LinkQuery.Scope, _ make: @Sendable () -> W, _ body: @Sendable (W, Statement) throws -> Void) throws -> [W] {
        let size = 250_000, last = context.lastLink
        return try parallel((last + size - 1) / size, { _ in make() }) { w, c, i in
            try c.query("SELECT \(columns) FROM links WHERE \(Self.condition(scope)) AND rowid > ? AND rowid <= ?", scope.page + [i * size, min((i + 1) * size, last)]) { r in
                while try r.st.step() { try body(w, r.st) }
            }
        }
    }

    /// Ответ каждого адреса обхода, по id.
    func linkTargetsByURL() throws -> [LinkTarget] {
        try scanLock.withLock {
            if let linkTargets { return linkTargets }
            let made = try urls(LinkTarget(state: nil, status: 0), "SELECT id, state, status FROM pages WHERE id >= ? AND id < ? ORDER BY id") {
                LinkTarget(state: $0.string(1).flatMap(PageState.init(rawValue:)), status: $0.int(2))
            }
            linkTargets = made
            return made
        }
    }

    /// Места значений колонки: по id адреса, по хешу анкора или по значению поля ссылки.
    private func places(_ column: LinkColumn, _ scope: LinkQuery.Scope) throws -> LinkPlace.Values {
        func titles(_ values: [String]) -> [Int32] { SortRanks.of(values) }
        switch column {
        case .source, .target:
            let ranks = try cached(\.urlRanks) { SortRanks.of(try urls("") { URLNormalizer.display($0.string(1) ?? "") }) }
            return column == .source ? .source(ranks) : .target(ranks)
        case .anchor: return .anchor(try anchorPlaces(scope))
        case .targetStatus: return .target(try linkTargetsByURL().map { Int32($0.status) })
        case .kind: return .kind(titles((0...255).map { (LinkKind(rawValue: UInt8($0)) ?? .anchor).title }))
        case .rel: return .rel(titles((0...255).map { RelFlags(rawValue: UInt8($0)).title }))
        case .zone: return .zone(titles((0...255).map { (LinkZone(rawValue: UInt8($0)) ?? .other).title }))
        // «внешняя» раньше «внутренней».
        case .place: return .external(titles(["внутренняя", "внешняя"]))
        }
    }

    /// Хеш анкора → место. Разные анкоры собираются один раз; у вкладки инспектора – только анкоры её ссылок.
    /// shortcut: все разные анкоры обхода на время сортировки в памяти – до сотни байт на анкор; на сайтах с миллионами разных анкоров понадобится
    /// сортировка на диске.
    private func anchorPlaces(_ scope: LinkQuery.Scope) throws -> [Int64: Int32] {
        func collect() throws -> [Int64: Int32] {
            final class Anchors { var known: [Int64: String] = [:] }
            var all: [Int64: String] = [:]
            for w in try scanLinks("anchor", scope, { Anchors() }, { w, st in
                let hash = SchemaV2.key(st.bytes(0))
                if w.known[hash] == nil { w.known[hash] = st.string(0) ?? "" }
            }) { all.merge(w.known) { a, _ in a } }
            let hashes = Array(all.keys)
            return Dictionary(uniqueKeysWithValues: zip(hashes, SortRanks.of(hashes.map { all[$0]! })))
        }
        return scope == .all ? try cached(\.anchorRanks, collect) : try collect()
    }
}

/// Отбор ссылок по фильтру и поиску. Правила – по полям записи, без строк.
struct LinkMatch: Sendable {
    fileprivate let filter: LinkFilter
    fileprivate let search: String
    /// По id адреса: ответ цели и подходит ли адрес под поиск.
    fileprivate let targets: [LinkTarget]
    fileprivate let urls: [Bool]
    /// Ответы поиска по последним анкорам: в меню они повторяются на каждой странице.
    private var known = [(hash: Int64, found: Bool)?](repeating: nil, count: 4096)

    fileprivate init(filter: LinkFilter, search: String, targets: [LinkTarget], urls: [Bool]) {
        (self.filter, self.search, self.targets, self.urls) = (filter, search, targets, urls)
    }

    /// Поля запроса: source, target, anchor, rel, kind, zone, external.
    mutating func matches(_ st: Statement) -> Bool {
        let source = st.int(0), target = st.int(1), zone = LinkZone(rawValue: UInt8(st.int(5))) ?? .other, external = st.int(6) != 0
        let passes = switch filter {
        case .all: true
        case .internalLinks: !external
        case .external: external
        case .broken: !external && targets.indices.contains(target) && targets[target].isBroken
        case .toRedirect: !external && targets.indices.contains(target) && targets[target].isRedirect
        case .nofollow: UInt8(st.int(3)) & RelFlags.nofollow.rawValue != 0
        case .nav: zone == .nav || zone == .header
        case .footer: zone == .footer
        case .content: zone == .content
        }
        guard passes, !search.isEmpty else { return passes }
        func inURL(_ id: Int) -> Bool { urls.indices.contains(id) && urls[id] }
        return inURL(source) || inURL(target) || inAnchor(st)
    }

    private mutating func inAnchor(_ st: Statement) -> Bool {
        let hash = SchemaV2.key(st.bytes(2)), slot = Int(truncatingIfNeeded: (hash ^ (hash >> 32)) & 4095)
        if let k = known[slot], k.hash == hash { return k.found }
        let found = (st.string(2) ?? "").lowercased().contains(search)
        known[slot] = (hash, found)
        return found
    }
}

/// Порядок ссылок: число из мест по колонкам сортировки, главная колонка – в старших разрядах.
private struct LinkPlace: Sendable {
    enum Values: Sendable {
        case source([Int32]), target([Int32]), anchor([Int64: Int32]), kind([Int32]), rel([Int32]), zone([Int32]), external([Int32])
        var last: Int32 {
            switch self {
            case .source(let v), .target(let v), .kind(let v), .rel(let v), .zone(let v), .external(let v): v.max() ?? 0
            case .anchor(let v): v.values.max() ?? 0
            }
        }
    }
    private let columns: [(values: Values, last: UInt128, descending: Bool)]

    init(_ sort: [(Values, Bool)]) throws {
        columns = sort.map { ($0.0, UInt128($0.0.last), $0.1) }
        // Все восемь колонок на миллионе адресов и миллионе анкоров – 83 бита из 96.
        var product: UInt128 = 1 << 32
        for c in columns {
            let (next, overflow) = product.multipliedReportingOverflow(by: c.last + 1)
            guard !overflow else { throw StoreError(description: "Слишком много колонок сортировки для такого обхода") }
            product = next
        }
    }

    func key(_ st: Statement) -> UInt128 {
        var key: UInt128 = 0
        for c in columns {
            let place: Int32 = switch c.values {
            case .source(let v): Self.at(v, st.int(0))
            case .target(let v): Self.at(v, st.int(1))
            case .anchor(let v): v[SchemaV2.key(st.bytes(2))] ?? 0
            case .rel(let v): v[Int(UInt8(st.int(3)))]
            case .kind(let v): v[Int(UInt8(st.int(4)))]
            case .zone(let v): v[Int(UInt8(st.int(5)))]
            case .external(let v): v[st.int(6) != 0 ? 1 : 0]
            }
            key = key * (c.last + 1) + (c.descending ? c.last - UInt128(place) : UInt128(place))
        }
        return key << 32 | UInt128(st.int(7))
    }

    private static func at(_ v: [Int32], _ i: Int) -> Int32 { v.indices.contains(i) ? v[i] : 0 }
}

/// Поток, отбирающий ссылки.
private final class LinkScan {
    private var match: LinkMatch
    private let place: LinkPlace
    private let after: UInt128?
    private(set) var matched = 0
    private(set) var smallest: Smallest

    init(match: LinkMatch, place: LinkPlace, after: UInt128?, limit: Int) {
        (self.match, self.place, self.after) = (match, place, after)
        smallest = Smallest(limit: limit)
    }

    /// Поля запроса: как у `LinkMatch.matches`, затем rowid.
    func add(_ st: Statement) {
        guard match.matches(st) else { return }
        matched += 1
        let key = place.key(st)
        if let after, key <= after { return }
        smallest.add(key)
    }
}

/// Наименьшие `limit` чисел из потока.
private struct Smallest {
    let limit: Int
    private(set) var keys: [UInt128] = []
    private var bound = UInt128.max

    init(limit: Int) { self.limit = limit }

    mutating func add(_ key: UInt128) {
        guard key < bound else { return }
        keys.append(key)
        if keys.count >= max(1024, limit * 2) { trim() }
    }

    /// После неё `keys` по возрастанию.
    mutating func trim() {
        keys.sort()
        guard keys.count >= limit else { return }
        keys.removeSubrange(limit...)
        bound = keys.last ?? 0
    }
}
