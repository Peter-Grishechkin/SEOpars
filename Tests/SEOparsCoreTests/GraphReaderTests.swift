import Foundation
import Testing
@testable import SEOparsCore

/// Граф, тип структуры и подсказки по файлу обхода (P-432): те же ответы, что по обходу в памяти.
@Suite struct GraphReaderTests {
    // MARK: Случайные сайты

    /// Сайт с разделами, меню и всеми видами ссылок. `StoreAnalyzerTests.random` не годится: зона у него одна, разделов нет. `seed` задаёт всё.
    static func site(_ seed: UInt64) -> CrawlData {
        struct Generator: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9e37_79b9_7f4a_7c15
                var z = state
                z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
                z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
                return z ^ (z >> 31)
            }
        }
        var g = Generator(state: seed)
        func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &g) < percent }
        func pick<T>(_ a: [T]) -> T { a.randomElement(using: &g)! }
        func number(_ r: ClosedRange<Int>) -> Int { .random(in: r, using: &g) }

        var d = CrawlData(config: CrawlConfig())
        d.config.startURL = "https://e.com/"
        if chance(4) { d.config.mode = .list }
        d.config.thresholds.fewInlinksMax = pick([1, 2, 4])
        d.config.thresholds.maxClickDepth = pick([1, 2, 3])
        // Раздел: главная со слэшем, без него или без главной; страницы в нём и в папках. Кириллица – двумя записями.
        let names = Array(["a", "b", "cat", "%D0%BA%D0%B0%D1%82", "blog", "ru", "s1", "s2", "s3", "s4"].shuffled(using: &g).prefix(number(1...8)))
        var paths = [""], section = [-1], head = [Int](repeating: 0, count: names.count)
        for (s, name) in names.enumerated() {
            head[s] = paths.count
            paths.append(pick([name + "/", name + "/", name, name + "/index", name + "/?p=1"]))
            section.append(s)
            for i in 0..<pick([1, 4, 9, 14, 30]) {
                paths.append(name + "/" + pick(["", "", "x/", "x/y/", "z/"]) + (chance(5) ? "" : "p\(i)") + (chance(5) ? "?s=\(i)" : chance(20) ? "/" : ""))
                section.append(s)
            }
        }
        for p in ["cart/", "search", "politika/", "about", "file.pdf"] where chance(60) { paths.append(p); section.append(-1) }
        let own = paths.count
        d.urls = paths.map { "https://e.com/" + $0 } + (0..<4).map { "https://e.com/lost\($0)" } + (0..<3).map { "https://e.org/\($0)" }
        let external = own + 4
        d.startId = chance(90) ? 0 : chance(50) ? Int32(number(0...(own - 1))) : nil

        // Схема ссылок в тексте – одна на сайт, поверх неё случайные.
        let scheme = number(0...6), zone: LinkZone = pick([.content, .content, .other, .aside]), noise = pick([0, 0, 1, 4])
        let menu = (0..<number(0...10)).map { _ in pick([pick(head), pick(head), number(0...(own - 1))]) }, menuZone: LinkZone = pick([.nav, .header, .footer, .other])
        for id in 0..<Int32(own) where chance(97) {
            var p = PageRecord(id: id, url: d.urls[Int(id)], state: chance(2) ? .blockedByRobots : chance(2) ? .failed : .fetched)
            p.statusCode = p.state == .blockedByRobots ? 0 : pick(Array(repeating: 200, count: 30) + [301, 302, 404, 500, 429, 204])
            if chance(3) { p.headers["x-robots-tag"] = pick(["nofollow", "noindex", "none"]) }
            let i = Int(id), s = section[i]
            var links: [LinkRecord] = []
            func link(_ t: Int, _ zone: LinkZone, _ rel: RelFlags = [], _ kind: LinkKind = .anchor) {
                links.append(LinkRecord(source: id, target: Int32(t), anchor: "ссылка", rel: rel, kind: kind, zone: zone, external: t >= external))
            }
            if p.isRedirect {
                p.redirectTo = Int32(chance(90) ? number(0...(own - 1)) : own)
                p.redirectURL = d.urls[Int(p.redirectTo!)]
                link(Int(p.redirectTo!), .other, [], .redirect)
            } else if p.statusCode != 204, p.state == .fetched, chance(97) {
                var h = HTMLInfo()
                h.wordCount = 300
                if chance(4) { h.metaRobots = [pick(["noindex", "nofollow"])] }
                p.html = h
                for m in menu where chance(98) { link(m, menuZone) }
                let first = s < 0 ? 0 : head[s], size = s < 0 ? own : section.lazy.filter { $0 == s }.count
                switch scheme {
                case 0: for k in 1...3 { link(first + (i - first + k) % size, zone) }  // соседи по разделу
                case 1: if i > 0 { link((i - 1) / 3, zone) }; for k in 1...3 where 3 * i + k < own { link(3 * i + k, zone) }  // дерево
                case 2: if i + 1 < own { link(i + 1, zone) }  // цепочка
                case 3: link(first, zone); if i == first { for k in 0..<size { link(first + k, zone) } }  // хаб со спицами
                case 4: for _ in 0..<4 { link(number(0...(own - 1)), zone) }  // сетка
                case 5: if i == 0 { for t in head { link(t, zone) } } else if i == first { for k in 1...max(1, size - 1) where first + k < own { link(first + k, zone) } }
                default: break
                }
                for _ in 0..<number(0...noise) {
                    link(number(0...(d.urls.count - 1)), pick(LinkZone.allCases), chance(25) ? pick([.nofollow, .sponsored, .ugc, .blankWithoutNoopener]) : [], chance(85) ? .anchor : .image)
                }
                if chance(20) { link(i, .content) }
                // Повторы той же цели в другой зоне и с другим rel.
                for l in links where chance(15) { link(Int(l.target), pick(LinkZone.allCases), chance(20) ? .nofollow : []) }
                if chance(30) { links.shuffle(using: &g) }
                if chance(10) { link(number(0...(own - 1)), .other, [], .canonical) }
            }
            d.links += links
            d.pageIndex[id] = d.pages.count
            d.pages.append(p)
        }
        if chance(70) { for id in 0..<Int32(own) where chance(50) { d.sitemapIds.insert(id) } }
        return d
    }

    /// Всё, кроме мест узлов: силовую раскладку большого острова считают графические ядра.
    static func answers(_ s: GraphSnapshot?, places: Bool = false) -> String {
        guard let s else { return "графа нет\n" }
        var out = "\(s.root) \(s.total) \(s.available) \(s.limit) \(s.sections) \(s.sectionPages.sorted { $0.key < $1.key }) \(s.hiddenSections.sorted { $0.key < $1.key })\n"
        for n in s.nodes { out += "\(n.pageId) \(n.url) \(n.section) \(String(format: "%.6f", n.weight)) \(n.rank) \(n.depth ?? -1)\(places ? " \(n.x) \(n.y)" : "")\n" }
        for c in s.clusters { out += "\(c.name) \(c.section) \(c.level) \(c.pages)\n" }
        for b in s.bundles { out += "\(b.a) \(b.b) \(b.count)\n" }
        for e in s.edges { out += "\(e.a) \(e.b) \(e.forward) \(e.backward) \(e.count)\n" }
        return out
    }

    static func answers(_ i: LinkInsight?) -> String {
        guard let i else { return "подсказок нет\n" }
        func list(_ pages: [PageNote]) -> String { pages.map { "  \($0.pageId) \($0.url) \(String(format: "%.6f", $0.weight ?? -1)) \($0.note)\n" }.joined() }
        let s = i.structure
        var out = "\(s.title) \(s.pageCount) \(s.reason) \(s.depth?.title ?? "–") \(s.facts)\n"
        out += SiteStructure.Kind.allCases.map { String(format: "%.6f", s.scores[$0] ?? -1) }.joined(separator: " ") + "\n"
        out += "\(s.keyTitle)\n\(list(s.key))\(s.oddTitle) \(s.oddCount)\n\(list(s.odd))"
        for a in i.advice { out += "\(a.id) \(a.group) \(a.title) \(a.value) \(a.fix) \(a.detail) \(String(format: "%.6f", a.share)) \(a.total)\n\(list(a.pages))" }
        return out
    }

    /// Снимки, которые сверяются: мало и много страниц, раздел и папка в нём.
    static let views = [(5, "/"), (1000, "/"), (3, "/a/"), (1000, "/кат/x/"), (1000, "/нет/")]

    // MARK: Сверка

    /// Подсказки и тип структуры, затем снимки.
    static func answers(_ g: SiteGraph?, places: Bool = false) throws -> String {
        try answers(g.flatMap(LinkInsight.init)) + views.map { limit, root in
            try answers(g.map { try GraphLayout.snapshot($0, limit: limit, root: root, iterations: 1) }, places: places)
        }.joined()
    }

    /// По файлу – то же, что по обходу в памяти, а всё вместе – то же, что отвечал код до перевода на файл (0.14.0).
    @Test func randomSitesMatch() throws {
        var all = "", seen: Set<String> = []
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            for seed in 0..<100 {
                var d = Self.site(UInt64(seed))
                // Каждый третий обход: ссылки разных страниц в файле вперемешку, внутри страницы порядок прежний.
                if seed % 3 == 0 {
                    let bySource = Dictionary(grouping: d.links, by: \.source)
                    d.links = (0..<(bySource.values.map(\.count).max() ?? 0)).flatMap { i in d.pages.compactMap { p in bySource[p.id].flatMap { i < $0.count ? $0[i] : nil } } }
                }
                let a = CrawlAnalyzer.analyze(d), file = try StoreAnalyzerTests.save(d, in: dir, grouped: seed % 3 > 0)
                // Результаты анализа – в файле или во временной базе.
                let graph = try SiteGraph(StoreAnalyzer.analyze(file, preliminary: seed % 2 == 0))
                #expect((graph == nil) == (d.config.mode == .list), "seed \(seed)")
                #expect(try Self.answers(graph, places: true) == Self.answers(SiteGraph(d, a), places: true), "seed \(seed)")
                all += try Self.answers(graph)
                if let i = try graph.flatMap(LinkInsight.init) {
                    seen.formUnion(i.advice.map { String($0.id.prefix { $0 != " " }) } + [i.structure.kind?.rawValue ?? i.structure.reason])
                }
            }
        }
        #expect(seen.isSuperset(of: SiteStructure.Kind.allCases.map(\.rawValue)))
        #expect(seen.isSuperset(of: ["weak", "orphans", "excess", "broken", "redirects", "nofollow", "notCrawled", "external", "deadEnds", "head", "isolated"]))
        #expect(SchemaV2.key(all) == -4887161383397077369, "Ответы изменились. Так и задумано – впишите сюда \(SchemaV2.key(all) ?? 0)")
    }

    /// Сменились только пороги: ссылки заново не читаются, ответы – как у графа, собранного с нуля.
    @Test func newThresholdsReuseLinks() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            for seed in 0..<12 {
                let file = try StoreAnalyzerTests.save(Self.site(UInt64(seed)), in: dir)
                guard let old = try SiteGraph(StoreAnalyzer.analyze(file)) else { continue }
                let facts = try old.facts()
                var t = old.thresholds
                (t.fewInlinksMax, t.maxClickDepth) = (t.fewInlinksMax + 2, t.maxClickDepth == 1 ? 3 : 1)
                let results = try StoreAnalyzer.analyze(file, thresholds: t)
                let new = try #require(old.updated(for: results))
                #expect(try Self.answers(new) == Self.answers(SiteGraph(results)), "seed \(seed)")
                // Ссылки второй раз не читались.
                #expect(try new.facts()?.losses === facts?.losses)
            }
        }
    }

    /// Обход идёт дальше: граф прежних результатов новых страниц не видит, а для новых результатов нужен новый граф.
    @Test func crawlContinues() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let d = Self.site(7), file = try StoreAnalyzerTests.save(d, in: dir)
            let before = try StoreAnalyzer.analyze(file, preliminary: true), expected = try Self.answers(SiteGraph(before))
            let id = Int32(d.urls.count)
            let page = SFChecksTests.page(id, "https://e.com/a/new")
            // Ссылки с главной на все прежние страницы в ответах были бы видны.
            try CrawlStore.open(at: file).write(StoreWrite(newURLs: [URLEntry(id: id, url: page.url)], pages: [page],
                                                           links: [PageRankTests.link(id, 0)] + (1...id).map { PageRankTests.link(0, $0) }))
            let graph = try #require(try SiteGraph(before))
            #expect(try Self.answers(graph) == expected)
            let after = try StoreAnalyzer.analyze(file)
            #expect(graph.updated(for: after) == nil)
            #expect(try SiteGraph(after)?.pageCount == graph.pageCount + 1)
        }
    }

    /// Вкладку закрыли или выбрали другое число страниц: начатый расчёт бросается, а следующий отвечает как обычно.
    @Test func cancelledWorkStops() async throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let graph = try #require(try SiteGraph(StoreAnalyzer.analyze(StoreAnalyzerTests.save(Self.site(7), in: dir))))
        func cancelled(_ body: @escaping @Sendable () throws -> Void) async {
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try body()
            }
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        await cancelled { _ = try GraphLayout.snapshot(graph, limit: 100) }
        await cancelled { _ = try LinkInsight(graph) }
        let d = Self.site(7)
        #expect(try Self.answers(graph) == Self.answers(SiteGraph(d, CrawlAnalyzer.analyze(d))))
    }
}

