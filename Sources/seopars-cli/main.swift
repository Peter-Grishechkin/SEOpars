import Foundation
import SEOparsCore

// Обход без интерфейса: для проверки ядра и выгрузок. Команды и ключи – в `usage`.

let defaults = CrawlConfig()
let usage = """
Использование:
  seopars-cli crawl <адрес> [ключи]                 обойти сайт
  seopars-cli resume <файл.seocrawl> [--csv папка] [--delay MS] [--threads N] [--header "Имя: значение"]
                     [--user ЛОГИН]                 продолжить прерванный обход, можно с другой скоростью
  seopars-cli report <файл.seocrawl> [--csv папка] [--weights список.txt] [--brief ТЗ.docx] [--sitemap папка]
                                                    итог обхода, выгрузка CSV; с --weights – отчёт
                                                    по весам для адресов из файла (weights.csv),
                                                    с --brief – ТЗ по найденным проблемам,
                                                    с --sitemap – sitemap.xml из индексируемых страниц
  seopars-cli compare <до.seocrawl> <после.seocrawl> [--csv папка] [ключи]
                                                    что изменилось между двумя обходами одного сайта;
                                                    файлы обходов не меняются
  seopars-cli help                                  эта справка (или --help, -h)

Лимита числа страниц нет: обход идёт до конца очереди. Остановить – Ctrl+C, продолжить – resume.

Ключи crawl:
  --threads N        одновременных запросов (\(defaults.concurrency))
  --delay MS         пауза между запросами, мс (\(defaults.delayMs))
  --depth N          предел глубины, 0 – без предела (\(defaults.maxDepth))
  --ua seopars|googlebot|yandexbot      User-Agent (\(defaults.userAgentPreset.rawValue))
  --user-agent TEXT  свой User-Agent вместо --ua; robots.txt – по группе seopars, затем *
  --scope host|subdomains|subfolder     границы обхода (\(defaults.scope.rawValue))
  --no-robots        не соблюдать robots.txt
  --no-sitemap       не читать sitemap.xml
  --sitemap URL      адрес sitemap вместо указанного в robots.txt
  --exclude REGEX    пропускать адреса по регулярному выражению, можно несколько раз
  --rewrite 'REGEX=>ЗАМЕНА'             переписывать адреса до обхода, можно несколько раз – по порядку:
                                        '[?&]PAGEN_1=1$=>' убирает параметр, $1 в замене – группа.
                                        Кавычки одинарные: в двойных $ подставит оболочка
  --lowercase        приводить адреса к нижнему регистру
  --content-exclude LIST                что не считать текстом страницы: теги, .классы и #id через запятую
                                        («\(defaults.contentExclusion.summary)»), "" – считать весь текст
  --field 'ИМЯ=>ЧТО ИСКАТЬ[=>ЧТО БРАТЬ]' своё поле со страниц, до \(CustomField.maxCount) ключей: колонка в pages.csv. Искать – CSS-селектор по всей
                                        странице или регулярка по исходному HTML между «/»; брать – текст (по умолчанию),
                                        @атрибут или count, число совпадений. Совпадений несколько – берётся первое:
                                        'Цена=>.price', 'Артикул=>[itemprop=sku]=>@content', 'Отзывов=>.review=>count',
                                        'Цена=>/"price":\\s*"?([\\d.]+)/' – из JSON-LD, значение – первая группа
  --list FILE        обойти адреса из файла, по одному в строке; адрес тогда не нужен
  --out FILE         файл обхода; без ключа – новый .seocrawl в текущей папке
  --csv DIR          после обхода выгрузить CSV в папку

Доступ по белому списку владельца сайта:
  --header "Имя: значение"              свой HTTP-заголовок, можно несколько раз. Уходит только на сайт обхода; в файл
                                        обхода пишется одно имя. При resume задайте его снова: значение берётся из ключа,
                                        без него – из Связки ключей, куда его сохраняет приложение
  --cookies          принимать cookie: в памяти, до конца работы команды

Стенд, закрытый паролем на уровне сервера (HTTP Basic):
  --user ЛОГИН       войти с этим логином. Пароль – из переменной окружения SEOPARS_PASSWORD, если её нет – из Связки ключей,
                     куда его сохраняет приложение, если нет и там – команда спросит его в терминале и не покажет при вводе.
                     Ключа с самим паролем нет: его увидели бы в списке процессов и в истории терминала. По той же причине
                     в переменную – не сам пароль, а команду: SEOPARS_PASSWORD="$(pbpaste)" seopars-cli crawl …
                     При resume логин берётся из файла обхода, пароль – так же, как при crawl

Ключи report:
  --csv DIR          выгрузить CSV в папку
  --weights FILE     адреса по одному в строке («#» – комментарий): вес, место, входящие, доноры
                     и анкоры каждого – в weights.csv папки --csv или текущей папки
  --brief FILE.docx  ТЗ по ошибкам и предупреждениям: .docx – Word, .md – Markdown. Если у проблемы больше 50 страниц, полный
                     список – в issue-….csv рядом, поэтому удобнее папка: --brief тз/тз.docx. Готовые файлы не перезаписываются
  --brief-for all|developer|content     кому: всем, программисту или контент-менеджеру (all)
  --brief-notices    добавить в ТЗ замечания
  --sitemap DIR      создать sitemap.xml в папке: индексируемые HTML-страницы с кодом 200 хоста, с которого начат обход. Больше
                     50 000 адресов или 50 МБ – несколько файлов и их индекс. Готовый sitemap в папке не перезаписывается
                     (у crawl тот же ключ – адрес, откуда sitemap прочитать)

Ключи compare:
  --csv DIR          compare-pages.csv – новые, пропавшие и изменившиеся страницы, «было → стало»;
                     compare-issues.csv – проверка, статус страницы в ней, адрес
  --rewrite 'REGEX=>ЗАМЕНА'             правило для адресов «до», если сайт переехал, можно несколько раз – по порядку:
                                        '^http://(.+)$=>https://$1'
  --lowercase        приводить адреса «до» к нижнему регистру
  --percent N        показывать изменения числа слов и ссылок больше чем на N % (\(CrawlComparison.Options().percent))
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

/// `--header "Имя: значение"`: имя → значение. Значение может быть токеном, поэтому в текстах ошибок его нет.
@MainActor func headerOptions() -> [String: String] {
    var headers: [String: String] = [:]
    while let v = option("--header") {
        let parts = v.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { fail("Неверное значение --header. Нужно \"Имя: значение\" в кавычках.\(helpHint)") }
        if let problem = CustomHeader.nameProblem(parts[0]) ?? CustomHeader.valueProblem(parts[1], name: parts[0]) {
            fail("Неверное значение --header: \(problem). Нужно \"Имя: значение\" в кавычках.\(helpHint)")
        }
        if headers.keys.contains(where: { $0.lowercased() == parts[0].lowercased() }) { fail("Заголовок \(parts[0]) задан дважды.\(helpHint)") }
        headers[parts[0]] = parts[1]
    }
    return headers
}

@MainActor func userOption() -> String? {
    guard let v = option("--user") else { return nil }
    // Не само значение: после двоеточия, как в curl, бывает пароль.
    if v.contains(":") {
        fail("Неверное значение --user: нужен один логин, без двоеточия. Пароль команда спросит сама или возьмёт из переменной окружения SEOPARS_PASSWORD.\(helpHint)")
    }
    if v.isEmpty { fail("Неверное значение --user: логин пуст.\(helpHint)") }
    return v
}

/// Пароль к логину обхода – записью для `MemoryVault`. Спрашивается до создания файла обхода.
func passwordValue(_ cfg: CrawlConfig) throws -> [String: String] {
    guard !cfg.login.isEmpty, let site = cfg.headerSite else { return [:] }
    if let problem = cfg.loginProblem { fail(problem + helpHint) }
    let name = CrawlConfig.passwordName(cfg.login), password: String
    if let v = ProcessInfo.processInfo.environment["SEOPARS_PASSWORD"] {
        password = v
    } else if let v = try KeychainVault().value(site: site, name: name) {
        password = v
    } else {
        var buffer = [CChar](repeating: 0, count: 1024)
        guard readpassphrase("Пароль для \(cfg.login) (\(site)): ", &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
            fail("Нет пароля для логина \(cfg.login) (\(site)). Задайте переменную окружения SEOPARS_PASSWORD или запустите команду в терминале: она спросит пароль.")
        }
        password = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    if let problem = CrawlConfig.passwordProblem(password) { fail("Неверный пароль: \(problem).") }
    return [name: password]
}

/// Адрес для сообщения об ошибке: пароль, если он внутри, не печатается.
func shown(_ address: String) -> String { CrawlConfig.hasCredentials(address) ? "адрес с логином и паролем" : address }

@MainActor func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

/// `--rewrite 'регулярка=>замена'`, сколько задано.
@MainActor func rewriteOptions() -> [URLRewriteRule] {
    var rules: [URLRewriteRule] = []
    while let v = option("--rewrite") {
        guard let arrow = v.range(of: "=>", options: .backwards) else { fail("Неверное значение --rewrite: \(v). Нужно 'регулярка=>замена'.\(helpHint)") }
        func side(_ s: Substring) -> String { s.trimmingCharacters(in: .whitespaces) }
        let rule = URLRewriteRule(pattern: side(v[..<arrow.lowerBound]), replacement: side(v[arrow.upperBound...]))
        if rule.pattern.isEmpty || rule.isInvalid { fail("Ошибка в регулярном выражении --rewrite: \(v)\(helpHint)") }
        rules.append(rule)
    }
    return rules
}

/// `--field 'имя=>что искать=>что брать'`, сколько задано. Сам набор проверяет `Crawler.startProblem`.
@MainActor func fieldOptions() -> [CustomField] {
    var fields: [CustomField] = []
    while let v = option("--field") {
        guard let field = CustomField(argument: v) else { fail("Неверное значение --field: \(v). Нужно 'имя=>селектор' или 'имя=>/регулярка/'.\(helpHint)") }
        fields.append(field)
    }
    return fields
}

/// То, что осталось после ключей: адрес или файл. Ключ, который никто не забрал, – ошибка,
/// а не адрес «https://--ключ» с новым файлом обхода (P-8).
@MainActor func positional() -> String? { positionals(1).first }

@MainActor func positionals(_ count: Int) -> [String] {
    if let key = args.first(where: { $0.hasPrefix("-") }) {
        // Без «=…»: у `--header="X: токен"` там значение.
        fail("Неизвестный ключ: \(key.prefix { $0 != "=" }). Адрес и файл не могут начинаться с «-».\(helpHint)")
    }
    if args.count > count { fail("Лишний аргумент: \(shown(args[count])).\(helpHint)") }
    return args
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
    if let problem = await crawler.start() { fail(problem) }
    await crawler.waitUntilIdle()
    await printer.value
}

/// Итог по файлу обхода, без загрузки в память (P-433). `afterCrawl` – сразу после crawl и resume: результаты анализа сохраняются в файл, а подсказка
/// про закрытый сайт уже была среди сообщений обхода. Команда `report` чужой файл не меняет: если результатов в нём нет, они считаются
/// во временную базу.
func report(_ file: URL, csvDir: String?, weightsList: String? = nil, brief: (path: String, audience: BriefAudience, notices: Bool)? = nil, sitemapDir: String? = nil,
            afterCrawl: Bool = false) throws {
    // Список адресов читается до анализа: ошибка в пути – сразу, а не после расчёта. С ТЗ – то же.
    let list = weightsList.map(readAddressList)
    if let path = brief?.path {
        if !path.lowercased().hasSuffix(".docx") && !path.lowercased().hasSuffix(".md") { fail("Имя файла ТЗ должно кончаться на .docx или .md: \(path)") }
        if FileManager.default.fileExists(atPath: path) { fail("Файл уже существует: \(path)") }
    }
    let reader = try CrawlReader(CrawlResults.saved(in: file) ?? StoreAnalyzer.analyze(file, preliminary: !afterCrawl))
    let (summary, overview, config) = (reader.summary, try reader.overview(), reader.config)
    print("\nФайл: \(file.path)")
    print("Страниц: \(summary.pages), индексируются: \(summary.indexable), ссылок: \(reader.linkCount), URL в sitemap: \(overview.sitemapURLs), в очереди: \(overview.stats.queued)")
    if !afterCrawl, let notice = overview.stats.accessNotice(config, robotsText: overview.robotsText, final: true) { print(notice) }
    if let notice = overview.noindexNotice { print(notice) }
    // Обход до 2026-12-21 считал слова по всему тексту, хотя настройка у него читается как обычная.
    if let whole = overview.countsWholeText {
        let kept = overview.contentAreaEmpty
        print("Слова и дубли текста: " + (whole ? "по всему тексту страницы" : "без \(config.contentExclusion.summary)")
            + (kept > 0 ? "; страниц, где весь текст в этих блоках и посчитан целиком: \(kept)" : ""))
    }
    if let g = summary.graph {
        let l = g.leaks
        func pct(_ v: Double) -> String { String(format: "%.1f %%", v * 100) }
        print("Вес по ссылкам: \(g.pages) страниц, \(g.edges) рёбер, \(g.iterations) итераций. За шаг уходит: наружу \(pct(l.external)), в nofollow \(pct(l.nofollow)), на адреса вне обхода \(pct(l.notCrawled)), в страницы без исходящих \(pct(l.deadEnds)), на редиректах \(pct(l.redirects)); по ссылкам внутри – \(pct(l.passed))")
    }
    let export = CrawlExport(reader)
    if let list {
        let out = URL(fileURLWithPath: csvDir ?? FileManager.default.currentDirectoryPath, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let dest = out.appendingPathComponent("weights.csv")
        let r = try export.writeWeights(list, to: dest)
        print("Отчёт по весам: \(r.rows) адресов, не найдено в обходе: \(r.notFound) – \(dest.path)")
    }
    print("Проблемы:")
    for id in IssueID.allCases where summary.count(id) > 0 {
        print(String(format: "  %-14@ %4d  %@", id.severity.title as NSString, summary.count(id), id.title(summary.thresholds) as NSString))
    }
    if let brief {
        let url = URL(fileURLWithPath: brief.path)
        let csv = try export.writeBrief(IssueID.allCases.filter { brief.audience.includes($0) && (brief.notices || $0.isInBriefByDefault) }, to: url)
        print("ТЗ: \(url.path)" + (csv.isEmpty ? "" : ", полные списки страниц рядом: \(csv.joined(separator: ", "))"))
    }
    if let sitemapDir {
        let out = URL(fileURLWithPath: sitemapDir, isDirectory: true)
        let (plan, files) = try export.writeSitemap(to: out)
        print("Sitemap: адресов \(plan.pages), файлов \(files.count) – \(out.appendingPathComponent(files[0]).path)")
        for w in plan.warnings { print("  Внимание: \(w)") }
        for n in plan.notes + [plan.placement] { print("  \(n)") }
    }
    guard let dir = csvDir else { return }
    let out = URL(fileURLWithPath: dir, isDirectory: true)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    try export.writeAll(to: out)
    print("CSV: \(out.path)")
}

/// Итог сравнения двух обходов (P-1064).
func compare(_ before: String, _ after: String, _ options: CrawlComparison.Options, csvDir: String?) throws {
    let c = try CrawlComparison.make(before: URL(fileURLWithPath: before), after: URL(fileURLWithPath: after), options: options)
    let s = c.summary, t = c.after.summary.thresholds
    for (name, reader) in [("До", c.before), ("После", c.after)] {
        print("\(name): \(reader.results.file.path) – страниц \(reader.pageCount), \(reader.config.mode == .list ? "список URL" : URLNormalizer.display(reader.startURL))")
    }
    for note in s.notes { print("Внимание: \(note)") }
    if !s.settings.isEmpty {
        print("Настройки обходов отличаются, разница может быть из-за них:")
        for d in s.settings { print("  \(d.name): \(d.before) → \(d.after)") }
    }
    print("Страницы: новых \(s.count(.added)), пропало \(s.count(.missing)), изменилось \(s.count(.changed)), без отличий \(s.count(.all) - s.count(.different))"
        + (s.count(.merged) > 0 ? ", склеилось по правилам \(s.count(.merged))" : ""))
    for list in CompareList.ready where s.count(list) > 0 { print("  \(list.title): \(s.count(list))") }
    print(s.changedIssues.isEmpty ? "Проблемы: без изменений" : "Проблемы (страниц – появилась, новая, ушла, пропала):")
    for issue in s.changedIssues {
        let d = s.diff(issue)
        print("  " + CompareIssueStatus.allCases.map { String(format: "%6d", d.count($0)) }.joined() + "  \(issue.title(t))" + (d.unknownText.map { " – \($0)" } ?? ""))
    }
    guard let dir = csvDir else { return }
    let out = URL(fileURLWithPath: dir, isDirectory: true)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    try c.writeAll(to: out)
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
        // custom – отдельным ключом: вместе с пресетом нужна сама строка.
        let preset = choiceOption("--ua", UserAgentPreset.allCases.filter { $0 != .custom })
        if let preset { cfg.userAgentPreset = preset }
        if let v = option("--user-agent") {
            if preset != nil { fail("Нужен один ключ: --ua или --user-agent.\(helpHint)") }
            if let problem = CustomHeader.valueProblem(v, name: "User-Agent") { fail("Неверное значение --user-agent: \(problem).\(helpHint)") }
            (cfg.userAgentPreset, cfg.customUserAgent) = (.custom, v)
        }
        if let v = choiceOption("--scope", CrawlScopeKind.allCases) { cfg.scope = v }
        if flag("--no-robots") { cfg.respectRobots = false }
        if flag("--no-sitemap") { cfg.useSitemap = false }
        if let v = option("--sitemap") { cfg.sitemapURL = v }
        while let ex = option("--exclude") {
            // Crawler молча отбрасывает выражение с ошибкой.
            if (try? NSRegularExpression(pattern: ex)) == nil { fail("Ошибка в регулярном выражении --exclude: \(ex)\(helpHint)") }
            cfg.excludePatterns.append(ex)
        }
        cfg.rewriteRules = rewriteOptions()
        if flag("--lowercase") { cfg.lowercaseURLs = true }
        if flag("--cookies") { cfg.acceptCookies = true }
        let headers = headerOptions()
        cfg.customHeaders = headers.keys.sorted().map { CustomHeader(name: $0) }
        if let v = userOption() { cfg.login = v }
        if let list = option("--content-exclude") {
            cfg.contentExclusion = ContentExclusion(list: list)
            if let bad = cfg.contentExclusion.invalidName {
                fail("Неверное значение --content-exclude: \(bad). Нужны имена тегов, .классы и #id через запятую, а не селекторы.\(helpHint)")
            }
        }
        cfg.customFields = fieldOptions()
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
            fail("С --list адрес не нужен: \(shown(url)).\(helpHint)")
        }
        if let problem = Crawler.startProblem(cfg) { fail(problem + helpHint) }
        let file = outPath.map { URL(fileURLWithPath: $0) } ?? CrawlLibrary.newFileURL(for: cfg, in: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        if FileManager.default.fileExists(atPath: file.path) { fail("Файл уже существует: \(file.path)") }
        let vault = MemoryVault(headers.merging(try passwordValue(cfg)) { $1 })
        let store = try CrawlStore.create(at: file, config: cfg)
        await runCrawler(Crawler(config: cfg, store: store, headerVault: vault))
        try report(file, csvDir: csv, afterCrawl: true)

    case "resume":
        let csv = option("--csv")
        let delay = intOption("--delay", min: 0), threads = intOption("--threads", min: 1)
        let headers = headerOptions(), user = userOption()
        guard let path = positional() else { fail("Не указан файл.\(helpHint)") }
        let file = URL(fileURLWithPath: path)
        let store = try CrawlStore.open(at: file)
        var cfg = try store.config()
        // Скорость можно сменить: например, после совета снизить её из-за ответов 429 (P-4). Заголовок и логин – добавить: владелец сайта
        // дал доступ, когда обход уже упёрся в защиту (P-23, P-1069).
        let newHeaders = headers.keys.sorted().filter { name in !cfg.customHeaders.contains { $0.name.lowercased() == name.lowercased() } }
        cfg.customHeaders += newHeaders.map { CustomHeader(name: $0) }
        let newUser = user != nil && user != cfg.login
        if let user { cfg.login = user }
        let vault = MemoryVault(headers.merging(try passwordValue(cfg)) { $1 }, fallback: KeychainVault())
        if let problem = Crawler.accessProblem(cfg, vault: vault) { fail(problem) }
        if delay != nil || threads != nil || !newHeaders.isEmpty || newUser {
            if let delay { cfg.delayMs = delay }
            if let threads { cfg.concurrency = threads }
            try store.saveConfig(cfg)
        }
        let stats = try store.stats()
        print("Продолжаю: \(stats.crawled) страниц уже обойдено, в очереди \(stats.queued)")
        await runCrawler(Crawler(config: cfg, store: store, resuming: true, headerVault: vault))
        try report(file, csvDir: csv, afterCrawl: true)

    case "report":
        let csv = option("--csv")
        let weights = option("--weights"), sitemap = option("--sitemap")
        let brief = option("--brief"), audience = choiceOption("--brief-for", BriefAudience.allCases), notices = flag("--brief-notices")
        if brief == nil, audience != nil || notices { fail("Ключи --brief-for и --brief-notices – только вместе с --brief.\(helpHint)") }
        guard let path = positional() else { fail("Не указан файл.\(helpHint)") }
        try report(URL(fileURLWithPath: path), csvDir: csv, weightsList: weights, brief: brief.map { ($0, audience ?? .all, notices) }, sitemapDir: sitemap)

    case "compare":
        let csv = option("--csv"), rules = rewriteOptions(), percent = intOption("--percent", min: 0)
        let options = CrawlComparison.Options(rules: rules, lowercase: flag("--lowercase"), percent: percent ?? CrawlComparison.Options().percent)
        let files = positionals(2)
        guard files.count == 2 else { fail("Нужны два файла: обход «до» и обход «после».\(helpHint)") }
        try compare(files[0], files[1], options, csvDir: csv)

    default:
        fail("Неизвестная команда: \(command).\(helpHint)")
    }
} catch {
    fail("Ошибка: \(error)")
}
