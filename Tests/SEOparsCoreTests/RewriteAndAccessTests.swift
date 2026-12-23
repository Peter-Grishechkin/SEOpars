import Foundation
import Testing
@testable import SEOparsCore

/// Переписывание адресов до обхода (P-6).
@Suite struct RewriteTests {
    static func config(_ rules: [(String, String)] = [], lowercase: Bool = false, start: String = "https://e.com/") -> CrawlConfig {
        var cfg = CrawlConfig()
        cfg.startURL = start
        cfg.rewriteRules = rules.map { URLRewriteRule(pattern: $0.0, replacement: $0.1) }
        cfg.lowercaseURLs = lowercase
        return cfg
    }

    static func rewrite(_ url: String, _ rules: [(String, String)], lowercase: Bool = false) -> String? {
        URLNormalizer(config(rules, lowercase: lowercase)).normalize(url)
    }

    @Test func rulesApplyInOrderAfterNormalization() {
        let page = [("[?&]PAGEN_1=1$", "")]
        #expect(Self.rewrite("https://E.com/list?utm_source=x&PAGEN_1=1", page) == "https://e.com/list")
        #expect(Self.rewrite("https://e.com/list?a=1&PAGEN_1=1", page) == "https://e.com/list?a=1")
        #expect(Self.rewrite("https://e.com/list?PAGEN_1=12", page) == "https://e.com/list?PAGEN_1=12")
        // По порядку: второе правило видит результат первого.
        #expect(Self.rewrite("https://e.com/old/a", [("/old/", "/tmp/"), ("/tmp/(.*)", "/new/$1/")]) == "https://e.com/new/a/")
        // Все совпадения, а не первое; http → https и www – свой сайт.
        #expect(Self.rewrite("https://e.com/a_b_c", [("_", "-")]) == "https://e.com/a-b-c")
        #expect(Self.rewrite("http://www.e.com/a", [("^http://www\\.", "https://")]) == "https://e.com/a")
        // Кириллица в адресе закодирована, регулярка видит её так.
        #expect(Self.rewrite("https://e.com/чай/?p=1", [("\\?p=1$", ""), ("%D1%87%D0%B0%D0%B9", "tea")]) == "https://e.com/tea/")
        // Пустое правило из окна ничего не делает, регистр без настройки не меняется.
        #expect(Self.rewrite("https://e.com/About", [("", "x")]) == "https://e.com/About")
    }

