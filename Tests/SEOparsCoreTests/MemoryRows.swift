import Foundation
@testable import SEOparsCore

// Строки таблиц, отчёт по весам и подробности проверок по обходу в памяти – образец для `CrawlReader`, `CrawlExport` и `IssueDetails` по файлу.
// Рабочие строки собирают `PageFields.pageRow` и `CrawlConnection`: новую колонку добавляйте там, сюда – чтобы её проверили тесты.

extension PageRow {
    static func build(_ data: CrawlData, _ a: CrawlAnalysis) -> [PageRow] {
        let robots = data.robotsText.map(RobotsTxt.init(text:))
        return data.pages.map { p in
            let m = a.metrics[p.id] ?? PageMetrics()
            let h = p.html
            let levels = h?.headings.map(\.level) ?? []
            func count(_ l: Int) -> Int { levels.filter { $0 == l }.count }
            var headingIssues: [String] = []
            if m.issues.contains(.h1TooLong) { headingIssues.append("длинный H1") }
            if m.issues.contains(.h2Missing) { headingIssues.append("нет H2") }
            if m.issues.contains(.h2TooLong) { headingIssues.append("длинный H2") }
            if m.issues.contains(.h2Duplicate) { headingIssues.append("H2 повторяется") }
            if m.issues.contains(.headingSkippedLevel) { headingIssues.append("пропуск уровня") }
            if m.issues.contains(.headingEmpty) { headingIssues.append("пустые") }
            if m.issues.contains(.headingBeforeH1) { headingIssues.append("до H1") }
            let canonicalURL = m.canonicalTarget.map { data.url($0) } ?? ""
            let canonicalState: String
            if let ct = m.canonicalTarget { canonicalState = ct == p.id ? "на себя" : "на другой" }
            else { canonicalState = !p.isContentPage ? "" : h?.canonicals.isEmpty == false ? "не разобран" : "нет" }
            let statusText: String
            switch p.state {
            case .blockedByRobots: statusText = "robots.txt"
            case .failed: statusText = p.error ?? "ошибка"
            case .fetched: statusText = String(p.statusCode)
            }
            let title = h?.title ?? ""
            let desc = h?.description ?? ""
            return PageRow(
                id: p.id,
                url: URLNormalizer.display(p.url),
                rawURL: p.url,
                status: p.statusCode,
                statusText: statusText,
                state: p.state,
                hasHTML: p.isContentPage,
                indexable: m.indexability.isIndexable,
                indexability: m.indexability.title,
                indexabilityShort: m.indexability.shortTitle,
                robotsRule: data.robotsRule(for: p, parsed: robots),
                contentType: p.contentType.split(separator: ";").first.map(String.init) ?? "",
                responseMs: p.responseTimeMs,
                sizeKB: (Double(p.sizeBytes) / 1024 * 10).rounded() / 10,
                depth: m.depth ?? -1,
                inlinks: m.inlinks,
                uniqueInlinks: m.uniqueInlinks,
                weight: m.weight ?? -1,
                weightRank: m.weightRank ?? .max,
                outInternal: m.outInternal,
                outExternal: m.outExternal,
                words: h?.wordCount ?? 0,
                title: title,
                titleLength: title.count,
                titleCount: h?.titles.count ?? 0,
                description: desc,
                descriptionLength: desc.count,
                h1: h?.h1s.first ?? "",
                h1Count: count(1),
                h2: h?.firstH2 ?? "",
                h2Count: count(2),
                h3Count: count(3),
                h4Count: count(4),
                h5Count: count(5),
                h6Count: count(6),
                headingIssues: headingIssues.joined(separator: ", "),
                canonical: URLNormalizer.display(canonicalURL),
                canonicalState: canonicalState,
                metaRobots: (h?.metaRobots ?? []).joined(separator: "; "),
                inSitemap: data.sitemapIds.contains(p.id) ? "да" : "",
                redirectTarget: p.redirectURL.map(URLNormalizer.display) ?? "",
                issuesCount: m.issues.count,
                charset: p.charset,
                schemaTypes: p.isContentPage ? h?.schemaTypesSummary ?? "" : "",
                customFields: p.isContentPage ? h?.customFields : nil
            )
        }
    }
}

extension CrawlData {
    /// Правило из записи страницы, у обхода старше P-747-32 – по сохранённому тексту robots.txt.
    func robotsRule(for p: PageRecord, parsed: RobotsTxt? = nil) -> String {
        if let rule = p.robotsRule { return rule }
        guard p.state == .blockedByRobots, let robots = parsed ?? robotsText.map(RobotsTxt.init(text:)), let start = startId,
              CrawlScope.origin(of: p.url) == CrawlScope.origin(of: url(start)) else { return "" }
        return robots.blockingRule(for: p.url, token: config.userAgentPreset.robotsToken) ?? ""
    }
}

