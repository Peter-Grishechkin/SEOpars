import Foundation

// MARK: - Тип структуры сайта (P-706-3)

/// Страница в списке под выводом: адрес, вес и короткая пометка, почему она здесь.
public struct PageNote: Sendable, Identifiable, Equatable {
    public var id: Int32 { pageId }
    public var pageId: Int32
    public var url: String
    public var weight: Double?
    public var note: String
}

/// Ссылки вне меню между HTML-страницами с кодом 200: по ним судят о схеме перелинковки. Сквозные ссылки есть на
/// каждой странице, и с ними любой сайт с меню – «сетка».
struct ContentGraph {
    /// Узел → узел `LinkGraph`.
    var nodes: [Int] = []
    var section: [String] = []
    /// Исходящие: уникальные цели без nofollow, редиректы – к конечной странице.
    var out: [[Int32]] = []
    var incoming: [[Int32]] = []
    /// Все цели узла, включая меню, шапку и подвал.
    var outAll: [[Int32]] = []
    /// Стартовая страница, а если её нет среди страниц с кодом 200 – самая весомая.
    var root = 0
    var edgeCount = 0

    /// Ссылка вне меню, шапки и подвала по разметке, но на адрес, куда ссылается больше этой доли страниц, –
    /// тоже сквозная. Проверяется только для зоны «не определено»: у хаба в тексте ссылки от всех спиц – норма.
    static let sitewideShare = 0.5

    init?(_ data: CrawlData, _ a: CrawlAnalysis) {
        guard let pr = a.pageRank else { return nil }
        let g = pr.graph, preset = data.config.userAgentPreset
        var slot = [Int32](repeating: -1, count: g.nodeCount)
        for n in 0..<g.nodeCount where data.page(g.pages[n])?.isContentPage == true {
            slot[n] = Int32(nodes.count)
            nodes.append(n)
            section.append(GraphLayout.section(of: data.url(g.pages[n])))
        }
        let count = nodes.count
        guard count > 0 else { return nil }
        root = data.startId.flatMap { g.node(forURL: $0) }.map { Int(slot[$0]) } ?? -1
        if root < 0 { root = nodes.indices.max { pr.weight[nodes[$0]] < pr.weight[nodes[$1]] } ?? 0 }

        /// Ссылки узла без nofollow: цель и зона.
        func links(_ i: Int) -> [(to: Int32, zone: LinkZone)] {
            let id = g.pages[nodes[i]]
            guard let page = data.page(id), !CrawlAnalyzer.hasNofollow(page, preset: preset) else { return [] }
            return (a.outlinks[id] ?? []).compactMap { k in
                let l = data.links[k]
                guard l.kind == .anchor || l.kind == .image, !l.external, l.rel.isDisjoint(with: [.nofollow, .sponsored, .ugc]),
                      let t = g.node(forURL: l.target), slot[t] >= 0, Int(slot[t]) != i else { return nil }
                return (slot[t], l.zone)
            }
        }
        var stamp = [Int32](repeating: -1, count: count), unzoned = [Int32](repeating: 0, count: count)
        for i in 0..<count {
            for l in links(i) where l.zone == .other && stamp[Int(l.to)] != Int32(i) {
                stamp[Int(l.to)] = Int32(i)
                unzoned[Int(l.to)] += 1
            }
        }
        let limit = Double(count) * Self.sitewideShare
        out = Array(repeating: [], count: count)
        outAll = out
        incoming = out
        var seen = [Int32](repeating: -1, count: count), seenAll = seen
        for i in 0..<count {
            for l in links(i) {
                let t = Int(l.to)
                if seenAll[t] != Int32(i) { seenAll[t] = Int32(i); outAll[i].append(l.to) }
                if [.nav, .header, .footer].contains(l.zone) || (l.zone == .other && Double(unzoned[t]) > limit) { continue }
                if seen[t] != Int32(i) {
                    seen[t] = Int32(i)
                    out[i].append(l.to)
                    incoming[t].append(Int32(i))
                    edgeCount += 1
                }
            }
        }
    }
}

