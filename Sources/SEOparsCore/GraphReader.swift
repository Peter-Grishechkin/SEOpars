import Foundation

// MARK: - Данные вкладки «Граф» по файлу обхода (P-432)

/// Ссылка `<a>` без анкора – то, что нужно графу.
struct GraphLink {
    var source, target: Int32
    var rel: RelFlags
    var zone: LinkZone
    var external: Bool
}

/// Адреса и ссылки обхода – для одного потока.
struct GraphConnection {
    /// Адрес как в запросе.
    let url: (Int32) throws -> String
    /// Ссылки страниц с id из диапазона: страница за страницей, внутри страницы – по порядку записи.
    let links: (Range<Int32>, (GraphLink) -> Void) throws -> Void
}

/// Откуда граф берёт адреса и ссылки: файл обхода, в тестах – и обход в памяти.
struct GraphSource: Sendable {
    let open: @Sendable () throws -> GraphConnection

    /// Результаты анализа графу больше не нужны, поэтому сами они (и временная база с ними) здесь не держатся.
    static func file(_ file: URL, lastLink: Int) -> GraphSource {
        GraphSource {
            let db = try SQLiteDB(path: file.path, readOnly: true)
            let url = try db.prepare("SELECT url FROM urls WHERE id = ?")
            // По индексу источника, а не подряд: в 1,3 раза дольше (замер 2026-12-22), зато граница куска не проходит посреди страницы и не важно,
            // подряд ли лежат её ссылки.
            let links = try db.prepare("""
                SELECT source, target, rel, zone, external FROM links INDEXED BY links_source
                WHERE source >= ? AND source < ? AND kind IN (\(LinkKind.anchor.rawValue), \(LinkKind.image.rawValue)) AND rowid <= ? ORDER BY source, rowid
                """)
            return GraphConnection(url: { id in
                url.rewind()
                url.set(1, Int(id))
                defer { url.rewind() }
                return try url.step() ? url.string(0) ?? "" : ""
            }, links: { ids, body in
                links.rewind()
                for (i, v) in [Int(ids.lowerBound), Int(ids.upperBound), lastLink].enumerated() { links.set(Int32(i + 1), v) }
                // Открытый запрос держал бы снимок файла.
                defer { links.rewind() }
                while try links.step() {
                    body(GraphLink(source: Int32(links.int(0)), target: Int32(links.int(1)), rel: RelFlags(rawValue: UInt8(links.int(2))),
                                   zone: LinkZone(rawValue: UInt8(links.int(3))) ?? .other, external: links.int(4) != 0))
                }
            })
        }
    }
}

extension SiteGraph.Version {
    public init(_ results: CrawlResults) { self.init(file: results.file, source: results.summary.source) }
}

extension Parallel {
    static var cores: Int { ProcessInfo.processInfo.activeProcessorCount }

    /// Куски 0..<`count` на всех ядрах; то, что дописал каждый, – подряд по порядку кусков. У потока своё соединение.
    static func collect<T>(_ count: Int, _ source: GraphSource, _ body: @Sendable (GraphConnection, Int, inout [T]) throws -> Void) throws -> [T] {
        try run(count, threads: Parallel.cores, { Collector<T>(try source.open()) }) { w, i in
            var items: [T] = []
            try body(w.c, i, &items)
            w.chunks.append((i, items))
        }.flatMap(\.chunks).sorted { $0.0 < $1.0 }.flatMap(\.1)
    }
}

private final class Collector<T> {
    let c: GraphConnection
    var chunks: [(Int, [T])] = []
    init(_ c: GraphConnection) { self.c = c }
}

/// Страницы с весом и всё, из чего собираются снимок графа (`GraphLayout.snapshot`), тип структуры и подсказки (`LinkInsight`). Ссылки лежат в файле:
/// снимок читает только ссылки своих страниц, подсказки – один раз все, и в памяти остаются итоги по страницам (`LinkFacts`).
/// Вызывать не из главного потока. Живёт, пока открыта вкладка.
public struct SiteGraph: Sendable {
    /// Что было в обходе. Версия та же – страницы, вес и ссылки те же: могли смениться только пороги, а с ними подсказки, но не снимок графа.
    public struct Version: Sendable, Equatable {
        let file: URL
        let source: AnalysisSummary.Source

