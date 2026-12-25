import Foundation

/// Независимые куски работы на нескольких потоках.
enum Parallel {
    static var cores: Int { ProcessInfo.processInfo.activeProcessorCount }

    static func map<T>(_ count: Int, threads: Int, _ body: @Sendable (Int) -> T) -> [T] {
        // Без ошибок и без отмены `collect` не бросает.
        try! collect(count, threads: threads, cancellable: false, {}) { _, i, out in out.append(body(i)) }
    }

    /// То, что дописал каждый кусок, – подряд по порядку кусков, какой бы поток их ни взял. Работник и отмена – как у `run`.
    static func collect<W, T>(_ count: Int, threads: Int = cores, cancellable: Bool = true, _ make: @Sendable () throws -> W,
                              _ body: @Sendable (W, Int, inout [T]) throws -> Void) throws -> [T] {
        try run(count, threads: threads, cancellable: cancellable, { Collector<W, T>(try make()) }) { c, i in
            var items: [T] = []
            try body(c.worker, i, &items)
            c.chunks.append((i, items))
        }.flatMap(\.chunks).sorted { $0.0 < $1.0 }.flatMap(\.1)
    }

    private final class Collector<W, T> {
        let worker: W
        var chunks: [(Int, [T])] = []
        init(_ worker: W) { self.worker = worker }
    }

    /// Проход по таблице со всеми id от 0 до `last`: кусок – диапазон id, запрос – с условием `id >= ? AND id < ?`.
    static func run<W>(ids last: Int, atLeast: Int = 500, threads: Int = cores, _ make: @Sendable () throws -> W,
                       _ body: @Sendable (W, Range<Int>) throws -> Void) throws -> [W] {
        let size = idChunk(last, atLeast: atLeast)
        return try run(last / size + 1, threads: threads, make) { try body($0, $1 * size..<($1 + 1) * size) }
    }

    /// То же со сборкой по порядку id.
    static func collect<W, T>(ids last: Int, atLeast: Int = 500, threads: Int = cores, _ make: @Sendable () throws -> W,
                              _ body: @Sendable (W, Range<Int>, inout [T]) throws -> Void) throws -> [T] {
        let size = idChunk(last, atLeast: atLeast)
        return try collect(last / size + 1, threads: threads, make) { try body($0, $1 * size..<($1 + 1) * size, &$2) }
    }

    /// Сколько id в куске: до 256 кусков на обход, но не мельче `atLeast`. Подобрано замерами, одно для анализа, таблиц, графа и сравнения:
    /// после правки – `seopars-bench analyze`, `read`, `graph` и `compare`.
    private static func idChunk(_ last: Int, atLeast: Int = 500) -> Int { max(atLeast, last / 256 + 1) }

    /// Каждый поток получает своего работника от `make` (соединение с файлом, счётчики) и берёт следующий свободный кусок.
    /// Первая ошибка останавливает всех, отмена задачи – тоже, на границе куска.
    static func run<W>(_ count: Int, threads: Int, cancellable: Bool = true, _ make: @Sendable () throws -> W,
                       _ body: @Sendable (W, Int) throws -> Void) throws -> [W] {
        try withUnsafeCurrentTask { task in
            // В потоках `concurrentPerform` задачи нет, а спросить об отмене эту можно из любого.
            nonisolated(unsafe) let task = cancellable ? task : nil
            let lock = NSLock()
            nonisolated(unsafe) var next = 0
            nonisolated(unsafe) var failure: (any Error)?
            nonisolated(unsafe) var workers: [W] = []
            DispatchQueue.concurrentPerform(iterations: max(1, min(threads, count))) { _ in
                do {
                    let w = try make()
                    while true {
                        let i = lock.withLock { () -> Int in
                            defer { next += 1 }
                            return failure == nil ? next : count
                        }
                        guard i < count else { break }
                        if task?.isCancelled == true { throw CancellationError() }
                        try autoreleasepool { try body(w, i) }
                    }
                    lock.withLock { workers.append(w) }
                } catch {
                    lock.withLock { failure = failure ?? error }
                }
            }
            if let failure { throw failure }
            return workers
        }
    }
}

/// Анализ обхода по файлу формата v2 (P-430, P-431): страницы и ссылки в памяти не лежат. Образец, с которым его сверяют
/// тесты, – `CrawlAnalyzer.analyze` в Tests/SEOparsCoreTests/MemoryAnalyzer.swift.
/// Правила страницы общие – `PageRules`, результаты – `CrawlResults`, устройство – docs/SCALE-PLAN-2026-12-09.md, «Анализ по файлу».
public enum StoreAnalyzer {
    /// Поднять, если меняется смысл проверок, `PageFlags` или колонок результатов: сохранённые в файлах обхода результаты устареют.
    static let rulesVersion = 3
    /// Новая или переименованная проверка меняет отметку сама.
    static let rules = "\(rulesVersion).\(SchemaV2.key(IssueID.allCases.map(\.rawValue).joined(separator: ",")) ?? 0)"

    /// Считает результаты и сохраняет их в файл обхода. Файл, который менять нельзя, анализируется так же, результаты тогда
    /// во временной базе (`CrawlResults.notSaved`).
    ///
    /// Если в файле есть верные результаты с другими порогами, ссылки и граф заново не читаются. Исключение – список
    /// неинформативных анкоров.
    ///
    /// Отмена задачи останавливает расчёт, но не запись: начатая доходит до конца.
    /// - Parameters:
    ///   - thresholds: по умолчанию – из файла.
    ///   - preliminary: обход ещё идёт. Файл не меняется, запись обходчика не ждёт; страницы, записанные во время анализа, в него не входят.
    ///   - fresh: не брать готовые метрики из файла, даже если они верны (для замеров).
    ///   - onStage: название и длительность каждого шага.
    public static func analyze(_ file: URL, thresholds: Thresholds? = nil, preliminary: Bool = false, fresh: Bool = false,
                               threads: Int = ProcessInfo.processInfo.activeProcessorCount,
                               onStage: ((String, Duration) -> Void)? = nil) throws -> CrawlResults {
        try analyze(file, thresholds: thresholds, preliminary: preliminary, fresh: fresh, threads: threads, onStage: onStage, sizes: Sizes()) {}
    }

    /// Размеры кусков. Тесты берут маленькие, чтобы границы кусков прошли по их данным.
    struct Sizes {
        /// Ссылок в куске чтения.
        var links = 250_000
        /// id страниц или адресов в куске чтения, не меньше.
        var ids = 500
        /// Строк в одной транзакции записи.
        var portion = 20_000
    }