/// На что похожа структура сайта: схема ссылок вне меню и отдельно – глубина. Глубина накладывается на любую схему,
/// поэтому «плоская» – не отдельный тип. Определения типов – по открытым источникам, числовых порогов для схем
/// у них нет: пороги здесь – рабочие ориентиры (SPEC, этап 2, «Тип структуры сайта»).
/// shortcut: пороги и веса оценок не выверены на реальных сайтах, поправить после проверки Петром (P-706).
public struct SiteStructure: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case tree, silo, hub, mesh, linear
        public var title: String {
            switch self {
            case .tree: "дерево"
            case .silo: "силосы"
            case .hub: "хаб со спицами"
            case .mesh: "сетка"
            case .linear: "линейная"
            }
        }
        public var explanation: String {
            switch self {
            case .tree: "Ссылки в тексте идут в основном от родителя к потомку и обратно: раздел → подраздел → страница."
            case .silo: "Страницы раздела ссылаются друг на друга, на другие разделы – почти нет."
            case .hub: "Несколько главных страниц и спицы вокруг: спицы связаны со своим хабом в обе стороны, а между собой – мало."
            case .mesh: "Страницы разных разделов ссылаются друг на друга без заданного порядка."
            case .linear: "Страницы идут цепочкой: каждая ведёт к следующей."
            }
        }
    }

    public enum Depth: Sendable {
        case flat, medium, deep
        public var title: String {
            switch self {
            case .flat: "плоская"
            case .medium: "средняя"
            case .deep: "глубокая"
            }
        }
    }

    /// Страниц с кодом 200, по которым судим.
    public var pageCount = 0
    /// Самый похожий тип и второй, если он почти так же похож. nil – тип не определить, причина – в `reason`.
    public var kind: Kind?
    public var second: Kind?
    public var reason = ""
    public var depth: Depth?
    /// Оценка каждого типа от 0 до 1.
    public var scores: [Kind: Double] = [:]
    /// Ссылок вне меню на страницу.
    public var linksPerPage = 0.0
    /// Доля ссылок вне меню внутри своего раздела.
    public var withinSections = 0.0
    /// Доля ссылок вне меню между предком и потомком.
    public var vertical = 0.0
    /// Доля страниц не дальше двух кликов от стартовой.
    public var nearShare = 0.0
    /// На чём структура держится, и страницы, которые из неё выбиваются: список и сколько их всего.
    public var keyTitle = ""
    public var key: [PageNote] = []
    public var oddTitle = ""
    public var odd: [PageNote] = []
    public var oddCount = 0

    /// Меньше страниц – о типе судить рано.
    public static let minPages = 10
    /// Меньше ссылок вне меню на страницу – схемы в тексте нет, сайт держится на меню.
    public static let minLinksPerPage = 0.5
    /// Плоская – почти все страницы не дальше двух кликов от главной (так её описывает Sitebulb, «почти все» – 90 %).
    public static let flatShare = 0.9
    /// Глубокая – столько страниц дальше порога «глубокие страницы» (3 клика) или не найдены по ссылкам.
    public static let deepShare = 0.2
    /// Ниже – тип не выражен; второй тип не слабее этой доли первого – структура смешанная.
    static let minScore = 0.3
    static let mixShare = 0.75
    static let listLimit = 20

    /// «Похоже на силосы», «Смешанная: силосы и сетка», «Тип не определить».
    public var title: String {
        guard let kind else { return "Тип не определить" }
        return second.map { "Смешанная: \(kind.title) и \($0.title)" } ?? "Похоже на тип «\(kind.title)»"
    }

    public var facts: [String] {
        guard pageCount > 0 else { return [] }
        func p(_ v: Double) -> String { String(format: "%.0f\u{00A0}%%", v * 100) }
        var r: [String] = []
        if let depth { r.append("По глубине \(depth.title): \(p(nearShare)) страниц не дальше 2 кликов") }
        r.append(String(format: "Ссылок вне меню на страницу: %.1f", linksPerPage))
        if linksPerPage >= Self.minLinksPerPage {
            r.append("Внутри своего раздела: \(p(withinSections)) этих ссылок")
            r.append("Между родителем и потомком: \(p(vertical))")
        }
        return r
    }

    /// nil – режим списка URL или нет страниц с кодом 200.
    public static func detect(_ data: CrawlData, _ a: CrawlAnalysis) -> SiteStructure? {
        ContentGraph(data, a).map { detect($0, data, a) }
    }

    static func detect(_ g: ContentGraph, _ data: CrawlData, _ a: CrawlAnalysis) -> SiteStructure {
        var s = SiteStructure()
        let n = g.nodes.count, pr = a.pageRank, pages = pr?.graph.pages ?? []
        s.pageCount = n
        func id(_ i: Int) -> Int32 { pages[g.nodes[i]] }
        func weight(_ i: Int) -> Double { pr?.weight[g.nodes[i]] ?? 0 }
        func note(_ i: Int, _ text: String) -> PageNote {
            PageNote(pageId: id(i), url: URLNormalizer.display(data.url(id(i))), weight: weight(i), note: text)
        }
        guard n >= minPages else {
            s.reason = "Страниц с кодом 200 меньше \(minPages)."
            return s
        }

        let depths = (0..<n).map { a.metrics[id($0)]?.depth }
        s.nearShare = Double(depths.filter { ($0 ?? .max) <= 2 }.count) / Double(n)
        let far = Double(depths.filter { ($0 ?? .max) > data.config.thresholds.maxClickDepth }.count) / Double(n)
        s.depth = s.nearShare >= flatShare ? .flat : far >= deepShare ? .deep : .medium
        s.linksPerPage = Double(g.edgeCount) / Double(n)
        guard s.linksPerPage >= minLinksPerPage else {
            s.reason = "Вне меню, шапки и подвала страницы почти не ссылаются друг на друга: сайт держится на меню."
            return s
        }
        let edges = Double(g.edgeCount)

        // Дерево обхода в ширину: от главной – по всем её ссылкам (в меню – корни разделов), дальше – вне меню.
        var parent = [Int](repeating: -1, count: n), level = parent, children = [Int](repeating: 0, count: n)
        var queue = [g.root]
        level[g.root] = 0
        var head = 0
        while head < queue.count {
            let i = queue[head]
            head += 1
            for t in (i == g.root ? g.outAll[i] : g.out[i]) where level[Int(t)] < 0 {
                level[Int(t)] = level[i] + 1
                parent[Int(t)] = i
                children[i] += 1
                queue.append(Int(t))
            }
        }
        func isAncestor(_ u: Int, of v: Int) -> Bool {
            guard level[u] >= 0, level[v] > level[u] else { return false }
            if u == g.root { return true }
            var x = v
            while level[x] > level[u] { x = parent[x] }
            return x == u
        }
        var vertical = 0, within = 0
        var outOf: [String: Double] = [:], into: [String: Double] = [:]
        var foreign = [Int](repeating: 0, count: n)
        for i in 0..<n {
            for t in g.out[i] {
                let j = Int(t)
                if isAncestor(i, of: j) || isAncestor(j, of: i) { vertical += 1 }
                if g.section[i] == g.section[j] { within += 1 } else { foreign[i] += 1; foreign[j] += 1 }
                outOf[g.section[i], default: 0] += 1 / edges
                into[g.section[j], default: 0] += 1 / edges
            }
        }
        s.vertical = Double(vertical) / edges
        s.withinSections = Double(within) / edges
        let across = 1 - s.vertical
        // Насколько ссылок внутри разделов больше, чем вышло бы случайно: модулярность по разделам, делённая
        // на наибольшую возможную. 0 – как случайно, 1 – все ссылки внутри разделов.
        let expected = outOf.reduce(0) { $0 + $1.value * (into[$1.key] ?? 0) }
        let sizes = Dictionary(grouping: g.section.indices, by: { g.section[$0] }).mapValues(\.count)
        let real = sizes.filter { $0.value >= 5 }
        let hasSections = real.count >= 2 && real.values.reduce(0, +) * 2 >= n
        let closed = hasSections && expected < 1 ? max(0, (s.withinSections - expected) / (1 - expected)) : 0

        let reached = level.filter { $0 >= 0 }.sorted()
        let deepest = reached[min(reached.count - 1, reached.count * 9 / 10)]
        let chain = Double((0..<n).filter { parent[$0] >= 0 && parent[$0] != g.root && children[parent[$0]] == 1 }.count) / Double(n)

        // Хаб – у кого соседей намного больше обычного. Спица – связана с хабом в обе стороны, и хабы –
        // больше половины её соседей.
        let neighbours = (0..<n).map { Set(g.out[$0]).union(g.incoming[$0]) }
        let median = neighbours.map(\.count).sorted()[n / 2]
        let isHub = neighbours.map { $0.count >= max(5, 4 * median) }
        var spokesOf = [Int](repeating: 0, count: n), oneWay = spokesOf
        var spokes = 0
        for i in 0..<n where !isHub[i] {
            let hubs = neighbours[i].filter { isHub[Int($0)] }
            let mutual = hubs.filter { h in g.out[i].contains(h) && g.out[Int(h)].contains(Int32(i)) }
            for h in hubs { if mutual.contains(h) { spokesOf[Int(h)] += 1 } else if !g.out[i].contains(h) { oneWay[i] += 1 } }
            if !mutual.isEmpty, hubs.count * 2 > neighbours[i].count { spokes += 1 }
        }
        let others = n - isHub.filter { $0 }.count

        let reachedShare = Double(reached.count) / Double(n)
        s.scores = [
            .tree: s.vertical * reachedShare * (1 - chain) * (deepest >= 3 ? 1 : deepest == 2 ? 0.6 : 0.3),
            .silo: closed * across,
            .hub: others > 0 ? Double(spokes) / Double(others) * (deepest >= 3 ? 0.5 : 1) : 0,
            .mesh: across * (1 - closed) * min(1, s.linksPerPage / 2),
            .linear: chain * min(1, Double(deepest) / 10),
        ]
        let order = Kind.allCases.sorted { (s.scores[$0] ?? 0) > (s.scores[$1] ?? 0) }
        let best = s.scores[order[0]] ?? 0
        guard best >= minScore else {
            s.reason = "Ни одна схема не выражена: ссылки вне меню не складываются в дерево, разделы или хабы."
            return s
        }
        s.kind = order[0]
        if (s.scores[order[1]] ?? 0) >= best * mixShare { s.second = order[1] }

        // Страницы: на чём держится тип и что из него выбивается.
        func top(_ list: [Int], by key: (Int) -> Double) -> [Int] {
            list.map { ($0, key($0)) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }.map(\.0)
        }
        func fill(_ keyTitle: String, _ key: [Int], _ keyNote: (Int) -> String, _ oddTitle: String, _ odd: [Int], _ oddNote: (Int) -> String) {
            s.keyTitle = keyTitle
            s.key = key.prefix(listLimit).map { note($0, keyNote($0)) }
            s.oddTitle = oddTitle
            s.odd = odd.prefix(listLimit).map { note($0, oddNote($0)) }
            s.oddCount = odd.count
        }
        let all = Array(0..<n)
        switch order[0] {
        case .tree:
            fill("Узлы дерева", top(all.filter { children[$0] > 1 }) { Double(children[$0]) }, { "потомков: \(children[$0])" },
                 "Вне дерева: по ссылкам из текста не дойти", top(all.filter { level[$0] < 0 }, by: weight), { _ in "ведёт только меню или ничего" })
        case .silo:
            let heads = real.keys.compactMap { name in top(all.filter { g.section[$0] == name }, by: weight).first }
            fill("Опорные страницы разделов", top(heads, by: weight), { "раздел \(g.section[$0]), страниц: \(sizes[g.section[$0]] ?? 0)" },
                 "Связывают разделы между собой", top(all.filter { $0 != g.root && foreign[$0] > 0 }) { Double(foreign[$0]) }, { "ссылок с другими разделами: \(foreign[$0])" })
        case .hub:
            fill("Хабы", top(all.filter { spokesOf[$0] > 0 }) { Double(spokesOf[$0]) }, { "спиц: \(spokesOf[$0])" },
                 "Не ссылаются на свой хаб", top(all.filter { oneWay[$0] > 0 }, by: weight), { _ in "хаб ссылается на неё, а она на него – нет" })
        case .mesh:
            fill("Больше всего связей", top(all) { Double(neighbours[$0].count) }, { "связана со страницами: \(neighbours[$0].count)" },
                 "Почти не связаны с остальными", top(all.filter { neighbours[$0].count <= 1 }, by: weight), { "связей вне меню: \(neighbours[$0].count)" })
        case .linear:
            fill("Начала цепочек", top(all.filter { children[$0] == 1 && (parent[$0] < 0 || parent[$0] == g.root || children[parent[$0]] != 1) }, by: weight), { _ in "первая страница цепочки" },
                 "Самые далёкие страницы цепочек", top(all.filter { level[$0] > data.config.thresholds.maxClickDepth }) { Double(level[$0]) }, { "шагов от главной: \(level[$0])" })
        }
        return s
    }
}
