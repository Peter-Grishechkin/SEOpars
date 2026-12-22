import Foundation
import Testing
@testable import SEOparsCore

/// Проверки исходящих ссылок и анкоров (P-12, P-747-11), адресов страниц (P-17), http-ссылок и смешанного контента (P-747-12).
@Suite struct LinkAndURLChecksTests {
    static let ids: Set<IssueID> = Set(LinkChecks.ids).union([
        .tooManyInternalOutlinks, .tooManyExternalOutlinks, .mixedContent,
        .urlUnderscore, .urlDoubleSlash, .urlSpace, .urlRepeatedSegment, .urlTooLong, .urlParameters, .urlInternalSearch,
    ])

    /// HTML страниц → обход в памяти теми же шагами, что у обходчика: разбор, нормализация адресов, внутренние и внешние ссылки.
    static func crawl(_ html: KeyValuePairs<String, String>, _ edit: (inout CrawlConfig) -> Void = { _ in }) -> CrawlData {
        var cfg = CrawlConfig()
        cfg.startURL = html[0].key
        edit(&cfg)
        var d = CrawlData(config: cfg)
        d.startId = 0
        let scope = CrawlScope(kind: .host, startURLs: [cfg.startURL])
        var ids: [String: Int32] = [:]
        func intern(_ url: String) -> Int32 {
            if let id = ids[url] { return id }
            ids[url] = Int32(d.urls.count)
            d.urls.append(url)
            return ids[url]!
        }
        for (url, _) in html { _ = intern(url) }
        for (url, body) in html {
            var res = FetchResult()
            res.statusCode = 200
            res.headers["content-type"] = "text/html; charset=utf-8"
            res.body = Data(body.utf8)
            let job = Crawler.Job(item: QueueItem(id: ids[url]!, depth: 0, priority: 0, seq: 0), url: url, normalizer: URLNormalizer())
            let (page, links) = Crawler.buildRecord(job: job, url: URL(string: url)!, res: res)
            d.pageIndex[page.id] = d.pages.count
            d.pages.append(page)
            d.links += links.map { LinkRecord(source: page.id, target: intern($0.url), anchor: $0.anchor, rel: $0.rel, kind: $0.kind, zone: $0.zone,
                                              external: !scope.isInternal($0.url)) }
        }
        return d
    }

    /// Новые проверки страницы.
    static func issues(_ a: CrawlAnalysis, _ id: Int32) -> Set<IssueID> { Set(a.metrics[id]?.issues ?? []).intersection(ids) }

    // MARK: Общее

    @Test func groupsAndSeverity() {
        // SPEC п. 1.8.
        let errors: Set<IssueID> = [.localhostLinks, .mixedContent]
        let notices: Set<IssueID> = [.tooManyExternalOutlinks, .protocolRelativeLinks, .blankWithoutNoopener, .nonDescriptiveAnchors, .urlTooLong, .urlParameters]
        for i in Self.ids {
            #expect(i.severity == (errors.contains(i) ? .error : notices.contains(i) ? .notice : .warning), "\(i)")
            #expect(i.group == (i.rawValue.hasPrefix("url") ? .urls : i == .mixedContent ? .content : .links), "\(i)")
            #expect(!i.needsFullCrawl, "\(i)")
        }
    }

    // MARK: P-12

    @Test func linkFlagsFromMarkup() {
        let r = HTMLAnalyzer.parse("""
        <a href="//e.org/a">1</a><a href=" //e.org/b" rel="nofollow">2</a><a href="https://e.org/">3</a>
        <a href="https://e.org/" target="_BLANK">4</a><a href="https://e.org/" target="_blank" rel="ugc Noopener">5</a>
        <a href="https://e.org/" target="_blank" rel="noreferrer">6</a><a href="https://e.org/" target="_self">7</a>
        """)
        #expect(r.links.map(\.rel) == [.protocolRelative, [.protocolRelative, .nofollow], [], .blankWithoutNoopener, .ugc, [], []])
        // Колонка rel в таблицах и CSV – только значения rel.
        #expect(r.links.map(\.rel.title) == ["", "nofollow", "", "", "ugc", "", ""])
    }

