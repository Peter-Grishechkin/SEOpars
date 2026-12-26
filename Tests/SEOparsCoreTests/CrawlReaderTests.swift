import Foundation
import Testing
@testable import SEOparsCore

/// Чтение для окна (P-433) против прежнего кода: строк `PageRow`, `LinkRow` и других, собранных в памяти, отобранных и отсортированных
/// так, как это делало окно.
@Suite struct CrawlReaderTests {
    /// Обход в файле и он же в памяти.
    struct Pair {
        let file: URL
        let data: CrawlData
        let analysis: CrawlAnalysis
        let reader: CrawlReader

        init(_ d: CrawlData, in dir: URL, preliminary: Bool = false) throws {
            try self.init(file: StoreAnalyzerTests.save(d, in: dir), preliminary: preliminary)
        }

        init(file: URL, preliminary: Bool) throws {
            self.file = file
            // Из файла: ссылки там сгруппированы по страницам, а порядок строк – порядок записи.
            data = CrawlData(stored: try CrawlStore.open(at: file, readOnly: true).load())
            analysis = CrawlAnalyzer.analyze(data)
            reader = try CrawlReader(StoreAnalyzer.analyze(file, preliminary: preliminary))
        }

        var links: [LinkRow] {
            data.links.indices.map {
                var l = LinkRow.make($0, data.links[$0], data)
                l.id = $0 + 1
                return l
            }
        }
    }

    /// `StoreAnalyzerTests.random` и всё, на что смотрят таблицы, а проверки – нет: тип, кодировка, robots.txt, текст ошибки. Значения
    /// повторяются, пустые и кириллические.
    static func crawl(_ seed: Int) -> CrawlData {
        var d = StoreAnalyzerTests.random(UInt64(seed))
        d.robotsText = "User-agent: *\nDisallow: /p\nDisallow: /cat"
        if seed % 3 > 0 { d.config.customFields = [CustomField(name: "Цена", pattern: ".price"), CustomField(name: "Код", pattern: ".sku")] }
        let titles = ["Стр. 10", "Стр. 2", "стр. 2", "Ёлка", "елка", "Елка", "й", "Й", "Zebra", "apple", "«Чай»", " чай", "чай", "2020", "", "Чай, шу", "=1+1", "a\"b;c\nd", String(repeating: "Очень длинный заголовок ", count: 8)]
        for i in d.pages.indices {
            let n = (i * 7 + seed) % 97
            d.pages[i].contentType = ["text/html; charset=utf-8", "text/html", "application/pdf", ""][n % 13 < 10 ? 0 : n % 13 - 9]
            d.pages[i].charset = ["utf-8", "windows-1251"][n % 2]
            d.pages[i].sizeBytes = n * 333
            if d.pages[i].state == .failed, n % 2 == 0 { d.pages[i].error = "Истекло время ожидания" }
            d.pages[i].html?.titles = n % 9 == 0 ? [] : [titles[n % titles.count]] + (n % 5 == 0 ? ["второй"] : [])
            // P-1066: часть страниц обошла версия без своих полей.
            if seed % 3 > 0, n % 11 > 0 {
                d.pages[i].html?.customFields = [[FieldValue(), FieldValue("", matches: 1), FieldValue("\(n * 37) ₽", matches: 1), FieldValue("от 1 \(100 + n),5 ₽", matches: 3),
                                                  FieldValue("По запросу", matches: 1), .stopped][n % 6], n % 4 == 0 ? FieldValue() : FieldValue(titles[n % titles.count], matches: 1)]
            }
            if n % 3 == 0 { d.pages[i].html?.headings.insert(Heading(level: 1, text: titles[(n % 2 == 0 ? n : n / 3) % titles.count]), at: 0) }
        }
        return d
    }

