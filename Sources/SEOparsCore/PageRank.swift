import Foundation

// MARK: - Внутренний PageRank (P-18)

/// Граф ссылок для расчёта веса. Узел – страница обхода, кроме редиректов: ссылка на редирект ведёт
/// к конечной странице цепочки. Рёбра хранятся по цели (CSR): входящие узла `t` –
/// `from[inStart[t] ..< inStart[t + 1]]`, пара источник–цель встречается один раз.
///
/// Правила графа – SPEC-2026-11-09.md, этап 2, «Внутренний PageRank».
public struct LinkGraph: Sendable {
    /// Узел → id страницы.
    public var pages: [Int32] = []
    /// id URL → узел, которому достаётся вес ссылки на этот URL; -1 – вес теряется.
    /// У редиректа – узел конечной страницы цепочки.
    var nodeOfURL: [Int32] = []
    public var inStart: [Int32] = [0]
    public var from: [Int32] = []
    /// Шагов редиректа на ребре `from[k]`: 0 – прямая ссылка, 1 – через один редирект. Ребро передаёт
    /// `PageRank.redirectFactor` в степени числа шагов.
    public var hops: [UInt8] = []
    /// Уникальных целей ссылок у узла, включая внешние, nofollow и незагруженные: на это число делится вес.
    public var outDegree: [Int32] = []
    /// Из них: внешних, внутренних с nofollow (sponsored, ugc), на адреса вне обхода.
    var outExternal: [Int32] = []
    var outNofollow: [Int32] = []
    var outLost: [Int32] = []
    /// Сумма потерь на редиректах по рёбрам узла: Σ (1 − 0,9^шагов).
    var outRedirectLoss: [Double] = []

    public var nodeCount: Int { pages.count }

    /// Доля, которую передаёт ребро `k` (индекс в `from`): 1 – прямая ссылка, 0,9 – через один редирект.
    public func factor(_ k: Int) -> Double { PageRank.hopFactor[Int(hops[k])] }

    /// Узел, который получает вес ссылки на URL `id`: сама страница или конец цепочки редиректов. nil – вес теряется.
    public func node(forURL id: Int32) -> Int? {
        let i = Int(id)
        guard i >= 0, i < nodeOfURL.count, nodeOfURL[i] >= 0 else { return nil }
        return Int(nodeOfURL[i])
    }

    /// Узел самой страницы (не через редирект).
    public func node(ofPage id: Int32) -> Int? {
        guard let n = node(forURL: id), pages[n] == id else { return nil }
        return n
    }

    public func incoming(_ node: Int) -> ArraySlice<Int32> {
        from[Int(inStart[node])..<Int(inStart[node + 1])]
    }
}

/// Куда уходит вес страниц за один шаг: доли от всего веса (сумма весов – 1).
/// Остальное (`passed`) передаётся по ссылкам без nofollow на страницы обхода.
public struct WeightLeaks: Sendable, Equatable, Codable {
    /// По ссылкам на другие сайты.
    public var external = 0.0
    /// По внутренним ссылкам с nofollow, sponsored или ugc (и со страниц с meta robots nofollow).
    public var nofollow = 0.0
    /// По ссылкам на адреса, которых нет в обходе: не загружены, исключены, редирект наружу или петля.
    public var notCrawled = 0.0
    /// У страниц без исходящих ссылок: ошибки, запреты robots.txt, файлы, тупики.
    public var deadEnds = 0.0
    /// На редиректах: 10 % доли ссылки за каждый шаг цепочки.
    public var redirects = 0.0

    public var passed: Double { max(0, 1 - external - nofollow - notCrawled - deadEnds - redirects) }

    /// Потери одного узла с весом `pr`; остальное – как у `LinkGraph.outDegree` и соседних полей.
    mutating func add(_ pr: Double, outDegree: Int32, external: Int32, nofollow: Int32, lost: Int32, redirectLoss: Double) {
        let deg = Double(outDegree)
        guard deg > 0 else { deadEnds += pr; return }
        self.external += pr * Double(external) / deg
        self.nofollow += pr * Double(nofollow) / deg
        notCrawled += pr * Double(lost) / deg
        redirects += pr * redirectLoss / deg
    }
}