    @Test func lowercaseIsSeparateAndKeepsEncoding() {
        #expect(Self.rewrite("https://e.com/About/%D0%9A%D0%BE%D0%A4%D0%B5?Sort=ASC&x=a%2FB", [], lowercase: true)
            == "https://e.com/about/%D0%BA%D0%BE%D1%84%D0%B5?sort=asc&x=a%2Fb")
        // Битая последовательность остаётся как есть, а не теряется.
        #expect(URLRewriter.lowercased("https://e.com/A%FF%2FB") == "https://e.com/a%FF%2Fb")
    }

    @Test func foreignAddressesAreNotTouched() {
        #expect(Self.rewrite("https://youtu.be/AbC?p=1", [("\\?p=1$", "")], lowercase: true) == "https://youtu.be/AbC?p=1")
    }

    /// Правило, которое ломает обход, не действует на этот адрес, и причина записывается один раз.
    @Test(arguments: [
        ("^https://e\\.com/", "https://evil.org/", "на чужой хост: https://evil.org/a"),
        (".*", "", "это не адрес страницы"),
        ("^https:", "ftp:", "это не адрес страницы"),
        ("^https://e\\.com/a", "https://e.com:x@evil.org/a", "на чужой хост: https://evil.org/a"),
        ("/a", "/a/a", "меняют свой же результат"),
    ]) func brokenRuleKeepsAddress(_ pattern: String, _ replacement: String, _ reason: String) throws {
        let rewriter = try #require(URLNormalizer(Self.config([(pattern, replacement)])).rewriter)
        #expect(rewriter.rewrite("https://e.com/a") == "https://e.com/a")
        #expect(rewriter.rewrite("https://e.com/a/b") == "https://e.com/a/b")
        let problems = rewriter.takeProblems()
        #expect(problems.count == 1 && problems[0].contains(reason), "\(problems)")
        #expect(rewriter.takeProblems().isEmpty)
    }

    /// `(a+)+$` на таком адресе перебирал бы варианты до конца времён.
    @Test func catastrophicPatternIsSwitchedOff() throws {
        let rewriter = try #require(URLNormalizer(Self.config([("(a+)+$", "x"), ("-1$", "")])).rewriter)
        let hard = "https://e.com/" + String(repeating: "a", count: 60) + "-1"
        let started = ContinuousClock.now
        #expect(rewriter.rewrite(hard) == hard)
        #expect(rewriter.takeProblems().first?.contains("Правило переписывания «(a+)+$» перебирает слишком много") == true)
        // Отключается только оно, второе правило работает.
        for _ in 0..<1000 { #expect(rewriter.rewrite(hard) == String(hard.dropLast(2))) }
        #expect(ContinuousClock.now - started < .seconds(5))
        // Обычное правило на длинном адресе под предел не попадает.
        let long = "https://e.com/" + String(repeating: "abc/", count: 5000)
        #expect(Self.rewrite(long + "?PAGEN_1=1", [("[?&]PAGEN_1=1$", "")]) == long)
    }

    /// Сравнение обходов (SPEC) сопоставляет адреса теми же правилами, и там смена домена – обычное дело.
    @Test func withoutScopeDomainMayChange() throws {
        let rules = [URLRewriteRule(pattern: "^http://old\\.ru/shop/", replacement: "https://new.ru/catalog/")]
        #expect(try #require(URLRewriter(rules: rules, lowercase: false, scope: nil)).rewrite("http://old.ru/shop/tea") == "https://new.ru/catalog/tea")
        #expect(URLRewriter(rules: [URLRewriteRule(pattern: "", replacement: "x")], lowercase: false, scope: nil) == nil)
    }

    @Test func previewUsesTheSameCode() throws {
        let ok = try #require(URLRewriter.preview("e.com/List?utm_source=x&PAGEN_1=1", config: Self.config([("[?&]PAGEN_1=1$", "")], lowercase: true, start: "")))
        #expect(ok.before == "https://e.com/List?PAGEN_1=1" && ok.after == "https://e.com/list" && ok.problem == nil)
        let bad = try #require(URLRewriter.preview("https://e.com/a", config: Self.config([("e\\.com", "evil.org")])))
        #expect(bad.after == bad.before && bad.problem?.contains("чужой хост") == true)
        #expect(URLRewriter.preview("http://", config: Self.config()) == nil)
    }

    @Test func settingsAreCheckedAndStored() throws {
        #expect(Crawler.startProblem(Self.config([("(amp", "")])) == "Ошибка в регулярном выражении правила переписывания: (amp")
        #expect(Crawler.startProblem(Self.config([("amp", "")])) == nil)
        let cfg = Self.config([("a", "$1")], lowercase: true)
        #expect(try JSONDecoder().decode(CrawlConfig.self, from: JSONEncoder().encode(cfg)) == cfg)
        let old = try JSONDecoder().decode(CrawlConfig.self, from: Data(#"{"startURL":"https://e.com/"}"#.utf8))
        #expect(old.rewriteRules.isEmpty && !old.lowercaseURLs && old.customHeaders.isEmpty && !old.acceptCookies)
        #expect(URLNormalizer(old).rewriter == nil)
    }

    /// Правило действует на ссылки, старт, sitemap и canonical; цель редиректа – настоящая, и canonical на себя у неё остаётся на себя.
    @Test func crawlHasNoDuplicatesAndKeepsRedirectTarget() async throws {
        let base = Mutex2("")
        let server = try await MiniServer { r in
            let b = base.value
            switch r.path {
            case "/robots.txt": return .init("Sitemap: \(b)/sitemap.xml", type: "text/plain")
            case "/sitemap.xml": return .init("<urlset><url><loc>\(b)/list?p=1</loc></url><url><loc>\(b)/List</loc></url></urlset>", type: "application/xml")
            case "/": return .init("<link rel=canonical href='/?p=1'><a href='/list?p=1'>1</a> <a href='/LIST'>2</a> <a href='/list?p=2'>3</a> <a href='/old'>4</a>")
            case "/list", "/list?p=2": return .init("<a href='?p=1'>1</a>")
            case "/old": return .init("", status: "301 Moved", location: "/About?p=1")
            // Регистр сервер различает: /about нет, и переписанная цель дала бы ложную 404.
            case "/About?p=1": return .init("<link rel=canonical href='/About?p=1'><a href='/About?p=1'>сюда же</a> <a href='/list'>1</a>")
            default: return nil
            }
        }
        base.value = String(server.url("/").dropLast())
        let r = try await AccessTests.crawl(Self.config([("[?&]p=1$", "")], lowercase: true, start: server.url("/?p=1")))
        defer { AccessTests.remove(r.file) }
        let data = r.data
        #expect(Set(data.pages.map { "\($0.statusCode) " + $0.url.dropFirst(base.value.count) }) == ["200 /", "200 /list", "200 /list?p=2", "301 /old", "200 /About?p=1"])
        #expect(data.sitemapIds.map { data.url($0) } == [base.value + "/list"])
        #expect(data.pages.first { $0.url.hasSuffix("/old") }?.redirectURL == base.value + "/About?p=1")
        let about = try #require(data.pages.first { $0.url.hasSuffix("/About?p=1") })
        #expect(data.links.filter { $0.source == about.id && $0.target == about.id }.map(\.kind) == [.anchor, .canonical])
        // Отчёт по весам находит страницу и по адресу до правил.
        let report = WeightReport.build([server.url("/LIST?p=1")], data: data, analysis: CrawlAnalyzer.analyze(data))
        #expect(report[0].note != "нет в обходе", "\(report[0])")
    }

    @Test func brokenRuleIsReportedOnce() async throws {
        let server = try await MiniServer(["/": .init("<a href='/a'>1</a> <a href='/b'>2</a>"), "/a": .init(""), "/b": .init("")])
        var cfg = Self.config([("/([ab])$", "/x/$1")], start: server.url("/"))
        cfg.useSitemap = false
        let bad = try await AccessTests.crawl(cfg)
        defer { AccessTests.remove(bad.file) }
        #expect(bad.messages.filter { $0.contains("меняют свой же результат") }.count == 1, "\(bad.messages)")
        #expect(bad.data.pages.count == 3)
    }
}

/// Предел перебора у «Исключить» и «Обходить только» (P-747-22).
@Suite struct SlowFilterTests {
    static let slow = "/" + String(repeating: "a", count: 60) + "-1"

    /// Обход до паузы и, если нужно, после «Продолжить»: пути страниц, сообщения, чем кончилось.
    static func crawl(exclude: [String] = [], include: [String] = [], resume: Bool = false) async throws -> (paths: Set<String>, messages: [String], state: CrawlState) {
        let server = try await MiniServer { r in
            r.path == "/" ? .init("<a href=/b/>Б</a> <a href=\(slow)>А</a> <a href=\(slow)2>А2</a> <a href=/c/>В</a>") : .init("<a href=\(slow)>А</a>")
        }
        var cfg = CrawlConfig()
        cfg.startURL = server.url("/")
        (cfg.excludePatterns, cfg.includePatterns, cfg.useSitemap, cfg.delayMs) = (exclude, include, false, 0)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString).seocrawl")
        defer { AccessTests.remove(file) }
        let crawler = Crawler(config: cfg, store: try CrawlStore.create(at: file, config: cfg))
        for _ in 0..<(resume ? 2 : 1) {
            await crawler.start()
            await crawler.waitUntilIdle()
        }
        let state = await crawler.state
        var messages: [String] = [], left = resume ? 2 : 1
        for await batch in crawler.events {
            messages += batch.messages
            if batch.state == .paused || batch.state == .finished { left -= 1 }
            if left == 0 { break }
        }
        let stored = try CrawlStore.open(at: file, readOnly: true).load()
        return (Set(stored.pages.map { "/" + ($0.url.split(separator: "/", maxSplits: 2).last ?? "") }.map { $0.hasPrefix("/127") ? "/" : $0 }), messages, state)
    }

    /// Исключённое не обходится, хотя подходит ли адрес, узнать не удалось; после «Продолжить» обход идёт дальше без него.
    @Test func excludePausesInsteadOfCrossingTheBorder() async throws {
        let started = ContinuousClock.now
        let paused = try await Self.crawl(exclude: ["(a+)+$"])
        #expect(paused.state == .paused && paused.paths == ["/"])
        #expect(paused.messages.filter { $0.contains("Выражение фильтра «(a+)+$» перебирает слишком много вариантов") }.count == 1, "\(paused.messages)")
        #expect(paused.messages.filter { $0.hasPrefix("Обход поставлен на паузу") && $0.contains("продолжите этот") }.count == 1, "\(paused.messages)")
        let resumed = try await Self.crawl(exclude: ["(a+)+$"], resume: true)
        #expect(resumed.state == .finished && resumed.paths == ["/", "/b/", "/c/"])
        #expect(resumed.messages.filter { $0.contains("перебирает") }.count == 1)
        // Без предела перебора не кончилось бы вовсе. Один тест идёт 0,3 с, запас – на общий прогон при занятых ядрах.
        #expect(ContinuousClock.now - started < .seconds(90))
    }

    /// «Обходить только» не превращается в «обходить всё».
    @Test func includeDoesNotOpenTheWholeSite() async throws {
        let resumed = try await Self.crawl(include: ["/b/$", "(a+)+$"], resume: true)
        #expect(resumed.state == .finished && resumed.paths == ["/", "/b/"], "\(resumed.paths)")
        #expect(resumed.messages.filter { $0.contains("перебирает") }.count == 1)
    }

    /// Обходить больше нечего – обход закончен, и звать «продолжить этот» незачем.
    @Test @MainActor func lastAddressFinishesTheCrawl() async throws {
        let server = try await MiniServer { r in .init(r.path == "/" ? "<a href=\(Self.slow)>А</a>" : "") }
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await CrawlEngineFixesTests.start(CrawlEngineFixesTests.config(server) { $0.excludePatterns = ["(a+)+$"] }, in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.crawled == 1)
        let messages = session.messages.filter { $0.contains("Адрес не обойдён") || $0.contains("паузу") }
        #expect(messages.count == 1 && messages[0].hasSuffix("Адрес не обойдён."), "\(messages)")
    }

    @Test func ordinaryFiltersWorkAsBefore() async throws {
        let r = try await Self.crawl(exclude: ["/c/", "-1"], include: ["/[abc]"])
        #expect(r.state == .finished && r.paths == ["/", "/b/"] && r.messages.isEmpty, "\(r)")
    }

    @Test func invalidFilterIsAStartProblem() {
        var cfg = CrawlConfig()
        cfg.startURL = "https://e.com/"
        cfg.includePatterns = ["/ok/", "(blog"]
        #expect(Crawler.startProblem(cfg) == "Ошибка в регулярном выражении фильтра URL: (blog")
        (cfg.includePatterns, cfg.excludePatterns) = (["", "/ok/"], ["[a"])
        #expect(Crawler.startProblem(cfg) == "Ошибка в регулярном выражении фильтра URL: [a")
        cfg.excludePatterns = []
        #expect(Crawler.startProblem(cfg) == nil)
    }
}

/// Строка, которую сервер теста узнаёт после своего запуска.
final class Mutex2: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String
    init(_ value: String) { stored = value }
    var value: String {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Доступ по белому списку (P-23) и подсказка про защиту от роботов (P-23-4, P-765). Связка ключей не участвует: `MemoryVault`.
@Suite struct AccessTests {
    static let token = "tok-7f3a9c"

    struct Run { var data: CrawlData; var messages: [String]; var file: URL; var stats: CrawlStats }

    /// Обход во временной папке; папка остаётся до конца теста, чтобы проверить байты файла.
    static func crawl(_ config: CrawlConfig, vault: any HeaderVault = MemoryVault(), again: Bool = false) async throws -> Run {
        var cfg = config
        cfg.delayMs = 0
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString).seocrawl")
        let crawler = Crawler(config: cfg, store: try CrawlStore.create(at: file, config: cfg), headerVault: vault)
        await crawler.start()
        await crawler.waitUntilIdle()
        if again {  // «Продолжить» с другим числом потоков: загрузчик новый, доступ и cookie прежние
            await crawler.start(concurrency: cfg.concurrency + 1)
            await crawler.waitUntilIdle()
        }
        var messages: [String] = [], stats = CrawlStats(), runs = again ? 2 : 1
        for await batch in crawler.events {
            messages += batch.messages
            stats = batch.stats
            if batch.state == .finished { runs -= 1 }
            if runs == 0 { break }
        }
        return Run(data: CrawlData(stored: try CrawlStore.open(at: file, readOnly: true).load()), messages: messages, file: file, stats: stats)
    }

    static func remove(_ file: URL) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
    }

    /// Сайт за защитой: без заголовка и cookie каждый адрес ведёт на себя же с `?__rr=N`.
    static func guarded(_ base: Mutex2 = Mutex2("")) async throws -> MiniServer {
        try await MiniServer { r in
            let path = String(r.path.prefix { $0 != "?" })
            // На чужом хосте (localhost) – открытый sitemap: видно, что туда дошло.
            if r.headers["host"]?.hasPrefix("localhost") == true {
                return .init("<urlset><url><loc>\(base.value)/orphan</loc></url></urlset>", type: "application/xml", cookie: "alien=1; Path=/")
            }
            guard r.headers["x-token"] == token || r.headers["cookie"]?.contains("rr=ok") == true else {
                let n = Int(r.path.split(separator: "=").last ?? "") ?? 0
                return .init("", status: "307 Temporary Redirect", location: "\(path)?__rr=\(n % 9 + 1)", cookie: "rr=ok; Path=/; Expires=Wed, 21 Oct 2037 07:28:00 GMT")
            }
            switch path {
            case "/robots.txt": return .init("User-agent: *\nDisallow: /private", type: "text/plain", cookie: "sid=\(token); Path=/")
            case "/sitemap.xml": return .init("", status: "302 Found", location: base.value.replacingOccurrences(of: "127.0.0.1", with: "localhost") + "/sitemap.xml")
            case "/": return .init("<h1>Главная</h1><a href=/a>A</a> <a href=/private/x>X</a>", cookie: "sid=\(token); Path=/")
            case "/a", "/orphan": return .init("<h1>\(path)</h1>")
            default: return nil
            }
        }
    }

    static func config(_ server: MiniServer, headers: [String] = [], cookies: Bool = false) -> CrawlConfig {
        var cfg = CrawlConfig()
        cfg.startURL = server.url("/")
        cfg.customHeaders = headers.map { CustomHeader(name: $0) }
        cfg.acceptCookies = cookies
        return cfg
    }

    /// Условие P-23: с заголовком сайт обходится, включая robots.txt и sitemap, значения нет нигде, кроме запросов своему хосту.
    @Test func headerOpensSiteAndSecretStaysOutOfFile() async throws {
        let base = Mutex2("")
        let server = try await Self.guarded(base)
        base.value = String(server.url("/").dropLast())
        let r = try await Self.crawl(Self.config(server, headers: ["X-Token"]), vault: MemoryVault(["x-token": Self.token]))
        defer { Self.remove(r.file) }
        #expect(Set(r.data.pages.map { "\($0.statusCode) " + $0.url.dropFirst(base.value.count) }) == ["200 /", "200 /a", "200 /orphan", "0 /private/x"])
        #expect(!r.messages.contains { $0.contains("защищён") })
        // Редирект sitemap увёл на другой хост: ни заголовка, ни cookie там нет.
        let foreign = server.requests.filter { $0.headers["host"]?.hasPrefix("localhost") == true }
        #expect(foreign.count == 1 && foreign[0].headers["x-token"] == nil && foreign[0].headers["cookie"] == nil)
        #expect(server.requests.allSatisfy { $0.headers["host"]?.hasPrefix("localhost") == true || $0.headers["x-token"] == Self.token })
        // Cookie выключены: сайту ничего не возвращается.
        #expect(server.requests.allSatisfy { $0.headers["cookie"] == nil })
        for suffix in ["", "-wal"] {
            guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: r.file.path + suffix)) else { continue }
            #expect(bytes.range(of: Data(Self.token.utf8)) == nil, "секрет в \(suffix)")
        }
        #expect(try CrawlStore.open(at: r.file, readOnly: true).load().config.customHeaders.map(\.name) == ["X-Token"])
        #expect(r.data.pages.first { $0.url == server.url("/") }?.headers["set-cookie"] == "sid (значения не записаны)")
        #expect(!r.messages.contains { $0.contains(Self.token) })
    }

    /// С «Принимать cookie» страница записана по своему адресу, а не по `?__rr=1`; cookie не уходят ни на чужой хост, ни в другой обход.
    @Test func cookiesOpenSiteWithinOneCrawl() async throws {
        let base = Mutex2("")
        let server = try await Self.guarded(base)
        base.value = String(server.url("/").dropLast())
        let r = try await Self.crawl(Self.config(server, cookies: true), again: true)
        defer { Self.remove(r.file) }
        #expect(Set(r.data.pages.map { "\($0.statusCode) " + $0.url.dropFirst(base.value.count) }) == ["200 /", "200 /a", "200 /orphan", "0 /private/x"])
        let foreign = server.requests.filter { $0.headers["host"]?.hasPrefix("localhost") == true }
        #expect(foreign.count == 1 && foreign[0].headers["cookie"] == nil)
        #expect(server.requests.last { $0.path == "/a" }?.headers["cookie"]?.contains("sid=\(Self.token)") == true)
        #expect(try Data(contentsOf: r.file).range(of: Data(Self.token.utf8)) == nil)

        // Новый обход начинает без cookie прежнего; без настройки они не отправляются вовсе.
        let seen = server.requests.count
        let off = try await Self.crawl(Self.config(server))
        defer { Self.remove(off.file) }
        #expect(server.requests.dropFirst(seen).allSatisfy { $0.headers["cookie"] == nil })
        #expect(off.data.pages.count == 10 && off.data.pages.allSatisfy { $0.statusCode == 307 })
    }

    /// Загрузчик после смены скорости – другой, а cookie те же. Свой заголовок Cookie к ним добавляется.
    @Test func cookiesSurviveNewFetcherAndJoinOwnHeader() async throws {
        let server = try await Self.guarded()
        var cfg = Self.config(server, headers: ["Cookie"], cookies: true)
        cfg.useSitemap = false
        let crawler = Crawler(config: cfg, store: nil, headerVault: MemoryVault(["Cookie": "own=1"]))
        guard case .loaded = await crawler.loadSource(server.url("/a")) else {
            Issue.record("не открылась")
            return
        }
        let old = await crawler.fetcher
        let new = Fetcher(old, maxConnections: 9, access: old.access)
        _ = await new.fetch(URL(string: server.url("/a"))!, userAgent: "x", maxBytes: 1000) { _ in true }
        #expect(server.requests.last?.headers["cookie"] == "own=1; rr=ok")
        #expect(Set(new.cookies(for: URL(string: server.url("/"))!).map(\.name)) == ["own", "rr"])
        #expect(new.cookies(for: URL(string: "http://localhost/")!).isEmpty)
    }

    /// Нет значения – обход не идёт, а не идёт без заголовка; появилось – продолжается.
    @Test @MainActor func missingValueStopsBeforeAnyRequest() async throws {
        let server = try await Self.guarded()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = Self.config(server, headers: ["X-Token"])
        cfg.useSitemap = false
        let vault = MemoryVault()
        let fresh = CrawlSession(config: cfg, headerVault: vault)
        let error = await #expect(throws: StoreError.self) { try await fresh.start(in: dir) }
        #expect(error?.description.contains("Для заголовка X-Token нет значения в Связке ключей (сайт 127.0.0.1)") == true)
        #expect(fresh.fileURL == nil && server.requests.isEmpty)

        // Обход, прерванный со стартовым адресом в очереди, открыт там, где значения нет.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("x.seocrawl")
        let store = try CrawlStore.create(at: file, config: cfg)
        var w = StoreWrite()
        w.newURLs = [URLEntry(id: 0, url: server.url("/"))]
        w.queueAdd = [QueueItem(id: 0, depth: 0, priority: 0, seq: 1)]
        w.meta["startId"] = Data("0".utf8)
        try store.write(w)
        try store.saveState(.paused)
        let session = try await CrawlSession.open(file, headerVault: vault)
        #expect(session.canResume && session.lastError == nil)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .paused && session.canResume && server.requests.isEmpty)
        #expect(session.messages.contains { $0.hasPrefix("Обход не запущен. Для заголовка X-Token нет значения") })
        #expect(session.lastError?.hasPrefix("Для заголовка X-Token нет значения") == true)
        guard case .failed(let reason) = await session.loadSource(for: 0) else {
            Issue.record("код загружен без заголовка")
            return
        }
        #expect(reason.contains("нет значения") && server.requests.isEmpty)

        try session.config.saveHeaderValues([session.config.customHeaders[0].id: " \(Self.token)\n"], to: vault)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.status2xx == 2 && session.lastError == nil)
    }

    /// Каждое чтение Связки – возможный системный запрос: на запуск и на продолжение их по одному.
    @Test @MainActor func vaultIsReadOncePerStart() async throws {
        final class CountingVault: HeaderVault {
            let reads = Mutex2("")
            func value(site: String, name: String) -> String? { reads.value += "|"; return AccessTests.token }
            func save(_ value: String, site: String, name: String) {}
        }
        let server = try await Self.guarded()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = Self.config(server, headers: ["X-Token"])
        (cfg.useSitemap, cfg.delayMs) = (false, 0)
        let vault = CountingVault()
        let session = CrawlSession(config: cfg, headerVault: vault)
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .finished && vault.reads.value == "|")
        let reopened = try await CrawlSession.open(try #require(session.fileURL), headerVault: vault)
        await reopened.waitUntilIdle()
        #expect(vault.reads.value == "|")  // открытие файла Связку не трогает
        _ = await reopened.loadSource(for: try #require(reopened.data.startId))
        #expect(vault.reads.value == "||")
        // CLI: проверка перед обходом и сам обход – одно чтение.
        let cli = MemoryVault(fallback: vault)
        #expect(Crawler.accessProblem(cfg, vault: cli) == nil && Crawler.accessProblem(cfg, vault: cli) == nil)
        #expect(vault.reads.value == "|||")
    }

    @Test func valuesBelongToSite() throws {
        let vault = MemoryVault()
        var cfg = CrawlConfig()
        cfg.startURL = "https://www.a.ru/x"
        cfg.customHeaders = [CustomHeader(name: "X-Token")]
        try cfg.saveHeaderValues([cfg.customHeaders[0].id: Self.token], to: vault)
        #expect(Crawler.accessProblem(cfg, vault: vault) == nil)
        // Настройки перешли в новый обход вместе с именем заголовка: значение чужого сайта не берётся.
        cfg.startURL = "b.ru"
        #expect(Crawler.accessProblem(cfg, vault: vault)?.contains("сайт b.ru") == true)
        // Ключ CLI важнее Связки, без него – Связка.
        #expect(try MemoryVault(["x-token": "cli"], fallback: vault).value(site: "a.ru", name: "X-Token") == "cli")
        #expect(try MemoryVault(fallback: vault).value(site: "a.ru", name: "X-Token") == Self.token)
        #expect(throws: StoreError.self) { try cfg.saveHeaderValues([cfg.customHeaders[0].id: "a\r\nX-Evil: 1"], to: vault) }
    }

    @Test func headersGoOnlyToTheSite() {
        func allowed(_ url: String, start: String = "https://site.ru/", scope: CrawlScopeKind = .host, list: [String]? = nil) -> Bool {
            var cfg = CrawlConfig()
            (cfg.startURL, cfg.scope) = (start, scope)
            if let list { (cfg.mode, cfg.listURLs) = (.list, list) }
            var access = SiteAccess(cfg)
            access.headers = ["X-Token": HeaderValue(secret: Self.token)]
            return !access.headers(for: URL(string: url)!).isEmpty
        }
        for url in ["https://site.ru/robots.txt", "https://www.site.ru/a", "https://SITE.ru/a"] { #expect(allowed(url), "\(url)") }
        for url in ["https://evil.org/", "https://site.ru.evil.org/", "https://evil.org/site.ru/", "https://site.ru:x@evil.org/", "https://site.ru@evil.org/",
                    "https://sub.site.ru/", "https://notsite.ru/",
                    "http://site.ru/"] {  // открытым текстом – нет
            #expect(!allowed(url), "\(url)")
        }
        #expect(allowed("https://sub.site.ru/", scope: .subdomains) && !allowed("https://notsite.ru/", scope: .subdomains))
        // robots.txt и sitemap лежат вне подпапки.
        #expect(allowed("https://site.ru/robots.txt", start: "https://site.ru/blog/", scope: .subfolder))
        #expect(allowed("http://site.ru/", start: "http://site.ru/") && allowed("https://site.ru/", start: "http://site.ru/"))
        // В списке разные сайты – токен выдал первый.
        #expect(allowed("https://a.ru/2", list: ["https://a.ru/1", "https://b.ru/"]) && !allowed("https://b.ru/", list: ["https://a.ru/1", "https://b.ru/"]))
        #expect(allowed("https://чай.рф/a", start: "https://чай.рф/"))
    }

    /// Свой заголовок Cookie для отрисовки: на https-сайте – Secure, иначе WebKit отправил бы его и по http.
    @Test func ownCookieForRenderingIsSecure() async throws {
        for (start, secure) in [("https://site.ru/", true), ("http://site.ru/", false)] {
            var cfg = CrawlConfig()
            cfg.startURL = start
            var access = SiteAccess(cfg)
            access.headers = ["Cookie": HeaderValue(secret: "a=1; b=x=2")]
            let cookies = Fetcher(timeout: 1, maxConnections: 1, access: access).cookies(for: URL(string: start)!)
            #expect(cookies.map { "\($0.name)=\($0.value)" } == ["a=1", "b=x=2"] && cookies.allSatisfy { $0.isSecure == secure })
        }
    }

    @Test func secretIsNotPrinted() {
        var cfg = CrawlConfig()
        cfg.startURL = "https://site.ru/"
        var access = SiteAccess(cfg)
        access.headers = ["X-Token": HeaderValue(secret: Self.token)]
        var dumped = ""
        dump(access, to: &dumped)
        for text in ["\(access)", String(reflecting: access), String(describing: access.headers), dumped] {
            #expect(!text.contains(Self.token) && text.contains("X-Token"), "\(text)")
        }
    }

    @Test func namesAndValuesAreChecked() {
        for name in ["X-Token", "Authorization", "Cookie", "x_1"] { #expect(CustomHeader.nameProblem(name) == nil) }
        for name in ["", "Host", "content-length", "Connection", "Transfer-Encoding", "Proxy-Authorization", "User-Agent", "Имя", "X Token", "X:Y", "X\r\nY"] {
            #expect(CustomHeader.nameProblem(name) != nil, "\(name)")
        }
        #expect(CustomHeader.valueProblem("Bearer a.b-c=", name: "X") == nil)
        for value in ["", " ", "a\r\nHost: evil", "a\nb", "a\0b", "ключ"] {
            #expect(CustomHeader.valueProblem(value, name: "X")?.contains("X") == true)
        }
        var cfg = CrawlConfig()
        cfg.startURL = "https://e.com/"
        cfg.customHeaders = [CustomHeader(name: "X-A"), CustomHeader(name: "x-a")]
        #expect(Crawler.startProblem(cfg) == "Заголовок x-a задан дважды")
        cfg.customHeaders = [CustomHeader(name: "Host")]
        #expect(Crawler.startProblem(cfg)?.contains("служебный") == true)
    }

    // MARK: - Подсказка

    static func page(_ url: String, _ status: Int, headers: [String: String] = [:], to target: String? = nil) -> PageRecord {
        var p = PageRecord(id: 0, url: "https://e.com" + url, state: .fetched)
        (p.statusCode, p.headers, p.redirectURL) = (status, headers, target.map { "https://e.com" + $0 })
        return p
    }

    /// Вывод не зависит от порядка страниц: проверяется и прямой, и обратный.
    static func notice(_ pages: [PageRecord], agent: String = "SEOpars", final: Bool = true) -> String? {
        var forward = CrawlStats(), backward = CrawlStats()
        for p in pages { forward.add(p) }
        for p in pages.reversed() { backward.add(p) }
        let a = forward.accessNotice(userAgent: agent, final: final)
        #expect((a == nil) == (backward.accessNotice(userAgent: agent, final: final) == nil))
        return a
    }

    static let cookie = ["set-cookie": "rr (значения не записаны)"]

    @Test func closedSiteIsRecognised() {
        // Стартовая страница – единственный ответ: ссылок с неё нет.
        for code in [403, 429, 503] { #expect(Self.notice([Self.page("/", code)])?.hasPrefix("Сайт, похоже, защищён от роботов: попросите владельца добавить вас в белый список (IP, User-Agent, заголовок).") == true) }
        #expect(Self.notice([Self.page("/", 503)])?.contains("на обслуживание") == true)
        #expect(Self.notice([Self.page("/", 301, to: "/x"), Self.page("/x", 403)]) != nil)
        // Пока обход идёт, одного отказа мало: дальше могут быть открытые страницы из sitemap.
        #expect(Self.notice([Self.page("/", 403)], final: false) == nil)
        #expect(Self.notice((0..<10).map { Self.page("/\($0)", 403) }, final: false) != nil)
        // Петля проверки cookie: `?__rr=1` … `?__rr=9`.
        let loop = [Self.page("/", 307, headers: Self.cookie, to: "/?__rr=1")] + (1...9).map { Self.page("/?__rr=\($0)", 307, headers: Self.cookie, to: "/?__rr=\($0 % 9 + 1)") }
        #expect(Self.notice(loop)?.contains("редирект на тот же адрес с cookie – 10") == true)
        // Сайт открыт наполовину, отказы – во многих разделах.
        let live = (0..<20).map { Self.page("/p\($0)/", 200) }
        #expect(Self.notice(live + (0..<20).map { Self.page("/s\($0)/", 403) }) != nil)
        #expect(Self.notice(live + (0..<19).map { Self.page("/s\($0)/", 403) }) == nil)
    }

    @Test func openSiteGetsNoNotice() {
        let home = Self.page("/", 200)
        #expect(Self.notice([]) == nil)
        // Один закрытый раздел, сколько бы в нём ни было страниц, – не закрытый сайт.
        #expect(Self.notice([home] + (0..<100).map { Self.page("/members/\($0)", 403) }) == nil)
        // Маленький сайт с несколькими закрытыми страницами.
        #expect(Self.notice([home, Self.page("/a/", 403), Self.page("/b/", 403), Self.page("/c/", 403)]) == nil)
        // Сайт ставит cookie и дописывает город, страницы отдаёт.
        #expect(Self.notice((0..<100).flatMap { [Self.page("/\($0)", 302, headers: Self.cookie, to: "/\($0)?city=msk"), Self.page("/\($0)?city=msk", 200)] }) == nil)
        // Ошибки – не отказы.
        #expect(Self.notice([Self.page("/", 500)]) == nil && Self.notice((0..<50).map { Self.page("/\($0)", 404) }) == nil)
        #expect(Self.notice([Self.page("/", 403)] + (0..<5).map { Self.page("/\($0)", 404) }) == nil)
        // Обычные редиректы: на другой адрес, без cookie, без нового параметра.
        #expect(Self.notice([Self.page("/", 301, headers: Self.cookie, to: "/ru/")]) == nil)
        #expect(Self.notice([Self.page("/", 301, to: "/?a=1")]) == nil)
        #expect(Self.notice([Self.page("/?a=1", 301, headers: Self.cookie, to: "/")]) == nil)
    }

    @Test func fakeSearchBotGetsItsOwnText() {
        let bot = UserAgentPreset.googlebot.userAgent
        let plain = Self.notice([Self.page("/", 403)], agent: bot)
        #expect(plain?.hasPrefix("Похоже, CDN или защита сайта проверяет робота по IP: User-Agent – Googlebot") == true)
        #expect(plain?.contains("Выберите другой User-Agent или попросите владельца") == true && plain?.contains("защищён от роботов") == false)
        for (header, name) in [("cf-ray", "Cloudflare"), ("x-hcdn-request-id", "Hostinger"), ("x-amz-cf-id", "Amazon CloudFront")] {
            #expect(Self.notice([Self.page("/", 403, headers: [header: "1"])], agent: bot)?.hasPrefix("Похоже, CDN \(name) проверяет") == true)
            #expect(Self.notice([Self.page("/", 403, headers: [header: "1"])])?.contains("(CDN \(name))") == true)
        }
        #expect(Self.notice([Self.page("/", 403)], agent: UserAgentPreset.yandexbot.userAgent)?.contains("YandexBot") == true)
        // Проверка cookie или 503 у «робота» – общая защита, а не сверка IP.
        #expect(Self.notice([Self.page("/", 503)], agent: bot)?.contains("защищён от роботов") == true)
        #expect(RefusalTally.searchBot(UserAgentPreset.seopars.userAgent) == nil)
    }

    /// Одна запись в журнале за прогон, после «Продолжить» – ещё раз; окно и открытый заново файл показывают то же.
    @Test @MainActor func noticeIsLoggedOnceAndRestored() async throws {
        let server = try await Self.guarded()
        var cfg = Self.config(server)
        cfg.useSitemap = false
        let r = try await Self.crawl(cfg)
        defer { Self.remove(r.file) }
        #expect(r.messages.filter { $0.contains("защищён от роботов") }.count == 1)
        let live = r.stats.accessNotice(userAgent: cfg.userAgent, final: true)
        let reopened = try await CrawlSession.open(r.file, headerVault: MemoryVault())
        await reopened.waitUntilIdle()
        #expect(live != nil && reopened.accessNotice == live && r.messages.contains(live!))
        let resumed = try await Self.crawl(cfg, again: true)
        defer { Self.remove(resumed.file) }
        #expect(resumed.stats.accessNotice(userAgent: cfg.userAgent, final: true) == live)
        #expect(resumed.messages.filter { $0 == live }.count == 2)
    }

    // MARK: - CLI

    @Test(arguments: [
        (["--header", "X-Token"], "Неверное значение --header. Нужно"),
        (["--header", "X-Token:", token], "У заголовка X-Token нет значения"),
        (["--header", "Host: \(token)"], "Заголовок Host служебный"),
        (["--header", "User-Agent: \(token)"], "ключом --user-agent"),
        (["--header", "X-Token: \(token)\nX: 1"], "без переводов строки"),
        (["--header=X-Token: \(token)"], "Неизвестный ключ: --header."),
        (["--header", "X-A: \(token)", "--header", "x-a: \(token)"], "Заголовок x-a задан дважды"),
        (["--header", "X-A: \(token)", "--cookies", "--foo"], "Неизвестный ключ: --foo"),
        (["--ua", "googlebot", "--user-agent", "X/1"], "Нужен один ключ: --ua или --user-agent"),
        (["--user-agent", ""], "У заголовка User-Agent нет значения"),
        (["--user-agent", "Робот/1"], "В значении заголовка User-Agent допустимы только латинские буквы"),
        (["--user-agent", "X/1", "--lowercase", "--rewrite", "a=>b", "--foo"], "Неизвестный ключ: --foo"),
        (["--rewrite", "PAGEN"], "Неверное значение --rewrite: PAGEN"),
        (["--rewrite", "(amp=>x"], "Ошибка в регулярном выражении --rewrite: (amp=>x"),
        (["--rewrite", "=>x"], "Ошибка в регулярном выражении --rewrite"),
    ]) func cliRejectsBadAccessOptions(_ options: [String], _ expected: String) throws {
        let r = try CLIArgumentsTests().run(["crawl", "https://example.com/"] + options)
        #expect(r.code == 1 && r.err.contains(expected), "\(r.err)")
        #expect(!r.err.contains(Self.token), "\(r.err)")
        #expect(r.out.isEmpty && r.files.isEmpty)
    }
}

/// P-747-20: текст сразу после закрытого блока – отдельное слово.
@Suite struct GluedWordsTests {
    static func words(_ body: String, _ exclusion: ContentExclusion? = ContentExclusion()) -> (Int, Int?) {
        let info = HTMLAnalyzer.parse("<body>\(body)</body>", exclusion: exclusion).info
        return (info.wordCount, info.totalWords)
    }

    @Test(arguments: [
        ("<div>один</div>два", 2), ("<p>один</p><a href=/>два</a>", 2), ("<ul><li>один</li><li>два</li></ul>три", 3),
        ("<span><div>один</div></span>два", 2), ("один<br>два", 2), ("<h2>один</h2>два<p>три", 3),
        // Строчные элементы слово не рвут, зачёркнутое и вставленное – тоже строчные.
        ("о<b>д</b>ин", 1), ("<del>1</del>00", 1), ("<s>1</s>00 <ins>2</ins>00", 2), ("<p>один </p> два", 2),
    ]) func blockEndSeparatesWords(_ body: String, _ expected: Int) {
        #expect(Self.words(body) == (expected, expected))
    }

    @Test func excludedBlockSeparatesTooAndOldCrawlsCountAsBefore() {
        #expect(Self.words("один<nav>меню</nav>два") == (2, 3))
        #expect(Self.words("<nav>меню</nav>два", ContentExclusion(list: "")) == (2, 2))
        // Обход, начатый до 2026-12-21, продолжается со старым счётом: иначе разошлись бы хеши одинаковых страниц.
        #expect(Self.words("<div>один</div>два", nil) == (1, nil))
    }

    /// P-747-21: то же в H1–H6 и анкорах; в обходах, начатых раньше, – по-старому, иначе разошлись бы дубли H1.
    @Test(arguments: [
        ("<div>Чай</div>300 ₽", "Чай 300 ₽", "Чай300 ₽"), ("<div>Чай</div><span>улун</span>", "Чай улун", "Чайулун"),
        ("Чай<br>улун", "Чай улун", "Чай улун"), ("Глу<b>би</b><span>на</span>", "Глубина", "Глубина"), ("<s>1</s>00 ₽", "100 ₽", "100 ₽"),
        ("  Чай\n улун ", "Чай улун", "Чай улун"),
    ]) func headingsAndAnchors(_ body: String, _ new: String, _ old: String) {
        for (exclusion, expected) in [(ContentExclusion(), new), (ContentExclusion(list: ""), new), (nil, old)] {
            let r = HTMLAnalyzer.parse("<body><h1>\(body)</h1><h3>\(body)</h3><a href=/x>\(body)</a></body>", exclusion: exclusion)
            #expect(r.info.headings.map(\.text) == [expected, expected] && r.links.map(\.anchor) == [expected])
        }
    }
}
