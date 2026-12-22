import Foundation

/// Итог анализа и то, по чему он посчитан. Лежит в `meta` файла обхода (ключ `analysis`) и пишется одной транзакцией с таблицами
/// результатов: есть отметка – таблицы целые.
public struct AnalysisSummary: Codable, Sendable, Equatable {
    /// Что было в файле обхода. Страницы и ссылки только добавляются, поэтому хватает счётчиков.
    struct Source: Codable, Sendable, Equatable {
        var rules = StoreAnalyzer.rules
        var pages: Int
        /// rowid последней ссылки.
        var lastLink: Int
        var sitemap: Int

        init(_ db: SQLiteDB) throws {
            func number(_ sql: String) throws -> Int {
                let st = try db.prepare(sql)
                return try st.step() ? st.int(0) : 0
            }
            pages = try number("SELECT COUNT(*) FROM pages")
            lastLink = try number("SELECT MAX(rowid) FROM links")
            sitemap = try number("SELECT COUNT(*) FROM sitemap")
        }
    }

    /// Граф ссылок. nil – режим списка URL.
    public struct Graph: Codable, Sendable, Equatable {
        public var pages: Int
        public var edges: Int
        public var iterations: Int
        public var leaks: WeightLeaks
    }

    var source: Source
    public internal(set) var thresholds: Thresholds
    public internal(set) var graph: Graph?
    public internal(set) var indexable = 0
    var issues: [String: Int] = [:]

    public var pages: Int { source.pages }
    /// Сколько страниц с проблемой.
    public func count(_ issue: IssueID) -> Int { issues[issue.rawValue] ?? 0 }

    static let key = "analysis"
}

/// Результаты анализа для чтения порциями: таблицы `metrics`, `issues` и `redirects` (`SchemaV2.resultsDDL`) и файл обхода в одном соединении.
/// Имена таблиц всегда эти: если результаты лежат во временной базе (обход ещё идёт или файл нельзя менять), их показывают
/// временные представления. Соединение одно, поэтому из нескольких потоков сразу не читать – открыть второе (`reopen`).
public final class CrawlResults: @unchecked Sendable {
    public let file: URL
    public let summary: AnalysisSummary
    /// Почему результатов нет в файле обхода: при следующем открытии они посчитаются заново. nil – сохранены.
    public let notSaved: String?
    /// Анализа ещё не было (`draft`): есть только то, что записал обходчик.
    public let isDraft: Bool
    let db: SQLiteDB
    private let temporary: TemporaryFile?

    init(file: URL, summary: AnalysisSummary, temporary: TemporaryFile? = nil, notSaved: String? = nil, isDraft: Bool = false) throws {
        self.file = file
        self.summary = summary
        self.temporary = temporary
        self.notSaved = notSaved
        self.isDraft = isDraft
        db = try SQLiteDB(path: file.path, readOnly: true)
        if isDraft { try db.exec(Self.draftViews) }
        if let temporary {
            db.attached = temporary
            try db.prepare("ATTACH ? AS results").bind(temporary.url.path).run()
            for t in SchemaV2.resultTables { try db.exec("CREATE TEMP VIEW \(t) AS SELECT * FROM results.\(t)") }
        }
    }

    /// Результаты, сохранённые в файле обхода. nil – их нет или они устарели: страниц стало больше, другие пороги или правила.
    public static func saved(in file: URL, thresholds: Thresholds? = nil) throws -> CrawlResults? {
        let store = try CrawlStore.open(at: file, readOnly: true)
        guard let summary = try savedSummary(store), try summary.thresholds == thresholds ?? store.config().thresholds else { return nil }
        return try CrawlResults(file: file, summary: summary)
    }

    /// Обход без результатов анализа – чтобы показать страницы сразу, пока проверки считаются в фоне (P-432): на 500 тысячах страниц это секунды.
    /// Чего без прохода по ссылкам не узнать – входящие, исходящие, число проблем, – равно -1, глубины и веса нет, проверок нет.
    /// Пока черновик читают, обход не продолжать: новые страницы сдвинули бы строки.
    public static func draft(of file: URL, thresholds: Thresholds) throws -> CrawlResults {
        try CrawlResults(file: file, summary: AnalysisSummary(source: .init(CrawlStore.open(at: file, readOnly: true).db), thresholds: thresholds), isDraft: true)
    }

