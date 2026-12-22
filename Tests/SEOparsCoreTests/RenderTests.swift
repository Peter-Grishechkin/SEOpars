import Foundation
import Network
import SEOparsRender
import Testing
@testable import SEOparsCore

/// Сравнение ответа сервера со страницей после JavaScript (P-30): чистая логика, без WebKit.
@Suite struct RenderComparisonTests {
    static func compare(_ server: String, _ rendered: String, ignored: [String] = CrawlConfig().ignoredParams) async throws -> RenderComparison {
        var cfg = CrawlConfig()
        cfg.startURL = "https://e.com/"
        cfg.ignoredParams = ignored
        return try #require(await Crawler(config: cfg, store: nil).compareRendered("https://e.com/cat/", server: server, rendered: rendered))
    }

    @Test func showsWhatAppearedAfterJavaScript() async throws {
        let c = try await Self.compare(
            "<body><a href=/>Дом</a> <a href=/old/>Старый</a> <a href='https://other.ru/'>Чужой</a></body>",
            """
            <body><h1>Чай</h1> <h2>Улун</h2> <h2>Пуэр</h2> <a href=/>Дом</a> <a href=/#x>Дом</a>
            <a href='/a/?utm_source=x'>A</a> <a href='https://www.e.com/b/'>B</a> <a href=https://other.ru/x>Чужой</a></body>
            """)
        #expect(c.rows == [
            .init(name: "H1", server: "нет", rendered: "Чай", change: .added, note: "появился после JavaScript"),
            .init(name: "Первый H2", server: "нет", rendered: "Улун", change: .added, note: "появился после JavaScript"),
            .init(name: "Слов", server: "3", rendered: "8", change: .added, note: "+5"),
            .init(name: "Внутренних ссылок, без повторов", server: "2", rendered: "3", change: .changed, note: "появилось 2, исчезло 1"),
        ])
        // Адреса – как у обходчика: без utm, чужой сайт не в счёт, www – тот же сайт.
        #expect(c.addedLinks == ["https://e.com/a/", "https://www.e.com/b/"])
        #expect(c.removedLinks == ["https://e.com/old/"])
    }

    @Test func sameChangedAndRemoved() async throws {
        let html = "<h1>Чай</h1> <h2>Улун</h2> <a href=/a/>A</a>"
        #expect(try await Self.compare(html, html).rows.allSatisfy { $0.change == .same && $0.note == "без изменений" })
        let c = try await Self.compare(html, "<h1></h1><p>Пусто</p>")
        #expect(c.rows.map(\.change) == [.changed, .removed, .removed, .removed])
        #expect(c.rows.map(\.rendered) == ["(пусто)", "нет", "1", "0"])
        #expect(c.rows[2].note == "−2" && c.rows[3].note == "исчезло 1")
    }

    /// Слова считаются как при обходе: текст сразу после закрытого блока – отдельное слово (P-747-20).
    @Test func wordsAfterClosedBlockAreNotGlued() async throws {
        #expect(try await Self.compare("<div>один</div>два", "<nav>меню</nav>один<div>два</div>три").rows[2].note == "+2")
        #expect(try await Self.compare("<div>один</div>два", "").server.words == 2)
    }

    @Test func relativeLinksFollowBaseHref() async throws {
        let c = try await Self.compare("<base href=/shop/><a href=tea>T</a>", "<base href=/shop/><a href=tea>T</a><a href=cup>C</a>")
        #expect(c.server.internalLinks == ["https://e.com/shop/tea"])
        #expect(c.addedLinks == ["https://e.com/shop/cup"])
    }
}

/// Отрисовка в WKWebView без окна на экране (P-30). По одной: новая отрисовка отменяет прежнюю.
@Suite(.serialized) @MainActor struct PageRendererTests {
    static let agent = "TestAgent/30"

    /// Отрисованный HTML или текст ошибки.
    func render(_ server: MiniServer, _ path: String = "/", limit: Duration = .seconds(20)) async -> (html: String, settled: Bool, stoppedAt: String?) {
        switch await PageRenderer.render(server.url(path), userAgent: Self.agent, limit: limit) {
        case .rendered(let html, let settled, let stoppedAt): (html, settled, stoppedAt)
        case .failed(let message): ("Ошибка: \(message)", false, nil)
        }
    }