    @Test func linkChecks() {
        let d = Self.crawl([
            "https://e.com/": """
            <a href="https://e.org/a" target="_blank" rel="noopener">А</a><a href="/blank" target="_blank">Своя страница</a>
            """,
            "https://e.com/blank": #"<a href="https://e.org/a" target="_blank" rel="nofollow">А</a><a href="https://e.org/b" target="_blank">Б</a>"#,
            "https://e.com/slashes": #"<a href="//e.org/x">Внешняя</a><a href="//e.com/">Главная</a>"#,
            "https://e.com/local": #"<a href="http://localhost:3000/dev">А</a><a href="http://127.0.0.1/">Б</a><a href="https://localhost.example.org/">В</a>"#,
        ])
        let a = CrawlAnalyzer.analyze(d)
        #expect((0...3).map { Self.issues(a, $0) } == [[], [.blankWithoutNoopener], [.protocolRelativeLinks], [.localhostLinks]])
        let details = IssueDetails(d, a)
        #expect(details.text(.blankWithoutNoopener, page: 1) == "2: https://e.org/a | https://e.org/b")
        #expect(details.text(.protocolRelativeLinks, page: 2) == "2: https://e.org/x | https://e.com/")
        #expect(details.text(.localhostLinks, page: 3) == "2: http://localhost:3000/dev | http://127.0.0.1/")
        #expect(details.text(.titleTooLong, page: 1) == nil)
        // Новые биты не превращают ссылку в nofollow: вес по ней идёт.
        #expect(a.metrics[2]?.nofollowOutlinks == 0 && a.pageRank?.graph.outNofollow[2] == 0)
    }

    /// Сайт открыт по локальному адресу: его собственные ссылки – не «ссылка на localhost».
    @Test func localSiteIsNotLocalhostLink() {
        let a = CrawlAnalyzer.analyze(Self.crawl([
            "http://127.0.0.1:18990/": #"<a href="/x">X</a><a href="http://127.0.0.1:8080/">Другой порт</a>"#,
            "http://127.0.0.1:18990/x": #"<a href="http://localhost:3000/">Тестовая копия</a>"#,
        ]))
        #expect(a.issues[.localhostLinks] == [1])
    }

    @Test func outlinkThresholds() {
        func links(_ n: Int, _ url: String) -> String { (1...n).map { "<a href=\"\(url)\($0)\">Ссылка \($0)</a>" }.joined() }
        var d = Self.crawl([
            "https://e.com/": links(1000, "/p") + links(10, "https://e.org/"),
            "https://e.com/menu": links(1001, "/p"),
            "https://e.com/partners": links(11, "https://e.org/"),
        ])
        var a = CrawlAnalyzer.analyze(d)
        // «Больше», а не «не меньше».
        #expect((0...2).map { Self.issues(a, $0) } == [[], [.tooManyInternalOutlinks], [.tooManyExternalOutlinks]])
        let details = IssueDetails(d, a)
        #expect(details.text(.tooManyInternalOutlinks, page: 1) == "внутренних: 1001")
        #expect(details.text(.tooManyExternalOutlinks, page: 2) == "внешних: 11")
        #expect(IssueID.tooManyInternalOutlinks.title(d.config.thresholds).contains("1000"))
        d.config.thresholds.outInternalMax = 50
        d.config.thresholds.outExternalMax = 9
        a = CrawlAnalyzer.analyze(d)
        #expect(a.issues[.tooManyInternalOutlinks] == [0, 1] && a.issues[.tooManyExternalOutlinks] == [0, 2])
    }

    // MARK: P-747-11

    @Test func emptyAndNonDescriptiveAnchors() {
        var d = Self.crawl([
            "https://e.com/": """
            <a href="/a"><img src="i.png" alt="Телефоны"></a><a href="/a"><img src="1.png" alt=""><img src="2.png" alt="Чай"></a>
            <a href="/b" aria-label="Корзина"><img src="i.png"></a><a href="/b" title="Профиль"><svg></svg></a>
            <map><area href="/b" alt="Москва"></map><a href="/b">Подробнее о доставке</a><a href="/"></a><a href="https://e.org/">здесь</a>
            """,
            "https://e.com/bad": """
            <a href="/a"></a><a href="/b"><img src="i.png"></a>
            <a href="/a">Подробнее →</a><a href="/b">здесь</a><a href="/b">Здесь!</a><a href="/c">Read more</a><a href="/c">здесь</a><a href="/c">здесь</a>
            """,
            "https://e.com/arrows": (1...12).map { "<a href=\"/p\($0)\">»</a>" }.joined(),
        ])
        #expect(d.links.filter { $0.source == 0 }.map(\.anchor) == ["Телефоны", "Чай", "Корзина", "Профиль", "Москва", "Подробнее о доставке", "", "здесь"])
        var a = CrawlAnalyzer.analyze(d)
        #expect((0...2).map { Self.issues(a, $0) } == [[], [.emptyAnchors, .nonDescriptiveAnchors], [.emptyAnchors]])
        let details = IssueDetails(d, a)
        #expect(details.text(.emptyAnchors, page: 1) == "2: https://e.com/a | https://e.com/b")
        #expect(details.text(.nonDescriptiveAnchors, page: 1)
            == "6: «Подробнее →» → https://e.com/a | «здесь» → https://e.com/b | «Здесь!» → https://e.com/b | «Read more» → https://e.com/c | «здесь» → https://e.com/c ×2")
        // Больше десяти целей – не все.
        let many = details.text(.emptyAnchors, page: 2)
        #expect(many?.hasPrefix("12: https://e.com/p1 | ") == true && many?.hasSuffix("https://e.com/p10 | ещё 2") == true)

