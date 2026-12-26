import Foundation
import Testing
@testable import SEOparsCore

/// Анализ по файлу обхода (P-430, P-431): те же проблемы и метрики, что у `CrawlAnalyzer`.
@Suite struct StoreAnalyzerTests {
    // MARK: Файл и сверка

    /// Пишет обход в файл v2 тем же кодом, что обходчик: ссылки страницы – подряд.
    static func save(_ d: CrawlData, in dir: URL, grouped: Bool = true) throws -> URL {
        let file = dir.appendingPathComponent("\(UUID().uuidString).seocrawl")
        let store = try CrawlStore.create(at: file, config: d.config)
        let bySource = Dictionary(grouping: d.links, by: \.source)
        try store.write(StoreWrite(
            newURLs: d.urls.enumerated().map { URLEntry(id: Int32($0.offset), url: $0.element) }, pages: d.pages,
            links: grouped ? d.pages.flatMap { bySource[$0.id] ?? [] } : d.links, sitemapIds: Array(d.sitemapIds),
            sitemapFiles: d.sitemapFiles.flatMap { id, files in files.map { SitemapEntry(id: id, file: $0) } },
            meta: ["state": Data(CrawlState.finished.rawValue.utf8)].merging(d.startId.map { ["startId": Data(String($0).utf8)] } ?? [:]) { a, _ in a }
                .merging(d.robotsText.map { ["robots": Data($0.utf8)] } ?? [:]) { a, _ in a }))
        return file
    }

    static func inTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    /// Чем результаты отличаются от `CrawlAnalyzer` на содержимом файла.
    static func differences(_ r: CrawlResults, thresholds: Thresholds? = nil) throws -> [String] {
        var d = CrawlData(stored: try CrawlStore.open(at: r.file, readOnly: true).load())
        if let thresholds { d.config.thresholds = thresholds }
        return try r.differences(from: CrawlAnalyzer.analyze(d), d)
    }

    /// Обход → файл → оба анализа, с записью результатов в файл и во временную базу, в один и в несколько потоков. Возвращает ответ `CrawlAnalyzer`
    /// на самом `d`, а не на прочитанном из файла: ожидания сценарных тестов, записанные для него, верны и для рабочего движка (P-747-40).
    @discardableResult
    static func check(_ d: CrawlData, _ label: String = "", grouped: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) throws -> CrawlAnalysis {
        let a = CrawlAnalyzer.analyze(d)
        try inTemporaryDirectory { dir in
            let file = try save(d, in: dir, grouped: grouped)
            // Второй раз – кусками по нескольку строк: границы проходят посреди страниц.
            for (preliminary, sizes) in [(true, StoreAnalyzer.Sizes()), (false, .init(links: 5, ids: 3))] {
                var stages: [String] = []
                let r = try StoreAnalyzer.analyze(file, preliminary: preliminary, threads: preliminary ? 1 : 4, onStage: { stage, _ in stages.append(stage) }, sizes: sizes) {}
                #expect((r.notSaved != nil) == preliminary, sourceLocation: sourceLocation)
                #expect(grouped != stages.contains("ссылки не подряд"), "\(label)", sourceLocation: sourceLocation)
                #expect(try r.differences(from: a, d) == [], "\(label)", sourceLocation: sourceLocation)
            }
            #expect(try CrawlResults.saved(in: file) != nil, sourceLocation: sourceLocation)
        }
        return a
    }

    // MARK: Случайные обходы