    /// То, ради чего карточка: содержимое приходит отдельным запросом, медленнее тихой паузы, а рисует его кадр анимации.
    @Test func waitsForSlowRequestAndAnimationFrame() async throws {
        let server = try await MiniServer([
            "/": .init("""
            <!doctype html><body><div id=a></div><div id=b></div><script>
            const put = (id, html) => requestAnimationFrame(() => { document.getElementById(id).innerHTML = html; });
            fetch('/api').then(r => r.json()).then(d => put('a', '<h1>' + d.h1 + '</h1>'));
            const x = new XMLHttpRequest(); x.open('GET', '/api'); x.onload = () => put('b', '<h2>' + navigator.userAgent + '</h2>'); x.send();
            </script></body>
            """),
            "/api": .init(#"{"h1":"Каталог"}"#, type: "application/json", delay: 2.5),
        ])
        let r = await render(server)
        #expect(r.html.contains("<h1>Каталог</h1>") && r.html.contains("<h2>\(Self.agent)</h2>"), "\(r.html)")
        #expect(r.settled && r.stoppedAt == nil)
        #expect(server.agents == [Self.agent])
    }

    /// Заголовки ответа приходят сразу, а тело – медленнее тихой паузы: запрос закончен, когда прочитано тело.
    @Test func waitsForSlowResponseBody() async throws {
        let server = try await MiniServer([
            "/": .init("<!doctype html><h1></h1><script>fetch('/api').then(r => r.text()).then(t => { document.querySelector('h1').textContent = t; });</script>"),
            "/api": .init("Каталог", type: "text/plain; charset=utf-8", bodyDelay: 2.5),
        ])
        let r = await render(server)
        #expect(r.html.contains("<h1>Каталог</h1>") && r.settled, "\(r.html)")
    }

    /// Диалоги, новые окна, загрузка файла и уход на другой адрес не мешают снять страницу и ничего не открывают.
    @Test func blocksDialogsWindowsDownloadsAndLeaving() async throws {
        let server = try await MiniServer([
            "/": .init("""
            <!doctype html><body><a id=f href="/file.zip" download>Файл</a><iframe src="/frame"></iframe><h1></h1><script>
            alert('1'); const c = confirm('2'), p = prompt('3'), w = window.open('/popup');
            document.querySelector('h1').textContent = [c, p, w].join(' ');
            document.getElementById('f').click();
            setTimeout(() => { location.href = 'http://other.test/x'; }, 300);
            </script></body>
            """),
            "/frame": .init("<p>Внутри</p>"),
        ])
        let r = await render(server)
        #expect(r.html.contains("<h1>false  </h1>"), "\(r.html)")  // confirm – «Отмена», prompt и window.open – null
        #expect(r.settled && r.stoppedAt == "http://other.test/x")
        #expect(server.paths.sorted() == ["/", "/frame"])
    }

    /// Защита от роботов часто ставит куку и перезагружает страницу: это тот же адрес, такой переход разрешён.
    @Test func followsReloadOfTheSamePage() async throws {
        let server = try await MiniServer(["/": .init("""
            <!doctype html><body><script>
            if (document.cookie.includes('ok=1')) document.body.innerHTML = '<h1>Пустили</h1>';
            else { document.cookie = 'ok=1'; location.reload(); }
            </script></body>
            """)])
        let r = await render(server)
        #expect(r.html.contains("<h1>Пустили</h1>") && r.settled, "\(r.html)")
        // Следующая отрисовка куку прежней не видит: снова два запроса.
        _ = await render(server)
        #expect(server.paths == ["/", "/", "/", "/"])
    }

    /// Страница, которая меняется без конца, снимается на пределе ожидания; зависшая – ошибка, а не вечное ожидание.
    @Test func limitStopsRestlessAndHungPages() async throws {
        let server = try await MiniServer([
            "/clock": .init("<!doctype html><h1>Часы</h1><p></p><script>setInterval(() => { document.querySelector('p').textContent = Date.now(); }, 100);</script>"),
            "/hung": .init("<!doctype html><h1>Цикл</h1><script>setTimeout(() => { while (true) {} }, 100);</script>"),
            "/silent": .init("<h1>Поздно</h1>", delay: 5),
        ])
        let clock = await render(server, "/clock", limit: .seconds(3))
        #expect(clock.html.contains("<h1>Часы</h1>") && !clock.settled, "\(clock.html)")
        #expect(await render(server, "/hung", limit: .seconds(2)).html == "Ошибка: Скрипты страницы зависли, её HTML получить не удалось")
        #expect(await render(server, "/silent", limit: .seconds(1)).html == "Ошибка: Страница не загрузилась за 1 с")
    }

    /// Сервер мог ответить отрисовке иначе, чем обходчику: это ошибка, а не «содержимое после JavaScript».
    @Test func explainsWhyPageWasNotRendered() async throws {
        let server = try await MiniServer([
            "/403": .init("<h1>Нельзя</h1>", status: "403 Forbidden"),
            "/moved": .init("", status: "302 Found", location: "/403"),
            "/pdf": .init("%PDF", type: "application/pdf"),
        ])
        #expect(await render(server, "/403").html == "Ошибка: При отрисовке страница ответила кодом 403")
        #expect(await render(server, "/moved").html == "Ошибка: При отрисовке страница перенаправила на \(server.url("/403"))")
        #expect(await render(server, "/pdf").html == "Ошибка: При отрисовке пришла не HTML-страница: application/pdf")
        let closed = try await MiniServer([:]).url("/")  // сервер уже закрыт
        #expect(await PageRenderer.render(closed, userAgent: Self.agent) == .failed("Нет соединения с сервером"))
    }

    /// Выбрали другую страницу – задача отменена; начали новую отрисовку – прежняя прервана.
    @Test func cancelledByTaskAndByNextRender() async throws {
        let server = try await MiniServer(["/slow": .init("<h1>Медленно</h1>", delay: 5), "/": .init("<h1>Быстро</h1>")])
        let started = ContinuousClock.now
        let cancelled = Task { await render(server, "/slow").html }
        try await Task.sleep(for: .milliseconds(300))
        cancelled.cancel()
        #expect(await cancelled.value == "Ошибка: Отменено")
        let replaced = Task { await render(server, "/slow").html }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await render(server, "/").html.contains("<h1>Быстро</h1>"))
        #expect(await replaced.value == "Ошибка: Отменено")
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    /// P-23: страница за белым списком отрисовывается с заголовком и cookie обхода; скрипты страницы получают cookie, но не заголовок.
    @Test func whitelistedPageGetsHeadersAndCookies() async throws {
        let server = try await MiniServer { r in
            if r.path == "/api" { return .init("<p>\(r.headers["cookie"] ?? "нет")</p>") }
            guard r.headers["x-token"] == "s3cret", r.headers["cookie"]?.contains("rr=ok") == true else {
                return .init("", status: "307 Temporary Redirect", location: r.path + "?__rr=1", cookie: "rr=ok; Path=/")
            }
            return .init("<body><h1>Пустили</h1><div id=a></div><script>fetch('/api').then(r => r.text()).then(t => { document.getElementById('a').innerHTML = t; });</script></body>")
        }
        var cfg = CrawlConfig()
        cfg.startURL = server.url("/")
        cfg.customHeaders = [CustomHeader(name: "X-Token"), CustomHeader(name: "Cookie")]
        cfg.acceptCookies = true
        let crawler = Crawler(config: cfg, store: nil, headerVault: MemoryVault(["X-Token": "s3cret", "Cookie": "own=1"]))
        guard case .loaded = await crawler.loadSource(server.url("/")) else {
            Issue.record("исходный код не загрузился")
            return
        }
        let result = await PageRenderer.render(server.url("/"), userAgent: Self.agent, fetcher: crawler.fetcher)
        guard case .rendered(let html, true, nil) = result else {
            Issue.record("не отрисовалась: \(result)")
            return
        }
        #expect(html.contains("<h1>Пустили</h1>"))
        let api = try #require(server.requests.last { $0.path == "/api" })
        #expect(Set((api.headers["cookie"] ?? "").components(separatedBy: "; ")) == ["own=1", "rr=ok"] && api.headers["x-token"] == nil)
        // Без доступа обхода – та же страница, что видит посторонний.
        guard case .failed = await PageRenderer.render(server.url("/"), userAgent: Self.agent) else {
            Issue.record("страница открылась без доступа")
            return
        }
    }

    /// P-23: редирект при отрисовке останавливается до запроса – на чужой хост не уходит ни заголовок, ни сам запрос.
    @Test func redirectToForeignHostGetsNothing() async throws {
        let target = Mutex2("")
        let server = try await MiniServer { r in
            r.path == "/" ? .init("", status: "302 Found", location: target.value) : .init("<h1>Чужой</h1>")
        }
        target.value = server.url("/x").replacingOccurrences(of: "127.0.0.1", with: "localhost")
        var cfg = CrawlConfig()
        cfg.startURL = server.url("/")
        cfg.customHeaders = [CustomHeader(name: "X-Token"), CustomHeader(name: "Cookie")]
        let crawler = Crawler(config: cfg, store: nil, headerVault: MemoryVault(["X-Token": "s3cret", "Cookie": "own=1"]))
        _ = await crawler.loadSource(server.url("/"))
        let result = await PageRenderer.render(server.url("/"), userAgent: Self.agent, fetcher: crawler.fetcher)
        #expect(result == .failed("При отрисовке страница перенаправила на \(target.value)"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(server.requests.count == 2 && server.requests.allSatisfy { $0.path == "/" && $0.headers["x-token"] == "s3cret" && $0.headers["cookie"] == "own=1" }, "\(server.requests)")
    }

    /// Условие карточки на фикстуре: H1 каталога есть только после JavaScript, а у обычной страницы разницы нет совсем –
    /// значит, числа ответа сервера и отрисованной страницы сравнимы.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3"))) func fixtureCatalogAndPlainPage() async throws {
        let port = Int.random(in: 20_000...60_000)
        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        fixture.arguments = ["-I", URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fixture_server.py").path, "\(port)"]
        fixture.standardError = FileHandle.nullDevice
        try fixture.run()
        defer { fixture.terminate() }

        var cfg = CrawlConfig()
        cfg.startURL = "http://127.0.0.1:\(port)/"
        let crawler = Crawler(config: cfg, store: nil)
        func compare(_ path: String) async throws -> RenderComparison {
            let address = cfg.startURL + path
            var source = await crawler.loadSource(address)
            for _ in 0..<50 where source == .failed("Нет соединения с сервером") {  // фикстура ещё запускается
                try await Task.sleep(for: .milliseconds(100))
                source = await crawler.loadSource(address)
            }
            guard case .loaded(let server, _, _) = source,
                  case .rendered(let html, true, nil) = await PageRenderer.render(address, userAgent: cfg.userAgent) else {
                throw URLError(.badServerResponse)
            }
            return try #require(await crawler.compareRendered(address, server: server, rendered: html))
        }
        let catalog = try await compare("js-catalog")
        #expect(catalog.rows[0] == .init(name: "H1", server: "нет", rendered: "Каталог на JavaScript", change: .added, note: "появился после JavaScript"))
        #expect(catalog.rows[2].note == "+3" && catalog.addedLinks.isEmpty)
        for path in ["about/", "images", "head-noscript"] {
            let plain = try await compare(path)
            #expect(plain.server == plain.rendered && plain.server.words > 100)
        }
    }
}

/// Сервер на свободном порту: ответы с задержкой, кодом и Location, чего не умеет URLProtocol – WebKit ходит в сеть сам.
final class MiniServer: @unchecked Sendable {
    struct Reply: Sendable {
        var body: String, type: String, status: String, location: String?, cookie: String?, delay: Double, bodyDelay: Double
        init(_ body: String, type: String = "text/html; charset=utf-8", status: String = "200 OK", location: String? = nil,
             cookie: String? = nil, delay: Double = 0, bodyDelay: Double = 0) {
            (self.body, self.type, self.status, self.location, self.cookie, self.delay, self.bodyDelay) = (body, type, status, location, cookie, delay, bodyDelay)
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "mini-server")
    /// Запрос, как он пришёл: путь с параметрами и заголовки с именами в нижнем регистре.
    struct Request: Sendable { var path: String, headers: [String: String] }
    private var log: [Request] = []

