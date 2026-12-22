import Foundation
import Testing
@testable import SEOparsCore

/// sitemap.xml из обхода (P-1068): SPEC, «Создание sitemap.xml».
@Suite struct SitemapExportTests {
    typealias Page = CompareTests.Page

    /// Страницы, которым в sitemap не место, – по одной на причину, и четыре, которым место.
    static func site(at base: String = "https://e.com") -> CrawlData {
        var d = CompareTests.site([
            Page("/%D1%87%D0%B0%D0%B9/"), Page("/search?a=1&b='2'"), Page("/clean"),
            Page("/noindex") { $0.html.metaRobots = ["noindex"] }, Page("/header") { $0.headers = ["x-robots-tag": "noindex"] },
            Page("/404") { $0.status = 404 }, Page("/500") { $0.status = 500 }, Page("/429") { $0.status = 429 }, Page("/silent") { $0.state = .failed },
            Page("/old") { ($0.status, $0.redirect) = (301, "/clean") }, Page("/copy"), Page("/file.pdf"), Page("/closed") { $0.state = .blockedByRobots },
            Page("/" + String(repeating: "a", count: 2048)),
        ], at: base)
        func index(_ path: String) -> Int { d.urls.firstIndex(of: base + path)! }
        // canonical – на соседнюю страницу; документ отвечает 200, но не HTML.
        let copy = index("/copy"), clean = Int32(index("/clean"))
        d.pages[copy].html?.canonicals = [base + "/clean"]
        for i in d.links.indices where d.links[i].kind == .canonical && d.links[i].source == Int32(copy) { d.links[i].target = clean }
        d.pages[index("/file.pdf")].html = nil
        d.pages[index("/file.pdf")].contentType = "application/pdf"
        return d
    }
    static let expected = ["/", "/%D1%87%D0%B0%D0%B9/", "/search?a=1&b='2'", "/clean"]