extension LinkRow {
    /// `i` – номер ссылки в `data.links`: он и станет `id`, у строк из файла там `rowid`.
    static func make(_ i: Int, _ l: LinkRecord, _ data: CrawlData) -> LinkRow {
        let target = data.page(l.target)
        let statusText: String
        if let t = target {
            switch t.state {
            case .blockedByRobots: statusText = "robots.txt"
            case .failed: statusText = "ошибка"
            case .fetched: statusText = String(t.statusCode)
            }
        } else {
            statusText = ""
        }
        return LinkRow(
            id: i, sourceId: l.source, targetId: l.target,
            source: URLNormalizer.display(data.url(l.source)),
            target: URLNormalizer.display(data.url(l.target)),
            anchor: l.anchor, kind: l.kind.title, rel: l.rel.title, zone: l.zone.title,
            external: l.external,
            targetStatus: target?.statusCode ?? 0,
            targetStatusText: statusText,
            isBroken: target?.response.isBroken ?? false
        )
    }
}

extension RedirectRow {
    static func build(_ data: CrawlData, _ a: CrawlAnalysis) -> [RedirectRow] {
        data.pages.filter(\.isRedirect).map { p in
            let r = a.redirects[p.id]
            return RedirectRow(
                id: p.id, url: URLNormalizer.display(p.url), status: p.statusCode,
                target: p.redirectURL.map(URLNormalizer.display) ?? "",
                finalURL: r.map { URLNormalizer.display($0.finalURL) } ?? "",
                finalStatus: r?.finalStatus ?? 0, hops: r?.hops ?? 1,
                loop: r?.loop == true ? "петля" : "",
                inlinks: a.metrics[p.id]?.inlinks ?? 0
            )
        }
    }
}

extension ChainRow {
    static func build(_ data: CrawlData, _ a: CrawlAnalysis) -> [ChainRow] {
        let origin = data.startId.flatMap { CrawlScope.origin(of: data.url($0)) }.map(URLNormalizer.display) ?? ""
        return data.pages.compactMap {
            make(from: $0, inlinks: a.metrics[$0.id]?.inlinks ?? 0, origin: origin, page: data.page, canonical: { a.metrics[$0]?.canonicalTarget }, url: data.url)
        }
    }
}

extension CSVColumns {
    static func writeHeadingOutline(_ data: CrawlData, delimiter: CSVDelimiter = .semicolon, to url: URL) throws {
        let rows = data.pages.lazy.filter(\.isContentPage).flatMap { OutlineRow.rows($0.html?.headings ?? [], url: URLNormalizer.display($0.url)) }
        try CSVWriter.write(rows, columns: headingOutline, delimiter: delimiter, to: url)
    }
}

// MARK: - Подробности проверок

extension IssueDetails {
    convenience init(_ data: CrawlData, _ analysis: CrawlAnalysis) {
        var groups: [IssueID: DuplicateGroups] = [:]
        self.init(.init(page: data.page, metrics: { analysis.metrics[$0] }, url: data.url, outlinks: { (analysis.outlinks[$0] ?? []).map { data.links[$0] } }) { issue, id in
            if groups[issue] == nil { groups[issue] = DuplicateGroups(data, analysis, issue) }
            return groups[issue]?.twin(of: id)
        }, data.config.thresholds)
    }

    /// `nil` – у проверки подробностей здесь нет: у старых проверок их собирает таблица приложения.
    func text(_ issue: IssueID, page id: Int32) -> String? {
        // Обход в памяти ошибок чтения не даёт.
        try? details(issue, page: id)
    }
}

extension DuplicateGroups {
    /// По обходу в памяти: группы ищутся по самим значениям, а не по ключам.
    init(_ data: CrawlData, _ analysis: CrawlAnalysis, _ issue: IssueID) {
        var numbers: [String: Int64] = [:], rows: [Row] = []
        for id in (analysis.issues[issue] ?? []).sorted() {
            guard let p = data.page(id), let h = p.html else { continue }
            let value = switch issue {
            case .titleDuplicate: CrawlAnalyzer.key(h.title)
            case .descriptionDuplicate: CrawlAnalyzer.key(h.description)
            case .h1Duplicate: CrawlAnalyzer.key(h.h1s.first)
            case .h2Duplicate: CrawlAnalyzer.key(h.firstH2)
            case .duplicateContent: h.contentHash
            default: CrawlAnalyzer.variantKey(p.url)
            }
            let key = numbers[value ?? ""] ?? Int64(numbers.count)
            numbers[value ?? ""] = key
            rows.append(.init(key: key, inlinks: Int32(analysis.metrics[id]?.uniqueInlinks ?? 0), id: id))
        }
        self.init(rows)
    }
}

