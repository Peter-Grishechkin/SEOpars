import Foundation
@testable import SEOparsCore

// Прежний анализ, по обходу в памяти: образец, с которым сверяется рабочий движок – `StoreAnalyzer`. Правила страницы, индексируемость, цепочки,
// склейка целей для веса и поиск почти дублей у них общие, из ядра; своё здесь – откуда берутся данные. Сверяют `StoreAnalyzerTests.check`
// и, на настоящем обходе, `RealCrawlTests`. Новая проверка по ссылкам, дублям или sitemap добавляется и сюда, и в `StoreAnalyzer`.

// MARK: - Анализ

struct CrawlAnalysis: Sendable {
    var metrics: [Int32: PageMetrics] = [:]
    var issues: [IssueID: [Int32]] = [:]
    var redirects: [Int32: RedirectInfo] = [:]
    /// Все canonical страницы (HTML и заголовок Link) после нормализации, по порядку.
    var canonicalTargets: [Int32: [Int32]] = [:]
    /// Индексы ссылок в `CrawlData.links` по цели и по источнику.
    var inlinks: [Int32: [Int]] = [:]
    var outlinks: [Int32: [Int]] = [:]
    var linkCount = 0
    var pageCount = 0
    /// Граф ссылок и вес страниц (P-18). nil – режим списка URL.
    var pageRank: PageRankResult?

    init() {}
    static let empty = CrawlAnalysis()
}

extension CrawlAnalyzer {
    static func analyze(_ data: CrawlData) -> CrawlAnalysis {
        var a = CrawlAnalysis()
        let t = data.config.thresholds
        a.linkCount = data.links.count
        a.pageCount = data.pages.count
        for p in data.pages { a.metrics[p.id] = PageMetrics() }

        // 1. Ссылки: индексы, входящие/исходящие, битые.
        var uniqueSources: [Int32: Set<Int32>] = [:]
        var adjacency: [Int32: [Int32]] = [:]
        /// Цели hreflang по странице-источнику.
        var hreflangTargets: [Int32: [Int32]] = [:]
        /// № 102: цели, на которые есть хоть одна внутренняя ссылка без nofollow с другой страницы,
        /// и страницы, у которых есть внутренняя ссылка на другую страницу (ссылка на себя тупик не отменяет).
        var followedTargets: Set<Int32> = []
        var linksToOthers: Set<Int32> = []
        /// Проверки по отдельным ссылкам (P-12, P-747-11, P-747-12): что нужно от каждого адреса, разобранные анкоры, итог по страницам.
        let linkChecks = LinkChecks(t)
        let addresses = data.urls.map(LinkChecks.Address.init)
        func address(_ id: Int32) -> LinkChecks.Address { addresses.indices.contains(Int(id)) ? addresses[Int(id)] : LinkChecks.Address("") }
        var anchors = LinkChecks.KnownAnchors()
        var linkIssues: [Int32: LinkChecks.Mask] = [:]
        for (i, l) in data.links.enumerated() {
            a.outlinks[l.source, default: []].append(i)
            a.inlinks[l.target, default: []].append(i)
            switch l.kind {
            case .canonical:
                if a.metrics[l.source]?.canonicalTarget == nil { a.metrics[l.source]?.canonicalTarget = l.target }
                a.canonicalTargets[l.source, default: []].append(l.target)
                continue
            case .redirect:
                if !l.external { adjacency[l.source, default: []].append(l.target) }
                continue
            case .hreflang:
                hreflangTargets[l.source, default: []].append(l.target)
                continue
            case .anchor, .image:
                break
            }
            let found = linkChecks.mask(l, source: address(l.source), target: address(l.target), &anchors)
            if found != 0 { linkIssues[l.source, default: 0] |= found }
            if l.external {
                a.metrics[l.source]?.outExternal += 1
                continue
            }
            a.metrics[l.source]?.outInternal += 1
            adjacency[l.source, default: []].append(l.target)
            if l.rel.contains(.nofollow) { a.metrics[l.source]?.nofollowOutlinks += 1 }
            if l.target != l.source {
                a.metrics[l.target]?.inlinks += 1
                uniqueSources[l.target, default: []].insert(l.source)
                linksToOthers.insert(l.source)
                if !l.rel.contains(.nofollow) { followedTargets.insert(l.target) }
            }
            if let target = data.page(l.target) {
                if target.response.isBroken { a.metrics[l.source]?.brokenOutlinks += 1 }
                else if target.isRedirect { a.metrics[l.source]?.redirectOutlinks += 1 }
            }
        }
        for (id, set) in uniqueSources { a.metrics[id]?.uniqueInlinks = set.count }

        // 2. Глубина: кратчайший путь по ссылкам от стартовой страницы.
        if data.config.mode == .spider, let start = data.startId {
            var depth: [Int32: Int] = [start: 0]
            var queue = [start]
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                // Идём дальше только от загруженных страниц.
                guard data.pageIndex[cur] != nil, let d = depth[cur] else { continue }
                for next in adjacency[cur] ?? [] where depth[next] == nil {
                    depth[next] = d + 1
                    queue.append(next)
                }
            }
            for (id, d) in depth where a.metrics[id] != nil { a.metrics[id]?.depth = d }
        }