    /// `afterPortion` вызывается между транзакциями записи: тест записи, прерванной посередине.
    static func analyze(_ file: URL, thresholds: Thresholds? = nil, preliminary: Bool = false, fresh: Bool = false, threads: Int = 4,
                        onStage: ((String, Duration) -> Void)? = nil, sizes: Sizes, afterPortion: () throws -> Void) throws -> CrawlResults {
        let run = try AnalysisRun(file, thresholds: thresholds, threads: threads, sizes: sizes, onStage: onStage)
        try run.compute(fresh: fresh)
        try Task.checkCancellation()
        var problem = "обход ещё идёт"
        if !preliminary {
            do {
                try run.stage("запись в файл обхода") { try run.write(to: CrawlStore.open(at: file).db, inCrawlFile: true, afterPortion) }
                return try CrawlResults(file: file, summary: run.summary)
            } catch {
                problem = error.localizedDescription
            }
        }
        let temporary = TemporaryFile()
        try run.stage("запись во временную базу") {
            let db = try SQLiteDB(path: temporary.url.path, readOnly: false)
            // Базу после сбоя никто не откроет, беречь её незачем.
            try db.exec("PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF")
            try run.write(to: db, inCrawlFile: false) {}
        }
        return try CrawlResults(file: file, summary: run.summary, temporary: temporary, notSaved: problem)
    }
}

/// Большой кусок памяти прямо у системы, заполнен нулями. Освобождённое через malloc остаётся за процессом, и следующий шаг
/// анализа добавлял бы свою память к памяти прошлого: на 500 тысячах страниц – 570 МБ вместо 330.
final class SystemMemory: @unchecked Sendable {
    let bytes: UnsafeMutableRawBufferPointer

    init(byteCount: Int) {
        let size = max(1, byteCount)
        guard let p = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), p != MAP_FAILED else { fatalError("Не хватило памяти: \(size) байт") }
        bytes = UnsafeMutableRawBufferPointer(start: p, count: size)
    }
    deinit { munmap(bytes.baseAddress, bytes.count) }
}

/// Массив постоянного размера, который заполняют несколько потоков: каждый – свои ячейки.
final class Slots<T>: @unchecked Sendable {
    private let memory: SystemMemory
    private let p: UnsafeMutableBufferPointer<T>
    init(_ count: Int, _ value: T) {
        memory = SystemMemory(byteCount: count * MemoryLayout<T>.stride)
        p = UnsafeMutableBufferPointer(rebasing: memory.bytes.bindMemory(to: T.self).prefix(count))
        p.initialize(repeating: value)
    }
    deinit { p.deinitialize() }
    var count: Int { p.count }
    subscript(i: Int) -> T {
        get { p[i] }
        _modify { yield &p[i] }
    }
}

/// То, что нужно от страницы при разборе ссылок: 16 байт.
private struct LightPage {
    var id: Int32
    var redirectTo: Int32
    var status: Int16
    var state: PageState
    var isContent, noindex, nofollow, isClosed: Bool

    var response: TargetResponse { TargetResponse(state: state, status: Int(status), isClosed: isClosed) }
}

/// `PageMetrics` без массивов; -1 – значения нет.
private struct Metric {
    var depth: Int32 = -1, inlinks: Int32 = 0, uniqueInlinks: Int32 = 0, outInternal: Int32 = 0, outExternal: Int32 = 0
    var brokenOutlinks: Int32 = 0, redirectOutlinks: Int32 = 0, nofollowOutlinks: Int32 = 0, outDegree: Int32 = 0
    var canonical: Int32 = -1, rank: Int32 = -1, nearPage: Int32 = -1, nearPercent: Int32 = -1
    var weight = 0.0
    var flags: PageFlags = []
    var indexability = Indexability.indexable
}

/// Рёбра графа блоками по 4 МБ: общий массив рос бы удвоением, и в пике память занимали бы обе копии.
final class EdgeBlocks {
    private var blocks: [SystemMemory] = []
    private var free = UnsafeMutableBufferPointer<UInt32>(start: nil, count: 0)

    /// Место подряд под `n` рёбер.
    func room(_ n: Int) -> UnsafeMutablePointer<UInt32> {
        if n > free.count || blocks.isEmpty {
            blocks.append(SystemMemory(byteCount: max(n, 1 << 20) * 4))
            free = blocks.last!.bytes.bindMemory(to: UInt32.self)
        }
        return free.baseAddress!
    }
    func commit(_ n: Int) { free = UnsafeMutableBufferPointer(rebasing: free[n...]) }
}

/// Потоки внутри шага только читают поля, а пишут в `Slots` – каждый в свои ячейки.
private final class AnalysisRun: @unchecked Sendable {
    private let path: String
    private let store: CrawlStore
    private let config: CrawlConfig
    private let startId: Int32?
    private let threads: Int
    private let sizes: StoreAnalyzer.Sizes
    private let onStage: ((String, Duration) -> Void)?
    /// Колонки `pages`, которых в файле нет: он сделан версией старше и открыт только для чтения.
    private let missing: Set<String>
    private(set) var summary: AnalysisSummary

    private var pages: [LightPage] = []
    /// id URL → номер страницы в `pages`, -1 – не загружалась.
    private var pageOfURL: [Int32] = []
    private var metrics = Slots<Metric>(0, Metric())
    /// Проблемы страницы – биты по порядку `IssueID.allCases`.
    private var issues = Slots<SIMD2<UInt64>>(0, .zero)
    private var redirects: [(id: Int32, info: RedirectInfo)] = []

    private var t: Thresholds { summary.thresholds }
    private var isSpider: Bool { config.mode == .spider }

    init(_ file: URL, thresholds: Thresholds?, threads: Int, sizes: StoreAnalyzer.Sizes, onStage: ((String, Duration) -> Void)?) throws {
        path = file.path
        store = try CrawlStore.open(at: file, readOnly: true)
        config = try store.config()
        startId = try store.startId()
        self.threads = max(1, threads)
        self.sizes = sizes
        self.onStage = onStage
        missing = Set(try SchemaV2.missingColumns(store.db).map(\.0))
        summary = AnalysisSummary(source: try .init(store.db), thresholds: thresholds ?? config.thresholds)
    }

