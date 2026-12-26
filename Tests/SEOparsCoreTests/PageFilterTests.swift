import Foundation
import Testing
@testable import SEOparsCore

/// «Страница с контентом» одна для проверок, фильтров и «Обзора» (P-747-36): код 200 и разобранный HTML, а не Content-Type.
@Suite struct PageFilterTests {
    /// Фильтр таблицы и проверки, которые отбирают то же самое.
    static let pairs: [(PageFilter, [IssueID])] = [
        (.noTitle, [.titleMissing]), (.titleLength, [.titleTooShort, .titleTooLong]), (.noDescription, [.descriptionMissing]),
        (.descriptionLength, [.descriptionTooShort, .descriptionTooLong]), (.noH1, [.h1Missing]), (.multipleH1, [.h1Multiple]),
        (.noCanonical, [.canonicalMissing]), (.headingIssues, PageFields.headingIssueNames.map(\.id)),
        (.redirects, [.redirect3xx]), (.errors, [.client4xx, .server5xx, .connectionError]), (.clientError, [.client4xx]), (.serverError, [.server5xx]),
        (.noResponse, [.connectionError]), (.blocked, [.blockedByRobots]), (.notChecked, [.rateLimited429]),
    ]
    /// Здесь проверка уже намеренно: она молчит о неиндексируемой странице и о PDF, а фильтр называет то, что есть.
    static let wider: [(PageFilter, IssueID)] = [(.canonicalOther, .canonicalOther), (.deep, .deepPages)]

