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

    public static func build(_ data: CrawlData, _ a: CrawlAnalysis) -> [LinkAdvice] {
        ContentGraph(data, a).map { build($0, data, a) } ?? []
    }

    static func build(_ c: ContentGraph, _ data: CrawlData, _ a: CrawlAnalysis) -> [LinkAdvice] {
        guard let pr = a.pageRank else { return [] }
        let g = pr.graph, t = data.config.thresholds, total = Double(max(g.nodeCount, 1))
        var r: [LinkAdvice] = []
        func pct(_ v: Double) -> String { String(format: "%.1f\u{00A0}%%", v * 100).decimalComma }
        func count(_ n: Int) -> String { "\(n)\u{00A0}стр." }
        func note(_ n: Int, _ text: String) -> PageNote {
            PageNote(pageId: g.pages[n], url: URLNormalizer.display(data.url(g.pages[n])), weight: pr.weight[n], note: text)
        }
        func metrics(_ n: Int) -> PageMetrics { a.metrics[g.pages[n]] ?? PageMetrics() }
        func byWeight(_ x: Int, _ y: Int) -> Bool { pr.weight[x] != pr.weight[y] ? pr.weight[x] > pr.weight[y] : x < y }
        func add(_ id: String, _ group: Group, _ title: String, _ value: String, _ fix: String, _ detail: String, share: Double = 0,
                 limit: Int = pageLimit, _ nodes: [Int], _ text: (Int) -> String) {
            r.append(LinkAdvice(id: id, group: group, title: title, value: value, fix: fix, detail: detail, share: share,
                                pages: nodes.prefix(limit).map { note($0, text($0)) }, total: nodes.count))
        }
        let indexable = c.nodes.indices.filter { metrics(c.nodes[$0]).indexability.isIndexable }
        let orphans = Set(a.issues[.orphanPages] ?? [])

        // 1. Мало веса. Донор – индексируемая страница того же раздела, с которой новая ссылка даст больше всего:
        // вес делится на число её ссылок вместе с новой.
        func gain(_ i: Int) -> Double { pr.weight[c.nodes[i]] / Double(g.outDegree[c.nodes[i]] + 1) }
        func best(_ list: [Int]) -> [Int] { Array(list.sorted { gain($0) != gain($1) ? gain($0) > gain($1) : $0 < $1 }.prefix(10)) }
        let donors = Dictionary(grouping: indexable, by: { c.section[$0] }).mapValues(best), common = best(indexable)
        let place = Dictionary(uniqueKeysWithValues: c.nodes.enumerated().map { ($1, $0) })
        func donor(_ n: Int) -> String {
            guard let i = place[n] else { return "" }
            let linked = Set(g.incoming(n))
            let found = ((donors[c.section[i]] ?? []) + common).first { $0 != i && !linked.contains(Int32(c.nodes[$0])) }
            return found.map { "добавьте ссылку с \(URLNormalizer.pathDisplay(URLNormalizer.display(data.url(g.pages[c.nodes[$0]])), origin: origin))" } ?? ""
        }
        let origin = data.startId.flatMap { CrawlScope.origin(of: data.url($0)) }.map(URLNormalizer.display) ?? ""
        func join(_ parts: [String]) -> String { parts.filter { !$0.isEmpty }.joined(separator: " · ") }
        let weak = indexable.map { c.nodes[$0] }.filter { n in
            let m = metrics(n)
            return pr.weight[n] < weakWeight && g.pages[n] != data.startId && !orphans.contains(g.pages[n])
                && (m.uniqueInlinks <= t.fewInlinksMax || (m.depth ?? .max) > t.maxClickDepth)
        }.sorted { byWeight($1, $0) }
        if !weak.isEmpty {
            add("weak", .starved, "Слабые страницы", count(weak.count), "Добавьте ссылки из того же раздела.",
                "Индексируемые страницы: вес меньше половины средней, входящих не больше \(t.fewInlinksMax) или глубина больше \(t.maxClickDepth) кликов. Самые слабые – сверху.", weak) { n in
                let m = metrics(n)
                return join(["входящих: \(m.uniqueInlinks)", m.depth.map { "глубина \($0)" } ?? "по ссылкам не найдена", donor(n)])
            }
        }
        let lost = orphans.compactMap { g.node(ofPage: $0) }.sorted()
        if !lost.isEmpty {
            add("orphans", .starved, "Сироты", count(lost.count), "Добавьте ссылку или уберите из sitemap.",
                "Есть в sitemap, но ни одна страница на них не ссылается. На графе их нет: связывать не с чем.", limit: orphanLimit, lost, donor)
        }

        // 2. Лишние среди самых весомых: до 20 страниц, на маленьком сайте – десятая часть, но не меньше пяти.
        let dead = (0..<g.nodeCount).filter { g.outDegree[$0] == 0 }
        let broken = dead.filter { n in data.page(g.pages[n]).map { $0.state == .failed || $0.statusCode >= 400 } ?? false }.sorted(by: byWeight)
        let order = (0..<g.nodeCount).sorted(by: byWeight).prefix(min(20, max(5, g.nodeCount / 10)))
        let start = data.startId.flatMap { g.node(forURL: $0) }
        let isBroken = Set(broken)
        let excess = order.filter { $0 != start && !isBroken.contains($0) && (!metrics($0).indexability.isIndexable || isService(data.url(g.pages[$0]))) }
        if !excess.isEmpty {
            let share = excess.reduce(0) { $0 + pr.weight[$1] } / total
            add("excess", .excess, "Ненужные в топ-\(order.count)", "\(count(excess.count)) · \(pct(share))", "Уберите из меню и подвала.",
                "Страницы с большим весом, которые не индексируются или похожи на служебные по адресу: корзина, вход, поиск.", share: share, excess) { n in
                let m = metrics(n)
                return "место \(pr.rank[n]), " + (m.indexability.isIndexable ? "служебная по адресу" : "не индексируется: \(m.indexability.shortTitle)")
            }
        }

        // 3. Потери веса: доля всего веса за шаг и страницы, которые теряют больше всего.
        func loss(_ id: String, _ title: String, _ fix: String, _ detail: String, _ share: Double, min: Double, _ count: (Int) -> Double, _ text: (Int) -> String) {
            guard share >= min else { return }
            var lostBy = [Double](repeating: 0, count: g.nodeCount)
            for n in lostBy.indices where g.outDegree[n] > 0 { lostBy[n] = pr.weight[n] * count(n) / Double(g.outDegree[n]) }
            let nodes = lostBy.indices.filter { lostBy[$0] > 0 }.sorted { lostBy[$0] != lostBy[$1] ? lostBy[$0] > lostBy[$1] : $0 < $1 }
            add(id, .wasted, title, "\(pct(share)) веса", fix, detail, share: share, nodes) { "\(text($0)), теряет \(pct(lostBy[$0] / total))" }
        }
        let brokenShare = broken.reduce(0) { $0 + pr.weight[$1] } / total
        if brokenShare >= minLoss {
            add("broken", .wasted, "Битые ссылки", "\(pct(brokenShare)) веса", "Исправьте или уберите ссылки.",
                "Вес, который уходит на адреса с кодом 4xx, 5xx или без ответа.", share: brokenShare, broken) { n in
                let p = data.page(g.pages[n])
                return "\(p?.state == .failed ? "нет ответа" : "код \(p?.statusCode ?? 0)"), входящих: \(metrics(n).uniqueInlinks)"
            }
        }
        loss("redirects", "Редиректы", "Поставьте прямые ссылки на конечные страницы.", "В расчёте каждый редирект забирает 10\u{00A0}% веса ссылки.", pr.leaks.redirects, min: minLoss,
             { g.outRedirectLoss[$0] }) { _ in "ссылается через редирект" }
        loss("nofollow", "Ссылки с nofollow", "Снимите nofollow или уберите ссылку.", "Nofollow на внутренней ссылке вес не сберегает: доля ссылки пропадает.", pr.leaks.nofollow, min: minLoss,
             { Double(g.outNofollow[$0]) }) { "ссылок с nofollow: \(g.outNofollow[$0])" }
        loss("notCrawled", "Адреса вне обхода", "Проверьте, что это за адреса.", "Адреса исключены настройками, не загружены или ведут в петлю.", pr.leaks.notCrawled, min: minLoss,
             { Double(g.outLost[$0]) }) { "таких ссылок: \(g.outLost[$0])" }
        loss("external", "Внешние ссылки", "Проверьте ссылки в шапке и подвале.", "Сквозная ссылка на другой сайт забирает долю веса у каждой страницы.", pr.leaks.external, min: minNaturalLoss,
             { Double(g.outExternal[$0]) }) { "внешних ссылок: \(g.outExternal[$0])" }
        // Ненужные в топе уже названы: вторая подсказка о тех же страницах с тем же советом не нужна.
        let skip = isBroken.union(excess)
        let ends = dead.filter { !skip.contains($0) }.sorted(by: byWeight)
        let endShare = ends.reduce(0) { $0 + pr.weight[$1] } / total
        if endShare >= minNaturalLoss {
            add("deadEnds", .wasted, "Страницы без ссылок", "\(pct(endShare)) веса", "Добавьте ссылки на раздел и соседние страницы.",
                "Исходящих ссылок нет, вес дальше не идёт. Файлы и закрытое в robots.txt лучше убрать из меню и подвала.", share: endShare, ends) { n in
                let p = data.page(g.pages[n])
                return p?.state == .blockedByRobots ? "закрыта в robots.txt" : p?.isContentPage == true ? "нет ссылок" : "не HTML"
            }
        }

        // 4. Связи разделов.
        var heads: [String: Int] = [:]
        for i in c.nodes.indices {
            // С параметрами – сортировка или фильтр раздела, а не его главная.
            guard let url = URLComponents(string: data.url(g.pages[c.nodes[i]])), url.query == nil else { continue }
            let parts = url.path.split(separator: "/")
            if parts.count == 1, heads["/\(parts[0])/"] == nil || url.path.hasSuffix("/") { heads["/\(parts[0])/"] = i }
        }
        let members = Dictionary(grouping: indexable, by: { c.section[$0] }).filter { $0.key != "/" && $0.value.count >= minSection }
        for (name, list) in members.sorted(by: { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key }) {
            if let head = heads[name] {
                let missing = list.filter { $0 != head && !c.outAll[$0].contains(Int32(head)) }
                if Double(missing.count) >= noHeadShare * Double(list.count) {
                    add("head \(name)", .sections, "\(name): нет ссылки на раздел", "\(missing.count) из \(count(list.count))",
                        "Добавьте хлебные крошки или ссылку на раздел.", "Страницы раздела, которые не ссылаются на его главную страницу.", missing.map { c.nodes[$0] }.sorted(by: byWeight)) { _ in "нет ссылки на \(name)" }
                }
            }
            // Ссылки на главную сайта (логотип, крошки) разделы не связывают.
            let set = Set(list)
            var inside = 0, outside = 0
            for i in list {
                for j in c.out[i] where Int(j) != c.root { if c.section[Int(j)] == name { inside += 1 } else { outside += 1 } }
                for j in c.incoming[i] where Int(j) != c.root && !set.contains(Int(j)) && c.section[Int(j)] != name { outside += 1 }
            }
            if members.count > 1, inside + outside >= minSection, Double(outside) < isolatedShare * Double(inside + outside) {
                add("isolated \(name)", .sections, "\(name): мало связей с другими", "\(outside) из \(inside + outside) ссылок",
                    "Добавьте ссылки на близкие темы в других разделах.", "Считаются ссылки вне меню. Если разделы разведены намеренно (силосы), оставьте как есть.", list.map { c.nodes[$0] }.sorted(by: byWeight)) { _ in "раздел \(name)" }
            }
        }
        // Потери – от большей к меньшей, в остальных группах порядок задан выше.
        return Group.allCases.flatMap { group in
            let items = r.filter { $0.group == group }
            return group == .wasted ? items.sorted { $0.share > $1.share } : items
        }
    }
}

/// Структура и подсказки одним проходом: граф ссылок вне меню у них общий.
public struct LinkInsight: Sendable {
    public var structure: SiteStructure
    public var advice: [LinkAdvice]

    public init?(_ data: CrawlData, _ a: CrawlAnalysis) {
        guard let g = ContentGraph(data, a) else { return nil }
        structure = SiteStructure.detect(g, data, a)
        advice = LinkAdvice.build(g, data, a)
    }
}
