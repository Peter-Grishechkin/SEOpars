import Foundation

// MARK: - Внутренний PageRank (P-18). Правила графа – docs/SPEC-2026-11-09.md, этап 2, «Внутренний PageRank».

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

    /// Потери одного узла с весом `pr`; `outDegree` – уникальных целей его ссылок, остальные числа – сколько из них вес не получают.
    mutating func add(_ pr: Double, outDegree: Int32, external: Int32, nofollow: Int32, lost: Int32, redirectLoss: Double) {
        let deg = Double(outDegree)
        guard deg > 0 else { deadEnds += pr; return }
        self.external += pr * Double(external) / deg
        self.nofollow += pr * Double(nofollow) / deg
        notCrawled += pr * Double(lost) / deg
        redirects += pr * redirectLoss / deg
    }
}

/// Куда уходит вес одной страницы: уникальные цели её ссылок. Правила склейки повторов – здесь, одни для `StoreAnalyzer`
/// и образца в тестах.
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

enum PageRank {
    static let damping = 0.85
    /// Доля веса, которую передаёт один шаг редиректа (решение Петра 2026-12-17: 90 %). Цепочка из двух – 81 %.
    static let redirectFactor = 0.9
    /// `redirectFactor` в степени 0…255: по ребру не считать степень на каждом шаге.
    static let hopFactor: [Double] = (0...255).map { pow(redirectFactor, Double($0)) }

    /// Степенной метод. Вес, который ушёл наружу, в nofollow, на незагруженные адреса, в тупики и потерян
    /// на редиректах, на каждом шаге раздаётся всем узлам поровну вместе с долей `1 - d`: сумма весов остаётся 1,
    /// и порядок страниц не зависит от числа тупиков. Рёбра хранит вызывающий: `gather` записывает в `next` (там нули) сумму долей, пришедших
    /// узлу по ссылкам: Σ `share[источник]` × 0,9 за каждый шаг редиректа. Если складывать по возрастанию источника, результат совпадает до бита.
    /// Возвращает вероятности (сумма – 1).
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
}
