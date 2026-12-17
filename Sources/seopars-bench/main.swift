import Foundation
import SQLite3
import SEOparsCore

// Стенд замеров для плана масштабирования (P-1, SCALE-PLAN-2026-12-09.md). В приложение и релиз не входит:
// build-app.sh его не собирает. Сборка: swift build -c release --product seopars-bench.
// Память – phys_footprint процесса (как «Память» в Мониторе активности), снимается после каждой стадии,
// результаты прошлых стадий при этом живы: разница между снимками – цена стадии.

let usage = """
seopars-bench parts <файл.seocrawl>     память по частям: адреса, страницы, ссылки
seopars-bench pipeline <файл.seocrawl>  открытие, анализ, строки таблиц и CSV по шагам, как в приложении
seopars-bench open <файл.seocrawl>      CrawlSession.open целиком и время до готового анализа
seopars-bench live <адрес> [--threads N] [--delay MS] [--dir папка]
                                        обход через CrawlSession, как в приложении (анализ раз в 0,5 с)
"""

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first, args.count >= 2 else {
    print(usage)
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

func openDB(_ path: String) -> OpaquePointer {
    var db: OpaquePointer?
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
        print("Не открыть \(path)")
        exit(1)
    }
    return db
}

func query(_ db: OpaquePointer, _ sql: String, _ row: (OpaquePointer) -> Void) {
    var st: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else {
        print("SQLite: \(String(cString: sqlite3_errmsg(db)))")
        exit(1)
    }
    while sqlite3_step(st) == SQLITE_ROW { row(st) }
    sqlite3_finalize(st)
}

func text(_ st: OpaquePointer, _ col: Int32) -> String {
    sqlite3_column_text(st, col).map { String(cString: $0) } ?? ""
}