    convenience init(_ routes: [String: Reply]) async throws {
        try await self.init { routes[$0.path] }
    }

    init(_ reply: @escaping @Sendable (Request) -> Reply?) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: queue)
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let lines = String(decoding: data ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")
                guard let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) else { return c.cancel() }
                var request = Request(path: path, headers: [:])
                for line in lines.dropFirst() {
                    guard let colon = line.range(of: ": ") else { continue }
                    request.headers[line[..<colon.lowerBound].lowercased()] = String(line[colon.upperBound...])
                }
                self.log.append(request)
                let r = reply(request) ?? Reply("", status: "404 Not Found")
                let head = "HTTP/1.1 \(r.status)\r\nContent-Type: \(r.type)\r\nContent-Length: \(r.body.utf8.count)\r\nConnection: close\r\n"
                    + (r.location.map { "Location: \($0)\r\n" } ?? "") + (r.cookie.map { "Set-Cookie: \($0)\r\n" } ?? "")
                self.queue.asyncAfter(deadline: .now() + r.delay) {
                    c.send(content: Data((head + "\r\n").utf8), completion: .contentProcessed { _ in })
                    self.queue.asyncAfter(deadline: .now() + r.bodyDelay) {
                        c.send(content: Data(r.body.utf8), completion: .contentProcessed { _ in c.cancel() })
                    }
                }
            }
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: queue)
        }
    }

    deinit { listener.cancel() }

    func url(_ path: String) -> String { "http://127.0.0.1:\(listener.port!.rawValue)\(path)" }
    var paths: [String] { queue.sync { log.map(\.path) } }
    var agents: Set<String> { queue.sync { Set(log.map { $0.headers["user-agent"] ?? "" }) } }
    var requests: [Request] { queue.sync { log } }
}