// MARK: - Обход в памяти

/// Тот же граф по `CrawlData` и прежнему движку: образец для сверки и короткий путь для тестов, которым файл не нужен. nil – режим списка URL.
extension SiteGraph {
    init?(_ data: CrawlData, _ a: CrawlAnalysis) throws {
        guard let pr = a.pageRank else { return nil }
        let orphans = Set(a.issues[.orphanPages] ?? []), preset = data.config.userAgentPreset
        let nodes = try pr.graph.pages.enumerated().map { n, id in
            let p = try #require(data.page(id)), m = try #require(a.metrics[id])
            return Node(id: id, depth: Int32(m.depth ?? -1), uniqueInlinks: Int32(m.uniqueInlinks), outDegree: pr.graph.outDegree[n], rank: pr.rank[n],
                        status: Int32(p.statusCode), weight: pr.weight[n], indexability: m.indexability, state: p.state, isContent: p.isContentPage,
                        nofollow: CrawlAnalyzer.hasNofollow(p, preset: preset), isOrphan: orphans.contains(id))
        }
        var hops = [UInt8](repeating: 0, count: pr.graph.nodeOfURL.count)
        for (id, r) in a.redirects where pr.graph.node(forURL: id) != nil { hops[Int(id)] = UInt8(min(255, max(1, r.hops))) }
        let source = GraphSource {
            GraphConnection(url: data.url, links: { ids, body in
                for id in ids {
                    for l in (a.outlinks[id] ?? []).lazy.map({ data.links[$0] }) where l.kind == .anchor || l.kind == .image {
                        body(GraphLink(source: id, target: l.target, rel: l.rel, zone: l.zone, external: l.external))
                    }
                }
            })
        }
        let version = try JSONDecoder().decode(AnalysisSummary.Source.self, from: Data(#"{"rules":"","pages":0,"lastLink":0,"sitemap":0}"#.utf8))
        try self.init(nodes: nodes, nodeOfURL: pr.graph.nodeOfURL, hops: hops, startId: data.startId, leaks: pr.leaks, thresholds: data.config.thresholds,
                      source: source, version: Version(file: URL(fileURLWithPath: "/"), source: version))
    }
}

extension GraphLayout {
    static func snapshot(_ data: CrawlData, _ a: CrawlAnalysis, limit: Int, root: String = "/", iterations: Int = 300) -> GraphSnapshot? {
        try? SiteGraph(data, a).map { try snapshot($0, limit: limit, root: root, iterations: iterations) }
    }
}

extension LinkInsight {
    init?(_ data: CrawlData, _ a: CrawlAnalysis) {
        guard let i = try? SiteGraph(data, a).flatMap(LinkInsight.init) else { return nil }
        self = i
    }
}