    /// Что в файле не так по схеме sitemap.xsd или siteindex.xsd и по пределам.
    static func problems(_ file: URL, root: String, limits: CrawlExport.SitemapLimits = .init()) throws -> [String] {
        let data = try Data(contentsOf: file), xml = try XMLDocument(data: data), top = try #require(xml.rootElement())
        var out: [String] = []
        if top.name != root || top.uri != "http://www.sitemaps.org/schemas/sitemap/0.9" { out.append("корень \(top.name ?? "")") }
        let entries = (top.children ?? []).compactMap { $0 as? XMLElement }
        if entries.isEmpty || entries.count > limits.urls { out.append("записей \(entries.count)") }
        if data.count > limits.bytes { out.append("байт \(data.count)") }
        if !data.starts(with: Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>".utf8)) || !data.allSatisfy({ $0 < 128 }) { out.append("кодировка") }
        for e in entries {
            let names = (e.children ?? []).map { $0.name ?? "" }, loc = e.elements(forName: "loc").first?.stringValue ?? ""
            if e.name != (root == "urlset" ? "url" : "sitemap") || (names != ["loc"] && names != ["loc", "lastmod"]) { out.append("\(e.name ?? ""): \(names)") }
            if URL(string: loc)?.host == nil || loc.count >= 2048 { out.append("адрес \(loc)") }
            if let date = e.elements(forName: "lastmod").first?.stringValue, try Date(date, strategy: .iso8601).timeIntervalSince1970 < 0 { out.append(date) }
        }
        return out
    }

    static func export(_ d: CrawlData, in dir: URL) throws -> CrawlExport { CrawlExport(try CrawlReaderTests.Pair(d, in: dir).reader) }
    static func files(_ dir: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }

    @Test func onlyIndexablePages() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let out = dir.appendingPathComponent("карта/sitemap", isDirectory: true)
            let (plan, files) = try Self.export(Self.site(), in: dir).writeSitemap(to: out)
            #expect(try Self.files(out) == files && files == ["sitemap.xml"])
            #expect(try Self.problems(out.appendingPathComponent("sitemap.xml"), root: "urlset") == [])
            let read = SitemapParser.parse(try Data(contentsOf: out.appendingPathComponent("sitemap.xml")))
            #expect(read.urls == Self.expected.map { "https://e.com" + $0 } && read.sitemaps.isEmpty)
            #expect(plan.pages == 4 && plan.origin == "https://e.com")
            #expect(plan.notes.contains { $0.hasPrefix("Не вошли адреса длиннее 2047 символов: 1.") } && plan.notes.contains { $0.hasPrefix("lastmod нет: сервер не отдаёт") }, "\(plan.notes)")
            #expect(plan.warnings == ["Не загрузились (нет ответа, 429 или 5xx): 3. Если это временно, повторите обход: сейчас этих страниц в файле нет."])
        }
    }

    /// Больше предела – части и индекс; части читаются своим же разбором и вместе дают все адреса.
    @Test func splitsLargeSitemap() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let export = try Self.export(CompareTests.site((0..<24).map { Page("/p\($0)") }), in: dir)
            for (limits, parts) in [(CrawlExport.SitemapLimits(urls: 10), 3), (.init(urls: 25), 1), (.init(urls: 5), 5), (.init(bytes: 400), 4), (.init(bytes: 160), 25)] {
                let out = dir.appendingPathComponent("\(limits)"), index = out.appendingPathComponent("sitemap.xml")
                let files = try export.writeSitemap(to: out, limits).files
                #expect(try Self.files(out) == files.sorted() && files.count == (parts == 1 ? 1 : parts + 1), "\(limits): \(files)")
                if parts == 1 {
                    #expect(try Self.problems(index, root: "urlset", limits: limits) == [])
                    continue
                }
                #expect(try Self.problems(index, root: "sitemapindex") == [])
                let maps = SitemapParser.parse(try Data(contentsOf: index)).sitemaps
                #expect(maps == (1...parts).map { "https://e.com/sitemap-\($0).xml" })
                let urls = try maps.flatMap { map in
                    let file = out.appendingPathComponent(URL(string: map)!.lastPathComponent)
                    #expect(try Self.problems(file, root: "urlset", limits: limits) == [], "\(limits)")
                    return SitemapParser.parse(try Data(contentsOf: file)).urls
                }
                #expect(urls == ["https://e.com/"] + (0..<24).map { "https://e.com/p\($0)" })
            }
        }
    }

    /// Старт с http://e.com ушёл на https://www.e.com: sitemap – для него, поддомены и http – нет.
    @Test func oneHost() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var d = CompareTests.site([Page("/a"), Page("/b"), Page("/c"), Page("/d")])
            d.urls = ["http://e.com/", "https://www.e.com/", "https://www.e.com/b", "https://blog.e.com/", "https://blog.e.com/d"]
            for i in d.pages.indices { d.pages[i].url = d.urls[i] }
            (d.pages[0].statusCode, d.pages[0].html, d.pages[0].redirectURL, d.pages[0].redirectTo) = (301, nil, d.urls[1], 1)
            let export = try Self.export(d, in: dir), plan = try export.sitemapPlan()
            #expect(plan.origin == "https://www.e.com" && plan.pages == 2 && plan.notes[0].hasPrefix("Не вошли страницы других адресов: https://blog.e.com – 2."), "\(plan)")
            let out = dir.appendingPathComponent("out")
            try export.writeSitemap(to: out)
            #expect(SitemapParser.parse(try Data(contentsOf: out.appendingPathComponent("sitemap.xml"))).urls == ["https://www.e.com/", "https://www.e.com/b"])
            #expect(plan.placement.contains("https://www.e.com/sitemap.xml"))

            // Список URL, где у первого адреса страниц нет: хост – самый частый.
            d.config.mode = .list
            d.pages[0].redirectURL = "https://elsewhere.org/"
            d.pages[0].redirectTo = nil
            d.links.removeAll { $0.kind == .redirect }
            d.pages[2].html?.metaRobots = ["noindex"]
            let list = try Self.export(d, in: dir).sitemapPlan()
            #expect(list.origin == "https://blog.e.com" && list.pages == 2 && list.warnings[0].contains("обходился список URL"), "\(list)")
        }
    }

    @Test func datesFromServer() throws {
        let crawled = Date(timeIntervalSince1970: 1_798_027_200) // 2026-12-23 12:00 UTC
        /// Что записано в lastmod у страниц с такими заголовками.
        func written(_ headers: [String?], in dir: URL) throws -> (dates: [String], note: String) {
            var d = CompareTests.site((1..<headers.count).map { Page("/p\($0)") })
            for (i, h) in headers.enumerated() { (d.pages[i].headers, d.pages[i].crawledAt) = (h.map { ["last-modified": $0] } ?? [:], crawled) }
            let export = try Self.export(d, in: dir), out = dir.appendingPathComponent(UUID().uuidString)
            let plan = try export.writeSitemap(to: out).plan, file = out.appendingPathComponent("sitemap.xml")
            #expect(try Self.problems(file, root: "urlset") == [])
            let entries = try XMLDocument(data: Data(contentsOf: file)).rootElement()!.elements(forName: "url")
            return (entries.map { $0.elements(forName: "lastmod").first?.stringValue ?? "" }, plan.notes.last ?? "")
        }
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let old = ["Sun, 20 Dec 2026 10:00:00 GMT", "Mon, 02 Mar 2026 05:06:07 GMT"], now = "Wed, 23 Dec 2026 12:00:01 GMT"
            #expect(try written([old[0], old[1], nil], in: dir) == (["2026-12-20T10:00:00Z", "2026-03-02T05:06:07Z", ""], "lastmod – из заголовка Last-Modified: он есть у 2 страниц, у остальных даты нет."))
            #expect(try written([old[0], old[1], now, "вчера", "Thu, 01 Jan 1970 00:00:00 GMT"], in: dir).dates == ["2026-12-20T10:00:00Z", "2026-03-02T05:06:07Z", "", "", ""])
            #expect(try written([old[0], nil], in: dir).dates == ["2026-12-20T10:00:00Z", ""])
            // Текущее время у большинства, все файлы выложены разом, дата из будущего.
            for (headers, reason) in [([old[0], now, now], "время обхода"), ([old[0], "Sun, 20 Dec 2026 10:00:09 GMT", old[1]], "один и тот же час"), (["Fri, 01 Jan 2027 00:00:00 GMT", nil], "время обхода")] {
                let r = try written(headers, in: dir)
                #expect(r.dates.allSatisfy(\.isEmpty) && r.note.contains(reason), "\(headers): \(r)")
            }
        }
    }

    @Test(arguments: [
        ("Sun, 20 Dec 2026 10:00:00 GMT", "2026-12-20T10:00:00Z"), ("Sat, 29 Feb 2020 23:59:59 GMT", "2020-02-29T23:59:59Z"), ("Sunday, 20-Dec-26 10:00:00 GMT", nil),
        ("Sun Dec 20 10:00:00 2026", nil), ("Sun, 20 Дек 2026 10:00:00 GMT", nil), ("Sun, 20 Dec 2026 25:00:00 GMT", nil), ("Sun, 20 Dec 2026 10:00:00 +0300", nil), ("", nil),
    ]) func httpDate(_ header: String, _ expected: String?) {
        #expect(HTTPDate(header)?.w3c == expected)
        #expect(HTTPDate(header).map { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval($0.seconds))) } == expected)
    }

    @Test func warnings() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var d = CompareTests.site([Page("/a")])
            #expect(try Self.export(d, in: dir).sitemapPlan().warnings == [])
            (d.config.maxDepth, d.config.scope, d.config.excludePatterns, d.config.respectRobots) = (3, .subfolder, ["/x/"], false)
            let file = try StoreAnalyzerTests.save(d, in: dir)
            try CrawlStore.open(at: file).write(StoreWrite(newURLs: [URLEntry(id: 5, url: "https://e.com/later")], queueAdd: [QueueItem(id: 5, depth: 1, priority: 0, seq: 0)]))
            let warnings = try CrawlExport(CrawlReader(StoreAnalyzer.analyze(file, preliminary: true))).sitemapPlan().warnings
            #expect(warnings.count == 3 && warnings[0].hasPrefix("Обход не закончен, в очереди 1:"), "\(warnings)")
            #expect(warnings[1].contains("(предел глубины 3, только подпапка, часть адресов исключена правилами)") && warnings[2].contains("без учёта robots.txt"))
        }
    }

    /// Готовый sitemap на месте, а после ошибки не остаётся ничего.
    @Test func keepsExistingFiles() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let export = try Self.export(CompareTests.site([Page("/a")]), in: dir)
            for name in ["sitemap.xml", "sitemap-1.xml", "sitemap-12.xml"] {
                let out = dir.appendingPathComponent(name + "-папка")
                try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                try Data("сайт".utf8).write(to: out.appendingPathComponent(name))
                #expect(throws: StoreError.self) { try export.writeSitemap(to: out) }
                #expect(try Self.files(out) == [name] && Data(contentsOf: out.appendingPathComponent(name)) == Data("сайт".utf8))
            }
            var closed = CompareTests.site([Page("/a")])
            for i in closed.pages.indices { closed.pages[i].html?.metaRobots = ["noindex"] }
            let out = dir.appendingPathComponent("пусто")
            #expect(throws: StoreError.self) { try Self.export(closed, in: dir).writeSitemap(to: out) }
            #expect(try Self.files(out) == [])
        }
    }

    @Test func cli() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let file = try StoreAnalyzerTests.save(Self.site(), in: dir), out = dir.appendingPathComponent("карта")
            let r = try CLIArgumentsTests().run(["report", file.path, "--sitemap", out.path])
            #expect(r.code == 0 && r.out.contains("Sitemap: адресов 4, файлов 1 – \(out.path)/sitemap.xml") && r.out.contains("Внимание: Не загрузились"), "\(r.out)\(r.err)")
            #expect(try Self.files(out) == ["sitemap.xml"])
            let again = try CLIArgumentsTests().run(["report", file.path, "--sitemap", out.path])
            #expect(again.code == 1 && again.err.contains("Файл уже есть"), "\(again.err)")
        }
    }
}
