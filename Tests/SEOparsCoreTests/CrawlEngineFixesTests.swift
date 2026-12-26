import Foundation
import Testing
@testable import SEOparsCore

/// Действие с обходом ровно на нужном запросе: сервер не отвечает, пока оно не выполнено. Без него тест гадал бы, успеет ли он за обходом на загруженной
/// или перегретой машине. Срабатывает один раз.
final class Hook: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () async -> Void)?

    func set(_ action: @escaping @Sendable () async -> Void) { lock.withLock { self.action = action } }

    func fire() {
        guard let action = lock.withLock({ let a = action; action = nil; return a }) else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached { await action(); done.signal() }
        done.wait()
    }
}

/// Движок обхода на чужих и неудобных данных (P-747-31, 33, 34, 38, 39).
@Suite struct CrawlEngineFixesTests {
    /// Настройки обхода тестового сайта: без паузы и sitemap, если тест не просит иначе.
    static func config(_ server: MiniServer, _ change: (inout CrawlConfig) -> Void = { _ in }) -> CrawlConfig {
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.delayMs, cfg.useSitemap) = (server.url("/"), 0, false)
        change(&cfg)
        return cfg
    }

    @MainActor static func start(_ cfg: CrawlConfig, in dir: URL) async throws -> CrawlSession {
        let session = CrawlSession(config: cfg)
        try await session.start(in: dir)
        return session
    }

    static func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)") }

    /// Ждёт условия, а не времени: на загруженной машине обход доходит до нужного места позже.
    @MainActor static func wait(_ what: String, for condition: () async -> Bool) async throws {
        for _ in 0..<600 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("не дождались: \(what)")
    }

    static func urlset(_ urls: [String]) -> String {
        "<?xml version=\"1.0\"?>\n<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n" + urls.map { "<url><loc>\($0)</loc></url>\n" }.joined() + "</urlset>"
    }

    static func index(_ urls: [String]) -> String { "<sitemapindex>" + urls.map { "<sitemap><loc>\($0)</loc></sitemap>" }.joined() + "</sitemapindex>" }

    /// Главная со ссылками на /p1…/pN.
    static func site(robots: String = "", pages: Int = 30) async throws -> MiniServer {
        try await MiniServer { r in
            if r.path == "/robots.txt" { return .init(robots, type: "text/plain") }
            if r.path == "/" { return .init((1...pages).map { "<a href=/p\($0)>\($0)</a>" }.joined()) }
            return .init("<h1>\(r.path)</h1>")
        }
    }

    /// Главная со ссылками на /p1…/pN и индекс из N файлов: в файле /sK.xml – страница /pK и /onlyK, на которую никто не ссылается. На запросе к `path`
    /// срабатывает `hook`.
    static func indexed(files: Int, robots: Mutex2 = Mutex2(""), at path: String = "", hook: Hook = Hook()) async throws -> MiniServer {
        let base = Mutex2("")
        let server = try await MiniServer { r in
            if r.path == path { hook.fire() }
            switch r.path {
            case "/robots.txt": return .init(robots.value, type: "text/plain")
            case "/sitemap.xml": return .init(index((1...files).map { "\(base.value)/s\($0).xml" }), type: "application/xml")
            case let p where p.hasSuffix(".xml"): return .init(urlset(["/p", "/only"].map { base.value + $0 + p.dropFirst(2).dropLast(4) }), type: "application/xml")
            case "/": return .init("<title>Главная</title>" + (1...files).map { "<a href=/p\($0)>\($0)</a>" }.joined())
            default: return .init("<title>\(r.path)</title>")
            }
        }
        base.value = String(server.url("/").dropLast())
        return server
    }

    static func sitemapRequests(_ server: MiniServer) -> Int { server.paths.count { $0.hasSuffix(".xml") } }

    // MARK: P-747-31: чужие числа

    /// Crawl-delay – чужое число: любое не роняет ни начало, ни продолжение обхода. Не число – строки как нет.
    @Test(arguments: [("99999999999999999999", 3_600_000), ("7200", 3_600_000), ("1,5", 1_500), ("0", 7), ("inf", 7), ("nan", 7), ("1e999", 7), ("-5", 7)])
    @MainActor func anyCrawlDelayIsSafe(_ value: String, _ ms: Int) async throws {
        let server = try await MiniServer(["/robots.txt": .init("User-agent: *\nCrawl-delay: \(value)\n", type: "text/plain"), "/": .init("<h1>1</h1>")])
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.start(Self.config(server) { $0.delayMs = 7 }, in: dir)
        await session.waitUntilIdle()
        let crawler = try #require(session.crawler)
        #expect(session.state == .finished && session.stats.status2xx == 1)
        #expect(await crawler.delay == .milliseconds(ms))
        // «Продолжить» применяет Crawl-delay другим местом кода.
        await crawler.start(delayMs: 6)
        await crawler.waitUntilIdle()
        #expect(await crawler.delay == .milliseconds(ms == 7 ? 6 : ms))
    }

    /// Домен xn-- с переполнением показывается как есть: он уже лежит в файле обхода, и падение повторялось бы при каждом показе.
    @Test func overflowingPunycodeIsShownAsIs() {
        #expect(URLNormalizer.display("https://xn--99999999999999999999.com/%D0%B0") == "https://xn--99999999999999999999.com/а")
        for digit in ["9", "z", "a", "0", "m9"] {
            for count in 1...63 { _ = Punycode.decode(String(repeating: digit, count: count)) }
        }
        #expect(Punycode.decode("ab-" + String(repeating: "9", count: 40)) == nil)
        #expect(Punycode.decodeHost("www.xn--e1afmkfd.xn--p1ai") == "www.пример.рф")
        // Retry-After – такое же чужое число.
        #expect(Crawler.retryAfter("9223372036854775807").map { min($0, Crawler.maxRateLimitPause) } == .seconds(60))
        #expect(Crawler.retryAfter("Wed, 16 Dec 999999999 10:00:30 GMT") == nil)
    }

    /// Задержка meta refresh – тоже чужое число: подробности проверки и инспектор считают её при каждом показе страницы.
    @Test(arguments: [("99999999999999999999; url=/x", "переход на /x через 2147483647 с"), (String(repeating: "9", count: 400), "перезагрузка этой же страницы через 2147483647 с"),
                      ("30; url=/x", "переход на /x через 30 с")])
    func anyMetaRefreshDelayIsSafe(_ content: String, _ expected: String) {
        #expect(HTMLAnalyzer.parse("<html><head><meta http-equiv=refresh content='\(content)'></head></html>").info.metaRefreshSummary == expected)
    }

    /// Остальные числа из ответа сервера и разметки, до которых доходит счёт.
    @Test(arguments: ["99999999999999999999", "9223372036854775807", "-9223372036854775808", "-2147483648", "1e999", "nan"]) func anyResponseNumberIsSafe(_ n: String) throws {
        let url = try #require(URL(string: "https://e.ru/"))
        let schema = #"{"@context":"https://schema.org","@type":"BreadcrumbList","itemListElement":[{"@type":"ListItem","position":N,"name":"1"},{"@type":"ListItem","position":"N","name":"2"}]}"#
        for body in ["", "<html><script type=\"application/ld+json\">\(schema.replacingOccurrences(of: "N", with: n))</script></html>"] {
            var res = FetchResult()
            (res.statusCode, res.body) = (200, Data(body.utf8))
            res.headers = ["content-type": "text/html", "content-length": n, "retry-after": n, "last-modified": "Sun, \(n) Dec \(n) \(n):00:00 GMT"]
            let page = Crawler.buildRecord(job: Crawler.Job(item: QueueItem(id: 0, depth: 0, priority: 0, seq: 1), url: "https://e.ru/", normalizer: URLNormalizer()), url: url, res: res).0
            var d = CrawlData(config: CrawlConfig())
            (d.urls, d.pages, d.startId) = (["https://e.ru/"], [page], 0)
            try StoreAnalyzerTests.inTemporaryDirectory { dir in
                let reader = try CrawlReader(StoreAnalyzer.analyze(StoreAnalyzerTests.save(d, in: dir)))
                #expect(try reader.order(sort: [.init(.sizeKB)]) == [0] && reader.rows([0]).count == 1)
                #expect(try reader.overview().responseMs == 0)
            }
            #expect(HTTPDate(try #require(page.headers["last-modified"])) == nil)
            _ = Crawler.retryAfter(n).map { min($0, Crawler.maxRateLimitPause) }
        }
    }

    // MARK: P-747-38: разбор

    /// `<meta charset>` прочитан как ASCII, значит, страница не в UTF-16: по WHATWG это UTF-8. Заголовок и BOM решают как раньше.
    @Test(arguments: ["utf-16", "UTF-16LE", "utf-16be", "unicode", "ucs-2"]) func metaCharsetUTF16IsUTF8(_ name: String) throws {
        let html = "<html><head><meta charset=\"\(name)\"><title>Чай улун</title></head></html>"
        let (text, charset) = HTMLTextDecoder.decode(Data(html.utf8), contentType: "text/html")
        #expect(text == html && charset == "utf-8")
        let utf16 = try #require(html.data(using: .utf16LittleEndian))
        #expect(HTMLTextDecoder.decode(utf16, contentType: "text/html; charset=utf-16le").text == html)
        #expect(HTMLTextDecoder.decode([0xFF, 0xFE] + utf16, contentType: nil).text == html)
    }

    @Test(arguments: [
        ("<https://e.ru/a,b/>; rel=\"canonical\"", "https://e.ru/a,b/"),
        ("<https://e.ru/canonical.css>; rel=preload; as=style", nil),
        ("<https://e.ru/canonical.css>; rel=preload; as=style, <https://e.ru/x>; rel=canonical", "https://e.ru/x"),
        ("<https://e.ru/x>; REL='Canonical', <https://e.ru/y>; rel=next", "https://e.ru/x"),
        ("<https://e.ru/1>; rel=\"next\",<https://e.ru/2>; title=\"a, b\"; rel=\"shortlink canonical\"", "https://e.ru/2"),
        ("<https://e.ru/x>; rel = canonical , <https://e.ru/y>; rel=next", "https://e.ru/x"),
        ("<https://e.ru/x>; rev=canonical", nil), ("<https://e.ru/x>; title=canonical", nil), ("<https://e.ru/canonical>", nil),
        ("canonical", nil), ("<https://e.ru/x; rel=canonical", nil), ("", nil),
    ] as [(String, String?)]) func canonicalFromLinkHeader(_ header: String, _ expected: String?) {
        #expect(Crawler.canonicalFromLinkHeader(header) == expected)
    }

    /// То же на записи страницы: canonical из заголовка попадает в ссылки, а стиль с «canonical» в имени – нет.
    @Test func linkHeaderBecomesCanonicalLink() throws {
        let url = "https://e.ru/a,b/?x=1"
        var res = FetchResult()
        (res.statusCode, res.body) = (200, Data("<html><title>1</title></html>".utf8))
        res.headers = ["content-type": "text/html", "link": "<https://e.ru/canonical.css>; rel=preload, <https://e.ru/a,b/>; rel=\"canonical\""]
        let job = Crawler.Job(item: QueueItem(id: 0, depth: 0, priority: 0, seq: 1), url: url, normalizer: URLNormalizer())
        let links = Crawler.buildRecord(job: job, url: try #require(URL(string: url)), res: res).1
        #expect(links.filter { $0.kind == .canonical }.map(\.url) == ["https://e.ru/a,b/"])
    }

    /// RFC 9309, 2.2.2: сравниваются октеты закодированного правила. Показывается правило по-прежнему как в robots.txt.
    @Test func longestRobotsRuleIsCountedInOctets() {
        let path = RobotsTxt.pathAndQuery(of: URLNormalizer().normalize("https://e.ru/каталог?page=2")!)
        for rule in ["/кат", "/%D0%BA%D0%B0%D1%82", "/%d0%ba%d0%b0%d1%82"] {
            let r = RobotsTxt(text: "User-agent: *\nAllow: /*?page=\nDisallow: \(rule)\n")
            #expect(!r.isAllowed(path, token: "seopars"))
            #expect(r.decisiveRule(path, token: "seopars")?.rule.line == "Disallow: \(rule)")
        }
        // Одно и то же правило двумя записями – равенство, побеждает Allow.
        #expect(RobotsTxt(text: "User-agent: *\nAllow: /кат\nDisallow: /%D0%BA%D0%B0%D1%82\n").isAllowed(path, token: "seopars"))
        #expect(RobotsTxt(text: "User-agent: *\nDisallow: /%D0%BA%D0%B0%D1%82\nAllow: /кат\n").isAllowed(path, token: "seopars"))
    }

    // MARK: P-747-34: список URL

    /// Адреса списка заданы явно: граница их не отбрасывает. Ссылки с них в режиме списка не обходятся.
    @Test(arguments: [CrawlScopeKind.host, .subdomains, .subfolder]) @MainActor func wholeListIsCrawled(_ scope: CrawlScopeKind) async throws {
        let server = try await Self.site()
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let list = ["/blog/a/", "/catalog/b/", "/blog/c/"].map(server.url)
        let session = try await Self.start(Self.config(server) { ($0.mode, $0.listURLs, $0.scope) = (.list, list, scope) }, in: dir)
        await session.waitUntilIdle()
        #expect(session.data.pages.map(\.url).sorted() == list.sorted())
        #expect(session.state == .finished && session.stats.queued == 0)
    }

    // MARK: P-747-53: подпапка

    /// «Только подпапка»: сам адрес папки – со слэшем и без, с параметрами – и всё под ним. `/blog-old` – другая папка.
    @Test(arguments: [
        ("/blog", ["/blog", "/blog/", "/blog/a", "/blog?page=2"]), ("/blog/", ["/blog", "/blog/", "/blog/a", "/blog?page=2"]),
        ("/blog?page=1", ["/blog", "/blog/", "/blog/a", "/blog?page=1", "/blog?page=2"]),
        ("/blog/index.html", ["/blog", "/blog/", "/blog/a", "/blog/index.html", "/blog?page=2"]),
        ("/", ["/", "/blog", "/blog-old", "/blog/", "/blog/a", "/blog?page=2", "/other"]),
    ] as [(String, [String])]) @MainActor func subfolderIncludesItsOwnAddress(_ start: String, _ expected: [String]) async throws {
        let links = ["/", "/blog", "/blog/", "/blog/a", "/blog-old", "/blog?page=2", "/other"].map { "<a href='\($0)'>\($0)</a>" }.joined()
        let server = try await MiniServer { $0.path == "/robots.txt" ? nil : .init(links) }
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.start(Self.config(server) { ($0.startURL, $0.scope) = (server.url(start), .subfolder) }, in: dir)
        await session.waitUntilIdle()
        #expect(session.data.pages.map { String($0.url.dropFirst(server.url("").count)) }.sorted() == expected)
    }

    /// Обычный сайт: `/blog` ведёт редиректом на `/blog/`.
    @Test @MainActor func subfolderFollowsSlashRedirect() async throws {
        let server = try await MiniServer { r in
            switch r.path {
            case "/robots.txt": nil
            case "/blog": .init("", status: "301 Moved Permanently", location: "/blog/")
            default: .init("<a href=/blog/a>1</a> <a href=/other>2</a>")
            }
        }
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.start(Self.config(server) { ($0.startURL, $0.scope) = (server.url("/blog"), .subfolder) }, in: dir)
        await session.waitUntilIdle()
        #expect(session.data.pages.map { "\($0.statusCode) \(CrawlScope.path(of: $0.url))" }.sorted() == ["200 /blog/", "200 /blog/a", "301 /blog"])
    }

    /// Стартовый адрес обходится всегда: ни фильтры, ни список расширений, ни граница его не отбрасывают, и «0 страниц» без причины не бывает.
    @Test(arguments: [CrawlScopeKind.host, .subdomains, .subfolder]) @MainActor func startIsNeverDropped(_ scope: CrawlScopeKind) async throws {
        let server = try await Self.site(pages: 1)
        for start in ["/blog", "/a/file.zip", "/v1.2", "/каталог?x=1"] {
            let dir = Self.folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let session = try await Self.start(Self.config(server) {
                ($0.startURL, $0.scope, $0.excludePatterns, $0.includePatterns) = (server.url(start), scope, ["."], ["/нет-такого/"])
            }, in: dir)
            await session.waitUntilIdle()
            #expect(session.stats.crawled == 1 && session.stats.queued == 0, "\(start) \(scope)")
        }
    }

    // MARK: P-747-35: неработающая настройка

    /// Настройка, которую обходчик молча пропустил бы, не даёт начать обход: окну и CLI отвечает одна и та же проверка.
    @Test func brokenSettingIsAStartProblem() {
        func problem(_ change: (inout CrawlConfig) -> Void) -> String? {
            var cfg = CrawlConfig()
            cfg.startURL = "https://e.ru/"
            change(&cfg)
            return Crawler.startProblem(cfg)
        }
        let area = "Область контента: нужно имя тега, .класс или #id, а не селектор: "
        #expect(problem { $0.contentExclusion.tags.append("div > a") } == area + "div > a")
        #expect(problem { $0.contentExclusion.classes = ["menu", "a b"] } == area + "a b")
        #expect(problem { $0.contentExclusion.ids = ["#"] } == area + "#")
        #expect(problem { $0.contentExclusion = ContentExclusion(list: "nav, .menu, #cookie") } == nil)
        #expect(problem { $0.contentExclusion = ContentExclusion(list: "") } == nil)

        for blank in ["", "  "] { #expect(problem { ($0.userAgentPreset, $0.customUserAgent) = (.custom, blank) } == "У заголовка User-Agent нет значения") }
        for bad in ["Робот/1", "X/1\nX-Token: 1"] {
            #expect(problem { ($0.userAgentPreset, $0.customUserAgent) = (.custom, bad) }?.hasPrefix("В значении заголовка User-Agent допустимы только") == true)
        }
        #expect(problem { ($0.userAgentPreset, $0.customUserAgent) = (.custom, "Мой бот") } != nil && problem { ($0.userAgentPreset, $0.customUserAgent) = (.custom, "X/1") } == nil)
        // Строка осталась от прошлого выбора и никуда не уйдёт.
        #expect(problem { $0.customUserAgent = "Робот/1" } == nil)

        #expect(problem { $0.zoneRules = [ZoneRule(zone: .nav, selector: ".menu"), ZoneRule(zone: .header, selector: "div::x")] } == "Зона ссылок «шапка»: ошибка в селекторе: div::x")
        // Регулярку внутри селектора ограничить нечем (P-747-59): у зоны она под тем же запретом, что и у своего поля.
        for selector in ["div:matches((a+)+$)", "p:matchesOwn(a)", "[class~=(a+)+$]"] {
            #expect(problem { $0.zoneRules = [ZoneRule(zone: .header, selector: selector)] } == "Зона ссылок «шапка»: в селекторе нельзя регулярку (:matches, [атрибут~=…])")
        }
        #expect(problem { $0.zoneRules = [ZoneRule(zone: .header, selector: "[class~=menu] > a")] } == nil)
        // Пустая строка – ещё не заполненное правило, как и у переписывания адресов: оно ничего не делает.
        #expect(problem { $0.zoneRules = [ZoneRule(zone: .header, selector: " "), ZoneRule(zone: .nav, selector: "nav > ul")] } == nil)
    }

    /// Обход, начатый раньше с такой настройкой, продолжается и в окне, и в CLI: на его числа она уже повлияла, и бросать его из-за неё незачем.
    @Test @MainActor func oldCrawlWithBrokenSettingResumes() async throws {
        let server = try await Self.site()
        let dir = Self.folder()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for inWindow in [true, false] {
            let file = try CLIArgumentsTests.pausedCrawl(server.url("/"), in: dir)
            defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + suffix) } }
            var cfg = try CrawlStore.open(at: file, readOnly: true).config()
            (cfg.userAgentPreset, cfg.customUserAgent, cfg.zoneRules) = (.custom, "", [ZoneRule(zone: .header, selector: "div::x")])
            cfg.contentExclusion.tags.append("div > a")
            try CrawlStore.open(at: file).saveConfig(cfg)
            #expect(Crawler.startProblem(cfg) != nil)
            if inWindow {
                let session = try await CrawlSession.open(file)
                #expect(session.canResume)
                session.resume()
                await session.waitUntilIdle()
                #expect(session.state == .finished && session.lastError == nil && session.stats.crawled == 2)
            } else {
                let r = try CLIArgumentsTests().run(["resume", file.path])
                #expect(r.code == 0 && r.err.isEmpty && r.out.contains("Страниц: 2, "), "\(r.err) \(r.out)")
            }
        }
    }

    // MARK: P-747-33: sitemap прочитан не до конца

    /// Неэкранированный «&»: адреса до ошибки в обходе, остальные файлы индекса читаются, а в журнале – файл и строка.
    @Test @MainActor func brokenSitemapIsReported() async throws {
        let base = Mutex2("")
        let server = try await MiniServer { r in
            switch r.path {
            case "/sitemap.xml": return .init(Self.index(["/bad.xml", "/good.xml", "/page.xml"].map { base.value + $0 }), type: "application/xml")
            case "/bad.xml": return .init(Self.urlset(["/1", "/2?a=1&b=2", "/3", "/4"].map { base.value + $0 }), type: "application/xml")
            case "/good.xml": return .init(Self.urlset([base.value + "/5"]), type: "application/xml")
            case "/robots.txt": return nil
            default: return .init("<html><title>\(r.path)</title><br></html>")
            }
        }
        base.value = String(server.url("/").dropLast())
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.start(Self.config(server) { $0.useSitemap = true }, in: dir)
        await session.waitUntilIdle()
        #expect(Set(session.data.sitemapIds.map(session.url)) == [server.url("/1"), server.url("/5")])
        let notes = session.messages.filter { $0.hasPrefix("sitemap ") }
        try #require(notes.count == 2)
        #expect(notes[0] == "sitemap \(server.url("/bad.xml")) прочитан не до конца: ошибка XML в строке 4. Прочитано адресов: 1, остальные SEOpars не видит: "
            + "проверка «Индексируемая страница не в sitemap» может сработать на них зря.")
        // Вместо файла – обычная страница с кодом 200.
        #expect(notes[1] == "sitemap \(server.url("/page.xml")): это не XML-файл sitemap, адреса из него не прочитаны")
        #expect(session.messages.contains("sitemap: 2 URL из 4 файл(ов)"))
    }

    /// Обрезан по размеру (больше 50 МБ): одна запись о размере, без ошибки XML, которую дал сам обрез. Файл ровно в предел разобран целиком – молчим.
    @Test func truncatedSitemapIsReported() {
        let whole = Data(Self.urlset(["https://e.ru/1", "https://e.ru/2", "https://e.ru/3"]).utf8)
        let cut = SitemapParser.parse(whole.dropLast(20))
        #expect(cut.urls.count == 2 && cut.errorLine == 5)
        let note = Crawler.sitemapProblem("https://e.ru/карта.xml", cut, truncated: true)
        #expect(note?.hasPrefix("sitemap https://e.ru/карта.xml прочитан не до конца: файл больше 50 МБ, прочитан до строки 5. Прочитано адресов: 2") == true)
        #expect(SitemapParser.parse(whole).errorLine == nil)
        #expect(Crawler.sitemapProblem("https://e.ru/s.xml", SitemapParser.parse(whole), truncated: true) == nil)
        // Пустая строка перед <?xml: номер – места ошибки, а не конца файла.
        #expect(SitemapParser.parse(Data("\n\n".utf8) + whole).errorLine == 3)
        // После закрытого корня адресов уже не бывает: что бы там ни стояло, прочитано всё.
        for tail in ["\nabc", "\0", "\n<!-- кэш -->\n<script>1</script>"] {
            let parsed = SitemapParser.parse(whole + Data(tail.utf8))
            #expect(parsed.urls.count == 3 && parsed.errorLine == nil && Crawler.sitemapProblem("https://e.ru/s.xml", parsed, truncated: false) == nil, "\(tail)")
        }
        // Адресов нет – это не sitemap, а если тег на месте – sitemap с ошибкой. Пустой sitemap – не ошибка.
        for page in ["<!doctype html>\n<html><br></html>", "Not found", "<html><body>404</body></html>", "https://e.ru/1\nhttps://e.ru/2\n"] {
            #expect(Crawler.sitemapProblem("https://e.ru/s.xml", SitemapParser.parse(Data(page.utf8)), truncated: false)?.contains("это не XML-файл sitemap") == true, "\(page)")
        }
        #expect(Crawler.sitemapProblem("https://e.ru/s.xml", SitemapParser.parse(Data("\n\n".utf8) + whole), truncated: false)?.contains("ошибка XML в строке 3. Прочитано адресов: 0") == true)
        #expect(Crawler.sitemapProblem("https://e.ru/s.xml", SitemapParser.parse(Data("<urlset></urlset>".utf8)), truncated: false) == nil)
        // Необъявленный префикс (image:) – не повод говорить об ошибке: файл прочитан весь.
        #expect(SitemapParser.parse(Data("<urlset><url><loc>a</loc><image:image/></url><url><loc>b</loc></url></urlset>".utf8)) == .init(urls: ["a", "b"]))
    }

    // MARK: P-747-39: «Пауза» и «Стоп»

    /// Десять потоков ждут Crawl-delay: обход встаёт раньше, чем пройдёт хотя бы одно ожидание (раньше – до десяти).
    @Test(arguments: [false, true]) @MainActor func crawlDelayWaitIsInterrupted(_ stop: Bool) async throws {
        let server = try await Self.site(robots: "User-agent: *\nCrawl-delay: 60\n")
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.start(Self.config(server) { $0.concurrency = 10 }, in: dir)
        let crawler = try #require(session.crawler)
        try await Self.wait("десять потоков ждут") { session.stats.inFlight == 10 }
        let requested = server.paths
        let begin = ContinuousClock.now
        if stop { await crawler.stop() } else { await crawler.pause() }
        await crawler.waitUntilIdle()
        #expect(ContinuousClock.now - begin < .seconds(60))
        await session.waitUntilIdle()

        #expect(session.state == (stop ? .finished : .paused) && session.canResume)
        #expect(session.stats.inFlight == 0 && session.stats.errors == 0)
        #expect(session.stats.crawled == 1 && session.stats.queued == 30)
        #expect(server.paths == requested && requested.count == 2)  // robots.txt и главная
        // В файле очередь та же и в том же порядке.
        #expect(try CrawlStore.open(at: #require(session.fileURL), readOnly: true).load().queue.map { session.url($0.id) } == (1...30).map { server.url("/p\($0)") })
    }

    /// Прерванные адреса возвращаются на свои места: после «Продолжить» запросы идут в прежнем порядке, каждый – один раз.
    /// Занятое потоками время сдано, а уменьшенная пауза действует сразу: прежних 60 с обход не ждёт ни разу.
    @Test(arguments: [CrawlMode.spider, .list]) @MainActor func interruptedAddressesKeepTheirPlace(_ mode: CrawlMode) async throws {
        let server = try await Self.site()
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let order = (1...30).map { "/p\($0)" }
        let session = try await Self.start(Self.config(server) {
            ($0.mode, $0.listURLs, $0.delayMs, $0.concurrency) = (mode, (["/"] + order).map(server.url), 60_000, 5)
        }, in: dir)
        try await Self.wait("потоки ждут") { session.stats.inFlight == 5 && session.stats.crawled == 1 }
        await session.crawler?.pause()
        await session.waitUntilIdle()
        #expect(session.state == .paused && session.stats.queued == 30)
        session.updateSpeed(concurrency: 1, delayMs: 0)
        let begin = ContinuousClock.now
        session.resume()
        await session.waitUntilIdle()
        #expect(ContinuousClock.now - begin < .seconds(50))
        #expect(session.state == .finished && session.data.pages.count == 31 && session.stats.errors == 0)
        #expect(server.paths == ["/robots.txt", "/"] + order)
    }

    /// Сервер, который на первый запрос страницы отвечает 429 без Retry-After – это 5 с, – и записывает время каждого.
    static func limiting(_ times: Mutex2, _ hook: Hook = Hook()) async throws -> MiniServer {
        try await MiniServer { r in
            if r.path == "/robots.txt" { return nil }
            times.value += "\(Date().timeIntervalSince1970) "
            guard times.value.split(separator: " ").count == 1 else { return .init("<h1>1</h1>") }
            hook.fire()
            return .init("", status: "429 Too Many Requests")
        }
    }

    /// Пауза, о которой попросил сайт (429), от «Паузы» и «Продолжить» не укорачивается.
    @Test @MainActor func rateLimitPauseSurvivesInterruption() async throws {
        let times = Mutex2(""), hook = Hook(), server = try await Self.limiting(times, hook)
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(server) {
            ($0.mode, $0.listURLs, $0.delayMs, $0.concurrency) = (.list, ["/a", "/b", "/c"].map(server.url), 60_000, 2)
        })
        hook.set { await session.crawler?.pause() }
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .paused && session.stats.queued == 3)
        session.updateSpeed(concurrency: 1, delayMs: 0)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.status2xx == 3)
        let t = times.value.split(separator: " ").compactMap { Double($0) }
        #expect(t.count == 4 && t[1] - t[0] > 4.5, "\(t)")
    }

    /// 429 пришёл, пока другой поток уже ждал своей очереди: он тоже ждёт, сколько просит сайт, а не идёт в занятое раньше время.
    @Test @MainActor func waitingThreadsHonourLaterRateLimit() async throws {
        var gaps: [Double] = []
        // Хватит одной удачной попытки: на загруженной машине ответ 429 мог дойти позже, чем подошла очередь второго потока. С ошибкой не удалась бы ни одна.
        for _ in 0..<3 where !gaps.contains(where: { $0 > 4.5 }) {
            let times = Mutex2(""), server = try await Self.limiting(times)
            let dir = Self.folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let session = try await Self.start(Self.config(server) {
                ($0.mode, $0.listURLs, $0.delayMs, $0.concurrency) = (.list, ["/a", "/b"].map(server.url), 2_000, 2)
            }, in: dir)
            await session.waitUntilIdle()
            #expect(session.state == .finished && session.stats.status2xx == 2)
            let t = times.value.split(separator: " ").compactMap { Double($0) }
            gaps.append(t[1] - t[0])
        }
        #expect(gaps.contains { $0 > 4.5 }, "\(gaps)")
    }

    /// «Стоп» посреди индекса, на ожидании Crawl-delay, после «Паузы» и ещё на robots.txt: остальные файлы не читаются, а «Продолжить» читает только их
    /// (P-747-61) – и в этом окне, и после открытия файла. Иначе страницы из них не обошлись бы, а остальные числились бы «не в sitemap».
    @Test(arguments: [("/robots.txt", false), ("/s3.xml", false), ("/s3.xml", true)]) @MainActor func stopInterruptsSitemap(_ path: String, _ afterPause: Bool) async throws {
        let hook = Hook(), server = try await Self.indexed(files: 20, at: path, hook: hook)
        for reopened in [false, true] {
            let before = Self.sitemapRequests(server), dir = Self.folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            var session = CrawlSession(config: Self.config(server) { $0.useSitemap = true })
            hook.set { [session] in
                if afterPause { await session.crawler?.pause() }
                await session.crawler?.stop()
            }
            try await session.start(in: dir)
            await session.waitUntilIdle()
            #expect(Self.sitemapRequests(server) - before == (path == "/robots.txt" ? 0 : 4))
            #expect(session.state == .paused && session.canResume && session.unfinishedQueue == 0 && session.stats.crawled == 0)
            #expect(session.messages.contains { $0.hasPrefix("sitemap прочитан не весь: обход остановлен, не прочитано файлов: \(path == "/robots.txt" ? 1 : 17)") }, "\(session.messages)")
            #expect(!session.messages.contains { $0.contains("предел") })
            let file = try #require(session.fileURL)
            #expect(try CrawlStore.open(at: file, readOnly: true).unfinishedQueue() == 0 && CrawlStore.summary(at: file)?.state == .paused)

            if reopened { session = try await CrawlSession.open(file) }
            let stopped = Self.sitemapRequests(server)
            session.resume()
            await session.waitUntilIdle()
            #expect(Self.sitemapRequests(server) - stopped == (path == "/robots.txt" ? 21 : 17))
            #expect(try CrawlStore.open(at: file, readOnly: true).meta(SitemapProgress.key) == nil)
            #expect(session.state == .finished && !session.canResume && session.stats.crawled == 41 && session.stats.status2xx == 41)
            #expect(session.messages.contains("sitemap: 40 URL из 21 файл(ов)"), "\(session.messages)")
            #expect(session.summary?.count(.notInSitemap) == 1)  // только главная
        }
    }

    /// Файл не загрузился, а потом обход остановили: «Продолжить» запрашивает его снова, но прочитанные – нет (P-747-61). Иначе пропавшая на минуту сеть
    /// стоила бы страниц. Индекс к этому времени сменился в robots.txt – новый тоже прочитан.
    @Test(arguments: ["503 Service Unavailable", "404 Not Found", "200 OK"]) @MainActor func failedSitemapIsReadAgain(_ status: String) async throws {
        let hook = Hook(), isFixed = Mutex2(""), base = Mutex2("")
        let server = try await MiniServer { r in
            if r.path == "/s3.xml" { hook.fire() }
            switch r.path {
            case "/robots.txt": return .init("Sitemap: \(base.value)/sitemap.xml\n" + (isFixed.value.isEmpty ? "" : "Sitemap: \(base.value)/new.xml\n"), type: "text/plain")
            case "/sitemap.xml": return .init(Self.index((1...4).map { "\(base.value)/s\($0).xml" }), type: "application/xml")
            // Страница сайта вместо файла – тоже не прочитан.
            case "/s2.xml" where isFixed.value.isEmpty: return .init("<html><body>Технические работы</body></html>", status: status)
            case let p where p.hasSuffix(".xml"): return .init(Self.urlset([base.value + "/only" + p.dropFirst().dropLast(4)]), type: "application/xml")
            default: return .init("<title>\(r.path)</title>")
            }
        }
        base.value = String(server.url("/").dropLast())
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(server) { $0.useSitemap = true })
        hook.set { [session] in await session.crawler?.stop() }
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .paused && server.paths.filter { $0.hasSuffix(".xml") } == ["/sitemap.xml", "/s1.xml", "/s2.xml", "/s3.xml"])
        isFixed.value = "да"
        let again = try await CrawlSession.open(try #require(session.fileURL))
        again.resume()
        await again.waitUntilIdle()
        #expect(server.paths.filter { $0.hasSuffix(".xml") }.dropFirst(4).sorted() == ["/new.xml", "/s2.xml", "/s4.xml"])
        #expect(Set(again.data.pages.map(\.url)) == Set(["/", "/onlys1", "/onlys2", "/onlys3", "/onlys4", "/onlynew"].map(server.url)))
        #expect(again.messages.contains("sitemap: 5 URL из 6 файл(ов)"), "\(again.messages)")
    }

    /// Crawl-delay относится и к файлам sitemap: о нём сказано сразу, и ожидание прерывается.
    @Test @MainActor func stopInterruptsWaitBetweenSitemaps() async throws {
        let server = try await Self.indexed(files: 20, robots: Mutex2("User-agent: *\nCrawl-delay: 60"))
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.start(Self.config(server) { $0.useSitemap = true }, in: dir)
        try await Self.wait("о Crawl-delay сказано сразу") { session.messages == ["Crawl-delay из robots.txt: 60.0 с"] }
        try await Self.wait("индекс загружен") { Self.sitemapRequests(server) == 1 }
        let begin = ContinuousClock.now
        await session.crawler?.stop()
        await session.waitUntilIdle()
        #expect(ContinuousClock.now - begin < .seconds(60) && Self.sitemapRequests(server) == 1 && session.state == .paused && session.canResume)
    }

    /// «Пауза» чтение sitemap не прерывает.
    @Test @MainActor func pauseLetsSitemapFinish() async throws {
        let hook = Hook(), server = try await Self.indexed(files: 6, at: "/s2.xml", hook: hook)
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(server) { $0.useSitemap = true })
        hook.set { await session.crawler?.pause() }
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .paused && session.stats.crawled == 0 && session.stats.queued == 13 && Self.sitemapRequests(server) == 7)
        #expect(!session.messages.contains { $0.contains("не весь") })
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.data.pages.count == 13 && Self.sitemapRequests(server) == 7)
    }

    /// Обход удаляют, пока читается sitemap: он встаёт, не дочитывая, и больше ничего не запрашивает. Не удалился – его можно продолжить, и sitemap читается с места остановки.
    @Test @MainActor func deletionInterruptsSitemap() async throws {
        let robots = Mutex2("User-agent: *\nCrawl-delay: 5"), server = try await Self.indexed(files: 4, robots: robots)
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.start(Self.config(server) { $0.useSitemap = true }, in: dir)
        try await Self.wait("индекс загружен") { Self.sitemapRequests(server) >= 1 }
        let file = try #require(session.fileURL), before = Self.sitemapRequests(server)
        await #expect(throws: StoreError.self) { try await CrawlLibrary.moveToTrash(file, closing: [session]) { _ in throw CocoaError(.fileWriteNoPermission) } }
        // Один файл мог быть уже в пути.
        #expect(Self.sitemapRequests(server) <= before + 1)
        robots.value = ""
        let again = try await CrawlSession.open(file)
        #expect(again.state == .paused && again.canResume)
        again.resume()
        await again.waitUntilIdle()
        #expect(again.state == .finished && again.stats.crawled == 9 && again.data.sitemapIds.count == 8)
    }

    /// Выход из приложения, пока читается sitemap: обход встаёт сам, а не бросается через пять секунд, и потом продолжается.
    @Test @MainActor func quitInterruptsSitemap() async throws {
        let robots = Mutex2("User-agent: *\nCrawl-delay: 60"), server = try await Self.indexed(files: 4, robots: robots)
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.start(Self.config(server) { $0.useSitemap = true }, in: dir)
        try await Self.wait("индекс загружен") { Self.sitemapRequests(server) == 1 }
        // «Пауза» перед этим нажата – чтение она не прервала, а выход прерывает.
        session.pause()
        await session.prepareForQuit(timeout: .seconds(50))
        #expect(session.state == .paused && Self.sitemapRequests(server) == 1)
        robots.value = ""
        defer { #expect(Self.sitemapRequests(server) == 5) }  // индекс прочитан до выхода, остались четыре файла
        let again = try await CrawlSession.open(try #require(session.fileURL))
        #expect(again.state == .paused && again.canResume)
        again.resume()
        await again.waitUntilIdle()
        #expect(again.state == .finished && again.stats.crawled == 9)
    }

    /// «Пауза» на последней странице: обходить больше нечего – обход завершён сразу, а не «Пауза» без «Продолжить».
    @Test @MainActor func pauseOnLastPageFinishes() async throws {
        let hook = Hook(), server = try await MiniServer { r in
            if r.path == "/" { hook.fire() }
            return r.path == "/robots.txt" ? nil : .init("<title>1</title>")
        }
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(server))
        hook.set { await session.crawler?.pause() }
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .finished && !session.canResume && session.stats.crawled == 1)
        #expect(try CrawlStore.open(at: #require(session.fileURL), readOnly: true).state() == .finished)
    }

    /// Сервер с проверкой cookie: первый ответ на каждый адрес – редирект на него же.
    static func cookieChecking(_ hook: Hook = Hook()) async throws -> MiniServer {
        try await MiniServer { r in
            if r.path == "/robots.txt" { return nil }
            let cookie = "c\(r.path.dropFirst())=1"
            if r.headers["cookie"]?.contains(cookie) == true { return .init("<h1>\(r.path)</h1>") }
            hook.fire()
            return .init("", status: "302 Found", location: r.path, cookie: cookie + "; Path=/")
        }
    }

    /// Второй запрос страницы тоже ждёт паузу. Прерванная на нём страница возвращается в очередь, а не пишется редиректом на саму себя.
    @Test @MainActor func cookieCheckWaitIsInterrupted() async throws {
        let hook = Hook(), server = try await Self.cookieChecking(hook)
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(server) { ($0.acceptCookies, $0.delayMs) = (true, 60_000) })
        hook.set { await session.crawler?.pause() }
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .paused && session.stats.crawled == 0 && session.stats.queued == 1)
        session.updateSpeed(concurrency: 1, delayMs: 0)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.data.pages.map(\.statusCode) == [200])
    }

    /// Загрузку исходного кода «Пауза» не прерывает: на ней его и смотрят.
    @Test @MainActor func sourceLoadsWhilePaused() async throws {
        let hook = Hook(), server = try await Self.cookieChecking(hook)
        let dir = Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(server) {
            ($0.acceptCookies, $0.delayMs, $0.mode, $0.listURLs) = (true, 100, .list, ["/x", "/y"].map(server.url))
        })
        hook.set { await session.crawler?.pause() }
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .paused)
        guard case .loaded("<h1>/other</h1>", _, nil) = await session.loadSource(server.url("/other")) else {
            Issue.record("исходный код на паузе не загрузился")
            return
        }
    }
}
