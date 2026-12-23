import Foundation

// MARK: - Рекомендации по перелинковке (P-706-7)

/// Подсказка: название и значение, одно действие и страницы. Пороги – рабочие ориентиры, не правила поисковиков.
/// shortcut: пороги не выверены на реальных сайтах, поправить после проверки Петром (P-706).
public struct LinkAdvice: Sendable, Identifiable {
    /// Четыре группы выбрал Пётр 2026-12-20. Порядок – порядок показа: сначала то, что теряет вес у всего сайта.
    public enum Group: String, CaseIterable, Sendable {
        case wasted, excess, starved, sections
        public var title: String {
            switch self {
            case .wasted: "Потери веса"
            case .excess: "Лишний вес"
            case .starved: "Мало веса"
            case .sections: "Связи разделов"
            }
        }
    }

    public var id: String
    public var group: Group
    public var title: String
    /// Сколько: «8,7 % веса», «16 стр.».
    public var value: String
    /// Что сделать – одно действие.
    public var fix: String
    /// Что посчитано и по какому порогу: подсказка под мышью.
    public var detail: String
    /// Доля веса сайта: по ней стоят потери веса.
    public var share = 0.0
    /// Не больше `pageLimit` (сирот – `orphanLimit`), всего – `total`.
    public var pages: [PageNote]
    public var total: Int

    public static let pageLimit = 50
    public static let orphanLimit = 300
    /// Вес ниже этой доли средней страницы – «почти без веса».
    public static let weakWeight = 0.5
    /// Потери меньше этой доли всего веса не показываются. Внешние ссылки и страницы без ссылок – обычное дело, у них порог выше.
    public static let minLoss = 0.01
    public static let minNaturalLoss = 0.05
    /// Раздел меньше не проверяется; столько его страниц не ссылаются на главную раздела – подсказка.
    public static let minSection = 10
    public static let noHeadShare = 0.2
    /// Меньше этой доли ссылок вне меню идёт в другие разделы и обратно – раздел оторван.
    public static let isolatedShare = 0.02

    /// Служебные страницы по слову в адресе. shortcut: список – предположение, на реальных сайтах не выверен.
    static let serviceWords: Set<String> = [
        "cart", "basket", "korzina", "checkout", "order", "login", "signin", "auth", "vhod", "register", "registration", "signup",
        "registratsiya", "account", "personal", "profile", "cabinet", "lk", "wishlist", "favorites", "favourites", "izbrannoe", "compare", "sravnenie",
        "search", "poisk", "privacy", "policy", "politika", "confidentiality", "agreement", "soglashenie", "soglasie", "terms", "oferta",
        "cookie", "cookies", "корзина", "вход", "регистрация", "поиск", "избранное", "сравнение", "политика", "оферта", "соглашение",
    ]

    static func isService(_ url: String) -> Bool {
        guard let path = URLComponents(string: url)?.path else { return false }
        return path.lowercased().split(whereSeparator: { "/-_.".contains($0) }).contains { serviceWords.contains(String($0)) }
    }