    /// Обход, в котором намешано всё, на что смотрят проверки. `seed` задаёт его целиком.
    static func random(_ seed: UInt64) -> CrawlData {
        struct Generator: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9e37_79b9_7f4a_7c15
                var z = state
                z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
                z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
                return z ^ (z >> 31)
            }
        }
        var g = Generator(state: seed)
        func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &g) < percent }
        func pick<T>(_ a: [T]) -> T { a.randomElement(using: &g)! }
        func number(_ r: ClosedRange<Int>) -> Int { .random(in: r, using: &g) }

        let site = chance(80) ? "https://e.com" : "http://e.com"
        let paths = ["a", "b_c", "cat/cat", "x//y", "search", "p%20q", "%D1%87%D0%B0%D0%B9", "A", "a/", String(repeating: "long-", count: 25), "p?s=1", "p?page=2"]
        var c = CrawlConfig()
        c.startURL = site + "/"
        c.mode = chance(15) ? .list : .spider
        c.userAgentPreset = pick(UserAgentPreset.allCases)
        c.thresholds.nearDuplicateIndexableOnly = chance(70)
        c.thresholds.nearDuplicatePercent = pick([80, 90, 97])
        c.thresholds.outInternalMax = pick([5, 1000])
        c.thresholds.outExternalMax = pick([1, 10])
        c.thresholds.maxClickDepth = pick([1, 3])
        var d = CrawlData(config: c)
        let count = number(2...45)
        // Свои адреса, часть не загружена, затем чужие.
        for i in 0..<(count + 6) {
            let path = i == 0 ? "" : chance(50) ? "\(pick(paths))\(chance(30) ? "" : String(i))" : "p\(i)"
            d.urls.append((chance(6) ? "http://e.com" : site) + "/" + path)
        }
        let own = Int32(d.urls.count)
        d.urls += ["https://e.org/a", "https://e.org/b", "http://localhost:3000/", "http://127.0.0.1/x"]
        d.startId = 0

        let texts = ["", "Чай", "ЧАЙ ", "Пуэр шен и шу: чем отличаются и что выбрать новичку", String(repeating: "Очень длинный заголовок ", count: 8)]
        let sketches = (0..<4).map { n in Array(TextSketch.make((0..<200).map { "слово\($0 * (n / 2 + 1))" }.joined(separator: " "))!) }
        for id in 0..<Int32(count + 6) where id == 0 && chance(97) || id > 0 && chance(88) {
            var p = PageRecord(id: id, url: d.urls[Int(id)], state: chance(5) ? .blockedByRobots : chance(5) ? .failed : .fetched)
            p.statusCode = p.state == .blockedByRobots ? 0 : pick([200, 200, 200, 200, 200, 200, 301, 302, 404, 429, 500, 204])
            p.responseTimeMs = pick([10, 1500, 1501])
            if chance(10) { p.headers["x-robots-tag"] = pick(["noindex", "nofollow", "googlebot: noindex", "yandex: none", "max-snippet: 0"]) }
            if chance(5) { p.sniffedHTML = true }
            if p.isRedirect {
                if chance(90) {
                    p.redirectTo = chance(10) ? id : Int32(number(0...(d.urls.count - 1)))
                    p.redirectURL = d.urls[Int(p.redirectTo!)]
                    d.links.append(LinkRecord(source: id, target: p.redirectTo!, anchor: "", rel: [], kind: .redirect, zone: .other, external: p.redirectTo! >= own))
                } else if chance(50) { p.redirectURL = "мусор" }
            } else if p.statusCode < 300, p.state == .fetched || chance(50), chance(95) {
                var h = HTMLInfo()
                h.titles = chance(8) ? [] : (0..<pick([1, 1, 1, 2])).map { _ in pick(texts) }
                h.descriptions = chance(8) ? [] : (0..<pick([1, 1, 2])).map { _ in pick(texts) }
                h.headings = (0..<number(0...6)).map { _ in Heading(level: pick([1, 1, 2, 2, 3, 4, 6]), text: pick(texts), excluded: chance(20) ? true : nil) }
                if chance(20) { h.metaRobots = [pick(["noindex, follow", "nofollow", "none", "all"])] }
                if chance(10) { h.metaGooglebot = ["noindex"] }
                if chance(10) { h.metaYandex = ["nofollow"] }
                if chance(20) { h.metaRefresh = pick(["", "0; url=/a", "5"]) }
                if chance(20) { h.headCount = pick([0, 1, 2]); h.bodyCount = pick([0, 1, 2]) }
                if chance(5) { h.headBreaker = "<img>" }
                h.wordCount = pick([0, 5, 199, 200, 500])
                h.contentHash = chance(5) ? "" : "hash\(number(0...20))"
                if chance(70) { h.totalWords = h.wordCount + pick([0, 50]) }
                if chance(60) {
                    var sketch = pick(sketches)
                    for _ in 0..<number(0...20) { sketch[number(0...255)] = UInt8(number(1...255)) }
                    h.textSketch = Data(sketch)
                }
                if chance(30) { h.scriptCount = pick([0, 3]); h.scriptOnlyLinks = pick([0, 25]); h.anchorTargets = pick([0, 30]) }
                (h.imagesWithoutAlt, h.imagesEmptyAlt) = (pick([0, 0, 2]), pick([0, 0, 1]))
                h.altLengths = pick([[], [100], [101, 3]])
                if chance(30) { h.insecureResources = pick([0, 2]) }
                if chance(50) {
                    h.schemaTypes = pick([SchemaTypes(), SchemaTypes(jsonLD: ["Product", "Offer"]), SchemaTypes(jsonLD: ["Product"], microdata: ["BreadcrumbList"]), SchemaTypes(microdata: ["Store"])])
                    if chance(20) { h.schemaFaults = [SchemaFault(type: "Offer", field: "price", source: pick([.google, .yandex, [.google, .yandex]]), microdata: chance(50), count: number(1...3))] }
                    if chance(20) { h.jsonLDErrors = [JSONLDError(block: 1, line: number(1...90), column: 7, inPage: chance(80), reason: pick([.comma, .end, .tooLarge]))] }
                }
                if chance(70) { h.anchorIds = PageAnchors.pack(Set(["est", "чай"].filter { _ in chance(70) }.map(PageAnchors.hash))) }
                if chance(20) { h.fragmentLinks = (0..<number(1...3)).map { _ in FragmentLink(target: Int32(number(0...Int(own) - 1)), fragment: pick(["est", "net", "%D1%87%D0%B0%D0%B9"])) } }
                if chance(5) { p.truncated = true }
                func link(_ kind: LinkKind, _ target: Int32, _ anchor: String = "", _ rel: RelFlags = []) {
                    d.links.append(LinkRecord(source: id, target: target, anchor: anchor, rel: rel, kind: kind, zone: .content, external: target >= own))
                }
                // Цели повторяются: склейка повторов – самое тонкое место.
                let near = (0..<4).map { _ in Int32(number(0...(d.urls.count - 1))) }
                for _ in 0..<number(0...14) {
                    let rel = RelFlags(rawValue: chance(35) ? UInt8(number(0...31)) : 0)
                    link(chance(80) ? .anchor : .image, chance(50) ? pick(near) : Int32(number(0...(d.urls.count - 1))),
                         pick(["", " ", "→", "здесь", "Подробнее…", "Ещё", "Чай пуэр, шен, 2020 год, Юньнань", "«Каталог чая и посуды для церемоний»", "Чай"]), rel)
                }
                if chance(50) {
                    h.canonicals = (0..<pick([1, 1, 2, 3])).map { _ in pick([d.urls[Int(id)], "/a", "//e.com/a", " "]) }
                    for _ in h.canonicals where chance(90) { link(.canonical, chance(60) ? id : Int32(number(0...(d.urls.count - 1)))) }
                }
                if chance(35) {
                    h.hreflang = (0..<number(1...4)).map { _ in Hreflang(lang: pick(["ru", "en-GB", "en-UK", "x-default", "X-Default"]), href: "/") }
                    for l in h.hreflang where chance(90) { link(.hreflang, chance(30) ? id : Int32(number(0...min(8, d.urls.count - 1))), l.lang) }
                }
                p.html = h
            }
            d.pageIndex[id] = d.pages.count
            d.pages.append(p)
        }
        if chance(60) {
            for id in 0..<own where chance(40) {
                d.sitemapIds.insert(id)
                d.sitemapFiles[id] = chance(20) ? ["/1.xml", "/2.xml"] : ["/1.xml"]
            }
        }
        // P-747-32: правило есть и у загруженных страниц, и у закрытых, а у части обходов – только состояние, как в 0.15.0. Без случайных чисел: остальной обход
        // от этого не меняется.
        if seed % 3 > 0 {
            for i in d.pages.indices where d.pages[i].state == .blockedByRobots || seed % 3 == 2 && (Int(d.pages[i].id) + Int(seed)) % 7 == 0 {
                d.pages[i].robotsRule = "Disallow: /\(d.pages[i].id % 3) (User-agent: *)"
            }
        }
        return d
    }

    /// Главная сверка: каждая проверка хоть раз сработала, и оба движка всегда согласны.
    @Test func randomCrawlsMatch() throws {
        var seen: Set<IssueID> = []
        var answers = ""
        for seed in 0..<150 {
            let d = Self.random(UInt64(seed)), a = try Self.check(d, "seed \(seed)")
            seen.formUnion(a.issues.keys)
            for p in d.pages {
                let m = a.metrics[p.id]!
                answers += "\(p.id) \(m.depth ?? -1) \(m.inlinks) \(m.uniqueInlinks) \(m.weightRank ?? -1) \(m.indexability.code) \(m.issues.map(\.rawValue).sorted())\n"
            }
        }
        #expect(Set(IssueID.allCases).subtracting(seen) == [])
        // Правила изменились, а отметка прежняя – приложение показывало бы старые результаты из файлов обхода.
        #expect(StoreAnalyzer.rulesVersion == 4 && SchemaV2.key(answers) == -131469148942707789,
                "Ответы проверок изменились: поднимите StoreAnalyzer.rulesVersion и впишите сюда \(SchemaV2.key(answers) ?? 0)")
        // Проблемы страницы хранятся в 128 битах.
        #expect(IssueID.allCases.count <= 128)
    }

    /// Файл, в котором ссылки одной страницы лежат не подряд: запасной путь, ответ тот же.
    /// «й» и «ё» одним знаком и двумя – один и тот же текст (P-747-24).
    @Test func composedAndDecomposedLettersAreDuplicates() throws {
        var d = CrawlData(config: CrawlConfig())
        d.config.startURL = "https://e.com/"
        d.startId = 0
        let text = "Чёрный чай"
        for (i, t) in [text.precomposedStringWithCanonicalMapping, text.decomposedStringWithCanonicalMapping].enumerated() {
            var p = PageRecord(id: Int32(i), url: "https://e.com/\(i)", state: .fetched)
            p.statusCode = 200
            p.contentType = "text/html"
            var h = HTMLInfo()
            h.titles = [t]
            h.descriptions = [t]
            h.headings = [Heading(level: 1, text: t), Heading(level: 2, text: t)]
            p.html = h
            d.urls.append(p.url)
            d.pageIndex[p.id] = d.pages.count
            d.pages.append(p)
        }
        try Self.check(d)
        try Self.inTemporaryDirectory { dir in
            let issues = try StoreAnalyzer.analyze(Self.save(d, in: dir)).summary.issues
            for id in [IssueID.titleDuplicate, .descriptionDuplicate, .h1Duplicate, .h2Duplicate] { #expect(issues[id.rawValue] == 2, "\(id)") }
        }
    }

    @Test func scatteredLinksMatch() throws {
        for seed in 200..<215 {
            var d = Self.random(UInt64(seed))
            // Порядок ссылок внутри страницы прежний: от него зависит, какой canonical первый.
            let bySource = Dictionary(grouping: d.links, by: \.source)
            let longest = bySource.values.map(\.count).max() ?? 0
            guard d.links.count > longest else { continue }
            d.links = (0..<longest).flatMap { i in d.pages.compactMap { p in bySource[p.id].flatMap { i < $0.count ? $0[i] : nil } } }
            try Self.check(d, "seed \(seed)", grouped: false)
        }
    }

    @Test func emptyCrawl() throws {
        try Self.check(SFChecksTests.crawl([]))
    }

    // MARK: Трудные места – с ожидаемым ответом, а не только сверкой

    static func link(_ s: Int32, _ t: Int32, _ kind: LinkKind = .anchor, _ rel: RelFlags = [], external: Bool = false) -> LinkRecord {
        LinkRecord(source: s, target: t, anchor: "Каталог чая", rel: rel, kind: kind, zone: .content, external: external)
    }

    static func redirect(_ id: Int32, to: Int32?, _ url: String? = nil) -> PageRecord {
        var p = PageRecord(id: id, url: "https://e.com/\(id)", state: .fetched)
        p.statusCode = 301
        p.redirectTo = to
        p.redirectURL = url ?? to.map { "https://e.com/\($0)" }
        return p
    }

    @Test func redirects() throws {
        let pages = [SFChecksTests.page(0, "https://e.com/0"), Self.redirect(1, to: 2), Self.redirect(2, to: 3), SFChecksTests.page(3, "https://e.com/3"),
                     Self.redirect(4, to: 5), Self.redirect(5, to: 4), Self.redirect(6, to: 6), Self.redirect(7, to: 8), Self.redirect(9, to: nil, "https://[")]
        var d = SFChecksTests.crawl(pages, links: [
            // На 3 – напрямую с nofollow и через цепочку без него: вес идёт по цепочке.
            Self.link(0, 1), Self.link(0, 3, .anchor, .nofollow), Self.link(0, 4), Self.link(0, 7), Self.link(0, 9),
            Self.link(1, 2, .redirect), Self.link(2, 3, .redirect), Self.link(4, 5, .redirect), Self.link(5, 4, .redirect), Self.link(6, 6, .redirect), Self.link(7, 8, .redirect),
        ])
        d.urls[8] = "https://e.com/8"
        try Self.check(d)
        try Self.inTemporaryDirectory { dir in
            let r = try StoreAnalyzer.analyze(Self.save(d, in: dir))
            #expect(try r.pages(with: .redirectChain) == [1] && r.pages(with: .redirectLoop) == [4, 5, 6])
            #expect(try r.redirect(1) == RedirectInfo(finalId: 3, finalURL: "https://e.com/3", finalStatus: 200, hops: 2, loop: false))
            #expect(try r.redirect(6) == RedirectInfo(finalId: 6, finalURL: "https://e.com/6", finalStatus: 301, hops: 1, loop: true))
            #expect(try r.redirect(7) == RedirectInfo(finalId: 8, finalURL: "https://e.com/8", finalStatus: 0, hops: 1, loop: false))
            #expect(try r.redirect(9) == RedirectInfo(finalId: nil, finalURL: "https://[", finalStatus: 0, hops: 1, loop: false))
            #expect(try r.redirect(0) == nil)
            let m = try r.metrics([0, 2, 3])
            #expect((0...3).compactMap { m[$0]?.depth } == [0, 2, 1] && m[3]?.uniqueInlinks == 1 && m[0]?.redirectOutlinks == 4)
            #expect(r.summary.graph?.edges == 1 && (r.summary.graph?.leaks.redirects ?? 0) > 0)
        }
    }

    @Test func hreflangAndSitemap() throws {
        func page(_ id: Int32, _ langs: [String]) -> PageRecord {
            SFChecksTests.page(id, "https://e.com/\(id)") { h in h.hreflang = langs.map { Hreflang(lang: $0, href: "/") } }
        }
        var missing = PageRecord(id: 3, url: "https://e.com/3", state: .fetched)
        missing.statusCode = 404
        // 0 и 1 ссылаются друг на друга, 2 – на 0 без ответа, на 404 и не на себя; у 4 связи не записаны, как в старых обходах.
        var d = SFChecksTests.crawl([page(0, ["ru", "en", "x-default"]), page(1, ["ru", "en"]), page(2, ["ru"]), missing, page(4, ["ru"])], links: [
            Self.link(0, 0, .hreflang), Self.link(0, 1, .hreflang), Self.link(1, 0, .hreflang), Self.link(1, 1, .hreflang),
            Self.link(2, 0, .hreflang), Self.link(2, 3, .hreflang), Self.link(0, 4),
        ])
        d.sitemapIds = [1, 3, 4]
        d.sitemapFiles = [1: ["/a.xml", "/b.xml"], 3: ["/a.xml"], 4: ["/a.xml"]]
        try Self.check(d)
        try Self.inTemporaryDirectory { dir in
            let r = try StoreAnalyzer.analyze(Self.save(d, in: dir))
            let expected: [IssueID: [Int32]] = [
                .hreflangNoReturn: [2], .hreflangNoSelf: [2], .hreflangTargetNon200: [2], .hreflangNoXDefault: [1, 2, 4],
                .notInSitemap: [0, 2], .inMultipleSitemaps: [1], .orphanPages: [1], .nonIndexableInSitemap: [3], .fewInlinks: [4],
            ]
            for (issue, pages) in expected { #expect(try r.pages(with: issue) == pages, "\(issue)") }
            #expect(try r.pages(with: .hreflangNoXDefault, after: 1, limit: 1) == [2])
            #expect(r.summary.count(.hreflangNoXDefault) == 3 && r.summary.count(.titleMissing) == 0 && r.summary.pages == 5 && r.summary.indexable == 4)
        }
    }

    /// В списке URL входящие неполные: ни веса, ни глубины, ни проверок по входящим.
    @Test func listMode() throws {
        let d = SFChecksTests.crawl((0..<3).map { SFChecksTests.page($0, "https://e.com/\($0)") }, links: [Self.link(0, 1, .anchor, .nofollow)]) { $0.mode = .list }
        try Self.check(d)
        try Self.inTemporaryDirectory { dir in
            let r = try StoreAnalyzer.analyze(Self.save(d, in: dir))
            let m = try #require(try r.metrics([1])[1])
            #expect(m.inlinks == 1 && m.weight == nil && m.weightRank == nil && m.depth == nil && r.summary.graph == nil)
            #expect(try r.pages(with: .fewInlinks).isEmpty && r.pages(with: .nofollowInlinksOnly).isEmpty && r.pages(with: .noInternalOutlinks) == [1, 2])
        }
    }

    // MARK: Пороги и отметка

    /// Смена любого порога: ответ как у полного анализа, а ссылки заново читает только список анкоров.
    @Test func thresholdsAreRecalculatedWithoutLinks() throws {
        let changes: [(String, Set<String>, (inout Thresholds) -> Void)] = [
            ("числа", [], { t in
                (t.titleMin, t.titleMax, t.descriptionMin, t.descriptionMax, t.h1Max, t.h2Max) = (3, 40, 3, 40, 3, 3)
                (t.minWords, t.slowResponseMs, t.fewInlinksMax, t.maxClickDepth) = (6, 5, 1, 0)
                (t.outInternalMax, t.outExternalMax, t.urlMax, t.altMax, t.nearDuplicatePercent) = (1, 0, 15, 2, 50)
            }),
            ("только индексируемые", ["дубли и почти дубли"], { $0.nearDuplicateIndexableOnly.toggle() }),
            ("анкоры", ["ссылки", "дубли и почти дубли"], { $0.nonDescriptiveAnchors = ["чай"] }),
        ]
        for seed in 300..<312 {
            try Self.inTemporaryDirectory { dir in
                let file = try Self.save(Self.random(UInt64(seed)), in: dir)
                _ = try StoreAnalyzer.analyze(file)
                var t = try CrawlStore.open(at: file, readOnly: true).config().thresholds
                for (name, slow, change) in changes {
                    change(&t)
                    #expect(try CrawlResults.saved(in: file, thresholds: t) == nil)
                    var stages: Set<String> = []
                    let r = try StoreAnalyzer.analyze(file, thresholds: t) { stage, _ in stages.insert(stage) }
                    #expect(stages.intersection(["ссылки", "дубли и почти дубли"]) == slow, "\(name)")
                    #expect(try Self.differences(r, thresholds: t) == [], "\(name), seed \(seed)")
                    #expect(try CrawlResults.saved(in: file, thresholds: t)?.summary == r.summary)
                }
            }
        }
    }

    /// Отметка снимается сама: дописаны страницы (в том числе версией, которая о ней не знает), сменились пороги в файле.
    @Test func staleResultsAreNotUsed() throws {
        try Self.inTemporaryDirectory { dir in
            let file = try Self.save(Self.random(1), in: dir)
            #expect(try CrawlResults.saved(in: file) == nil)
            _ = try StoreAnalyzer.analyze(file)
            #expect(try CrawlResults.saved(in: file) != nil)
            let store = try CrawlStore.open(at: file)
            // Настройки, от которых анализ не зависит, ничего не меняют.
            var c = try store.config()
            c.delayMs += 1
            try store.saveConfig(c)
            #expect(try CrawlResults.saved(in: file) != nil)
            c.thresholds.titleMax += 1
            try store.saveConfig(c)
            #expect(try CrawlResults.saved(in: file) == nil)
            _ = try StoreAnalyzer.analyze(file)
            #expect(try CrawlResults.saved(in: file) != nil)
            // Страница без ссылок: последняя ссылка та же.
            try store.write(StoreWrite(newURLs: [URLEntry(id: 900, url: "https://e.com/900")], pages: [PageRecord(id: 900, url: "https://e.com/900", state: .failed)]))
            #expect(try CrawlResults.saved(in: file) == nil)
            #expect(try Self.differences(StoreAnalyzer.analyze(file)) == [])
        }
    }

    // MARK: Старые файлы и файлы только для чтения

    /// Файл 0.10–0.13: колонок, появившихся позже, нет. Проверки по ним молчат, остальное совпадает; файл не меняется.
    @Test func fileWithoutAddedColumns() throws {
        try Self.inTemporaryDirectory { dir in
            for seed in 400..<406 {
                let file = try Self.save(Self.random(UInt64(seed)), in: dir)
                try {
                    let db = try SQLiteDB(path: file.path, readOnly: false)
                    for (name, _) in SchemaV2.addedColumns { try db.exec("ALTER TABLE pages DROP COLUMN \(name)") }
                    // Таблицы результатов тогда были другими.
                    try db.exec("DROP TABLE metrics; DROP TABLE redirects; CREATE TABLE metrics(id INTEGER PRIMARY KEY, depth INTEGER); CREATE INDEX issues_page ON issues(page)")
                    try db.checkpoint()
                }()
                let before = try Data(contentsOf: file)
                let r = try StoreAnalyzer.analyze(file, preliminary: true)
                #expect(try Self.differences(r) == [])
                for i in [IssueID.nearDuplicateContent, .mixedContent, .brokenAnchors, .jsonLDInvalid, .schemaFieldMissing] { #expect(r.summary.count(i) == 0) }
                #expect(try Data(contentsOf: file) == before)
                // Запись результатов добавит колонки и заменит таблицы.
                #expect(try Self.differences(StoreAnalyzer.analyze(file)) == [])
                #expect(try CrawlResults.saved(in: file) != nil)
            }
        }
    }

    @Test func oldFormatIsRefused() throws {
        try Self.inTemporaryDirectory { dir in
            let file = dir.appendingPathComponent("old.seocrawl")
            try V1File.write(CrawlConfig(), to: file)
            let error = #expect(throws: StoreError.self) { try StoreAnalyzer.analyze(file) }
            #expect(error?.description.contains("0.9.0") == true)
        }
    }

    /// Файл или папку нельзя менять: анализ есть, но не сохранён, и причина названа.
    @Test(arguments: [true, false]) func readOnlyFile(_ wholeDirectory: Bool) throws {
        try Self.inTemporaryDirectory { dir in
            let file = try Self.save(Self.random(2), in: dir)
            let manager = FileManager.default
            try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
            if wholeDirectory { try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path) }
            defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
            let before = try Data(contentsOf: file)
            var r: CrawlResults? = try StoreAnalyzer.analyze(file)
            #expect(r?.notSaved?.contains("доступен только для чтения") == true, "\(r?.notSaved ?? "nil")")
            #expect(try r.map { try Self.differences($0) } == [])
            // Второе соединение читает то же самое.
            #expect(try r?.reopen().pages(with: .titleMissing) == r?.pages(with: .titleMissing))
            #expect(try Data(contentsOf: file) == before)
            #expect(try CrawlResults.saved(in: file) == nil)
            // Временная база живёт не дольше своих читателей.
            let bases = { try manager.contentsOfDirectory(atPath: manager.temporaryDirectory.path).filter { $0.hasPrefix("seopars-results-\(getpid())-") } }
            var path = try r?.db.prepare("SELECT file FROM pragma_database_list WHERE name = 'results'")
            #expect(try path?.step() == true)
            let name = URL(fileURLWithPath: path?.string(0) ?? "").lastPathComponent
            #expect(try bases().contains(name))
            // Запрос держит соединение дольше результатов: чтение удалённого файла SQLite в macOS обрывает ошибкой (6922).
            var rows = try r?.db.prepare("SELECT id FROM metrics ORDER BY id")
            let pages = r?.summary.pages
            (r, path) = (nil, nil)
            #expect(try bases().contains(name))
            var read = 0
            while try rows?.step() == true { read += 1 }
            #expect(read == pages && read > 0)
            rows = nil
            #expect(try !bases().contains(name))
        }
    }

    // MARK: Прерванная запись

    /// Копия файла между порциями записи – то, что останется после `kill -9`. Прежние результаты целы и верны, новых не видно,
    /// а повторный анализ всё доводит до конца.
    @Test func interruptedWriteKeepsPreviousResults() throws {
        try Self.inTemporaryDirectory { dir in
            let file = try Self.save(Self.random(3), in: dir)
            let old = try StoreAnalyzer.analyze(file).summary
            var t = old.thresholds
            t.minWords = 1
            var copies: [URL] = []
            let r = try StoreAnalyzer.analyze(file, thresholds: t, sizes: .init(portion: 7)) {
                let copy = dir.appendingPathComponent("copy\(copies.count).seocrawl")
                for suffix in ["", "-wal"] { try FileManager.default.copyItem(atPath: file.path + suffix, toPath: copy.path + suffix) }
                copies.append(copy)
            }
            #expect(copies.count > 5 && r.notSaved == nil && r.summary.issues != old.issues)
            for copy in copies {
                #expect(try CrawlResults.saved(in: copy, thresholds: t) == nil)
                let saved = try #require(try CrawlResults.saved(in: copy))
                #expect(saved.summary == old)
                #expect(try Self.differences(saved) == [])
            }
            let last = try #require(copies.last)
            #expect(try Self.differences(StoreAnalyzer.analyze(last, thresholds: t), thresholds: t) == [])
            #expect(try V1File.schema(last).filter { $0.contains("_new") } == [])
        }
    }

    /// Пока один анализ пишет, начался второй (пороги сменили дважды подряд, окно и CLI на одном файле) и оборвался.
    /// Таблицы двух анализов не смешиваются: в файле либо целые результаты одного, либо никаких.
    @Test(arguments: [true, false]) func overlappingWritesDoNotMix(_ secondFinishes: Bool) throws {
        struct Interrupted: Error {}
        for start in [1, 4, 12, 20] {
            try Self.inTemporaryDirectory { dir in
                let file = try Self.save(Self.random(3), in: dir)
                var t = try CrawlStore.open(at: file, readOnly: true).config().thresholds
                t.minWords = 1
                var portions = 0, second: CrawlResults?
                let first = try StoreAnalyzer.analyze(file, sizes: .init(portion: 7)) {
                    portions += 1
                    guard portions == start else { return }
                    var inner = 0
                    second = try StoreAnalyzer.analyze(file, thresholds: t, sizes: .init(portion: 7)) {
                        inner += 1
                        if !secondFinishes, inner == 2 { throw Interrupted() }
                    }
                }
                #expect(portions >= start)
                // Начатый последним вытесняет первого, но ответ есть у обоих.
                #expect(first.notSaved?.contains("одновременно") == true, "\(first.notSaved ?? "nil")")
                #expect(try Self.differences(first) == [])
                #expect(try second.map { try Self.differences($0, thresholds: t) } == [])
                #expect(try CrawlResults.saved(in: file) == nil)
                #expect(try (CrawlResults.saved(in: file, thresholds: t) != nil) == secondFinishes)
                #expect(try Self.differences(StoreAnalyzer.analyze(file)) == [])
            }
        }
    }

    /// Обход продолжили, пока пишутся результаты: обходчик не ждёт конца записи, а результаты считаются устаревшими.
    @Test func crawlerWritesBetweenPortions() throws {
        try Self.inTemporaryDirectory { dir in
            let file = try Self.save(Self.random(4), in: dir)
            let crawler = try CrawlStore.open(at: file)
            var written: Int32 = 0
            _ = try StoreAnalyzer.analyze(file, sizes: .init(portion: 5)) {
                let id = 900 + written
                try crawler.write(StoreWrite(newURLs: [URLEntry(id: id, url: "https://e.com/\(id)")], pages: [SFChecksTests.page(id, "https://e.com/\(id)")],
                                             links: [Self.link(id, 0)]))
                written += 1
            }
            #expect(written > 5)
            #expect(try CrawlResults.saved(in: file) == nil)
            #expect(try Self.differences(StoreAnalyzer.analyze(file)) == [])
        }
    }

    /// Обходчик дописывает файл, пока он анализируется: набор страниц целый – у каждой прочитанной страницы все её ссылки.
    @Test func analysisDuringWrites() throws {
        try Self.inTemporaryDirectory { dir in
            let n = 400
            let file = try Self.save(SFChecksTests.crawl([SFChecksTests.page(0, "https://e.com/0")]), in: dir)
            let store = try CrawlStore.open(at: file)
            let writer = Thread {
                for id in 1...Int32(n) {
                    try? store.write(StoreWrite(newURLs: [URLEntry(id: id, url: "https://e.com/\(id)")], pages: [SFChecksTests.page(id, "https://e.com/\(id)")],
                                                links: (0..<20).map { Self.link(id, max(0, id - $0 - 1)) }))
                }
            }
            writer.start()
            var passes = 0
            while !writer.isFinished {
                let r = try StoreAnalyzer.analyze(file, preliminary: true)
                let ids = try r.pages(with: .descriptionTooShort, limit: 1) + (0...Int32(n))
                for (id, m) in try r.metrics(ids) where id > 0 { #expect(m.outInternal == 20, "\(id)") }
                passes += 1
            }
            #expect(passes > 0)
            #expect(try Self.differences(StoreAnalyzer.analyze(file)) == [])
        }
    }
}

/// Настоящий обходчик: пауза посередине и конец. Расширение – потому что заглушка сети общая.
extension CrawlSessionTests {
    @Test @MainActor func storeAnalysisOnPauseAndAtTheEnd() async throws {
        Self.site()
        StubProtocol.routes["/sitemap.xml"] = (200, ["Content-Type": "application/xml"],
                                               "<urlset><url><loc>http://stub.test/p1</loc></url><url><loc>http://stub.test/only</loc></url></urlset>")
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.pausedCrawl(Self.config(), in: dir)
        let file = try #require(session.fileURL)
        try Self.checkMatchesFile(session)
        let paused = try #require(try CrawlResults.saved(in: file))
        #expect(session.notSaved == nil && paused.summary == session.summary)
        #expect(paused.summary.pages == 5)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished)
        try Self.checkMatchesFile(session)
        let finished = try #require(try CrawlResults.saved(in: file))
        #expect(finished.summary == session.summary && finished.summary.pages == 34 && finished.summary.count(.orphanPages) == 0)
    }
}