        // 3. Редиректы: конечная точка и число шагов.
        for p in data.pages where p.isRedirect {
            let end = followRedirects(from: p.id, next: { data.page($0)?.redirectTo.flatMap { data.page($0) == nil ? nil : $0 } },
                                      isRedirect: { data.page($0)?.isRedirect == true })
            let cur = data.page(end.last) ?? p
            let finalURL = cur.isRedirect ? (cur.redirectURL ?? cur.url) : cur.url
            a.redirects[p.id] = RedirectInfo(finalId: cur.isRedirect ? cur.redirectTo : cur.id, finalURL: finalURL,
                                             finalStatus: cur.isRedirect ? (data.page(cur.redirectTo ?? -1)?.statusCode ?? 0) : cur.statusCode,
                                             hops: end.hops, loop: end.loop)
        }

        // 3а. Внутренний PageRank (P-18): только в режиме «паук», в списке URL граф неполный, как и входящие.
        if data.config.mode == .spider {
            let pr = PageRank.run(data, analysis: a)
            for (n, id) in pr.graph.pages.enumerated() {
                a.metrics[id]?.weight = pr.weight[n]
                a.metrics[id]?.weightRank = Int(pr.rank[n])
            }
            a.pageRank = pr
        }

        // 4. Индексируемость.
        let preset = data.config.userAgentPreset
        for p in data.pages {
            let ct = a.metrics[p.id]?.canonicalTarget
            a.metrics[p.id]?.indexability = indexability(of: p, canonicalTarget: ct, preset: preset)
        }

        // 5. Дубли среди индексируемых страниц с контентом.
        var titles: [String: [Int32]] = [:]
        var descs: [String: [Int32]] = [:]
        var h1s: [String: [Int32]] = [:]
        var h2s: [String: [Int32]] = [:]
        var hashes: [String: [Int32]] = [:]
        var variants: [String: [Int32]] = [:]
        for p in data.pages where p.isContentPage && a.metrics[p.id]?.indexability.isIndexable == true {
            guard let h = p.html else { continue }
            if let s = key(h.title) { titles[s, default: []].append(p.id) }
            if let s = key(h.description) { descs[s, default: []].append(p.id) }
            if let s = key(h.h1s.first) { h1s[s, default: []].append(p.id) }
            if let s = key(h.firstH2) { h2s[s, default: []].append(p.id) }
            if !h.contentHash.isEmpty, h.wordCount > 0 { hashes[h.contentHash, default: []].append(p.id) }
            variants[variantKey(p.url), default: []].append(p.id)
        }
        for (id, near) in nearDuplicates(data, pages: data.pages.indices.filter { i in
            let p = data.pages[i]
            return p.isContentPage && (!t.nearDuplicateIndexableOnly || a.metrics[p.id]?.indexability.isIndexable == true)
        }) { a.metrics[id]?.nearDuplicate = near }
        func dupSet(_ m: [String: [Int32]]) -> Set<Int32> {
            Set(m.values.filter { $0.count > 1 }.flatMap { $0 })
        }
        let dupTitles = dupSet(titles), dupDescs = dupSet(descs), dupH1 = dupSet(h1s), dupH2 = dupSet(h2s)
        let dupContent = dupSet(hashes), dupVariants = dupSet(variants)

