import Foundation

// MARK: - Граф перелинковки (P-18)

/// Что рисует вкладка «Граф»: самые весомые страницы, ссылки между ними, разделы и сироты.
/// Вес, место и глубина – из результатов анализа, связи – из ссылок показанных страниц (`SiteGraph`), свой обход графа здесь не считается.
/// Сирот на графе нет – они в подсказках (`LinkAdvice`).
public struct GraphSnapshot: Sendable {
    public struct Node: Sendable, Identifiable {
        public var id: Int32 { pageId }
        public var pageId: Int32
        public var url: String
        /// Индекс в `sections`, -1 – раздел вне легенды («прочие»).
        public var section: Int
        public var weight: Double
        public var rank: Int
        public var depth: Int?
        /// Положение после раскладки: по вертикали [-1, 1], по горизонтали – до `halfWidth`.
        public var x = 0.0
        public var y = 0.0
        /// Радиус в точках при масштабе `GraphLayout.referenceScale`.
        public var radius = 0.0
        /// Страниц в узле: больше 0 – свёрнутый раздел (`url` – его название, `pageId` – не страница).
        public var members = 0
        public var isGroup: Bool { members > 0 }
    }

    public struct Edge: Sendable, Hashable {
        public var a: Int32
        public var b: Int32
        /// Есть ссылка a → b и ссылка b → a (без nofollow). Хотя бы одно – true.
        public var forward = true
        public var backward = false
        /// Связей между страницами, склеенных в эту: больше 1 только у свёрнутых разделов.
        public var count: Int32 = 1
    }

    /// Остров раздела или подраздела внутри него: круг, в котором стоят его страницы.
    public struct Cluster: Sendable {
        public var name: String
        /// Индекс в `sections`, -1 – «прочие».
        public var section: Int
        /// 0 – раздел, 1 – подраздел в нём, 2 – группа в подразделе и так далее.
        public var level: Int
        public var isSub: Bool { level > 0 }
        public var pages: Int
        /// Центр и радиус в единицах раскладки.
        public var x = 0.0
        public var y = 0.0
        public var radius = 0.0
    }

    /// Все ссылки между двумя разделами, для общей линии: меню, подвал и ссылки из текста.
    public struct Bundle: Sendable, Equatable {
        /// Индексы в `sections`, -1 – «прочие». `a` < `b`.
        public var a: Int
        public var b: Int
        public var count: Int
    }

    /// Связи каждого узла: индексы в `edges` подряд. Без них выбор страницы перебирал бы миллионы связей каждый кадр.
    public struct Incidence: Sendable {
        var start: [Int32] = [0]
        var edge: [Int32] = []

        init(nodes: Int, edges: [Edge]) {
            start = [Int32](repeating: 0, count: nodes + 1)
            for e in edges { start[Int(e.a) + 1] += 1; start[Int(e.b) + 1] += 1 }
            for i in 0..<nodes { start[i + 1] += start[i] }
            var fill = start
            edge = [Int32](repeating: 0, count: 2 * edges.count)
            for (k, e) in edges.enumerated() {
                edge[Int(fill[Int(e.a)])] = Int32(k)
                fill[Int(e.a)] += 1
                edge[Int(fill[Int(e.b)])] = Int32(k)
                fill[Int(e.b)] += 1
            }
        }
    }

    /// Свой у каждого вида: по нему вью понимает, что граф не менялся, и не перерисовывает связи.
    public var id = UUID()
    /// Свой у каждого расчёта раскладки: у сдвига узлов и свёрнутых разделов он остаётся прежним.
    public var layoutId = UUID()
    /// По убыванию веса.
    public var nodes: [Node] = []
    /// Пары узлов `nodes`: связь есть, если хоть одна из страниц ссылается на другую без nofollow.
    public var edges: [Edge] = []
    /// Разделы легенды по убыванию суммарного веса страниц на графе.
    public var sections: [String] = []
    /// Страниц с весом всего.
    public var total = 0
    /// Из них можно показать: без сирот, а у графа раздела – только его страницы.
    public var available = 0
    /// Сколько страниц просили показать.
    public var limit = 0
    /// Что показано: `/` – весь сайт, `/catalog/` – один раздел.
    public var root = "/"
    /// Ссылок между разделами. Когда всех связей слишком много (`isDense`), рисуются они, а не каждая связь.
    public var bundles: [Bundle] = []
    public var isDense = false
    var incidence = Incidence(nodes: 0, edges: [])
    public var sizes = NodeSizes([])
    /// Сначала разделы, потом подразделы, за ними – группы глубже. Пусто, если группа на графе одна.
    public var clusters: [Cluster] = []
    /// Половина ширины раскладки; половина высоты – 1.
    public var halfWidth = 1.0
    /// Страниц на графе в каждом разделе, -1 – «прочие». Раздел из одной страницы не сворачивается.
    public var sectionPages: [Int: Int] = [:]
    /// Страницы из «прочих», у которых на сайте есть свой раздел: в легенду он не поместился или на графе из него одна
    /// страница. Открыть его всё равно можно.
    var hiddenSections: [Int32: String] = [:]

    /// Раздел страницы, который можно открыть отдельным графом. Страницы прямо в открытом разделе – уже здесь.
    public func section(toOpen node: Node) -> String? {
        let name = node.section >= 0 ? sectionName(node.section) : hiddenSections[node.pageId]
        return name == root ? nil : name
    }

    /// Отпечаток раскладки: другое число страниц, другой раздел или новые страницы – другой отпечаток, а те же данные дают
    /// тот же. По нему видно, что узлы, сдвинутые руками, относятся к прежней раскладке.
    public var signature: Int {
        var h = Hasher()
        for n in nodes { h.combine(n.pageId); h.combine(n.x); h.combine(n.y) }
        return h.finalize()
    }