/// Куда уходит вес одной страницы: уникальные цели её ссылок. Правила склейки повторов – здесь, одни для графа в памяти
/// (`PageRank.graph`) и для файла обхода (`StoreAnalyzer`).
struct OutTargets {
    enum Kind { case follow, nofollow, external, lost }
    struct Target {
        /// id URL, по которому склеиваются повторы: у ссылки на редирект – конечная страница цепочки.
        var key: Int32
        /// Узел, которому достаётся вес, -1 – никому.
        var node: Int32
        var kind: Kind
        var hops: UInt8
        /// Номер ссылки у того, кто добавлял.
        var tag: Int32
    }
    private var all: [Target] = []
    private var order: [UInt64] = []
    /// Уникальные цели по возрастанию `key`.
    private(set) var unique: [Target] = []
    private(set) var nofollow: Int32 = 0, external: Int32 = 0, lost: Int32 = 0
    /// Σ (1 − 0,9^шагов) по целям, которым вес передаётся.
    private(set) var redirectLoss = 0.0

    mutating func reset() {
        all.removeAll(keepingCapacity: true)
        unique.removeAll(keepingCapacity: true)
        (nofollow, external, lost, redirectLoss) = (0, 0, 0, 0)
    }

    mutating func add(_ t: Target) { all.append(t) }

    /// Склеивает повторы: вес идёт, если хоть одна из ссылок без nofollow, и по самой короткой из таких (прямая лучше,
    /// чем через редирект).
    mutating func finish() {
        order.removeAll(keepingCapacity: true)
        for (i, t) in all.enumerated() {
            let rank = t.kind == .follow ? UInt64(t.hops) : 256
            order.append(UInt64(UInt32(bitPattern: t.key)) << 32 | rank << 23 | UInt64(i))
        }
        order.sort()
        for o in order {
            let t = all[Int(o & 0x7f_ffff)]
            if unique.last?.key == t.key { continue }
            unique.append(t)
            switch t.kind {
            case .follow: redirectLoss += 1 - PageRank.hopFactor[Int(t.hops)]
            case .nofollow: nofollow += 1
            case .external: external += 1
            case .lost: lost += 1
            }
        }
    }
}

public struct PageRankResult: Sendable {
    public var graph: LinkGraph
    /// Вес узла: PageRank × число узлов. 1 – вес средней страницы.
    public var weight: [Double]
    /// Место узла по весу: 1 – самый большой вес, равные веса – одно место.
    public var rank: [Int32]
    public var iterations: Int
    public var leaks: WeightLeaks
}

/// Шкала, в которой вес показывается в окне и CSV (P-706-8). Считается и хранится он всегда в `average`.
public enum WeightScale: String, CaseIterable, Sendable {
    /// PageRank × число страниц: 1 – средняя страница.
    case average
    /// Сам PageRank: сумма весов всех страниц – 1.
    case sum

    public var title: String {
        switch self {
        case .average: "средняя = 1"
        case .sum: "сумма = 1"
        }
    }

    /// Заголовок колонки CSV: по файлу должно быть видно, в какой шкале число.
    public var columnTitle: String { self == .average ? "Вес" : "Вес (сумма 1)" }

    /// `weight` – в шкале `average`, `pages` – страниц в графе. Точность у шкал одна: тысячная доля веса средней
    /// страницы, поэтому у суммы 1 знаков больше (5 000 страниц – семь, средняя страница – 0.0002000).
    public func format(_ weight: Double, pages: Int) -> String {
        switch self {
        case .average: return PageRow.formatWeight(weight)
        case .sum:
            let n = Double(max(pages, 1))
            return String(format: "%.*f", 3 + Int(log10(n).rounded(.up)), weight / n)
        }
    }

    /// То же для окна – с запятой. В CSV запятую или точку ставит разделитель (`CSVDelimiter.decimal`).
    public func text(_ weight: Double, pages: Int) -> String { format(weight, pages: pages).decimalComma }

    /// Две значащие цифры – для числа внутри узла графа: «46», «1,3», «0,15», «0,00021».
    public func short(_ weight: Double, pages: Int) -> String {
        let v = self == .sum ? weight / Double(max(pages, 1)) : weight
        guard v > 0 else { return "0" }
        return String(format: "%.*f", max(0, 1 - Int(log10(v).rounded(.down))), v).decimalComma
    }
}

extension String {
    /// Число для окна: дробная часть – через запятую.
    public var decimalComma: String { replacingOccurrences(of: ".", with: ",") }
}