        // 6. Проблемы по страницам: правила – `PageRules`, здесь – только то, что известно из ссылок, дублей и sitemap.
        let rules = PageRules(t: t, isSpider: data.config.mode == .spider, startId: data.startId, sitemapLoaded: !data.sitemapIds.isEmpty)
        for p in data.pages {
            guard var m = a.metrics[p.id] else { continue }
            var f = PageFlags(rawValue: UInt32(linkIssues[p.id] ?? 0))
            func set(_ flag: PageFlags, _ condition: Bool) { if condition { f.insert(flag) } }
            set(.inSitemap, data.sitemapIds.contains(p.id))
            set(.inSeveralSitemaps, (data.sitemapFiles[p.id]?.count ?? 0) > 1)
            set(.linksToOthers, linksToOthers.contains(p.id))
            set(.followedInlink, followedTargets.contains(p.id))
            set(.indexableInlink, uniqueSources[p.id]?.contains { a.metrics[$0]?.indexability.isIndexable == true } ?? false)
            let canonicals = a.canonicalTargets[p.id] ?? []
            set(.severalCanonicals, canonicals.count > 1)
            set(.differentCanonicals, Set(canonicals).count > 1)
            if let ct = m.canonicalTarget, ct != p.id { set(.wrongCanonicalTarget, data.page(ct)?.response.isWrongForCanonical ?? false) }
            if let targets = hreflangTargets[p.id] {
                f.insert(.hreflangLinks)
                set(.hreflangSelf, targets.contains(p.id))
                set(.wrongHreflangTarget, targets.contains { data.page($0)?.response.isWrongForHreflang ?? false })
                set(.hreflangNoReturn, targets.contains { t in
                    guard t != p.id, let tp = data.page(t), tp.isContentPage else { return false }
                    return !(hreflangTargets[t] ?? []).contains(p.id)
                })
            }
            if let r = a.redirects[p.id] {
                set(.redirectLoop, r.loop)
                set(.redirectChain, r.hops >= 2)
            }
            if p.isContentPage, let h = p.html {
                set(.brokenAnchors, h.fragmentLinks.contains { PageAnchors.isBroken($0, target: data.page($0.target)) })
            }
            set(.titleDuplicate, dupTitles.contains(p.id))
            set(.descriptionDuplicate, dupDescs.contains(p.id))
            set(.h1Duplicate, dupH1.contains(p.id))
            set(.h2Duplicate, dupH2.contains(p.id))
            set(.contentDuplicate, dupContent.contains(p.id))
            set(.urlDuplicate, dupVariants.contains(p.id))

            var issues: [IssueID] = []
            rules.issues(PageFacts(p), id: p.id, url: p.url, m, f, into: &issues)
            m.issues = issues
            a.metrics[p.id] = m
            for i in issues { a.issues[i, default: []].append(p.id) }
        }
        return a
    }

    static func indexability(of p: PageRecord, canonicalTarget: Int32?, preset: UserAgentPreset) -> Indexability {
        indexability(p.response, noindex: isNoindex(p, preset: preset), canonicalized: canonicalTarget != nil && canonicalTarget != p.id)
    }

    /// Цепочка от страницы-редиректа до конечной страницы, каждый шаг с кодом. Последний шаг – первая страница
    /// не с кодом 3xx, адрес, который не загружался, или повтор адреса при петле. Для не-редиректа – пусто.
    static func redirectChain(from id: Int32, in data: CrawlData) -> [RedirectStep] {
        redirectChain(from: id, page: data.page, url: data.url)
    }

    /// Почти дубли по страницам, не ниже порога. `pages` – индексы в `data.pages`.
    static func nearDuplicates(_ data: CrawlData, pages: [Int]) -> [Int32: NearDuplicate] {
        let pages = pages.filter { data.pages[$0].html?.textSketch?.count == TextSketch.size }
        let search = NearDuplicateSearch(ids: pages.map { data.pages[$0].id })
        for (slot, i) in pages.enumerated() {
            guard let h = data.pages[i].html, let sketch = h.textSketch else { continue }
            sketch.withUnsafeBytes { search.set(slot, hash: NearDuplicateSearch.hash(h.contentHash), sketch: $0) }
        }
        var found: [Int32: NearDuplicate] = [:]
        for (id, near) in zip(search.ids, search.find()) {
            if let near, near.percent >= data.config.thresholds.nearDuplicatePercent { found[id] = near }
        }
        return found
    }
}

