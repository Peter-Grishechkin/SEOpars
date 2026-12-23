import CryptoKit
import Foundation
import Testing
@testable import SEOparsCore

extension CompareRow {
    /// Изменения одной строкой.
    var changesText: String {
        if status == .merged { return "с \(mergedInto)" }
        return changed.map { $0 == .customFields ? change($0) : "\($0.title): \(change($0))" }.joined(separator: "; ")
    }
}

/// Какие страницы показать.
struct CompareQuery: Sendable {
    var list: CompareList
    /// Только страницы с этим статусом в проверке.
    var issue: IssueID?
    var issueStatus: CompareIssueStatus

    init(list: CompareList = .different, issue: IssueID? = nil, issueStatus: CompareIssueStatus = .appeared) {
        (self.list, self.issue, self.issueStatus) = (list, issue, issueStatus)
    }
}

extension CrawlComparison {
    /// Строки сравнения под фильтр: страницы «после» по порядку обхода, затем те, что есть только «до».
    func order(_ q: CompareQuery) throws -> [Int32] {
        let list = rows.filter { matches(q.list, $0) }
        guard let issue = q.issue else { return list }
        var found: Set<Int32> = []
        _ = try pages(issue, Connections(self)) { if $0 == q.issueStatus { found.insert($1) } }
        return list.filter(found.contains)
    }

    /// Строки сравнения в том же порядке.
    func rows(_ ids: some Sequence<Int32>) throws -> [CompareRow] {
        let c = try Connections(self)
        return try ids.compactMap { try row($0, c) }
    }
}

/// Сравнение двух обходов (P-1064): SPEC, «Сравнение двух обходов».
@Suite struct CompareTests {
    // MARK: Сайт

    /// Страница сайта: ни одной проблемы, свои title, H1, H2 и текст.
    struct Page {
        var path: String
        var status = 200
        var html = HTMLInfo()
        var redirect: String?
        var state = PageState.fetched
        var headers: [String: String] = [:]

        init(_ path: String, _ edit: (inout Page) -> Void = { _ in }) {
            self.path = path
            html.titles = ["Чай \(path) – каталог китайского чая с доставкой"]
            html.descriptions = ["Описание \(path): " + String(repeating: "чай ", count: 20)]
            html.headings = [Heading(level: 1, text: "Чай \(path)"), Heading(level: 2, text: "Сорта \(path)")]
            (html.wordCount, html.totalWords, html.contentHash) = (500, 520, "hash \(path)")
            (html.insecureResources, html.anchorIds, html.schemaTypes) = (0, PageAnchors.pack([]), SchemaTypes())
            (html.headCount, html.bodyCount) = (1, 1)
            edit(&self)
        }
    }

    /// Главная ссылается на все страницы, они – на неё; у каждой canonical на себя.
    static func site(_ pages: [Page], at base: String = "https://e.com") -> CrawlData {
        var c = CrawlConfig()
        c.startURL = base + "/"
        var d = CrawlData(config: c)
        let all = [Page("/")] + pages
        d.urls = all.map { base + $0.path }
        d.startId = 0
        d.sitemapIds = Set(all.indices.map(Int32.init))
        func link(_ from: Int, _ to: Int, _ kind: LinkKind, _ anchor: String = "") {
            d.links.append(LinkRecord(source: Int32(from), target: Int32(to), anchor: anchor, rel: [], kind: kind, zone: .content, external: false))
        }
        for (i, page) in all.enumerated() {
            var p = PageRecord(id: Int32(i), url: d.urls[i], state: page.state)
            (p.statusCode, p.headers, p.contentType) = (page.state == .fetched ? page.status : 0, page.headers, "text/html")
            if let to = page.redirect {
                (p.redirectURL, p.redirectTo) = (base + to, d.urls.firstIndex(of: base + to).map(Int32.init))
                link(i, Int(p.redirectTo!), .redirect)
            } else if page.status == 200, page.state == .fetched {
                p.html = page.html
                p.html?.canonicals = [p.url]
                link(i, i, .canonical)
                for to in i == 0 ? Array(all.indices.dropFirst()) : [0] { link(i, to, .anchor, "Чай \(to)") }
            }
            d.pageIndex[p.id] = d.pages.count
            d.pages.append(p)
        }
        return d
    }