// MARK: - Отчёт по весам

extension WeightReport {
    static func build(_ list: [String], data: CrawlData, analysis a: CrawlAnalysis) -> [WeightReportRow] {
        var idOfURL: [String: Int32] = [:]
        idOfURL.reserveCapacity(data.urls.count)
        for (i, u) in data.urls.enumerated() where !u.isEmpty { idOfURL[u] = Int32(i) }
        let site = data.startId.map { data.url($0) } ?? data.config.startURL
        let ids = list.map { input in spellings(input, site: site, data.config).lazy.compactMap { idOfURL[$0] }.first }
        let stats = inbound(Set(ids.compactMap { $0 }), data: data, analysis: a)
        return zip(list, ids).map { input, id in
            guard let id else { return row(input, url: nil, page: nil) }
            return row(input, url: data.url(id), page: data.page(id), redirect: a.redirects[id], metrics: a.metrics[id], total: a.pageRank?.graph.nodeCount,
                       inbound: stats[id] ?? Inbound(), topDonors: topDonors(id, data: data, analysis: a))
        }
    }

    /// Один проход по ссылкам: для каждой нужной страницы – ссылки на неё и на редиректы, которые к ней ведут.
    static func inbound(_ wanted: Set<Int32>, data: CrawlData, analysis a: CrawlAnalysis) -> [Int32: Inbound] {
        var out: [Int32: Inbound] = [:]
        guard !wanted.isEmpty else { return out }
        let site = data.startId.map { data.url($0) } ?? data.config.startURL
        let phrases = AnchorText.phrases(data.config.thresholds.nonDescriptiveAnchors)
        func add(_ l: LinkRecord, to target: Int32, via: Bool) {
            guard l.source != target else { return }
            out[target, default: Inbound()].add(source: l.source, zone: l.zone, anchor: l.anchor, key: AnchorText.normalized(l.anchor), via: via,
                                                isInsecure: CrawlAnalyzer.isInsecureLink(target: data.url(l.target), site: site), phrases: phrases)
        }
        for l in data.links where (l.kind == .anchor || l.kind == .image) && !l.external {
            // Ссылка на редирект идёт в обе строки, если в списке и редирект, и его конечная страница.
            if wanted.contains(l.target) { add(l, to: l.target, via: false) }
            if data.page(l.target)?.isRedirect == true, let f = a.redirects[l.target]?.finalId, f != l.target, wanted.contains(f) {
                add(l, to: f, via: true)
            }
        }
        return out
    }

    /// Доноры по вкладу в вес страницы: d × вес донора / число его уникальных целей, × 0,9 за каждый шаг
    /// редиректа. В тех же единицах, что «Вес».
    static func topDonors(_ id: Int32, data: CrawlData, analysis a: CrawlAnalysis) -> [(url: String, weight: Double)] {
        guard let pr = a.pageRank, let node = pr.graph.node(ofPage: id) else { return [] }
        let g = pr.graph
        let donors = (Int(g.inStart[node])..<Int(g.inStart[node + 1])).map { k -> (Int, Double) in
            let s = Int(g.from[k])
            return (s, PageRank.damping * pr.weight[s] / Double(g.outDegree[s]) * g.factor(k))
        }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : g.pages[$0.0] < g.pages[$1.0] }
        return donors.prefix(topDonorCount).map { (URLNormalizer.display(data.url(g.pages[$0.0])), $0.1) }
    }

    /// Файл со списком → CSV. Возвращает число строк и сколько адресов не нашлось.
    @discardableResult
    static func write(list: [String], data: CrawlData, analysis: CrawlAnalysis,
                             delimiter: CSVDelimiter = .semicolon, scale: WeightScale = .average, to url: URL) throws -> (rows: Int, notFound: Int) {
        let rows = build(list, data: data, analysis: analysis)
        try CSVWriter.write(rows, columns: columns(scale: scale, graphPages: analysis.pageRank?.graph.nodeCount ?? 0), delimiter: delimiter, to: url)
        return (rows.count, rows.filter { $0.url.isEmpty }.count)
    }
}