        // Список из настроек: сравнение то же, что у анкора, пустые строки не в счёт.
        d.config.thresholds.nonDescriptiveAnchors = ["  Подробнее О ДОСТАВКЕ… ", "", "→"]
        a = CrawlAnalyzer.analyze(d)
        #expect(a.issues[.nonDescriptiveAnchors] == [0] && a.issues[.emptyAnchors] == [1, 2])
    }

    // MARK: P-17

    @Test(arguments: [
        ("https://e.com/", []), ("https://e.com/catalog/phones", []), ("https://e.com/Catalog/%D0%9A%D0%B0%D1%82%D0%B0%D0%BB%D0%BE%D0%B3/", []),
        ("https://e.com/new_page", [.urlUnderscore]), ("https://e.com/a//b", [.urlDoubleSlash]), ("https://e.com//", [.urlDoubleSlash]),
        ("https://e.com/a%20b", [.urlSpace]), ("https://e.com/x?q=a%20b", [.urlSpace, .urlParameters]),
        // Подчёркивание и слэши в параметрах – не в пути.
        ("https://e.com/x?back_url=//a", [.urlParameters]),
        ("https://e.com/catalog/catalog/", [.urlRepeatedSegment]), ("https://e.com/x/a/b/a/b", [.urlRepeatedSegment]),
        // Повтор не подряд, разный регистр, похожее начало и дата – не повтор.
        ("https://e.com/ru/about/ru/", []), ("https://e.com/A/a/", []), ("https://e.com/seo/seo-audit/", []), ("https://e.com/news/2025/12/12/title", []),
        ("https://e.com/?s=chai", [.urlParameters, .urlInternalSearch]), ("https://e.com/x?a=1&s=", [.urlParameters, .urlInternalSearch]),
        ("https://e.com/search", [.urlInternalSearch]), ("https://e.com/ru/Search.php", [.urlInternalSearch]),
        ("https://e.com/search-engine/", []), ("https://e.com/x?sort=1", [.urlParameters]),
    ] as [(String, [IssueID])])
    func addressChecks(_ url: String, _ expected: [IssueID]) {
        #expect(URLChecks.issues(url, Thresholds()) == expected)
    }

    /// Длина – по читаемому виду: русский адрес из 100 букв не «длиннее 115», хотя в коде в нём больше 600 символов.
    @Test func addressLength() throws {
        var t = Thresholds()
        let cyrillic = try #require(URLNormalizer().normalize("https://e.com/" + String(repeating: "я", count: 101)))
        #expect(cyrillic.count == 620 && URLChecks.length(cyrillic) == 115)
        #expect(URLChecks.issues(cyrillic, t).isEmpty)
        #expect(URLChecks.issues("https://e.com/" + String(repeating: "a", count: 102), t) == [.urlTooLong])
        t.urlMax = 114
        #expect(URLChecks.issues(cyrillic, t) == [.urlTooLong])
    }

    /// Проверяются HTML-страницы с кодом 200, а не файлы, ошибки и редиректы.
    @Test func addressChecksOnlyForPages() {
        let page = SFChecksTests.page(0, "https://e.com/a_b/%D1%87%D0%B0%D0%B9/%D1%87%D0%B0%D0%B9/?x=1") { $0.metaRobots = ["noindex"] }
        var file = PageRecord(id: 1, url: "https://e.com/price_list.pdf", state: .fetched)
        file.statusCode = 200
        file.contentType = "application/pdf"
        var missing = SFChecksTests.page(2, "https://e.com/no_page")
        missing.statusCode = 404
        let d = SFChecksTests.crawl([page, file, missing])
        let a = CrawlAnalyzer.analyze(d)
        #expect((0...2).map { Self.issues(a, $0) } == [[.urlUnderscore, .urlRepeatedSegment, .urlParameters], [], []])
        let details = IssueDetails(d, a)
        #expect(details.text(.urlRepeatedSegment, page: 0) == "повтор: чай")
        #expect(details.text(.urlParameters, page: 0) == "noindex")
    }

    // MARK: P-747-12

    static let mixedHTML = """
    <html><head><link rel="stylesheet" href="http://e.com/style.css"><link rel="canonical" href="http://e.com/mixed">
    <script src="HTTP://cdn.example.org/app.js"></script></head><body>
    <a href="http://e.com/old">Старый адрес</a><a href="http://e.org/">Чужой сайт по http</a>
    <img src="http://e.com/a.png" alt=""><img src="http://e.com/a.png" alt=""><img src="/b.png" alt=""><img src="//cdn.example.org/c.png" alt="">
    <picture><source srcset="/s.webp 1x, http://e.com/s@2x.webp 2x"><img src="https://e.com/s.png" alt=""></picture>
    <iframe src="http://video.example.org/1"></iframe><video poster="http://e.com/poster.jpg"><source src="http://e.com/v.mp4"></video>
    <noscript><img src="http://counter.example.org/1.gif"></noscript><script>var u = "http://e.com/x.js";</script></body></html>
    """
    static let mixedResources = ["http://e.com/style.css", "http://e.com/a.png", "http://video.example.org/1",
                                 "http://e.com/s@2x.webp", "http://e.com/poster.jpg", "http://e.com/v.mp4", "HTTP://cdn.example.org/app.js"]

    @Test func insecureLinksAndMixedContent() throws {
        let d = Self.crawl([
            "https://e.com/": #"<a href="https://e.com/mixed">Смешанный контент</a><img src="/a.png" alt=""><script src="//cdn.example.org/app.js"></script>"#,
            "https://e.com/mixed": Self.mixedHTML,
            // Та же страница по http: ни смешанного контента, ни ссылки «с https на http».
            "http://e.com/copy": Self.mixedHTML,
        ])
        let h = try #require(d.page(1)?.html)
        #expect(Set(h.insecureResourceSamples.map { $0.lowercased() }) == Set(Self.mixedResources.map { $0.lowercased() }))
        #expect(h.insecureResources == 7 && d.page(0)?.html?.insecureResources == 0 && d.page(2)?.html?.insecureResources == 0)
        let a = CrawlAnalyzer.analyze(d)
        #expect((0...2).map { Self.issues(a, $0) } == [[], [.insecureLinks, .mixedContent], []])
        let details = IssueDetails(d, a)
        #expect(details.text(.insecureLinks, page: 1) == "1: http://e.com/old")
        #expect(details.text(.mixedContent, page: 1)?.hasPrefix("7: http://e.com/style.css | ") == true)
    }

    /// `<base href="http://…">`: по http грузятся и адреса без схемы.
    @Test func insecureBase() {
        let html = #"<head><base href="http://e.com/dir/"></head><body><img src="a.png" alt=""><img src="//cdn.example.org/b.png" alt=""><img src="https://e.com/c.png" alt=""><img src="data:image/png;base64,AAAA" alt=""></body>"#
        let h = Self.crawl(["https://e.com/": html]).pages[0].html
        #expect(h?.insecureResources == 2 && h?.insecureResourceSamples == ["http://e.com/dir/a.png", "http://cdn.example.org/b.png"])
    }

    @Test func srcsetAddresses() {
        #expect(HTMLAnalyzer.srcsetURLs(" a.jpg 1x, b.jpg 2x,c.jpg ") == ["a.jpg", "b.jpg", "c.jpg"])
        #expect(HTMLAnalyzer.srcsetURLs("/w_300,h_200/a.jpg 300w, data:image/png;base64,AA== 2x, d.jpg,") == ["/w_300,h_200/a.jpg", "data:image/png;base64,AA==", "d.jpg"])
        #expect(HTMLAnalyzer.srcsetURLs("").isEmpty)
    }

    // MARK: Старые обходы

    /// Настройки и страницы без новых полей читаются: пороги и список фраз – по умолчанию, смешанный контент молчит.
    @Test func oldRecordsWithoutNewFields() throws {
        func without<T: Codable>(_ value: T, _ object: String, _ keys: [String]) throws -> T {
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
            var inner = json[object] as! [String: Any]
            for k in keys { #expect(inner.removeValue(forKey: k) != nil, "\(k)") }
            json[object] = inner
            return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json))
        }
        var cfg = CrawlConfig()
        cfg.thresholds.outInternalMax = 5
        cfg.thresholds.nonDescriptiveAnchors = []
        #expect(try JSONDecoder().decode(CrawlConfig.self, from: JSONEncoder().encode(cfg)) == cfg)
        #expect(try without(cfg, "thresholds", ["outInternalMax", "outExternalMax", "urlMax", "nonDescriptiveAnchors"]).thresholds == Thresholds())
        let page = SFChecksTests.page(0, "https://e.com/") { $0.insecureResources = 1; $0.insecureResourceSamples = ["http://e.com/a.js"] }
        let old = try without(page, "html", ["insecureResources", "insecureResourceSamples"])
        #expect(old.html?.insecureResources == nil && old.html?.titles == page.html?.titles)
        #expect(CrawlAnalyzer.analyze(SFChecksTests.crawl([page])).issues[.mixedContent] == [0])
        #expect(CrawlAnalyzer.analyze(SFChecksTests.crawl([old])).issues[.mixedContent] == nil)
    }
}