    func stage<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let start = ContinuousClock.now
        defer { onStage?(name, .now - start) }
        return try body()
    }

    func compute(fresh: Bool) throws {
        // Сначала страницы, потом последняя ссылка: страница и её ссылки пишутся одной транзакцией, поэтому у прочитанных страниц
        // ссылки на месте, даже если обходчик дописывает файл.
        try stage("страницы") { try loadPages() }
        if let saved = try fresh ? nil : stage("готовые метрики", { try loadMetrics() }) {
            if saved.thresholds.nearDuplicateIndexableOnly != t.nearDuplicateIndexableOnly { try stage("дубли и почти дубли") { try texts() } }
        } else {
            try linksAndGraph()
            try stage("дубли и почти дубли") { try texts() }
        }
        try stage("проверки страниц") { try checks() }
    }

    // MARK: - Чтение кусками

    /// Соединение потока и запрос к нему.
    private final class Reader {
        let db: SQLiteDB
        let rows: Statement
        init(_ path: String, _ sql: String) throws {
            db = try SQLiteDB(path: path, readOnly: true)
            rows = try db.prepare(sql)
        }
    }

    /// Читает строки таблицы по порядку id на всех потоках. `sql` – с условием `id >= ? AND id < ?`.
    private func read<Output>(_ sql: String, upTo last: Int, make: @Sendable (Statement) throws -> Output?) throws -> [Output] {
        try Parallel.collect(ids: last, atLeast: sizes.ids, threads: threads, { try Reader(path, sql) }) { r, ids, out in
            r.rows.bind(ids.lowerBound, ids.upperBound)
            while try r.rows.step() { if let x = try make(r.rows) { out.append(x) } }
            // Без открытого запроса читатель не держит снимок файла, и -wal не растёт.
            r.rows.reset()
        }
    }

    private func column(_ name: String) -> String { missing.contains(name) ? "NULL AS \(name)" : name }
    private func lastId(_ table: String) throws -> Int {
        let st = try store.db.prepare("SELECT MAX(id) FROM \(table)")
        return try st.step() ? st.int(0) : 0
    }
    private func page(_ url: Int32) -> Int32 { url >= 0 && Int(url) < pageOfURL.count ? pageOfURL[Int(url)] : -1 }

    private func loadPages() throws {
        pages = try read("SELECT id, redirect_to, status, state, word_count IS NOT NULL, noindex, nofollow, \(SchemaV2.isClosedByRobots(missing: missing)) "
                         + "FROM pages WHERE id >= ? AND id < ? ORDER BY id", upTo: try lastId("pages")) { r in
            guard let state = r.string(3).flatMap(PageState.init(rawValue:)) else {
                throw StoreError(description: "В файле обхода повреждена запись страницы \(r.int(0))")
            }
            let status = Int16(truncatingIfNeeded: r.int(2))
            return LightPage(id: Int32(r.int(0)), redirectTo: r.isNull(1) ? -1 : Int32(r.int(1)), status: status, state: state,
                             isContent: status == 200 && r.int(4) != 0, noindex: r.int(5) != 0, nofollow: r.int(6) != 0, isClosed: r.int(7) != 0)
        }
        pageOfURL = [Int32](repeating: -1, count: max(try lastId("urls"), Int(pages.last?.id ?? -1)) + 1)
        for (i, p) in pages.enumerated() { pageOfURL[Int(p.id)] = Int32(i) }
        summary.source.pages = pages.count
        resetMetrics()
    }

    private func resetMetrics() {
        metrics = Slots(pages.count, Metric())
        // У страниц без ссылок это и есть ответ, у остальных уточнит canonical.
        for (i, p) in pages.enumerated() { metrics[i].indexability = Self.indexability(p, canonical: -1) }
    }

    /// Метрики прошлого анализа, если с тех пор сменились только пороги. Отметка и таблицы – одним снимком: между ними мог записать
    /// результаты другой анализ.
    private func loadMetrics() throws -> AnalysisSummary? {
        try store.db.exec("BEGIN")
        defer { try? store.db.exec("COMMIT") }
        guard let saved = try CrawlResults.savedSummary(store), saved.source.pages == pages.count,
              saved.thresholds.nonDescriptiveAnchors == t.nonDescriptiveAnchors else { return nil }
        summary.graph = saved.graph
        let st = try store.db.prepare("""
            SELECT id, depth, inlinks, unique_inlinks, out_internal, out_external, broken_outlinks, redirect_outlinks, nofollow_outlinks, out_degree,
            canonical_target, weight_rank, near_page, near_percent, weight, flags, indexability FROM metrics
            """)
        while try st.step() {
            let i = page(Int32(st.int(0)))
            guard i >= 0 else { continue }
            func n(_ c: Int32) -> Int32 { st.isNull(c) ? -1 : Int32(st.int(c)) }
            metrics[Int(i)] = Metric(depth: n(1), inlinks: n(2), uniqueInlinks: n(3), outInternal: n(4), outExternal: n(5), brokenOutlinks: n(6),
                                     redirectOutlinks: n(7), nofollowOutlinks: n(8), outDegree: n(9), canonical: n(10), rank: n(11), nearPage: n(12),
                                     nearPercent: n(13), weight: st.double(14), flags: PageFlags(rawValue: UInt32(st.int(15))),
                                     indexability: Indexability(code: st.string(16) ?? "", status: Int(pages[Int(i)].status)))
        }
        let rs = try store.db.prepare("SELECT id, final_id, final_url, final_status, hops, loop FROM redirects ORDER BY id")
        while try rs.step() { redirects.append((Int32(rs.int(0)), CrawlResults.redirect(rs, 1))) }
        return saved
    }

    // MARK: - Ссылки и граф

    /// Что нужно потокам, читающим `links`.
    private struct Graph {
        /// Ребро не передаёт вес: nofollow или та же цель уже есть короче.
        static let weightless: UInt32 = 1 << 31

        let addresses: [LinkChecks.Address]
        /// Узел графа веса: сама страница или конец цепочки редиректов, -1 – вес теряется.
        var node: [Int32]
        /// Шагов редиректа до узла.
        var hops: [UInt8]
        /// Узел → номер страницы.
        var pageOfNode: [Int32] = []

        /// По странице: её рёбра – номера страниц-целей без повторов – и то, из чего складываются потери веса.
        let edges: Slots<UnsafeMutablePointer<UInt32>?>
        let edgeCount: Slots<Int32>
        let out: Slots<(external: Int32, nofollow: Int32, lost: Int32, redirectLoss: Double)>
    }

    private func linksAndGraph() throws {
        let ends = redirectEnds()
        try stage("sitemap и редиректы") {
            try markSitemap()
            try describeRedirects(ends)
        }
        let addresses = try stage("адреса") {
            try read("SELECT id, url FROM urls WHERE id >= ? AND id < ? ORDER BY id", upTo: pageOfURL.count - 1) { r in (r.int(0), LinkChecks.Address(r.string(1) ?? "")) }
        }
        var byId = [LinkChecks.Address](repeating: LinkChecks.Address(""), count: pageOfURL.count)
        for (id, a) in addresses where id < byId.count { byId[id] = a }

        var g = Graph(addresses: byId, node: [Int32](repeating: -1, count: pages.count), hops: [UInt8](repeating: 0, count: pages.count),
                      edges: Slots(pages.count, nil), edgeCount: Slots(pages.count, 0), out: Slots(pages.count, (0, 0, 0, 0)))
        if isSpider {
            for (i, p) in pages.enumerated() where !p.response.isRedirect {
                g.node[i] = Int32(g.pageOfNode.count)
                g.pageOfNode.append(Int32(i))
            }
            for (i, end) in ends where !pages[Int(end.last)].response.isRedirect {
                g.node[Int(i)] = g.node[Int(end.last)]
                g.hops[Int(i)] = UInt8(min(255, end.hops))
            }
        }

        let last = try store.lastLinkRow()
        summary.source.lastLink = last
        // Рёбра живут, пока живы `scans`.
        var scans = try stage("ссылки") { try scan(g, last: last, bySource: false) }
        if scans == nil {
            // Обходчик пишет ссылки страницы подряд, и так устроены все файлы. Если нет – медленнее, по индексу источника.
            resetMetrics()
            try markSitemap()
            try describeRedirects(ends)
            scans = try stage("ссылки не подряд") { try scan(g, last: last, bySource: true) }
        }
        withExtendedLifetime(scans) {
            merge(scans ?? [])
            if isSpider {
                stage("глубина") { depth(g) }
                stage("вес") { weight(g) }
            }
        }
    }

    /// Номер страницы-редиректа → номер последней страницы цепочки.
    private func redirectEnds() -> [(Int32, (last: Int32, hops: Int, loop: Bool))] {
        pages.indices.filter { pages[$0].response.isRedirect }.map { i in
            (Int32(i), CrawlAnalyzer.followRedirects(from: Int32(i), next: { let n = self.page(self.pages[Int($0)].redirectTo); return n < 0 ? nil : n },
                                                     isRedirect: { self.pages[Int($0)].response.isRedirect }))
        }
    }

    private func describeRedirects(_ ends: [(Int32, (last: Int32, hops: Int, loop: Bool))]) throws {
        let st = try store.db.prepare("SELECT redirect_url, url FROM pages JOIN urls USING(id) WHERE id = ?")
        redirects = try ends.map { i, end in
            let last = pages[Int(end.last)], redirect = last.response.isRedirect
            _ = try st.bind(last.id).step()
            let status = redirect ? page(last.redirectTo) : end.last
            if end.loop { metrics[Int(i)].flags.insert(.redirectLoop) }
            if end.hops >= 2 { metrics[Int(i)].flags.insert(.redirectChain) }
            return (pages[Int(i)].id, RedirectInfo(finalId: !redirect ? last.id : last.redirectTo < 0 ? nil : last.redirectTo,
                                                   finalURL: (redirect ? st.string(0) : nil) ?? st.string(1) ?? "",
                                                   finalStatus: status < 0 ? 0 : Int(pages[Int(status)].status), hops: end.hops, loop: end.loop))
        }
    }

    private func markSitemap() throws {
        func mark(_ sql: String, _ flag: PageFlags) throws {
            let st = try store.db.prepare(sql)
            while try st.step() {
                let i = page(Int32(st.int(0)))
                if i >= 0 { metrics[Int(i)].flags.insert(flag) }
            }
        }
        try mark("SELECT id FROM sitemap", .inSitemap)
        try mark("SELECT id FROM sitemap_files GROUP BY id HAVING COUNT(*) > 1", .inSeveralSitemaps)
    }

    /// Один проход по `links` на всех потоках. nil – ссылки одной страницы лежат не подряд, результат неверен.
    private func scan(_ g: Graph, last: Int, bySource: Bool) throws -> [LinkScan]? {
        let end = bySource ? pageOfURL.count : last
        let size = max(1, bySource ? end / 256 : sizes.links)
        let scans = try Parallel.run(end / size + 1, threads: threads, {
            try LinkScan(path, bySource: bySource, pages: pages, pageOfURL: pageOfURL, graph: g, metrics: metrics, checks: LinkChecks(t))
        }) { try $0.read(($1 * size)..<(($1 + 1) * size)) }
        var seen = [Bool](repeating: false, count: pages.count)
        for s in scans {
            for p in s.finished {
                if seen[Int(p)] { return nil }
                seen[Int(p)] = true
            }
        }
        return scans
    }

    private func merge(_ scans: [LinkScan]) {
        for s in scans {
            for i in pages.indices {
                metrics[i].inlinks += s.inlinks[i]
                metrics[i].uniqueInlinks += s.uniqueInlinks[i]
                metrics[i].flags.formUnion(PageFlags(rawValue: UInt32(s.inlinkFlags[i]) << 8))
            }
        }
        // Обратная ссылка hreflang – по отсортированным парам «страница – цель».
        let pairs = scans.flatMap(\.hreflang).sorted()
        func has(_ pair: UInt64) -> Bool {
            var low = 0, high = pairs.count
            while low < high {
                let mid = (low + high) / 2
                if pairs[mid] < pair { low = mid + 1 } else { high = mid }
            }
            return low < pairs.count && pairs[low] == pair
        }
        for pair in pairs where pages[Int(pair & 0xffff_ffff)].isContent && !has(pair << 32 | pair >> 32) {
            metrics[Int(pair >> 32)].flags.insert(.hreflangNoReturn)
        }
    }

    /// Кратчайший путь по ссылкам от стартовой страницы, обход в ширину.
    private func depth(_ g: Graph) {
        guard let start = startId.map(page), start >= 0 else { return }
        metrics[Int(start)].depth = 0
        var queue = [start]
        queue.reserveCapacity(pages.count)
        var head = 0
        while head < queue.count {
            let cur = Int(queue[head])
            head += 1
            let next = metrics[cur].depth + 1
            for k in 0..<Int(g.edgeCount[cur]) {
                let t = Int(g.edges[cur]![k] & ~Graph.weightless)
                if metrics[t].depth < 0 {
                    metrics[t].depth = next
                    queue.append(Int32(t))
                }
            }
        }
    }

    /// Внутренний PageRank (P-18) по тем же рёбрам. Источники – по возрастанию, поэтому веса до бита как у `PageRank.run`; второго массива
    /// рёбер, по целям, не нужно: на 500 тысячах страниц `/gen/` это ещё 160 МБ.
    private func weight(_ g: Graph) {
        let n = g.pageOfNode.count
        let degree = g.pageOfNode.map { metrics[Int($0)].outDegree }
        let factor = g.hops.map { PageRank.hopFactor[Int($0)] }
        let (pr, iterations) = PageRank.iterate(outDegree: degree) { share, next in
            g.node.withUnsafeBufferPointer { node in
                factor.withUnsafeBufferPointer { factor in
                    for s in 0..<n {
                        let p = Int(g.pageOfNode[s])
                        guard let e = g.edges[p] else { continue }
                        for k in 0..<Int(g.edgeCount[p]) where e[k] & Graph.weightless == 0 {
                            let t = Int(e[k])
                            next[Int(node[t])] += share[s] * factor[t]
                        }
                    }
                }
            }
        }
        let weight = pr.map { $0 * Double(n) }
        let rank = PageRank.ranks(weight)
        var leaks = WeightLeaks(), edges = 0
        for s in 0..<n {
            let p = Int(g.pageOfNode[s]), o = g.out[p]
            metrics[p].weight = weight[s]
            metrics[p].rank = rank[s]
            leaks.add(pr[s], outDegree: degree[s], external: o.external, nofollow: o.nofollow, lost: o.lost, redirectLoss: o.redirectLoss)
            edges += Int(degree[s] - o.external - o.nofollow - o.lost)
        }
        summary.graph = .init(pages: n, edges: edges, iterations: iterations, leaks: leaks)
    }

    /// Поток, читающий ссылки. Итог страницы готов, когда её ссылки кончились: обходчик пишет их подряд.
    private final class LinkScan {
        private let rows: Statement
        private let previous: Statement
        private let bySource: Bool
        private let pages: [LightPage]
        private let pageOfURL: [Int32]
        private let g: Graph
        private let metrics: Slots<Metric>
        private let checks: LinkChecks

        /// Прочитанные страницы: страница дважды – ссылки лежали не подряд.
        private(set) var finished: [Int32] = []
        /// По цели. Флаги – биты `PageFlags`, сдвинутые на 8.
        let inlinks, uniqueInlinks: Slots<Int32>
        let inlinkFlags: Slots<UInt8>
        /// «Страница – цель» по номерам страниц.
        private(set) var hreflang: [UInt64] = []

        private let edges = EdgeBlocks()
        private var anchors = LinkChecks.KnownAnchors()
        private var weightTargets = OutTargets()

        // Текущая страница.
        private var page = -1
        private var source: Int32 = -1
        private var sourceAddress = LinkChecks.Address("")
        private var m = Metric()
        /// Цели ссылок на другие адреса: id и признаки, чтобы сортировка собрала повторы.
        private var targets: [UInt64] = []
        private var redirectTargets: [Int32] = [], canonicals: [Int32] = [], hreflangTargets: [Int32] = []
        private static let external: UInt64 = 1, followed: UInt64 = 2, passesWeight: UInt64 = 4

        init(_ path: String, bySource: Bool, pages: [LightPage], pageOfURL: [Int32], graph: Graph, metrics: Slots<Metric>, checks: LinkChecks) throws {
            let db = try SQLiteDB(path: path, readOnly: true)
            rows = try db.prepare("SELECT source, target, anchor, rel, kind, external, rowid FROM links WHERE "
                + (bySource ? "source >= ? AND source < ? ORDER BY source, rowid" : "rowid > ? ORDER BY rowid"))
            previous = try db.prepare("SELECT source FROM links WHERE rowid <= ? ORDER BY rowid DESC LIMIT 1")
            (self.bySource, self.pages, self.pageOfURL) = (bySource, pages, pageOfURL)
            (g, self.metrics, self.checks) = (graph, metrics, checks)
            inlinks = Slots(pages.count, 0)
            uniqueInlinks = Slots(pages.count, 0)
            inlinkFlags = Slots(pages.count, 0)
        }

        private func page(_ url: Int32) -> Int { url >= 0 && Int(url) < pageOfURL.count ? Int(pageOfURL[Int(url)]) : -1 }

        /// Страницы, чьи ссылки начались в этом куске – по rowid (`range.lowerBound` не входит, `upperBound` входит) или по источнику.
        func read(_ range: Range<Int>) throws {
            var skipped: Int32 = -1
            if bySource {
                rows.bind(range.lowerBound, range.upperBound)
            } else {
                rows.bind(range.lowerBound)
                previous.bind(range.lowerBound)
                if try previous.step() { skipped = Int32(previous.int(0)) }
                previous.reset()
            }
            source = -1
            while try rows.step() {
                let row = rows.int(6), s = Int32(rows.int(0))
                if s != source {
                    // Хвост страницы, начатой в прошлом куске.
                    if source < 0, s == skipped { continue }
                    if source >= 0 { finish() }
                    source = -1
                    if !bySource, row > range.upperBound { break }
                    begin(s)
                }
                if page >= 0 { link() }
            }
            if source >= 0 { finish() }
            rows.reset()
        }

        private func begin(_ s: Int32) {
            source = s
            // Страницы нет среди прочитанных: обходчик записал её уже после них.
            page = page(s)
            guard page >= 0 else { return }
            sourceAddress = address(s)
            m = metrics[page]
            targets.removeAll(keepingCapacity: true)
            redirectTargets.removeAll(keepingCapacity: true)
            canonicals.removeAll(keepingCapacity: true)
            hreflangTargets.removeAll(keepingCapacity: true)
        }

        private func address(_ id: Int32) -> LinkChecks.Address {
            id >= 0 && Int(id) < g.addresses.count ? g.addresses[Int(id)] : LinkChecks.Address("")
        }

        private func link() {
            let target = Int32(rows.int(1)), external = rows.int(5) != 0
            switch LinkKind(rawValue: UInt8(rows.int(4))) ?? .anchor {
            case .canonical: canonicals.append(target)
            case .redirect: if !external { redirectTargets.append(target) }
            case .hreflang: hreflangTargets.append(target)
            case .anchor, .image:
                let rel = RelFlags(rawValue: UInt8(rows.int(3))), toSelf = target == source
                m.flags.rawValue |= UInt32(checks.mask(rel: rel, external: external, toSelf: toSelf, source: sourceAddress, target: address(target),
                                                       anchor: rows.bytes(2), &anchors))
                let key = UInt64(UInt32(bitPattern: target)) << 8
                if external {
                    m.outExternal += 1
                    if !toSelf { targets.append(key | Self.external) }
                    return
                }
                m.outInternal += 1
                if rel.contains(.nofollow) { m.nofollowOutlinks += 1 }
                let p = page(target)
                if !toSelf {
                    m.flags.insert(.linksToOthers)
                    targets.append(key | (rel.contains(.nofollow) ? 0 : Self.followed) | (rel.passesWeight ? Self.passesWeight : 0))
                    if p >= 0 { inlinks[p] += 1 }
                }
                if p >= 0 {
                    let r = pages[p].response
                    if r.isBroken { m.brokenOutlinks += 1 } else if r.isRedirect { m.redirectOutlinks += 1 }
                }
            }
        }

        private func finish() {
            guard page >= 0 else { return }
            let p = pages[page]
            canonical(p)
            hreflang(p)
            let indexable = m.indexability.isIndexable

            // Рёбра: сначала все – без веса, затем отмечаются те, по которым он идёт.
            let node = g.node[page]
            let e = edges.room(targets.count + redirectTargets.count)
            var count = 0
            weightTargets.reset()
            targets.sort()
            var i = 0
            while i < targets.count {
                let target = Int32(truncatingIfNeeded: targets[i] >> 8)
                var bits = targets[i]
                i += 1
                while i < targets.count, targets[i] >> 8 == bits >> 8 {
                    bits |= targets[i]
                    i += 1
                }
                let external = bits & Self.external != 0, t = external ? -1 : page(target)
                let tag = Int32(count)
                if t >= 0 {
                    uniqueInlinks[t] += 1
                    let flags: PageFlags = [bits & Self.followed != 0 ? .followedInlink : [], indexable ? .indexableInlink : []]
                    inlinkFlags[t] |= UInt8(flags.rawValue >> 8)
                    e[count] = UInt32(t) | Graph.weightless
                    count += 1
                }
                guard node >= 0 else { continue }
                let to = t >= 0 ? g.node[t] : -1
                if external {
                    weightTargets.add(.init(key: target, node: -1, kind: .external, hops: 0, tag: tag))
                } else if to >= 0 {
                    if to == node { continue }  // ссылка на себя через редирект
                    let follow = !p.nofollow && bits & Self.passesWeight != 0
                    weightTargets.add(.init(key: pages[Int(g.pageOfNode[Int(to)])].id, node: to, kind: follow ? .follow : .nofollow, hops: g.hops[t], tag: tag))
                } else {
                    weightTargets.add(.init(key: target, node: -1, kind: .lost, hops: 0, tag: tag))
                }
            }
            if node >= 0 {
                weightTargets.finish()
                for t in weightTargets.unique where t.kind == .follow { e[Int(t.tag)] &= ~Graph.weightless }
                m.outDegree = Int32(weightTargets.unique.count)
                g.out[page] = (weightTargets.external, weightTargets.nofollow, weightTargets.lost, weightTargets.redirectLoss)
            }
            for target in redirectTargets {
                let t = page(target)
                if t >= 0 {
                    e[count] = UInt32(t) | Graph.weightless
                    count += 1
                }
            }
            edges.commit(count)
            g.edges[page] = e
            g.edgeCount[page] = Int32(count)
            metrics[page] = m
            finished.append(Int32(page))
        }

        private func canonical(_ p: LightPage) {
            if let first = canonicals.first {
                m.canonical = first
                if canonicals.count > 1 { m.flags.insert(.severalCanonicals) }
                if canonicals.contains(where: { $0 != first }) { m.flags.insert(.differentCanonicals) }
                let t = page(first)
                if first != p.id, t >= 0, pages[t].response.isWrongForCanonical { m.flags.insert(.wrongCanonicalTarget) }
            }
            m.indexability = AnalysisRun.indexability(p, canonical: m.canonical)
        }

        private func hreflang(_ p: LightPage) {
            guard !hreflangTargets.isEmpty else { return }
            m.flags.insert(.hreflangLinks)
            for target in hreflangTargets {
                if target == p.id { m.flags.insert(.hreflangSelf) }
                let t = page(target)
                guard t >= 0 else { continue }
                if pages[t].response.isWrongForHreflang { m.flags.insert(.wrongHreflangTarget) }
                if target != p.id { hreflang.append(UInt64(page) << 32 | UInt64(t)) }
            }
        }
    }

    private static func indexability(_ p: LightPage, canonical: Int32) -> Indexability {
        CrawlAnalyzer.indexability(p.response, noindex: p.noindex, canonicalized: canonical >= 0 && canonical != p.id)
    }

    // MARK: - Дубли

    /// Дубли среди индексируемых страниц с контентом – по ключам, посчитанным при записи (`SchemaV2.key`), почти дубли – по подписям,
    /// битые якоря – по якорям цели.
    private func texts() throws {
        let flags: [PageFlags] = [.titleDuplicate, .descriptionDuplicate, .h1Duplicate, .h2Duplicate, .urlDuplicate, .contentDuplicate]
        let keys = flags.map { _ in Slots<UInt64>(pages.count, 0) }
        // Место страницы в поиске почти дублей.
        var slots = [Int32](repeating: -1, count: pages.count)
        var candidates: [Int32] = []
        if !missing.contains("text_sketch") {
            for (i, p) in pages.enumerated() where p.isContent && (!t.nearDuplicateIndexableOnly || metrics[i].indexability.isIndexable) {
                slots[i] = Int32(candidates.count)
                candidates.append(p.id)
            }
        }
        let search = NearDuplicateSearch(ids: candidates)
        let slotOf = slots
        _ = try Parallel.run(ids: Int(pages.last?.id ?? -1), atLeast: sizes.ids, threads: threads, {
            try TextReader(path, fragments: !missing.contains("fragment_links"), sketch: column("text_sketch"), links: column("fragment_links"))
        }) { r, ids in
            r.rows.bind(ids.lowerBound, ids.upperBound)
            while try r.rows.step() {
                let i = Int(page(Int32(r.rows.int(0))))
                guard i >= 0 else { continue }
                let hash = NearDuplicateSearch.hash(r.rows.string(6) ?? "")
                if metrics[i].indexability.isIndexable {
                    for k in 0..<5 { keys[k][i] = UInt64(bitPattern: Int64(r.rows.int(Int32(k + 1)))) }
                    if r.rows.int(7) > 0, !r.rows.bytes(6).isEmpty { keys[5][i] = hash }
                }
                let sketch = r.rows.bytes(8)
                if slotOf[i] >= 0, sketch.count == TextSketch.size { search.set(Int(slotOf[i]), hash: hash, sketch: UnsafeRawBufferPointer(sketch)) }
                if let links = r.rows.data(9), try r.anchors?.hasBroken(links) == true { metrics[i].flags.insert(.brokenAnchors) }
            }
            r.rows.reset()
        }
        // У каждого потока свой флаг, но слово на страницу общее, поэтому потоки только ищут.
        let found = Parallel.map(keys.count, threads: threads) { k in
            let list = pages.indices.filter { keys[k][$0] != 0 }.map { (key: keys[k][$0], page: Int32($0)) }.sorted { $0.key < $1.key }
            return list.indices.filter { ($0 > 0 && list[$0 - 1].key == list[$0].key) || ($0 + 1 < list.count && list[$0 + 1].key == list[$0].key) }.map { list[$0].page }
        }
        for (flag, list) in zip(flags, found) { for i in list { metrics[Int(i)].flags.insert(flag) } }
        for (i, slot) in slots.enumerated() where slot < 0 { (metrics[i].nearPage, metrics[i].nearPercent) = (-1, -1) }
        // Почти все страницы шаблонного сайта в одних корзинах: память потока – 32 байта на страницу, поэтому потоков не больше четырёх.
        for (id, near) in zip(candidates, search.find(threads: min(4, threads))) {
            let i = Int(page(id))
            (metrics[i].nearPage, metrics[i].nearPercent) = (near?.page ?? -1, near.map { Int32($0.percent) } ?? -1)
        }
    }

    private final class TextReader {
        let rows: Statement
        let anchors: AnchorReader?

        init(_ path: String, fragments: Bool, sketch: String, links: String) throws {
            let db = try SQLiteDB(path: path, readOnly: true)
            rows = try db.prepare("""
                SELECT id, title_key, description_key, h1_key, h2_key, url_key, content_hash, word_count, \(sketch), \(links)
                FROM pages WHERE id >= ? AND id < ? AND status = 200 AND word_count IS NOT NULL ORDER BY id
                """)
            anchors = try fragments ? AnchorReader(db) : nil
        }
    }

    // MARK: - Проверки

    private func checks() throws {
        issues = Slots(pages.count, .zero)
        let rules = PageRules(t: t, isSpider: isSpider, startId: startId, sitemapLoaded: summary.source.sitemap > 0)
        let columns = ["id", "state", "status", "response_ms", "sniffed_html", "word_count", "meta_refresh_valid", "head_breaker", "head_count", "body_count",
                       "title_length", "title_count", "description_length", "description_count", "h1_count", "h1_max_length", "h1_equals_title", "h2", "h2_max_length",
                       "headings", "canonicals", "hreflang", "hreflang_invalid", "images_without_alt", "images_empty_alt", "alt_lengths",
                       "script_only_links", "anchor_targets", "script_count", "total_words", "insecure_resources", "truncated", "schema_faults", "jsonld_errors",
                       "robots_rule"].filter { !missing.contains($0) }
        let index = Dictionary(uniqueKeysWithValues: IssueID.allCases.enumerated().map { ($1, $0) })
        final class Worker {
            let row: NamedRow
            let decoder = JSONDecoder()
            var found: [IssueID] = []
            var counts = [Int](repeating: 0, count: IssueID.allCases.count)
            init(_ st: Statement) { row = NamedRow(st) }
        }
        let workers = try Parallel.run(ids: Int(pages.last?.id ?? -1), atLeast: sizes.ids, threads: threads, {
            Worker(try SQLiteDB(path: path, readOnly: true).prepare("SELECT \(columns.joined(separator: ", ")), url FROM pages LEFT JOIN urls USING(id) "
                + "WHERE id >= ? AND id < ? ORDER BY id"))
        }) { w, ids in
            w.row.st.bind(ids.lowerBound, ids.upperBound)
            while try w.row.st.step() {
                let id = Int32(w.row.int("id") ?? -1), i = Int(page(id))
                guard i >= 0 else { continue }
                w.found.removeAll(keepingCapacity: true)
                rules.issues(try PageFacts(w.row, decoder: w.decoder), id: id, url: w.row.string("url") ?? "", metrics(of: i), metrics[i].flags, into: &w.found)
                for issue in w.found {
                    let k = index[issue]!
                    issues[i][k / 64] |= 1 << UInt64(k % 64)
                    w.counts[k] += 1
                }
            }
            w.row.st.reset()
        }
        for (issue, k) in index { summary.issues[issue.rawValue] = workers.reduce(0) { $0 + $1.counts[k] } }
        summary.indexable = pages.indices.count { metrics[$0].indexability.isIndexable }
    }

    /// То, что нужно правилам страницы.
    private func metrics(of i: Int) -> PageMetrics {
        let s = metrics[i]
        var m = PageMetrics()
        m.depth = s.depth < 0 ? nil : Int(s.depth)
        m.uniqueInlinks = Int(s.uniqueInlinks)
        m.outInternal = Int(s.outInternal)
        m.outExternal = Int(s.outExternal)
        m.brokenOutlinks = Int(s.brokenOutlinks)
        m.redirectOutlinks = Int(s.redirectOutlinks)
        m.nofollowOutlinks = Int(s.nofollowOutlinks)
        m.canonicalTarget = s.canonical < 0 ? nil : s.canonical
        m.indexability = s.indexability
        if s.nearPage >= 0, s.nearPercent >= t.nearDuplicatePercent { m.nearDuplicate = NearDuplicate(page: s.nearPage, percent: Int(s.nearPercent)) }
        return m
    }

    // MARK: - Запись

    /// Новые таблицы пишутся рядом с прежними короткими транзакциями: обходчик или сохранение настроек ждут одну порцию, а не всю запись.
    /// Подмена и отметка – последней транзакцией. Прерванная запись оставляет прежние результаты и лишние таблицы, которые
    /// удалит следующая. Имена новых таблиц у каждой записи свои: если файл анализируют дважды сразу, начатая позже удаляет таблицы
    /// начатой раньше, и та останавливается, а не дописывает в чужие.
    func write(to db: SQLiteDB, inCrawlFile: Bool, _ afterPortion: () throws -> Void) throws {
        let suffix = "_new_" + UUID().uuidString.prefix(8)
        try db.transaction {
            let st = try db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE '%\\_new\\_%' ESCAPE '\\'")
            var left: [String] = []
            while try st.step() { left.append(st.string(0) ?? "") }
            for name in left where SchemaV2.resultTables.contains(where: { name.hasPrefix("\($0)_new_") }) { try db.exec("DROP TABLE \"\(name)\"") }
            try db.exec(SchemaV2.resultsDDL(suffix: suffix))
        }
        /// Вызывать внутри транзакции: до её конца таблицы уже никто не удалит.
        func checkTables() throws {
            guard try db.prepare("SELECT 1 FROM sqlite_master WHERE name = 'metrics\(suffix)'").step() else {
                throw StoreError(description: "Обход одновременно анализируется ещё раз, в файл попадут результаты анализа, начатого последним")
            }
        }
        var written = 0
        func next() throws {
            written += 1
            guard inCrawlFile, written % sizes.portion == 0 else { return }
            try db.exec("COMMIT")
            try afterPortion()
            try db.exec("BEGIN IMMEDIATE")
            try checkTables()
        }
        try db.transaction {
            try checkTables()
            let st = try db.prepare("INSERT INTO metrics\(suffix) VALUES(\(Array(repeating: "?", count: 18).joined(separator: ", ")))")
            for (i, p) in pages.enumerated() {
                let m = metrics[i]
                st.rewind()
                func put(_ c: Int32, _ v: Int32) { if v < 0 { st.setNull(c) } else { st.set(c, Int(v)) } }
                for (c, v) in [p.id, m.depth, m.inlinks, m.uniqueInlinks, m.outInternal, m.outExternal, m.brokenOutlinks, m.redirectOutlinks,
                               m.nofollowOutlinks, m.canonical].enumerated() { put(Int32(c + 1), v) }
                st.set(11, m.indexability.code)
                st.set(12, issues[i][0].nonzeroBitCount + issues[i][1].nonzeroBitCount)
                if m.rank < 0 { st.setNull(13) } else { st.set(13, m.weight) }
                put(14, m.rank)
                put(15, m.outDegree)
                put(16, m.nearPage)
                put(17, m.nearPercent)
                st.set(18, Int(m.flags.rawValue))
                try st.run()
                try next()
            }
            // По порядку ключа таблица только растёт.
            let insert = try db.prepare("INSERT INTO issues\(suffix) VALUES(?, ?)")
            for (k, issue) in IssueID.allCases.enumerated().sorted(by: { $0.element.rawValue < $1.element.rawValue }) where summary.count(issue) > 0 {
                insert.rewind()
                insert.set(1, issue.rawValue)
                for i in pages.indices where issues[i][k / 64] & 1 << UInt64(k % 64) != 0 {
                    insert.rewind()
                    insert.set(2, Int(pages[i].id))
                    try insert.run()
                    try next()
                }
            }
            let rs = try db.prepare("INSERT INTO redirects\(suffix) VALUES(?, ?, ?, ?, ?, ?)")
            for r in redirects {
                try rs.bind(r.id, r.info.finalId, r.info.finalURL, r.info.finalStatus, r.info.hops, r.info.loop).run()
                try next()
            }
        }
        try stage("подмена таблиц") {
            try db.transaction {
                try checkTables()
                for name in SchemaV2.resultTables { try db.exec("DROP TABLE IF EXISTS \(name); ALTER TABLE \(name)\(suffix) RENAME TO \(name)") }
                if inCrawlFile { try db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)").bind(AnalysisSummary.key, try JSONEncoder().encode(summary)).run() }
            }
        }
        // Как после обхода (P-7): копия одного файла без -wal должна быть полной.
        if inCrawlFile { try? db.checkpoint() }
    }
}