extension PageRecord {
    var response: TargetResponse { TargetResponse(state: state, status: statusCode, isClosed: isClosedByRobots) }
}

extension PageFacts {
    init(_ p: PageRecord) {
        self.init()
        state = p.state
        status = p.statusCode
        isClosedByRobots = p.isClosedByRobots
        responseMs = p.responseTimeMs
        sniffedHTML = p.sniffedHTML == true
        guard p.isContentPage, let h = p.html else { return }
        var c = Content()
        c.metaRefresh = h.metaRefresh.map { HTMLAnalyzer.parseMetaRefresh($0) != nil } ?? false
        c.headBroken = h.headBreaker != nil
        (c.headCount, c.bodyCount) = (h.headCount, h.bodyCount)
        (c.titleLength, c.titleCount) = (h.title?.count ?? 0, h.titles.count)
        (c.descriptionLength, c.descriptionCount) = (h.description?.count ?? 0, h.descriptions.count)
        let h1 = h.h1s
        (c.h1Count, c.h1MaxLength) = (h1.count, h1.map(\.count).max() ?? 0)
        if let first = h1.first, !first.isEmpty { c.h1EqualsTitle = first.lowercased() == (h.title ?? "").lowercased() }
        c.hasH2 = h.firstH2 != nil
        c.h2MaxLength = h.headings.lazy.filter { $0.level == 2 }.map(\.text.count).max() ?? 0
        c.headings = HeadingFaults(h.headings)
        c.hasCanonicalTag = !h.canonicals.isEmpty
        c.canonicalRelative = h.canonicals.contains(where: CrawlAnalyzer.isIncompleteURL)
        c.hasHreflang = !h.hreflang.isEmpty
        c.hreflangInvalid = h.hreflang.contains { !CrawlAnalyzer.isValidHreflang($0.lang) }
        c.hreflangXDefault = h.hreflang.contains(where: \.isXDefault)
        c.words = h.wordCount
        (c.imagesWithoutAlt, c.imagesEmptyAlt, c.altMaxLength) = (h.imagesWithoutAlt, h.imagesEmptyAlt, h.altLengths.max() ?? 0)
        c.clientRendered = IssueID.looksClientRendered(h)
        c.insecureResources = h.insecureResources ?? 0
        c.jsonLDInvalid = !p.truncated && h.jsonLDErrors.contains { !$0.reason.isLimit }
        c.schemaFieldMissing = !p.truncated && !h.schemaFaults.isEmpty
        content = c
    }
}

// MARK: - Граф ссылок и вес

/// Граф ссылок для расчёта веса. Узел – страница обхода, кроме редиректов: ссылка на редирект ведёт
/// к конечной странице цепочки. Рёбра хранятся по цели (CSR): входящие узла `t` –
/// `from[inStart[t] ..< inStart[t + 1]]`, пара источник–цель встречается один раз.
///
/// Правила графа – docs/SPEC-2026-11-09.md, этап 2, «Внутренний PageRank».
struct LinkGraph: Sendable {
    /// Узел → id страницы.
    var pages: [Int32] = []
    /// id URL → узел, которому достаётся вес ссылки на этот URL; -1 – вес теряется.
    /// У редиректа – узел конечной страницы цепочки.
    var nodeOfURL: [Int32] = []
    var inStart: [Int32] = [0]
    var from: [Int32] = []
    /// Шагов редиректа на ребре `from[k]`: 0 – прямая ссылка, 1 – через один редирект. Ребро передаёт
    /// `PageRank.redirectFactor` в степени числа шагов.
    var hops: [UInt8] = []
    /// Уникальных целей ссылок у узла, включая внешние, nofollow и незагруженные: на это число делится вес.
    var outDegree: [Int32] = []
    /// Из них: внешних, внутренних с nofollow (sponsored, ugc), на адреса вне обхода.
    var outExternal: [Int32] = []
    var outNofollow: [Int32] = []
    var outLost: [Int32] = []
    /// Сумма потерь на редиректах по рёбрам узла: Σ (1 − 0,9^шагов).
    var outRedirectLoss: [Double] = []

    var nodeCount: Int { pages.count }

    /// Доля, которую передаёт ребро `k` (индекс в `from`): 1 – прямая ссылка, 0,9 – через один редирект.
    func factor(_ k: Int) -> Double { PageRank.hopFactor[Int(hops[k])] }

