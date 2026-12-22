import Foundation
import SEOparsCore

// Стенд замеров для плана масштабирования (P-1, SCALE-PLAN-2026-12-09.md). В приложение и релиз не входит:
// build-app.sh его не собирает. Сборка: swift build -c release --product seopars-bench.
// Память – phys_footprint процесса (как «Память» в Мониторе активности), снимается после каждой стадии,
// результаты прошлых стадий при этом живы: разница между снимками – цена стадии.

let usage = """
seopars-bench parts <файл.seocrawl>     память по частям: адреса, страницы, ссылки
seopars-bench pipeline <файл.seocrawl>  весь обход в памяти: загрузка, анализ, строки таблиц и CSV по шагам, как в приложении до P-432
seopars-bench open <файл.seocrawl> [--resume]
                                        обход открыт, как в окне: время до первых 100 строк, до счётчиков и до готовых проверок; с --resume –
                                        ещё и восстановление обходчика (обход при этом продолжится, если есть очередь)
seopars-bench analyze <файл.seocrawl> [--threads N] [--temporary] [--reuse] [--compare]
                                        анализ по файлу обхода (P-430, P-431) по шагам. Результаты пишутся в файл обхода,
                                        с --temporary – во временную базу. --reuse – взять из файла готовые метрики, как после
                                        смены порогов, без него – полный пересчёт. --compare – сверка с CrawlAnalyzer
seopars-bench read <файл.seocrawl> [--search текст]
                                        чтение для окна (P-433): порядок страниц по колонкам, фильтрам и поиску, порции строк, инспектор,
                                        ссылки. Каждая колонка – с нуля, затем в обратную сторону по готовым местам
seopars-bench export <файл.seocrawl> [--only имя]
                                        выгрузки CSV по одной: время и прирост памяти. Файлы пишутся во временную папку и удаляются.
                                        Кроме таблиц целиком – показанные (⌘E): shown-pages, shown-links (внутренние), sorted-links (по анкору)
seopars-bench compare <до.seocrawl> <после.seocrawl>
                                        сравнение двух обходов (P-1064) по шагам, затем порядок и порции строк, как в окне
seopars-bench graph <файл.seocrawl> [--limit N] [--root /раздел/]
                                        вкладка «Граф» (P-432): страницы и разделы, структура и подсказки, они же после смены порогов, снимок
                                        графа с раскладкой
seopars-bench during <адрес> [--analysis-threads N] [--pause N] [--pages N] [--dir папка]
                                        обход без пауз с предварительным анализом по файлу (0 потоков – без анализа):
                                        насколько анализ замедляет обход и растёт ли -wal. Пауза между анализами –
                                        N длительностей прошлого (4), но не меньше 0,5 с
seopars-bench live <адрес> [--threads N] [--delay MS] [--dir папка]
                                        обход через CrawlSession, как в приложении
"""

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first, args.count >= 2 else {
    print(usage)
    exit(1)
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

func footprint() -> (now: Int, peak: Int) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return (0, 0) }
    return (Int(info.phys_footprint), Int(info.ledger_phys_footprint_peak))
}

func mb(_ bytes: Int) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
func secs(_ d: Duration) -> String {
    let c = d.components
    return String(format: "%.2f", Double(c.seconds) + Double(c.attoseconds) / 1e18)
}

let clock = ContinuousClock()
nonisolated(unsafe) var lastFootprint = footprint().now
print("старт: \(mb(lastFootprint)) МБ")

/// Выполняет стадию и печатает: прирост памяти, итог, время.
func stage<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
    let t0 = clock.now
    let r = try body()
    let dt = clock.now - t0
    // Вернуть системе свободные страницы malloc: иначе временные данные стадии (разбор JSON при загрузке)
    // занимают память, и следующая стадия «бесплатно» переиспользует её – прирост выходит заниженным.
    malloc_zone_pressure_relief(nil, 0)
    let f = footprint().now
    print(String(format: "%-34@ +%8@ МБ  итого %8@ МБ  %7@ с", name as NSString, mb(f - lastFootprint) as NSString,
                 mb(f) as NSString, secs(dt) as NSString))
    lastFootprint = f
    return r
}