        /// Обход читал sitemap: без него сирот не найти.
        public var hasSitemap: Bool { source.sitemap > 0 }
    }

    /// Загруженная страница, кроме редиректов: узел графа веса.
    struct Node: Sendable {
        var id: Int32
        /// -1 – по ссылкам не найдена.
        var depth: Int32
        var uniqueInlinks: Int32
        /// Уникальных целей, на них делится вес.
        var outDegree: Int32
        var rank: Int32
        var status: Int32
        var weight: Double
        var indexability: Indexability
        var state: PageState
        /// HTML-страница с кодом 200.
        var isContent: Bool
        /// Meta robots или X-Robots-Tag nofollow: вес не передаёт ни одна ссылка.
        var nofollow: Bool
        var isOrphan = false
        /// Только такие подсказки считают слабыми и предлагают донорами.
        var isIndexableContent: Bool { isContent && indexability.isIndexable }
    }

    /// Разделы страниц на одном уровне: номер в `names` у каждого узла.
    struct Sections: Sendable {
        var of: [Int32] = []
        var names: [String] = []
        /// Главная страница раздела: адрес из одного сегмента, лучше со слэшем на конце; -1 – нет. Только для разделов сайта (`in: "/"`).
        var heads: [Int32] = []
    }

    /// По порядку id.
    let nodes: [Node]
    /// id адреса → узел, которому достаётся вес ссылки на него: сама страница или конец цепочки редиректов; -1 – вес теряется.
    let nodeOfURL: [Int32]
    /// id адреса → шагов редиректа до узла.
    let hops: [UInt8]
    /// Узлы по убыванию веса, равные – по порядку id.
    let byWeight: [Int]
    /// Разделы сайта.
    let sections: Sections
    let startId: Int32?
    let leaks: WeightLeaks
    private(set) var thresholds: Thresholds
    let source: GraphSource
    public let version: Version
    private let cache = Cache()

    /// Страниц с весом.
    public var pageCount: Int { nodes.count }

    /// nil – режим списка URL: веса нет.
    public init?(_ results: CrawlResults) throws {
        guard let graph = results.summary.graph else { return nil }
        let c = try results.reopen()
        func last(_ table: String) throws -> Int {
            let st = try c.db.prepare("SELECT MAX(id) FROM \(table)")
            return try st.step() ? st.int(0) : 0
        }
        let end = try last("metrics") + 1, size = max(500, end / 256 + 1)
        let chunks = try Parallel.run((end + size - 1) / size, threads: Parallel.cores, { try NodeReader(results.reopen()) }) {
            try $0.read($1, size)
        }
        var nodes = chunks.flatMap(\.chunks).sorted { $0.0 < $1.0 }.flatMap(\.1)
        // Места посчитаны по прежним результатам: между их чтением и этим файл мог переписать новый анализ.
        guard nodes.count == graph.pages else { throw StoreError(description: "Результаты анализа в файле обхода сменились, откройте обход заново") }
        var nodeOfURL = [Int32](repeating: -1, count: max(end, try last("urls") + 1)), hops = [UInt8](repeating: 0, count: nodeOfURL.count)
        for (n, node) in nodes.enumerated() { nodeOfURL[Int(node.id)] = Int32(n) }
        let redirects = try c.db.prepare("SELECT id, final_id, hops FROM redirects WHERE final_id IS NOT NULL")
        while try redirects.step() {
            let id = redirects.int(0), final = redirects.int(1)
            // Цепочка в петлю или на незагруженный адрес узла не имеет.
            guard nodeOfURL.indices.contains(final), hops[final] == 0, nodeOfURL[final] >= 0 else { continue }
            nodeOfURL[id] = nodeOfURL[final]
            hops[id] = UInt8(min(255, max(1, redirects.int(2))))
        }
        for id in try c.pages(with: .orphanPages) where nodeOfURL[Int(id)] >= 0 { nodes[Int(nodeOfURL[Int(id)])].isOrphan = true }
        try self.init(nodes: nodes, nodeOfURL: nodeOfURL, hops: hops, startId: CrawlContext(results).startId, leaks: graph.leaks, thresholds: results.summary.thresholds,
                      source: .file(results.file, lastLink: results.summary.source.lastLink), version: Version(results))
    }