extension PageFacts {
    /// Из строки `pages`. Чего SQLite не посчитал при записи – порядок заголовков, относительный canonical,
    /// x-default, длины alt, – берётся из JSON-списков, и только если они есть.
    init(_ r: NamedRow, decoder: JSONDecoder) throws {
        func list<T: Decodable>(_ name: String, _: T.Type) throws -> [T] { try r.data(name).map { try decoder.decode([T].self, from: $0) } ?? [] }
        func int(_ name: String) -> Int { r.int(name) ?? 0 }
        state = r.string("state").flatMap(PageState.init(rawValue:)) ?? .failed
        status = int("status")
        isClosedByRobots = PageRecord.isClosedByRobots(state, rule: r.string("robots_rule"))
        responseMs = int("response_ms")
        sniffedHTML = int("sniffed_html") != 0
        guard status == 200, let words = r.int("word_count") else { return }
        var c = Content()
        c.metaRefresh = int("meta_refresh_valid") != 0
        c.headBroken = r.string("head_breaker") != nil
        (c.headCount, c.bodyCount) = (r.int("head_count"), r.int("body_count"))
        (c.titleLength, c.titleCount) = (int("title_length"), int("title_count"))
        (c.descriptionLength, c.descriptionCount) = (int("description_length"), int("description_count"))
        (c.h1Count, c.h1MaxLength, c.h1EqualsTitle) = (int("h1_count"), int("h1_max_length"), int("h1_equals_title") != 0)
        (c.hasH2, c.h2MaxLength) = (r.string("h2") != nil, int("h2_max_length"))
        c.headings = HeadingFaults(try list("headings", Heading.self))
        let canonicals = try list("canonicals", String.self)
        c.hasCanonicalTag = !canonicals.isEmpty
        c.canonicalRelative = canonicals.contains(where: CrawlAnalyzer.isRelativeURL)
        let hreflang = try list("hreflang", Hreflang.self)
        c.hasHreflang = !hreflang.isEmpty
        c.hreflangInvalid = int("hreflang_invalid") != 0
        c.hreflangXDefault = hreflang.contains(where: \.isXDefault)
        c.words = words
        (c.imagesWithoutAlt, c.imagesEmptyAlt) = (int("images_without_alt"), int("images_empty_alt"))
        c.altMaxLength = try list("alt_lengths", Int.self).max() ?? 0
        c.clientRendered = IssueID.looksClientRendered(scriptOnlyLinks: r.int("script_only_links"), anchorTargets: r.int("anchor_targets"),
                                                       scriptCount: r.int("script_count"), words: r.int("total_words") ?? words)
        c.insecureResources = int("insecure_resources")
        if int("truncated") == 0 {
            c.jsonLDInvalid = try list("jsonld_errors", JSONLDError.self).contains { !$0.reason.isLimit }
            c.schemaFieldMissing = r.string("schema_faults") != nil
        }
        content = c
    }
}