    /// Входящие, исходящие и взаимные связи узла (взаимная – ни в одном из двух первых чисел).
    public func linkCounts(of node: Int) -> (incoming: Int, outgoing: Int, mutual: Int) {
        var r = (incoming: 0, outgoing: 0, mutual: 0)
        for e in links(of: node) {
            if e.forward && e.backward { r.mutual += 1 } else if e.forward == (Int(e.a) == node) { r.outgoing += 1 } else { r.incoming += 1 }
        }
        return r
    }

    /// Связи одного узла.
    public func links(of node: Int) -> LazyMapSequence<ArraySlice<Int32>, Edge> {
        incidence.edge[Int(incidence.start[node])..<Int(incidence.start[node + 1])].lazy.map { edges[Int($0)] }
    }

    /// Имя раздела по индексу узла: -1 – «прочие».
    public func sectionName(_ i: Int) -> String { i >= 0 && i < sections.count ? sections[i] : Self.otherSections }
    public static let otherSections = "прочие"

    /// Вид графа: разделы из `collapsed` (по названию) свёрнуты в один узел, узлы из `moved` (по `pageId`) стоят
    /// там, куда их перетащили. Раскладка не пересчитывается. Вес группы – сумма весов показанных страниц,
    /// место – середина раздела с учётом веса, связи между группами склеены.
    public func arranged(collapsed: Set<String>, moved: [Int32: SIMD2<Double>]) -> GraphSnapshot {
        var s = self
        s.id = UUID()
        for i in s.nodes.indices { if let p = moved[s.nodes[i].pageId] { (s.nodes[i].x, s.nodes[i].y) = (p.x, p.y) } }
        let folded = Set(sectionPages.filter { $0.value > 1 && collapsed.contains(sectionName($0.key)) }.keys)
        // Раздел перетащили целиком (свёрнутым) – остров едет за ним. Медиана: одна утащенная страница его не сдвигает.
        s.clusters = clusters.filter { !folded.contains($0.section) }
        if !moved.isEmpty {
            var shift: [Int: SIMD2<Double>] = [:]
            for section in Set(s.clusters.map(\.section)) {
                let d = nodes.indices.filter { nodes[$0].section == section }.map { SIMD2(s.nodes[$0].x - nodes[$0].x, s.nodes[$0].y - nodes[$0].y) }
                shift[section] = SIMD2(d.map(\.x).sorted()[d.count / 2], d.map(\.y).sorted()[d.count / 2])
            }
            for i in s.clusters.indices { if let d = shift[s.clusters[i].section] { s.clusters[i].x += d.x; s.clusters[i].y += d.y } }
        }
        guard !folded.isEmpty else { return s }

        var groups: [Int: Node] = [:]
        var kept: [(old: Int, node: Node)] = []
        for (i, n) in s.nodes.enumerated() {
            guard folded.contains(n.section) else { kept.append((i, n)); continue }
            var g = groups[n.section] ?? Node(pageId: Self.groupId(n.section), url: sectionName(n.section), section: n.section, weight: 0, rank: 0)
            g.x += n.x * n.weight
            g.y += n.y * n.weight
            g.weight += n.weight
            g.members += 1
            groups[n.section] = g
        }
        var all = kept.map { (old: Int?.some($0.old), node: $0.node) }
        for var g in groups.values {
            let at = moved[g.pageId] ?? SIMD2(g.x, g.y) / max(g.weight, 1e-12)
            (g.x, g.y, g.radius) = (at.x, at.y, sizes.radius(g.weight))
            all.append((nil, g))
        }
        all.sort { $0.node.weight != $1.node.weight ? $0.node.weight > $1.node.weight : $0.node.pageId < $1.node.pageId }
        s.nodes = all.map(\.node)
        // Группа встаёт посреди чужих узлов: они расступаются, с запасом под её подпись. Сдвинутые руками стоят.
        // Узлов много – раздвигаются только соседи групп: все пары на главном потоке заняли бы заметное время.
        let at = GraphLayout.separated(s.nodes.map { ($0.x, $0.y) }, radii: s.nodes.map { $0.isGroup ? $0.radius + 14 : $0.radius },
                                       around: s.nodes.count > 200 ? s.nodes.indices.filter { s.nodes[$0].isGroup } : nil,
                                       pinned: Set(s.nodes.indices.filter { moved[s.nodes[$0].pageId] != nil }))
        for i in s.nodes.indices { (s.nodes[i].x, s.nodes[i].y) = at[i] }
        var slot = [Int32](repeating: -1, count: nodes.count), groupSlot: [Int: Int32] = [:]
        for (i, e) in all.enumerated() { if let o = e.old { slot[o] = Int32(i) } else { groupSlot[e.node.section] = Int32(i) } }
        for i in nodes.indices where slot[i] < 0 { slot[i] = groupSlot[nodes[i].section] ?? -1 }

        // Порядок страниц не изменился, поэтому связи без групп остаются по порядку. Связи групп склеиваются по второму концу.
        var plain: [Edge] = [], merged: [Int32: [Edge?]] = [:]
        plain.reserveCapacity(edges.count)
        for g in groupSlot.values { merged[g] = [Edge?](repeating: nil, count: all.count) }
        let isGroup = s.nodes.map(\.isGroup)
        for e in edges {
            let a = slot[Int(e.a)], b = slot[Int(e.b)]
            if a == b { continue }
            let low = min(a, b), high = max(a, b), straight = a < b
            let there = straight ? e.forward : e.backward, back = straight ? e.backward : e.forward
            guard isGroup[Int(low)] || isGroup[Int(high)] else {
                plain.append(Edge(a: low, b: high, forward: there, backward: back, count: e.count))
                continue
            }
            let g = isGroup[Int(low)] ? low : high, other = Int(g == low ? high : low)
            let old = merged[g]![other]
            merged[g]![other] = Edge(a: low, b: high, forward: there || old?.forward == true, backward: back || old?.backward == true, count: e.count + (old?.count ?? 0))
        }
        s.edges = plain + merged.keys.sorted().flatMap { merged[$0]!.compactMap { $0 } }
        s.incidence = Incidence(nodes: s.nodes.count, edges: s.edges)
        return s
    }