    static let common = (1...30).map { Page("/p\($0)") }
    static let before = site(common + [Page("/title"), Page("/gone"), Page("/moved"), Page("/h1") { $0.html.headings.removeFirst() }])
    static let after = site(common + [Page("/title") { $0.html.titles = ["Улун – новый заголовок страницы каталога чая"] }, Page("/fresh"),
                                      Page("/moved") { ($0.status, $0.redirect) = (301, "/p1") }, Page("/h1")])

    static func compare(_ before: CrawlData, _ after: CrawlData, _ options: CrawlComparison.Options = .init(), prepare: (URL, URL) throws -> Void = { _, _ in },
                        _ body: (CrawlComparison) throws -> Void) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let files = (try StoreAnalyzerTests.save(before, in: dir), try StoreAnalyzerTests.save(after, in: dir))
            try prepare(files.0, files.1)
            try body(CrawlComparison.make(before: files.0, after: files.1, options: options))
        }
    }

    static func paths(_ c: CrawlComparison, _ q: CompareQuery) throws -> [String] { try c.rows(c.order(q)).map { CrawlScope.path(of: $0.url) } }
    static func paths(_ c: CrawlComparison, _ list: CompareList) throws -> [String] { try paths(c, CompareQuery(list: list)) }
    static func paths(_ c: CrawlComparison, _ issue: IssueID, _ status: CompareIssueStatus) throws -> [String] {
        let found = try paths(c, CompareQuery(list: .all, issue: issue, issueStatus: status))
        #expect(found.count == c.summary.diff(issue).count(status))
        return found
    }
    static func rules(_ list: (String, String)...) -> CrawlComparison.Options { .init(rules: list.map { URLRewriteRule(pattern: $0.0, replacement: $0.1) }) }

    /// Два id у одного адреса случайный обход даёт, а обходчик – нет.
    static func unique(_ d: CrawlData) -> CrawlData {
        var d = d, seen: Set<String> = []
        for i in d.urls.indices where !seen.insert(d.urls[i]).inserted { d.urls[i] = "https://e.com/again-\(i)" }
        for i in d.pages.indices { d.pages[i].url = d.urls[Int(d.pages[i].id)] }
        return d
    }

    // MARK: Критерий

    @Test func eachChangeIsInItsOwnList() throws {
        try Self.compare(Self.before, Self.after) { c throws in
            let expected: [CompareList: [String]] = [
                .titleChanged: ["/title"], .added: ["/fresh"], .newRedirects: ["/moved"], .h1Changed: ["/h1"], .missing: ["/gone"], .missingIndexable: ["/gone"],
                .changed: ["/title", "/moved", "/h1"], .different: ["/title", "/fresh", "/moved", "/h1", "/gone"],
            ]
            for list in CompareList.allCases where list != .all {
                #expect(try Self.paths(c, list) == expected[list] ?? [], "\(list)")
                #expect(c.summary.count(list) == expected[list]?.count ?? 0, "\(list)")
            }
            #expect(c.summary.count(.all) == 36)
            #expect(c.summary.notes == [] && c.summary.settings == [])

            #expect(try Self.paths(c, .h1Missing, .fixed) == ["/h1"])
            #expect(try Self.paths(c, .redirect3xx, .appeared) == ["/moved"])
            #expect(try Self.paths(c, .linksToRedirects, .appeared) == ["/"])
            #expect(c.summary.changedIssues == [.h1Missing, .redirect3xx, .nonIndexableInSitemap, .linksToRedirects, .fewInlinks])
            #expect(c.summary.diff(.fewInlinks).counts == [.added: 1, .fixed: 1, .missing: 1])

            let rows = try c.rows(c.order(CompareQuery()))
            #expect(rows.map(\.status) == [.both, .added, .both, .both, .missing])
            #expect(rows[0].changesText == "Title: Чай /title – каталог китайского чая с доставкой → Улун – новый заголовок страницы каталога чая")
            #expect(rows[2].changesText == "Код: 200 → 301; Конечный адрес редиректа: нет → https://e.com/p1; Индексируемость: Индексируется → Редирект 301")
            #expect(rows[3].change(.h1) == "нет → Чай /h1")
            #expect(rows[4].after == nil && rows[4].before?.statusText == "200" && rows[4].before?.uniqueInlinks == 1)
        }
    }

    @Test func httpToHttps() throws {
        // У редиректа и canonical адреса «до» тоже по http: правило применяется и к ним.
        func pages(_ base: String) -> CrawlData { Self.site(Self.common + [Page("/moved") { ($0.status, $0.redirect) = (301, "/p1") }], at: base) }
        try Self.compare(pages("http://e.com"), pages("https://e.com")) { c throws in
            #expect(c.summary.count(.added) == 32 && c.summary.count(.missing) == 32 && c.summary.count(.changed) == 0)
            #expect(c.summary.notes.count == 1 && c.summary.notes[0].contains("«^http://e\\.com/» → «https://e.com/»"), "\(c.summary.notes)")
        }
        for rule in [("^http://(.+)$", "https://$1"), ("^http://e\\.com/", "https://e.com/")] {
            try Self.compare(pages("http://e.com"), pages("https://e.com"), Self.rules(rule)) { c throws in
                #expect(c.summary.count(.different) == 0 && c.summary.count(.all) == 32)
                #expect(c.summary.notes == [] && c.summary.settings == [], "\(c.summary.notes)")
                #expect(c.summary.changedIssues == [])
                #expect(try c.rows([3])[0].urlBefore == "http://e.com/p3")
            }
        }
        try Self.compare(pages("http://e.com"), pages("https://e.org")) { c throws in
            #expect(c.summary.notes[0] == "Обходы разных сайтов: e.com и e.org.")
            #expect(CrawlComparison.suggestedRule(from: "e.com", to: c.after.startURL)?.replacement == "https://e.org/")
        }
    }

    @Test(arguments: 1...25) func crawlAgainstItselfHasNoChanges(_ seed: UInt64) throws {
        let d = Self.unique(StoreAnalyzerTests.random(seed))
        try Self.compare(d, d) { c throws in
            #expect(c.summary.count(.different) == 0 && c.summary.count(.all) == d.pages.count)
            #expect(c.summary.changedIssues == [])
            #expect(c.summary.settings == [] && c.summary.notes == [])
            #expect(try c.order(CompareQuery(list: .all)) == d.pages.map(\.id))
        }
    }

    // MARK: Сопоставление

    /// Парой становится страница, чей адрес правила не меняли, где бы она ни стояла; остальные видны в «Склеились».
    @Test func mergedAddresses() throws {
        let pages = [Page("/a?x=1"), Page("/a"), Page("/a?x=2"), Page("/b?x=1") { $0.html.titles = [] }, Page("/b?x=2") { $0.html.titles = [] }, Page("/c?x=1"), Page("/c?x=2")]
        try Self.compare(Self.site(pages), Self.site([Page("/a"), Page("/b")]), Self.rules(("\\?x=\\d$", ""))) { c throws in
            #expect(try c.rows(c.order(CompareQuery(list: .merged))).map(\.url) == ["https://e.com/a?x=1", "https://e.com/a?x=2", "https://e.com/b?x=2"])
            #expect(try c.rows(c.order(CompareQuery(list: .merged)))[2].changesText == "с https://e.com/b")
            #expect(try c.rows([1, 2]).map(\.urlBefore) == ["", "https://e.com/b?x=1"])
            // Пары нет ни у одной – пропали обе.
            #expect(try c.rows(c.order(CompareQuery(list: .missing))).map(\.url) == ["https://e.com/c?x=1", "https://e.com/c?x=2"])
            #expect(c.summary.diff(.titleMissing).counts == [.fixed: 1])
        }
    }

    @Test func slashAndCaseAreDifferentPages() throws {
        try Self.compare(Self.site([Page("/About"), Page("/x")]), Self.site([Page("/about"), Page("/x/")])) { #expect($0.summary.count(.added) == 2 && $0.summary.count(.missing) == 2) }
        try Self.compare(Self.site([Page("/About")]), Self.site([Page("/about")]), .init(lowercase: true)) { #expect($0.summary.count(.added) == 0 && $0.summary.count(.missing) == 0) }
    }

    @Test func brokenRuleIsReported() throws {
        try Self.compare(Self.site([]), Self.site([]), Self.rules(("^https://", "://"))) { c throws in
            #expect(c.summary.count(.different) == 0)
            #expect(c.summary.notes.contains { $0.contains("сопоставляются без правил") }, "\(c.summary.notes)")
        }
    }

    // MARK: Списки и поля

    @Test func responses() throws {
        func pages(_ s: [Int]) -> CrawlData { Self.site(s.enumerated().map { i, status in Page("/\(i)") { p in
            if status == 0 { p.state = .failed } else if status == 1 { p.state = .blockedByRobots } else { p.status = status }
            if status == 200 { p.html.titles = [] }
        } }) }
        //                       0    1    2    3    4    5    6    7    8
        try Self.compare(pages([200, 200, 200, 404, 404, 200, 429, 200, 500]), pages([404, 500, 429, 500, 200, 0, 200, 1, 404])) { c throws in
            #expect(try Self.paths(c, .newErrors) == ["/0", "/1"])
            #expect(try Self.paths(c, .becameNonIndexable) == ["/5", "/7"])
            // Про 429 не известно, индексировалась ли страница.
            #expect(try Self.paths(c, .becameIndexable) == ["/4"])
            // У главной стало меньше входящих: ссылаются только страницы с кодом 200.
            #expect(try Self.paths(c, .changed) == ["/"] + (0...8).map { "/\($0)" })
            #expect(try Self.paths(c, .titleChanged) == [])
            // Не загрузилась – не «исправлено»; 404 – страница ответила, проблемы на ней нет.
            #expect(try Self.paths(c, .titleMissing, .fixed) == ["/0", "/1"])
            #expect(try Self.paths(c, .titleMissing, .appeared) == ["/4"])
            #expect(c.summary.diff(.titleMissing).unknownBefore == 1 && c.summary.diff(.titleMissing).unknownAfter == 3)
            #expect(try Self.paths(c, .client4xx, .fixed) == ["/3", "/4"])
            #expect(try Self.paths(c, .connectionError, .appeared) == ["/5"])
        }
    }

    @Test func newBrokenPageIsInBothLists() throws {
        try Self.compare(Self.site([]), Self.site([Page("/x") { $0.status = 404 }])) { c throws in
            #expect(try Self.paths(c, .added) == ["/x"] && Self.paths(c, .newErrors) == ["/x"] && Self.paths(c, .becameNonIndexable) == [])
            #expect(try Self.paths(c, .client4xx, .added) == ["/x"] && Self.paths(c, .brokenInternalLinks, .appeared) == ["/"])
        }
    }

    @Test func noindexAndText() throws {
        let edits: [(inout Page) -> Void] = [
            { $0.html.metaRobots = ["noindex"] }, { $0.html.wordCount = 550 }, { $0.html.wordCount = 551 }, { $0.html.wordCount = 449 }, { $0.html.contentHash = "другой" },
            { $0.html.descriptions = [""] }, { $0.html.titles = ["чай /6 – Каталог китайского чая с доставкой"] },
        ]
        let after = Self.site(edits.enumerated().map { i, edit in Page("/\(i)", edit) })
        try Self.compare(Self.site(edits.indices.map { Page("/\($0)") }), after) { c throws in
            #expect(try c.rows(c.order(CompareQuery(list: .changed))).map { $0.changesText } == [
                "Индексируемость: Индексируется → noindex; Meta robots: нет → noindex", "Слов: 500 → 551", "Слов: 500 → 449", "Текст: изменился",
                "Description: \(Page("/5").html.descriptions[0]) → (пусто)", "Title: Чай /6 – каталог китайского чая с доставкой → чай /6 – Каталог китайского чая с доставкой",
            ])
            #expect(try Self.paths(c, .becameNonIndexable) == ["/0"])
            #expect(try Self.paths(c, .noindex, .appeared) == ["/0"])
        }
        try Self.compare(Self.site(edits.indices.map { Page("/\($0)") }), after, .init(percent: 0)) { #expect($0.summary.count(.changed) == 7) }
        try Self.compare(Self.site(edits.indices.map { Page("/\($0)") }), after, .init(percent: 50)) { #expect($0.summary.count(.changed) == 4) }
    }

    /// Статусы проверок и числа списков против прямого перебора на случайных обходах.
    @Test(arguments: 1...20) func issueStatusesMatchBruteForce(_ seed: UInt64) throws {
        var (b, a) = (Self.unique(StoreAnalyzerTests.random(seed)), Self.unique(StoreAnalyzerTests.random(seed + 1000)))
        // Без пропусков в данных: о них – свои тесты.
        for (d, k) in [(b, 0), (a, 1)] {
            var d = d
            d.config.mode = .spider
            d.sitemapIds.insert(0)
            for i in d.pages.indices {
                if d.pages[i].state != .fetched || d.pages[i].statusCode == 429 { (d.pages[i].state, d.pages[i].statusCode, d.pages[i].html) = (.fetched, 404, nil) }
                guard d.pages[i].html != nil else { continue }
                d.pages[i].html!.totalWords = d.pages[i].html!.wordCount
                d.pages[i].html!.insecureResources = d.pages[i].html!.insecureResources ?? 0
                d.pages[i].html!.anchorIds = d.pages[i].html!.anchorIds ?? PageAnchors.pack([])
                d.pages[i].html!.schemaTypes = d.pages[i].html!.schemaTypes ?? SchemaTypes()
            }
            if k == 0 { b = d } else { a = d }
        }
        try Self.compare(b, a) { c throws in
            let (old, new) = (Set(b.pages.map(\.url)), Set(a.pages.map(\.url)))
            #expect(c.summary.count(.added) == new.subtracting(old).count && c.summary.count(.missing) == old.subtracting(new).count)
            for issue in IssueID.allCases {
                let was = Set(try c.before.results.pages(with: issue).map { b.url($0) }), now = Set(try c.after.results.pages(with: issue).map { a.url($0) })
                let expected: [CompareIssueStatus: Set<String>] = [.appeared: now.subtracting(was).intersection(old), .added: now.subtracting(old),
                                                                   .fixed: was.subtracting(now).intersection(new), .missing: was.subtracting(new)]
                #expect(c.summary.diff(issue).unknownText == nil, "\(issue)")
                for status in CompareIssueStatus.allCases {
                    let rows = try c.rows(c.order(CompareQuery(list: .all, issue: issue, issueStatus: status)))
                    #expect(Set(rows.map { $0.after.map { a.url($0.id) } ?? b.url($0.before!.id) }) == expected[status]!, "\(issue) \(status)")
                    #expect(c.summary.diff(issue).count(status) == rows.count, "\(issue) \(status)")
                }
            }
        }
    }

    // MARK: Старые обходы

    /// Обход прежней версии: колонок нет, признаков ссылок нет. `half` – начат прежней, продолжен новой.
    static func makeOld(_ file: URL, half: Bool = false) throws {
        let db = try SQLiteDB(path: file.path, readOnly: false)
        for (name, _) in SchemaV2.addedColumns { try db.exec(half ? "UPDATE pages SET \(name) = NULL WHERE id % 2 = 0" : "ALTER TABLE pages DROP COLUMN \(name)") }
        // Слова, хеш и первый H2 – по всему тексту: проблем с ними там не было.
        try db.exec("UPDATE pages SET word_count = word_count + 400, content_hash = 'весь текст ' || id, h2 = 'Меню', h2_key = id" + (half ? " WHERE id % 2 = 0" : ""))
        try db.exec("UPDATE links SET rel = rel & 7" + (half ? " WHERE source % 2 = 0" : ""))
    }

    /// Всё, чего прежние версии не записывали, – на каждой странице.
    static func problems(_ i: Int) -> Page {
        Page("/\(i)") {
            $0.html.wordCount = 50
            // Полные дубли через одну: остальные – почти дубли.
            if i % 2 == 0 { $0.html.contentHash = "один" }
            $0.html.headings = [Heading(level: 1, text: "Чай \(i)"), Heading(level: 2, text: "Меню", excluded: true)]
            $0.html.textSketch = TextSketch.make((0..<200).map { "слово\($0)" }.joined(separator: " "))
            $0.html.insecureResources = 2
            $0.html.fragmentLinks = [FragmentLink(target: 0, fragment: "нет")]
            $0.html.schemaFaults = [SchemaFault(type: "Offer", field: "price", source: .google, microdata: false, count: 1)]
            $0.html.jsonLDErrors = [JSONLDError(block: 1, line: 1, column: 7, inPage: true, reason: .comma)]
        }
    }
    static let newIssues: [IssueID] = [.lowWordCount, .duplicateContent, .nearDuplicateContent, .h2Missing, .mixedContent, .brokenAnchors, .jsonLDInvalid, .schemaFieldMissing, .protocolRelativeLinks]

    @Test(arguments: [false, true]) func oldCrawlHasNoFalseChanges(half: Bool) throws {
        var d = Self.site((1...10).map(Self.problems))
        for i in d.links.indices where d.links[i].kind == .anchor { d.links[i].rel = [.protocolRelative] }
        for oldIsBefore in [true, false] {
            try Self.compare(d, d, prepare: { try Self.makeOld(oldIsBefore ? $0 : $1, half: half) }) { c throws in
                #expect(try c.rows(c.order(CompareQuery())).map { $0.changesText } == [])
                for issue in c.summary.changedIssues {
                    let diff = c.summary.diff(issue)
                    #expect(!diff.isChanged && Self.newIssues.contains(issue), "\(issue) \(diff)")
                    let isText = [.lowWordCount, .duplicateContent, .nearDuplicateContent, .h2Missing].contains(issue)
                    #expect((diff.countedDifferently > 0) == isText && (diff.unknownBefore > 0) == (oldIsBefore && !isText) && (diff.unknownAfter > 0) == !(oldIsBefore || isText), "\(issue)")
                }
                #expect(Set(c.summary.changedIssues) == Set(Self.newIssues), "\(c.summary.changedIssues)")
                let side = oldIsBefore ? "до" : "после"
                #expect(c.summary.notes.count == 5 && c.summary.notes[0].hasPrefix("Текст посчитан по-разному"), "\(c.summary.notes)")
                #expect(c.summary.notes.dropFirst(2).allSatisfy { $0.hasPrefix("В обходе «\(side)» нет данных\(half ? " у 6 из 11 страниц" : ""):") }, "\(c.summary.notes)")
            }
        }
        // Оба старые – сравнивать можно всё, что в них есть.
        try Self.compare(d, d, prepare: { try Self.makeOld($0); try Self.makeOld($1) }) { #expect($0.summary.notes == [] && $0.summary.changedIssues == []) }
    }

    /// В 0.13 слова соседних тегов в H1 склеивались: это не «H1 изменился» и не «H1 стал совпадать с title».
    @Test func gluedH1IsNotAChange() throws {
        func page(_ h1: String) -> Page { Page("/x") { $0.html.headings[0].text = h1; $0.html.titles = ["Чай улун – каталог китайского чая с доставкой"] } }
        let new = Self.site([page("Чай улун – каталог китайского чая с доставкой")]), old = Self.site([page("Чайулун – каталог китайского чая с доставкой")])
        try Self.compare(old, new, prepare: { before, _ in try Self.makeOld(before) }) { c throws in
            #expect(c.summary.count(.different) == 0)
            #expect(c.summary.diff(.h1EqualsTitle).countedDifferently == 1 && !c.summary.diff(.h1EqualsTitle).isChanged)
        }
        try Self.compare(old, new) { #expect($0.summary.count(.h1Changed) == 1 && $0.summary.diff(.h1EqualsTitle).count(.appeared) == 1) }
    }

    @Test func differentContentArea() throws {
        let d = Self.site([Page("/x")])
        var e = Self.site([Page("/x") { ($0.html.wordCount, $0.html.contentHash) = (100, "другой") }])
        e.config.contentExclusion = ContentExclusion(list: "nav, .menu")
        try Self.compare(d, e) { c throws in
            #expect(c.summary.count(.different) == 0 && c.summary.diff(.lowWordCount).countedDifferently == 1)
            #expect(c.summary.notes[0].contains("«до» – без nav, header, footer; «после» – без nav, .menu"), "\(c.summary.notes)")
            #expect(c.summary.settings.map(\.name) == ["Не считалось текстом"])
        }
        // Порядок имён ничего не меняет.
        e.config.contentExclusion = ContentExclusion(list: "footer, header, nav")
        try Self.compare(d, e) { #expect($0.summary.count(.changed) == 1 && $0.summary.notes == [] && $0.summary.settings == []) }
    }

    @Test func sitemapAndListMode() throws {
        var d = Self.site([Page("/x")])
        d.sitemapIds = [0]
        var e = d
        e.sitemapIds = []
        try Self.compare(e, d) { #expect($0.summary.diff(.notInSitemap).unknownBefore == 1 && $0.summary.notes == ["В обходе «до» нет sitemap: проверки по нему не сравниваются."]) }
        e = d
        (e.config.mode, e.config.listURLs) = (.list, d.urls)
        try Self.compare(e, d) { c throws in
            #expect(c.summary.diff(.fewInlinks).unknownBefore == 1 && c.summary.count(.different) == 0)
            #expect(c.summary.settings.map(\.name) == ["Режим"])
        }
        // В списке нет ни битой страницы, ни половины ссылающихся: ссылка не исправлена, а входящих не стало меньше.
        let spider = Self.site((1...6).map { Page("/\($0)") { $0.html.titles = ["Один title на все страницы каталога чая"] } } + [Page("/x") { $0.status = 404 }])
        var list = spider
        (list.config.mode, list.config.listURLs) = (.list, ["https://e.com/", "https://e.com/1"])
        list.pages = Array(list.pages.prefix(2))
        list.links.removeAll { $0.source > 1 }
        try Self.compare(spider, list) { c throws in
            #expect(c.summary.count(.changed) == 0 && c.summary.count(.missing) == 6)
            #expect(c.summary.diff(.brokenInternalLinks).unknownAfter == 1 && c.summary.diff(.titleDuplicate).unknownAfter == 1)
            #expect(c.summary.issues.values.allSatisfy { $0.count(.fixed) == 0 && $0.count(.appeared) == 0 }, "\(c.summary.issues)")
        }
        try Self.compare(list, spider) { #expect($0.summary.count(.changed) == 0 && $0.summary.diff(.brokenInternalLinks).unknownBefore == 1 && $0.summary.diff(.brokenInternalLinks).count(.appeared) == 0) }
        try Self.compare(list, list) { #expect($0.summary.count(.different) == 0 && $0.summary.changedIssues == [] && $0.summary.notes == []) }
    }

    // MARK: Свои поля

    /// Одинаковые наборы сравниваются, разные – нет (P-1066).
    @Test func customFields() throws {
        func site(_ values: [[FieldValue]?], _ fields: [String] = ["Цена=>.price", "Код=>.sku", "Долго=>/a+/"]) -> CrawlData {
            var d = Self.site(values.indices.dropFirst().map { Page("/p\($0)") })
            d.config.customFields = fields.map { CustomField(argument: $0)! }
            for (i, v) in values.enumerated() { d.pages[i].html?.customFields = v }
            return d
        }
        func price(_ text: String?, _ code: String = "A", matches: Int = 1, slow: FieldValue = FieldValue()) -> [FieldValue] { [FieldValue(text, matches: matches), FieldValue(code, matches: 1), slow] }
        // Цена другая; пропала; то же значение при другом числе совпадений; не посчитано; страницу обошла версия без полей.
        let before = site([price("1 ₽"), price("100 ₽"), price("5 ₽"), price("7 ₽"), price("8 ₽", slow: FieldValue("aa", matches: 1)), nil])
        let after = site([price("1 ₽"), price("120 ₽", "B"), price(nil, matches: 0), price("7 ₽", matches: 2), price("8 ₽", slow: .stopped), price("9 ₽")])
        try Self.compare(before, after) { c throws in
            let rows = try c.rows(c.order(CompareQuery()))
            #expect(rows.map(\.changed) == [[.customFields], [.customFields]] && c.summary.count(.changed) == 2)
            #expect(rows.map { $0.changesText } == ["Цена: 100 ₽ → 120 ₽; Код: A → B", "Цена: 5 ₽ → нет"])
            #expect(c.summary.settings == [] && c.summary.notes == [])
            try StoreAnalyzerTests.inTemporaryDirectory { dir in
                try c.writeAll(to: dir)
                let csv = try String(contentsOf: dir.appendingPathComponent(CrawlComparison.pagesFile), encoding: .utf8)
                #expect(csv.contains(";Свои поля;Вес до;") && csv.contains("\"Цена: 100 ₽ → 120 ₽; Код: A → B\""), "\(csv)")
            }
        }
        try Self.compare(before, site([price("1 ₽"), price("120 ₽")], ["Цена=>.cost", "Код=>.sku", "Долго=>/a+/"])) { c throws in
            #expect(try c.rows(c.order(CompareQuery(list: .all))).allSatisfy { !$0.changed.contains(.customFields) })
            #expect(c.summary.notes == ["Свои поля у обходов заданы по-разному и поэтому не сравниваются."] && c.summary.settings.map(\.name) == ["Свои поля"])
        }
        try Self.compare(Self.site([Page("/p1")]), site([price("1 ₽"), price("120 ₽")])) { c throws in
            #expect(c.summary.count(.different) == 0 && c.summary.settings == [.init(name: "Свои поля", before: "нет", after: "Цена=>.price, Код=>.sku, Долго=>/a+/")])
        }
    }

    // MARK: Настройки, пороги, файлы

    @Test func settings() throws {
        var a = CrawlConfig()
        a.rewriteRules = [URLRewriteRule(pattern: "a", replacement: "b")]
        a.customHeaders = [CustomHeader(name: "X-Token")]
        // Те же по смыслу, но с другими id.
        var b = a
        b.rewriteRules = [URLRewriteRule(pattern: "a", replacement: "b")]
        b.customHeaders = [CustomHeader(name: "X-Token")]
        // Скорость и пороги на содержимое не влияют.
        (b.concurrency, b.delayMs, b.thresholds.titleMax) = (1, 5000, 10)
        #expect(CrawlComparison.differences(a, b, start: ("", ""), comparesText: true) == [])
        b = CrawlConfig()
        (b.mode, b.scope, b.maxDepth, b.userAgentPreset, b.robotsMode, b.useSitemap, b.login, b.acceptCookies) = (.spider, .subfolder, 3, .googlebot, .ignore, false, "demo", true)
        (b.includePatterns, b.excludePatterns, b.ignoredParams, b.skipExtensions, b.maxBodyBytes, b.timeoutSeconds, b.lowercaseURLs) = (["/a"], ["/b"], [], ["jpg"], 1024 * 1024, 5, true)
        b.contentExclusion = ContentExclusion(list: "")
        let found = CrawlComparison.differences(a, b, start: ("https://e.com/", "https://e.com/a/"), comparesText: true)
        #expect(found.map(\.name) == ["Стартовый адрес", "Границы", "Предел глубины", "User-Agent", "Запреты robots.txt", "Sitemap", "Только адреса по правилам", "Без адресов по правилам",
                                      "Игнорируемые параметры", "Переписывание адресов", "Не загружались файлы", "Предел размера страницы", "Тайм-аут", "Вход по паролю", "Свои заголовки",
                                      "Cookie", "Не считалось текстом"])
        #expect(found[2] == .init(name: "Предел глубины", before: "нет", after: "3"))
        #expect(found[9] == .init(name: "Переписывание адресов", before: "a → b", after: "нижний регистр"))
    }

    /// Пороги для обоих – из «после», файлы при этом не меняются.
    @Test func thresholdsOfAfterAndFilesAreNotTouched() throws {
        let d = Self.site([Page("/x")])
        var e = d
        e.config.thresholds.titleMax = 10
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let files = [try StoreAnalyzerTests.save(d, in: dir), try StoreAnalyzerTests.save(e, in: dir)]
            // У «до» готовые результаты со своими порогами, у «после» их нет вовсе.
            _ = try StoreAnalyzer.analyze(files[0])
            func state() throws -> [String] { try files.map { "\(SHA256.hash(data: try Data(contentsOf: $0)))" } + FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }
            let was = try state()
            let c = try CrawlComparison.make(before: files[0], after: files[1])
            #expect(c.summary.changedIssues == [] && c.before.summary.count(.titleTooLong) == 2)
            #expect(c.summary.notes.count == 1 && c.summary.notes[0].hasPrefix("Пороги проверок у обходов разные") && c.summary.notes[0].hasSuffix("Отличаются: «Title длиннее 10 символов»."), "\(c.summary.notes)")
            try StoreAnalyzerTests.inTemporaryDirectory { try c.writeAll(to: $0) }
            #expect(try state() == was)
            #expect(try CrawlResults.saved(in: files[0])?.summary.count(.titleTooLong) == 0)
        }
    }

    @Test func unfinishedCrawl() throws {
        try Self.compare(Self.before, Self.after, prepare: { _, after in
            try CrawlStore.open(at: after).write(StoreWrite(newURLs: [URLEntry(id: 500, url: "https://e.com/later")], queueAdd: [QueueItem(id: 500, depth: 1, priority: 0, seq: 0)]))
        }) { c throws in
            #expect(c.summary.notes == ["Обход «после» не закончен: обойдено 35, в очереди 1. «Пропала» и проверки по ссылкам и дублям – предварительно."])
        }
    }

    // MARK: CSV

    @Test func csv() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            try Self.compare(Self.before, Self.after) { c throws in
                try c.writeAll(to: dir)
                func lines(_ name: String) throws -> [[String]] {
                    try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8).split(separator: "\r\n").map { $0.split(separator: ";", omittingEmptySubsequences: false).map(String.init) }
                }
                let pages = try lines(CrawlComparison.pagesFile)
                #expect(pages.count == 6 && pages.allSatisfy { $0.count == 27 })
                #expect(Array(pages[3][0..<9]) == ["https://e.com/moved", "", "Есть в обоих", "200", "301", "1", "1", "Код, Конечный адрес редиректа, Индексируемость", "200 → 301"])
                #expect(Array(pages[5][0..<8]) == ["https://e.com/gone", "", "Пропала", "200", "", "1", "", ""])
                let issues = try lines(CrawlComparison.issuesFile)
                #expect(issues[1] == ["Нет H1", "Ошибка", "Ушла из проблемы", "https://e.com/h1"])
                #expect(issues.count == 8)
            }
            try Self.compare(Self.before, Self.before) { c throws in
                try c.writeAll(to: dir)
                for name in [CrawlComparison.pagesFile, CrawlComparison.issuesFile] {
                    #expect(try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8).split(separator: "\r\n").count == 1)
                }
            }
        }
    }
}
