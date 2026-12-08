import Foundation
import Testing
@testable import SEOparsCore

@Suite struct HTMLAnalyzerTests {
    @Test func extractsMetaHeadingsLinks() {
        let html = """
        <html lang="ru"><head>
        <title>Заголовок   страницы</title>
        <meta name="Description" content="Описание">
        <meta name="robots" content="noindex, nofollow">
        <meta name="yandex" content="noindex">
        <meta property="og:title" content="OG">
        <link rel="canonical" href="https://example.com/page/">
        <link rel="alternate" hreflang="en" href="https://example.com/en/">
        </head><body>
        <svg><title>иконка</title></svg>
        <header><a href="/">Логотип</a></header>
        <nav><a href="/catalog/">Каталог</a></nav>
        <div class="elementor-nav-menu"><a href="/menu-item">Пункт</a></div>
        <main><h1>Главный</h1><h2>Раздел</h2><h4>Пропуск</h4>
        <p>Раз два три</p>
        <a href="/x" rel="nofollow sponsored">X</a>
        <a href="/img"><img src="a.png" alt="Картинка"></a>
        <img src="b.png">
        </main>
        <footer><a href="/contacts">Контакты</a></footer>
        <script>var a = "не текст";</script>
        </body></html>
        """
        let r = HTMLAnalyzer.parse(html)
        #expect(r.info.titles == ["Заголовок страницы"])
        #expect(r.info.descriptions == ["Описание"])
        #expect(r.info.metaRobots == ["noindex, nofollow"])
        #expect(r.info.metaYandex == ["noindex"])
        #expect(r.info.canonicals == ["https://example.com/page/"])
        #expect(r.info.hreflang.first?.lang == "en")
        #expect(r.info.lang == "ru")
        #expect(r.info.headings.map(\.level) == [1, 2, 4])
        #expect(r.info.imagesCount == 2)
        #expect(r.info.imagesWithoutAlt == 1)
        #expect(!r.info.contentHash.isEmpty)
        let byHref = Dictionary(r.links.map { ($0.href, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(byHref["/"]?.zone == .header)
        #expect(byHref["/catalog/"]?.zone == .nav)
        #expect(byHref["/menu-item"]?.zone == .nav)
        #expect(byHref["/contacts"]?.zone == .footer)
        #expect(byHref["/x"]?.zone == .content)
        #expect(byHref["/x"]?.rel == [.nofollow, .sponsored])
        #expect(byHref["/img"]?.kind == .image)
        #expect(byHref["/img"]?.anchor == "Картинка")
    }
}

@Suite struct AnalyzerTests {
    func page(_ id: Int32, _ url: String, status: Int = 200, title: String = "Нормальный заголовок страницы для теста",
              h: [Heading] = [Heading(level: 1, text: "H1")], hash: String? = nil) -> PageRecord {
        var p = PageRecord(id: id, url: url, state: .fetched)
        p.statusCode = status
        p.contentType = "text/html"
        if status == 200 {
            var info = HTMLInfo()
            info.titles = [title]
            info.descriptions = [String(repeating: "о", count: 100) + "\(id)"]
            info.headings = h
            info.wordCount = 200
            info.contentHash = hash ?? "hash\(id)"
            p.html = info
        }
        return p
    }

    @Test func linksDepthAndIssues() {
        var cfg = CrawlConfig()
        cfg.startURL = "https://e.com/"
        var d = CrawlData(config: cfg)
        d.urls = ["https://e.com/", "https://e.com/a", "https://e.com/b", "https://e.com/404", "https://e.com/r", "https://e.com/orphan", "https://e.com/A"]
        d.startId = 0
        let pages = [
            page(0, d.urls[0], title: "Главная страница сайта для теста ок"),
            page(1, d.urls[1], title: "Дубль заголовка страницы для теста ок"),
            page(2, d.urls[2], title: "Дубль заголовка страницы для теста ок", h: [Heading(level: 2, text: "до"), Heading(level: 1, text: "H1")]),
            page(3, d.urls[3], status: 404),
            { var p = page(4, d.urls[4], status: 301); p.redirectTo = 1; p.redirectURL = d.urls[1]; return p }(),
            page(5, d.urls[5], title: "Сирота: страница сайта для теста ок"),
        ]
        for p in pages { d.pageIndex[p.id] = d.pages.count; d.pages.append(p) }
        func link(_ s: Int32, _ t: Int32, _ kind: LinkKind = .anchor, rel: RelFlags = []) -> LinkRecord {
            LinkRecord(source: s, target: t, anchor: "a", rel: rel, kind: kind, zone: .content, external: false)
        }
        d.links = [link(0, 1), link(0, 3), link(0, 4), link(1, 2, rel: .nofollow), link(4, 1, .redirect)]
        d.sitemapIds = [5]

        let a = CrawlAnalyzer.analyze(d)
        #expect(a.metrics[0]?.depth == 0)
        #expect(a.metrics[1]?.depth == 1)
        #expect(a.metrics[2]?.depth == 2)
        #expect(a.metrics[5]?.depth == nil)
        #expect(a.metrics[1]?.uniqueInlinks == 1)
        #expect(a.issues[.brokenInternalLinks] == [0])
        #expect(a.issues[.linksToRedirects] == [0])
        #expect(a.issues[.internalNofollow] == [1])
        #expect(a.issues[.client4xx] == [3])
        #expect(Set(a.issues[.titleDuplicate] ?? []) == [1, 2], "\(a.issues[.titleDuplicate] ?? []) \(a.metrics[2]?.indexability as Any)")
        #expect(a.issues[.headingBeforeH1] == [2])
        #expect(a.issues[.orphanPages] == [5])
        #expect(a.metrics[4]?.indexability == .redirect(301))
        #expect(a.redirects[4]?.finalId == 1)
    }

    @Test func redirectChainSteps() {
        var d = CrawlData(config: CrawlConfig())
        d.urls = ["https://e.com/a", "http://e.com/a", "https://e.com/a/", "https://e.com/x", "https://e.com/y", "https://e.com/gone"]
        func redirect(_ id: Int32, to: Int32, status: Int = 301) -> PageRecord {
            var p = page(id, d.urls[Int(id)], status: status); p.redirectTo = to; p.redirectURL = d.urls[Int(to)]; return p
        }
        // 0 → 1 → 2 (200); 3 ↔ 4 петля; 5 ведёт на адрес, который не загружался.
        let pages = [redirect(0, to: 1), redirect(1, to: 2, status: 302), page(2, d.urls[2]), redirect(3, to: 4), redirect(4, to: 3)]
        for p in pages { d.pageIndex[p.id] = d.pages.count; d.pages.append(p) }
        var gone = redirect(5, to: 0); gone.redirectTo = nil; gone.redirectURL = "https://other.test/"
        d.pageIndex[5] = d.pages.count; d.pages.append(gone)

        let chain = CrawlAnalyzer.redirectChain(from: 0, in: d)
        #expect(chain.map(\.url) == [d.urls[0], d.urls[1], d.urls[2]])
        #expect(chain.map(\.status) == [301, 302, 200])
        #expect(CrawlAnalyzer.redirectChain(from: 3, in: d).map(\.url) == [d.urls[3], d.urls[4], d.urls[3]])
        #expect(CrawlAnalyzer.redirectChain(from: 5, in: d) == [RedirectStep(url: d.urls[5], status: 301), RedirectStep(url: "https://other.test/", status: nil)])
        #expect(CrawlAnalyzer.redirectChain(from: 2, in: d).isEmpty)
    }

    @Test func skippedLevel() {
        #expect(CrawlAnalyzer.hasSkippedLevel([Heading(level: 1, text: ""), Heading(level: 3, text: "")]))
        #expect(!CrawlAnalyzer.hasSkippedLevel([Heading(level: 1, text: ""), Heading(level: 2, text: ""), Heading(level: 2, text: ""), Heading(level: 1, text: "")]))
        // Начало с H2 — это не «пропуск», а «H2 до H1» / «нет H1».
        #expect(!CrawlAnalyzer.hasSkippedLevel([Heading(level: 2, text: ""), Heading(level: 3, text: "")]))
    }

    @Test func xRobots() {
        #expect(CrawlAnalyzer.xRobotsNoindex("noindex", bot: "yandex"))
        #expect(CrawlAnalyzer.xRobotsNoindex("googlebot: noindex", bot: "googlebot"))
        #expect(!CrawlAnalyzer.xRobotsNoindex("googlebot: noindex", bot: "yandex"))
        #expect(!CrawlAnalyzer.xRobotsNoindex("unavailable_after: 25 Jun 2030", bot: ""))
    }

    @Test func variantKey() {
        #expect(CrawlAnalyzer.variantKey("https://e.com/Page/") == CrawlAnalyzer.variantKey("https://e.com/page"))
        #expect(CrawlAnalyzer.variantKey("https://e.com/") == "https://e.com/")
    }

    @Test func lengthVerdictMatchesThresholds() {
        let t = Thresholds()  // title 30–65
        func v(_ n: Int, present: Bool = true, content: Bool = true) -> LengthVerdict {
            .of(length: n, present: present, min: t.titleMin, max: t.titleMax, isContent: content)
        }
        #expect(v(29) == .tooShort && v(29).cellText(29) == "29 ↓")
        #expect(v(30) == .normal && v(65) == .normal && v(65).cellText(65) == "65")
        #expect(v(66) == .tooLong && v(66).cellText(66) == "66 ↑")
        #expect(v(66).spokenText(66) == "66, длиннее порога")
        #expect(v(0, present: false) == .missing && v(0, present: false).cellText(0) == "нет")
        #expect(v(0, present: false, content: false) == .notApplicable)
        #expect(v(80, content: false).cellText(80) == "—")
    }
}

/// Старые обходы и черновик настроек записаны без новых полей — они должны читаться.
@Suite struct CompatibilityTests {
    /// JSON значения без перечисленных ключей (по пути «ключ.ключ»).
    func json<T: Encodable>(_ value: T, removing paths: [String]) throws -> Data {
        var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
        for path in paths {
            let parts = path.split(separator: ".").map(String.init)
            if parts.count == 1 { obj.removeValue(forKey: parts[0]) }
            else if var inner = obj[parts[0]] as? [String: Any] {
                inner.removeValue(forKey: parts[1])
                obj[parts[0]] = inner
            }
        }
        return try JSONSerialization.data(withJSONObject: obj)
    }

    @Test func configWithoutNewThresholds() throws {
        var cfg = CrawlConfig()
        cfg.thresholds.minWords = 150
        let data = try json(cfg, removing: ["thresholds.h1Max", "thresholds.h2Max", "thresholds.altMax"])
        let back = try JSONDecoder().decode(CrawlConfig.self, from: data)
        #expect(back.thresholds.minWords == 150)
        #expect(back.thresholds.h1Max == 70 && back.thresholds.h2Max == 70 && back.thresholds.altMax == 100)
    }

    @Test func pageWithoutNewHTMLFields() throws {
        var p = PageRecord(id: 7, url: "https://e.com/", state: .fetched)
        var info = HTMLInfo()
        info.titles = ["Старый обход"]
        info.imagesWithoutAlt = 2
        p.html = info
        let data = try json(p, removing: ["html.imagesEmptyAlt", "html.imagesEmptyAltSamples", "html.altLengths", "html.longestAlts"])
        let back = try JSONDecoder().decode(PageRecord.self, from: data)
        #expect(back.html?.titles == ["Старый обход"])
        #expect(back.html?.imagesWithoutAlt == 2)
        #expect(back.html?.imagesEmptyAlt == 0 && back.html?.altLengths == [])
    }

    /// № 103 и № 112: записи страниц до 2026-11-12 без новых полей читаются, проверки head по ним молчат.
    @Test func pageWithoutHeadAndContentTypeFields() throws {
        var p = PageRecord(id: 0, url: "https://e.com/", state: .fetched)
        p.statusCode = 200
        p.contentType = "text/html"
        p.sniffedHTML = true
        var info = HTMLInfo()
        info.titles = ["Старый обход"]
        info.headCount = 1
        info.bodyCount = 1
        info.headHiddenTags = ["canonical"]
        p.html = info
        let data = try json(p, removing: ["sniffedHTML", "html.headCount", "html.bodyCount", "html.headHiddenTags"])
        let back = try JSONDecoder().decode(PageRecord.self, from: data)
        #expect(back.sniffedHTML == nil && back.html?.headCount == nil && back.html?.bodyCount == nil && back.html?.headHiddenTags == [])
        var d = CrawlData(config: CrawlConfig())
        d.urls = [back.url]
        d.pages = [back]
        d.pageIndex = [0: 0]
        let issues = CrawlAnalyzer.analyze(d).metrics[0]?.issues ?? []
        #expect(!issues.contains(.headBodyMissing) && !issues.contains(.headBodyMultiple) && !issues.contains(.nonHTMLContentType))
    }
}

@Suite struct CSVTests {
    @Test func bomQuotingAndFormulas() {
        struct R { var a: String }
        let data = CSVWriter.make([R(a: "один;два"), R(a: "ка\"вычки"), R(a: "=СУММ(1)")], columns: [.init("Поле") { $0.a }])
        let s = String(decoding: data, as: UTF8.self)
        #expect(data.starts(with: [0xEF, 0xBB, 0xBF]))
        #expect(s.contains("\"один;два\""))
        #expect(s.contains("\"ка\"\"вычки\""))
        #expect(s.contains("'=СУММ(1)"))
        #expect(s.contains("\r\n"))
    }
}

// MARK: - Обходчик на заглушке сети

final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: (Int, [String: String], String)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stub.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path(percentEncoded: false) ?? "/"
        let (code, headers, body) = Self.routes[path] ?? (404, ["Content-Type": "text/html"], "<h1>404</h1>")
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct CrawlSessionTests {
    static func site() {
        let html = ["Content-Type": "text/html; charset=utf-8"]
        func page(_ title: String, _ links: [String]) -> String {
            "<html><head><title>\(title)</title></head><body><h1>\(title)</h1>" + links.map { "<a href=\"\($0)\">\($0)</a>" }.joined() + "</body></html>"
        }
        var routes: [String: (Int, [String: String], String)] = [
            "/robots.txt": (200, ["Content-Type": "text/plain"], "User-agent: *\nDisallow: /private\n"),
            "/sitemap.xml": (404, [:], ""),
            "/": (200, html, page("Главная", (1...30).map { "/p\($0)" } + ["/private", "/moved"])),
            "/moved": (301, ["Location": "/p1"], ""),
        ]
        for i in 1...30 { routes["/p\(i)"] = (200, html, page("Страница \(i)", ["/", "/p\(i % 30 + 1)"])) }
        StubProtocol.routes = routes
    }

    @Test @MainActor func liveUpdatesAndFinalAnalysis() async throws {
        Self.site()
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        cfg.concurrency = 4
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        session.analysisInterval = .milliseconds(50)
        try session.start(in: dir)
        await session.waitUntilIdle()

        #expect(session.state == .finished)
        // Главная + 30 страниц + редирект + запрет robots.
        #expect(session.data.pages.count == 33)
        #expect(session.rows.count == 33)
        #expect(session.analysisIsFinal)
        #expect(session.revision >= 1)
        let blocked = session.data.pages.first { $0.url == "http://stub.test/private" }
        #expect(blocked?.state == .blockedByRobots)
        let moved = session.data.pages.first { $0.url == "http://stub.test/moved" }
        #expect(moved?.statusCode == 301)
        #expect(moved?.redirectURL == "http://stub.test/p1")

        // Файл открывается заново с теми же данными.
        let file = try #require(session.fileURL)
        let reopened = try CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        await reopened.waitUntilIdle()
        #expect(reopened.data.pages.count == 33)
        #expect(reopened.data.links.count == session.data.links.count)
        #expect(reopened.rows.count == 33)
        #expect(reopened.html(for: session.data.startId ?? 0)?.contains("Главная") == true)
    }

    /// № 104 и № 103 на настоящем обходчике: файлы sitemap по URL доходят до анализа и файла обхода,
    /// HTML с text/plain скачивается и отмечается.
    @Test @MainActor func sitemapFilesAndPlainHTML() async throws {
        let html = ["Content-Type": "text/html; charset=utf-8"]
        let xml = ["Content-Type": "application/xml"]
        let ns = "xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\""
        StubProtocol.routes = [
            "/robots.txt": (200, ["Content-Type": "text/plain"], "User-agent: *\nSitemap: http://stub.test/sitemap.xml\n"),
            "/sitemap.xml": (200, xml, "<sitemapindex \(ns)><sitemap><loc>http://stub.test/a.xml</loc></sitemap><sitemap><loc>http://stub.test/b.xml</loc></sitemap></sitemapindex>"),
            // /both дважды в a.xml — это один файл.
            "/a.xml": (200, xml, "<urlset \(ns)><url><loc>http://stub.test/</loc></url><url><loc>http://stub.test/both</loc></url><url><loc>http://stub.test/both</loc></url></urlset>"),
            "/b.xml": (200, xml, "<urlset \(ns)><url><loc>http://stub.test/both</loc></url></urlset>"),
            "/": (200, html, "<html><head><title>Главная</title></head><body><a href=\"/both\">Обе</a> <a href=\"/plain\">Текст</a></body></html>"),
            "/both": (200, html, "<html><head><title>Обе</title></head><body><a href=\"/\">Главная</a></body></html>"),
            "/plain": (200, ["Content-Type": "text/plain; charset=utf-8"], "<!doctype html><html><head><title>Текст</title></head><body></body></html>"),
        ]
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        session.analysisInterval = .milliseconds(50)
        try session.start(in: dir)
        await session.waitUntilIdle()

        let both = try #require(session.data.pages.first { $0.url == "http://stub.test/both" })
        let home = try #require(session.data.pages.first { $0.url == "http://stub.test/" })
        let plain = try #require(session.data.pages.first { $0.url == "http://stub.test/plain" })
        #expect(session.data.sitemapFiles[both.id] == ["http://stub.test/a.xml", "http://stub.test/b.xml"])
        #expect(session.data.sitemapFiles[home.id] == ["http://stub.test/a.xml"])
        #expect(session.analysis.issues[.inMultipleSitemaps] == [both.id])
        #expect(plain.sniffedHTML == true && plain.html == nil)
        #expect(session.analysis.issues[.nonHTMLContentType] == [plain.id])

        let reopened = try CrawlSession.open(try #require(session.fileURL), protocolClasses: [StubProtocol.self])
        await reopened.waitUntilIdle()
        #expect(reopened.data.sitemapFiles == session.data.sitemapFiles)
    }

    @Test @MainActor func pauseAndResume() async throws {
        Self.site()
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 40
        cfg.concurrency = 1
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        try session.start(in: dir)
        try await Task.sleep(for: .milliseconds(400))
        session.pause()
        await session.waitUntilIdle()
        #expect(session.state == .paused)
        let partial = session.data.pages.count
        #expect(partial > 0 && partial < 33)
        #expect(session.canResume)
        session.resume()
        try await Task.sleep(for: .milliseconds(100))
        await session.waitUntilIdle()
        #expect(session.state == .finished)
        #expect(session.data.pages.count == 33)
        #expect(Set(session.data.pages.map(\.id)).count == 33)
    }

    // MARK: P-7: один файл .seocrawl без -wal и -shm

    /// Копирует только сам файл обхода, пока сессия держит его открытым на запись (как приложение).
    @MainActor static func copyAlone(_ session: CrawlSession, to dir: URL) throws -> URL {
        let src = try #require(session.fileURL)
        let dst = dir.appendingPathComponent(src.lastPathComponent)
        try withExtendedLifetime(session) { try FileManager.default.copyItem(at: src, to: dst) }
        return dst
    }

    /// Копия читается только для чтения (отчёт CLI, список обходов) без -wal и -shm рядом и не мусорит ими,
    /// а приложение открывает её со всеми страницами.
    @MainActor static func checkLoneCopy(_ copy: URL, pages: Int) async throws {
        let dir = copy.deletingLastPathComponent()
        let stored = try CrawlStore.open(at: copy, readOnly: true).load()
        #expect(stored.pages.count == pages)
        #expect(CrawlStore.summary(at: copy)?.pages == pages)
        #expect(CrawlLibrary.list(in: dir).map(\.pages) == [pages])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [copy.lastPathComponent])
        let reopened = try CrawlSession.open(copy, protocolClasses: [StubProtocol.self])
        await reopened.waitUntilIdle()
        #expect(reopened.data.pages.count == pages)
        // Соединение инспектора открывается после писателя, когда -wal уже есть: значит, не как immutable
        // и видит страницы, дописанные после продолжения обхода.
        #expect(FileManager.default.fileExists(atPath: copy.path + "-wal"))
        #expect(reopened.html(for: reopened.data.startId ?? 0) != nil)
    }

    @Test @MainActor func loneFileAfterFinish() async throws {
        Self.site()
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        cfg.concurrency = 4
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // Пробел, кириллица и # в пути – как в «Application Support» и папках Петра.
        let copyDir = dir.appendingPathComponent("копия обхода #1", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)

        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        session.analysisInterval = .milliseconds(50)
        try session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .finished)
        let copy = try Self.copyAlone(session, to: copyDir)
        try await Self.checkLoneCopy(copy, pages: 33)
    }

    @Test @MainActor func loneFileAfterPause() async throws {
        Self.site()
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 40
        cfg.concurrency = 1
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let copyDir = dir.appendingPathComponent("копия", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)

        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        try session.start(in: dir)
        try await Task.sleep(for: .milliseconds(400))
        session.pause()
        await session.waitUntilIdle()
        #expect(session.state == .paused)
        let partial = session.data.pages.count
        #expect(partial > 0 && partial < 33)
        let copy = try Self.copyAlone(session, to: copyDir)
        try await Self.checkLoneCopy(copy, pages: partial)
    }

    /// Выход из приложения во время обхода: обход встаёт на паузу, копия одного файла полная.
    @Test @MainActor func loneFileAfterQuitWhileRunning() async throws {
        Self.site()
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 40
        cfg.concurrency = 1
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let copyDir = dir.appendingPathComponent("копия", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)

        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        try session.start(in: dir)
        try await Task.sleep(for: .milliseconds(400))
        #expect(session.isRunning)
        await session.prepareForQuit()
        #expect(session.state == .paused)
        let partial = session.data.pages.count
        #expect(partial > 0 && partial < 33)
        let copy = try Self.copyAlone(session, to: copyDir)
        try await Self.checkLoneCopy(copy, pages: partial)
    }

    /// Нечитаемый файл: настоящая ошибка SQLite вместо «нет настроек обхода», из списка обходов файл выпадает.
    @Test func unreadableFileReportsSQLiteError() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bad = dir.appendingPathComponent("bad.seocrawl")
        try Data(String(repeating: "not a crawl file\n", count: 64).utf8).write(to: bad)

        #expect(CrawlStore.summary(at: bad) == nil)
        let error = #expect(throws: StoreError.self) { try CrawlStore.open(at: bad, readOnly: true).load() }
        #expect(error?.description.contains("not a database") == true)
        #expect(error?.description.contains("нет настроек") == false)
    }
}