    init(nodes: [Node], nodeOfURL: [Int32], hops: [UInt8], startId: Int32?, leaks: WeightLeaks, thresholds: Thresholds, source: GraphSource, version: Version) throws {
        (self.nodes, self.nodeOfURL, self.hops, self.startId, self.leaks) = (nodes, nodeOfURL, hops, startId, leaks)
        (self.thresholds, self.source, self.version) = (thresholds, source, version)
        let weight = nodes.map(\.weight)
        byWeight = nodes.indices.sorted { weight[$0] != weight[$1] ? weight[$0] > weight[$1] : $0 < $1 }
        sections = try Self.sections(nodes, in: "/", source)
    }

    /// Тот же граф для результатов нового анализа, если сменились только пороги: файл заново не читается. nil – страниц, ссылок или адресов sitemap
    /// стало больше, нужен новый граф.
    public func updated(for results: CrawlResults) -> SiteGraph? {
        guard version == Version(results), results.summary.graph != nil else { return nil }
        var g = self
        g.thresholds = results.summary.thresholds
        return g
    }

    /// Узел, которому достаётся вес ссылки: `<a>` без nofollow на другую страницу обхода, прямо или через редирект.
    func followed(_ l: GraphLink, from node: Int) -> Int? {
        guard !l.external, l.rel.passesWeight, !nodes[node].nofollow, let t = self.node(forURL: l.target), t != node else { return nil }
        return t
    }

    func node(forURL id: Int32) -> Int? {
        let i = Int(id)
        return i >= 0 && i < nodeOfURL.count && nodeOfURL[i] >= 0 ? Int(nodeOfURL[i]) : nil
    }

    func facts() throws -> LinkFacts? { try cache.get { try LinkFacts(self) } }

    /// Итоги по ссылкам. Считает один, остальные ждут.
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var known: LinkFacts??
        func get(_ make: () throws -> LinkFacts?) throws -> LinkFacts? {
            try lock.withLock {
                if let known { return known }
                let made = try make()
                known = .some(made)
                return made
            }
        }
    }

    /// Поток, читающий страницы.
    private final class NodeReader {
        private let rows: Statement
        private(set) var chunks: [(Int, [Node])] = []

        init(_ results: CrawlResults) throws {
            rows = try results.db.prepare("""
                SELECT metrics.id, depth, unique_inlinks, out_degree, weight_rank, status, weight, indexability, state, word_count IS NOT NULL, nofollow
                FROM metrics JOIN pages USING(id) WHERE metrics.id >= ? AND metrics.id < ? AND weight_rank IS NOT NULL ORDER BY metrics.id
                """)
        }

        func read(_ chunk: Int, _ size: Int) throws {
            var nodes: [Node] = []
            rows.bind(chunk * size, (chunk + 1) * size)
            defer { rows.reset() }
            while try rows.step() {
                let status = rows.int(5)
                nodes.append(Node(id: Int32(rows.int(0)), depth: rows.isNull(1) ? -1 : Int32(rows.int(1)), uniqueInlinks: Int32(rows.int(2)), outDegree: Int32(rows.int(3)),
                                  rank: Int32(rows.int(4)), status: Int32(status), weight: rows.double(6),
                                  indexability: Indexability(code: rows.string(7) ?? "", status: status),
                                  state: rows.string(8).flatMap(PageState.init(rawValue:)) ?? .failed, isContent: status == 200 && rows.int(9) != 0, nofollow: rows.int(10) != 0))
            }
            chunks.append((chunk, nodes))
        }
    }

    // MARK: Разделы

    /// Разделы страниц внутри `root` – `GraphLayout.section(of:in:)`. Кроме разделов сайта – чтением всех адресов.
    func sections(in root: String) throws -> Sections { root == "/" ? sections : try Self.sections(nodes, in: root, source) }

    private static func sections(_ nodes: [Node], in root: String, _ source: GraphSource) throws -> Sections {
        struct Chunk: Sendable {
            var of: [Int32] = [], names: [String] = []
            var heads: [(node: Int, name: String, slash: Bool)] = []
        }
        let size = 2000
        let chunks: [Chunk] = try Parallel.collect((nodes.count + size - 1) / size, source) { c, i, out in
            var chunk = Chunk(), known: [String: Int32] = [:]
            for n in (i * size)..<min(nodes.count, (i + 1) * size) {
                let url = URLComponents(string: try c.url(nodes[n].id)), name = GraphLayout.section(of: url, in: root)
                let index = known[name] ?? Int32(chunk.names.count)
                if index == chunk.names.count { known[name] = index; chunk.names.append(name) }
                chunk.of.append(index)
                // С параметрами – сортировка или фильтр раздела, а не его главная.
                if root == "/", nodes[n].isContent, let url, url.query == nil {
                    let parts = url.path.split(separator: "/")
                    if parts.count == 1 { chunk.heads.append((n, "/\(parts[0])/", url.path.hasSuffix("/"))) }
                }
            }
            out.append(chunk)
        }
        var s = Sections(), index: [String: Int32] = [:]
        for chunk in chunks {
            let place = chunk.names.map { name in
                if let known = index[name] { return known }
                index[name] = Int32(s.names.count)
                s.names.append(name)
                return Int32(s.names.count - 1)
            }
            s.of += chunk.of.map { place[Int($0)] }
        }
        s.heads = [Int32](repeating: -1, count: s.names.count)
        for h in chunks.lazy.flatMap(\.heads) {
            if let k = index[h.name], s.heads[Int(k)] < 0 || h.slash { s.heads[Int(k)] = Int32(h.node) }
        }
        return s
    }
}