/// Файл v2 без колонок, добавленных после 0.10.0. Расширение: заглушка сети общая, тесты идут по очереди.
extension CrawlSessionTests {
    @Test @MainActor func v2FileWithoutAddedColumnsResumes() async throws {
        Self.site()
        let html = ["Content-Type": "text/html; charset=utf-8"]
        let mixed = "<html><head><title>Страница</title></head><body><h1>Страница</h1><img src=\"http://stub.test/a.png\" alt=\"\"><a href=\"/\">Главная</a>"
            + "<script type=\"application/ld+json\">{\"@type\": \"Product\",}</script></body></html>"
        // /p1 обойдена до паузы, /p20 – после.
        for path in ["/p1", "/p20"] { StubProtocol.routes[path] = (200, html, mixed) }
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = Self.config()
        cfg.startURL = "https://stub.test/"
        let paused = try await Self.pausedCrawl(cfg, in: dir)
        let file = dir.appendingPathComponent("old.seocrawl")
        try FileManager.default.copyItem(at: try #require(paused.fileURL), to: file)
        func columns() throws -> Set<String> {
            let st = try SQLiteDB(path: file.path, readOnly: true).prepare("SELECT * FROM pages")
            return Set(st.columnNames)
        }
        let all = try columns()
        try {
            let db = try SQLiteDB(path: file.path, readOnly: false)
            for (name, _) in SchemaV2.addedColumns { try db.exec("ALTER TABLE pages DROP COLUMN \(name)") }
        }()
        let bare = try columns()
        #expect(bare == all.subtracting(SchemaV2.addedColumns.map(\.0)))

        // Только для чтения: файл не меняется, проверка молчит.
        let read = try CrawlStore.open(at: file, readOnly: true).load()
        #expect(read.pages.count == 6 && read.pages.allSatisfy { $0.html?.insecureResources == nil && $0.html?.schemaTypes == nil })
        #expect(CrawlStore.summary(at: file)?.pages == 6)
        #expect(CrawlAnalyzer.analyze(CrawlData(stored: read)).issues[.mixedContent] == nil)
        #expect(try columns() == bare)

        // На запись: колонки появляются один раз, обход продолжается, новые страницы проверяются, старые молчат.
        for _ in 1...2 { _ = try CrawlStore.open(at: file) }
        #expect(try columns() == all)
        let session = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        #expect(session.canResume)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.data.pages.count == 33)
        try Self.checkMatchesFile(session)
        for i in [IssueID.mixedContent, .jsonLDInvalid] { #expect((session.analysis.issues[i] ?? []).map { session.url($0) } == ["https://stub.test/p20"]) }
        #expect(session.data.pages.first { $0.url == "https://stub.test/p1" }?.html?.insecureResources == nil)
        #expect(session.data.pages.first { $0.url == "https://stub.test/p21" }?.html?.insecureResources == 0)
    }
}