extension RelFlags {
    /// nofollow, sponsored и ugc веса не передают.
    var passesWeight: Bool { isDisjoint(with: [.nofollow, .sponsored, .ugc]) }
}

public enum PageRank {
    public static let damping = 0.85
    /// Доля веса, которую передаёт один шаг редиректа (решение Петра 2026-12-17: 90 %). Цепочка из двух – 81 %.
    public static let redirectFactor = 0.9
    /// `redirectFactor` в степени 0…255: по ребру не считать степень на каждом шаге.
    static let hopFactor: [Double] = (0...255).map { pow(redirectFactor, Double($0)) }

    /// Степенной метод. Вес, который ушёл наружу, в nofollow, на незагруженные адреса, в тупики и потерян
    /// на редиректах, на каждом шаге раздаётся всем узлам поровну вместе с долей `1 - d`: сумма весов остаётся 1,
    /// и порядок страниц не зависит от числа тупиков. `hops` – шаги редиректа по рёбрам `from` (пусто – все
    /// ссылки прямые). Возвращает вероятности (сумма – 1).
    public static func iterate(nodeCount n: Int, inStart: [Int32], from: [Int32], hops: [UInt8] = [], outDegree: [Int32],
                               damping d: Double = damping, tolerance: Double = 1e-9,
                               maxIterations: Int = 200) -> (pr: [Double], iterations: Int) {
        let hops = hops.isEmpty ? [UInt8](repeating: 0, count: from.count) : hops
        precondition(hops.count == from.count, "hops и from разной длины")
        return iterate(outDegree: outDegree, damping: d, tolerance: tolerance, maxIterations: maxIterations) { share, next in
            from.withUnsafeBufferPointer { src in
                inStart.withUnsafeBufferPointer { start in
                    hops.withUnsafeBufferPointer { hop in
                        hopFactor.withUnsafeBufferPointer { f in
                            for t in 0..<n {
                                var sum = 0.0
                                for k in Int(start[t])..<Int(start[t + 1]) { sum += share[Int(src[k])] * f[Int(hop[k])] }
                                next[t] = sum
                            }
                        }
                    }
                }
            }
        }
    }

    /// Тот же расчёт для любого хранения рёбер. `gather` записывает в `next` (там нули) сумму долей, пришедших узлу по ссылкам:
    /// Σ `share[источник]` × 0,9 за каждый шаг редиректа. Если складывать по возрастанию источника, результат совпадает до бита.
    static func iterate(outDegree: [Int32], damping d: Double = damping, tolerance: Double = 1e-9, maxIterations: Int = 200,
                        gather: (_ share: UnsafePointer<Double>, _ next: UnsafeMutablePointer<Double>) -> Void) -> (pr: [Double], iterations: Int) {
        let n = outDegree.count
        guard n > 0 else { return ([], 0) }
        var pr = [Double](repeating: 1 / Double(n), count: n)
        var next = [Double](repeating: 0, count: n)
        var share = [Double](repeating: 0, count: n)
        var iterations = 0
        while iterations < maxIterations {
            iterations += 1
            for s in 0..<n {
                share[s] = outDegree[s] > 0 ? pr[s] / Double(outDegree[s]) : 0
                next[s] = 0
            }
            gather(share, &next)
            var total = 0.0
            for t in 0..<n {
                next[t] *= d
                total += next[t]
            }
            let spread = (1 - total) / Double(n)
            var diff = 0.0
            for t in 0..<n {
                next[t] += spread
                diff += abs(next[t] - pr[t])
            }
            swap(&pr, &next)
            if diff < tolerance { break }
        }
        return (pr, iterations)
    }

    /// Строит граф по ссылкам обхода и считает вес. Нужны индексы ссылок и редиректы из анализа
    /// (`CrawlAnalyzer.analyze` вызывает это сам; отдельно – для замера в seopars-bench).
    public static func run(_ data: CrawlData, analysis a: CrawlAnalysis) -> PageRankResult {
        let g = graph(data, outlinks: a.outlinks, redirects: a.redirects)
        let n = g.nodeCount
        let (pr, iterations) = iterate(nodeCount: n, inStart: g.inStart, from: g.from, hops: g.hops, outDegree: g.outDegree)
        var leaks = WeightLeaks()
        for s in 0..<n {
            leaks.add(pr[s], outDegree: g.outDegree[s], external: g.outExternal[s], nofollow: g.outNofollow[s], lost: g.outLost[s],
                      redirectLoss: g.outRedirectLoss[s])
        }
        let weight = pr.map { $0 * Double(n) }
        return PageRankResult(graph: g, weight: weight, rank: ranks(weight), iterations: iterations, leaks: leaks)
    }