/// Битые якоря страницы по `pages.fragment_links`. Для одного потока.
final class AnchorReader {
    private let target: Statement
    private let decoder = JSONDecoder()
    /// Ответы на последние вопросы «есть ли на странице якорь»: пункты меню с якорями повторяются на каждой странице.
    private var known = [(link: FragmentLink, broken: Bool)?](repeating: nil, count: 1024)

    init(_ db: SQLiteDB) throws {
        target = try db.prepare("""
            SELECT anchor_ids, script_only_links, anchor_targets, script_count, COALESCE(total_words, word_count) FROM pages
            WHERE id = ? AND status = 200 AND word_count IS NOT NULL AND NOT truncated
            """)
    }

    /// `isChecked` – на какие страницы смотреть.
    func hasBroken(_ json: Data, where isChecked: (Int32) -> Bool = { _ in true }) throws -> Bool {
        try decoder.decode([FragmentLink].self, from: json).contains { link in
            guard isChecked(link.target) else { return false }
            let slot = Int(truncatingIfNeeded: UInt(bitPattern: link.hashValue) % 1024)
            if let k = known[slot], k.link == link { return k.broken }
            let broken = try isBroken(link)
            known[slot] = (link, broken)
            return broken
        }
    }

    /// То же, что `PageAnchors.isBroken`, по колонкам.
    private func isBroken(_ link: FragmentLink) throws -> Bool {
        let st = target.bind(link.target)
        defer { st.reset() }
        guard try st.step() else { return false }
        func int(_ c: Int32) -> Int? { st.isNull(c) ? nil : st.int(c) }
        guard !IssueID.looksClientRendered(scriptOnlyLinks: int(1), anchorTargets: int(2), scriptCount: int(3), words: st.int(4)) else { return false }
        return !PageAnchors.contains(st.data(0), link.fragment)
    }
}