    static func each(_ seeds: Range<Int>, _ body: (Pair, Int) throws -> Void) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in for s in seeds { try body(Pair(crawl(s), in: dir, preliminary: s % 5 == 0), s) } }
    }

    // MARK: Прежний код окна

    static let pageKeys: [PageColumn: KeyPathComparator<PageRow>] = [
        .url: .init(\.url), .status: .init(\.status), .indexability: .init(\.indexability), .issuesCount: .init(\.issuesCount), .inlinks: .init(\.inlinks),
        .uniqueInlinks: .init(\.uniqueInlinks), .depth: .init(\.depth), .weight: .init(\.weight), .weightRank: .init(\.weightRank), .responseMs: .init(\.responseMs),
        .sizeKB: .init(\.sizeKB), .outInternal: .init(\.outInternal), .outExternal: .init(\.outExternal), .words: .init(\.words), .inSitemap: .init(\.inSitemap),
        .contentType: .init(\.contentType), .robotsRule: .init(\.robotsRule), .title: .init(\.title), .titleLength: .init(\.titleLength),
        .description: .init(\.description), .descriptionLength: .init(\.descriptionLength), .canonicalState: .init(\.canonicalState), .canonical: .init(\.canonical),
        .metaRobots: .init(\.metaRobots), .h1: .init(\.h1), .h1Count: .init(\.h1Count), .h2Count: .init(\.h2Count), .h3Count: .init(\.h3Count),
        .h4Count: .init(\.h4Count), .h5Count: .init(\.h5Count), .h6Count: .init(\.h6Count), .headingIssues: .init(\.headingIssues), .schemaTypes: .init(\.schemaTypes),
    ]
    static let linkKeys: [LinkColumn: KeyPathComparator<LinkRow>] = [
        .source: .init(\.source), .target: .init(\.target), .anchor: .init(\.anchor), .targetStatus: .init(\.targetStatus), .kind: .init(\.kind),
        .rel: .init(\.rel), .zone: .init(\.zone), .place: .init(\.place),
    ]

    static func comparators<C, Row>(_ sort: [ColumnSort<C>], _ keys: [C: KeyPathComparator<Row>]) -> [KeyPathComparator<Row>] {
        sort.map { s in
            var k = keys[s.column]!
            k.order = s.descending ? .reverse : .forward
            return k
        }
    }

    /// `PageFilter.matches` из PageTables.swift.
    static func matches(_ f: PageFilter, _ r: PageRow, _ t: Thresholds) -> Bool {
        switch f {
        case .all: return true
        case .ok: return r.status == 200
        case .indexable: return r.indexable
        case .nonIndexable: return !r.indexable
        case .redirects: return r.responseClass == .redirect
        case .errors: return [.clientError, .serverError, .noResponse].contains(r.responseClass)
        case .content: return r.hasHTML
        case .clientError: return r.responseClass == .clientError
        case .serverError: return r.responseClass == .serverError
        case .noResponse: return r.responseClass == .noResponse
        case .blocked: return r.indexability == Indexability.blockedByRobots.title
        case .notChecked: return r.responseClass == .notChecked
        case .inSitemap: return !r.inSitemap.isEmpty
        case .html: return r.contentType.contains("html")
        case .deep: return r.depth > t.maxClickDepth
        case .orphans: return r.hasHTML && r.uniqueInlinks == 0
        case .noTitle: return r.hasHTML && r.title.isEmpty
        case .titleLength: return r.hasHTML && !r.title.isEmpty && (r.titleLength < t.titleMin || r.titleLength > t.titleMax)
        case .noDescription: return r.hasHTML && r.description.isEmpty
        case .descriptionLength: return r.hasHTML && !r.description.isEmpty && (r.descriptionLength < t.descriptionMin || r.descriptionLength > t.descriptionMax)
        case .noCanonical: return r.canonicalState == "нет"
        case .canonicalOther: return r.hasHTML && r.canonicalState == "на другой"
        case .noH1: return r.hasHTML && r.h1Count == 0
        case .multipleH1: return r.hasHTML && r.h1Count > 1
        case .headingIssues: return !r.headingIssues.isEmpty
        case .withSchema: return !["", "нет", "не прочитана"].contains(r.schemaTypes)
        case .noSchema: return r.schemaTypes == "нет"
        case .fieldEmpty: return r.customFields?.contains { $0.shown.isEmpty } == true
        case .fieldFilled: return r.customFields?.contains { !["", "не посчитано"].contains($0.shown) } == true
        }
    }

    /// `PagesTableView.displayed`.
    static func displayed(_ all: [PageRow], _ filter: PageFilter, _ search: String, _ sort: [ColumnSort<PageColumn>], _ t: Thresholds) -> [PageRow] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        var rows = all.filter { r in
            matches(filter, r, t) && (q.isEmpty || r.url.lowercased().contains(q) || r.title.lowercased().contains(q) || r.h1.lowercased().contains(q))
        }
        if !sort.isEmpty { rows.sort(using: comparators(sort, pageKeys)) }
        return rows
    }

    /// `LinksView.filtered` и `LinkFilter.matches` из OtherViews.swift.
    static func filtered(_ all: [LinkRow], _ query: LinkQuery) -> [LinkRow] {
        func matches(_ l: LinkRow) -> Bool {
            switch query.filter {
            case .all: true
            case .internalLinks: !l.external
            case .external: l.external
            case .broken: !l.external && l.isBroken
            case .toRedirect: !l.external && (300..<400).contains(l.targetStatus)
            case .nofollow: l.rel.contains("nofollow")
            case .nav: l.zone == LinkZone.nav.title || l.zone == LinkZone.header.title
            case .footer: l.zone == LinkZone.footer.title
            case .content: l.zone == LinkZone.content.title
            }
        }
        let q = query.search.trimmingCharacters(in: .whitespaces).lowercased()
        var rows = all.filter { l in
            let inScope = switch query.scope {
            case .all: true
            case .incoming(let id): l.targetId == id
            case .outgoing(let id): l.sourceId == id
            }
            return inScope && matches(l) && (q.isEmpty || l.anchor.lowercased().contains(q) || l.source.lowercased().contains(q) || l.target.lowercased().contains(q))
        }
        if !query.sort.isEmpty { rows.sort(using: comparators(query.sort, linkKeys)) }
        return rows
    }

    // MARK: Сортировка

    /// Места против `localizedStandard`, которым сортирует `TableColumn(value:)`.
    static func checkRanks(_ values: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        for descending in [false, true] {
            let expected = values.indices.map { (value: values[$0], id: Int32($0)) }
                .sorted(using: KeyPathComparator(\.value, comparator: String.StandardComparator.localizedStandard, order: descending ? .reverse : .forward)).map(\.id)
            #expect(SortRanks.order(values.count, by: [(SortRanks.of(values), descending)]) == expected, sourceLocation: sourceLocation)
        }
    }

    @Test func textRanksMatchTableComparator() {
        // Пустые, повторы, регистр, «ё», «й» одним знаком и двумя, числа, пунктуация, широкие буквы, письменности.
        let words = ["", " ", "чай", "Чай", "ЧАЙ", "чай ", "ёлка", "елка", "Ёлка", "Елка", "й", "и\u{306}", "é", "e\u{301}", "e", "стр. 2", "стр. 10", "стр. 010", "Стр. 1", "a-b", "a_b", "a/b",
                     "a b", "ab", "ＡＢ", "AB", "2", "10", "02", "１０", "茶", "𝒜", "👩‍👩‍👧", "—", "–", "\u{0}", "a\u{0}b", "https://e.com/a", "https://e.com/A", "https://e.com/a/2", "https://e.com/a/10", "ß", "ss", "І", "i", "I", "ı"]
        Self.checkRanks(words + words.reversed() + words)
        Self.checkRanks([])
        Self.checkRanks(["один"])
        Self.checkRanks(["https://e.com/1", "https://e.com/12", "https://e.com/104", "https://e.com/15", "https://e.com/", "https://e.com"])
        // Все пары. Без «é», «ß», широких букв и U+0000: на их смеси с числами и кириллицей системный компаратор противоречит сам себе (a < b < c < a),
        // и порядок зависит от алгоритма сортировки.
        let consistent = words.filter { !["é", "ＡＢ", "１０", "\u{0}", "a\u{0}b", "й", "𝒜", "👩‍👩‍👧", "ß", "ı", "І"].contains($0) }
        let mixed = consistent.flatMap { a in consistent.map { a + $0 } }
        Self.checkRanks(mixed)
    }

    /// Отличие дальше 400 знаков ключам не видно: порядок доводит сам компаратор – вставками, а когда их больше тысячи, сортировкой заново.
    @Test func longTextsMatchTableComparator() {
        let long = String(repeating: "Очень длинное описание ", count: 25)
        for count in [40, 3000] { Self.checkRanks((0..<count).map { "\($0 % 7 == 0 ? "" : long)\(($0 * 7919) % count)" }) }
    }

    @Test func pageOrderMatchesTable() throws {
        #expect(Self.pageKeys.count == PageColumn.allCases.count && Self.linkKeys.count == LinkColumn.allCases.count)
        var filtersHit: Set<PageFilter> = []
        try Self.each(0..<24) { p, seed in
            let rows = PageRow.build(p.data, p.analysis), t = p.data.config.thresholds
            func check(_ filter: PageFilter = .all, _ search: String = "", _ sort: [ColumnSort<PageColumn>] = []) throws {
                let expected = Self.displayed(rows, filter, search, sort, t).map(\.id)
                #expect(try p.reader.order(filter: filter, search: search, sort: sort) == expected, "\(filter), «\(search)», \(sort), seed \(seed)")
                if !expected.isEmpty { filtersHit.insert(filter) }
            }
            for c in PageColumn.allCases { for descending in [false, true] { try check(sort: c, descending) } }
            func check(sort c: PageColumn, _ descending: Bool) throws { try check(.all, "", [.init(c, descending: descending)]) }
            for f in PageFilter.allCases { try check(f) }
            for q in ["чай", " ЧАЙ ", "стр", "p1", "%", "и\u{306}", "нет такого"] { try check(.all, q) }
            // Таблица помнит прошлые колонки: при равенстве решают они.
            try check(.indexable, "ч", [.init(.canonicalState, descending: true), .init(.title), .init(.status, descending: true)])
            try check(.html, "", [.init(.h1Count), .init(.url, descending: true)])
            for issue in IssueID.allCases {
                #expect(try p.reader.order(issue: issue, sort: [.init(.url)]) == Self.displayed(rows, .all, "", [.init(.url)], t).map(\.id)
                    .filter { p.analysis.issues[issue]?.contains($0) == true })
            }
            // Фильтр по своему полю (P-1066).
            for i in p.data.config.customFields.indices {
                let values = rows.map { $0.customFields?[i].shown }
                #expect(try p.reader.order(filter: .fieldEmpty, field: i, sortedBy: []) == zip(rows, values).filter { $1 == "" }.map(\.0.id))
                #expect(try p.reader.order(filter: .fieldFilled, field: i, sortedBy: []) == zip(rows, values).filter { $1 != nil && $1 != "" && $1 != "не посчитано" }.map(\.0.id))
            }
            // Фильтр по типу schema.org и список типов для него (P-1065).
            for (type, pages) in try p.reader.schemaTypes() {
                let with = p.data.pages.filter { $0.isContentPage && $0.html?.schemaTypes?.contains(type) == true }.map(\.id)
                #expect(with.count == pages && !with.isEmpty)
                #expect(try p.reader.order(schemaType: type, sort: [.init(.url)]) == Self.displayed(rows, .all, "", [.init(.url)], t).map(\.id).filter(with.contains))
            }
        }
        #expect(Set(PageFilter.allCases).subtracting(filtersHit) == [])
    }

    // MARK: Строки

    @Test func rowsMatchMemory() throws {
        try Self.each(30..<60) { p, seed in
            let rows = PageRow.build(p.data, p.analysis)
            let ids = try p.reader.order(), redirects = try p.reader.redirectOrder(), chains = try p.reader.chainOrder()
            #expect(try p.reader.rows(ids) == rows, "seed \(seed)")
            #expect(p.reader.pageCount == rows.count && p.reader.linkCount == p.data.links.count)
            #expect(try p.reader.rows([9999, rows[0].id]) == [rows[0]])
            #expect(try p.reader.redirectRows(redirects) == RedirectRow.build(p.data, p.analysis), "seed \(seed)")
            #expect(try p.reader.chainRows(chains) == ChainRow.build(p.data, p.analysis), "seed \(seed)")
        }
    }

    @Test func redirectOrderMatchesTable() throws {
        let redirectKeys: [RedirectColumn: KeyPathComparator<RedirectRow>] = [
            .url: .init(\.url), .status: .init(\.status), .target: .init(\.target), .finalURL: .init(\.finalURL), .finalStatus: .init(\.finalStatus),
            .hops: .init(\.hops), .loop: .init(\.loop), .inlinks: .init(\.inlinks),
        ]
        let chainKeys: [ChainColumn: KeyPathComparator<ChainRow>] = [
            .url: .init(\.url), .path: .init(\.path), .redirects: .init(\.redirects), .canonicals: .init(\.canonicals), .finalURL: .init(\.finalURL),
            .finalStatus: .init(\.finalStatus), .loop: .init(\.loop), .inlinks: .init(\.inlinks),
        ]
        try Self.each(60..<75) { p, seed in
            let redirects = RedirectRow.build(p.data, p.analysis), chains = ChainRow.build(p.data, p.analysis)
            for descending in [false, true] {
                for c in RedirectColumn.allCases {
                    let sort = [ColumnSort(c, descending: descending)], order = try p.reader.redirectOrder(sort)
                    #expect(order == redirects.sorted(using: Self.comparators(sort, redirectKeys)).map(\.id), "\(c), seed \(seed)")
                }
                for c in ChainColumn.allCases {
                    let sort = [ColumnSort(c, descending: descending)], order = try p.reader.chainOrder(sort)
                    #expect(order == chains.sorted(using: Self.comparators(sort, chainKeys)).map(\.id), "\(c), seed \(seed)")
                }
            }
        }
    }

    // MARK: Ссылки

    @Test func linksMatchTable() throws {
        var filtersHit: Set<LinkFilter> = []
        try Self.each(80..<100) { p, seed in
            let all = p.links
            func check(_ query: LinkQuery) throws {
                let expected = Self.filtered(all, query)
                if !expected.isEmpty { filtersHit.insert(query.filter) }
                // Порциями: вместе – вся таблица, без пропусков и повторов.
                var rows: [LinkRow] = [], after: LinkCursor?
                repeat {
                    let page = try p.reader.links(query, after: after, limit: 7)
                    #expect(page.matched == expected.count && page.rows.count <= 7, "\(query), seed \(seed)")
                    rows += page.rows
                    after = page.next
                } while after != nil && rows.count <= all.count
                #expect(rows == expected, "\(query), seed \(seed)")
            }
            for f in LinkFilter.allCases { try check(LinkQuery(filter: f)) }
            for c in LinkColumn.allCases { for descending in [false, true] { try check(LinkQuery(filter: .internalLinks, sort: [.init(c, descending: descending)])) } }
            for q in ["чай", " ПОДРОБНЕЕ", "e.org", "нет такого"] { try check(LinkQuery(search: q)) }
            try check(LinkQuery(filter: .content, search: "e.com", sort: [.init(.targetStatus, descending: true), .init(.anchor), .init(.target, descending: true)]))
            try check(LinkQuery(sort: LinkColumn.allCases.map { .init($0) }))
            let popular = p.data.pages.max { p.analysis.metrics[$0.id]!.inlinks < p.analysis.metrics[$1.id]!.inlinks }!.id
            for scope in [LinkQuery.Scope.incoming(popular), .outgoing(popular), .incoming(9999)] {
                try check(LinkQuery(scope))
                try check(LinkQuery(scope, sort: [.init(.anchor, descending: true), .init(.source)]))
            }
        }
        #expect(Set(LinkFilter.allCases).subtracting(filtersHit) == [.nav, .footer])
    }

    @Test func zoneFilters() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var d = SFChecksTests.crawl((0..<2).map { SFChecksTests.page($0, "https://e.com/\($0)") })
            d.links = LinkZone.allCases.map { LinkRecord(source: 0, target: 1, anchor: "\($0)", rel: [], kind: .anchor, zone: $0, external: false) }
            let p = try Pair(d, in: dir)
            for f in LinkFilter.allCases { #expect(try p.reader.links(LinkQuery(filter: f), limit: 100).rows == Self.filtered(p.links, LinkQuery(filter: f)), "\(f)") }
            #expect(try p.reader.links(LinkQuery(filter: .nav), limit: 100).matched == 2)
        }
    }

    // MARK: Инспектор, проблемы, обзор

    @Test func pageDetailsMatchMemory() throws {
        try Self.each(110..<125) { p, seed in
            for page in p.data.pages {
                let d = try #require(try p.reader.page(page.id)), m = try #require(p.analysis.metrics[page.id])
                #expect(d.page == page && Set(d.metrics.issues) == Set(m.issues), "\(page.id), seed \(seed)")
                #expect(d.incoming == p.analysis.inlinks[page.id]?.count ?? 0 && d.outgoing == p.analysis.outlinks[page.id]?.count ?? 0)
                #expect(d.robotsRule == p.data.robotsRule(for: page) && d.redirects == CrawlAnalyzer.redirectChain(from: page.id, in: p.data))
                #expect(d.inSitemap == p.data.sitemapIds.contains(page.id) && Set(d.sitemapFiles) == Set(p.data.sitemapFiles[page.id] ?? []))
                #expect(d.canonicalURL == m.canonicalTarget.map(p.data.url) && d.nearDuplicateURL == m.nearDuplicate.map { p.data.url($0.page) })
                let canonical = m.canonicalTarget.flatMap(p.data.page)
                #expect(d.canonicalState == canonical?.state && d.canonicalStatus == canonical?.statusCode ?? 0)

                // `LinksPane.anchorSummary` из InspectorView.swift.
                var counts: [String: Int] = [:]
                for l in Self.filtered(p.links, LinkQuery(.incoming(page.id))) where l.kind == LinkKind.anchor.title || l.kind == LinkKind.image.title {
                    counts[l.anchor.isEmpty ? "(пустой анкор)" : l.anchor, default: 0] += 1
                }
                let top = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(3)
                let anchors = try p.reader.anchors(to: page.id, top: 3)
                #expect(anchors.distinct == counts.count && anchors.top.map(\.anchor) == top.map(\.key) && anchors.top.map(\.count) == top.map(\.value))
            }
            #expect(try p.reader.page(9999) == nil && p.reader.url(9999) == "")
            // Адрес есть и у цели, которую не загружали.
            for (id, url) in p.data.urls.enumerated() { #expect(try p.reader.url(Int32(id)) == url) }
        }
    }

    /// `IssueDetail.detailValue` из OtherViews.swift.
    static func detailValue(_ i: IssueID, _ r: PageRow, _ p: Pair) -> String {
        let details = IssueDetails(p.data, p.analysis).text(i, page: r.id)
        switch i {
        case .titleDuplicate: return "\(r.title) (\(r.titleLength)) – \(details ?? "")"
        case .descriptionDuplicate: return "\(r.description) (\(r.descriptionLength)) – \(details ?? "")"
        case .h1Duplicate: return "\(r.h1) – \(details ?? "")"
        case .h2Duplicate: return "\(r.h2) (\(r.h2.count)) – \(details ?? "")"
        default: if let details { return details }
        }
        let page = p.data.page(r.id), m = p.analysis.metrics[r.id], headings = page?.html?.headings ?? []
        func quoted(_ s: String) -> String { s.isEmpty ? "(пустой)" : "«\(s)»" }
        func listed(_ all: [String]) -> String { "\(all.count): " + (all.prefix(10) + (all.count > 10 ? ["ещё \(all.count - 10)"] : [])).joined(separator: " | ") }
        func links(anchors: Bool = false, _ matches: (LinkRecord) -> Bool) -> String { (try? IssueDetails(p.data, p.analysis).targets(r.id, withAnchors: anchors, matches).text) ?? "" }
        func own(_ matches: (LinkRecord) -> Bool) -> String { links { !$0.external && [.anchor, .image].contains($0.kind) && matches($0) } }
        func images(_ total: Int, _ samples: [String]) -> String {
            let names = samples.map { $0.isEmpty ? "(нет src)" : $0 }, distinct = names.indices.filter { names.firstIndex(of: names[$0]) == $0 }.map { names[$0] }
            let shown = Array(distinct.prefix(10)), rest = total - names.count { shown.contains($0) }
            return "\(total): " + (shown + (rest > 0 ? ["ещё \(rest)"] : [])).joined(separator: " | ")
        }
        switch i.group {
        case .title: return r.title.isEmpty ? "—" : "\(r.title) (\(r.titleLength))"
        case .description: return r.description.isEmpty ? "—" : "\(r.description) (\(r.descriptionLength))"
        case .h1, .headings:
            let t = p.data.config.thresholds
            switch i {
            case .h1Multiple, .h1Empty: return listed(headings.filter { $0.level == 1 }.map { quoted($0.text) })
            case .h1TooLong: return listed(headings.map { $0.level == 1 ? $0.text : "" }.filter { $0.count > t.h1Max }.map { "\($0) (\($0.count))" })
            case .h2TooLong: return listed(headings.map { $0.level == 2 ? $0.text : "" }.filter { $0.count > t.h2Max }.map { "\($0) (\($0.count))" })
            case .h2Duplicate: return "\(r.h2) (\(r.h2.count))"
            case .h2Missing: return r.h2Count == 0 ? "H2: 0" : "только вне текста страницы: \(r.h2Count)"
            case .headingSkippedLevel:
                return listed(headings.indices.dropFirst().filter { headings[$0].level > headings[$0 - 1].level + 1 }
                    .map { "H\(headings[$0 - 1].level) → H\(headings[$0].level) \(quoted(headings[$0].text))" })
            case .headingEmpty:
                var last = "", found: [String] = []
                for h in headings {
                    if h.level != 1, h.text.isEmpty { found.append("H\(h.level)" + (last.isEmpty ? "" : " после «\(last)»")) }
                    if !h.text.isEmpty { last = h.text }
                }
                return listed(found)
            case .headingBeforeH1: return listed(headings[..<(headings.firstIndex { $0.level == 1 } ?? 0)].map { "H\($0.level) \(quoted($0.text))" })
            default: return r.h1
            }
        case .responses:
            switch i {
            case .metaRefresh: return page?.html?.metaRefreshSummary ?? ""
            case .nonHTMLContentType: return page?.headers["content-type"] ?? "заголовка нет"
            case .redirectChain, .redirectLoop: return ChainRow.build(p.data, p.analysis).first { $0.id == r.id }?.path ?? ""
            default: return r.redirectTarget.isEmpty ? "\(r.statusText), \(r.responseMs) мс" : "→ \(r.redirectTarget)"
            }
        case .markup: return page?.html?.headMarkupSummary ?? ""
        case .indexing:
            switch i {
            case .inMultipleSitemaps: return (p.data.sitemapFiles[r.id] ?? []).map(URLNormalizer.display).joined(separator: " | ")
            case .canonicalMultipleSame, .canonicalMultipleDifferent:
                return (p.analysis.canonicalTargets[r.id] ?? []).map { URLNormalizer.display(p.data.url($0)) }.joined(separator: " | ")
            case .canonicalRelative: return (page?.html?.canonicals ?? []).map { $0.isEmpty ? "(пустой)" : $0 }.joined(separator: " | ")
            case .blockedByRobots: return r.robotsRule.isEmpty ? r.indexability : r.robotsRule
            default: return r.canonicalState == "на другой" ? "\(r.indexability) → \(r.canonical)" : r.indexability
            }
        case .hreflang:
            switch i {
            case .hreflangTargetNon200: return links(anchors: true) { $0.kind == .hreflang && p.data.page($0.target)?.response.isWrongForHreflang == true }
            case .hreflangNoReturn:
                return links(anchors: true) { l in
                    l.kind == .hreflang && l.target != r.id && p.data.page(l.target)?.isContentPage == true
                        && !p.data.links.contains { $0.kind == .hreflang && $0.source == l.target && $0.target == r.id }
                }
            default: return (page?.html?.hreflang ?? []).map(\.lang).joined(separator: ", ")
            }
        case .links:
            switch i {
            case .brokenInternalLinks: return own { p.data.page($0.target)?.response.isBroken == true }
            case .linksToRedirects: return own { p.data.page($0.target).map { $0.isRedirect && !$0.response.isBroken } == true }
            case .internalNofollow: return own { $0.rel.contains(.nofollow) }
            case .deepPages: return "кликов: \(r.depthText)"
            case .noInternalOutlinks: return "на себя: \(m?.outInternal ?? 0), внешних: \(m?.outExternal ?? 0)"
            default: return "входящих: \(r.inlinks), уникальных: \(r.uniqueInlinks)"
            }
        case .urls: return r.indexability
        case .content:
            switch i {
            case .imagesWithoutAlt: return images(page?.html?.imagesWithoutAlt ?? 0, page?.html?.imagesWithoutAltSamples ?? [])
            case .imagesEmptyAlt: return images(page?.html?.imagesEmptyAlt ?? 0, page?.html?.imagesEmptyAltSamples ?? [])
            case .imagesLongAlt:
                let max = p.data.config.thresholds.altMax
                return images(page?.html?.longAltCount(max: max) ?? 0, (page?.html?.longestAlts ?? []).filter { $0.length > max }.map { "\($0.src) (\($0.length))" })
            case .jsRenderedContent: return page?.html?.jsRenderingSummary ?? ""
            default: return r.title
            }
        case .schema: return r.schemaTypes
        }
    }

    @Test func issueValuesMatchTable() throws {
        var seen: Set<IssueID> = []
        try Self.each(130..<200) { p, seed in
            for (issue, pages) in p.analysis.issues {
                seen.insert(issue)
                // Число в подробностях – то же, что у анализа.
                let counts: [IssueID: KeyPath<PageMetrics, Int>] = [.brokenInternalLinks: \.brokenOutlinks, .linksToRedirects: \.redirectOutlinks, .internalNofollow: \.nofollowOutlinks]
                if let count = counts[issue] {
                    for id in pages { #expect(Self.detailValue(issue, try p.reader.rows([id])[0], p).hasPrefix("\(p.analysis.metrics[id]![keyPath: count]): "), "\(issue), seed \(seed)") }
                }
                let rows = try p.reader.rows(pages)
                #expect(try p.reader.values(of: issue, rows) == rows.map { Self.detailValue(issue, $0, p) }, "\(issue), seed \(seed)")
            }
        }
        #expect(Set(IssueID.allCases).subtracting(seen).map(\.rawValue) == [])
    }

    @Test func overviewMatchesMemory() throws {
        try Self.each(200..<230) { p, seed in
            var stats = CrawlStats()
            for page in p.data.pages { stats.add(page) }
            let o = try p.reader.overview()
            #expect(o.stats == stats && o.stats.accessNotice(userAgent: "Googlebot", final: true) == stats.accessNotice(userAgent: "Googlebot", final: true), "seed \(seed)")
            #expect(o.content == p.data.pages.count(where: \.isContentPage) && o.sitemapURLs == p.data.sitemapIds.count && o.robotsText == p.data.robotsText)
            // Закрытые в robots.txt не запрашивались, времени ответа у них нет.
            let requested = p.data.pages.filter { $0.state != .blockedByRobots }
            #expect(o.internalLinks == p.data.links.count { !$0.external && ($0.kind == .anchor || $0.kind == .image) })
            #expect(o.responseMs == requested.map(\.responseTimeMs).reduce(0, +) / max(requested.count, 1))
            #expect(o.countsWholeText == ExportTests.countsWholeText(p.data) && o.contentAreaEmpty == p.data.pages.count { $0.html?.contentAreaIsEmpty == true })
        }
    }

    // MARK: Потоки и устаревшие запросы

    @Test func cancelledRequestStops() async throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reader = try Pair(Self.crawl(1), in: dir).reader
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try reader.order(sort: [.init(.title)])
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try reader.order(sort: [.init(.title)]).count == reader.pageCount)
    }

    /// Обход продолжился: строки прежнего анализа читаются как были, новых страниц и ссылок в них нет.
    @Test func newPagesDoNotLeakIntoOldResults() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let p = try Pair(Self.crawl(3), in: dir, preliminary: true)
            let rows = PageRow.build(p.data, p.analysis)
            let new = Int32(p.data.urls.count)
            try CrawlStore.open(at: p.file).write(StoreWrite(newURLs: [URLEntry(id: new, url: "https://e.com/new")], pages: [PageRecord(id: new, url: "https://e.com/new", state: .fetched)],
                                                             links: [LinkRecord(source: new, target: 0, anchor: "новая", rel: [], kind: .anchor, zone: .content, external: false)]))
            #expect(try p.reader.order(sort: [.init(.url)]).count == rows.count)
            #expect(try p.reader.links(LinkQuery(search: "новая"), limit: 10).matched == 0 && p.reader.links(LinkQuery(), limit: 10_000).rows == p.links)
            #expect(try p.reader.page(0)?.incoming == p.analysis.inlinks[0]?.count ?? 0)
        }
    }

    @Test func manyThreadsAtOnce() async throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = try Pair(Self.crawl(5), in: dir)
        let reader = p.reader, rows = PageRow.build(p.data, p.analysis)
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for i in 0..<24 {
                group.addTask {
                    let sort = [ColumnSort(PageColumn.allCases[i % 6])]
                    let ids = try reader.order(sort: sort)
                    return try reader.rows(ids) == rows.sorted(using: Self.comparators(sort, Self.pageKeys)) && reader.links(LinkQuery(sort: [.init(.target)]), limit: 5).rows.count == 5
                }
            }
            for try await ok in group { #expect(ok) }
        }
    }
}
