import Foundation

// MARK: - Граф перелинковки (P-18)

/// Что рисует вкладка «Граф»: самые весомые страницы, ссылки между ними, разделы и сироты.
/// Всё берётся из анализа: вес и рёбра – из `CrawlAnalysis.pageRank`, глубина – из метрик,
/// сироты – из проверки «Сирота», свой обход графа здесь не считается.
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
        /// Положение после раскладки, примерно в квадрате [-1, 1].
        public var x = 0.0
        public var y = 0.0
    }

    public struct Edge: Sendable, Hashable {
        public var a: Int32
        public var b: Int32
    }

    /// Свой у каждого расчёта: по нему вью понимает, что граф не менялся, и не перерисовывает связи.
    public var id = UUID()
    public var nodes: [Node] = []
    /// Пары узлов `nodes` без направления: связь есть, если хоть одна из страниц ссылается на другую без nofollow.
    public var edges: [Edge] = []
    /// Разделы легенды по убыванию суммарного веса страниц на графе.
    public var sections: [String] = []
    /// Сироты (есть в sitemap, входящих ссылок нет): в раскладке у них нет связей, вью показывает их отдельно.
    public var orphans: [Node] = []
    /// Страниц с весом всего.
    public var total = 0
    public var leaks = WeightLeaks()
}

public enum GraphLayout {
    /// Цветов в легенде: больше на графе не различить.
    public static let maxSections = 8

    /// Раздел адреса – первый сегмент пути: `/catalog/phones` → `/catalog/`, главная и файлы в корне – `/`.
    public static func section(of url: String) -> String {
        guard let path = URLComponents(string: url)?.percentEncodedPath else { return "/" }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 || path.hasSuffix("/"), let first = parts.first else { return "/" }
        let s = String(first)
        return "/" + (s.removingPercentEncoding ?? s) + "/"
    }

    /// Самые весомые `limit` страниц и рёбра между ними, с раскладкой. nil – веса нет (режим списка URL).
    public static func snapshot(_ data: CrawlData, _ a: CrawlAnalysis, limit: Int, iterations: Int = 300) -> GraphSnapshot? {
        guard let pr = a.pageRank else { return nil }
        let g = pr.graph
        var s = GraphSnapshot()
        s.total = g.nodeCount
        s.leaks = pr.leaks
        // Сироты на холст не идут: связей у них нет, раскладка унесла бы их к краю. Они – отдельной полосой.
        let orphanIds = Set(a.issues[.orphanPages] ?? [])
        let top = (0..<g.nodeCount).filter { !orphanIds.contains(g.pages[$0]) }
            .sorted { pr.weight[$0] != pr.weight[$1] ? pr.weight[$0] > pr.weight[$1] : g.pages[$0] < g.pages[$1] }.prefix(limit)
        var slot = [Int32](repeating: -1, count: g.nodeCount)
        for (i, n) in top.enumerated() { slot[n] = Int32(i) }

        // Разделы: по сумме веса показанных страниц, в легенду – первые maxSections.
        let names = top.map { section(of: data.url(g.pages[$0])) }
        var sum: [String: Double] = [:]
        for (i, n) in top.enumerated() { sum[names[i], default: 0] += pr.weight[n] }
        s.sections = sum.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(maxSections).map(\.key)
        let sectionIndex = Dictionary(uniqueKeysWithValues: s.sections.enumerated().map { ($1, $0) })

        func node(_ n: Int, section: String) -> GraphSnapshot.Node {
            let id = g.pages[n]
            return GraphSnapshot.Node(pageId: id, url: URLNormalizer.display(data.url(id)), section: sectionIndex[section] ?? -1,
                                      weight: pr.weight[n], rank: Int(pr.rank[n]), depth: a.metrics[id]?.depth)
        }
        s.nodes = top.enumerated().map { node($1, section: names[$0]) }

        var edges = Set<GraphSnapshot.Edge>()
        for (i, t) in top.enumerated() {
            for src in g.incoming(t) where slot[Int(src)] >= 0 {
                let j = slot[Int(src)]
                edges.insert(GraphSnapshot.Edge(a: min(Int32(i), j), b: max(Int32(i), j)))
            }
        }
        s.edges = edges.sorted { $0.a != $1.a ? $0.a < $1.a : $0.b < $1.b }

        let pos = layout(count: s.nodes.count, edges: s.edges, iterations: iterations)
        for i in s.nodes.indices { (s.nodes[i].x, s.nodes[i].y) = pos[i] }

        s.orphans = orphanIds.compactMap { id in
            g.node(ofPage: id).map { node($0, section: section(of: data.url(id))) }
        }.sorted { $0.url < $1.url }
        return s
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
