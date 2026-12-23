import Foundation
import Testing
@testable import SEOparsCore

/// Внутренний PageRank (P-18). Ожидаемые веса посчитаны отдельно от кода: точным решением системы
/// (I − d·M)·y = 1 на дробях в Python и нормировкой суммы к числу страниц графа.
@Suite struct PageRankTests {
    static func link(_ s: Int32, _ t: Int32, rel: RelFlags = [], kind: LinkKind = .anchor, zone: LinkZone = .content, external: Bool = false, anchor: String = "ссылка") -> LinkRecord {
        LinkRecord(source: s, target: t, anchor: anchor, rel: rel, kind: kind, zone: zone, external: external)
    }

    /// Граф на все правила: дубль, ссылка на себя, внешняя, nofollow, повтор с nofollow и без, редирект,
    /// незагруженный адрес, картинка-ссылка, canonical и hreflang (не рёбра), meta robots nofollow, 404 и тупик.
    static func graphCrawl(mode: CrawlMode = .spider) -> CrawlData {
        typealias T = SFChecksTests
        var redirect = PageRecord(id: 5, url: "https://site.test/old", state: .fetched)
        redirect.statusCode = 301
        redirect.redirectURL = "https://site.test/d"
        redirect.redirectTo = 4
        var notFound = PageRecord(id: 8, url: "https://site.test/404", state: .fetched)
        notFound.statusCode = 404
        let pages = [
            T.page(0, "https://site.test/"), T.page(1, "https://site.test/a"), T.page(2, "https://site.test/b"),
            T.page(3, "https://site.test/c"), T.page(4, "https://site.test/d"), redirect,
            T.page(7, "https://site.test/nf") { $0.metaRobots = ["noindex, nofollow"] }, notFound,
        ]
        let links = [
            link(0, 1), link(0, 2), link(0, 2), link(0, 0), link(0, 10, external: true), link(0, 3, rel: .nofollow),
            link(1, 0), link(1, 5), link(1, 6), link(1, 8),
            link(2, 3, rel: .nofollow), link(2, 3), link(2, 1), link(2, 4, kind: .image),
            link(4, 0), link(4, 7), link(4, 1, kind: .canonical), link(4, 2, kind: .hreflang),
            link(5, 4, kind: .redirect),
            link(7, 0), link(7, 1),
        ]
        var d = T.crawl(pages, links: links) { $0.mode = mode }
        d.urls = (0...10).map { "https://site.test/u\($0)" }
        for p in pages { d.urls[Int(p.id)] = p.url }
        return d
    }

    @Test func weightsMatchExactSolution() throws {
        let a = CrawlAnalyzer.analyze(Self.graphCrawl())
        // Ссылка 1 → /old → /d передаёт 90 % (один шаг редиректа).
        let expected: [Int32: Double] = [0: 1.274277912092, 1: 1.108239615143, 2: 0.863563336475, 3: 0.837455558823,
                                         4: 1.049406385220, 7: 1.038776993874, 8: 0.828280198373]
        for (id, w) in expected {
            let got = try #require(a.metrics[id]?.weight, "страница \(id)")
            #expect(abs(got - w) < 1e-6, "страница \(id): \(got) вместо \(w)")
        }
        // Редирект веса не получает и места не занимает.
        #expect(a.metrics[5]?.weight == nil)
        #expect(a.metrics[5]?.weightRank == nil)
        // Сумма весов – число страниц графа: вес нигде не теряется в итоге, потери раздаются поровну.
        let sum = a.metrics.values.compactMap(\.weight).reduce(0, +)
        #expect(abs(sum - 7) < 1e-9)
        let ranks = [0, 1, 4, 7, 2, 3, 8].map { a.metrics[Int32($0)]?.weightRank }
        #expect(ranks == [1, 2, 3, 4, 5, 6, 7])
    }