    static func reader(_ d: CrawlData, _ body: (CrawlReader) throws -> Void) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { try body(CrawlReader(StoreAnalyzer.analyze(StoreAnalyzerTests.save(d, in: $0)))) }
    }

    static func checkPairs(_ r: CrawlReader, _ note: String = "") throws {
        for (filter, issues) in pairs {
            let found = try Set(issues.flatMap { try r.results.pages(with: $0) }).sorted()
            #expect(try r.order(filter: filter) == found, "\(filter) \(note)")
        }
        let indexable = Set(try r.order(filter: .indexable)).intersection(try r.order(filter: .content))
        // Глубину проверка смотрит только у «Паука»: в списке URL ссылки неполные.
        for (filter, issue) in wider where filter != .deep || r.config.mode == .spider {
            let shown = Set(try r.order(filter: filter)), found = Set(try r.results.pages(with: issue))
            #expect(found.isSubset(of: shown) && shown.subtracting(found).isDisjoint(with: indexable), "\(filter) \(note)")
        }
    }

    /// Обход из ответов сервера: код, Content-Type и тело.
    static func crawl(_ responses: [(status: Int, type: String, body: String)]) throws -> CrawlData {
        var d = CrawlData(config: CrawlConfig())
        d.startId = 0
        for (i, r) in responses.enumerated() {
            let address = "https://e.ru/\(i)"
            var res = FetchResult()
            (res.statusCode, res.headers, res.body, res.responseTimeMs) = (r.status, ["content-type": r.type], Data(r.body.utf8), 100)
            let job = Crawler.Job(item: QueueItem(id: Int32(i), depth: 0, priority: 0, seq: i), url: address, normalizer: URLNormalizer())
            d.urls.append(address)
            d.pages.append(Crawler.buildRecord(job: job, url: try #require(URL(string: address)), res: res).0)
        }
        return d
    }

    @Test func filtersFollowParsedHTML() throws {
        let empty = "<html><body><p>текст</p></body></html>", twoH1 = "<html><title>Т</title><meta name=description content=О><h1>1</h1><h1>2</h1></html>"
        let d = try Self.crawl([
            (200, "text/html", ""),                       // тела нет: проверять нечего
            (200, "Text/HTML; charset=utf-8", empty),     // регистр в заголовке бывает любым
            (200, "", empty),                             // заголовка нет, но это HTML
            (200, "text/html", twoH1), (404, "text/html", empty), (203, "text/html", twoH1), (200, "application/pdf", "%PDF"),
        ])
        try Self.reader(d) { r in
            try Self.checkPairs(r)
            #expect(try r.order(filter: .noTitle) == [1, 2] && r.order(filter: .noDescription) == [1, 2] && r.order(filter: .noH1) == [1, 2])
            #expect(try r.order(filter: .titleLength) == [3] && r.order(filter: .descriptionLength) == [3] && r.order(filter: .multipleH1) == [3])
            #expect(try r.order(filter: .orphans) == [1, 2, 3] && r.order(filter: .noCanonical) == [1, 2, 3] && r.order(filter: .content) == [1, 2, 3])
            #expect(try r.order(filter: .html) == [0, 1, 2, 3, 4, 5])
            #expect(try r.overview().content == 3)
        }
    }

    /// Тег canonical есть, но адрес в нём не разбирается: ни фильтр, ни проверка не говорят «нет», а колонка показывает, что с ним.
    @Test func brokenCanonicalIsNotMissing() throws {
        func page(_ canonical: String?) -> String { "<html><head><title>Т</title>" + (canonical.map { "<link rel=canonical href='\($0)'>" } ?? "") + "</head><body>текст</body></html>" }
        let d = try Self.crawl([nil, "", "http://", "mailto:a@e.ru", "https://e.ru/4"].map { (200, "text/html", page($0)) } + [(203, "text/html", page("https://e.ru/0"))])
        try Self.reader(Self.linked(d)) { r in
            try Self.checkPairs(r)
            #expect(try r.rows(Array(0...5)).map(\.canonicalState) == ["нет", "не разобран", "не разобран", "не разобран", "на себя", "на другой"])
            #expect(try r.order(filter: .noCanonical) == [0] && r.order(filter: .canonicalOther) == [])
            #expect(try r.results.pages(with: .canonicalRelative) == [1, 2, 3] && r.results.pages(with: .canonicalMissing) == [0])
            #expect(try CrawlExport(r).brief([.canonicalRelative]).contains("(пустой)"))
        }
    }

    /// Битый тег рядом с верным: колонка показывает верный, а проверка говорит о битом.
    @Test func brokenCanonicalNextToGoodOne() throws {
        let page = "<html><head><title>Т</title><link rel=canonical href=''><link rel=canonical href='https://e.ru/0'></head><body>текст</body></html>"
        try Self.reader(Self.linked(try Self.crawl([(200, "text/html", page)]))) { r in
            try Self.checkPairs(r)
            #expect(try r.rows([0]).map(\.canonicalState) == ["на себя"] && r.results.pages(with: .canonicalRelative) == [0])
        }
    }

    /// Кодов от 600 в HTTP нет, их отдают защиты от роботов. RFC 9110 велит считать их ошибкой сервера – и проверка, и фильтр, и счётчики (P-747-58).
    @Test func nonstandardCodesAreServerErrors() throws {
        let codes = [200, 500, 599, 600, 999, 404]
        try Self.reader(try Self.crawl(codes.map { ($0, "text/html", "<title>Т</title>") })) { r in
            try Self.checkPairs(r)
            #expect(try r.order(filter: .serverError) == [1, 2, 3, 4] && r.order(filter: .errors) == [1, 2, 3, 4, 5])
            let stats = try r.overview().stats
            #expect(stats.status5xx == 4 && stats.status4xx == 1 && stats.status2xx == 1 && stats.crawled == 6)
        }
    }

    /// Такой код доходит от сервера до файла как есть, а сайт, который отвечает только им, – закрыт от роботов.
    @Test @MainActor func nonstandardCodeFromServer() async throws {
        let server = try await MiniServer { r in r.path == "/robots.txt" ? nil : .init("", status: "999 Request Denied") }
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await CrawlEngineFixesTests.start(CrawlEngineFixesTests.config(server), in: dir)
        await session.waitUntilIdle()
        #expect(session.stats.status5xx == 1 && session.data.pages.map(\.statusCode) == [999])
        #expect(session.accessNotice?.contains("защищён от роботов") == true && session.accessNotice?.contains("600 и выше – 1") == true, "\(session.accessNotice ?? "нет")")
        let again = try await CrawlSession.open(try #require(session.fileURL))
        await again.waitUntilIdle()
        #expect(again.accessNotice == session.accessNotice, "\(again.accessNotice ?? "нет")")
    }

    /// Ссылки canonical, как их записал бы обходчик.
    static func linked(_ crawl: CrawlData) -> CrawlData {
        var d = crawl
        for p in d.pages {
            for c in p.html?.canonicals ?? [] {
                guard let url = URLNormalizer().normalize(c, base: URL(string: p.url)), let to = d.urls.firstIndex(of: url) else { continue }
                d.links.append(LinkRecord(source: p.id, target: Int32(to), anchor: "", rel: [], kind: .canonical, zone: .other, external: false))
            }
        }
        return d
    }

    /// То же на случайных обходах: Content-Type в них от содержимого не зависит.
    @Test func filtersMatchChecks() throws {
        for seed in 0..<30 { try Self.reader(CrawlReaderTests.crawl(seed)) { try Self.checkPairs($0, "seed \(seed)") } }
    }

    /// Закрытые в robots.txt не запрашивались: среднее время ответа – без них. Не ответившие – запрашивались.
    @Test func averageTimeSkipsBlockedPages() throws {
        var d = try Self.crawl([(200, "text/html", "<h1>1</h1>"), (404, "text/html", ""), (200, "text/html", ""), (200, "text/html", ""), (200, "text/html", "")])
        (d.pages[1].state, d.pages[1].statusCode, d.pages[1].responseTimeMs) = (.failed, 0, 400)
        for i in 2...4 { d.pages[i] = PageRecord(id: Int32(i), url: d.urls[i], state: .blockedByRobots) }
        try Self.reader(d) { r in try #expect(r.overview().responseMs == 250) }
        for i in 0...1 { d.pages[i] = PageRecord(id: Int32(i), url: d.urls[i], state: .blockedByRobots) }
        try Self.reader(d) { r in try #expect(r.overview().responseMs == 0) }
    }
}
