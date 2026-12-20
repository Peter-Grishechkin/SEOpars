import Foundation
import Testing
@testable import SEOparsCore

/// Граф перелинковки после P-706: направление связей, размеры узлов, свёрнутые разделы, шкала веса,
/// тип структуры и подсказки. Сайты синтетические: у `/gen/` фикстуры один раздел и одна схема.
@Suite struct GraphInsightTests {
    typealias T = SFChecksTests

    /// Сайт по путям: `links` – пары номеров страниц, `menu` – куда ведёт меню с каждой страницы.
    static func site(_ paths: [String], links: [(Int, Int)], menu: [Int] = [], menuZone: LinkZone = .nav, zone: LinkZone = .content,
                     _ edit: (inout CrawlData) -> Void = { _ in }) -> (CrawlData, CrawlAnalysis) {
        let pages = paths.enumerated().map { T.page(Int32($0), "https://site.test\($1)") }
        var all = links.map { PageRankTests.link(Int32($0.0), Int32($0.1), zone: zone) }
        for i in paths.indices { for m in menu where m != i { all.append(PageRankTests.link(Int32(i), Int32(m), zone: menuZone)) } }
        var d = T.crawl(pages, links: all)
        edit(&d)
        return (d, CrawlAnalyzer.analyze(d))
    }

    /// Четыре раздела по 15 страниц: первая в разделе – его главная. Меню – на главные разделов.
    static let sectionNames = ["a", "b", "c", "d"]
    static let sectionPaths = ["/"] + sectionNames.flatMap { s in (0..<15).map { $0 == 0 ? "/\(s)/" : "/\(s)/p\($0)" } }
    static let heads = [1, 16, 31, 46]

    /// Каждая страница ссылается на пять соседей по разделу, раздел – на свои страницы.
    static var silo: [(Int, Int)] {
        heads.flatMap { h in (0..<15).flatMap { i in (1...5).map { (h + i, h + (i + $0) % 15) } } + (1..<15).map { (h, h + $0) } }
    }