// MARK: - Итоги по ссылкам

/// Всё, что подсказкам и типу структуры нужно от ссылок: один проход, дальше только числа на страницу. От порогов не зависит.
///
/// Схема перелинковки – ссылки вне меню между HTML-страницами с кодом 200. Сквозные ссылки есть на каждой странице, и с ними любой сайт с меню – «сетка».
struct LinkFacts: Sendable {
    /// Из уникальных целей страницы: внешних, с nofollow, вне обхода – и Σ (1 − 0,9^шагов) по редиректам (`OutTargets`).
    struct Loss: Sendable { var external: Int32 = 0, nofollow: Int32 = 0, lost: Int32 = 0, redirects = 0.0 }

    /// Ссылка вне меню, шапки и подвала по разметке, но на адрес, куда ссылается больше этой доли страниц, –
    /// тоже сквозная. Проверяется только для зоны «не определено»: у хаба в тексте ссылки от всех спиц – норма.
    static let sitewideShare = 0.5

    let losses: Slots<Loss>
    /// Есть ли ссылка на главную своего раздела, меню тоже в счёт.
    let linksToHead: Slots<Bool>

    /// Узлы схемы по порядку.
    let pages: [Int]
    /// Стартовая страница, а если её нет среди страниц с кодом 200 – самая весомая.
    let root: Int
    var edgeCount = 0
    /// Ссылок между предком и потомком и внутри своего раздела.
    var vertical = 0, within = 0
    // По узлам.
    /// Дерево обхода в ширину от `root`: шагов, родитель (-1 – не дойти), потомков.
    var level: [Int32] = [], parent: [Int32] = [], children: [Int32] = []
    /// Ссылок с другими разделами в обе стороны и разных соседей.
    var foreign: [Int32] = [], neighbours: [Int32] = []
    /// До скольких страниц дошёл обход и шагов до девяти десятых из них.
    var reached = 0, deepest = 0
    /// Хаб – у кого соседей намного больше обычного. У хаба – спиц: страниц, связанных с ним в обе стороны; у остальных – хабов, которые
    /// ссылаются на неё без ответа.
    var spokesOf: [Int32] = [], oneWay: [Int32] = []
    var hubs = 0
    /// Страниц, у которых хабы – больше половины соседей и хоть один связан с ней в обе стороны.
    var spokes = 0
    // По разделам.
    /// Ссылок со страниц раздела и на них.
    var from: [Int] = [], to: [Int] = []
    /// Ссылок индексируемых страниц раздела внутри него и с другими разделами. Ссылки на главную сайта и с неё – не в счёт.
    var inside: [Int] = [], outside: [Int] = []

