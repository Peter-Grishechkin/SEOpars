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

extension Sequence<Int> {
    /// Первые `count` по убыванию `key`; равные – в том порядке, в каком шли.
    func largest(_ count: Int, by key: (Int) -> Double) -> [Int] {
        var top: [(i: Int, key: Double)] = []
        for i in self {
            let k = key(i)
            if top.count == count {
                if top.isEmpty || k <= top[count - 1].key { continue }
                top.removeLast()
            }
            top.insert((i, k), at: top.firstIndex { $0.key < k } ?? top.count)
        }
        return top.map(\.i)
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
            case .tree: "Дерево"
            case .silo: "Силосы"
            case .hub: "Хаб со спицами"
            case .mesh: "Сетка"
            case .linear: "Линейная"
            }
        }
        public var explanation: String {
            switch self {
            case .tree: "Ссылки идут от раздела к подразделу и странице и обратно."
            case .silo: "Страницы ссылаются внутри своего раздела и почти не ссылаются на другие."
            case .hub: "Вокруг главных страниц стоят спицы: они связаны с хабом, но почти не связаны между собой."
            case .mesh: "Страницы разных разделов ссылаются друг на друга без порядка."
            case .linear: "Страницы идут цепочкой: каждая ведёт к следующей."
            }
        }
    }

    public enum Depth: Sendable {
        case flat, medium, deep
        public var title: String {
            switch self {
            case .flat: "Плоская"
            case .medium: "Средняя"
            case .deep: "Глубокая"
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

    /// «Тип: Силосы», «Тип: Силосы + сетка», «Тип: Не определён».
    public var title: String {
        guard let kind else { return "Тип: Не определён" }
        return "Тип: " + kind.title + (second.map { " + " + $0.title.lowercased() } ?? "")
    }

    public var facts: [String] {
        guard pageCount > 0 else { return [] }
        func p(_ v: Double) -> String { String(format: "%.0f\u{00A0}%%", v * 100) }
        var r: [String] = []
        if let depth { r.append("Глубина: \(depth.title) · \(p(nearShare)) страниц в 2 кликах от главной") }
        r.append("Ссылок вне меню: " + String(format: "%.1f", linksPerPage).decimalComma + " на страницу")
        if linksPerPage >= Self.minLinksPerPage {
            r.append("Ссылки внутри разделов: \(p(withinSections))")
            r.append("Ссылки вверх и вниз по дереву: \(p(vertical))")
        }
        return r
    }

    static func detect(_ g: SiteGraph, _ f: LinkFacts) throws -> SiteStructure {
        var s = SiteStructure()
        let n = f.pages.count, nodes = g.nodes, c = try g.source.open()
        s.pageCount = n
        guard n >= minPages else {
            s.reason = "Мало данных: страниц с кодом 200 меньше \(minPages)."
            return s
        }

        func depth(_ i: Int) -> Int { nodes[i].depth < 0 ? .max : Int(nodes[i].depth) }
        s.nearShare = Double(f.pages.count { depth($0) <= 2 }) / Double(n)
        let far = Double(f.pages.count { depth($0) > g.thresholds.maxClickDepth }) / Double(n)
        s.depth = s.nearShare >= flatShare ? .flat : far >= deepShare ? .deep : .medium
        s.linksPerPage = Double(f.edgeCount) / Double(n)
        guard s.linksPerPage >= minLinksPerPage else {
            s.reason = "Сайт держится на меню: в тексте страницы почти не ссылаются друг на друга."
            return s
        }
        let edges = Double(f.edgeCount)
        s.vertical = Double(f.vertical) / edges
        s.withinSections = Double(f.within) / edges
        let across = 1 - s.vertical
        // Насколько ссылок внутри разделов больше, чем вышло бы случайно: модулярность по разделам, делённая
        // на наибольшую возможную. 0 – как случайно, 1 – все ссылки внутри разделов.
        let expected = f.from.indices.reduce(0) { $0 + Double(f.from[$1]) / edges * (Double(f.to[$1]) / edges) }
        var sizes = [Int](repeating: 0, count: g.sections.names.count)
        for i in f.pages { sizes[Int(g.sections.of[i])] += 1 }
        let real = sizes.filter { $0 >= 5 }
        let hasSections = real.count >= 2 && real.reduce(0, +) * 2 >= n
        let closed = hasSections && expected < 1 ? max(0, (s.withinSections - expected) / (1 - expected)) : 0

        func parent(_ i: Int) -> Int { Int(f.parent[i]) }
        let chain = Double(f.pages.count { parent($0) >= 0 && parent($0) != f.root && f.children[parent($0)] == 1 }) / Double(n)
        let others = n - f.hubs
        let reachedShare = Double(f.reached) / Double(n)
        s.scores = [
            .tree: s.vertical * reachedShare * (1 - chain) * (f.deepest >= 3 ? 1 : f.deepest == 2 ? 0.6 : 0.3),
            .silo: closed * across,
            .hub: others > 0 ? Double(f.spokes) / Double(others) * (f.deepest >= 3 ? 0.5 : 1) : 0,
            .mesh: across * (1 - closed) * min(1, s.linksPerPage / 2),
            .linear: chain * min(1, Double(f.deepest) / 10),
        ]
        let order = Kind.allCases.sorted { (s.scores[$0] ?? 0) > (s.scores[$1] ?? 0) }
        let best = s.scores[order[0]] ?? 0
        guard best >= minScore else {
            s.reason = "Ссылки в тексте не складываются ни в одну схему."
            return s
        }
        s.kind = order[0]
        if (s.scores[order[1]] ?? 0) >= best * mixShare { s.second = order[1] }

        // Страницы: на чём держится тип и что из него выбивается.
        func fill(_ keyTitle: String, _ key: [Int], by keyValue: (Int) -> Double, _ keyNote: (Int) -> String,
                  _ oddTitle: String, _ odd: [Int], by oddValue: (Int) -> Double, _ oddNote: (Int) -> String) throws {
            func notes(_ list: [Int], _ value: (Int) -> Double, _ note: (Int) -> String) throws -> [PageNote] {
                try list.largest(listLimit, by: value).map {
                    PageNote(pageId: nodes[$0].id, url: URLNormalizer.display(try c.url(nodes[$0].id)), weight: nodes[$0].weight, note: note($0))
                }
            }
            s.keyTitle = keyTitle
            s.key = try notes(key, keyValue, keyNote)
            s.oddTitle = oddTitle
            s.odd = try notes(odd, oddValue, oddNote)
            s.oddCount = odd.count
        }
        func weight(_ i: Int) -> Double { nodes[i].weight }
        switch order[0] {
        case .tree:
            try fill("Страницы-родители", f.pages.filter { f.children[$0] > 1 }, by: { Double(f.children[$0]) }, { "потомков: \(f.children[$0])" },
                     "Вне дерева", f.pages.filter { f.level[$0] < 0 }, by: weight, { _ in "по ссылкам из текста не дойти" })
        case .silo:
            var heads: [Int32: Int] = [:]
            for i in g.byWeight where nodes[i].isContent && sizes[Int(g.sections.of[i])] >= 5 && heads[g.sections.of[i]] == nil { heads[g.sections.of[i]] = i }
            func section(_ i: Int) -> Int { Int(g.sections.of[i]) }
            try fill("Главные страницы разделов", heads.values.sorted(), by: weight, { "раздел \(g.sections.names[section($0)]), страниц: \(sizes[section($0)])" },
                     "Связывают разделы", f.pages.filter { $0 != f.root && f.foreign[$0] > 0 }, by: { Double(f.foreign[$0]) }, { "ссылок с другими разделами: \(f.foreign[$0])" })
        case .hub:
            try fill("Хабы", f.pages.filter { f.spokesOf[$0] > 0 }, by: { Double(f.spokesOf[$0]) }, { "спиц: \(f.spokesOf[$0])" },
                     "Без ссылки на хаб", f.pages.filter { f.oneWay[$0] > 0 }, by: weight, { _ in "хаб ссылается на неё, а она на него – нет" })
        case .mesh:
            try fill("Больше всего связей", f.pages, by: { Double(f.neighbours[$0]) }, { "связана со страницами: \(f.neighbours[$0])" },
                     "Почти без связей", f.pages.filter { f.neighbours[$0] <= 1 }, by: weight, { "связей вне меню: \(f.neighbours[$0])" })
        case .linear:
            try fill("Начала цепочек", f.pages.filter { f.children[$0] == 1 && (parent($0) < 0 || parent($0) == f.root || f.children[parent($0)] != 1) }, by: weight,
                     { _ in "первая страница цепочки" },
                     "Самые далёкие страницы", f.pages.filter { Int(f.level[$0]) > g.thresholds.maxClickDepth }, by: { Double(f.level[$0]) }, { "шагов от главной: \(f.level[$0])" })
        }
        return s
    }
}
