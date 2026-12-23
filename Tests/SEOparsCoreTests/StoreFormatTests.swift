import Foundation
import Testing
@testable import SEOparsCore

/// Файл обхода, каким его писала версия 0.9.0 и старше: открывать его нельзя, но и испортить тоже.
enum V1File {
    static func write(_ c: CrawlConfig, to file: URL) throws {
        let db = try SQLiteDB(path: file.path, readOnly: false)
        try db.exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE meta(key TEXT PRIMARY KEY, value BLOB);
            CREATE TABLE urls(id INTEGER PRIMARY KEY, url TEXT NOT NULL);
            CREATE TABLE pages(id INTEGER PRIMARY KEY, record BLOB NOT NULL, html BLOB);
            CREATE TABLE links(source INTEGER, target INTEGER, anchor TEXT, rel INTEGER, kind INTEGER, zone INTEGER, external INTEGER);
            CREATE TABLE queue(id INTEGER PRIMARY KEY, depth INTEGER, priority INTEGER, seq INTEGER);
            CREATE TABLE sitemap(id INTEGER PRIMARY KEY);
            CREATE TABLE sitemap_files(id INTEGER, file TEXT, PRIMARY KEY(id, file));
            INSERT INTO urls VALUES(0, 'https://e.com/'), (1, 'https://e.com/1');
            INSERT INTO pages VALUES(0, '{}', NULL);
            INSERT INTO queue VALUES(1, 1, 0, 1);
            """)
        for (k, v) in ["config": try JSONEncoder().encode(c), "state": Data("paused".utf8), "createdAt": Data("1".utf8), "startId": Data("0".utf8)] {
            try db.prepare("INSERT INTO meta VALUES(?, ?)").bind(k, v).run()
        }
        try db.checkpoint()
    }

    static func schema(_ file: URL) throws -> [String] {
        let st = try SQLiteDB(path: file.path, readOnly: true).prepare("SELECT name || ': ' || COALESCE(sql, '') FROM sqlite_master ORDER BY name")
        var all: [String] = []
        while try st.step() { all.append(st.string(0) ?? "") }
        return all
    }
}

/// P-428: формат файла обхода v2.
@Suite struct StoreFormatTests {
    static func temporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Страница, у которой заполнено каждое поле.
    static func fullPage() -> PageRecord {
        var h = HTMLInfo()
        h.titles = ["Чай «Пуэр» 👨‍👩‍👧", "Второй \"title\""]
        h.descriptions = ["Первое\nописание", ""]
        h.keywords = "чай, пуэр"
        h.metaRobots = ["noindex, follow", "max-snippet:-1"]
        h.metaGooglebot = ["nofollow"]
        h.metaYandex = ["none"]
        h.canonicals = ["/a", "https://e.ru/a?x=1&y=2"]
        h.hreflang = [Hreflang(lang: "ru", href: "/ru/"), Hreflang(lang: "en-UK", href: "/en/")]
        h.lang = "ru"
        h.viewport = "width=device-width"
        h.ogTitle = "og"
        h.ogDescription = "og d"
        h.ogImage = "https://e.ru/i.png"
        h.twitterCard = "summary"
        h.metaRefresh = "0; url=/b"
        h.metaRefreshURL = "https://e.ru/b"
        h.headCount = 2
        h.bodyCount = 1
        h.headBreaker = "<img>"
        h.headHiddenTags = ["canonical"]
        h.headings = [Heading(level: 2, text: ""), Heading(level: 1, text: "чай «пуэр» 👨‍👩‍👧"), Heading(level: 1, text: "Длинный второй H1 страницы"),
                      Heading(level: 2, text: "Отзывы о чае"), Heading(level: 4, text: "c\u{0}d")]
        h.wordCount = 321
        h.contentHash = "abc123"
        h.scriptCount = 3
        h.scriptOnlyLinks = 4
        h.anchorTargets = 5
        h.scriptOnlyLinkSamples = ["https://e.ru/js"]
        h.imagesCount = 6
        h.imagesWithoutAlt = 1
        h.imagesWithoutAltSamples = ["/1.png"]
        h.imagesEmptyAlt = 2
        h.imagesEmptyAltSamples = ["/2.png"]
        h.altLengths = [120, 7]
        h.longestAlts = [ImageAltSample(src: "/3.png", length: 120)]
        h.insecureResources = 2
        h.insecureResourceSamples = ["http://e.ru/a.js", "http://cdn.test/b.png"]
        h.schemaTypes = SchemaTypes(jsonLD: ["Product", "Offer"], microdata: ["BreadcrumbList"])
        h.schemaFaults = [SchemaFault(type: "Offer", field: "price", source: [.google, .yandex], microdata: true, count: 2)]
        h.jsonLDErrors = [JSONLDError(block: 2, line: 14, column: 5, inPage: true, reason: .comma)]
        h.customFields = [FieldValue("1 290 ₽", matches: 2), FieldValue(), FieldValue("", matches: 1), .stopped]
        h.totalWords = 400
        h.contentAreaIsEmpty = true
        h.textSketch = Data([0, 1, 255])
        h.anchorIds = Data([7, 0])
        h.fragmentLinks = [FragmentLink(target: 3, fragment: "д\"#")]
        var p = PageRecord(id: 0, url: "https://e.ru/Чай/", state: .fetched)
        p.statusCode = 200
        p.error = "пояснение"
        p.redirectURL = "https://e.ru/to"
        p.redirectTo = 7
        p.contentType = "text/html; charset=utf-8"
        p.charset = "utf-8"
        p.responseTimeMs = 42
        p.sizeBytes = 5_000_000_000
        p.truncated = true
        p.headers = ["x-robots-tag": "noindex", "link": "</a>; rel=\"canonical\"", "x-nul": "a\u{0}b"]
        p.sniffedHTML = true
        p.html = h
        p.robotsRule = "Disallow: /чай (User-agent: *)"
        p.discoveryDepth = -1
        p.crawledAt = Date(timeIntervalSinceReferenceDate: 787_654_321.123_456_7)
        return p
    }

    static func records() -> [PageRecord] {
        let full = fullPage()
        var all = [full]
        func add(_ state: PageState, _ change: (inout PageRecord) -> Void) {
            var p = PageRecord(id: Int32(all.count), url: "https://e.ru/\(all.count)", state: state)
            change(&p)
            all.append(p)
        }
        // HTML разобран, но в нём ничего нет – это не то же, что «HTML не разбирался».
        add(.fetched) { $0.statusCode = 200; $0.html = HTMLInfo() }
        // Пустые строки и нули – не то же, что отсутствие значения.
        add(.fetched) {
            $0.statusCode = 200
            $0.sniffedHTML = false
            $0.error = ""
            $0.redirectURL = ""
            $0.redirectTo = 0
            var h = HTMLInfo()
            h.titles = [""]
            h.descriptions = [""]
            h.keywords = ""; h.lang = ""; h.viewport = ""; h.ogTitle = ""; h.ogDescription = ""; h.ogImage = ""; h.twitterCard = ""
            h.metaRefresh = ""; h.metaRefreshURL = ""; h.headBreaker = ""
            h.headCount = 0; h.bodyCount = 0; h.scriptCount = 0; h.scriptOnlyLinks = 0; h.anchorTargets = 0
            h.metaRobots = [""]
            h.headings = [Heading(level: 1, text: "")]
            $0.html = h
        }
        add(.fetched) { $0.statusCode = 200; $0.html = full.html; $0.html?.titles = ["a\u{0}b"]; $0.html?.descriptions = [] }
        add(.blockedByRobots) { _ in }
        add(.failed) { $0.error = "Соединение прервано"; $0.discoveryDepth = 3 }
        add(.fetched) { $0.statusCode = 429; $0.headers = ["retry-after": "0"]; $0.contentType = "text/html" }
        add(.fetched) { $0.statusCode = 301; $0.redirectURL = "https://e.ru/1"; $0.redirectTo = 1; $0.headers = ["location": "/1"] }
        return all
    }

    /// Каждое поле отличается от значения по умолчанию.
    static func expectFilled(_ full: Any, _ empty: Any, sourceLocation: SourceLocation = #_sourceLocation) {
        for (f, e) in zip(Mirror(reflecting: full).children, Mirror(reflecting: empty).children) {
            #expect(String(describing: f.value) != String(describing: e.value), "Поле \(f.label ?? "?") не заполнено", sourceLocation: sourceLocation)
        }
    }

    /// Новое поле записи без колонки в файле обхода тоже должно ронять этот тест: поэтому проверяется, что заполнено каждое.
    @Test func everyFieldIsFilled() throws {
        let full = Self.fullPage()
        Self.expectFilled(full, PageRecord(id: 1, url: "", state: .failed))
        Self.expectFilled(try #require(full.html), HTMLInfo())
    }

    /// Запись до и после файла равны.
    @Test func pagesRoundTrip() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.seocrawl")
        _ = try CrawlStore.create(at: file, config: CrawlConfig())
        let records = Self.records()
        let links = [LinkRecord(source: 0, target: 1, anchor: "анкор\u{0} с нулём", rel: [.nofollow, .ugc], kind: .image, zone: .aside, external: true),
                     LinkRecord(source: 1, target: 0, anchor: "", rel: [], kind: .hreflang, zone: .other, external: false)]
        let store = try CrawlStore.open(at: file)
        // Порядок записи – не порядок id: читается всё равно по id.
        try store.write(StoreWrite(newURLs: records.map { URLEntry(id: $0.id, url: $0.url) }, pages: records.reversed(), links: links))
        for read in [store, try CrawlStore.open(at: file, readOnly: true)] {
            let stored = try read.load()
            #expect(stored.pages == records)
            #expect(stored.links == links)
            #expect(stored.urls == records.map(\.url))
            #expect(try read.pages([3, 1]) == [records[3], records[1]])
        }
    }

    /// Колонки, которые SQLite сам не посчитает: длина в символах, дубли кириллицы без учёта регистра, директивы.
    @Test func computedColumns() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var records = Self.records()
        var twin = records[0]
        twin.id = Int32(records.count)
        twin.url = "https://e.ru/чай"
        twin.headers = [:]
        twin.html?.titles = ["  ЧАЙ «пуэр» 👨‍👩‍👧 "]
        twin.html?.metaRobots = []
        twin.html?.metaGooglebot = ["noindex"]
        twin.html?.metaYandex = []
        twin.html?.hreflang = [Hreflang(lang: "ru", href: "/")]
        records.append(twin)
        var cfg = CrawlConfig()
        cfg.userAgentPreset = .yandexbot
        let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: cfg)
        try store.write(StoreWrite(pages: records))
        func ints(_ sql: String) throws -> [Int?] {
            let st = try store.db.prepare(sql)
            guard try st.step() else { return [] }
            return (0..<Int32(st.columnNames.count)).map { st.isNull($0) ? nil : st.int($0) }
        }
        #expect(try ints("SELECT group_concat(id), COUNT(*) FROM pages WHERE title_key IS NOT NULL GROUP BY title_key HAVING COUNT(*) > 1") == [0, 2])
        #expect(try ints("SELECT a.url_key = b.url_key FROM pages a, pages b WHERE a.id = 0 AND b.id = \(twin.id)") == [1])
        #expect(try ints("SELECT title_length, title_count, h1_count, h2_count, h4_count, h1_equals_title, h2_key IS NULL FROM pages WHERE id = 0") == [12, 2, 2, 2, 1, 1, 1])
        #expect(try ints("SELECT h1_max_length, h2_max_length, meta_refresh_valid, hreflang_invalid FROM pages WHERE id = 0") == [26, 12, 1, 1])
        // Запрет для googlebot робота Яндекса не касается.
        #expect(try ints("SELECT SUM(noindex), SUM(nofollow), (SELECT noindex FROM pages WHERE id = \(twin.id)) FROM pages WHERE id IN (0, \(twin.id))") == [1, 1, 0])
        // Пустой title – не дубль, HTML без title и страница без HTML – NULL.
        #expect(try ints("SELECT title_key, title_length FROM pages WHERE id = 2") == [nil, 0])
        #expect(try ints("SELECT title_length, word_count, hreflang_invalid FROM pages WHERE id = 4") == [nil, nil, nil])
        #expect(try ints("SELECT COUNT(*) FROM json_each((SELECT headings FROM pages WHERE id = 0)) WHERE value->>'level' = 2 AND value->>'text' = ''") == [1])
    }

    @Test func newFileSchema() throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.seocrawl")
        let store = try CrawlStore.create(at: file, config: CrawlConfig())
        #expect(try store.meta("schema") == Data("2".utf8))
        let names = try V1File.schema(file).map { String($0.prefix { $0 != ":" }) }
        for name in ["links_source", "links_target", "metrics", "issues", "redirects"] { #expect(names.contains(name)) }
        // Поверх существующего обхода новый не создаётся.
        #expect(throws: StoreError.self) { try CrawlStore.create(at: file, config: CrawlConfig()) }
    }

    /// Файл из будущей версии или с непонятной версией: ошибка, а сам файл не меняется.
    @Test(arguments: [("3", "более новой версии SEOpars (формат 3"), ("v2", "Неизвестная версия формата"), ("1", "Неизвестная версия формата")])
    func unknownSchemaIsRefused(_ version: String, _ expected: String) throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.seocrawl")
        try {
            let store = try CrawlStore.create(at: file, config: CrawlConfig())
            try store.setMeta("schema", Data(version.utf8))
            try store.db.exec("DROP TABLE sitemap_files")
            try store.db.checkpoint()
        }()
        let before = try Data(contentsOf: file)
        for readOnly in [true, false] {
            let error = #expect(throws: StoreError.self) { try CrawlStore.open(at: file, readOnly: readOnly) }
            #expect(error?.description.contains(expected) == true, "\(error?.description ?? "")")
        }
        #expect(try Data(contentsOf: file) == before)
        // Обход из более новой версии остаётся в списке: иначе он выглядел бы пропавшим.
        #expect((CrawlStore.summary(at: file) != nil) == (version == "3"))
        #expect(CrawlStore.summary(at: file)?.isOutdated != true)
    }

    /// Обход 0.9.0 и старше: понятная ошибка вместо обхода, в списке он помечен и остальным не мешает, файл не меняется (решение 2026-12-21).
    @Test @MainActor func oldFileIsRefusedAndListed() async throws {
        let dir = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = CrawlConfig()
        cfg.startURL = "https://e.com/"
        let old = dir.appendingPathComponent("old.seocrawl"), new = dir.appendingPathComponent("new.seocrawl")
        try V1File.write(cfg, to: old)
        _ = try CrawlStore.create(at: new, config: cfg)
        try Data("мусор".utf8).write(to: dir.appendingPathComponent("bad.seocrawl"))
        let before = try Data(contentsOf: old)

        let list = CrawlLibrary.list(in: dir)
        #expect(list.map(\.fileURL.lastPathComponent) == ["new.seocrawl", "old.seocrawl"] && list.map(\.isOutdated) == [false, true])
        #expect(list.last?.pages == 1 && list.last?.startURL == "https://e.com/")
        let error = await #expect(throws: StoreError.self) { try await CrawlSession.open(old) }
        #expect(error?.description.hasPrefix("Обход сделан в SEOpars 0.9.0 или старше, эта версия такие файлы не открывает") == true)
        for readOnly in [true, false] { #expect(throws: StoreError.self) { try CrawlStore.open(at: old, readOnly: readOnly) } }
        #expect(try Data(contentsOf: old) == before)
    }

    /// Число страниц для списка – из отметки анализа, а если после неё обходили ещё – по таблице (P-747-23).
    @Test func pageCountInList() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let file = try StoreAnalyzerTests.save(CrawlReaderTests.crawl(3), in: dir), store = try CrawlStore.open(at: file)
            let count = try store.pages().count
            try store.saveState(.paused)
            #expect(CrawlStore.summary(at: file)?.pages == count)
            _ = try StoreAnalyzer.analyze(file)
            // Страница, которой в отметке нет: видно, что таблицу никто не считал.
            try store.write(StoreWrite(pages: [SFChecksTests.page(900, "https://e.com/900")]))
            #expect(CrawlStore.summary(at: file)?.pages == count)
            try store.write(StoreWrite(links: [StoreAnalyzerTests.link(900, 0)]))
            #expect(CrawlStore.summary(at: file)?.pages == count + 1)
            _ = try StoreAnalyzer.analyze(file)
            #expect(CrawlStore.summary(at: file)?.pages == count + 1)
        }
    }
}

/// Окно читает новое из файла обхода (P-428). Расширение, а не отдельный набор: заглушка сети общая, тесты идут по очереди.
extension CrawlSessionTests {
    static func config() -> CrawlConfig {
        var cfg = CrawlConfig()
        cfg.startURL = "http://stub.test/"
        cfg.delayMs = 0
        cfg.concurrency = 1
        return cfg
    }

    /// Окно показывает то, что лежит в файле: состояние и счётчики, страницы и их порядок, ссылки, а проверки – те же, что у прежнего движка.
    @MainActor static func checkMatchesFile(_ session: CrawlSession) throws {
        let store = try CrawlStore.open(at: try #require(session.fileURL), readOnly: true), stored = try store.load(), data = CrawlData(stored: stored)
        let reader = try #require(session.reader), overview = try #require(session.overview)
        #expect(session.analysisIsFinal && session.summary != nil)
        #expect(session.state == stored.state && session.config == stored.config)
        #expect(session.stats.crawled == stored.pages.count && session.stats.queued == stored.queue.count)
        #expect(try reader.rows(reader.order()) == PageRow.build(data, CrawlAnalyzer.analyze(data)))
        #expect(try reader.results.differences(from: CrawlAnalyzer.analyze(data), data) == [])
        let links = try reader.links(LinkQuery(), limit: .max)
        #expect(links.matched == stored.links.count && links.rows.map { [$0.sourceId, $0.targetId] } == stored.links.map { [$0.source, $0.target] })
        #expect(overview.sitemapURLs == stored.sitemapIds.count && overview.robotsText == stored.robotsText)
        // Счётчики, которые вёл обходчик, – те же, что по файлу.
        var live = session.stats
        (live.urlsPerSecond, live.inFlight) = (0, 0)
        #expect(try live == store.stats())
    }

    @Test @MainActor func windowMatchesFileOnPauseAndAtTheEnd() async throws {
        Self.site()
        StubProtocol.routes["/sitemap.xml"] = (200, ["Content-Type": "application/xml"],
                                               "<urlset><url><loc>http://stub.test/p1</loc></url><url><loc>http://stub.test/only</loc></url></urlset>")
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.pausedCrawl(Self.config(), in: dir)
        #expect(session.state == .paused && session.data.sitemapIds.count == 2)
        try Self.checkMatchesFile(session)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.data.pages.count == 34)
        try Self.checkMatchesFile(session)
    }

    /// Запись в файл не удалась: обход встаёт на паузу с сообщением, счётчики и окно – только по записанному.
    /// Причина устранена – «Продолжить» дописывает накопленное: ничего не потеряно, не задвоено и не запрошено дважды.
    @Test @MainActor func writeErrorPausesAndLosesNothing() async throws {
        Self.site()
        StubProtocol.log = []
        defer { StubProtocol.log = nil }
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.pausedCrawl(Self.config(), in: dir)
        let file = try #require(session.fileURL)
        let other = try SQLiteDB(path: file.path, readOnly: false)
        try other.exec("CREATE TRIGGER full BEFORE INSERT ON pages BEGIN SELECT RAISE(ABORT, 'диск полон'); END")

        // Второй раз – пока причина не устранена: то же самое, с новым сообщением.
        for attempt in 1...2 {
            session.resume()
            await session.waitUntilIdle()
            #expect(session.state == .paused && session.canResume)
            #expect(session.messages.filter { $0.hasPrefix("Не удалось записать файл обхода: SQLite: диск полон") }.count == attempt)
            #expect(session.data.pages.count == 6 && session.stats.crawled == 6)
            #expect(session.stats.queued > 0)
        }
        let stored = try CrawlStore.open(at: file, readOnly: true).load()
        #expect(stored.pages.count == 6 && stored.links == session.data.links && !stored.queue.isEmpty)

        try other.exec("DROP TRIGGER full")
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.data.pages.count == 33 && session.stats.queued == 0)
        try Self.checkMatchesFile(session)
        let log = StubProtocol.log ?? []
        #expect(log.count == 34 && Set(log).count == 34)
    }

    /// Новое не прочиталось из файла: окно говорит об этом один раз и показывает прежнее, а не молчит и не пробует по кругу.
    @Test @MainActor func readErrorIsReported() async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.pausedCrawl(Self.config(), in: dir)
        let file = try #require(session.fileURL)
        try SQLiteDB(path: file.path, readOnly: false)
            .exec("CREATE TRIGGER broken AFTER INSERT ON pages BEGIN UPDATE pages SET state = '?' WHERE id = NEW.id; END")
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.crawled == 33)
        #expect(session.reader?.pageCount == 6 && !session.analysisIsFinal && session.lastError == session.messages.last)
        #expect(session.messages.count { $0.hasPrefix("Не удалось посчитать проверки по файлу обхода") } == 1)
    }

    @Test func crawlWithoutFileIsRefused() async {
        Self.site()
        let crawler = Crawler(config: Self.config(), store: nil, protocolClasses: [StubProtocol.self])
        await crawler.start()
        var events = crawler.events.makeAsyncIterator()
        #expect(await events.next()?.messages == ["Обход не начат: нет файла, куда его записывать"])
        #expect(await crawler.state == .idle)
    }
}
