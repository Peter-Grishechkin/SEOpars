import Foundation
import Testing
@testable import SEOparsCore

/// Ключи дублей в файлах обходов и признак битой ссылки: то, что рефакторинг P-747-52 менять не должен.
@Suite struct KeysAndLinkRowsTests {
    /// Ключи лежат в сохранённых обходах: станут другими – и дубли старых и новых страниц одного обхода не сойдутся.
    @Test(arguments: [("", -3_750_763_034_362_895_579), ("a", -5_808_556_873_153_909_620), ("чай", -4_091_736_832_983_132_794),
                      ("Чай пуэр – 1 ₽", 3_469_719_400_219_153_448), ("\u{439}", 789_835_310_464_048_386), ("\u{438}\u{306}", -631_190_829_586_164_153),
                      ("a\u{0}b", -1_886_276_961_191_958_862), ("🍵", -52_195_773_508_555_274)] as [(String, Int64)])
    func textKeysAreStable(_ text: String, _ key: Int64) {
        #expect(SchemaV2.key(text) == key)
        #expect(Array(text.utf8).withUnsafeBufferPointer(SchemaV2.key) == key)
    }

    @Test func pageKeysInFileAreStable() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: CrawlConfig())
            try store.write(StoreWrite(newURLs: [URLEntry(id: 0, url: "https://e.com/A/%D1%87/")], pages: [SFChecksTests.page(0, "https://e.com/A/%D1%87/") {
                ($0.titles, $0.descriptions, $0.headings) = (["  Чай Пуэр "], ["Описание"], [Heading(level: 1, text: "ЁЛКА И\u{306}")])
            }]))
            let st = try store.db.prepare("SELECT title_key, description_key, h1_key, url_key, h2_key IS NULL FROM pages")
            #expect(try st.step())
            #expect((0..<5).map { st.int($0) } == [-333_395_001_339_497_620, 4_478_525_032_159_040_352, -6_248_226_759_204_922_433, -8_893_285_928_571_488_199, 1])
        }
    }

    /// 429 – цель не проверена, оборванный ответ – битая ссылка, какой бы код ни пришёл. Закрытая в robots.txt при «Соблюдать» не загружалась,
    /// а при «Игнорировать, но предупреждать» судится по своему ответу: сам запрет ссылку битой не делает (P-747-32).
    @Test func brokenLinkRows() throws {
        let targets: [(state: PageState, status: Int, text: String, isBroken: Bool)] = [
            (.fetched, 200, "200", false), (.fetched, 301, "301", false), (.fetched, 404, "404", true), (.fetched, 429, "429", false), (.fetched, 500, "500", true),
            (.failed, 0, "ошибка", true), (.failed, 200, "ошибка", true), (.failed, 429, "ошибка", true), (.blockedByRobots, 0, "robots.txt", false),
        ]
        let all = targets + targets
        let pages = all.enumerated().map { i, t in
            var p = PageRecord(id: Int32(i + 1), url: "https://e.com/\(i + 1)", state: t.state)
            p.statusCode = t.status
            // Вторая половина – те же ответы у страниц, закрытых в robots.txt.
            if i >= targets.count { p.robotsRule = "Disallow: / (User-agent: *)" }
            return p
        }
        // Последняя ссылка – на адрес, который не загружался.
        let last = Int32(all.count + 1)
        var d = SFChecksTests.crawl([SFChecksTests.page(0, "https://e.com/")] + pages, links: (1...last).map { StoreAnalyzerTests.link(0, $0) })
        d.urls.append("https://e.com/\(last)")
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let reader = try CrawlReader(StoreAnalyzer.analyze(StoreAnalyzerTests.save(d, in: dir)))
            let rows = try reader.links(LinkQuery(), limit: 100).rows
            #expect(rows.map(\.targetStatusText) == all.map(\.text) + [""] && rows.map(\.isBroken) == all.map(\.isBroken) + [false])
            #expect(try reader.links(LinkQuery(filter: .broken), limit: 100).rows == rows.filter(\.isBroken))
            #expect(try reader.results.metrics([0])[0]?.brokenOutlinks == rows.count(where: \.isBroken))
        }
    }
}
