import Foundation
import SEOparsCore

// Обход без интерфейса: для проверки ядра и выгрузок. Команды и ключи – в `usage`.

let defaults = CrawlConfig()
let usage = """
Использование:
  seopars-cli crawl <адрес> [ключи]                 обойти сайт
  seopars-cli resume <файл.seocrawl> [--csv папка] [--delay MS] [--threads N]
                                                    продолжить прерванный обход, можно с другой скоростью
  seopars-cli report <файл.seocrawl> [--csv папка] [--weights список.txt]
                                                    итог обхода, выгрузка CSV; с --weights – отчёт
                                                    по весам для адресов из файла (weights.csv)
  seopars-cli help                                  эта справка (или --help, -h)

Лимита числа страниц нет: обход идёт до конца очереди. Остановить – Ctrl+C, продолжить – resume.

Ключи crawl:
  --threads N        одновременных запросов (\(defaults.concurrency))
  --delay MS         пауза между запросами, мс (\(defaults.delayMs))
  --depth N          предел глубины, 0 – без предела (\(defaults.maxDepth))
  --ua seopars|googlebot|yandexbot      User-Agent (\(defaults.userAgentPreset.rawValue))
  --scope host|subdomains|subfolder     границы обхода (\(defaults.scope.rawValue))
  --no-robots        не соблюдать robots.txt
  --no-sitemap       не читать sitemap.xml
  --sitemap URL      адрес sitemap вместо указанного в robots.txt
  --exclude REGEX    пропускать адреса по регулярному выражению, можно несколько раз
  --content-exclude LIST                что не считать текстом страницы: теги, .классы и #id через запятую
                                        («\(defaults.contentExclusion.summary)»), "" – считать весь текст
  --list FILE        обойти адреса из файла, по одному в строке; адрес тогда не нужен
  --out FILE         файл обхода; без ключа – новый .seocrawl в текущей папке
  --csv DIR          после обхода выгрузить CSV в папку

Ключи report:
  --csv DIR          выгрузить CSV в папку
  --weights FILE     адреса по одному в строке («#» – комментарий): вес, место, входящие, доноры
                     и анкоры каждого – в weights.csv папки --csv или текущей папки
"""
let helpHint = "\nСправка: seopars-cli --help"

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { fail(usage) }
// Справка – до разбора ключей: иначе «--help» уходит в адрес и создаёт файл обхода (P-8).
if command == "help" || args.contains("--help") || args.contains("-h") {
    print(usage)
    exit(0)
}
args.removeFirst()

@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    // Значение на «-» допустимо (--exclude -amp), на «--» – это уже следующий ключ.
    guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { fail("У ключа \(name) нет значения.\(helpHint)") }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}

// Неверное значение ключа – ошибка, а не молчаливый обход с настройками по умолчанию (P-220).
@MainActor func intOption(_ name: String, min: Int) -> Int? {
    guard let v = option(name) else { return nil }
    guard let n = Int(v), n >= min else { fail("Неверное значение \(name): \(v). Нужно целое число не меньше \(min).\(helpHint)") }
    return n
}

@MainActor func choiceOption<T: RawRepresentable>(_ name: String, _ allowed: [T]) -> T? where T.RawValue == String {
    guard let v = option(name) else { return nil }
    guard let choice = allowed.first(where: { $0.rawValue == v }) else {
        fail("Неверное значение \(name): \(v). Допустимые: \(allowed.map(\.rawValue).joined(separator: ", ")).\(helpHint)")
    }
    return choice
}

@MainActor func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

/// То, что осталось после ключей: адрес или файл. Ключ, который никто не забрал, – ошибка,
/// а не адрес «https://--ключ» с новым файлом обхода (P-8).
@MainActor func positional() -> String? {
    if let key = args.first(where: { $0.hasPrefix("-") }) {
        fail("Неизвестный ключ: \(key). Адрес и файл не могут начинаться с «-».\(helpHint)")
    }
    if args.count > 1 { fail("Лишний аргумент: \(args[1]).\(helpHint)") }
    return args.first
}

func readAddressList(_ path: String) -> [String] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("Не читается список адресов: \(path)") }
    let list = WeightReport.readList(text)
    if list.isEmpty { fail("В файле \(path) нет адресов.") }
    return list
}

