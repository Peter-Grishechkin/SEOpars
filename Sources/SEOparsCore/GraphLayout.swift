import Foundation

// MARK: - Граф перелинковки (P-18)

/// Что рисует вкладка «Граф»: самые весомые страницы, ссылки между ними, разделы и сироты.
/// Всё берётся из анализа: вес и рёбра – из `CrawlAnalysis.pageRank`, глубина – из метрик,
/// свой обход графа здесь не считается. Сирот на графе нет – они в подсказках (`LinkAdvice`).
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
        /// Подраздел – второй сегмент пути внутри раздела.
        public var isSub: Bool
        public var pages: Int
        /// Центр и радиус в единицах раскладки.
        public var x = 0.0
        public var y = 0.0
        public var radius = 0.0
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
    public var sizes = NodeSizes([])
    /// Сначала разделы, потом подразделы. Пусто, если группа на графе одна.
    public var clusters: [Cluster] = []
    /// Половина ширины раскладки; половина высоты – 1.
    public var halfWidth = 1.0
    /// Страниц на графе в каждом разделе, -1 – «прочие». Раздел из одной страницы не сворачивается.
    public var sectionPages: [Int: Int] = [:]

    /// Входящие, исходящие и взаимные связи узла (взаимная – ни в одном из двух первых чисел).
    public func linkCounts(of node: Int) -> (incoming: Int, outgoing: Int, mutual: Int) {
        var r = (incoming: 0, outgoing: 0, mutual: 0)
        for e in edges where Int(e.a) == node || Int(e.b) == node {
            if e.forward && e.backward { r.mutual += 1 } else if e.forward == (Int(e.a) == node) { r.outgoing += 1 } else { r.incoming += 1 }
        }
        return r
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

        var merged: [SIMD2<Int32>: Edge] = [:]
        for e in edges {
            let a = slot[Int(e.a)], b = slot[Int(e.b)]
            if a == b { continue }
            let straight = a < b
            var m = merged[SIMD2(min(a, b), max(a, b))] ?? Edge(a: min(a, b), b: max(a, b), forward: false, backward: false, count: 0)
            m.forward = m.forward || (straight ? e.forward : e.backward)
            m.backward = m.backward || (straight ? e.backward : e.forward)
            m.count += e.count
            merged[SIMD2(m.a, m.b)] = m
        }
        s.edges = merged.values.sorted { $0.a != $1.a ? $0.a < $1.a : $0.b < $1.b }
        return s
    }

    /// Отрицательный: с id страниц не пересекается. Раздел «прочие» (-1) – -2, первый раздел – -3.
    public static func groupId(_ section: Int) -> Int32 { Int32(-3 - section) }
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

    /// Раздел адреса – первый сегмент пути: `/catalog/phones` → `/catalog/`, главная и файлы в корне – `/`.
    public static func section(of url: String) -> String {
        guard let path = URLComponents(string: url)?.percentEncodedPath else { return "/" }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 || path.hasSuffix("/"), let first = parts.first else { return "/" }
        let s = String(first)
        return "/" + (s.removingPercentEncoding ?? s) + "/"
    }

    /// Подраздел – два первых сегмента: `/catalog/phones/x1` и сама `/catalog/phones` → `/catalog/phones/`.
    static func subsection(of url: String) -> String? {
        guard let path = URLComponents(string: url)?.percentEncodedPath else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).prefix(2).map(String.init)
        return parts.count == 2 ? "/" + parts.map { $0.removingPercentEncoding ?? $0 }.joined(separator: "/") + "/" : nil
    }

    /// Самые весомые `limit` страниц и рёбра между ними, с раскладкой. nil – веса нет (режим списка URL).
    public static func snapshot(_ data: CrawlData, _ a: CrawlAnalysis, limit: Int, iterations: Int = 300) -> GraphSnapshot? {
        guard let pr = a.pageRank else { return nil }
        let g = pr.graph
        var s = GraphSnapshot()
        s.total = g.nodeCount
        // Сироты на холст не идут: связей у них нет, раскладка унесла бы их к краю.
        let orphanIds = Set(a.issues[.orphanPages] ?? [])
        let top = (0..<g.nodeCount).filter { !orphanIds.contains(g.pages[$0]) }
            .sorted { pr.weight[$0] != pr.weight[$1] ? pr.weight[$0] > pr.weight[$1] : g.pages[$0] < g.pages[$1] }.prefix(limit)
        var slot = [Int32](repeating: -1, count: g.nodeCount)
        for (i, n) in top.enumerated() { slot[n] = Int32(i) }

        // Разделы: по сумме веса показанных страниц, в легенду – первые maxSections. Раздел из одной страницы – не раздел:
        // такие страницы (главная, контакты, корзина) стоят вместе, в «прочих».
        let names = top.map { section(of: data.url(g.pages[$0])) }
        var sum: [String: Double] = [:]
        let pagesIn = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        for (i, n) in top.enumerated() where pagesIn[names[i], default: 0] > 1 { sum[names[i], default: 0] += pr.weight[n] }
        s.sections = sum.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(maxSections).map(\.key)
        let sectionIndex = Dictionary(uniqueKeysWithValues: s.sections.enumerated().map { ($1, $0) })

        func node(_ n: Int, section: String) -> GraphSnapshot.Node {
            let id = g.pages[n]
            return GraphSnapshot.Node(pageId: id, url: URLNormalizer.display(data.url(id)), section: sectionIndex[section] ?? -1,
                                      weight: pr.weight[n], rank: Int(pr.rank[n]), depth: a.metrics[id]?.depth)
        }
        s.nodes = top.enumerated().map { node($1, section: names[$0]) }
        s.sectionPages = s.nodes.reduce(into: [:]) { $0[$1.section, default: 0] += 1 }
        s.sizes = NodeSizes(s.nodes.map(\.weight))

        // Ссылка j → i: у пары (меньший, больший) «вперёд» – от меньшего к большему.
        var edges: [SIMD2<Int32>: GraphSnapshot.Edge] = [:]
        for (t, n) in top.enumerated() {
            let i = Int32(t)
            for src in g.incoming(n) where slot[Int(src)] >= 0 {
                let j = slot[Int(src)]
                let key = SIMD2(min(i, j), max(i, j))
                var e = edges[key] ?? GraphSnapshot.Edge(a: key.x, b: key.y, forward: false, backward: false)
                if j < i { e.forward = true } else { e.backward = true }
                edges[key] = e
            }
        }
        s.edges = edges.values.sorted { $0.a != $1.a ? $0.a < $1.a : $0.b < $1.b }

        arrange(&s, iterations: iterations)
        return s
    }

    // MARK: Острова

    /// Подраздел – от стольких страниц, и не больше стольких в разделе: остальные стоят в разделе россыпью.
    static let minSubsection = 3
    static let maxSubsections = 12
    /// Во сколько раз раскладка шире, чем выше: окно графа вытянуто по горизонтали.
    static let aspect = 1.5
    /// Просвет между узлами соседних островов и место под подпись острова, в точках при `referenceScale`.
    static let clusterGap = 9.0

    /// Раскладка островами: страницы раздела стоят вместе, внутри раздела – подразделы. Силовая раскладка на весь граф
    /// группы не показывает: сквозное меню связывает каждую страницу с каждой, и получается ровный круг. Поэтому она
    /// работает внутри острова – по всем ссылкам между его страницами, а острова встают вплотную, крупные – в середине.
    /// shortcut: раздел без подразделов в адресах (все товары в `/catalog/product/`) остаётся одним островом; делить
    /// его по ссылкам – когда понадобится.
    static func arrange(_ s: inout GraphSnapshot, iterations: Int) {
        let n = s.nodes.count
        guard n > 0 else { return }
        let radii = s.nodes.map { s.sizes.radius($0.weight) }
        // Раздел → его подразделы и страницы россыпью.
        struct Leaf { var name: String?; var members: [Int] }
        var leaves: [Leaf] = [], sections: [(section: Int, leaves: [Int])] = []
        for (section, members) in Dictionary(grouping: s.nodes.indices, by: { s.nodes[$0].section }).sorted(by: { $0.key < $1.key }) {
            let sub = members.map { section < 0 ? nil : subsection(of: s.nodes[$0].url) }
            let named = Dictionary(grouping: sub.indices.filter { sub[$0] != nil }, by: { sub[$0]! }).filter { $0.value.count >= minSubsection && $0.value.count < members.count }
                .sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key }.prefix(maxSubsections)
            let first = leaves.count
            leaves += named.map { Leaf(name: $0.key, members: $0.value.map { members[$0] }) }
            let taken = Set(named.flatMap { $0.value })
            let loose = members.indices.filter { !taken.contains($0) }.map { members[$0] }
            if !loose.isEmpty { leaves.append(Leaf(name: nil, members: loose)) }
            sections.append((section, Array(first..<leaves.count)))
        }
        var leafOf = [Int](repeating: 0, count: n), slot = leafOf
        for (l, leaf) in leaves.enumerated() { for (k, i) in leaf.members.enumerated() { (leafOf[i], slot[i]) = (l, k) } }
        var inner = [[GraphSnapshot.Edge]](repeating: [], count: leaves.count)
        for e in s.edges where leafOf[Int(e.a)] == leafOf[Int(e.b)] {
            inner[leafOf[Int(e.a)]].append(GraphSnapshot.Edge(a: Int32(slot[Int(e.a)]), b: Int32(slot[Int(e.b)])))
        }

        // Внутри острова: силовая раскладка, сжатая до площади узлов, и раздвижка. Всё в точках.
        var at = [SIMD2<Double>](repeating: .zero, count: n), leafRadius: [Double] = []
        for (l, leaf) in leaves.enumerated() {
            let r = leaf.members.map { radii[$0] }
            let size = (r.reduce(0) { $0 + ($1 + 2) * ($1 + 2) } / 0.75).squareRoot() / referenceScale
            let spread = fitted(layout(count: r.count, edges: inner[l], iterations: iterations)).map { ($0.0 * size, $0.1 * size) }
            let p = separated(spread, radii: r.map { $0 + 1 }).map { SIMD2($0.0, $0.1) * referenceScale }
            let disc = enclosing(p, r)
            leafRadius.append(disc.radius)
            for (k, i) in leaf.members.enumerated() { at[i] = p[k] - disc.center }
        }
        // Подразделы – в раздел, разделы – в граф.
        var leafAt = [SIMD2<Double>](repeating: .zero, count: leaves.count), sectionRadius: [Double] = []
        for (_, ls) in sections {
            let rs = ls.map { leafRadius[$0] + (leaves[$0].name == nil ? 2 : clusterGap) }
            let c = packed(rs)
            let disc = enclosing(c, rs)
            for (k, l) in ls.enumerated() { leafAt[l] = c[k] - disc.center }
            sectionRadius.append(disc.radius + 3)
        }
        let outer = sectionRadius.map { $0 + clusterGap }
        let centers = packed(outer, aspect: aspect)
        let (low, high) = bounds(centers, outer)
        let middle = (low + high) / 2, half = (high - low) / 2
        let unit = max(half.y, half.x / aspect)
        s.halfWidth = max(1, half.x / unit)
        // Узлов мало – острова расходятся на всё окно, но сами узлы больше обычного не растут.
        s.sizes.scale = min(1, referenceScale / unit)
        for (k, (section, ls)) in sections.enumerated() {
            let c = (centers[k] - middle) / unit
            for l in ls {
                let q = c + leafAt[l] / unit
                for i in leaves[l].members { (s.nodes[i].x, s.nodes[i].y) = (q.x + at[i].x / unit, q.y + at[i].y / unit) }
                guard let name = leaves[l].name else { continue }
                s.clusters.append(.init(name: name, section: section, isSub: true, pages: leaves[l].members.count, x: q.x, y: q.y, radius: (leafRadius[l] + 3) / unit))
            }
            s.clusters.append(.init(name: s.sectionName(section), section: section, isSub: false, pages: s.sectionPages[section, default: 0],
                                    x: c.x, y: c.y, radius: sectionRadius[k] / unit))
        }
        s.clusters = s.clusters.filter { !$0.isSub } + s.clusters.filter(\.isSub)
        if s.clusters.count == 1 { s.clusters = [] }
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
    /// O(n⁴): рассчитано на десяток-другой кругов.
    static func packed(_ r: [Double], aspect: Double? = nil) -> [SIMD2<Double>] {
        var c = [SIMD2<Double>](repeating: .zero, count: r.count), placed: [Int] = []
        for i in r.indices.sorted(by: { r[$0] != r[$1] ? r[$0] > r[$1] : $0 < $1 }) {
            defer { placed.append(i) }
            guard let first = placed.first else { continue }
            // Запасное место – справа от всех: годится всегда.
            let others = placed.map { c[$0] }, radii = placed.map { r[$0] } + [r[i]]
            func size(_ p: SIMD2<Double>) -> Double {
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
    static func separated(_ pos: [(Double, Double)], radii: [Double], around: [Int]? = nil, pinned: Set<Int> = [], passes: Int = 200) -> [(Double, Double)] {
        var p = pos.map { SIMD2($0.0, $0.1) }
        let r = radii.map { ($0 + 1) / referenceScale }
        let centers = Set(around ?? [])
        for _ in 0..<passes {
            var touched = false
            for i in around ?? Array(p.indices) {
                for j in (around == nil ? i + 1 : 0)..<max(p.count, i + 1) {
                    if around != nil, j == i || (j < i && centers.contains(j)) { continue }
                    let need = r[i] + r[j]
                    var d = p[i] - p[j]
                    if abs(d.x) >= need || abs(d.y) >= need { continue }
                    var len = (d * d).sum().squareRoot()
                    if len >= need { continue }
                    if len < 1e-9 { d = SIMD2(Double((i * 7 + j) % 13 - 6), 1) * 1e-6; len = (d * d).sum().squareRoot() }
                    // Крупный узел двигается меньше мелкого, закреплённый – никак.
                    let held = (pinned.contains(i), pinned.contains(j))
                    if held == (true, true) { continue }
                    let push = d / len * (need - len), share = held.0 ? 0 : held.1 ? 1 : r[j] / need
                    p[i] += push * share
                    p[j] -= push * (1 - share)
                    touched = true
                }
            }
            if !touched { break }
        }
        return p.map { ($0.x, $0.y) }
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

    /// Силовая раскладка Фрюхтермана – Рейнгольда: узлы отталкиваются, связанные притягиваются, притяжение
    /// к центру держит несвязанные части рядом. На плотном графе (сквозное меню: у каждой страницы десятки связей)
    /// притяжение по рёбрам ослаблено по средней степени, иначе всё сжимается в точку. В конце раскладка
    /// вписывается в квадрат [-1, 1]. Начало – спираль по порядку узлов (самые весомые в центре), поэтому
    /// результат один и тот же при каждом расчёте. O(n²) на шаг: рассчитано на сотни узлов.
    public static func layout(count n: Int, edges: [GraphSnapshot.Edge], iterations: Int) -> [(Double, Double)] {
        guard n > 1 else { return Array(repeating: (0, 0), count: n) }
        let golden = Double.pi * (3 - 5.0.squareRoot())
        var x = (0..<n).map { 0.9 * (Double($0) / Double(n)).squareRoot() * cos(Double($0) * golden) }
        var y = (0..<n).map { 0.9 * (Double($0) / Double(n)).squareRoot() * sin(Double($0) * golden) }
        let k = (4.0 / Double(n)).squareRoot()  // площадь квадрата [-1, 1] – 4
        let attraction = min(1, 6 / max(1, 2 * Double(edges.count) / Double(n)))
        let gravity = 2.5
        var dx = [Double](repeating: 0, count: n), dy = dx
        for step in 0..<iterations {
            let temperature = 0.1 * (1 - Double(step) / Double(iterations)) + 0.002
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
