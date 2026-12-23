import Foundation
import Testing
@testable import SEOparsCore

/// Закрытые стенды (P-1069): вход по логину и паролю, подсказки про 401, robots.txt и noindex. Связка ключей не участвует: `MemoryVault`, у CLI –
/// пароль в переменной окружения. Отрисовка с паролем – в RenderTests.swift: она должна идти по очереди с остальными.
@Suite struct BasicAuthTests {
    static let login = "демо", password = " s3cret:é пароль "
    static let encoded = Data("\(login):\(password)".utf8).base64EncodedString()
    static let vault = MemoryVault([CrawlConfig.passwordName(login): password])

    /// Стенд, закрытый целиком: robots.txt запрещает всё, страницы – в noindex. Чужой хост – localhost, туда уводят редиректы sitemap и /leak.
    static func stand(robots: String = "User-agent: *\nDisallow: /", authenticate: String? = "Basic realm=\"stand\"") async throws -> MiniServer {
        try await MiniServer { r in
            let port = r.headers["host"]?.split(separator: ":").last ?? ""
            if r.headers["host"]?.hasPrefix("localhost") == true {
                return .init("<urlset><url><loc>http://127.0.0.1:\(port)/orphan</loc></url></urlset>", type: "application/xml")
            }
            guard r.headers["authorization"] == "Basic \(encoded)" else { return .init("<h1>401</h1>", status: "401 Unauthorized", authenticate: authenticate) }
            switch r.path {
            case "/robots.txt": return .init(robots, type: "text/plain")
            case "/sitemap.xml", "/leak": return .init("", status: "302 Found", location: "http://localhost:\(port)\(r.path)")
            case "/": return .init("<head><meta name=robots content=noindex></head><h1>Стенд</h1><a href=/a>A</a> <a href=/leak>Утечка</a>")
            case "/a", "/orphan": return .init("<head><meta name=robots content='noindex, follow'></head><h1>\(r.path)</h1>")
            default: return nil
            }
        }
    }