    /// Отрицательный: с id страниц не пересекается. Раздел «прочие» (-1) – -2, первый раздел – -3.
    public static func groupId(_ section: Int) -> Int32 { Int32(-3 - section) }
}

extension GraphSnapshot {
    /// Индекс раздела по названию, -1 – «прочие».
    public func section(named name: String) -> Int? { ([-1] + sections.indices).first { sectionName($0) == name } }

    /// Места узлов (`moved` для `arranged`), когда свёрнутый раздел развернули. Если его группу перетащили, страницы раздела встают вокруг её нового
    /// места так же, как стояли вокруг прежнего.
    public func expanding(_ name: String, moved: [Int32: SIMD2<Double>]) -> [Int32: SIMD2<Double>] {
        var moved = moved
        guard let section = section(named: name), let at = moved.removeValue(forKey: Self.groupId(section)),
              let g = arranged(collapsed: [name], moved: moved).nodes.first(where: \.isGroup) else { return moved }
        for n in nodes where n.section == section { moved[n.pageId] = (moved[n.pageId] ?? SIMD2(n.x, n.y)) + at - SIMD2(g.x, g.y) }
        return moved
    }
}

/// Размер узла по весу (P-706-2). Вес на сайте расходится в десятки раз, и от корня из доли наибольшего веса
/// почти все узлы выходили одинаково мелкими. Поэтому шкала логарифмическая: от 5-го процентиля до наибольшего
/// веса, размах не меньше 8 раз – иначе на сайте с почти равными страницами разница была бы преувеличена.
/// Не помещаются – раскладка уменьшает все узлы одинаково (`scale`): крупный остаётся в 10 раз больше мелкого.
/// Раньше ужимался только наибольший радиус, и на сайте с большим меню размеров оставалось будто два.
public struct NodeSizes: Sendable {
    public static let minRadius = 3.0
    public static let maxRadius = 30.0
    var low = 1.0
    var range = log(8.0)
    /// Множитель раскладки.
    public var scale = 1.0

    public init(_ weights: [Double]) {
        let w = weights.filter { $0 > 0 }.sorted()
        guard let top = w.last else { return }
        low = w[w.count / 20]
        range = max(log(top / low), log(8))
    }

    /// Больше `maxRadius` – только у свёрнутых разделов: их вес – сумма.
    public func radius(_ weight: Double) -> Double {
        let t = max(0, log(max(weight, 1e-12) / low) / range)
        return scale * min(46, Self.minRadius + (Self.maxRadius - Self.minRadius) * t)
    }
}

public enum GraphLayout {
    /// Точек экрана на единицу раскладки, для которых считаются радиусы: окно графа высотой около 730 точек.
    public static let referenceScale = 330.0

    /// Цветов в легенде: больше на графе не различить.
    public static let maxSections = 7

    private static func segments(of url: URLComponents?) -> (parts: [String], slash: Bool) {
        guard let path = url?.percentEncodedPath else { return ([], true) }
        return (path.split(separator: "/", omittingEmptySubsequences: true).map { $0.removingPercentEncoding ?? String($0) }, path.hasSuffix("/"))
    }

    private static func folder(_ parts: ArraySlice<String>) -> String { parts.isEmpty ? "/" : "/" + parts.joined(separator: "/") + "/" }

    /// Сегментов в адресе раздела: у `/` – 0, у `/catalog/` – 1.
    static func level(_ root: String) -> Int { root.split(separator: "/").count }

    /// Раздел адреса – сегмент пути после `root`: `/catalog/phones` → `/catalog/`, главная и файлы в корне – `/`.
    /// Внутри `/catalog/`: `/catalog/phones/x1` → `/catalog/phones/`, а `/catalog/` и `/catalog/x1` – сам `/catalog/`.
    public static func section(of url: String, in root: String = "/") -> String { section(of: URLComponents(string: url), in: root) }
    static func section(of url: URLComponents?, in root: String) -> String {
        let (parts, slash) = segments(of: url), next = level(root) + 1
        return parts.count > next || (parts.count == next && slash) ? folder(parts[..<next]) : folder(parts[..<min(next - 1, parts.count)])
    }

    /// Раздел, внутри которого лежит `root`: у `/catalog/phones/` – `/catalog/`.
    public static func parent(of root: String) -> String { folder(root.split(separator: "/").map(String.init).dropLast()) }

    /// Связей больше – на графе вместо каждой рисуются общие линии между разделами. 60 тысяч линий – около 20 мс (замер
    /// 2026-12-20), это один кадр; дальше граф замирал бы при каждой смене масштаба, а линии сливались бы в серое пятно.
    static let maxLines = 60_000
    /// Больше на график не берётся и в режиме «Все».
    public static let maxNodes = 20_000