    /// Canonical, индексируемость и sitemap – по тем же правилам, что у `StoreAnalyzer`; ссылки страницы читаются, только если они понадобились.
    private static let draftViews = """
        CREATE TEMP VIEW facts AS SELECT id, state, status, noindex,
            (SELECT target FROM links WHERE source = p.id AND kind = \(LinkKind.canonical.rawValue) ORDER BY rowid LIMIT 1) AS canonical_target FROM pages AS p;
        CREATE TEMP VIEW metrics AS SELECT id, NULL AS depth, -1 AS inlinks, -1 AS unique_inlinks, -1 AS out_internal, -1 AS out_external,
            0 AS broken_outlinks, 0 AS redirect_outlinks, 0 AS nofollow_outlinks, canonical_target,
            CASE WHEN state <> 'fetched' THEN state WHEN status BETWEEN 300 AND 399 THEN 'redirect' WHEN status = 429 THEN 'notChecked' WHEN status <> 200 THEN 'status'
                WHEN noindex THEN 'noindex' WHEN canonical_target <> id THEN 'canonicalized' ELSE 'indexable' END AS indexability,
            -1 AS issues_count, NULL AS weight, NULL AS weight_rank, 0 AS out_degree, NULL AS near_page, NULL AS near_percent,
            CASE WHEN id IN (SELECT id FROM sitemap) THEN \(PageFlags.inSitemap.rawValue) ELSE 0 END AS flags FROM facts;
        CREATE TEMP VIEW issues AS SELECT '' AS issue, 0 AS page WHERE 0;
        CREATE TEMP VIEW redirects AS SELECT 0 AS id, 0 AS final_id, '' AS final_url, 0 AS final_status, 0 AS hops, 0 AS loop WHERE 0;
        """

    /// Отметка, верная для нынешнего содержимого файла; пороги в ней могут быть другими.
    static func savedSummary(_ store: CrawlStore) throws -> AnalysisSummary? {
        guard let data = try store.meta(AnalysisSummary.key), let summary = try? JSONDecoder().decode(AnalysisSummary.self, from: data),
              summary.source.rules == StoreAnalyzer.rules, try summary.source == AnalysisSummary.Source(store.db) else { return nil }
        return summary
    }

    /// Результаты в файле всё те же: после чтения `summary` их мог сменить другой анализ. Вызывать внутри транзакции, на которой будут читать.
    func checkIsCurrent() throws {
        guard temporary == nil, !isDraft else { return }
        let st = try db.prepare("SELECT value FROM meta WHERE key = ?").bind(AnalysisSummary.key)
        guard try st.step(), let data = st.data(0), try JSONDecoder().decode(AnalysisSummary.self, from: data) == summary else {
            throw StoreError(description: "Результаты анализа в файле обхода сменились, откройте обход заново: \(file.path)")
        }
    }

    /// Удаляет временные базы, которые остались от прошлых запусков. Вызывать при старте приложения.
    public static func removeLeftovers() { TemporaryFile.removeLeftovers() }

    /// Ещё одно соединение с теми же результатами – для другого потока.
    public func reopen() throws -> CrawlResults { try CrawlResults(file: file, summary: summary, temporary: temporary, notSaved: notSaved, isDraft: isDraft) }

    /// Страницы с проблемой по порядку id, порциями: `after` – последний id прошлой порции.
    public func pages(with issue: IssueID, after: Int32 = -1, limit: Int = .max) throws -> [Int32] {
        let st = try db.prepare("SELECT page FROM issues WHERE issue = ? AND page > ? ORDER BY page LIMIT ?").bind(issue.rawValue, after, limit)
        var ids: [Int32] = []
        while try st.step() { ids.append(Int32(st.int(0))) }
        return ids
    }

    /// Метрики указанных страниц. Страницы не по порядку и не в файле пропускаются.
    public func metrics(_ ids: [Int32]) throws -> [Int32: PageMetrics] {
        let st = try db.prepare("SELECT metrics.*, status FROM metrics JOIN pages USING(id) WHERE id = ?")
        // Отдельного индекса по странице нет: по ключу (проблема, страница) это столько поисков, сколько всего проверок.
        let list = IssueID.allCases.map { "'\($0.rawValue)'" }.joined(separator: ", ")
        let issues = try db.prepare("SELECT issue FROM issues WHERE issue IN (\(list)) AND page = ?")
        let canonicals = try db.prepare("SELECT target FROM links WHERE source = ? AND kind = \(LinkKind.canonical.rawValue) ORDER BY rowid")
        let row = NamedRow(st)
        var out: [Int32: PageMetrics] = [:]
        for id in ids {
            guard try st.bind(id).step() else { continue }
            var m = PageMetrics()
            m.depth = row.int("depth")
            m.inlinks = row.int("inlinks") ?? 0
            m.uniqueInlinks = row.int("unique_inlinks") ?? 0
            m.outInternal = row.int("out_internal") ?? 0
            m.outExternal = row.int("out_external") ?? 0
            m.brokenOutlinks = row.int("broken_outlinks") ?? 0
            m.redirectOutlinks = row.int("redirect_outlinks") ?? 0
            m.nofollowOutlinks = row.int("nofollow_outlinks") ?? 0
            m.canonicalTarget = row.int("canonical_target").map(Int32.init)
            m.indexability = Indexability(code: row.string("indexability") ?? "", status: row.int("status") ?? 0)
            m.weight = row.int("weight_rank") == nil ? nil : row.double("weight")
            m.weightRank = row.int("weight_rank")
            if let page = row.int("near_page"), let percent = row.int("near_percent"), percent >= summary.thresholds.nearDuplicatePercent {
                m.nearDuplicate = NearDuplicate(page: Int32(page), percent: percent)
            }
            issues.bind(id)
            var found: Set<String> = []
            while try issues.step() { found.insert(issues.string(0) ?? "") }
            m.issues = IssueID.allCases.filter { found.contains($0.rawValue) }
            if m.canonicalTarget != nil {
                canonicals.bind(id)
                while try canonicals.step() { m.canonicalTargets.append(Int32(canonicals.int(0))) }
            }
            out[id] = m
        }
        return out
    }