    static func config(_ server: MiniServer, login: String = login, robots: Bool = false) -> CrawlConfig {
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.login, cfg.robotsMode, cfg.delayMs) = (server.url("/"), login, robots ? .respect : .ignore, 0)
        return cfg
    }

    static func expectNoSecret(_ text: String, _ place: String) {
        for secret in [password, password.trimmingCharacters(in: .whitespaces), encoded] { #expect(!text.contains(secret), "секрет: \(place)") }
    }

    /// Условие карточки: стенд обходится целиком вместе с robots.txt и sitemap, пароль есть только в запросах к нему.
    @Test @MainActor func loginOpensStandAndSecretStaysOut() async throws {
        let server = try await Self.stand()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(server), headerVault: Self.vault)
        try await session.start(in: dir)
        await session.waitUntilIdle()
        let origin = server.url("").count
        #expect(Set(session.data.pages.map { "\($0.statusCode) " + $0.url.dropFirst(origin) }) == ["200 /", "200 /a", "200 /orphan", "302 /leak"])

        let foreign = server.requests.filter { $0.headers["host"]?.hasPrefix("localhost") == true }
        let own = server.requests.filter { $0.headers["host"]?.hasPrefix("localhost") != true }
        #expect(foreign.count == 1 && foreign[0].headers["authorization"] == nil)
        // Сразу, не дожидаясь 401, и по одному запросу на адрес.
        #expect(own.allSatisfy { $0.headers["authorization"] == "Basic \(Self.encoded)" })
        #expect(own.map(\.path).sorted() == ["/", "/a", "/leak", "/orphan", "/robots.txt", "/sitemap.xml"])

        guard case .loaded = await session.loadSource(server.url("/a")) else {
            Issue.record("исходный код не загрузился")
            return
        }

        let csv = dir.appendingPathComponent("csv")
        try FileManager.default.createDirectory(at: csv, withIntermediateDirectories: true)
        try CrawlExport(try #require(session.reader)).writeAll(to: csv)
        var files = 0
        for path in try FileManager.default.subpathsOfDirectory(atPath: dir.path) {
            guard let bytes = try? Data(contentsOf: dir.appendingPathComponent(path)) else { continue }  // сама папка csv
            for secret in [Self.password.trimmingCharacters(in: .whitespaces), Self.encoded] {
                #expect(bytes.range(of: Data(secret.utf8)) == nil, "секрет: \(path)")
            }
            files += 1
        }
        #expect(files > 8, "проверены файл обхода, -wal и CSV")
        #expect(try CrawlStore.open(at: try #require(session.fileURL), readOnly: true).config().login == Self.login)
        Self.expectNoSecret(session.messages.joined(), "журнал")
        #expect(session.messages.filter { $0.contains("пароль уйдёт открытым текстом") }.count == 1)

        // Стенд закрыт noindex – об этом говорит и окно, и отчёт; после открытия файла – то же.
        #expect(session.accessNotice?.hasPrefix("Все страницы закрыты noindex (3): проверки дублей") == true, "\(session.accessNotice ?? "нет")")
        let reopened = try await CrawlSession.open(try #require(session.fileURL), headerVault: MemoryVault())
        await reopened.waitUntilIdle()
        #expect(reopened.accessNotice == session.accessNotice)
    }

    /// `Disallow: /`: обход останавливается на первой странице и говорит почему – в журнале, в окне и в открытом заново файле.
    @Test @MainActor func robotsClosingTheWholeSiteIsExplained() async throws {
        let server = try await Self.stand()
        let r = try await AccessTests.crawl(Self.config(server, robots: true), vault: Self.vault)
        defer { AccessTests.remove(r.file) }
        #expect(r.stats.blocked == r.stats.crawled && r.stats.crawled == 2)  // главная и адрес из sitemap
        let notices = r.messages.filter { $0.hasPrefix("robots.txt запрещает весь сайт (User-agent: *, Disallow: /)") }
        #expect(notices.count == 1 && notices[0].contains("--no-robots"), "\(r.messages)")
        let reopened = try await CrawlSession.open(r.file, headerVault: MemoryVault())
        await reopened.waitUntilIdle()
        #expect(reopened.accessNotice == notices.first)
    }

    /// Закрыт только раздел, с которого начали, или только главная – сайт открыт, подсказки нет.
    @Test func closedSectionIsNotAClosedSite() {
        var cfg = CrawlConfig()
        cfg.startURL = "https://e.com/private/"
        var stats = CrawlStats()
        stats.add(PageRecord(id: 0, url: cfg.startURL, state: .blockedByRobots))
        func notice(_ robots: String?, final: Bool = true) -> String? { stats.accessNotice(cfg, robotsText: robots, final: final) }
        for robots in ["User-agent: *\nDisallow: /private/", "User-agent: *\nDisallow: /$", "User-agent: Googlebot\nDisallow: /", "", nil] {
            #expect(notice(robots) == nil, "\(robots ?? "нет")")
        }
        #expect(notice("User-agent: *\nDisallow: /*")?.contains("Disallow: /*") == true)
        #expect(notice("User-agent: *\nDisallow: /", final: false) == nil)
        cfg.userAgentPreset = .googlebot
        #expect(notice("User-agent: Googlebot\nDisallow: /")?.contains("User-agent: googlebot") == true)
        stats.add(PageRecord(id: 1, url: "https://e.com/a", state: .fetched))
        #expect(notice("User-agent: *\nDisallow: /\nAllow: /a") == nil)
    }

    @Test func noindexNoticeNeedsEveryPage() {
        var o = CrawlReader.Overview()
        #expect(o.noindexNotice == nil)
        (o.content, o.noindex) = (3, 2)
        #expect(o.noindexNotice == nil)
        o.noindex = 3
        #expect(o.noindexNotice != nil)
    }

    // MARK: - Ответ 401

    static func notice(_ pages: [PageRecord], login: String = "", start: String = "https://e.com/", final: Bool = true) -> String? {
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.login) = (start, login)
        var stats = CrawlStats()
        pages.forEach { stats.add($0) }
        return stats.accessNotice(cfg, robotsText: nil, final: final)
    }

    static func page(_ path: String, _ status: Int, authenticate: String? = "Basic realm=\"x\"", scheme: String = "https") -> PageRecord {
        var p = PageRecord(id: 0, url: "\(scheme)://e.com\(path)", state: .fetched)
        (p.statusCode, p.headers) = (status, authenticate.map { ["www-authenticate": $0] } ?? [:])
        return p
    }

    @Test func passwordNotice() {
        let home = Self.page("/", 401)
        #expect(Self.notice([home])?.hasPrefix("Сайт закрыт паролем (код 401 – 1). Укажите логин и пароль") == true)
        #expect(Self.notice([home], login: "demo")?.hasPrefix("Сайт не принял логин и пароль (код 401 – 1). Проверьте логин demo") == true)
        #expect(Self.notice([Self.page("/", 401, authenticate: "Digest realm=\"x\", Basic realm=\"x\"")], login: "demo")?.hasPrefix("Сайт не принял") == true)
        for other in ["Digest realm=\"x\"", "Bearer", nil] {
            #expect(Self.notice([Self.page("/", 401, authenticate: other)], login: "demo")?.contains("не по логину и паролю HTTP Basic") == true)
        }
        // Свой заголовок Authorization: совет «укажите логин» привёл бы к ошибке «заданы и логин, и заголовок».
        var header = CrawlConfig(), stats = CrawlStats()
        (header.startURL, header.customHeaders) = ("https://e.com/", [CustomHeader(name: "Authorization")])
        stats.add(home)
        #expect(stats.accessNotice(header, robotsText: nil, final: true)?.hasPrefix("Сайт не принял ваш заголовок Authorization") == true)
        // Обход по https, а сайт увёл на http: пароль туда не ушёл, дело не в нём.
        let plain = Self.page("/", 401, scheme: "http")
        #expect(Self.notice([plain], login: "demo")?.hasPrefix("Обход начат по https, а сайт ведёт на http") == true)
        #expect(Self.notice([plain], login: "demo", start: "http://e.com/")?.hasPrefix("Сайт не принял") == true)
        // Пока обход идёт, одного ответа мало.
        #expect(Self.notice([home], final: false) == nil && Self.notice((0..<10).map { Self.page("/\($0)", 401) }, final: false) != nil)
        // Живой сайт с закрытым разделом.
        #expect(Self.notice([Self.page("/", 200)] + (0..<100).map { Self.page("/admin/\($0)", 401) }) == nil)
        #expect(Self.notice([home, Self.page("/a", 404), Self.page("/b", 500)]) == nil)
    }

    /// Без пароля и с неверным: одна запись в журнале, по одному запросу на адрес – несколько неверных попыток стенд может принять за подбор.
    @Test @MainActor func closedStandIsExplained() async throws {
        let server = try await Self.stand()
        for (login, vault, text) in [("", MemoryVault(), "Сайт закрыт паролем"), (Self.login, MemoryVault([CrawlConfig.passwordName(Self.login): "другой"]), "Сайт не принял логин и пароль")] {
            let seen = server.requests.count
            let r = try await AccessTests.crawl(Self.config(server, login: login, robots: true), vault: vault)
            defer { AccessTests.remove(r.file) }
            #expect(r.data.pages.map(\.statusCode) == [401] && r.data.pages[0].headers["www-authenticate"] == "Basic realm=\"stand\"")
            #expect(r.messages.filter { $0.hasPrefix(text) }.count == 1, "\(r.messages)")
            #expect(server.requests.dropFirst(seen).map(\.path).sorted() == ["/", "/robots.txt", "/sitemap.xml"])
            let reopened = try await CrawlSession.open(r.file, headerVault: MemoryVault())
            await reopened.waitUntilIdle()
            #expect(reopened.accessNotice?.hasPrefix(text) == true)
        }
    }

    /// 401 без WWW-Authenticate – тоже код ответа, а не ошибка сети.
    @Test func plain401IsAStatus() async throws {
        let server = try await Self.stand(authenticate: nil)
        let r = try await AccessTests.crawl(Self.config(server, login: ""))
        defer { AccessTests.remove(r.file) }
        #expect(r.data.pages.map(\.statusCode) == [401] && r.data.pages[0].error == nil)
    }

    // MARK: - Хранение и границы

    /// Нет пароля – обход не продолжается и говорит почему; появился – продолжается, Связка читается один раз.
    @Test @MainActor func resumeTakesPasswordOnce() async throws {
        final class CountingVault: HeaderVault {
            let reads = Mutex2("")
            func value(site: String, name: String) throws -> String? {
                reads.value += "|"
                return try BasicAuthTests.vault.value(site: site, name: name)
            }
            func save(_ value: String, site: String, name: String) {}
        }
        let server = try await Self.stand()
        let cfg = Self.config(server)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString).seocrawl")
        defer { AccessTests.remove(file) }
        let store = try CrawlStore.create(at: file, config: cfg)
        var w = StoreWrite()
        w.newURLs = [URLEntry(id: 0, url: server.url("/"))]
        w.queueAdd = [QueueItem(id: 0, depth: 0, priority: 0, seq: 1)]
        w.meta["startId"] = Data("0".utf8)
        try store.write(w)
        try store.saveState(.paused)

        let closed = try await CrawlSession.open(file, headerVault: MemoryVault())
        closed.resume()
        await closed.waitUntilIdle()
        #expect(closed.state == .paused && closed.canResume && server.requests.isEmpty)
        #expect(closed.lastError?.hasPrefix("Для логина \(Self.login) нет пароля в Связке ключей (сайт 127.0.0.1)") == true, "\(closed.lastError ?? "нет")")

        let vault = CountingVault()
        let session = try await CrawlSession.open(file, headerVault: vault)
        await session.waitUntilIdle()
        #expect(vault.reads.value.isEmpty)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.status2xx == 2 && vault.reads.value == "|")
    }

    @Test func passwordBelongsToSiteAndLogin() throws {
        let vault = MemoryVault()
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.login) = ("https://www.stand.ru/x", "Demo")
        try cfg.saveHeaderValues([CrawlConfig.passwordField: Self.password + "\n"], to: vault)
        #expect(try cfg.headerValues(from: vault)["Authorization"]?.secret == "Basic " + Data("Demo:\(Self.password)".utf8).base64EncodedString())
        // «é» и «й» из двух символов – так текст приходит из имён файлов и аргументов – дают тот же заголовок.
        var decomposed = cfg
        decomposed.login = "Демой".decomposedStringWithCanonicalMapping
        let name = CrawlConfig.passwordName("Демой")
        #expect(try decomposed.headerValues(from: MemoryVault([name: Self.password.decomposedStringWithCanonicalMapping]))["Authorization"]?.secret
            == "Basic " + Data("Демой:\(Self.password)".utf8).base64EncodedString())
        // Пустое поле не стирает сохранённый пароль.
        try cfg.saveHeaderValues([CrawlConfig.passwordField: ""], to: vault)
        #expect(Crawler.accessProblem(cfg, vault: vault) == nil)
        for (start, login) in [("https://other.ru/", "Demo"), ("https://stand.ru/", "demo"), ("https://stand.ru/", "admin")] {
            (cfg.startURL, cfg.login) = (start, login)
            #expect(Crawler.accessProblem(cfg, vault: vault)?.contains("нет пароля") == true, "\(start) \(login)")
        }
        // Запись с паролем и свой заголовок одного сайта не путаются.
        var header = CrawlConfig()
        (header.startURL, header.customHeaders) = ("https://stand.ru/", [CustomHeader(name: "Authorization")])
        #expect(Crawler.accessProblem(header, vault: vault)?.contains("нет значения") == true)
        #expect(throws: StoreError.self) {
            var bad = CrawlConfig()
            (bad.startURL, bad.login) = ("https://stand.ru/", "demo")
            try bad.saveHeaderValues([CrawlConfig.passwordField: "a\r\nX-Evil: 1"], to: vault)
        }
    }

    @Test func passwordGoesOnlyToTheSite() throws {
        func sent(_ url: String, start: String) throws -> Bool {
            var cfg = CrawlConfig()
            (cfg.startURL, cfg.login) = (start, Self.login)
            var access = SiteAccess(cfg)
            access.headers = try cfg.headerValues(from: Self.vault)
            var dumped = ""
            dump(access, to: &dumped)
            Self.expectNoSecret(dumped + "\(access)" + String(reflecting: access), "отладочный вывод")
            let u = URL(string: url)!, fetcher = Fetcher(timeout: 1, maxConnections: 1, access: access)
            func credential(_ method: String) -> URLCredential? {
                fetcher.credential(for: URLProtectionSpace(host: u.host()!, port: u.port ?? (u.scheme == "https" ? 443 : 80), protocol: u.scheme, realm: "x", authenticationMethod: method))
            }
            let basic = credential(NSURLAuthenticationMethodHTTPBasic)
            #expect(basic == nil || basic?.user == Self.login && basic?.password == Self.password)
            #expect(credential(NSURLAuthenticationMethodHTTPDigest) == nil && credential(NSURLAuthenticationMethodNTLM) == nil)
            let header = fetcher.request(u, userAgent: "x").value(forHTTPHeaderField: "Authorization") != nil
            #expect(header == (basic != nil), "заголовок и ответ на запрос пароля расходятся: \(url)")
            return header
        }
        for url in ["https://stand.ru/robots.txt", "https://www.stand.ru/a"] { #expect(try sent(url, start: "https://stand.ru/"), "\(url)") }
        for url in ["http://stand.ru/", "https://evil.org/", "https://stand.ru.evil.org/", "https://sub.stand.ru/"] { #expect(try !sent(url, start: "https://stand.ru/"), "\(url)") }
        // Стенд без https: разрешено, с предупреждением.
        #expect(try sent("http://stand.ru/", start: "http://stand.ru/") && sent("https://stand.ru/", start: "http://stand.ru/"))
        var cfg = CrawlConfig()
        cfg.startURL = "http://stand.ru/"
        #expect(cfg.passwordWarning == nil)
        cfg.login = "demo"
        #expect(cfg.passwordWarning?.contains("открытым текстом") == true)
        for start in ["https://stand.ru/", "stand.ru", ""] {
            cfg.startURL = start
            #expect(cfg.passwordWarning == nil, "\(start)")
        }
    }

    @Test func proxyDoesNotGetThePassword() throws {
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.login) = ("http://stand.ru/", Self.login)
        var access = SiteAccess(cfg)
        access.headers = try cfg.headerValues(from: Self.vault)
        let proxy = URLProtectionSpace(proxyHost: "stand.ru", port: 80, type: NSURLProtectionSpaceHTTPProxy, realm: "x", authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        #expect(Fetcher(timeout: 1, maxConnections: 1, access: access).credential(for: proxy) == nil)
    }

    @Test func badSettingsAreStartProblems() throws {
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.login) = ("https://stand.ru/", "demo")
        #expect(Crawler.startProblem(cfg) == nil)
        cfg.login = "demo:\(Self.password)"
        #expect(Crawler.startProblem(cfg)?.contains("двоеточия") == true)
        Self.expectNoSecret(Crawler.startProblem(cfg) ?? "", "ошибка логина")
        #expect(cfg.withoutCredentials.login.isEmpty)
        cfg.login = "de\nmo"
        #expect(Crawler.startProblem(cfg)?.contains("управляющих символов") == true)
        (cfg.login, cfg.customHeaders) = ("demo", [CustomHeader(name: "authorization")])
        #expect(Crawler.startProblem(cfg)?.contains("свой заголовок Authorization") == true)
        // Продолжение обхода `startProblem` не спрашивает.
        #expect(Crawler.accessProblem(cfg, vault: MemoryVault(["authorization": "x", CrawlConfig.passwordName("demo"): "y"]))?.contains("свой заголовок Authorization") == true)
        // Файл версии до 0.15 – без логина.
        #expect(try JSONDecoder().decode(CrawlConfig.self, from: Data(#"{"startURL":"https://e.com/"}"#.utf8)).login == "")
    }

    // MARK: - Пароль внутри адреса

    @Test(arguments: ["https://demo:s3cret@stand.ru/", "demo:s3cret@stand.ru", "HTTP://demo:s3cret@stand.ru/a?b=c", "https://demo@stand.ru/", " https://demo:s3cret@stand.ru",
                      "https://demo:s3/cret@stand.ru/", "https://demo:s3#cret@stand.ru/", "https://demo:s3?cret@stand.ru/", "https://demo:s3\\cret@stand.ru/", "ftp://demo:s3cret@stand.ru/"])
    func addressWithPasswordIsRefused(_ address: String) throws {
        var spider = CrawlConfig(), list = CrawlConfig(), sitemap = CrawlConfig()
        spider.startURL = address
        (list.mode, list.listURLs) = (.list, ["https://stand.ru/", address])
        (sitemap.startURL, sitemap.sitemapURL) = ("https://stand.ru/", address)
        for (cfg, place) in [(spider, "адреса сайта"), (list, "адреса № 2 в списке"), (sitemap, "адреса sitemap")] {
            let problem = try #require(Crawler.startProblem(cfg))
            #expect(problem.hasPrefix("Уберите логин и пароль из \(place)") && !problem.contains("s3"), "\(problem)")
            // Черновик настроек приложения пишется на диск при каждом изменении.
            let saved = String(decoding: try JSONEncoder().encode(cfg.withoutCredentials), as: UTF8.self)
            #expect(!saved.contains("s3") && !saved.contains("cret"), "\(saved)")
        }
        #expect(list.withoutCredentials.listURLs == ["https://stand.ru/"])
    }

    @Test(arguments: ["https://stand.ru/", "stand.ru:8080", "https://stand.ru:8080/@user", "https://stand.ru/a@b", "https://stand.ru/?mail=a@b.ru", "https://stand.ru/#a:b@c",
                      "http://127.0.0.1:18990/", "https://чай.рф/@чай", ""])
    func ordinaryAddressIsNotRefused(_ address: String) {
        #expect(!CrawlConfig.hasCredentials(address))
    }

    // MARK: - CLI

    @Test(arguments: [
        (["--user", "demo:s3cret"], "Неверное значение --user: нужен один логин"),
        (["--user", ""], "логин пуст"),
        (["--user"], "У ключа --user нет значения"),
        (["--user", "demo", "--header", "Authorization: Bearer s3cret"], "свой заголовок Authorization"),
        (["--password", "s3cret"], "Неизвестный ключ: --password"),
        (["https://demo:s3cret@example.com/"], "Лишний аргумент: адрес с логином и паролем"),
        (["--user", "demo"], "Неверный пароль: Пароль пуст"),
    ]) func cliRejectsBadLogin(_ options: [String], _ expected: String) throws {
        let r = try CLIArgumentsTests().run(["crawl", "https://example.com/"] + options, environment: ["SEOPARS_PASSWORD": ""])
        #expect(r.code == 1 && r.err.contains(expected), "\(r.err)")
        #expect(!r.err.contains("s3cret") && r.out.isEmpty && r.files.isEmpty, "\(r.err)")
    }

    @Test func cliRefusesPasswordInAddress() throws {
        let r = try CLIArgumentsTests().run(["crawl", "https://demo:s3cret@example.com/"])
        #expect(r.code == 1 && r.err.contains("Уберите логин и пароль из адреса сайта") && r.err.contains("--user"))
        #expect(!r.err.contains("s3cret") && r.files.isEmpty, "\(r.err)")
    }

    @Test func cliCrawlsStandWithPasswordFromEnvironment() async throws {
        let server = try await Self.stand()
        let arguments = ["crawl", server.url("/"), "--user", Self.login, "--delay", "0", "--out", "x.seocrawl"]
        let open = try CLIArgumentsTests().run(arguments + ["--no-robots"], environment: ["SEOPARS_PASSWORD": Self.password])
        #expect(open.code == 0 && open.out.contains("2xx 3") && open.out.contains("Все страницы закрыты noindex (3)"), "\(open.out) \(open.err)")
        #expect(open.out.contains("пароль уйдёт открытым текстом"))
        let closed = try CLIArgumentsTests().run(arguments, environment: ["SEOPARS_PASSWORD": Self.password])
        #expect(closed.out.components(separatedBy: "robots.txt запрещает весь сайт").count == 2, "\(closed.out)")
        let wrong = try CLIArgumentsTests().run(arguments, environment: ["SEOPARS_PASSWORD": "другой"])
        #expect(wrong.out.components(separatedBy: "Сайт не принял логин и пароль").count == 2, "\(wrong.out)")
        for r in [open, closed, wrong] { Self.expectNoSecret(r.out + r.err, "вывод CLI") }
    }
}