    /// nil – нет HTML-страниц с кодом 200.
    init?(_ g: SiteGraph) throws {
        let nodes = g.nodes, count = nodes.count
        pages = nodes.indices.filter { nodes[$0].isContent }
        guard !pages.isEmpty else { return nil }
        root = g.startId.flatMap(g.node(forURL:)).flatMap { nodes[$0].isContent ? $0 : nil } ?? g.byWeight.first { nodes[$0].isContent }!

        // 1. Проход по ссылкам. Цели вне меню лежат по порядку появления на странице: от него зависит дерево обхода.
        let out = Slots(count, UnsafeMutableBufferPointer<UInt32>(start: nil, count: 0)), losses = Slots(count, Loss()), linksToHead = Slots(count, false)
        (self.losses, self.linksToHead) = (losses, linksToHead)
        let end = Int(nodes[count - 1].id) + 1, size = max(200, end / 512 + 1)
        // Цели живут, пока живы `scans`.
        let scans = try Parallel.run((end + size - 1) / size, threads: Parallel.cores, {
            LinkScan(g, try g.source.open(), out: out, losses: losses, linksToHead: linksToHead)
        }) { try $0.read(Int32($1 * size)..<Int32(min(end, ($1 + 1) * size))) }
        defer { withExtendedLifetime(scans) {} }

        // 2. Что из зоны «не определено» оказалось сквозным, выясняется, когда прочитаны все страницы.
        let limit = Double(pages.count) * Self.sitewideShare
        let sitewide = nodes.indices.map { t in Double(scans.reduce(0) { $0 + $1.unzoned[t] }) > limit }
        var incoming = [Int32](repeating: 0, count: count)
        for i in pages {
            var kept = 0
            for e in out[i] {
                let t = Int(e & LinkScan.node), isAgain = e & LinkScan.again != 0
                if isAgain || e & LinkScan.unzoned != 0, sitewide[t] != isAgain { continue }
                out[i][kept] = UInt32(t)
                kept += 1
                incoming[t] += 1
            }
            out[i] = UnsafeMutableBufferPointer(rebasing: out[i].prefix(kept))
            edgeCount += kept
        }

        // 3. Дерево обхода в ширину: от главной – по всем её ссылкам (в меню – корни разделов), дальше – вне меню.
        let zero = [Int32](repeating: 0, count: count), none = [Int32](repeating: -1, count: count), root = root
        var level = none, parent = none, children = zero, queue = [root], head = 1
        queue.reserveCapacity(pages.count)
        level[root] = 0
        func visit(_ t: Int, from i: Int) {
            guard level[t] < 0 else { return }
            level[t] = level[i] + 1
            parent[t] = Int32(i)
            children[i] += 1
            queue.append(t)
        }
        try g.source.open().links(nodes[root].id..<nodes[root].id + 1) { l in
            if let t = g.followed(l, from: root), nodes[t].isContent { visit(t, from: root) }
        }
        while head < queue.count {
            let i = queue[head]
            head += 1
            for t in out[i] { visit(Int(t), from: i) }
        }
        reached = queue.count
        deepest = Int(level[queue[min(reached - 1, reached * 9 / 10)]])

        // 4. Предок – чей отрезок дерева содержит страницу: подниматься по родителям на каждую ссылку на длинных цепочках долго.
        var below = [Int32](repeating: 1, count: count), first = none, free = none
        for i in queue.reversed() where parent[i] >= 0 { below[Int(parent[i])] += below[i] }
        first[root] = 0
        for i in queue {
            if parent[i] >= 0 {
                let p = Int(parent[i])
                first[i] = free[p]
                free[p] += below[i]
            }
            free[i] = first[i] + 1
        }
        func isAncestor(_ u: Int, of v: Int) -> Bool { first[u] >= 0 && first[v] > first[u] && first[v] < first[u] + below[u] }

        var foreign = zero, from = [Int](repeating: 0, count: g.sections.names.count), to = from, inside = from, outside = from, vertical = 0, within = 0
        for i in pages {
            let home = Int(g.sections.of[i]), isIndexable = nodes[i].isIndexableContent
            from[home] += out[i].count
            for t in out[i] {
                let j = Int(t), there = Int(g.sections.of[j])
                to[there] += 1
                if isAncestor(i, of: j) || isAncestor(j, of: i) { vertical += 1 }
                if home == there {
                    within += 1
                    if isIndexable, j != root { inside[home] += 1 }
                } else {
                    foreign[i] += 1
                    foreign[j] += 1
                    if isIndexable, j != root { outside[home] += 1 }
                    if nodes[j].isIndexableContent, i != root { outside[there] += 1 }
                }
            }
        }

        (self.level, self.parent, self.children, self.foreign) = (level, parent, children, foreign)
        (self.from, self.to, self.inside, self.outside, self.vertical, self.within) = (from, to, inside, outside, vertical, within)

        // 5. Соседи: исходящие и входящие без взаимных – они посчитаны дважды. Порядок целей больше не нужен.
        let portion = 2000, portions = (count + portion - 1) / portion
        @Sendable func range(_ k: Int) -> Range<Int> { (k * portion)..<min(count, (k + 1) * portion) }
        _ = Parallel.map(portions, threads: Parallel.cores) { k in for i in range(k) { out[i].sort() } }
        @Sendable func links(_ i: Int, to j: Int) -> Bool {
            let list = out[i], j = UInt32(j)
            var low = 0, high = list.count
            while low < high {
                let mid = (low + high) / 2
                if list[mid] < j { low = mid + 1 } else { high = mid }
            }
            return low < list.count && list[low] == j
        }
        let mutual = Parallel.map(portions, threads: Parallel.cores) { k in range(k).map { i in Int32(out[i].reduce(0) { $0 + (links(Int($1), to: i) ? 1 : 0) }) } }.flatMap { $0 }
        var neighbours = zero, spokesOf = zero, oneWay = zero
        for i in pages { neighbours[i] = Int32(out[i].count) + incoming[i] - mutual[i] }

        let median = pages.map { neighbours[$0] }.sorted()[pages.count / 2]
        let isHub = nodes.indices.map { nodes[$0].isContent && neighbours[$0] >= max(5, 4 * median) }
        // Сколько хабов связано со страницей в обе стороны.
        var both = zero
        for h in pages where isHub[h] {
            hubs += 1
            for t in out[h] where !isHub[Int(t)] {
                if links(Int(t), to: h) { spokesOf[h] += 1; both[Int(t)] += 1 } else { oneWay[Int(t)] += 1 }
            }
        }
        for i in pages where both[i] > 0 {
            // Хабы среди соседей: на которые ссылается она сама и которые ссылаются на неё без ответа.
            let linked = out[i].reduce(0) { $0 + (isHub[Int($1)] ? 1 : 0) }
            if (linked + Int(oneWay[i])) * 2 > Int(neighbours[i]) { spokes += 1 }
        }
        (self.neighbours, self.spokesOf, self.oneWay) = (neighbours, spokesOf, oneWay)
    }
}