    /// Места по убыванию веса. Веса сравниваются с точностью 1e-9: у одинаково связанных страниц
    /// сумма может разойтись в последнем знаке из-за порядка сложения.
    static func ranks(_ weight: [Double]) -> [Int32] {
        let key = weight.map { ($0 * 1e9).rounded() }
        let order = key.indices.sorted { key[$0] > key[$1] }
        var rank = [Int32](repeating: 0, count: weight.count)
        for (pos, i) in order.enumerated() {
            rank[i] = pos > 0 && key[order[pos - 1]] == key[i] ? rank[order[pos - 1]] : Int32(pos + 1)
        }
        return rank
    }

    static func graph(_ data: CrawlData, outlinks: [Int32: [Int]], redirects: [Int32: RedirectInfo]) -> LinkGraph {
        var g = LinkGraph()
        let urlCount = max(data.urls.count, Int(data.pages.map(\.id).max() ?? -1) + 1)
        g.nodeOfURL = [Int32](repeating: -1, count: urlCount)
        for p in data.pages where !p.isRedirect {
            g.nodeOfURL[Int(p.id)] = Int32(g.pages.count)
            g.pages.append(p.id)
        }
        for p in data.pages where p.isRedirect {
            if let f = redirects[p.id]?.finalId, let n = g.node(forURL: f), g.pages[n] == f { g.nodeOfURL[Int(p.id)] = Int32(n) }
        }
        let n = g.pages.count
        g.outDegree = [Int32](repeating: 0, count: n)
        g.outExternal = g.outDegree
        g.outNofollow = g.outDegree
        g.outLost = g.outDegree
        g.outRedirectLoss = [Double](repeating: 0, count: n)

        var targets = OutTargets()
        var edgeTarget: [Int32] = [], edgeSource: [Int32] = [], edgeHops: [UInt8] = []
        let preset = data.config.userAgentPreset
        for s in 0..<n {
            let pid = g.pages[s]
            guard let indices = outlinks[pid], let page = data.page(pid) else { continue }
            let pageNofollow = CrawlAnalyzer.hasNofollow(page, preset: preset)
            targets.reset()
            for i in indices {
                let l = data.links[i]
                guard l.kind == .anchor || l.kind == .image, l.target != pid else { continue }
                let follow = !pageNofollow && l.rel.passesWeight
                if l.external {
                    targets.add(.init(key: l.target, node: -1, kind: .external, hops: 0, tag: 0))
                } else if let t = g.node(forURL: l.target) {
                    if t == s { continue }  // ссылка на себя через редирект
                    let hops = g.pages[t] == l.target ? 0 : UInt8(min(255, max(1, redirects[l.target]?.hops ?? 1)))
                    targets.add(.init(key: g.pages[t], node: Int32(t), kind: follow ? .follow : .nofollow, hops: hops, tag: 0))
                } else {
                    targets.add(.init(key: l.target, node: -1, kind: .lost, hops: 0, tag: 0))
                }
            }
            targets.finish()
            g.outDegree[s] = Int32(targets.unique.count)
            (g.outNofollow[s], g.outExternal[s], g.outLost[s], g.outRedirectLoss[s]) = (targets.nofollow, targets.external, targets.lost, targets.redirectLoss)
            for t in targets.unique where t.kind == .follow {
                edgeTarget.append(t.node)
                edgeSource.append(Int32(s))
                edgeHops.append(t.hops)
            }
        }

        // Рёбра по цели: подсчёт, затем раскладка.
        var start = [Int32](repeating: 0, count: n + 1)
        for t in edgeTarget { start[Int(t) + 1] += 1 }
        for t in 0..<n { start[t + 1] += start[t] }
        var fill = start
        var from = [Int32](repeating: 0, count: edgeTarget.count)
        var hops = [UInt8](repeating: 0, count: edgeTarget.count)
        for (i, t) in edgeTarget.enumerated() {
            let k = Int(fill[Int(t)])
            from[k] = edgeSource[i]
            hops[k] = edgeHops[i]
            fill[Int(t)] += 1
        }
        g.inStart = start
        g.from = from
        g.hops = hops
        return g
    }
}