    public func redirect(_ id: Int32) throws -> RedirectInfo? {
        let st = try db.prepare("SELECT final_id, final_url, final_status, hops, loop FROM redirects WHERE id = ?").bind(id)
        return try st.step() ? Self.redirect(st, 0) : nil
    }

    static func redirect(_ st: Statement, _ c: Int32) -> RedirectInfo {
        RedirectInfo(finalId: st.isNull(c) ? nil : Int32(st.int(c)), finalURL: st.string(c + 1) ?? "", finalStatus: st.int(c + 2),
                     hops: st.int(c + 3), loop: st.int(c + 4) != 0)
    }
}

/// Временная база результатов: живёт, пока открыто хоть одно соединение с ней (`SQLiteDB.attached`). Раньше удалять нельзя, даже при выходе из приложения: SQLite в macOS следит за
/// открытым файлом, и любое чтение после удаления – «disk I/O error» (SQLITE_IOERR_VNODE).
final class TemporaryFile: Sendable {
    private static let prefix = "seopars-results-"
    /// В имени – номер процесса: по нему видно брошенные.
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())-\(UUID().uuidString).sqlite")
    deinit { try? FileManager.default.removeItem(at: url) }

    /// При выходе из приложения и после `kill` до `deinit` не доходит, а на 500 тысячах страниц это 100 МБ. База процесса, которого уже нет, никем не
    /// читается.
    static func removeLeftovers(in directory: URL = FileManager.default.temporaryDirectory) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(prefix) {
            guard let pid = pid_t(name.dropFirst(prefix.count).prefix { $0 != "-" }), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

extension Indexability {
    /// Значение `metrics.indexability`. Код ответа в нём не повторяется – он в `pages.status`.
    var code: String {
        switch self {
        case .indexable: "indexable"
        case .blockedByRobots: "blockedByRobots"
        case .failed: "failed"
        case .redirect: "redirect"
        case .status: "status"
        case .notChecked: "notChecked"
        case .noindex: "noindex"
        case .canonicalized: "canonicalized"
        }
    }

    init(code: String, status: Int) {
        let all: [Indexability] = [.indexable, .blockedByRobots, .redirect(status), .status(status), .notChecked, .noindex, .canonicalized]
        self = all.first { $0.code == code } ?? .failed
    }
}

extension CrawlResults {
    /// Чем результаты отличаются от `CrawlAnalyzer` на тех же данных: для тестов и `seopars-bench analyze --compare`. Нужно, пока прежний движок – образец для тестов.
    public func differences(from a: CrawlAnalysis, _ data: CrawlData) throws -> [String] {
        var out: [String] = []
        for i in IssueID.allCases {
            let old = Set(a.issues[i] ?? []), new = Set(try pages(with: i))
            if old != new { out.append("\(i.rawValue): лишние \(new.subtracting(old).sorted().prefix(5)), пропущены \(old.subtracting(new).sorted().prefix(5))") }
            if summary.count(i) != new.count { out.append("\(i.rawValue): в итоге \(summary.count(i)), в таблице \(new.count)") }
        }
        let new = try metrics(data.pages.map(\.id))
        if new.count != a.metrics.count { out.append("страниц \(new.count), было \(a.metrics.count)") }
        for p in data.pages {
            guard var old = a.metrics[p.id], var m = new[p.id] else { out.append("\(p.id): нет метрик"); continue }
            if abs((old.weight ?? -1) - (m.weight ?? -1)) > 1e-9 { out.append("\(p.id): вес \(String(describing: old.weight)) → \(String(describing: m.weight))") }
            (old.weight, m.weight) = (nil, nil)
            old.issues = IssueID.allCases.filter(old.issues.contains)
            if old != m { out.append("\(p.id): \(old) → \(m)") }
            let redirect = try p.isRedirect ? self.redirect(p.id) : nil
            if redirect != a.redirects[p.id] { out.append("\(p.id): \(String(describing: a.redirects[p.id])) → \(String(describing: redirect))") }
        }
        let indexable = a.metrics.values.count { $0.indexability.isIndexable }
        if indexable != summary.indexable { out.append("индексируются \(summary.indexable), было \(indexable)") }
        switch (summary.graph, a.pageRank) {
        case (nil, nil): break
        case let (g?, pr?):
            let l = g.leaks, k = pr.leaks
            let off = [l.external - k.external, l.nofollow - k.nofollow, l.notCrawled - k.notCrawled, l.deadEnds - k.deadEnds, l.redirects - k.redirects].map(abs).max()!
            if (g.pages, g.edges, g.iterations) != (pr.graph.nodeCount, pr.graph.from.count, pr.iterations) || off > 1e-9 { out.append("граф: \(g), было \(pr.graph.nodeCount), \(pr.graph.from.count), \(pr.iterations), \(k)") }
        default: out.append("граф есть только у одного")
        }
        return out
    }
}