/// Поток, читающий ссылки страниц.
private final class LinkScan {
    /// Цель в списке страницы: номер узла и два признака. `unzoned` – ссылка из зоны «не определено», `again` – ссылка из контента на цель, которая
    /// выше уже есть с `unzoned`: останется одна из двух, какая – решит, сквозной ли адрес.
    static let unzoned: UInt32 = 1 << 31, again: UInt32 = 1 << 30, node: UInt32 = 1 << 30 - 1

    /// По узлам: сколько страниц ссылается из зоны «не определено».
    private(set) var unzoned: [Int32]
    private let g: SiteGraph
    private let c: GraphConnection
    private let out: Slots<UnsafeMutableBufferPointer<UInt32>>
    private let losses: Slots<LinkFacts.Loss>
    private let linksToHead: Slots<Bool>
    private let isContent: [Bool]
    private let blocks = EdgeBlocks()

    // Текущая страница.
    private var page = -1, id: Int32 = -1
    private var passes = false, head: Int32 = -1
    private var list: [UInt32] = []
    /// Что уже было на странице, по узлам: её номер + 1 и биты.
    private var seen: [UInt32]
    private static let direct: UInt32 = 1, fromContent: UInt32 = 2, fromUnzoned: UInt32 = 4
    /// Ссылки, которые теряют вес. Прямая ссылка без nofollow не теряет ничего, и повторы той же цели при ней не в счёт.
    private var lossy: [OutTargets.Target] = []
    private var targets = OutTargets()