    @Test func graphFollowsRules() throws {
        let pr = try #require(CrawlAnalyzer.analyze(Self.graphCrawl()).pageRank)
        let g = pr.graph
        func node(_ id: Int32) throws -> Int { try #require(g.node(ofPage: id)) }
        // Знаменатель – уникальные цели: у главной 1, 2, внешняя, 3 с nofollow; ссылка на себя не считается.
        #expect(g.outDegree[try node(0)] == 4)
        #expect(g.outDegree[try node(1)] == 4)
        #expect(g.outDegree[try node(2)] == 3)
        #expect(g.outDegree[try node(4)] == 2)
        #expect(g.outDegree[try node(7)] == 2)
        // /c получает ребро от /b: из двух ссылок одна без nofollow. От главной ребра нет (nofollow).
        #expect(Set(g.incoming(try node(3)).map { g.pages[Int($0)] }) == [2])
        // Ссылка на редирект /old ведёт к /d.
        #expect(Set(g.incoming(try node(4)).map { g.pages[Int($0)] }) == [1, 2])
        #expect(g.node(forURL: 5) == (try node(4)))
        let viaRedirect = try #require((Int(g.inStart[try node(4)])..<Int(g.inStart[try node(4) + 1])).first { g.pages[Int(g.from[$0])] == 1 })
        #expect(g.hops[viaRedirect] == 1)
        #expect(abs(g.factor(viaRedirect) - 0.9) < 1e-12)
        // Со страницы с meta robots nofollow рёбер нет.
        #expect(!g.incoming(try node(0)).map { g.pages[Int($0)] }.contains(7))
        #expect(g.from.count == 10)

        let leaks = pr.leaks
        #expect(abs(leaks.external - 0.045509925432) < 1e-6)
        #expect(abs(leaks.nofollow - 0.193906638842) < 1e-6)
        #expect(abs(leaks.notCrawled - 0.039579986255) < 1e-6)
        #expect(abs(leaks.deadEnds - 0.237962251028) < 1e-6)
        #expect(abs(leaks.redirects - 0.003957998626) < 1e-6)
    }

    @Test func redirectChainAndDuplicate() throws {
        typealias T = SFChecksTests
        func redirect(_ id: Int32, to: Int32) -> PageRecord {
            var p = PageRecord(id: id, url: "https://site.test/r\(id)", state: .fetched)
            p.statusCode = 301
            p.redirectTo = to
            p.redirectURL = "https://site.test/x\(to)"
            return p
        }
        let pages = [T.page(0, "https://site.test/"), T.page(1, "https://site.test/a"), T.page(2, "https://site.test/b"),
                     redirect(3, to: 1), redirect(4, to: 5), redirect(5, to: 2)]
        // На /a – прямая ссылка и через редирект /r3: одно ребро, прямое. На /b – цепочка /r4 → /r5 → /b.
        let d = T.crawl(pages, links: [Self.link(0, 1), Self.link(0, 3), Self.link(0, 4), Self.link(1, 0), Self.link(2, 0)])
        let g = try #require(CrawlAnalyzer.analyze(d).pageRank?.graph)
        func edge(_ s: Int32, _ t: Int32) -> Int? {
            g.node(ofPage: t).flatMap { n in (Int(g.inStart[n])..<Int(g.inStart[n + 1])).first { g.pages[Int(g.from[$0])] == s } }
        }
        let direct = try #require(edge(0, 1)), chain = try #require(edge(0, 2))
        #expect(g.outDegree[try #require(g.node(ofPage: 0))] == 2)
        #expect(g.hops[direct] == 0)
        #expect(g.hops[chain] == 2)
        #expect(abs(g.factor(chain) - 0.81) < 1e-12)
    }

    @Test func equalPagesShareRank() {
        typealias T = SFChecksTests
        let pages = [T.page(0, "https://site.test/"), T.page(1, "https://site.test/a"), T.page(2, "https://site.test/b")]
        let d = T.crawl(pages, links: [Self.link(0, 1), Self.link(0, 2), Self.link(1, 0), Self.link(2, 0)])
        let a = CrawlAnalyzer.analyze(d)
        #expect(a.metrics[0]?.weightRank == 1)
        #expect(a.metrics[1]?.weightRank == 2)
        #expect(a.metrics[2]?.weightRank == 2)
    }

    @Test func weightReportForList() throws {
        var d = Self.graphCrawl()
        // Редирект /old – по http: ссылка 1 → /old доходит до /d через редирект и считается ссылкой на http.
        d.urls[5] = "http://site.test/old"
        d.pages[try #require(d.pageIndex[5])].url = "http://site.test/old"
        d.links[13].anchor = ""                // 2 → /d картинкой без alt
        d.links[13].zone = .content
        d.links[7].anchor = "Подробнее →"      // 1 → /old
        let a = CrawlAnalyzer.analyze(d)
        let list = WeightReport.readList("# мои страницы\nhttps://site.test/d\n\nhttp://site.test/old\nhttps://site.test/nope\nhttps://site.test/u6\n")
        #expect(list.count == 4)
        let rows = WeightReport.build(list, data: d, analysis: a)

        let r = rows[0]
        #expect(r.url == URLNormalizer.display("https://site.test/d"))
        #expect(abs((r.weight ?? 0) - 1.049406385220) < 1e-6)
        #expect(r.rank == 3)
        #expect(r.note == "из 7 страниц с весом")
        #expect(r.inlinks == 1 && r.uniqueInlinks == 1)
        #expect(r.contentDonors == 1)
        #expect(r.viaRedirect == 1)
        #expect(r.toHTTP == 1)
        #expect(r.emptyAnchors == 1)
        #expect(r.nonDescriptiveAnchors == 1)
        #expect(r.anchors == "(пусто) ×1 | «Подробнее →» ×1")
        // Вклад: 0,85 × вес донора / число его уникальных целей; у /a ещё × 0,9 за редирект /old.
        #expect(r.topDonors.map(\.url) == ["https://site.test/b", "https://site.test/a"].map { URLNormalizer.display($0) })
        #expect(r.topDonors.map { PageRow.formatWeight($0.weight) } == ["0.245", "0.212"])

        #expect(rows[1].note.hasPrefix("редирект на"))
        #expect(rows[1].weight == nil && rows[1].status == "301")
        #expect(rows[2].note == "нет в обходе" && rows[2].url.isEmpty)
        #expect(rows[3].note == "не загружалась")
        // Без схемы – схема сайта; параметры utm отбрасываются, как при обходе.
        let bare = WeightReport.build(["site.test/d?utm_source=x"], data: d, analysis: a)
        #expect(bare[0].rank == 3)

        let phrases = AnchorText.phrases(AnchorText.nonDescriptive)
        #expect(phrases.contains(AnchorText.normalized("  Читать  ДАЛЕЕ…")))
        #expect(phrases.contains(AnchorText.normalized("Ещё")))
        #expect(!phrases.contains(AnchorText.normalized("Доставка по Москве")))
        // Отчёт берёт список из настроек обхода, как и проверка анкоров.
        d.config.thresholds.nonDescriptiveAnchors = []
        #expect(WeightReport.build(["https://site.test/d"], data: d, analysis: a)[0].nonDescriptiveAnchors == 0)
        #expect(CrawlAnalyzer.isInsecureLink(target: "http://site.test/x", site: "https://site.test/"))
        #expect(!CrawlAnalyzer.isInsecureLink(target: "http://site.test/x", site: "http://site.test/"))
    }

    @Test func graphSnapshot() throws {
        #expect(GraphLayout.section(of: "https://site.test/") == "/")
        #expect(GraphLayout.section(of: "https://site.test/about") == "/")
        #expect(GraphLayout.section(of: "https://site.test/about/") == "/about/")
        #expect(GraphLayout.section(of: "https://site.test/catalog/phones?x=1") == "/catalog/")
        #expect(GraphLayout.section(of: "https://site.test/%D0%BA%D0%B0%D1%82%D0%B0%D0%BB%D0%BE%D0%B3/x") == "/каталог/")

        var d = Self.graphCrawl()
        d.sitemapIds = [3, 9]
        // /orphan – в sitemap, входящих нет: на холст не идёт, только в подсказки.
        d.urls[9] = "https://site.test/orphan"
        d.pageIndex[9] = d.pages.count
        d.pages.append(SFChecksTests.page(9, "https://site.test/orphan"))
        let a = CrawlAnalyzer.analyze(d)
        let s = try #require(GraphLayout.snapshot(d, a, limit: 4, iterations: 50))
        #expect(s.total == 8)
        #expect(s.nodes.map(\.pageId) == [0, 1, 4, 7])
        #expect(try #require(GraphLayout.snapshot(d, a, limit: 10, iterations: 1)).nodes.allSatisfy { $0.pageId != 9 })
        // Рёбра без направления между показанными: 0–1 (в обе стороны – одно), 1–4, 0–4, 4–7.
        let pairs = Set(s.edges.map { [s.nodes[Int($0.a)].pageId, s.nodes[Int($0.b)].pageId] })
        #expect(pairs == [[0, 1], [1, 4], [0, 4], [4, 7]])
        #expect(s.nodes.allSatisfy { abs($0.x) <= s.halfWidth && abs($0.y) <= 1 })
        // Раскладка одна и та же при каждом расчёте.
        let again = try #require(GraphLayout.snapshot(d, a, limit: 4, iterations: 50))
        #expect(zip(s.nodes, again.nodes).allSatisfy { $0.x == $1.x && $0.y == $1.y })
        #expect(GraphLayout.snapshot(Self.graphCrawl(mode: .list), CrawlAnalyzer.analyze(Self.graphCrawl(mode: .list)), limit: 10) == nil)
    }

    @Test func listModeHasNoWeight() {
        let a = CrawlAnalyzer.analyze(Self.graphCrawl(mode: .list))
        #expect(a.pageRank == nil)
        #expect(a.metrics.values.allSatisfy { $0.weight == nil })
    }
}
