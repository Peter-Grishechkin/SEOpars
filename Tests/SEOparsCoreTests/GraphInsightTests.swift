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

    static func detect(_ s: (CrawlData, CrawlAnalysis)) throws -> SiteStructure { try #require(LinkInsight(s.0, s.1)).structure }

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
        #expect(s.title == "Тип: Дерево" && s.facts.first == "Глубина: Глубокая · 11\u{00A0}% страниц в 2 кликах от главной")
        #expect(s.facts.contains("Ссылок вне меню: 2,0 на страницу"))
        var mixed = s
        mixed.second = .mesh
        #expect(mixed.title == "Тип: Дерево + сетка")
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
        #expect(menuOnly.kind == nil && menuOnly.reason.contains("меню") && menuOnly.title == "Тип: Не определён")
        let small = try Self.detect(Self.site(["/", "/a", "/b"], links: [(0, 1), (0, 2)]))
        #expect(small.kind == nil && !small.reason.isEmpty)
        let list = PageRankTests.graphCrawl(mode: .list)
        #expect(LinkInsight(list, CrawlAnalyzer.analyze(list)) == nil)
    }

    // MARK: Подсказки

    @Test func adviceFindsStarvedAndOrphans() throws {
        // Страница 60 раздела d: одна входящая с p13; сирота – в sitemap без ссылок.
        let links = Self.silo.filter { $0.1 != 60 } + [(59, 60)]
        let (d, a) = Self.site(Self.sectionPaths + ["/d/orphan"], links: links, menu: Self.heads) { $0.sitemapIds = [1, 61] }
        let advice = try #require(LinkInsight(d, a)).advice
        let weak = try #require(advice.first { $0.id == "weak" })
        #expect(weak.group == .starved && weak.total == 1)
        #expect(weak.pages.map(\.pageId) == [60])
        // Донор – страница того же раздела, которая на 60 ещё не ссылается.
        #expect(weak.pages[0].note.contains("входящих: 1") && weak.pages[0].note.contains("добавьте ссылку с /d/"))
        #expect(!weak.pages[0].note.contains("/d/p13"))
        #expect(advice.first { $0.id == "orphans" }?.pages.map(\.pageId) == [61])
    }

    @Test func adviceFindsWastedWeight() throws {
        let d = PageRankTests.graphCrawl(), a = CrawlAnalyzer.analyze(d)
        let advice = try #require(LinkInsight(d, a)).advice
        let leaks = try #require(a.pageRank).leaks
        let nofollow = try #require(advice.first { $0.id == "nofollow" })
        #expect(nofollow.value == String(format: "%.1f\u{00A0}%% веса", leaks.nofollow * 100).replacingOccurrences(of: ".", with: ","))
        // Потери – первыми и от большей к меньшей.
        let wasted = advice.prefix { $0.group == .wasted }
        #expect(wasted.count > 1 && wasted.count == advice.filter { $0.group == .wasted }.count)
        #expect(zip(wasted, wasted.dropFirst()).allSatisfy { $0.share >= $1.share })
        #expect(Set(nofollow.pages.map(\.pageId)) == [0, 7])
        #expect(advice.first { $0.id == "broken" }?.pages.map(\.pageId) == [8])
        #expect(advice.first { $0.id == "notCrawled" }?.pages.map(\.pageId) == [1])
        // Потеря на редиректах 0,4 % – меньше порога.
        #expect(!advice.contains { $0.id == "redirects" })
    }

    /// У страницы без ссылок названа причина. Закрытая в robots.txt – закрытая и тогда, когда обход её загрузил («Игнорировать, но предупреждать»).
    @Test func deadEndSaysWhy() throws {
        let kinds = ["closed", "unloaded", "open", "file"], first = Self.sectionPaths.count
        let paths = Self.sectionPaths + kinds.flatMap { k in (1...3).map { "/x/\(k)\($0)" } }
        // На каждую ссылаются четыре обычные страницы разделов. Главная – на раздел, иначе без ссылок была бы и она.
        let links = Self.silo + [(0, 1)] + (first..<paths.count).flatMap { i in (0..<4).map { (heads: Self.heads[$0] + 1 + (i - first), to: i) }.map { ($0.heads, $0.to) } }
        let (d, a) = Self.site(paths, links: links) { d in
            for i in first..<paths.count {
                switch kinds[(i - first) / 3] {
                case "closed": d.pages[i].robotsRule = "Disallow: /x/closed (User-agent: *)"
                case "unloaded": (d.pages[i].state, d.pages[i].statusCode, d.pages[i].html) = (.blockedByRobots, 0, nil)
                case "file": (d.pages[i].contentType, d.pages[i].html) = ("application/pdf", nil)
                default: break
                }
            }
        }
        let ends = try #require(LinkInsight(d, a)?.advice.first { $0.id == "deadEnds" })
        let notes = Dictionary(uniqueKeysWithValues: ends.pages.map { (Int($0.pageId), $0.note) })
        #expect(notes == Dictionary(uniqueKeysWithValues: (first..<paths.count).map { i in
            (i, ["закрыта в robots.txt", "закрыта в robots.txt", "нет ссылок", "не HTML"][(i - first) / 3])
        }))
    }

    @Test func adviceFindsExcessAndWeakSections() throws {
        // Корзина в меню; раздел b не ссылается на свою главную; все разделы оторваны друг от друга.
        var links = Self.silo.filter { !($0.1 == 16 && $0.0 > 16) }
        links += (1..<15).map { (16, 16 + $0) }
        // Сортировка раздела /a/ – не его главная: на неё почти никто не ссылается, и это не проблема.
        let paths = Self.sectionPaths + ["/cart/", "/a/?sort=price"]
        links.append((1, 62))
        let site = Self.site(paths, links: links, menu: [1, 31, 46, 61]), advice = try #require(LinkInsight(site.0, site.1)).advice
        let excess = try #require(advice.first { $0.group == .excess })
        #expect(excess.pages.map(\.pageId) == [61] && excess.pages[0].note.contains("служебная"))
        // Корзина без исходящих ссылок: в «Страницы без ссылок» второй раз не попадает.
        #expect(!advice.contains { $0.id == "deadEnds" && $0.pages.contains { $0.pageId == 61 } })
        #expect(advice.first { $0.id == "head /b/" }?.total == 14)
        #expect(!advice.contains { $0.id == "head /a/" })
        #expect(advice.filter { $0.id.hasPrefix("isolated") }.count == 4)
        // Связать разделы – подсказка уходит.
        let linked = Self.site(paths, links: links + (2..<15).map { ($0, $0 + 30) }, menu: [1, 31, 46, 61])
        #expect(try !#require(LinkInsight(linked.0, linked.1)).advice.contains { $0.id == "isolated /a/" || $0.id == "isolated /c/" })
        // Ссылки на главную сайта и с неё разделы не связывают.
        let home = Self.site(paths, links: links + (1..<61).flatMap { [($0, 0), (0, $0)] }, menu: [1, 31, 46, 61])
        #expect(try #require(LinkInsight(home.0, home.1)).advice.count { $0.id.hasPrefix("isolated") } == 4)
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
        #expect(abs(r[0] - NodeSizes.maxRadius) < 1e-9 && r[3] == NodeSizes.minRadius)
        // Почти равные страницы – почти равные узлы.
        let even = NodeSizes([1.1, 1, 1, 1, 0.95])
        #expect(even.radius(1.1) - even.radius(0.95) < 2)
        #expect(NodeSizes([]).radius(1) >= NodeSizes.minRadius)
        // Меню на 200 страниц: крупных узлов много, но крупный по-прежнему в разы больше среднего, а средний – мелкого.
        var menu = NodeSizes(Array(repeating: 16.6, count: 200) + Array(repeating: 2.3, count: 30) + Array(repeating: 0.4, count: 70))
        for scale in [1, 0.5] {
            menu.scale = scale
            #expect(menu.radius(16.6) > 1.7 * menu.radius(2.3) && menu.radius(2.3) > 3 * menu.radius(0.4))
        }
    }

    /// Страницы раздела стоят вместе, острова не налезают друг на друга, подразделы – внутри раздела.
    @Test func sectionsAreIslands() throws {
        // Раздел /a/ с подразделами /a/x/ и /a/y/; меню связывает всех со всеми, а одиночные /cart/ и /about/ – «прочие».
        let paths = Self.sectionPaths + ["/a/x/", "/a/y/"] + (0..<6).map { "/a/x/\($0)" } + (0..<4).map { "/a/y/\($0)" } + ["/cart/", "/about/"]
        let (d, a) = Self.site(paths, links: Self.silo, menu: Self.heads + [61, 62, 73, 74])
        let s = try #require(GraphLayout.snapshot(d, a, limit: 200, iterations: 60))
        #expect(Set(s.sections) == ["/a/", "/b/", "/c/", "/d/"] && s.sectionPages[-1] == 3)
        let big = s.clusters.filter { !$0.isSub }, subs = s.clusters.filter(\.isSub)
        #expect(big.count == 5 && Dictionary(uniqueKeysWithValues: subs.map { ($0.name, $0.pages) }) == ["/a/x/": 7, "/a/y/": 5])
        let unit = GraphLayout.referenceScale
        for (i, c) in big.enumerated() {
            #expect(abs(c.x) + c.radius <= s.halfWidth + 1e-9 && abs(c.y) + c.radius <= 1 + 1e-9)
            for other in big[(i + 1)...] { #expect(hypot(c.x - other.x, c.y - other.y) >= c.radius + other.radius) }
            for n in s.nodes where n.section == c.section { #expect(hypot(n.x - c.x, n.y - c.y) + n.radius / unit <= c.radius + 1e-9, "\(n.url)") }
        }
        for c in subs {
            let home = try #require(big.first { $0.section == c.section })
            #expect(hypot(c.x - home.x, c.y - home.y) + c.radius <= home.radius + 1e-9)
            for n in s.nodes { #expect((hypot(n.x - c.x, n.y - c.y) <= c.radius) == n.url.contains(c.name), "\(n.url)") }
        }
        // Узлы нигде не закрывают друг друга.
        for i in s.nodes.indices {
            for j in (i + 1)..<s.nodes.count {
                #expect(hypot(s.nodes[i].x - s.nodes[j].x, s.nodes[i].y - s.nodes[j].y) * unit >= (s.nodes[i].radius + s.nodes[j].radius) * 0.95)
            }
        }
        // Раздел свернули, перетащили и развернули – остров на новом месте; одна утащенная страница остров не двигает.
        let b = try #require(s.sections.firstIndex(of: "/b/")), from = try #require(big.first { $0.section == b })
        var moved = Dictionary(uniqueKeysWithValues: s.nodes.filter { $0.section == b }.map { ($0.pageId, SIMD2($0.x + 0.5, $0.y)) })
        let to = try #require(s.arranged(collapsed: [], moved: moved).clusters.first { $0.section == b })
        #expect(abs(to.x - from.x - 0.5) < 1e-9 && abs(to.y - from.y) < 1e-9)
        moved = [moved.keys.first!: SIMD2(2, 2)]
        #expect(s.arranged(collapsed: [], moved: moved).clusters.first { $0.section == b }?.x == from.x)
        #expect(s.arranged(collapsed: ["/b/"], moved: [:]).clusters.allSatisfy { $0.section != b })
    }

    /// Больше страниц на графе – больше групп и глубже уровни: группы строятся по показанным страницам.
    @Test func groupingFollowsPageCount() throws {
        // /shop/ → 3 категории → по 4 папки → по 40 страниц; страницы всех папок вперемешку, чтобы попасть в любой топ.
        var paths = ["/"]
        for i in 0..<40 { for c in 0..<3 { for f in 0..<4 { paths.append("/shop/c\(c)/f\(f)/\(i)") } } }
        for i in 0..<30 { paths.append("/blog/\(i)") }
        let (d, a) = Self.site(paths, links: (1..<paths.count).map { (0, $0) })
        func graph(_ limit: Int) throws -> GraphSnapshot { try #require(GraphLayout.snapshot(d, a, limit: limit, iterations: 10)) }
        let few = try graph(61), all = try graph(1000)
        // 60 страниц: в категории по 20 – подразделов хватает. 480: по 160 – видны и папки внутри.
        #expect(few.clusters.map(\.level).max() == 1 && few.clusters.filter { $0.level == 1 }.count == 3)
        #expect(all.clusters.filter { $0.level == 1 }.count == 3 && all.clusters.filter { $0.level == 2 }.count == 12)
        #expect(all.clusters.filter { $0.level == 2 }.allSatisfy { $0.pages == 40 })
        for c in all.clusters where c.level > 0 {
            // Группа – внутри своей старшей, а страницы – внутри самой глубокой своей.
            let home = try #require(all.clusters.first { $0.level == c.level - 1 && c.name.hasPrefix($0.name) })
            #expect(hypot(c.x - home.x, c.y - home.y) + c.radius <= home.radius + 1e-9, "\(c.name)")
            for n in all.nodes { #expect((hypot(n.x - c.x, n.y - c.y) <= c.radius) == n.url.contains(c.name), "\(n.url) – \(c.name)") }
        }
        // Сдвиги руками относятся к одной раскладке: у другого числа страниц отпечаток другой, у повторного расчёта – тот же.
        #expect(try few.signature != all.signature && all.signature == graph(1000).signature)
    }

    /// Всё лежит в одной папке (`/ru/`): она ничего не делит, видны группы внутри неё.
    @Test func singleFolderIsSkipped() throws {
        let paths = (0..<3).flatMap { s in (0..<10).map { "/ru/s/g\(s)/\($0)" } }
        let (d, a) = Self.site(["/"] + paths, links: (1...paths.count).map { (0, $0) })
        let s = try #require(GraphLayout.snapshot(d, a, limit: 100, iterations: 5))
        #expect(s.sections == ["/ru/"])
        #expect(Set(s.clusters.filter { $0.level == 1 }.map(\.name)) == ["/ru/s/g0/", "/ru/s/g1/", "/ru/s/g2/"])
    }

    /// Разделов больше, чем цветов: лишние – в «прочих», но каждый своим островом, а главная – рядом россыпью.
    @Test func extraSectionsKeepTheirIslands() throws {
        let paths = ["/"] + (0..<9).flatMap { s in (0..<(12 - s)).map { $0 == 0 ? "/s\(s)/" : "/s\(s)/\($0)" } }
        let (d, a) = Self.site(paths, links: (1..<paths.count).map { (0, $0) })
        let s = try #require(GraphLayout.snapshot(d, a, limit: 200, iterations: 20))
        #expect(s.sections.count == GraphLayout.maxSections)
        let extra = s.clusters.filter { $0.isSub && $0.section == -1 }
        #expect(extra.count == 2 && extra.allSatisfy { !s.sections.contains($0.name) && $0.name.hasPrefix("/s") })
        #expect(extra.reduce(1) { $0 + $1.pages } == s.sectionPages[-1])
    }

    @Test func circlesArePacked() {
        let r = [5.0, 3, 3, 2, 1, 1, 8, 4], c = GraphLayout.packed(r, aspect: 1.5), disc = GraphLayout.enclosing(c, r)
        for i in r.indices {
            #expect(hypot(c[i].x - disc.center.x, c[i].y - disc.center.y) + r[i] <= disc.radius + 1e-9)
            for j in (i + 1)..<r.count { #expect(hypot(c[i].x - c[j].x, c[i].y - c[j].y) >= r[i] + r[j] - 1e-6) }
        }
        // Плотно: круг вокруг набора не больше чем вдвое просторнее самих кругов.
        #expect(disc.radius * disc.radius < 2.2 * r.reduce(0) { $0 + $1 * $1 })
        #expect(GraphLayout.packed([]).isEmpty && GraphLayout.packed([3]) == [.zero])
        // Два равных круга: середина – между ними.
        let two = GraphLayout.enclosing([SIMD2(-1, 0), SIMD2(1, 0)], [1, 1])
        #expect(abs(two.radius - 2) < 0.05)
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
        // Всё свёрнуто: по узлу на раздел и главная – она одна и не в разделе. Счётчик связей не теряется.
        let all = s.arranged(collapsed: Set(s.sections), moved: [GraphSnapshot.groupId(section): SIMD2(1, 1)])
        #expect(all.nodes.count == s.sections.count + 1 && all.nodes.filter { !$0.isGroup }.map(\.pageId) == [0])
        #expect(all.nodes.first { $0.url == "/b/" }.map { $0.x == 1 && $0.y == 1 } == true)
        let crossing = s.edges.filter { s.nodes[Int($0.a)].section != s.nodes[Int($0.b)].section }.count
        #expect(all.edges.reduce(0) { $0 + Int($1.count) } == crossing)
    }

    /// Раздел свернули, перетащили и развернули: его страницы сдвинулись ровно на столько, на сколько группа, остальные узлы стоят (P-747-51).
    @Test func expandedSectionFollowsItsGroup() throws {
        let (d, a) = Self.site(Self.sectionPaths + ["/cart/", "/about/"], links: Self.silo)
        let s = try #require(GraphLayout.snapshot(d, a, limit: 100, iterations: 20))
        #expect(s.section(named: "/b/") == s.sections.firstIndex(of: "/b/") && s.section(named: GraphSnapshot.otherSections) == -1 && s.section(named: "/нет/") == nil)
        for name in ["/b/", GraphSnapshot.otherSections] {
            let section = try #require(s.section(named: name)), own = s.nodes.filter { $0.section == section }, id = GraphSnapshot.groupId(section)
            #expect(own.count > 1)
            // Одну страницу раздела и одну чужую ещё раньше сдвинули руками.
            let page = own[0].pageId, stranger = try #require(s.nodes.first { $0.section != section }).pageId
            let before = [page: SIMD2(0.3, -0.2), stranger: SIMD2(-0.7, 0.1)]
            let group = try #require(s.arranged(collapsed: [name], moved: before).nodes.first { $0.isGroup })
            #expect(group.pageId == id)

            let to = SIMD2(1.1, 0.6), after = s.expanding(name, moved: before.merging([id: to]) { $1 })
            #expect(Set(after.keys) == Set(own.map(\.pageId) + [stranger]) && after[stranger] == before[stranger])
            for n in own {
                let was = before[n.pageId] ?? SIMD2(n.x, n.y), now = try #require(after[n.pageId])
                #expect(abs(now.x - was.x - (to.x - group.x)) < 1e-9 && abs(now.y - was.y - (to.y - group.y)) < 1e-9, "\(name) \(n.url)")
            }
            // Группу не двигали – места прежние.
            #expect(s.expanding(name, moved: before) == before)
        }
        #expect(s.expanding("/нет/", moved: [1: .zero]) == [1: .zero])
    }

    // MARK: Большой граф

    static func randomEdges(_ n: Int, _ count: Int) -> [GraphSnapshot.Edge] {
        var seed: UInt64 = 42
        func next(_ limit: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) % limit }
        var pairs: Set<Int> = []
        for _ in 0..<count {
            let a = next(n), b = next(n)
            if a != b { pairs.insert(min(a, b) * n + max(a, b)) }
        }
        return pairs.sorted().map { GraphSnapshot.Edge(a: Int32($0 / n), b: Int32($0 % n)) }
    }

    /// Графические ядра считают те же силы, что процессор: на маленьком графе, где считает процессор, ответы совпадают.
    @Test func gpuLayoutMatchesCPU() throws {
        let n = 120, edges = Self.randomEdges(n, 400), steps = 5, start = GraphLayout.spiral(n)
        let attraction = min(1, 6 / max(1, 2 * Double(edges.count) / Double(n)))
        guard let fast = GPULayout.run(x: start.x, y: start.y, edges: edges, k: (4.0 / Double(n)).squareRoot(), attraction: attraction, gravity: 2.5,
                                       temperature: { 0.1 * (1 - Double($0) / Double(steps)) + 0.002 }, iterations: steps) else { return }
        let cpu = GraphLayout.layout(count: n, edges: edges, iterations: steps)
        let cx = fast.x.reduce(0, +) / Double(n), cy = fast.y.reduce(0, +) / Double(n)
        let scale = 0.95 / zip(fast.x, fast.y).map { max(abs($0 - cx), abs($1 - cy)) }.max()!
        for i in 0..<n { #expect(hypot((fast.x[i] - cx) * scale - cpu[i].0, (fast.y[i] - cy) * scale - cpu[i].1) < 1e-3) }
    }

    @Test func bigLayoutIsStable() {
        let n = 900, edges = Self.randomEdges(n, 3000)
        let a = GraphLayout.layout(count: n, edges: edges, iterations: 60), b = GraphLayout.layout(count: n, edges: edges, iterations: 60)
        #expect(zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 })
        #expect(a.allSatisfy { abs($0.0) <= 1 && abs($0.1) <= 1 })
        // Узлы разных размеров, от 3 до 30 точек, после раздвижки не закрывают друг друга.
        let radii = (0..<n).map { $0 < 60 ? 30.0 : 3 + Double($0 % 7) }
        let p = GraphLayout.separated(a.map { ($0.0 * 1.6, $0.1 * 1.6) }, radii: radii)
        var covered = 0
        for i in 0..<n {
            for j in (i + 1)..<n {
                let distance = hypot(p[i].0 - p[j].0, p[i].1 - p[j].1) * GraphLayout.referenceScale
                if distance < (radii[i] + radii[j]) * 0.97 { covered += 1 }
            }
        }
        #expect(covered == 0)
    }

    @Test func pairsAndBundlesKeepEveryLink() throws {
        let links = Self.silo + [(5, 20), (20, 5), (21, 6), (7, 40)]
        let (d, a) = Self.site(Self.sectionPaths, links: links, menu: Self.heads)
        let s = try #require(GraphLayout.snapshot(d, a, limit: 100, iterations: 5))
        // Направленные ссылки графа – те же, что у расчёта веса.
        let g = try #require(a.pageRank).graph
        var expected: Set<SIMD2<Int32>> = [], found = expected
        for t in 0..<g.nodeCount { for f in g.incoming(t) { expected.insert(SIMD2(g.pages[Int(f)], g.pages[t])) } }
        for e in s.edges {
            let x = s.nodes[Int(e.a)].pageId, y = s.nodes[Int(e.b)].pageId
            if e.forward { found.insert(SIMD2(x, y)) }
            if e.backward { found.insert(SIMD2(y, x)) }
        }
        #expect(found == expected && s.edges.allSatisfy { $0.a < $0.b })
        // Общие линии: меню и текст вместе, каждая ссылка между разделами – один раз.
        let section = Dictionary(uniqueKeysWithValues: s.nodes.map { ($0.pageId, $0.section) })
        #expect(s.bundles.reduce(0) { $0 + $1.count } == expected.filter { section[$0.x] != section[$0.y] }.count)
        #expect(!s.isDense)
        for i in s.nodes.indices { #expect(Array(s.links(of: i)).count == s.edges.filter { Int($0.a) == i || Int($0.b) == i }.count) }
    }

    @Test func sectionOpensAsItsOwnGraph() throws {
        #expect(GraphLayout.section(of: "https://site.test/catalog/phones/x1", in: "/catalog/") == "/catalog/phones/")
        #expect(GraphLayout.section(of: "https://site.test/catalog/x1", in: "/catalog/") == "/catalog/")
        #expect(GraphLayout.section(of: "https://site.test/catalog/", in: "/catalog/") == "/catalog/")
        #expect(GraphLayout.parent(of: "/catalog/phones/") == "/catalog/" && GraphLayout.parent(of: "/catalog/") == "/")
        let paths = Self.sectionPaths + (0..<6).map { "/a/x/\($0)" } + (0..<4).map { "/a/y/\($0)" } + ["/e/", "/e/1", "/e/2", "/cart/"]
        let (d, a) = Self.site(paths, links: Self.silo + [(0, 71), (71, 72), (71, 73)], menu: Self.heads + [74])
        let s = try #require(GraphLayout.snapshot(d, a, limit: 200, root: "/a/", iterations: 5))
        #expect(s.root == "/a/" && s.available == 25 && s.nodes.count == 25 && s.total == a.pageRank?.graph.nodeCount)
        #expect(s.nodes.allSatisfy { $0.url.contains("/a/") })
        #expect(Set(s.sections) == ["/a/", "/a/x/", "/a/y/"] && s.sectionPages[-1] == nil)
        let inX = try #require(s.nodes.first { $0.url.contains("/a/x/") }), own = try #require(s.nodes.first { $0.url.hasSuffix("/a/p1") })
        #expect(s.section(toOpen: inX) == "/a/x/" && s.section(toOpen: own) == nil)
        // На графе всего сайта из раздела /e/ видна одна страница: она в «прочих», но раздел открывается. Корзина – нет.
        let top = try #require(GraphLayout.snapshot(d, a, limit: 200, iterations: 5))
        let few = (1...top.nodes.count).lazy.compactMap { GraphLayout.snapshot(d, a, limit: $0, iterations: 1) }.first { g in g.nodes.contains { $0.url.contains("/e/") } }
        let e = try #require(few?.nodes.first { $0.url.contains("/e/") })
        #expect(e.section == -1 && few?.section(toOpen: e) == "/e/")
        #expect(top.section(toOpen: try #require(top.nodes.first { $0.url.hasSuffix("/cart/") })) == nil)
        #expect(GraphLayout.snapshot(d, a, limit: 200, root: "/нет/", iterations: 1)?.nodes.isEmpty == true)
    }

    // MARK: Шкала веса

    @Test func weightScales() throws {
        #expect(WeightScale.average.format(7.5254, pages: 5000) == "7.525")
        // Сумма 1: средняя страница из 5 000 – 0,0002, и видна тысячная её доля.
        #expect(WeightScale.sum.format(1, pages: 5000) == "0.0002000")
        #expect(WeightScale.sum.format(0.001, pages: 5000) == "0.0000002")
        #expect(WeightScale.sum.format(1, pages: 1) == "1.000")
        #expect([123.4, 46.2, 1.26, 0.153].map { WeightScale.average.short($0, pages: 5000) } == ["123", "46", "1,3", "0,15"])
        #expect(WeightScale.average.text(7.5254, pages: 5000) == "7,525")
        #expect(WeightScale.sum.short(1.05, pages: 5000) == "0,00021" && WeightScale.sum.short(0, pages: 5000) == "0")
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