    init(_ g: SiteGraph, _ c: GraphConnection, out: Slots<UnsafeMutableBufferPointer<UInt32>>, losses: Slots<LinkFacts.Loss>, linksToHead: Slots<Bool>) {
        (self.g, self.c, self.out, self.losses, self.linksToHead) = (g, c, out, losses, linksToHead)
        isContent = g.nodes.map(\.isContent)
        unzoned = [Int32](repeating: 0, count: g.nodes.count)
        seen = [UInt32](repeating: 0, count: g.nodes.count)
    }

    func read(_ ids: Range<Int32>) throws {
        try c.links(ids) { l in
            if l.source != id {
                finish()
                begin(l.source)
            }
            if page >= 0, l.target != id { add(l) }
        }
        finish()
        id = -1
    }

    private func begin(_ source: Int32) {
        id = source
        page = g.node(forURL: source).flatMap { g.nodes[$0].id == source ? $0 : nil } ?? -1
        guard page >= 0 else { return }
        passes = !g.nodes[page].nofollow
        head = g.sections.heads[Int(g.sections.of[page])]
    }

    private func add(_ l: GraphLink) {
        if l.external { return lossy.append(.init(key: l.target, node: -1, kind: .external, hops: 0, tag: 0)) }
        guard let t = g.node(forURL: l.target) else { return lossy.append(.init(key: l.target, node: -1, kind: .lost, hops: 0, tag: 0)) }
        if t == page { return }  // ссылка на себя через редирект
        let hops = g.hops[Int(l.target)], follow = passes && l.rel.passesWeight
        if !follow || hops > 0 { lossy.append(.init(key: g.nodes[t].id, node: Int32(t), kind: follow ? .follow : .nofollow, hops: hops, tag: 0)) }
        guard follow else { return }
        var bits = seen[t] >> 3 == UInt32(page + 1) ? seen[t] : UInt32(page + 1) << 3
        if hops == 0 { bits |= Self.direct }
        if isContent[page], isContent[t] {
            if t == head { linksToHead[page] = true }
            switch l.zone {
            case .nav, .header, .footer: break
            case .other:
                if bits & Self.fromUnzoned == 0 {
                    unzoned[t] += 1
                    if bits & Self.fromContent == 0 { list.append(UInt32(t) | Self.unzoned) }
                    bits |= Self.fromUnzoned
                }
            case .content, .aside:
                if bits & Self.fromContent == 0 {
                    list.append(bits & Self.fromUnzoned == 0 ? UInt32(t) : UInt32(t) | Self.again)
                    bits |= Self.fromContent
                }
            }
        }
        seen[t] = bits
    }

    private func finish() {
        guard page >= 0 else { return }
        targets.reset()
        for l in lossy {
            if let t = g.node(forURL: l.key), g.nodes[t].id == l.key, seen[t] >> 3 == UInt32(page + 1), seen[t] & Self.direct != 0 { continue }
            targets.add(l)
        }
        targets.finish()
        losses[page] = .init(external: targets.external, nofollow: targets.nofollow, lost: targets.lost, redirects: targets.redirectLoss)
        let place = blocks.room(list.count)
        place.update(from: list, count: list.count)
        blocks.commit(list.count)
        out[page] = UnsafeMutableBufferPointer(start: place, count: list.count)
        lossy.removeAll(keepingCapacity: true)
        list.removeAll(keepingCapacity: true)
        page = -1
    }
}