    /// Самые весомые `limit` страниц и рёбра между ними, с раскладкой. `root` – раздел, который показать вместо всего сайта:
    /// его подразделы тогда – острова со своими цветами.
    public static func snapshot(_ g: SiteGraph, limit: Int, root: String = "/", iterations: Int = 300) throws -> GraphSnapshot {
        var s = GraphSnapshot()
        s.total = g.nodes.count
        // Сироты на холст не идут: связей у них нет, раскладка унесла бы их к краю.
        let above = root == "/" ? nil : try g.sections(in: parent(of: root)), home = above?.names.firstIndex(of: root)
        func isCandidate(_ n: Int) -> Bool { !g.nodes[n].isOrphan && (above == nil || above.map { Int($0.of[n]) } == home) }
        var top: [Int] = []
        for n in g.byWeight where isCandidate(n) {
            s.available += 1
            if top.count < min(limit, maxNodes) { top.append(n) }
        }
        s.root = root
        s.limit = limit
        var slot = [Int32](repeating: -1, count: g.nodes.count)
        for (i, n) in top.enumerated() { slot[n] = Int32(i) }
        let c = try g.source.open(), urls = try top.map { try c.url(g.nodes[$0].id) }

        // Разделы: по сумме веса показанных страниц, в легенду – первые maxSections. Раздел из одной страницы – не раздел:
        // такие страницы (главная, контакты, корзина) стоят вместе, в «прочих».
        // Внутри раздела одиночные – это его собственные страницы, они под его именем.
        var names = urls.map { section(of: $0, in: root) }
        var sum: [String: Double] = [:], pagesIn = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        if root != "/" {
            for i in names.indices where pagesIn[names[i]] == 1 { names[i] = root }
            pagesIn = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        }
        for (i, n) in top.enumerated() where pagesIn[names[i], default: 0] > 1 || names[i] == root && root != "/" { sum[names[i], default: 0] += g.nodes[n].weight }
        s.sections = sum.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(maxSections).map(\.key)
        let sectionIndex = Dictionary(uniqueKeysWithValues: s.sections.enumerated().map { ($1, $0) })

        s.nodes = top.enumerated().map { i, n in
            let p = g.nodes[n]
            return GraphSnapshot.Node(pageId: p.id, url: URLNormalizer.display(urls[i]), section: sectionIndex[names[i]] ?? -1,
                                      weight: p.weight, rank: Int(p.rank), depth: p.depth < 0 ? nil : Int(p.depth))
        }
        s.sectionPages = s.nodes.reduce(into: [:]) { $0[$1.section, default: 0] += 1 }
        if s.sectionPages[-1] != nil {
            let all = try g.sections(in: root), hidden = s.nodes.indices.filter { s.nodes[$0].section < 0 && names[$0] != root }
            var pages = [Int](repeating: 0, count: all.names.count)
            for n in g.nodes.indices where isCandidate(n) { pages[Int(all.of[n])] += 1 }
            let own = Set(hidden.map { names[$0] }), whole = Set(all.names.indices.lazy.filter { pages[$0] > 1 && own.contains(all.names[$0]) }.map { all.names[$0] })
            for i in hidden where whole.contains(names[i]) { s.hiddenSections[s.nodes[i].pageId] = names[i] }
        }
        s.sizes = NodeSizes(s.nodes.map(\.weight))

        let slots = slot, shown = top, portion = 100
        s.edges = pairs(try Parallel.collect((top.count + portion - 1) / portion, g.source.open) { c, k, out in
            for n in shown[(k * portion)..<min(shown.count, (k + 1) * portion)] {
                var to: Set<Int32> = []
                try c.links(g.nodes[n].id..<g.nodes[n].id + 1) { l in if let t = g.followed(l, from: n), slots[t] >= 0 { to.insert(slots[t]) } }
                out.append(Array(to))
            }
        })
        s.incidence = GraphSnapshot.Incidence(nodes: s.nodes.count, edges: s.edges)
        s.isDense = s.edges.count > maxLines
        s.bundles = bundles(s)

        try Task.checkCancellation()
        arrange(&s, iterations: iterations)
        // Отменённая раскладка брошена на середине.
        try Task.checkCancellation()
        return s
    }

    /// Связи пар узлов по исходящим каждого: по возрастанию (a, b), a < b. «Вперёд» – ссылка a → b.
    static func pairs(_ outgoing: [[Int32]]) -> [GraphSnapshot.Edge] {
        let n = outgoing.count
        var start = [Int32](repeating: 0, count: n + 1)
        for list in outgoing { for j in list { start[Int(j) + 1] += 1 } }
        for i in 0..<n { start[i + 1] += start[i] }
        var fill = start, incoming = [Int32](repeating: 0, count: Int(start[n]))
        for (i, list) in outgoing.enumerated() { for j in list { incoming[Int(fill[Int(j)])] = Int32(i); fill[Int(j)] += 1 } }
        // Для каждого a – вторые концы b > a: 1 – есть ссылка a → b, 2 – b → a.
        var seen = [UInt8](repeating: 0, count: n), ends: [Int32] = [], edges: [GraphSnapshot.Edge] = []
        edges.reserveCapacity(incoming.count)
        for a in 0..<n {
            ends.removeAll(keepingCapacity: true)
            func mark(_ b: Int32, _ bit: UInt8) {
                guard Int(b) > a else { return }
                if seen[Int(b)] == 0 { ends.append(b) }
                seen[Int(b)] |= bit
            }
            for b in outgoing[a] { mark(b, 1) }
            for b in incoming[Int(start[a])..<Int(start[a + 1])] { mark(b, 2) }
            ends.sort()
            for b in ends {
                edges.append(GraphSnapshot.Edge(a: Int32(a), b: b, forward: seen[Int(b)] & 1 != 0, backward: seen[Int(b)] & 2 != 0))
                seen[Int(b)] = 0
            }
        }
        return edges
    }