    static func build(_ g: SiteGraph, _ f: LinkFacts) throws -> [LinkAdvice] {
        let nodes = g.nodes, t = g.thresholds, total = Double(max(nodes.count, 1)), c = try g.source.open()
        var r: [LinkAdvice] = []
        func pct(_ v: Double) -> String { String(format: "%.1f\u{00A0}%%", v * 100).decimalComma }
        func count(_ n: Int) -> String { "\(n)\u{00A0}стр." }
        func url(_ n: Int) throws -> String { try c.url(nodes[n].id) }
        func weight(_ list: [Int]) -> Double { list.reduce(0) { $0 + nodes[$1].weight } / total }
        /// `pages` – страницы в порядке показа; их может быть меньше, чем `total`: хватает первых `limit`.
        func add(_ id: String, _ group: Group, _ title: String, _ value: String, _ fix: String, _ detail: String, share: Double = 0,
                 limit: Int = pageLimit, _ pages: [Int], total: Int? = nil, _ text: (Int) throws -> String) throws {
            r.append(LinkAdvice(id: id, group: group, title: title, value: value, fix: fix, detail: detail, share: share, pages: try pages.prefix(limit).map {
                PageNote(pageId: nodes[$0].id, url: URLNormalizer.display(try url($0)), weight: nodes[$0].weight, note: try text($0))
            }, total: total ?? pages.count))
        }
        let indexable = f.pages.filter { nodes[$0].isIndexableContent }
        func section(_ n: Int) -> Int { Int(g.sections.of[n]) }

        // 1. Мало веса. Самые слабые – сверху.
        let weak = g.byWeight.reversed().filter { n in
            let p = nodes[n]
            return p.isIndexableContent && p.weight < weakWeight && p.id != g.startId && !p.isOrphan
                && (Int(p.uniqueInlinks) <= t.fewInlinksMax || p.depth < 0 || Int(p.depth) > t.maxClickDepth)
        }
        let lost = nodes.indices.filter { nodes[$0].isOrphan }
        // Донор – индексируемая страница того же раздела, с которой новая ссылка даст больше всего: вес делится на число её ссылок вместе с новой.
        // Нужны доноры только показанным страницам.
        func gain(_ n: Int) -> Double { nodes[n].weight / Double(nodes[n].outDegree + 1) }
        let shown = Set((weak.prefix(pageLimit) + lost.prefix(orphanLimit)).filter { nodes[$0].isContent }.map(section))
        let donors = Dictionary(grouping: indexable.filter { shown.contains(section($0)) }, by: section).mapValues { $0.largest(10, by: gain) }
        let common = shown.isEmpty ? [] : indexable.largest(10, by: gain)
        var links: [Int: Set<Int>] = [:]
        func isLinked(_ from: Int, to n: Int) throws -> Bool {
            if links[from] == nil {
                var to: Set<Int> = []
                try c.links(nodes[from].id..<nodes[from].id + 1) { l in if let t = g.followed(l, from: from) { to.insert(t) } }
                links[from] = to
            }
            return links[from]!.contains(n)
        }
        let origin = try g.startId.flatMap { CrawlScope.origin(of: try c.url($0)) }.map(URLNormalizer.display) ?? ""
        func donor(_ n: Int) throws -> String {
            guard nodes[n].isContent else { return "" }
            let found = try ((donors[section(n)] ?? []) + common).first { try $0 != n && !isLinked($0, to: n) }
            return try found.map { "добавьте ссылку с \(URLNormalizer.pathDisplay(URLNormalizer.display(try url($0)), origin: origin))" } ?? ""
        }
        func join(_ parts: [String]) -> String { parts.filter { !$0.isEmpty }.joined(separator: " · ") }
        if !weak.isEmpty {
            try add("weak", .starved, "Слабые страницы", count(weak.count), "Добавьте ссылки из того же раздела.",
                    "Индексируемые страницы: вес меньше половины средней, входящих не больше \(t.fewInlinksMax) или глубина больше \(t.maxClickDepth) кликов. Самые слабые – сверху.", weak) { n in
                join(["входящих: \(nodes[n].uniqueInlinks)", nodes[n].depth < 0 ? "по ссылкам не найдена" : "глубина \(nodes[n].depth)", try donor(n)])
            }
        }
        if !lost.isEmpty {
            try add("orphans", .starved, "Сироты", count(lost.count), "Добавьте ссылку или уберите из sitemap.",
                    "Есть в sitemap, но ни одна страница на них не ссылается. На графе их нет: связывать не с чем.", limit: orphanLimit, lost, donor)
        }

        // 2. Лишние среди самых весомых: до 20 страниц, на маленьком сайте – десятая часть, но не меньше пяти.
        func isBroken(_ n: Int) -> Bool { nodes[n].outDegree == 0 && (nodes[n].state == .failed || nodes[n].status >= 400) }
        let top = g.byWeight.prefix(min(20, max(5, nodes.count / 10))), start = g.startId.flatMap(g.node(forURL:))
        let excess = try top.filter { try $0 != start && !isBroken($0) && (!nodes[$0].indexability.isIndexable || isService(url($0))) }
        if !excess.isEmpty {
            let share = weight(excess)
            try add("excess", .excess, "Ненужные в топ-\(top.count)", "\(count(excess.count)) · \(pct(share))", "Уберите из меню и подвала.",
                    "Страницы с большим весом, которые не индексируются или похожи на служебные по адресу: корзина, вход, поиск.", share: share, excess) { n in
                let i = nodes[n].indexability
                return "место \(nodes[n].rank), " + (i.isIndexable ? "служебная по адресу" : "не индексируется: \(i.shortTitle)")
            }
        }

        // 3. Потери веса: доля всего веса за шаг и страницы, которые теряют больше всего.
        func loss(_ id: String, _ title: String, _ fix: String, _ detail: String, _ share: Double, min: Double, _ count: (LinkFacts.Loss) -> Double, _ text: (LinkFacts.Loss) -> String) throws {
            guard share >= min else { return }
            func lostBy(_ n: Int) -> Double { nodes[n].outDegree > 0 ? nodes[n].weight * count(f.losses[n]) / Double(nodes[n].outDegree) : 0 }
            let losing = nodes.indices.filter { lostBy($0) > 0 }
            try add(id, .wasted, title, "\(pct(share)) веса", fix, detail, share: share, losing.largest(pageLimit, by: lostBy), total: losing.count) {
                "\(text(f.losses[$0])), теряет \(pct(lostBy($0) / total))"
            }
        }
        let broken = g.byWeight.filter(isBroken), brokenShare = weight(broken)
        if brokenShare >= minLoss {
            try add("broken", .wasted, "Битые ссылки", "\(pct(brokenShare)) веса", "Исправьте или уберите ссылки.",
                    "Вес, который уходит на адреса с кодом 4xx, 5xx или без ответа.", share: brokenShare, broken) { n in
                "\(nodes[n].state == .failed ? "нет ответа" : "код \(nodes[n].status)"), входящих: \(nodes[n].uniqueInlinks)"
            }
        }
        try loss("redirects", "Редиректы", "Поставьте прямые ссылки на конечные страницы.", "В расчёте каждый редирект забирает 10\u{00A0}% веса ссылки.", g.leaks.redirects, min: minLoss,
                 { $0.redirects }) { _ in "ссылается через редирект" }
        try loss("nofollow", "Ссылки с nofollow", "Снимите nofollow или уберите ссылку.", "Nofollow на внутренней ссылке вес не сберегает: доля ссылки пропадает.", g.leaks.nofollow, min: minLoss,
                 { Double($0.nofollow) }) { "ссылок с nofollow: \($0.nofollow)" }
        try loss("notCrawled", "Адреса вне обхода", "Проверьте, что это за адреса.", "Адреса исключены настройками, не загружены или ведут в петлю.", g.leaks.notCrawled, min: minLoss,
                 { Double($0.lost) }) { "таких ссылок: \($0.lost)" }
        try loss("external", "Внешние ссылки", "Проверьте ссылки в шапке и подвале.", "Сквозная ссылка на другой сайт забирает долю веса у каждой страницы.", g.leaks.external, min: minNaturalLoss,
                 { Double($0.external) }) { "внешних ссылок: \($0.external)" }
        // Ненужные в топе уже названы: вторая подсказка о тех же страницах с тем же советом не нужна.
        let ends = g.byWeight.filter { nodes[$0].outDegree == 0 && !isBroken($0) && !excess.contains($0) }, endShare = weight(ends)
        if endShare >= minNaturalLoss {
            try add("deadEnds", .wasted, "Страницы без ссылок", "\(pct(endShare)) веса", "Добавьте ссылки на раздел и соседние страницы.",
                    "Исходящих ссылок нет, вес дальше не идёт. Файлы и закрытое в robots.txt лучше убрать из меню и подвала.", share: endShare, ends) { n in
                nodes[n].indexability == .blockedByRobots ? "закрыта в robots.txt" : nodes[n].isContent ? "нет ссылок" : "не HTML"
            }
        }

        // 4. Связи разделов.
        let names = g.sections.names
        func isMissing(_ n: Int) -> Bool { n != Int(g.sections.heads[section(n)]) && !f.linksToHead[n] }
        var size = [Int](repeating: 0, count: names.count), missing = size
        for n in indexable {
            size[section(n)] += 1
            if isMissing(n) { missing[section(n)] += 1 }
        }
        let members = names.indices.filter { names[$0] != "/" && size[$0] >= minSection }.sorted { size[$0] != size[$1] ? size[$0] > size[$1] : names[$0] < names[$1] }
        let headless = Set(members.filter { g.sections.heads[$0] >= 0 && Double(missing[$0]) >= noHeadShare * Double(size[$0]) })
        // Ссылки на главную сайта (логотип, крошки) разделы не связывают.
        let isolated = Set(members.filter { s in
            let all = f.inside[s] + f.outside[s]
            return members.count > 1 && all >= minSection && Double(f.outside[s]) < isolatedShare * Double(all)
        })
        var first: [Int: [Int]] = [:], firstMissing = first
        for n in g.byWeight where nodes[n].isIndexableContent {
            let s = section(n)
            if isolated.contains(s), first[s, default: []].count < pageLimit { first[s, default: []].append(n) }
            if headless.contains(s), isMissing(n), firstMissing[s, default: []].count < pageLimit { firstMissing[s, default: []].append(n) }
        }
        for s in members {
            let name = names[s]
            if headless.contains(s) {
                try add("head \(name)", .sections, "\(name): нет ссылки на раздел", "\(missing[s]) из \(count(size[s]))",
                        "Добавьте хлебные крошки или ссылку на раздел.", "Страницы раздела, которые не ссылаются на его главную страницу.", firstMissing[s] ?? [], total: missing[s]) { _ in "нет ссылки на \(name)" }
            }
            if isolated.contains(s) {
                try add("isolated \(name)", .sections, "\(name): мало связей с другими", "\(f.outside[s]) из \(f.inside[s] + f.outside[s]) ссылок",
                        "Добавьте ссылки на близкие темы в других разделах.", "Считаются ссылки вне меню. Если разделы разведены намеренно (силосы), оставьте как есть.", first[s] ?? [], total: size[s]) { _ in "раздел \(name)" }
            }
        }
        // Потери – от большей к меньшей, в остальных группах порядок задан выше.
        return Group.allCases.flatMap { group in
            let items = r.filter { $0.group == group }
            return group == .wasted ? items.sorted { $0.share > $1.share } : items
        }
    }
}

/// Структура и подсказки одним проходом: итоги по ссылкам (`LinkFacts`) у них общие.
public struct LinkInsight: Sendable {
    public var structure: SiteStructure
    public var advice: [LinkAdvice]

    /// Первый раз читает все ссылки, дальше – готовые итоги: после смены порогов (`SiteGraph.updated`) – десятые доли секунды.
    /// nil – нет страниц с кодом 200.
    public init?(_ g: SiteGraph) throws {
        guard let f = try g.facts() else { return nil }
        structure = try SiteStructure.detect(g, f)
        advice = try LinkAdvice.build(g, f)
    }
}