func runCrawler(_ crawler: Crawler) async {
    let printer = Task {
        var last = Date.distantPast
        for await batch in crawler.events {
            for m in batch.messages { print("  · \(m)") }
            if Date().timeIntervalSince(last) > 1 || !batch.state.isActive {
                let s = batch.stats
                print("[\(batch.state.title)] обойдено \(s.crawled), в очереди \(s.queued), 2xx \(s.status2xx), 3xx \(s.status3xx), 4xx \(s.status4xx)\(s.rateLimited > 0 ? ", 429 \(s.rateLimited)" : ""), 5xx \(s.status5xx), ошибок \(s.errors), robots \(s.blocked), \(String(format: "%.1f", s.urlsPerSecond)) URL/с")
                last = Date()
            }
            if !batch.state.isActive, batch.state != .idle { break }
        }
    }
    await crawler.start()
    await crawler.waitUntilIdle()
    await printer.value
}

func report(_ file: URL, csvDir: String?, weightsList: String? = nil) throws {
    // Список адресов читается до анализа: ошибка в пути – сразу, а не после расчёта.
    let list = weightsList.map(readAddressList)
    let stored = try CrawlStore.open(at: file, readOnly: true).load()
    let data = CrawlData(stored: stored)
    let a = CrawlAnalyzer.analyze(data)
    let indexable = a.metrics.values.filter { $0.indexability.isIndexable }.count
    print("\nФайл: \(file.path)")
    print("Страниц: \(data.pages.count), индексируются: \(indexable), ссылок: \(data.links.count), URL в sitemap: \(data.sitemapIds.count), в очереди: \(stored.queue.filter { data.pageIndex[$0.id] == nil }.count)")
    // Обход до 2026-12-21 считал слова по всему тексту, хотя настройка у него читается как обычная.
    if let whole = data.countsWholeText {
        let kept = data.pages.count { $0.html?.contentAreaIsEmpty == true }
        print("Слова и дубли текста: " + (whole ? "по всему тексту страницы" : "без \(data.config.contentExclusion.summary)")
            + (kept > 0 ? "; страниц, где весь текст в этих блоках и посчитан целиком: \(kept)" : ""))
    }
    if let pr = a.pageRank {
        let l = pr.leaks
        func pct(_ v: Double) -> String { String(format: "%.1f %%", v * 100) }
        print("Вес по ссылкам: \(pr.graph.nodeCount) страниц, \(pr.graph.from.count) рёбер, \(pr.iterations) итераций. За шаг уходит: наружу \(pct(l.external)), в nofollow \(pct(l.nofollow)), на адреса вне обхода \(pct(l.notCrawled)), в страницы без исходящих \(pct(l.deadEnds)), на редиректах \(pct(l.redirects)); по ссылкам внутри – \(pct(l.passed))")
    }
    if let list {
        let out = URL(fileURLWithPath: csvDir ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let dest = out.appendingPathComponent("weights.csv")
        let r = try WeightReport.write(list: list, data: data, analysis: a, to: dest)
        print("Отчёт по весам: \(r.rows) адресов, не найдено в обходе: \(r.notFound) – \(dest.path)")
    }
    print("Проблемы:")
    let t = data.config.thresholds
    for id in IssueID.allCases {
        guard let pages = a.issues[id], !pages.isEmpty else { continue }
        print(String(format: "  %-14@ %4d  %@", id.severity.title as NSString, pages.count, id.title(t) as NSString))
    }
    guard let dir = csvDir else { return }
    let out = URL(fileURLWithPath: dir, isDirectory: true)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let rows = PageRow.build(data, a)
    try CSVWriter.write(rows, columns: CSVColumns.pages, to: out.appendingPathComponent("pages.csv"))
    try CSVWriter.write(rows, columns: CSVColumns.meta, to: out.appendingPathComponent("meta.csv"))
    try CSVWriter.write(rows, columns: CSVColumns.headings, to: out.appendingPathComponent("headings.csv"))
    try CSVColumns.writeHeadingOutline(data, to: out.appendingPathComponent("headings-outline.csv"))
    // Строки ссылок не копятся в памяти: каждая строится перед записью (P-426).
    let display = data.urls.map(URLNormalizer.display)
    let links = data.links.indices.lazy.map { LinkRow.make($0, data.links[$0], data, display: display) }
    try CSVWriter.write(links, columns: CSVColumns.links, to: out.appendingPathComponent("links.csv"))
    try CSVWriter.write(RedirectRow.build(data, a), columns: CSVColumns.redirects, to: out.appendingPathComponent("redirects.csv"))
    try CSVWriter.write(ChainRow.build(data, a), columns: CSVColumns.chains, to: out.appendingPathComponent("chains.csv"))
    struct IssueLine { var issue: String; var severity: String; var url: String; var fix: String; var details: String }
    let details = IssueDetails(data, a)
    var lines: [IssueLine] = []
    for id in IssueID.allCases {
        let fix = id.howToFix(t)
        for pid in a.issues[id] ?? [] {
            lines.append(IssueLine(issue: id.title(t), severity: id.severity.title, url: URLNormalizer.display(data.url(pid)), fix: fix,
                                   details: details.text(id, page: pid) ?? ""))
        }
    }
    try CSVWriter.write(lines, columns: [.init("Проблема") { $0.issue }, .init("Важность") { $0.severity }, .init("URL") { $0.url },
                                         .init("Как исправить") { $0.fix }, .init("Подробности") { $0.details }], to: out.appendingPathComponent("issues.csv"))
    print("CSV: \(out.path)")
}

// Ошибки – понятным текстом и кодом 1, а не «Fatal error» (P-7).
do {
    switch command {
    case "crawl":
        var cfg = CrawlConfig()
        if let v = intOption("--threads", min: 1) { cfg.concurrency = v }
        if let v = intOption("--delay", min: 0) { cfg.delayMs = v }
        if let v = intOption("--depth", min: 0) { cfg.maxDepth = v }
        // custom – только в приложении: задать свою строку User-Agent в CLI нечем.
        if let v = choiceOption("--ua", UserAgentPreset.allCases.filter { $0 != .custom }) { cfg.userAgentPreset = v }
        if let v = choiceOption("--scope", CrawlScopeKind.allCases) { cfg.scope = v }
        if flag("--no-robots") { cfg.respectRobots = false }
        if flag("--no-sitemap") { cfg.useSitemap = false }
        if let v = option("--sitemap") { cfg.sitemapURL = v }
        while let ex = option("--exclude") {
            // Crawler молча отбрасывает выражение с ошибкой.
            if (try? NSRegularExpression(pattern: ex)) == nil { fail("Ошибка в регулярном выражении --exclude: \(ex)\(helpHint)") }
            cfg.excludePatterns.append(ex)
        }
        if let list = option("--content-exclude") {
            cfg.contentExclusion = ContentExclusion(list: list)
            if let bad = cfg.contentExclusion.invalidName {
                fail("Неверное значение --content-exclude: \(bad). Нужны имена тегов, .классы и #id через запятую, а не селекторы.\(helpHint)")
            }
        }
        if let listFile = option("--list") {
            cfg.mode = .list
            cfg.listURLs = readAddressList(listFile)
        }
        let outPath = option("--out")
        let csv = option("--csv")
        let url = positional()
        if cfg.mode == .spider {
            guard let url else { fail("Не указан адрес.\(helpHint)") }
            cfg.startURL = url
        } else if let url {
            fail("С --list адрес не нужен: \(url).\(helpHint)")
        }
        if let problem = Crawler.startProblem(cfg) { fail(problem + helpHint) }
        let file = outPath.map { URL(fileURLWithPath: $0) } ?? CrawlLibrary.newFileURL(for: cfg, in: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        if FileManager.default.fileExists(atPath: file.path) { fail("Файл уже существует: \(file.path)") }
        let store = try CrawlStore.create(at: file, config: cfg)
        await runCrawler(Crawler(config: cfg, store: store))
        try report(file, csvDir: csv)

    case "resume":
        let csv = option("--csv")
        let delay = intOption("--delay", min: 0), threads = intOption("--threads", min: 1)
        guard let path = positional() else { fail("Не указан файл.\(helpHint)") }
        let file = URL(fileURLWithPath: path)
        let store = try CrawlStore.open(at: file)
        var stored = try store.load()
        // Скорость можно сменить: например, после совета снизить её из-за ответов 429 (P-4).
        if delay != nil || threads != nil {
            if let delay { stored.config.delayMs = delay }
            if let threads { stored.config.concurrency = threads }
            try store.saveConfig(stored.config)
        }
        print("Продолжаю: \(stored.pages.count) страниц уже обойдено, в очереди \(stored.queue.filter { !Set(stored.pages.map(\.id)).contains($0.id) }.count)")
        await runCrawler(Crawler(config: stored.config, store: store, restored: stored))
        try report(file, csvDir: csv)

    case "report":
        let csv = option("--csv")
        let weights = option("--weights")
        guard let path = positional() else { fail("Не указан файл.\(helpHint)") }
        try report(URL(fileURLWithPath: path), csvDir: csv, weightsList: weights)

    default:
        fail("Неизвестная команда: \(command).\(helpHint)")
    }
} catch {
    fail("Ошибка: \(error)")
}