    private static func bundles(_ s: GraphSnapshot) -> [GraphSnapshot.Bundle] {
        let side = s.sections.count + 1, section = s.nodes.map { $0.section + 1 }
        var count = [Int](repeating: 0, count: side * side)
        for e in s.edges {
            let a = section[Int(e.a)], b = section[Int(e.b)]
            if a != b { count[min(a, b) * side + max(a, b)] += (e.forward ? 1 : 0) + (e.backward ? 1 : 0) }
        }
        return count.indices.filter { count[$0] > 0 }.map { GraphSnapshot.Bundle(a: $0 / side - 1, b: $0 % side - 1, count: count[$0]) }
    }

    // MARK: Острова

    /// Группа внутри раздела – папка адреса от стольких страниц.
    static let minGroup = 3
    /// Подраздел, в котором показано столько страниц, делится дальше, по следующей папке. Поэтому групп и уровней тем
    /// больше, чем больше страниц на графе: в топ-500 хватает подразделов, на 20 000 видны и папки внутри них.
    static let splitFrom = 100
    /// Папок в одной группе не больше: остальные страницы стоят в ней россыпью.
    static let maxGroups = 60
    /// Во сколько раз раскладка шире, чем выше: окно графа вытянуто по горизонтали.
    static let aspect = 1.5
    /// Просвет между узлами соседних островов и место под подпись острова, в точках при `referenceScale`.
    static let clusterGap = 9.0

    /// Папка адреса: её страницы россыпью и папки внутри.
    private struct Folder {
        var name: String
        var level: Int
        var loose: [Int] = []
        var inner: [Folder] = []
        var members: [Int] { loose + inner.flatMap(\.members) }
    }

    /// Делит страницы папки `name` по следующему сегменту пути. `paths` – сегменты адресов всех узлов.
    private static func folder(_ name: String, _ members: [Int], level: Int, _ paths: [[String]]) -> Folder {
        var f = Folder(name: name, level: level)
        let depth = Self.level(name) + 1
        let inner = level > 0 && members.count < splitFrom ? [:]
            : Dictionary(grouping: members.filter { paths[$0].count >= depth }, by: { folder(paths[$0][..<depth]) })
        fill(&f, members, inner, paths)
        return f
    }