    static func detect(_ s: (CrawlData, CrawlAnalysis)) throws -> SiteStructure { try #require(SiteStructure.detect(s.0, s.1)) }

    // MARK: Тип структуры

    @Test func treeIsTree() throws {
        // Троичное дерево в 121 страницу с крошками: потомок ссылается на родителя.
        let n = 121
        let down = (0..<n).flatMap { i in (1...3).map { (i, 3 * i + $0) } }.filter { $0.1 < n }
        let s = try Self.detect(Self.site((0..<n).map { $0 == 0 ? "/" : "/c/\($0)" }, links: down + down.map { ($0.1, $0.0) }))
        #expect(s.kind == .tree && s.second == nil, "\(s.scores)")
        #expect(s.vertical == 1)
        #expect(s.key.first?.note == "потомков: 3")
        #expect(s.oddCount == 0)
        // Уровни 0–4: на последнем 81 страница из 121 – глубже трёх кликов.
        #expect(s.depth == .deep)
    }

    @Test func silosAreSilos() throws {
        let s = try Self.detect(Self.site(Self.sectionPaths, links: Self.silo + [(5, 20)], menu: Self.heads))
        #expect(s.kind == .silo && s.second == nil, "\(s.scores)")
        #expect(s.withinSections > 0.95)
        #expect(Set(s.key.map(\.pageId)) == Set(Self.heads.map(Int32.init)))
        #expect(Set(s.odd.map(\.pageId)) == [5, 20])
        #expect(s.depth == .flat)
    }

    /// То же меню без тега nav: ссылки на главные разделов – больше чем с половины страниц, значит, сквозные.
    @Test func unmarkedMenuIsIgnored() throws {
        let marked = try Self.detect(Self.site(Self.sectionPaths, links: Self.silo, menu: Self.heads))
        let bare = try Self.detect(Self.site(Self.sectionPaths, links: Self.silo, menu: Self.heads, menuZone: .other))
        #expect(bare.kind == .silo && bare.linksPerPage == marked.linksPerPage)
    }

    @Test func hubIsHub() throws {
        // Главная → хаб, 40 спиц: хаб ссылается на каждую, каждая – на хаб. Две спицы на хаб не ссылаются.
        let spokes = 2...41
        let links = [(0, 1)] + spokes.map { (1, $0) } + spokes.filter { $0 < 40 }.map { ($0, 1) }
        let s = try Self.detect(Self.site(["/", "/guide/"] + spokes.map { "/guide/\($0)" }, links: links))
        #expect(s.kind == .hub && s.second == nil, "\(s.scores)")
        #expect(s.key.map(\.pageId) == [1])
        #expect(s.key.first?.note == "спиц: 38")
        #expect(Set(s.odd.map(\.pageId)) == [40, 41])
    }

    @Test func meshIsMesh() throws {
        // Шесть ссылок с каждой страницы вразброс по всем разделам.
        let n = Self.sectionPaths.count
        let links = (0..<n).flatMap { i in [7, 16, 23, 31, 38, 52].map { (i, (i + $0) % n) } }
        let s = try Self.detect(Self.site(Self.sectionPaths, links: links))
        #expect(s.kind == .mesh && s.second == nil, "\(s.scores)")
    }

    @Test func chainIsLinear() throws {
        let n = 40
        let next = (0..<(n - 1)).map { ($0, $0 + 1) }
        let s = try Self.detect(Self.site((0..<n).map { $0 == 0 ? "/" : "/step/\($0)" }, links: next + next.map { ($0.1, $0.0) }))
        #expect(s.kind == .linear && s.second == nil, "\(s.scores)")
        #expect(s.odd.first?.pageId == Int32(n - 1))
    }

    @Test func typeIsNotGuessedWithoutLinks() throws {
        let menuOnly = try Self.detect(Self.site(Self.sectionPaths, links: [], menu: Self.heads))
        #expect(menuOnly.kind == nil && menuOnly.reason.contains("меню") && menuOnly.title == "Тип не определить")
        let small = try Self.detect(Self.site(["/", "/a", "/b"], links: [(0, 1), (0, 2)]))
        #expect(small.kind == nil && !small.reason.isEmpty)
        let list = PageRankTests.graphCrawl(mode: .list)
        #expect(SiteStructure.detect(list, CrawlAnalyzer.analyze(list)) == nil)
    }

    // MARK: Подсказки

    @Test func adviceFindsStarvedAndOrphans() throws {
        // Страница 60 раздела d: одна входящая с p13; сирота – в sitemap без ссылок.
        let links = Self.silo.filter { $0.1 != 60 } + [(59, 60)]
        let (d, a) = Self.site(Self.sectionPaths + ["/d/orphan"], links: links, menu: Self.heads) { $0.sitemapIds = [1, 61] }
        let advice = LinkAdvice.build(d, a)
        let weak = try #require(advice.first { $0.id == "weak" })
        #expect(weak.group == .starved && weak.total == 1)
        #expect(weak.pages.map(\.pageId) == [60])
        // Донор – страница того же раздела, которая на 60 ещё не ссылается.
        #expect(weak.pages[0].note.contains("входящих: 1") && weak.pages[0].note.contains("поставить ссылку с /d/"))
        #expect(!weak.pages[0].note.contains("/d/p13"))
        #expect(advice.first { $0.id == "orphans" }?.pages.map(\.pageId) == [61])
    }

    @Test func adviceFindsWastedWeight() throws {
        let d = PageRankTests.graphCrawl(), a = CrawlAnalyzer.analyze(d)
        let advice = LinkAdvice.build(d, a)
        let leaks = try #require(a.pageRank).leaks
        let nofollow = try #require(advice.first { $0.id == "nofollow" })
        #expect(nofollow.title.contains(String(format: "%.1f\u{00A0}%%", leaks.nofollow * 100)))
        #expect(Set(nofollow.pages.map(\.pageId)) == [0, 7])
        #expect(advice.first { $0.id == "broken" }?.pages.map(\.pageId) == [8])
        #expect(advice.first { $0.id == "notCrawled" }?.pages.map(\.pageId) == [1])
        // Потеря на редиректах 0,4 % – меньше порога.
        #expect(!advice.contains { $0.id == "redirects" })
    }

    @Test func adviceFindsExcessAndWeakSections() throws {
        // Корзина в меню; раздел b не ссылается на свою главную; все разделы оторваны друг от друга.
        var links = Self.silo.filter { !($0.1 == 16 && $0.0 > 16) }
        links += (1..<15).map { (16, 16 + $0) }
        // Сортировка раздела /a/ – не его главная: на неё почти никто не ссылается, и это не проблема.
        let paths = Self.sectionPaths + ["/cart/", "/a/?sort=price"]
        links.append((1, 62))
        let advice = { (s: (CrawlData, CrawlAnalysis)) in LinkAdvice.build(s.0, s.1) }(Self.site(paths, links: links, menu: [1, 31, 46, 61]))
        let excess = try #require(advice.first { $0.group == .excess })
        #expect(excess.pages.map(\.pageId) == [61] && excess.pages[0].note.contains("служебная"))
        #expect(advice.first { $0.id == "head /b/" }?.total == 14)
        #expect(!advice.contains { $0.id == "head /a/" })
        #expect(advice.filter { $0.id.hasPrefix("isolated") }.count == 4)
        // Связать разделы – подсказка уходит.
        let linked = Self.site(paths, links: links + (2..<15).map { ($0, $0 + 30) }, menu: [1, 31, 46, 61])
        #expect(!LinkAdvice.build(linked.0, linked.1).contains { $0.id == "isolated /a/" || $0.id == "isolated /c/" })
        #expect(LinkAdvice.isService("https://site.test/personal/cart/") && LinkAdvice.isService("https://site.test/politika-konfidentsialnosti"))
        #expect(!LinkAdvice.isService("https://site.test/catalog/cartridges/"))
    }

    // MARK: Граф

    @Test func edgesKnowDirection() throws {
        let d = PageRankTests.graphCrawl(), a = CrawlAnalyzer.analyze(d)
        let s = try #require(GraphLayout.snapshot(d, a, limit: 10, iterations: 20))
        func edge(_ x: Int32, _ y: Int32) throws -> (there: Bool, back: Bool) {
            let e = try #require(s.edges.first { Set([s.nodes[Int($0.a)].pageId, s.nodes[Int($0.b)].pageId]) == [x, y] })
            return s.nodes[Int(e.a)].pageId == x ? (e.forward, e.backward) : (e.backward, e.forward)
        }
        #expect(try edge(0, 1) == (true, true))
        #expect(try edge(0, 2) == (true, false))
        #expect(try edge(2, 1) == (true, false))
        #expect(try edge(4, 7) == (true, false))
        let one = try #require(s.nodes.firstIndex { $0.pageId == 1 })
        // У /a: взаимная с главной, входящая с /b, исходящие на /d (через редирект) и /404.
        #expect(s.linkCounts(of: one) == (incoming: 1, outgoing: 2, mutual: 1))
    }

    @Test func nodeSizeFollowsWeight() {
        let z = NodeSizes([60, 5, 2, 1, 1, 0.5, 0.3, 0.3])
        let r = [60, 5, 1, 0.3].map(z.radius)
        // Разница видна на каждом шаге, а не только у главной.
        #expect(zip(r, r.dropFirst()).allSatisfy { $0 > $1 * 1.3 }, "\(r)")
        #expect(abs(r[0] - z.maxRadius) < 1e-9 && r[3] == NodeSizes.minRadius)
        // Почти равные страницы – почти равные узлы.
        let even = NodeSizes([1.1, 1, 1, 1, 0.95])
        #expect(even.radius(1.1) - even.radius(0.95) < 2)
        // Много крупных узлов: радиус меньше, чтобы они поместились.
        #expect(NodeSizes(Array(repeating: 12, count: 80) + Array(repeating: 0.2, count: 220)).maxRadius < 20)
        #expect(NodeSizes([]).radius(1) >= NodeSizes.minRadius)
    }

    @Test func nodesDoNotCoverEachOther() {
        let pos = GraphLayout.separated(Array(repeating: (0, 0), count: 30), radii: Array(repeating: 12, count: 30))
        for i in pos.indices {
            for j in pos.indices where j > i {
                #expect(hypot(pos[i].0 - pos[j].0, pos[i].1 - pos[j].1) * GraphLayout.referenceScale > 22)
            }
        }
        #expect(GraphLayout.separated([], radii: []).isEmpty && GraphLayout.fitted([]).isEmpty)
        // Одна улетевшая страница не сжимает остальной граф.
        let fit = GraphLayout.fitted((0..<20).map { (cos(Double($0)) * 0.2, sin(Double($0)) * 0.2) } + [(0.95, 0)])
        #expect(fit.allSatisfy { abs($0.0) <= 1 && abs($0.1) <= 1 })
        #expect(hypot(fit[0].0, fit[0].1) > 0.6)
    }

    @Test func collapsedSectionIsOneNode() throws {
        let (d, a) = Self.site(Self.sectionPaths, links: Self.silo + [(5, 20), (21, 6)])
        let s = try #require(GraphLayout.snapshot(d, a, limit: 100, iterations: 20))
        let section = try #require(s.sections.firstIndex(of: "/b/"))
        let g = s.arranged(collapsed: ["/b/"], moved: [5: SIMD2(0.5, -0.25)])
        #expect(g.layoutId == s.layoutId && g.id != s.id)
        #expect(g.nodes.count == s.nodes.count - 14)
        let group = try #require(g.nodes.firstIndex { $0.isGroup })
        #expect(g.nodes[group].members == 15 && g.nodes[group].url == "/b/" && g.nodes[group].pageId == GraphSnapshot.groupId(section))
        #expect(abs(g.nodes.map(\.weight).reduce(0, +) - s.nodes.map(\.weight).reduce(0, +)) < 1e-9)
        #expect(zip(g.nodes, g.nodes.dropFirst()).allSatisfy { $0.weight >= $1.weight })
        #expect(g.edges.allSatisfy { $0.a < $0.b })
        // 5 → 20 и 6 ← 21: у группы одна исходящая и одна входящая.
        func edge(_ id: Int32) throws -> (GraphSnapshot.Edge, Bool) {
            let i = try #require(g.nodes.firstIndex { $0.pageId == id })
            let e = try #require(g.edges.first { Set([Int($0.a), Int($0.b)]) == [i, group] })
            return (e, Int(e.a) == i ? e.forward : e.backward)
        }
        #expect(try edge(5).1 && !(edge(5).0.forward && edge(5).0.backward))
        #expect(try !edge(6).1)
        let moved = try #require(g.nodes.first { $0.pageId == 5 })
        #expect(moved.x == 0.5 && moved.y == -0.25)
        // Группа раздвинула соседей, а сдвинутая руками страница стоит, где поставили (проверено выше).
        let at = g.nodes[group]
        for n in g.nodes where !n.isGroup && n.pageId != 5 {
            #expect(hypot(n.x - at.x, n.y - at.y) * GraphLayout.referenceScale > n.radius + at.radius)
        }
        // Всё свёрнуто: узлов – по числу разделов, счётчик связей не теряется. Раздел «/» из одной страницы – она сама.
        let all = s.arranged(collapsed: Set(s.sections), moved: [GraphSnapshot.groupId(section): SIMD2(1, 1)])
        #expect(all.nodes.count == s.sections.count && all.nodes.filter { !$0.isGroup }.map(\.pageId) == [0])
        #expect(all.nodes.first { $0.url == "/b/" }.map { $0.x == 1 && $0.y == 1 } == true)
        let crossing = s.edges.filter { s.nodes[Int($0.a)].section != s.nodes[Int($0.b)].section }.count
        #expect(all.edges.reduce(0) { $0 + Int($1.count) } == crossing)
    }

    // MARK: Шкала веса

    @Test func weightScales() throws {
        #expect(WeightScale.average.format(7.5254, pages: 5000) == "7.525")
        // Сумма 1: средняя страница из 5 000 – 0,0002, и видна тысячная её доля.
        #expect(WeightScale.sum.format(1, pages: 5000) == "0.0002000")
        #expect(WeightScale.sum.format(0.001, pages: 5000) == "0.0000002")
        #expect(WeightScale.sum.format(1, pages: 1) == "1.000")
        #expect([123.4, 46.2, 1.26, 0.153].map { WeightScale.average.short($0, pages: 5000) } == ["123", "46", "1.3", "0.15"])
        #expect(WeightScale.sum.short(1.05, pages: 5000) == "0.00021" && WeightScale.sum.short(0, pages: 5000) == "0")
        let d = PageRankTests.graphCrawl(), a = CrawlAnalyzer.analyze(d)
        let columns = CSVColumns.pages(scale: .sum, graphPages: 7)
        let column = try #require(columns.first { $0.title == "Вес (сумма 1)" })
        let sum = PageRow.build(d, a).compactMap { Double(column.value($0, .comma)) }.reduce(0, +)
        #expect(abs(sum - 1) < 1e-3)
        #expect(columns.count == CSVColumns.pages.count)
        let lines = try CSVDecimalTests.lines { try WeightReport.write(list: ["https://site.test/d"], data: d, analysis: a, scale: .sum, to: $0) }
        // 1,0494 / 7 = 0,1499.
        #expect(lines[0].contains("Вес (сумма 1)") && lines[1].contains(";0,1499;3;"))
    }
}