// Неверный ключ – ошибка, как в seopars-cli (P-747-2): иначе замер молча идёт с настройками по умолчанию.
@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { fail("У ключа \(name) нет значения.") }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}
@MainActor func intOption(_ name: String, min: Int) -> Int? {
    guard let v = option(name) else { return nil }
    guard let n = Int(v), n >= min else { fail("Неверное значение \(name): \(v). Нужно целое число не меньше \(min).") }
    return n
}

switch command {
case "parts":
    let store = try CrawlStore.open(at: URL(fileURLWithPath: args[1]), readOnly: true)
    print("размер в памяти одной записи (stride): String \(MemoryLayout<String>.stride), PageRecord \(MemoryLayout<PageRecord>.stride), "
        + "LinkRecord \(MemoryLayout<LinkRecord>.stride), PageRow \(MemoryLayout<PageRow>.stride), LinkRow \(MemoryLayout<LinkRow>.stride), "
        + "PageMetrics \(MemoryLayout<PageMetrics>.stride) байт")
    let urls = try stage("адреса (urls)") { try store.urls() }
    let pages = try stage("страницы (PageRecord)") { try store.pages() }
    let links = try stage("ссылки (LinkRecord)") { try store.links() }
    let longAnchors = links.reduce(0) { $0 + ($1.anchor.utf8.count > 15 ? 1 : 0) }
    print("адресов \(urls.count), страниц \(pages.count), ссылок \(links.count), анкоров длиннее 15 байт UTF-8 (лежат в куче): \(longAnchors)")
    print("пик: \(mb(footprint().peak)) МБ")

case "pipeline":
    let url = URL(fileURLWithPath: args[1])
    let stored = try stage("CrawlStore.load (весь файл)") { try CrawlStore.open(at: url, readOnly: true).load() }
    let data = stage("CrawlData(stored:)") { CrawlData(stored: stored) }
    let analysis = stage("CrawlAnalyzer.analyze") { CrawlAnalyzer.analyze(data) }
    // P-18: вес отдельно – он уже посчитан внутри analyze, здесь замер его доли.
    let pr = stage("PageRank.run (граф и вес, внутри analyze)") { PageRank.run(data, analysis: analysis) }
    print("  граф: \(pr.graph.nodeCount) страниц, \(pr.graph.from.count) рёбер, \(pr.iterations) итераций")
    let rows = stage("PageRow.build (таблица страниц)") { PageRow.build(data, analysis) }
    let redirects = stage("RedirectRow.build") { RedirectRow.build(data, analysis) }
    let display = stage("читаемые адреса (displayCache)") { data.urls.map(URLNormalizer.display) }
    let linkRows = stage("LinkRow для всех ссылок") {
        data.links.enumerated().map { LinkRow.make($0.offset, $0.element, data, display: display) }
    }
    // Запись потоком в файл (P-426). Ссылки – как в выгрузке: строка строится перед записью, а не берётся из linkRows.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-bench-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let pagesFile = tmp.appendingPathComponent("pages.csv"), linksFile = tmp.appendingPathComponent("links.csv")
    try stage("CSV страниц в файл") { try CSVWriter.write(rows, columns: CSVColumns.pages, to: pagesFile) }
    try stage("CSV ссылок в файл") {
        try CSVWriter.write(data.links.indices.lazy.map { LinkRow.make($0, data.links[$0], data, display: display) },
                            columns: CSVColumns.links, to: linksFile)
    }
    func size(_ u: URL) -> Int { (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
    print("страниц \(data.pages.count), ссылок \(data.links.count), редиректов \(redirects.count), CSV страниц \(mb(size(pagesFile))) МБ, "
        + "CSV ссылок \(mb(size(linksFile))) МБ")
    print("пик: \(mb(footprint().peak)) МБ")
    withExtendedLifetime((analysis, rows, display, linkRows)) {}

case "open":
    let resume = args.contains("--resume")
    args.removeAll { $0 == "--resume" }
    let t0 = clock.now
    func mark(_ name: String) { print("\(name): \(secs(clock.now - t0)) с от начала, \(mb(footprint().now)) МБ") }
    let session = try await CrawlSession.open(URL(fileURLWithPath: args[1]))
    mark("настройки прочитаны")
    while session.reader == nil { try await Task.sleep(for: .milliseconds(5)) }
    let first = session.reader!
    mark(first.results.isDraft ? "черновик" : "готовые результаты")
    _ = try await Task.detached { try first.rows(first.order().prefix(100)) }.value
    mark("первые 100 строк из \(first.pageCount)")
    while session.overview == nil { try await Task.sleep(for: .milliseconds(5)) }
    mark("счётчики, в очереди \(session.stats.queued)")
    while !session.analysisIsFinal { try await Task.sleep(for: .milliseconds(5)) }
    mark("проверки готовы")
    if resume, session.canResume {
        session.resume()
        while session.stats.inFlight == 0, session.state.isActive { try await Task.sleep(for: .milliseconds(5)) }
        mark("обходчик восстановлен")
        session.stop()
        await session.waitUntilIdle()
        mark("остановлен, страниц \(session.stats.crawled)")
    }
    print("пик \(mb(footprint().peak)) МБ")

case "analyze":
    func flag(_ name: String) -> Bool {
        guard let i = args.firstIndex(of: name) else { return false }
        args.remove(at: i)
        return true
    }
    let threads = intOption("--threads", min: 1) ?? ProcessInfo.processInfo.activeProcessorCount
    let temporary = flag("--temporary"), reuse = flag("--reuse"), compare = flag("--compare")
    if let key = args.first(where: { $0.hasPrefix("-") }) { fail("Неизвестный ключ: \(key).") }
    let url = URL(fileURLWithPath: args[1])
    let t0 = clock.now
    let results = try StoreAnalyzer.analyze(url, preliminary: temporary, fresh: !reuse, threads: threads) { name, time in
        malloc_zone_pressure_relief(nil, 0)
        print(String(format: "%-28@ %6@ с  сейчас %6@ МБ  пик %6@ МБ", name as NSString, secs(time) as NSString, mb(footprint().now) as NSString,
                     mb(footprint().peak) as NSString))
    }
    print("всего \(secs(clock.now - t0)) с, пик \(mb(footprint().peak)) МБ, страниц \(results.summary.pages), "
        + "проблем \(IssueID.allCases.reduce(0) { $0 + results.summary.count($1) }), граф: "
        + (results.summary.graph.map { "\($0.edges) рёбер, \($0.iterations) итераций" } ?? "нет") + (results.notSaved.map { ", не сохранено: \($0)" } ?? ""))
    if !temporary {
        let t1 = clock.now
        print("готовые результаты: \(try CrawlResults.saved(in: url) == nil ? "НЕ НАШЛИСЬ" : "есть"), \(secs(clock.now - t1)) с")
    }
    if compare {
        let data = CrawlData(stored: try CrawlStore.open(at: url, readOnly: true).load())
        let off = try results.differences(from: CrawlAnalyzer.analyze(data), data)
        print(off.isEmpty ? "с CrawlAnalyzer совпадает" : "отличий от CrawlAnalyzer: \(off.count)\n" + off.prefix(20).joined(separator: "\n"))
        if !off.isEmpty { exit(1) }
    }

case "read":
    let q = option("--search") ?? "а"
    let url = URL(fileURLWithPath: args[1])
    let results = try CrawlResults.saved(in: url) ?? StoreAnalyzer.analyze(url)
    let reader = try stage("CrawlReader") { try CrawlReader(results) }
    let ids = try stage("страницы по порядку id") { try reader.order() }
    let first = try stage("200 строк PageRow") { try reader.rows(ids.prefix(200)) }
    print("страниц \(ids.count), ссылок \(reader.linkCount), строк \(first.count)")
    for c in PageColumn.allCases {
        _ = try stage("порядок: \(c.rawValue)") { try reader.order(sort: [.init(c)]) }
        if c == .url { _ = try stage("  в обратную сторону, под фильтром") { try reader.order(filter: .indexable, sort: [.init(c, descending: true)]) } }
    }
    for f in PageFilter.allCases where f != .all { _ = try stage("фильтр: \(f.rawValue)") { try reader.order(filter: f) } }
    let found = try stage("поиск") { try reader.order(search: q) }
    let popular = try reader.order(sort: [.init(.inlinks, descending: true)]).first ?? 0
    let page = try stage("инспектор: самая популярная страница") { try reader.page(popular) }
    print("найдено \(found.count), входящих у популярной \(page?.incoming ?? 0)")
    _ = try stage("  входящие, первые 200") { try reader.links(LinkQuery(.incoming(popular)), limit: 200) }
    _ = try stage("  входящие по источнику") { try reader.links(LinkQuery(.incoming(popular), sort: [.init(.source)]), limit: 200) }
    _ = try stage("  анкоры входящих") { try reader.anchors(to: popular, top: 30) }
    _ = try stage("обзор") { try reader.overview() }
    let queries: [(String, LinkQuery)] = [
        ("внутренние", .init(filter: .internalLinks)), ("битые", .init(filter: .broken)), ("поиск", .init(filter: .internalLinks, search: q)),
        ("по цели", .init(filter: .internalLinks, sort: [.init(.target)])), ("по анкору", .init(filter: .internalLinks, sort: [.init(.anchor)])),
        ("по анкору ещё раз, вниз", .init(filter: .internalLinks, sort: [.init(.anchor, descending: true)])),
    ]
    for (name, query) in queries {
        let page = try stage("ссылки: \(name)") { try reader.links(query, limit: 5000) }
        print("  строк \(page.rows.count) из \(page.matched)")
    }
    _ = try stage("редиректы по адресу") { try reader.redirectOrder([.init(.url)]) }
    _ = try stage("цепочки по пути") { try reader.chainOrder([.init(.path)]) }
    print("пик: \(mb(footprint().peak)) МБ")

case "export":
    let only = option("--only")
    let url = URL(fileURLWithPath: args[1])
    let results = try stage("результаты анализа") { try CrawlResults.saved(in: url) ?? StoreAnalyzer.analyze(url) }
    let export = CrawlExport(try stage("CrawlReader") { try CrawlReader(results) })
    var jobs: [(name: String, write: (URL) throws -> Void)] = CrawlExport.Table.allCases.map { t in (t.rawValue, { try export.write(t, to: $0) }) }
    jobs.append(("shown-pages", { try export.writePages(CSVColumns.meta, ids: export.reader.order(sort: [.init(.title)]), to: $0) }))
    jobs.append(("shown-links", { try export.writeLinks(LinkQuery(filter: .internalLinks), to: $0) }))
    jobs.append(("sorted-links", { try export.writeLinks(LinkQuery(filter: .internalLinks, sort: [.init(.anchor)]), to: $0) }))
    if let only {
        jobs = jobs.filter { $0.name == only }
        if jobs.isEmpty { fail("Нет такой выгрузки: \(only).") }
    }
    let before = footprint().now
    for job in jobs {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-bench-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        try stage(job.name) { try job.write(file) }
        print("  файл \(mb((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)) МБ, пик процесса \(mb(footprint().peak)) МБ, прибавка к пику до выгрузок +\(mb(footprint().peak - before)) МБ")
    }

case "compare":
    let before = footprint().now
    let start = clock.now
    func mark(_ name: String) { print("\(secs(clock.now - start)) с, \(mb(footprint().now)) МБ, пик \(mb(footprint().peak)) МБ – \(name)") }
    let c = try CrawlComparison.make(before: URL(fileURLWithPath: args[1]), after: URL(fileURLWithPath: args[2])) { mark($0) }
    mark("готово; прибавка к пику +\(mb(footprint().peak - before)) МБ")
    print("  новых \(c.summary.count(.added)), пропало \(c.summary.count(.missing)), изменилось \(c.summary.count(.changed)), проверок с отличиями \(c.summary.changedIssues.count)")
    let all = try stage("все страницы по порядку") { try c.order(CompareQuery(list: .all)) }
    _ = try stage("200 строк") { try c.rows(all.prefix(200)) }
    for column in CompareColumn.allCases { _ = try stage("порядок: \(column.rawValue)") { try c.order(CompareQuery(list: .all, sort: [ColumnSort(column)])) } }
    _ = try stage("поиск") { try c.order(CompareQuery(list: .all, search: "12")) }
    if let issue = IssueID.allCases.max(by: { c.after.summary.count($0) < c.after.summary.count($1) }) {
        _ = try stage("проверка \(issue.rawValue)") { try c.order(CompareQuery(list: .all, issue: issue)) }
    }
    print("пик \(mb(footprint().peak)) МБ")

case "graph":
    let limit = intOption("--limit", min: 1) ?? 500, root = option("--root") ?? "/"
    let url = URL(fileURLWithPath: args[1])
    let results = try stage("результаты анализа") { try CrawlResults.saved(in: url) ?? StoreAnalyzer.analyze(url) }
    let before = footprint().now
    guard let graph = try stage("страницы и разделы", { try SiteGraph(results) }) else { fail("Графа нет: режим списка URL.") }
    print("  страниц с весом \(graph.pageCount), пик \(mb(footprint().peak)) МБ")
    let insight = try stage("структура и подсказки") { try LinkInsight(graph) }
    print("  \(insight?.structure.title ?? "нет страниц с кодом 200"), подсказок \(insight?.advice.count ?? 0), пик \(mb(footprint().peak)) МБ")
    _ = try stage("они же после смены порогов") { try graph.updated(for: results).map(LinkInsight.init) }
    // Раскладка – без шагов силовой части: чтение отдельно, счёт отдельно.
    let read = try stage("снимок без раскладки") { try GraphLayout.snapshot(graph, limit: limit, root: root, iterations: 0) }
    print("  узлов \(read.nodes.count) из \(read.available), связей \(read.edges.count), пик \(mb(footprint().peak)) МБ, прибавка к пику +\(mb(footprint().peak - before)) МБ")
    _ = try stage("снимок с раскладкой") { try GraphLayout.snapshot(graph, limit: limit, root: root) }
    print("пик: \(mb(footprint().peak)) МБ")

case "during":
    var cfg = CrawlConfig()
    cfg.useSitemap = false
    cfg.delayMs = 0
    let analysisThreads = intOption("--analysis-threads", min: 0) ?? 2, pauseFactor = intOption("--pause", min: 0) ?? 4, limit = intOption("--pages", min: 1) ?? .max
    let dir = URL(fileURLWithPath: option("--dir") ?? NSTemporaryDirectory(), isDirectory: true)
    guard args.count == 2 else { fail(args.count < 2 ? "Не указан адрес." : "Лишний аргумент: \(args[2]).") }
    cfg.startURL = args[1]
    let file = CrawlLibrary.newFileURL(for: cfg, in: dir)
    let crawler = Crawler(config: cfg, store: try CrawlStore.create(at: file, config: cfg))
    let t0 = clock.now
    await crawler.start()
    let watcher = Task.detached {
        var wal = 0, crawled = 0
        for await batch in crawler.events {
            crawled = batch.stats.crawled
            if crawled >= limit { await crawler.stop() }
            wal = max(wal, (try? FileManager.default.attributesOfItem(atPath: file.path + "-wal")[.size] as? Int) ?? 0)
            for m in batch.messages { print("  \(m)") }
            if !batch.state.isActive, batch.state != .idle { break }
        }
        return (wal, crawled)
    }
    let analysis = Task.detached { () -> [String] in
        var passes: [String] = [], pause = Duration.milliseconds(500)
        while analysisThreads > 0, !Task.isCancelled {
            try? await Task.sleep(for: pause)
            let start = clock.now
            defer { pause = max(pause, (clock.now - start) * pauseFactor) }
            do {
                let r = try StoreAnalyzer.analyze(file, preliminary: true, threads: analysisThreads)
                passes.append("\(r.summary.pages): \(secs(clock.now - start))")
            } catch { print("  анализ: \(error)") }
        }
        return passes
    }
    await crawler.waitUntilIdle()
    let (wal, crawled) = await watcher.value
    let time = clock.now - t0
    analysis.cancel()
    let passes = await analysis.value
    print("обход: \(crawled) страниц за \(secs(time)) с, -wal до \(mb(wal)) МБ, пик памяти \(mb(footprint().peak)) МБ")
    print("анализов \(passes.count), последние «страниц: секунд» – \(passes.suffix(5).joined(separator: ", "))")
    print("файл: \(file.path)")

case "live":
    var cfg = CrawlConfig()
    cfg.useSitemap = false
    if let v = intOption("--threads", min: 1) { cfg.concurrency = v }
    if let v = intOption("--delay", min: 0) { cfg.delayMs = v }
    let dir = URL(fileURLWithPath: option("--dir") ?? NSTemporaryDirectory(), isDirectory: true)
    if let key = args.first(where: { $0.hasPrefix("-") }) { fail("Неизвестный ключ: \(key).") }
    guard args.count == 2 else { fail(args.count < 2 ? "Не указан адрес." : "Лишний аргумент: \(args[2]).") }
    cfg.startURL = args[1]
    if let problem = Crawler.startProblem(cfg) { fail(problem) }
    let session = CrawlSession(config: cfg)
    let t0 = clock.now
    try await session.start(in: dir)
    print("файл: \(session.fileURL?.path ?? "?"), потоков \(cfg.concurrency), пауза \(cfg.delayMs) мс")
    var lastPrint = clock.now
    var lastRevision = 0
    var revisionTimes: [Duration] = []
    var finishedAt: ContinuousClock.Instant?
    var crawledAtFinish = 0
    while true {
        try await Task.sleep(for: .milliseconds(20))
        if session.revision != lastRevision {
            lastRevision = session.revision
            revisionTimes.append(clock.now - t0)
        }
        if clock.now - lastPrint >= .seconds(5) {
            lastPrint = clock.now
            print("\(secs(clock.now - t0)) с: обойдено \(session.stats.crawled), в очереди \(session.stats.queued), "
                + "\(String(format: "%.0f", session.stats.urlsPerSecond)) URL/с, анализов \(session.revision), страниц в анализе \(session.reader?.pageCount ?? 0), "
                + "память \(mb(footprint().now)) МБ")
        }
        if finishedAt == nil, !session.state.isActive, session.state != .idle {
            finishedAt = clock.now
            crawledAtFinish = session.stats.crawled
        }
        if finishedAt != nil, session.analysisIsFinal { break }
    }
    let total = clock.now - t0
    let crawlTime = finishedAt! - t0
    // Промежутки между обновлениями анализа ≈ длительность одного прохода, когда он дольше 0,5 с.
    let gaps = zip(revisionTimes.dropFirst(), revisionTimes).map { $0 - $1 }
    let tail = gaps.suffix(5).map(secs).joined(separator: ", ")
    print("обход: \(crawledAtFinish) страниц за \(secs(crawlTime)) с, анализ после конца обхода: \(secs(total - crawlTime)) с")
    print("обновлений анализа \(session.revision), последние промежутки между ними: \(tail) с")
    print("ссылок \(session.reader?.linkCount ?? 0), память в конце \(mb(footprint().now)) МБ, пик \(mb(footprint().peak)) МБ")

default:
    print(usage)
    exit(1)
}