    /// Крупные папки – группами, мелочь и собственные страницы – россыпью. Папка, в которой лежит всё, не делит ничего:
    /// вместо неё – сразу то, что внутри.
    private static func fill(_ f: inout Folder, _ members: [Int], _ groups: [String: [Int]], _ paths: [[String]]) {
        if let only = groups.first(where: { $0.value.count == members.count }) {
            let deeper = folder(only.key, members, level: f.level, paths)
            (f.loose, f.inner) = (deeper.loose, deeper.inner)
            return
        }
        let chosen = groups.filter { $0.value.count >= minGroup }
            .sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key }.prefix(maxGroups)
        let taken = Set(chosen.flatMap(\.value))
        f.loose = members.filter { !taken.contains($0) }
        f.inner = chosen.map { folder($0.key, $0.value, level: f.level + 1, paths) }
    }

    /// Раскладка островами: страницы раздела стоят вместе, внутри раздела – подразделы, внутри крупных подразделов – их
    /// папки. Группы строятся заново по тем страницам, что показаны. Силовая раскладка на весь граф группы не показывает:
    /// сквозное меню связывает каждую страницу с каждой, и получается ровный круг. Поэтому она работает внутри острова –
    /// по всем ссылкам между его страницами, а острова встают вплотную, крупные – в середине.
    /// shortcut: папка без папок внутри (все товары в `/catalog/product/`) остаётся одним островом; делить её по ссылкам –
    /// когда понадобится.
    static func arrange(_ s: inout GraphSnapshot, iterations: Int) {
        let n = s.nodes.count
        guard n > 0 else { return }
        let radii = s.nodes.map { s.sizes.radius($0.weight) }, paths = s.nodes.map { segments(of: URLComponents(string: $0.url)).parts }
        let sections: [(section: Int, folder: Folder)] = Dictionary(grouping: s.nodes.indices, by: { s.nodes[$0].section }).sorted { $0.key < $1.key }.map { section, members in
            guard section < 0 else { return (section, folder(s.sectionName(section), members, level: 0, paths)) }
            // В «прочих» – разделы, которым не хватило цвета: у них свои острова, а одиночные страницы – россыпью.
            var rest = Folder(name: GraphSnapshot.otherSections, level: 0)
            let own = members.map { self.section(of: s.nodes[$0].url, in: s.root) }
            fill(&rest, members, Dictionary(grouping: members.indices.filter { own[$0] != s.root }, by: { own[$0] }).mapValues { $0.map { members[$0] } }, paths)
            return (section, rest)
        }
        // Ссылки внутри каждой россыпи.
        var leaves: [[Int]] = []
        func collect(_ f: Folder) { if !f.loose.isEmpty { leaves.append(f.loose) }; f.inner.forEach(collect) }
        sections.forEach { collect($0.folder) }
        var leafOf = [Int](repeating: 0, count: n), slot = leafOf
        for (l, leaf) in leaves.enumerated() { for (k, i) in leaf.enumerated() { (leafOf[i], slot[i]) = (l, k) } }
        var inner = [[GraphSnapshot.Edge]](repeating: [], count: leaves.count)
        for e in s.edges where leafOf[Int(e.a)] == leafOf[Int(e.b)] {
            inner[leafOf[Int(e.a)]].append(GraphSnapshot.Edge(a: Int32(slot[Int(e.a)]), b: Int32(slot[Int(e.b)])))
        }

        // Всё в точках, от середины своей группы. Группа ставит внутри себя россыпь и папки и сдвигает их целиком.
        var at = [SIMD2<Double>](repeating: .zero, count: n), clusters: [GraphSnapshot.Cluster] = []
        func place(_ f: Folder, _ section: Int) -> Double {
            var discs: [Double] = [], parts: [(members: [Int], clusters: Range<Int>)] = []
            if !f.loose.isEmpty {
                // Силовая раскладка, сжатая до площади узлов, и раздвижка.
                let r = f.loose.map { radii[$0] }, size = (r.reduce(0) { $0 + ($1 + 2) * ($1 + 2) } / 0.75).squareRoot() / referenceScale
                let spread = fitted(layout(count: r.count, edges: inner[leafOf[f.loose[0]]], iterations: iterations)).map { ($0.0 * size, $0.1 * size) }
                let p = separated(spread, radii: r.map { $0 + 1 }).map { SIMD2($0.0, $0.1) * referenceScale }, disc = enclosing(p, r)
                for (k, i) in f.loose.enumerated() { at[i] = p[k] - disc.center }
                discs.append(disc.radius + 2)
                parts.append((f.loose, 0..<0))
            }
            for child in f.inner {
                let from = clusters.count, radius = place(child, section), members = child.members
                clusters.append(.init(name: child.name, section: section, level: child.level, pages: members.count, radius: radius + 3))
                discs.append(radius + clusterGap)
                parts.append((members, from..<clusters.count))
            }
            let c = packed(discs), disc = enclosing(c, discs)
            for (k, part) in parts.enumerated() {
                let shift = c[k] - disc.center
                for i in part.members { at[i] += shift }
                for i in part.clusters { clusters[i].x += shift.x; clusters[i].y += shift.y }
            }
            return disc.radius
        }
        var ranges: [Range<Int>] = [], outer: [Double] = []
        for (section, f) in sections {
            let from = clusters.count, radius = place(f, section)
            clusters.append(.init(name: f.name, section: section, level: 0, pages: f.members.count, radius: radius + 3))
            ranges.append(from..<clusters.count)
            outer.append(radius + 3 + clusterGap)
        }
        let centers = packed(outer, aspect: aspect)
        let (low, high) = bounds(centers, outer)
        let middle = (low + high) / 2, half = (high - low) / 2
        let unit = max(half.y, half.x / aspect)
        s.halfWidth = max(1, half.x / unit)
        // Узлов мало – острова расходятся на всё окно, но сами узлы больше обычного не растут.
        s.sizes.scale = min(1, referenceScale / unit)
        for (k, (_, f)) in sections.enumerated() {
            let c = centers[k] - middle
            for i in f.members { (s.nodes[i].x, s.nodes[i].y) = ((c.x + at[i].x) / unit, (c.y + at[i].y) / unit) }
            for i in ranges[k] {
                (clusters[i].x, clusters[i].y, clusters[i].radius) = ((c.x + clusters[i].x) / unit, (c.y + clusters[i].y) / unit, clusters[i].radius / unit)
            }
        }
        s.clusters = clusters.count == 1 ? [] : clusters.enumerated().sorted { ($0.element.level, $0.offset) < ($1.element.level, $1.offset) }.map(\.element)
        for i in s.nodes.indices { s.nodes[i].radius = s.sizes.radius(s.nodes[i].weight) }
    }

    /// Наименьший круг вокруг кругов: середина шаг за шагом идёт к самому дальнему (Бадойу – Кларксон).
    static func enclosing(_ c: [SIMD2<Double>], _ r: [Double], steps: Int = 200) -> (center: SIMD2<Double>, radius: Double) {
        func reach(_ i: Int, _ m: SIMD2<Double>) -> Double { ((c[i] - m) * (c[i] - m)).sum().squareRoot() + r[i] }
        func radius(_ m: SIMD2<Double>) -> Double { c.indices.reduce(0) { max($0, reach($1, m)) } }
        var m = c.reduce(.zero, +) / Double(max(c.count, 1)), best = (center: m, radius: radius(m))
        for step in 1...steps {
            guard let far = c.indices.max(by: { reach($0, m) < reach($1, m) }) else { break }
            let d = c[far] - m, len = (d * d).sum().squareRoot()
            if len < 1e-9 { break }
            // К дальнему краю самого дальнего круга.
            m += d / len * (len + r[far]) / Double(step + 1)
            let now = radius(m)
            if now < best.radius { best = (m, now) }
        }
        return best
    }

    /// Границы набора кругов.
    private static func bounds(_ c: [SIMD2<Double>], _ r: [Double]) -> (low: SIMD2<Double>, high: SIMD2<Double>) {
        zip(c, r).reduce((SIMD2(repeating: .infinity), SIMD2(repeating: -.infinity))) { b, x in
            (pointwiseMin(b.0, x.0 - x.1), pointwiseMax(b.1, x.0 + x.1))
        }
    }

    /// Круги вплотную без наложений: от крупного к мелкому, каждый касается двух уже стоящих – там, где весь набор
    /// остаётся самым тесным: в круге или, если задан `aspect`, в прямоугольнике с такими сторонами.
    /// O(n⁴): рассчитано на десяток-другой кругов; когда их больше `tightest`, мелкие встают просто поближе к середине.
    private static let tightest = 16

    static func packed(_ r: [Double], aspect: Double? = nil) -> [SIMD2<Double>] {
        var c = [SIMD2<Double>](repeating: .zero, count: r.count), placed: [Int] = []
        for i in r.indices.sorted(by: { r[$0] != r[$1] ? r[$0] > r[$1] : $0 < $1 }) {
            defer { placed.append(i) }
            guard let first = placed.first else { continue }
            // Запасное место – справа от всех: годится всегда.
            let others = placed.map { c[$0] }, radii = placed.map { r[$0] } + [r[i]]
            func size(_ p: SIMD2<Double>) -> Double {
                if placed.count > tightest { return 0 }
                guard let aspect else { return enclosing(others + [p], radii, steps: 40).radius }
                let (low, high) = bounds(others + [p], radii)
                return max(high.y - low.y, (high.x - low.x) / aspect) / 2
            }
            var best = SIMD2(placed.map { c[$0].x + r[$0] }.max()! + r[i], c[first].y), cost = Double.infinity
            for (k, a) in placed.enumerated() {
                for b in placed[(k + 1)...] {
                    let d = c[b] - c[a], len = (d * d).sum().squareRoot(), ra = r[a] + r[i], rb = r[b] + r[i]
                    guard len > 0, len <= ra + rb else { continue }
                    let along = (ra * ra - rb * rb + len * len) / (2 * len), across = max(0, ra * ra - along * along).squareRoot()
                    for side in [across, -across] {
                        let p = c[a] + d / len * along + SIMD2(-d.y, d.x) / len * side
                        guard placed.allSatisfy({ j in
                            let g = p - c[j]
                            return (g * g).sum().squareRoot() >= r[i] + r[j] - 1e-6
                        }) else { continue }
                        // Одинаково тесно – ближе к первому, самому крупному.
                        let m = size(p) + 0.01 * ((p - c[first]) * (p - c[first])).sum().squareRoot()
                        if m < cost - 1e-9 { (best, cost) = (p, m) }
                    }
                }
            }
            c[i] = best
        }
        return c
    }

    /// Раздвигает узлы, которые закрывают друг друга: иначе крупные сходятся в центре в одно пятно, и ни веса
    /// внутри, ни самих узлов не видно. Радиусы – в точках при `referenceScale`. `around` – раздвигать только от этих
    /// узлов (nil – все пары), `pinned` – не двигать.
    static func separated(_ pos: [(Double, Double)], radii: [Double], around: [Int]? = nil, pinned: Set<Int> = [], passes: Int = 800) -> [(Double, Double)] {
        var p = pos.map { SIMD2($0.0, $0.1) }
        let r = radii.map { ($0 + 1) / referenceScale }
        /// Раздвигает пару, если она налезает. Крупный узел двигается меньше мелкого, закреплённый – никак.
        func part(_ i: Int, _ j: Int) -> Bool {
            let need = r[i] + r[j]
            var d = p[i] - p[j]
            if abs(d.x) >= need || abs(d.y) >= need { return false }
            var len = (d * d).sum().squareRoot()
            if len >= need { return false }
            if len < 1e-9 { d = SIMD2(Double((i * 7 + j) % 13 - 6), 1) * 1e-6; len = (d * d).sum().squareRoot() }
            let held = (pinned.contains(i), pinned.contains(j))
            if held == (true, true) { return false }
            let push = d / len * (need - len), share = held.0 ? 0 : held.1 ? 1 : r[j] * r[j] / (r[i] * r[i] + r[j] * r[j])
            p[i] += push * share
            p[j] -= push * (1 - share)
            return true
        }
        guard let around else {
            // Раздвижка тысяч узлов – секунды, и к отменённому расчёту они уже не нужны.
            for _ in 0..<passes where !Task.isCancelled {
                var touched = false
                for (i, j) in neighbours(p, r) where part(i, j) { touched = true }
                if !touched { break }
            }
            return p.map { ($0.x, $0.y) }
        }
        let centers = Set(around)
        for _ in 0..<passes {
            var touched = false
            for i in around {
                for j in p.indices where j != i && !(j < i && centers.contains(j)) && part(i, j) { touched = true }
            }
            if !touched { break }
        }
        return p.map { ($0.x, $0.y) }
    }

    /// Пары узлов, которые налезают друг на друга. Узлы одного размера (с точностью до двух раз) лежат в своей сетке,
    /// ячейка – с самый крупный из них: каждый смотрит только на соседние ячейки, а не на все остальные узлы.
    private static func neighbours(_ p: [SIMD2<Double>], _ r: [Double]) -> [(Int, Int)] {
        guard let smallest = r.min(), smallest > 0 else { return [] }
        let level = r.map { Int(log2($0 / smallest)) }
        struct Grid { var cell: Double; var low: SIMD2<Double>; var columns: Int; var rows: Int; var head: [Int32] }
        var grids: [Int: Grid] = [:], next = [Int32](repeating: -1, count: p.count)
        for (k, members) in Dictionary(grouping: p.indices, by: { level[$0] }) {
            let low = members.reduce(p[members[0]]) { pointwiseMin($0, p[$1]) }, high = members.reduce(p[members[0]]) { pointwiseMax($0, p[$1]) }
            let size = high - low, area = max(size.x, 1e-9) * max(size.y, 1e-9)
            // Узлы разбросаны редко – ячейки крупнее, чтобы пустых было не больше, чем узлов.
            let cell = max(2 * members.reduce(0) { max($0, r[$1]) }, (area / Double(4 * members.count)).squareRoot(), max(size.x, size.y) / 4096)
            var g = Grid(cell: cell, low: low, columns: Int(size.x / cell) + 1, rows: Int(size.y / cell) + 1, head: [])
            g.head = [Int32](repeating: -1, count: g.columns * g.rows)
            for i in members.reversed() {
                let q = (p[i] - low) / cell, c = Int(q.y) * g.columns + Int(q.x)
                next[i] = g.head[c]
                g.head[c] = Int32(i)
            }
            grids[k] = g
        }
        let order = grids.keys.sorted()
        var pairs: [(Int, Int)] = []
        for i in p.indices {
            for k in order where k <= level[i] {
                let g = grids[k]!, reach = r[i] + g.cell / 2
                let from = (p[i] - reach - g.low) / g.cell, to = (p[i] + reach - g.low) / g.cell
                guard to.x >= 0, to.y >= 0, from.x < Double(g.columns), from.y < Double(g.rows) else { continue }
                for row in Int(max(0, from.y))...min(g.rows - 1, Int(to.y)) {
                    for column in Int(max(0, from.x))...min(g.columns - 1, Int(to.x)) {
                        var j = g.head[row * g.columns + column]
                        while j >= 0 {
                            let other = Int(j)
                            j = next[other]
                            if other == i || (k == level[i] && other < i) { continue }
                            let d = p[i] - p[other], need = r[i] + r[other]
                            if (d * d).sum() < need * need { pairs.append((i, other)) }
                        }
                    }
                }
            }
        }
        return pairs
    }

    /// Вписывает раскладку в [-1, 1]. Страница с одной ссылкой улетает далеко от остальных, и ради неё весь граф
    /// сжимался бы в середину: дальше 1,3 расстояния, на котором лежат 90 % узлов, никто не стоит.
    static func fitted(_ pos: [(Double, Double)]) -> [(Double, Double)] {
        let d = pos.map { hypot($0.0, $0.1) }
        guard let last = d.sorted().dropFirst(d.count * 9 / 10).first, last > 0 else { return pos }
        let p = zip(pos, d).map { p, d in d > 1.3 * last ? (p.0 * 1.3 * last / d, p.1 * 1.3 * last / d) : p }
        let k = 0.95 / (p.map { max(abs($0.0), abs($0.1)) }.max() ?? 0.95)
        return p.map { ($0.0 * k, $0.1 * k) }
    }

    static func spiral(_ n: Int) -> (x: [Double], y: [Double]) {
        let golden = Double.pi * (3 - 5.0.squareRoot()), r = (0..<n).map { 0.9 * (Double($0) / Double(n)).squareRoot() }
        return (r.enumerated().map { $1 * cos(Double($0) * golden) }, r.enumerated().map { $1 * sin(Double($0) * golden) })
    }

    /// Силовая раскладка Фрюхтермана – Рейнгольда: узлы отталкиваются, связанные притягиваются, притяжение
    /// к центру держит несвязанные части рядом. На плотном графе (сквозное меню: у каждой страницы десятки связей)
    /// притяжение по рёбрам ослаблено по средней степени, иначе всё сжимается в точку. В конце раскладка
    /// вписывается в квадрат [-1, 1]. Начало – спираль по порядку узлов (самые весомые в центре), поэтому
    /// результат один и тот же при каждом расчёте. O(n²) на шаг: от `GPULayout.minNodes` узлов – на графических ядрах.
    public static func layout(count n: Int, edges: [GraphSnapshot.Edge], iterations: Int) -> [(Double, Double)] {
        guard n > 1 else { return Array(repeating: (0, 0), count: n) }
        var (x, y) = spiral(n)
        let k = (4.0 / Double(n)).squareRoot()  // площадь квадрата [-1, 1] – 4
        let attraction = min(1, 6 / max(1, 2 * Double(edges.count) / Double(n)))
        let gravity = 2.5
        func temperature(_ step: Int) -> Double { 0.1 * (1 - Double(step) / Double(iterations)) + 0.002 }
        let fast = n < GPULayout.minNodes ? nil
            : GPULayout.run(x: x, y: y, edges: edges, k: k, attraction: attraction, gravity: gravity, temperature: temperature, iterations: iterations)
        if let fast { (x, y) = fast }
        var dx = [Double](repeating: 0, count: n), dy = dx
        for step in 0..<(fast == nil ? iterations : 0) {
            let temperature = temperature(step)
            for i in 0..<n { dx[i] = -gravity * x[i]; dy[i] = -gravity * y[i] }
            for i in 0..<n {
                for j in (i + 1)..<n {
                    var ex = x[i] - x[j], ey = y[i] - y[j]
                    var d2 = ex * ex + ey * ey
                    if d2 < 1e-12 { ex = 1e-3 * Double((i * 7 + j) % 13 - 6); ey = 1e-3; d2 = ex * ex + ey * ey }
                    let f = k * k / d2
                    dx[i] += ex * f; dy[i] += ey * f
                    dx[j] -= ex * f; dy[j] -= ey * f
                }
            }
            for e in edges {
                let i = Int(e.a), j = Int(e.b)
                let ex = x[i] - x[j], ey = y[i] - y[j]
                let d = (ex * ex + ey * ey).squareRoot()
                let f = attraction * d / k
                dx[i] -= ex * f; dy[i] -= ey * f
                dx[j] += ex * f; dy[j] += ey * f
            }
            for i in 0..<n {
                let len = (dx[i] * dx[i] + dy[i] * dy[i]).squareRoot()
                guard len > 0 else { continue }
                let move = min(len, temperature)
                x[i] = min(1, max(-1, x[i] + dx[i] / len * move))
                y[i] = min(1, max(-1, y[i] + dy[i] / len * move))
            }
        }
        // Вписать: центр – в середину, самый дальний узел – на 0,95.
        let cx = x.reduce(0, +) / Double(n), cy = y.reduce(0, +) / Double(n)
        let r = zip(x, y).map { max(abs($0 - cx), abs($1 - cy)) }.max() ?? 0
        let scale = r > 1e-9 ? 0.95 / r : 1
        return zip(x, y).map { (($0 - cx) * scale, ($1 - cy) * scale) }
    }
}