switch command {
case "parts":
    // Те же запросы и те же типы, что в CrawlStore.load(), но по частям.
    let db = openDB(args[1])
    print("размер в памяти одной записи (stride): String \(MemoryLayout<String>.stride), PageRecord \(MemoryLayout<PageRecord>.stride), "
        + "LinkRecord \(MemoryLayout<LinkRecord>.stride), PageRow \(MemoryLayout<PageRow>.stride), LinkRow \(MemoryLayout<LinkRow>.stride), "
        + "PageMetrics \(MemoryLayout<PageMetrics>.stride) байт")
    let urls: [String] = stage("адреса (urls)") {
        var a: [String] = []
        query(db, "SELECT url FROM urls ORDER BY id") { a.append(text($0, 0)) }
        return a
    }
    let decoder = JSONDecoder()
    let pages: [PageRecord] = stage("страницы (PageRecord)") {
        var a: [PageRecord] = []
        query(db, "SELECT record FROM pages ORDER BY rowid") { st in
            guard let p = sqlite3_column_blob(st, 0) else { return }
            let d = Data(bytes: p, count: Int(sqlite3_column_bytes(st, 0)))
            if let r = try? decoder.decode(PageRecord.self, from: d) { a.append(r) }
        }
        return a
    }
    let links: [LinkRecord] = stage("ссылки (LinkRecord)") {
        var a: [LinkRecord] = []
        query(db, "SELECT source, target, anchor, rel, kind, zone, external FROM links ORDER BY rowid") { st in
            a.append(LinkRecord(source: Int32(sqlite3_column_int64(st, 0)), target: Int32(sqlite3_column_int64(st, 1)), anchor: text(st, 2),
                                rel: RelFlags(rawValue: UInt8(sqlite3_column_int64(st, 3))),
                                kind: LinkKind(rawValue: UInt8(sqlite3_column_int64(st, 4))) ?? .anchor,
                                zone: LinkZone(rawValue: UInt8(sqlite3_column_int64(st, 5))) ?? .other, external: sqlite3_column_int64(st, 6) != 0))
        }
        return a
    }
    let longAnchors = links.reduce(0) { $0 + ($1.anchor.utf8.count > 15 ? 1 : 0) }
    print("адресов \(urls.count), страниц \(pages.count), ссылок \(links.count), анкоров длиннее 15 байт UTF-8 (лежат в куче): \(longAnchors)")
    print("пик: \(mb(footprint().peak)) МБ")
    sqlite3_close(db)

case "pipeline":
    let url = URL(fileURLWithPath: args[1])
    let stored = try stage("CrawlStore.load (весь файл)") { try CrawlStore.open(at: url, readOnly: true).load() }
    let data = stage("CrawlData(stored:)") { CrawlData(stored: stored) }
    let crawler = stage("Crawler(restored:) – очередь, множества") { Crawler(config: stored.config, store: nil, restored: stored) }
    let analysis = stage("CrawlAnalyzer.analyze") { CrawlAnalyzer.analyze(data) }
    // P-18: вес отдельно – он уже посчитан внутри analyze, здесь замер его доли.
    let pr = stage("PageRank.run (граф и вес, внутри analyze)") { PageRank.run(data, analysis: analysis) }
    print("  граф: \(pr.graph.nodeCount) страниц, \(pr.graph.from.count) рёбер, \(pr.iterations) итераций")
    let rows = stage("PageRow.build (таблица страниц)") { PageRow.build(data, analysis) }
    let redirects = stage("RedirectRow.build") { RedirectRow.build(data, analysis) }
    let display = stage("читаемые адреса (displayCache)") { data.urls.map(URLNormalizer.display) }
    // Так вкладка «Ссылки» строит все строки (CrawlSession.allLinkRows), показывает из них до 5 000.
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
    withExtendedLifetime((crawler, analysis, rows, display, linkRows)) {}

case "open":
    let url = URL(fileURLWithPath: args[1])
    let t0 = clock.now
    let session = try CrawlSession.open(url)
    let opened = clock.now - t0
    print("CrawlSession.open: \(secs(opened)) с, \(mb(footprint().now)) МБ")
    while session.revision == 0 || session.analysis.pageCount != session.data.pages.count {
        try await Task.sleep(for: .milliseconds(20))
    }
    print("анализ и строки готовы: \(secs(clock.now - t0)) с от начала, \(mb(footprint().now)) МБ, пик \(mb(footprint().peak)) МБ")

case "live":
    func option(_ name: String) -> String? {
        args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }
    var cfg = CrawlConfig()
    cfg.startURL = args[1]
    cfg.useSitemap = false
    if let v = option("--threads").flatMap(Int.init) { cfg.concurrency = v }
    if let v = option("--delay").flatMap(Int.init) { cfg.delayMs = v }
    let dir = URL(fileURLWithPath: option("--dir") ?? NSTemporaryDirectory(), isDirectory: true)
    let session = CrawlSession(config: cfg)
    let t0 = clock.now
    try session.start(in: dir)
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
                + "\(String(format: "%.0f", session.stats.urlsPerSecond)) URL/с, анализов \(session.revision), страниц в анализе \(session.analysis.pageCount), "
                + "память \(mb(footprint().now)) МБ")
        }
        if finishedAt == nil, !session.state.isActive, session.state != .idle {
            finishedAt = clock.now
            crawledAtFinish = session.stats.crawled
        }
        if finishedAt != nil, session.analysisIsFinal, session.analysis.pageCount == session.data.pages.count { break }
    }
    let total = clock.now - t0
    let crawlTime = finishedAt! - t0
    // Промежутки между обновлениями анализа ≈ длительность одного прохода, когда он дольше 0,5 с.
    let gaps = zip(revisionTimes.dropFirst(), revisionTimes).map { $0 - $1 }
    let tail = gaps.suffix(5).map(secs).joined(separator: ", ")
    print("обход: \(crawledAtFinish) страниц за \(secs(crawlTime)) с, анализ после конца обхода: \(secs(total - crawlTime)) с")
    print("обновлений анализа \(session.revision), последние промежутки между ними: \(tail) с")
    print("ссылок \(session.data.links.count), память в конце \(mb(footprint().now)) МБ, пик \(mb(footprint().peak)) МБ")

default:
    print(usage)
    exit(1)
}
