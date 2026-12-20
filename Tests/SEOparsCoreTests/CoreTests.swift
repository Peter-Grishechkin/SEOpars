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

    /// P-730: плитки «Обзора» считаются по `CrawlStats`, а списки за ними – по строкам таблицы.
    /// Классификация общая, поэтому числа совпадают; 429 не входит в 4xx, ошибка соединения – «нет ответа».
    @Test func statsMatchRowResponseClasses() {
        var d = CrawlData(config: CrawlConfig())
        var pages = [200, 200, 301, 404, 410, 429, 500, 503].enumerated().map { i, s in page(Int32(i), "https://e.com/\(i)", status: s) }
        pages.append(PageRecord(id: 8, url: "https://e.com/8", state: .blockedByRobots))
        pages.append({ var p = PageRecord(id: 9, url: "https://e.com/9", state: .failed); p.error = "Нет соединения с сервером"; return p }())
        d.urls = pages.map(\.url)
        for p in pages { d.pageIndex[p.id] = d.pages.count; d.pages.append(p) }
        var stats = CrawlStats()
        pages.forEach { stats.add($0) }
        let rows = PageRow.build(d, CrawlAnalyzer.analyze(d))
        func n(_ c: ResponseClass) -> Int { rows.filter { $0.responseClass == c }.count }
        #expect(n(.ok) == stats.status2xx && stats.status2xx == 2)
        #expect(n(.redirect) == stats.status3xx && stats.status3xx == 1)
        #expect(n(.clientError) == stats.status4xx && stats.status4xx == 2)
        #expect(n(.notChecked) == stats.rateLimited && stats.rateLimited == 1)
        #expect(n(.serverError) == stats.status5xx && stats.status5xx == 2)
        #expect(n(.noResponse) == stats.errors && stats.errors == 1)
        #expect(n(.blockedByRobots) == stats.blocked && stats.blocked == 1)
        #expect(rows.filter(\.hasHTML).count == d.pages.filter(\.isContentPage).count)
        let blocked = rows.first { $0.state == .blockedByRobots }
        #expect(blocked?.indexability == "Закрыто в robots.txt")
        #expect(blocked?.indexabilityShort == "robots.txt")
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
        let counts = IssueCounts(a.issues)
        #expect(counts.errors + counts.warnings + counts.notices == a.issues.values.reduce(0) { $0 + $1.count })
        #expect(counts.errors == a.issues.filter { $0.key.severity == .error }.values.reduce(0) { $0 + $1.count })
        #expect(counts.errors >= 3)  // 4xx, битые ссылки, дубль title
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
    struct R { var a: String; var b: String }
    static let columns: [CSVColumn<R>] = [.init("Поле; первое") { $0.a }, .init("Второе") { $0.b }]

    /// Прежний CSVWriter.make (до P-426), собиравший файл одной строкой: эталон для побайтного сравнения.
    static func legacy(_ rows: [R], _ delimiter: CSVDelimiter) -> Data {
        func escape(_ s: String, _ d: String) -> String {
            var v = s
            if let f = v.first, "=+@".contains(f) { v = "'" + v }
            if v.contains(d) || v.contains("\"") || v.contains("\n") || v.contains("\r") || v.hasPrefix(" ") || v.hasSuffix(" ") {
                return "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return v
        }
        var out = "\u{FEFF}"
        let d = delimiter.rawValue
        out += columns.map { escape($0.title, d) }.joined(separator: d) + "\r\n"
        for r in rows { out += columns.map { escape($0.value(r, delimiter), d) }.joined(separator: d) + "\r\n" }
        return Data(out.utf8)
    }

    static func written(_ rows: some Sequence<R>, _ delimiter: CSVDelimiter = .semicolon) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-csv-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try CSVWriter.write(rows, columns: columns, delimiter: delimiter, to: url)
        return try Data(contentsOf: url)
    }

    @Test func bomQuotingAndFormulas() throws {
        let data = try Self.written([R(a: "один;два", b: "ка\"вычки"), R(a: "=СУММ(1)", b: "")])
        let s = String(decoding: data, as: UTF8.self)
        #expect(data.starts(with: [0xEF, 0xBB, 0xBF]))
        #expect(s.contains("\"один;два\""))
        #expect(s.contains("\"ка\"\"вычки\""))
        #expect(s.contains("'=СУММ(1)"))
        #expect(s.hasSuffix("'=СУММ(1);\r\n"))
    }

    /// P-426: потоковая запись даёт те же байты, что прежняя сборка в памяти, с обоими разделителями,
    /// и на объёме больше одной порции записи (1 МБ).
    @Test(arguments: CSVDelimiter.allCases) func sameBytesAsBefore(_ delimiter: CSVDelimiter) throws {
        let tricky = ["", "обычный текст", "a;b", "a,b", "ка\"вычки\"", "строка\nвторая", "возврат\rкаретки", " пробел в начале", "пробел в конце ",
                      "=1+1", "+7 999", "@name", "=с;разделителем", "= \"всё\" сразу ", "-5", "'апостроф", "emoji 🙂", "https://сайт.рф/путь/?a=1&b=2"]
        var rows = tricky.map { R(a: $0, b: String($0.reversed())) }
        for i in 0..<40_000 { rows.append(R(a: "https://example.com/catalog/item-\(i)/", b: tricky[i % tricky.count])) }
        let expected = Self.legacy(rows, delimiter)
        #expect(expected.count > 2 << 20)
        #expect(try Self.written(rows, delimiter) == expected)
        // Ленивая последовательность – как в выгрузке ссылок.
        #expect(try Self.written(rows.lazy.map { $0 }, delimiter) == expected)
    }

    /// Прежний код не брал в кавычки поле с «\r\n»: для String это один символ, и поиск «\n» его не находил.
    /// Теперь такое поле в кавычках, иначе строка CSV рвётся.
    @Test func crlfInsideFieldIsQuoted() throws {
        let s = String(decoding: try Self.written([R(a: "раз\r\nдва", b: "x")]), as: UTF8.self)
        #expect(s.contains("\"раз\r\nдва\";x\r\n"))
    }
}