    /// Узел, который получает вес ссылки на URL `id`: сама страница или конец цепочки редиректов. nil – вес теряется.
    func node(forURL id: Int32) -> Int? {
        let i = Int(id)
        guard i >= 0, i < nodeOfURL.count, nodeOfURL[i] >= 0 else { return nil }
        return Int(nodeOfURL[i])
    }

    /// Узел самой страницы (не через редирект).
    func node(ofPage id: Int32) -> Int? {
        guard let n = node(forURL: id), pages[n] == id else { return nil }
        return n
    }

    func incoming(_ node: Int) -> ArraySlice<Int32> {
        from[Int(inStart[node])..<Int(inStart[node + 1])]
    }
}

struct PageRankResult: Sendable {
    var graph: LinkGraph
    /// Вес узла: PageRank × число узлов. 1 – вес средней страницы.
    var weight: [Double]
    /// Место узла по весу: 1 – самый большой вес, равные веса – одно место.
    var rank: [Int32]
    var iterations: Int
    var leaks: WeightLeaks
}

extension PageRank {
    /// Строит граф по ссылкам обхода и считает вес. Нужны индексы ссылок и редиректы из анализа.
    static func run(_ data: CrawlData, analysis a: CrawlAnalysis) -> PageRankResult {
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

    /// Степенной метод. Вес, который ушёл наружу, в nofollow, на незагруженные адреса, в тупики и потерян
    /// на редиректах, на каждом шаге раздаётся всем узлам поровну вместе с долей `1 - d`: сумма весов остаётся 1,
    /// и порядок страниц не зависит от числа тупиков. `hops` – шаги редиректа по рёбрам `from` (пусто – все
    /// ссылки прямые). Возвращает вероятности (сумма – 1).
    static func iterate(nodeCount n: Int, inStart: [Int32], from: [Int32], hops: [UInt8] = [], outDegree: [Int32],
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

// MARK: - Сверка

extension CrawlResults {
    /// Чем результаты отличаются от образца на тех же данных.
    func differences(from a: CrawlAnalysis, _ data: CrawlData) throws -> [String] {
        var out: [String] = []
        for i in IssueID.allCases {
            let old = Set(a.issues[i] ?? []), new = Set(try pages(with: i))
            if old != new { out.append("\(i.rawValue): лишние \(new.subtracting(old).sorted().prefix(5)), пропущены \(old.subtracting(new).sorted().prefix(5))") }
            if summary.count(i) != new.count { out.append("\(i.rawValue): в итоге \(summary.count(i)), в таблице \(new.count)") }
        }
        let new = try metrics(data.pages.map(\.id))
        if new.count != a.metrics.count { out.append("страниц \(new.count), было \(a.metrics.count)") }
        for p in data.pages {
            guard var old = a.metrics[p.id], var m = new[p.id] else { out.append("\(p.id): нет метрик"); continue }
            if abs((old.weight ?? -1) - (m.weight ?? -1)) > 1e-9 { out.append("\(p.id): вес \(String(describing: old.weight)) → \(String(describing: m.weight))") }
            (old.weight, m.weight) = (nil, nil)
            old.issues = IssueID.allCases.filter(old.issues.contains)
            if old != m { out.append("\(p.id): \(old) → \(m)") }
            let redirect = try p.isRedirect ? self.redirect(p.id) : nil
            if redirect != a.redirects[p.id] { out.append("\(p.id): \(String(describing: a.redirects[p.id])) → \(String(describing: redirect))") }
        }
        let indexable = a.metrics.values.count { $0.indexability.isIndexable }
        if indexable != summary.indexable { out.append("индексируются \(summary.indexable), было \(indexable)") }
        switch (summary.graph, a.pageRank) {
        case (nil, nil): break
        case let (g?, pr?):
            let l = g.leaks, k = pr.leaks
            let off = [l.external - k.external, l.nofollow - k.nofollow, l.notCrawled - k.notCrawled, l.deadEnds - k.deadEnds, l.redirects - k.redirects].map(abs).max()!
            if (g.pages, g.edges, g.iterations) != (pr.graph.nodeCount, pr.graph.from.count, pr.iterations) || off > 1e-9 { out.append("граф: \(g), было \(pr.graph.nodeCount), \(pr.graph.from.count), \(pr.iterations), \(k)") }
        default: out.append("граф есть только у одного")
        }
        return out
    }
}