// MARK: - Обходчик на заглушке сети

final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: (Int, [String: String], String)] = [:]
    /// Тела ответов, которые не текст (сжатый sitemap): путь → байты, код 200.
    nonisolated(unsafe) static var binary: [String: Data] = [:]
    /// Сколько первых запросов к пути получают 429 с «Retry-After: 0» (P-4); `hits` считает запросы к таким путям.
    nonisolated(unsafe) static var rateLimited: [String: Int] = [:]
    nonisolated(unsafe) static var hits: [String: Int] = [:]
    /// User-Agent последнего запроса к пути.
    nonisolated(unsafe) static var userAgents: [String: String] = [:]
    /// Запрос к этому пути ждёт сигнала, прежде чем ответить: обход останавливается в известном месте, без таймингов (P-661).
    nonisolated(unsafe) static var gate: (path: String, reached: DispatchSemaphore, open: DispatchSemaphore)?
    /// Пути, где соединение рвётся посреди тела: заголовки и часть ответа уже пришли (P-747-3).
    nonisolated(unsafe) static var broken: Set<String> = []
    /// Все запросы по порядку, если тест завёл список.
    nonisolated(unsafe) static var log: [String]?
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stub.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path(percentEncoded: false) ?? "/"
        var (code, headers, body) = Self.routes[path] ?? (404, ["Content-Type": "text/html"], "<h1>404</h1>")
        let raw = Self.binary[path]
        if raw != nil { (code, headers) = (200, Self.routes[path]?.1 ?? ["Content-Type": "application/gzip"]) }
        Self.lock.lock()
        Self.userAgents[path] = request.value(forHTTPHeaderField: "User-Agent")
        Self.log?.append(path)
        let gate = Self.gate?.path == path ? Self.gate : nil
        if let limit = Self.rateLimited[path] {
            Self.hits[path, default: 0] += 1
            if Self.hits[path]! <= limit { (code, headers, body) = (429, ["Content-Type": "text/html", "Retry-After": "0"], "<h1>429</h1>") }
        }
        Self.lock.unlock()
        if let gate {
            gate.reached.signal()
            _ = gate.open.wait(timeout: .now() + 30)
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: raw ?? Data(body.utf8))
        if Self.broken.contains(path) {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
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
        // P-425: HTML в файле не хранится, исходный код загружается с сайта по кнопке и в файл не попадает.
        let home = try #require(session.data.startId)
        guard case .loaded(let text, _, nil) = await reopened.loadSource(for: home) else {
            Issue.record("исходный код не загрузился")
            return
        }
        #expect(text.contains("<h1>Главная</h1>"))
        #expect(session.html(for: home) == nil && reopened.html(for: home) == nil)
        #expect(try Self.savedHTMLCount(file) == 0)
    }

    /// Сколько страниц в файле обхода лежит с HTML.
    static func savedHTMLCount(_ file: URL) throws -> Int {
        let st = try CrawlStore.open(at: file).db.prepare("SELECT COUNT(*) FROM pages WHERE html IS NOT NULL")
        return st.step() ? st.int(0) : -1
    }

    /// Дописывает HTML странице так, как его хранили версии до P-425 (UTF-8, сжат LZFSE).
    static func saveOldHTML(_ text: String, page id: Int32, in file: URL) throws {
        let blob = try (Data(text.utf8) as NSData).compressed(using: .lzfse) as Data
        try CrawlStore.open(at: file).db.prepare("UPDATE pages SET html = ? WHERE id = ?").bind(blob, id).run()
    }

    /// P-425: кнопка «Загрузить исходный код» – запрос как у обходчика: его User-Agent, кодировка, предел размера,
    /// без перехода по редиректу; всё остальное – понятная ошибка.
    @Test func sourceLoadedOnDemand() async throws {
        Self.site()
        StubProtocol.routes["/cp1251"] = (200, ["Content-Type": "text/html; charset=windows-1251"], "")
        StubProtocol.binary = ["/cp1251": try #require("<h1>Чай</h1>".data(using: .windowsCP1251))]
        StubProtocol.routes["/pdf"] = (200, ["Content-Type": "application/pdf"], "%PDF")
        StubProtocol.routes["/empty"] = (200, ["Content-Type": "text/html"], "")
        defer { StubProtocol.binary = [:] }
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.userAgentPreset = .custom
        cfg.customUserAgent = "TestAgent/1"
        let crawler = Crawler(config: cfg, store: nil, protocolClasses: [StubProtocol.self])

        let before = Date()
        guard case .loaded(let text, let date, let truncatedAt) = await crawler.loadSource("http://stub.test/cp1251") else {
            Issue.record("исходный код не загрузился")
            return
        }
        #expect(text == "<h1>Чай</h1>" && truncatedAt == nil)
        #expect(date >= before && date <= Date())
        #expect(StubProtocol.userAgents["/cp1251"] == "TestAgent/1")

        #expect(await crawler.loadSource("http://stub.test/moved") == .failed("Сейчас страница отвечает редиректом 301 на http://stub.test/p1"))
        #expect(await crawler.loadSource("http://stub.test/missing") == .failed("Сейчас страница отвечает кодом 404"))
        #expect(await crawler.loadSource("http://stub.test/pdf") == .failed("Это не HTML-страница: Content-Type – application/pdf"))
        #expect(await crawler.loadSource("http://stub.test/empty") == .failed("Ответ пришёл без содержимого"))
        // Порт 1 никто не слушает.
        #expect(await crawler.loadSource("http://127.0.0.1:1/") == .failed("Нет соединения с сервером"))

        cfg.maxBodyBytes = 12
        let small = Crawler(config: cfg, store: nil, protocolClasses: [StubProtocol.self])
        guard case .loaded("<html><head>", _, 12) = await small.loadSource("http://stub.test/") else {
            Issue.record("ответ не обрезан по пределу обходчика")
            return
        }
    }

    /// P-2: лимита страниц нет. Обход, который остановился с непустой очередью (так кончался обход на лимите
    /// в старых версиях), продолжается в том же файле до конца; `maxPages` в старых настройках не мешает открыть файл.
    @Test @MainActor func finishedCrawlWithQueueResumesToTheEnd() async throws {
        let old = try JSONDecoder().decode(CrawlConfig.self, from: Data(#"{"startURL":"http://stub.test/","maxPages":10}"#.utf8))
        #expect(old.startURL == "http://stub.test/")

        Self.site()
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        // Сначала – только главная (режим списка): её ссылки записаны, но в очередь не попали.
        cfg.mode = .list
        cfg.listURLs = ["http://stub.test/"]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        try first.start(in: dir)
        await first.waitUntilIdle()
        #expect(first.data.pages.count == 1)
        let file = try #require(first.fileURL)

        // Делаем из файла «обход паука, остановленный с очередью»: цели ссылок главной – в очередь.
        cfg.mode = .spider
        let store = try CrawlStore.open(at: file)
        try store.saveConfig(cfg)
        var w = StoreWrite()
        // Файл версии до P-425: у главной сохранён HTML.
        let home = try #require(first.data.startId)
        try Self.saveOldHTML("<h1>Старый код</h1>", page: home, in: file)
        let targets = Set(first.data.links.map(\.target)).subtracting([first.data.startId ?? 0]).sorted()
        w.queueAdd = targets.enumerated().map { QueueItem(id: $0.element, depth: 1, priority: 0, seq: 100 + $0.offset) }
        try store.write(w)
        try store.saveState(.finished)

        let session = try CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        #expect(session.state == .finished && session.stats.queued == targets.count && session.canResume)
        #expect(session.html(for: home) == "<h1>Старый код</h1>")
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished)
        #expect(session.data.pages.count == 33)
        #expect(session.stats.queued == 0 && !session.canResume)
        // Сохранённый HTML на месте, у страниц, обойдённых после продолжения, его нет.
        #expect(session.html(for: home) == "<h1>Старый код</h1>")
        #expect(try Self.savedHTMLCount(file) == 1)
    }

    /// P-4: адрес с 429 переобходится (до трёх раз); прошёл – обычная страница, не прошёл – «не проверен»:
    /// не «Код 4xx» и не битая ссылка. При массовых 429 в журнале один совет снизить скорость.
    @Test @MainActor func rateLimitedPagesAreRetriedAndNotErrors() async throws {
        let html = ["Content-Type": "text/html; charset=utf-8"]
        func page(_ title: String, _ links: [String]) -> String {
            "<html><head><title>\(title)</title></head><body><h1>\(title)</h1>" + links.map { "<a href=\"\($0)\">\($0)</a>" }.joined() + "</body></html>"
        }
        let always = (1...5).map { "/always\($0)" }
        var routes: [String: (Int, [String: String], String)] = [
            "/robots.txt": (200, ["Content-Type": "text/plain"], "User-agent: *\n"),
            "/sitemap.xml": (404, [:], ""),
            "/": (200, html, page("Главная", ["/flaky", "/missing"] + always + (1...20).map { "/p\($0)" })),
            "/flaky": (200, html, page("Со второй попытки", ["/"])),
        ]
        for i in 1...20 { routes["/p\(i)"] = (200, html, page("Страница \(i)", ["/"])) }
        for a in always { routes[a] = (200, html, page("Недоступна", [])) }
        StubProtocol.routes = routes
        StubProtocol.hits = [:]
        StubProtocol.rateLimited = Dictionary(uniqueKeysWithValues: always.map { ($0, Int.max) }).merging(["/flaky": 1]) { a, _ in a }
        defer { StubProtocol.rateLimited = [:] }

        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        session.analysisInterval = .milliseconds(50)
        try session.start(in: dir)
        await session.waitUntilIdle()

        func id(_ path: String) throws -> Int32 { try #require(session.data.pages.first { $0.url == "http://stub.test" + path }).id }
        #expect(session.data.pages.count == 28)
        #expect(session.page(try id("/flaky"))?.statusCode == 200)
        #expect(StubProtocol.hits["/flaky"] == 2)
        // Первая попытка и три повтора.
        #expect(always.allSatisfy { StubProtocol.hits[$0] == 4 })
        let limited = Set(try always.map(id))
        #expect(Set(session.analysis.issues[.rateLimited429] ?? []) == limited)
        #expect(session.analysis.issues[.client4xx] == [try id("/missing")])
        #expect(session.stats.rateLimited == 5 && session.stats.status4xx == 1)
        #expect(session.analysis.metrics[limited.first!]?.indexability == .notChecked)
        // Битая ссылка у главной одна – на /missing; ссылки на адреса с 429 битыми не считаются.
        let home = try id("/")
        #expect(session.analysis.metrics[home]?.brokenOutlinks == 1)
        let out = session.linkRows(session.analysis.outlinks[home] ?? [])
        #expect(out.filter(\.isBroken).map(\.target) == ["http://stub.test/missing"])
        #expect(session.messages.filter { $0.contains("Сайт ограничивает частоту запросов") }.count == 1)

        #expect(Crawler.retryAfter("7") == .seconds(7))
        #expect(Crawler.retryAfter(nil) == nil && Crawler.retryAfter("скоро") == nil)
        #expect(Crawler.retryAfter("Wed, 16 Dec 2026 10:00:30 GMT", now: Date(timeIntervalSince1970: 1_797_415_200)) == .seconds(30))
    }

    /// P-427: сжатый файл sitemap из индекса читается, повреждённый – пропускается с сообщением.
    @Test @MainActor func gzippedSitemap() async throws {
        let xml = ["Content-Type": "application/xml"]
        let ns = "xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\""
        // gzip от «<urlset …><url><loc>http://stub.test/gz-1</loc></url><url><loc>http://stub.test/gz-2</loc></url></urlset>».
        let gz = try #require(Data(base64Encoded: "H4sIAAAAAAACE32Oyw5AMBREf0XsdbAjV/+FpkHSqrhXKr7ec2NjOTPnJEPr4thKsnk3cZMOInMNxBgVj2J9O7MKSw82wxkYb4lcVamm09XkgtGvxrJ2SiwL+j0rCNdEuKlftPygeC7pA9mTBvKbAAAA"))
        #expect(Gzip.decompress(gz, limit: 1 << 20).map { String(decoding: $0, as: UTF8.self) }?.contains("http://stub.test/gz-2") == true)
        #expect(Gzip.decompress(gz, limit: 100) == nil)
        #expect(Gzip.decompress(gz.prefix(60), limit: 1 << 20) == nil)
        #expect(Gzip.decompress(gz + gz, limit: 1 << 20)?.count == 2 * 155)

        StubProtocol.routes = [
            "/robots.txt": (200, ["Content-Type": "text/plain"], "User-agent: *\nSitemap: http://stub.test/sitemap.xml\n"),
            "/sitemap.xml": (200, xml, "<sitemapindex \(ns)><sitemap><loc>http://stub.test/a.xml</loc></sitemap><sitemap><loc>http://stub.test/b.xml.gz</loc></sitemap><sitemap><loc>http://stub.test/bad.xml.gz</loc></sitemap></sitemapindex>"),
            "/a.xml": (200, xml, "<urlset \(ns)><url><loc>http://stub.test/</loc></url></urlset>"),
            "/": (200, ["Content-Type": "text/html; charset=utf-8"], "<html><head><title>Главная</title></head><body></body></html>"),
        ]
        StubProtocol.binary = ["/b.xml.gz": gz, "/bad.xml.gz": gz.prefix(60)]
        defer { StubProtocol.binary = [:] }
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        session.analysisInterval = .milliseconds(50)
        try session.start(in: dir)
        await session.waitUntilIdle()

        let inSitemap = Set(session.data.sitemapIds.map { session.data.url($0) })
        #expect(inSitemap == ["http://stub.test/", "http://stub.test/gz-1", "http://stub.test/gz-2"])
        #expect(session.messages.contains("sitemap: 3 URL из 4 файл(ов)"))
        #expect(session.messages.contains { $0.contains("bad.xml.gz") && $0.contains("не удалось распаковать") })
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

    // MARK: P-661: скорость начатого обхода

    /// Начинает обход в один поток и ставит его на паузу ровно на запросе `/p5`: страница дописывается, следующая не берётся.
    @MainActor static func pausedCrawl(_ cfg: CrawlConfig, in dir: URL) async throws -> CrawlSession {
        let gate = (path: "/p5", reached: DispatchSemaphore(value: 0), open: DispatchSemaphore(value: 0))
        StubProtocol.gate = gate
        defer { StubProtocol.gate = nil }
        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        try session.start(in: dir)
        let reached = await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: gate.reached.wait(timeout: .now() + 30) == .success) }
        }
        #expect(reached)
        // Пока обход идёт, скорость не меняется.
        session.updateSpeed(concurrency: 7, delayMs: 700)
        #expect(session.data.config.concurrency == 1 && session.config.concurrency == 1)
        await session.crawler?.pause()
        gate.open.signal()
        await session.waitUntilIdle()
        return session
    }

    /// Пауза → смена скорости → продолжение: те же файл и обходчик, страницы не потеряны и не запрошены дважды.
    @Test @MainActor func speedChangedOnPause() async throws {
        Self.site()
        StubProtocol.log = []
        defer { StubProtocol.log = nil }
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        cfg.concurrency = 1
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.pausedCrawl(cfg, in: dir)
        let file = try #require(session.fileURL)
        let crawler = try #require(session.crawler)
        // Главная и /p1…/p5.
        #expect(session.state == .paused && session.canResume)
        #expect(session.data.pages.count == 6)

        // «Применить»: скорость и пороги сохраняются по очереди и не затирают друг друга.
        var thresholds = session.data.config.thresholds
        thresholds.titleMax = 77
        session.updateSpeed(concurrency: 4, delayMs: 1)
        session.updateThresholds(thresholds)
        var expected = cfg
        expected.concurrency = 4
        expected.delayMs = 1
        expected.thresholds.titleMax = 77
        #expect(session.data.config == expected && session.config == expected)
        #expect(try CrawlStore.open(at: file, readOnly: true).load().config == expected)

        session.resume()
        await session.waitUntilIdle()
        #expect(session.crawler === crawler && session.fileURL == file)
        #expect(await crawler.config.concurrency == 4)
        #expect(await crawler.config.delayMs == 1)
        #expect(await crawler.delay == .milliseconds(1))
        #expect(await crawler.fetcher.session.configuration.httpMaximumConnectionsPerHost == 4)
        #expect(session.state == .finished && !session.canResume)
        #expect(session.data.pages.count == 33)
        #expect(Set(session.data.pages.map(\.id)).count == 33)
        // Каждый адрес запрошен один раз (страниц 33, /private закрыт в robots.txt, плюс robots.txt и sitemap.xml).
        let log = StubProtocol.log ?? []
        #expect(log.count == 34 && Set(log).count == 34)
        // «Загрузить исходный код» (P-425) работает и с новым Fetcher.
        guard case .loaded = await session.loadSource(for: try #require(session.data.startId)) else {
            Issue.record("исходный код не загрузился")
            return
        }

        let reopened = try CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        await reopened.waitUntilIdle()
        #expect(reopened.data.config == expected && reopened.config == expected)
        #expect(reopened.data.pages.count == 33 && reopened.stats.queued == 0)
        // Продолжать нечего – и менять нечего.
        reopened.updateSpeed(concurrency: 2, delayMs: 200)
        #expect(reopened.data.config == expected)
    }

    /// Прерванный обход из CLI со значениями вне пределов интерфейса: «Применить» без изменений их не портит.
    /// Crawl-delay больше новой паузы остаётся главным, меньше – уступает ей.
    @Test @MainActor func speedChangedAfterInterruption() async throws {
        Self.site()
        StubProtocol.routes["/robots.txt"]?.2 = "User-agent: *\nCrawl-delay: 0.02\nDisallow: /private\n"
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        cfg.concurrency = 1
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try #require(try await Self.pausedCrawl(cfg, in: dir).fileURL)
        // Приложение упало во время обхода.
        let store = try CrawlStore.open(at: file)
        cfg.concurrency = 20
        cfg.delayMs = 12_345
        try store.saveConfig(cfg)
        try store.saveState(.running)

        let same = try CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        #expect(same.state == .interrupted && same.canResume)
        same.updateSpeed(concurrency: same.data.config.concurrency, delayMs: same.data.config.delayMs)
        same.updateThresholds(same.data.config.thresholds)
        #expect(try store.load().config == cfg)

        same.updateSpeed(concurrency: 3, delayMs: 5)
        let session = try CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        #expect(session.data.config.concurrency == 3 && session.data.config.delayMs == 5)
        session.updateSpeed(concurrency: 2, delayMs: 10)
        session.resume()
        await session.waitUntilIdle()
        let crawler = try #require(session.crawler)
        #expect(await crawler.config.concurrency == 2)
        #expect(await crawler.delay == .milliseconds(20))
        #expect(session.state == .finished)
        #expect(session.data.pages.count == 33)
        #expect(Set(session.data.pages.map(\.id)).count == 33)
        #expect(try store.load().queue.isEmpty)
    }

    /// Смена скорости не обнуляет счётчик повторов 429, а совет после неё даётся заново и с новыми числами.
    @Test @MainActor func speedChangeKeepsRateLimitRetries() async throws {
        let html = ["Content-Type": "text/html; charset=utf-8"]
        let always = (1...10).map { "/p\($0)" }
        let body = "<html><body>" + always.map { "<a href=\"\($0)\">\($0)</a>" }.joined() + "</body></html>"
        StubProtocol.routes = ["/robots.txt": (200, ["Content-Type": "text/plain"], ""), "/": (200, html, body)]
        StubProtocol.hits = [:]
        StubProtocol.rateLimited = Dictionary(uniqueKeysWithValues: always.map { ($0, Int.max) })
        defer { StubProtocol.rateLimited = [:] }
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        cfg.concurrency = 1
        cfg.useSitemap = false
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // Пауза на первой попытке /p5: /p1…/p5 уже ответили 429 по разу и вернулись в очередь.
        let session = try await Self.pausedCrawl(cfg, in: dir)
        #expect(session.state == .paused && session.data.pages.count == 1)
        #expect(session.stats.queued == 10)
        session.updateSpeed(concurrency: 2, delayMs: 1)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.data.pages.count == 11 && session.stats.rateLimited == 10)
        // Первая попытка и три повтора, считая попытки до паузы.
        #expect(always.allSatisfy { StubProtocol.hits[$0] == 4 })
        let advice = session.messages.filter { $0.contains("Сайт ограничивает частоту запросов") }
        #expect(advice.count == 1)
        #expect(advice.first?.contains("(сейчас 1 мс)") == true && advice.first?.contains("(сейчас 2)") == true)
    }

    // MARK: P-747: обрыв ответа и robots.txt при продолжении

    /// P-747-3: ответ 200 оборвался посреди тела – страница «Нет ответа», а не 200 без содержимого и проблем.
    /// Другим кодам тело не нужно: 404 и редирект остаются собой.
    @Test @MainActor func brokenBodyIsNoResponse() async throws {
        Self.site()
        StubProtocol.broken = ["/p1", "/p2", "/moved"]
        defer { StubProtocol.broken = [] }
        StubProtocol.routes["/p2"] = (404, ["Content-Type": "text/html"], "<h1>404</h1>")
        StubProtocol.routes["/moved"] = (301, ["Content-Type": "text/html", "Location": "/p1"], "<h1>301</h1>")
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        try session.start(in: dir)
        await session.waitUntilIdle()
        func page(_ path: String) throws -> PageRecord {
            try #require(session.data.pages.first { session.url($0.id) == "http://stub.test" + path })
        }
        let cut = try page("/p1")
        #expect(cut.state == .failed && cut.statusCode == 0 && cut.error == "Соединение прервано")
        #expect(session.analysis.issues[.connectionError] == [cut.id])
        #expect(session.stats.errors == 1)
        #expect(try page("/p2").state == .fetched && page("/p2").statusCode == 404)
        #expect(try page("/moved").state == .fetched && page("/moved").statusCode == 301)
    }

    /// P-747-13: файл открыт заново, а robots.txt не загружается – запреты и Crawl-delay берутся из файла обхода.
    /// 404 значит, что robots.txt убрали: правил больше нет.
    @Test(arguments: [429, 503, 0, 404]) @MainActor func savedRobotsUsedOnResume(_ code: Int) async throws {
        Self.site()
        StubProtocol.routes["/robots.txt"]?.2 = "User-agent: *\nCrawl-delay: 0.02\nDisallow: /private\n"
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        cfg.concurrency = 1
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try #require(try await Self.pausedCrawl(cfg, in: dir).fileURL)

        // 0 – обрыв посреди ответа 200.
        StubProtocol.routes["/robots.txt"]?.0 = code == 0 ? 200 : code
        StubProtocol.broken = code == 0 ? ["/robots.txt"] : []
        defer { StubProtocol.broken = [] }
        let session = try CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.data.pages.count == 33)
        let kept = code != 404
        let blocked = session.data.pages.filter { $0.state == .blockedByRobots }.map { session.url($0.id) }
        #expect(blocked == (kept ? ["http://stub.test/private"] : []))
        #expect(await session.crawler?.delay == .milliseconds(kept ? 20 : 0))
        #expect(session.messages.contains { $0.hasPrefix("robots.txt сейчас не загружается") } == kept)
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
        // и видит то, что дописано позже. Новые обходы HTML не хранят (P-425), поэтому дописываем его сами.
        #expect(FileManager.default.fileExists(atPath: copy.path + "-wal"))
        let home = try #require(reopened.data.startId)
        #expect(reopened.html(for: home) == nil)
        try Self.saveOldHTML("<h1>Дописано</h1>", page: home, in: copy)
        #expect(reopened.html(for: home) == "<h1>Дописано</h1>")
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
