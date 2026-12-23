import Foundation
import Testing
@testable import SEOparsCore

/// Область контента (P-5), почти дубли текста (P-747-7), битые якоря (P-747-9), цепочки редиректов и canonical (P-747-8).
@Suite struct ContentChecksTests {
    static func info(_ body: String, _ exclusion: ContentExclusion? = ContentExclusion()) -> HTMLInfo {
        HTMLAnalyzer.parse("<html><head><title>T</title></head><body>\(body)</body></html>", exclusion: exclusion).info
    }

    @Test func groupsAndSeverity() {
        // SPEC п. 1.8.
        #expect(IssueID.nearDuplicateContent.group == .content && IssueID.brokenAnchors.group == .links)
        for i in [IssueID.nearDuplicateContent, .brokenAnchors] { #expect(i.severity == .warning && i.needsFullCrawl) }
        #expect(Thresholds().nearDuplicatePercent == 90 && Thresholds().nearDuplicateIndexableOnly)
        var t = Thresholds()
        t.nearDuplicatePercent = 85
        #expect(IssueID.nearDuplicateContent.title(t).contains("85 %"))
    }

    // MARK: P-5

    /// Критерий TASKS-SF 3.1: один текст и разные меню – полный дубль, подвал в число слов не входит.
    @Test func sameTextWithDifferentMenusIsDuplicate() throws {
        let text = "<main><h1>Пуэр</h1><p>Выдержанный чай из Юньнани</p></main>"
        let a = Self.info("<nav><a href='/'>Главная</a></nav>\(text)")
        let b = Self.info("<header><nav>Главная Каталог Доставка</nav></header>\(text)<footer><p>Телефон и адрес</p></footer>")
        #expect(a.wordCount == 5 && b.wordCount == 5 && a.totalWords == 6 && b.totalWords == 11)
        #expect(a.contentHash == b.contentHash)
        #expect(b.wordsSummary == "5 (на всей странице 11)" && b.contentAreaIsEmpty == nil)
        let pages = [a, b].enumerated().map { i, h in SFChecksTests.page(Int32(i), "https://e.com/\(i)") { $0 = h } }
        #expect(try StoreAnalyzerTests.check(SFChecksTests.crawl(pages)).issues[.duplicateContent] == [0, 1])
        // Без исключений – весь текст, как раньше.
        let whole = Self.info("<nav><a href='/'>Главная</a></nav>\(text)", nil)
        #expect(whole.wordCount == 6 && whole.totalWords == nil && whole.contentHash != a.contentHash && whole.textSketch == nil)
        #expect(whole.wordsSummary == "6")
    }

    @Test func exclusionRules() {
        // Шапка и подвал статьи – текст, меню внутри статьи – нет.
        #expect(Self.info("<main><header><h1>Один</h1></header> два <nav>три</nav> <footer>четыре</footer></main>").wordCount == 3)
        #expect(Self.info("<article><div><header>Один два</header></div></article><footer>три</footer>").wordCount == 2)
        // По классу и id исключается везде; регистр тега не важен; вложенный блок не вычитается дважды.
        var e = ContentExclusion(list: "NAV, .site-head, #cookie")
        #expect(e.tags == ["NAV"] && e.classes == ["site-head"] && e.ids == ["cookie"])
        let html = "<main><header class='big site-head'>раз <nav>два</nav></header>три <p id='cookie'>четыре</p><p class='site-header'>пять</p></main><footer>шесть</footer>"
        #expect(Self.info(html, e).wordCount == 3)
        #expect(Self.info(html, e).totalWords == 6)
        // Точка и решётка по привычке.
        e.classes = [".site-head"]
        e.ids = ["#cookie"]
        #expect(Self.info(html, e).wordCount == 3 && e.summary == "NAV, .site-head, #cookie")
        // Пустой список – считать всё, но это уже новый обход: подпись и счёт всей страницы есть.
        let all = Self.info("<nav>один</nav> два", ContentExclusion(list: ""))
        #expect(all.wordCount == 2 && all.totalWords == 2)
        #expect(ContentExclusion(list: " nav ,, footer").summary == "nav, footer")
        #expect(ContentExclusion().summary == "nav, header, footer" && ContentExclusion().invalidName == nil)
        #expect(ContentExclusion(list: ".md:flex, #a.b, my-menu").invalidName == nil)
        for bad in ["div > a", "footer.main", "меню", ".a b", "[role=nav]", "#"] { #expect(ContentExclusion(list: bad).invalidName != nil, "\(bad)") }
    }

    /// Весь текст в исключённых блоках: слова, хеш и H2 – по всей странице, и это видно.
    @Test func pageInsideHeader() {
        let h = Self.info("<header><nav>Меню</nav><h1>Вся страница</h1><p>в одном блоке</p><h2>Раздел</h2></header>")
        #expect(h.wordCount == 7 && h.totalWords == 7 && h.contentAreaIsEmpty == true)
        #expect(h.firstH2 == "Раздел" && h.headings.allSatisfy { $0.excluded == nil })
        #expect(h.wordsSummary.contains("в исключённых блоках"))
        #expect(h.contentHash == Self.info("<div>Меню Вся страница</div><div>в одном блоке Раздел</div>").contentHash)
        // Текста нет вообще – честный ноль.
        #expect(Self.info("<nav></nav><script src='/a.js'></script>").contentAreaIsEmpty == nil)
    }

    /// Меню и подвал в HTML, а текст рисует JavaScript: слова – по всей странице, но H2 из подвала первым не становится,
    /// и по одинаковым меню страницы – не почти дубли.
    @Test func contentDrawnByJavaScript() throws {
        func page(_ id: Int32, _ item: String) -> PageRecord {
            let menu = (1...30).map { "Раздел \($0)" }.joined(separator: " ")
            return SFChecksTests.page(id, "https://e.com/\(id)") {
                $0 = Self.info("<nav>\(menu) \(item)</nav><main><div id='app'></div></main><footer><h2>Рассылка</h2></footer>")
            }
        }
        let d = SFChecksTests.crawl([page(0, "Чай"), page(1, "Кофе")])
        let a = try StoreAnalyzerTests.check(d)
        #expect(d.pages.allSatisfy { $0.html?.wordCount == 62 && $0.html?.contentAreaIsEmpty == true })
        #expect(a.issues[.h2Missing] == [0, 1] && a.issues[.h2Duplicate] == nil && a.issues[.nearDuplicateContent] == nil)
    }

    /// «Нет H2» и «Первый H2 повторяется» – по H2 вне исключённых блоков, список заголовков полный, проверки H1 прежние.
    @Test func headingsOutsideContent() throws {
        func page(_ id: Int32, _ body: String, _ e: ContentExclusion?) -> PageRecord {
            var p = SFChecksTests.page(id, "https://e.com/\(id)")
            p.html?.headings = Self.info(body, e).headings
            return p
        }
        let footer = "<footer><h2>Рассылка</h2></footer>"
        let bodies = ["<main><h1>А</h1></main>\(footer)", "<main><h1>Б</h1></main>\(footer)", "<main><h1>В</h1><h2>Свой</h2></main>\(footer)",
                      "<header><h1>Г</h1></header><main><h2>Ещё один</h2></main>"]
        let new = try StoreAnalyzerTests.check(SFChecksTests.crawl(bodies.enumerated().map { page(Int32($0.offset), $0.element, ContentExclusion()) }))
        #expect(new.issues[.h2Missing] == [0, 1] && new.issues[.h2Duplicate] == nil && new.issues[.h1Missing] == nil)
        // Обход без области контента – по-старому.
        let old = try StoreAnalyzerTests.check(SFChecksTests.crawl(bodies.enumerated().map { page(Int32($0.offset), $0.element, nil) }))
        #expect(old.issues[.h2Missing] == nil && old.issues[.h2Duplicate] == [0, 1])
        #expect(Self.info(bodies[2]).headings == [Heading(level: 1, text: "В"), Heading(level: 2, text: "Свой"), Heading(level: 2, text: "Рассылка", excluded: true)])
    }

    /// Меню и подвал в HTML – страница не пустая: «рисует JavaScript» смотрит на весь текст, а не на область контента.
    @Test func jsShellCountsWholeText() {
        let menu = "<nav>" + (1...12).map { "Пункт \($0)" }.joined(separator: " ") + "</nav>"
        let h = Self.info("\(menu)<main>Фото</main><script src='/a.js'></script>")
        #expect(h.wordCount == 1 && h.scriptCount == 1 && !IssueID.looksClientRendered(h))
        #expect(h.jsRenderingSummary == "слов в HTML: 25, скриптов: 1")
        #expect(IssueID.looksClientRendered(Self.info("<nav>Меню</nav><script src='/a.js'></script>")))
    }

    @Test func exclusionInConfig() throws {
        var cfg = CrawlConfig()
        cfg.contentExclusion = ContentExclusion(list: "nav, .menu")
        #expect(try JSONDecoder().decode(CrawlConfig.self, from: JSONEncoder().encode(cfg)) == cfg)
        // Ключа нет – умолчание: так читаются черновик настроек и настройки старого обхода, с которых начинают новый.
        #expect(try JSONDecoder().decode(CrawlConfig.self, from: Data(#"{"startURL":"https://e.com/"}"#.utf8)).contentExclusion == ContentExclusion())
        #expect(try JSONDecoder().decode(Thresholds.self, from: Data("{}".utf8)) == Thresholds())
        #expect(try JSONDecoder().decode(Heading.self, from: Data(#"{"level":2,"text":"Б"}"#.utf8)) == Heading(level: 2, text: "Б"))
        #expect(String(decoding: try JSONEncoder().encode(Heading(level: 2, text: "Б")), as: UTF8.self).contains("excluded") == false)
    }

    /// В колонках h2 и h2_key – H2 области контента: по ним пойдут запросы вместо анализа в памяти (P-430).
    @Test func h2ColumnsFollowContentArea() throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: CrawlConfig())
        let footer = "<footer><h2>Рассылка</h2></footer>"
        let pages = ["<main><h2>Свой</h2></main>\(footer)", "<main>Текст</main>\(footer)"].enumerated().map { i, b in
            SFChecksTests.page(Int32(i), "https://e.com/\(i)") { $0 = Self.info(b) }
        }
        try store.write(StoreWrite(pages: pages))
        let st = try store.db.prepare("SELECT h2, h2_key IS NULL, h2_count, total_words, word_count FROM pages ORDER BY id")
        #expect(try st.step() && st.string(0) == "Свой" && st.int(1) == 0 && st.int(2) == 2 && st.int(3) == 2 && st.int(4) == 1)
        #expect(try st.step() && st.isNull(0) && st.int(1) == 1 && st.int(2) == 1)
    }

    // MARK: P-747-7

    static func sentences(_ seed: Int, _ count: Int = 30) -> [String] {
        (0..<count).map { s in (0..<10).map { "слово\(abs((SchemaV2.key("\(seed) \(s) \($0)") ?? 0) % 9973))" }.joined(separator: " ") }
    }

    static func textPage(_ id: Int32, _ sentences: [String], _ edit: (inout HTMLInfo) -> Void = { _ in }) -> PageRecord {
        SFChecksTests.page(id, "https://e.com/\(id)") {
            $0 = info("<nav>Меню</nav><main><h1>Чай</h1>" + sentences.map { "<p>\($0).</p>" }.joined() + "</main>")
            edit(&$0)
        }
    }

    /// Критерий TASKS-SF 4.3: одно другое предложение из 30 – почти дубль с процентом; полный дубль – только в своей проверке.
    @Test func nearDuplicates() throws {
        let base = Self.sentences(1)
        var other = base
        other[16] = "Здесь стоит совсем другое предложение про доставку заказов в город"
        let half = Array(base.prefix(15)) + Self.sentences(2, 15)
        var d = SFChecksTests.crawl([Self.textPage(0, base), Self.textPage(1, other), Self.textPage(2, Self.sentences(3)),
                                     Self.textPage(3, Self.sentences(4)), Self.textPage(4, Self.sentences(4)), Self.textPage(5, half)])
        var a = try StoreAnalyzerTests.check(d)
        #expect(a.issues[.nearDuplicateContent] == [0, 1] && a.issues[.duplicateContent] == [3, 4])
        let near = a.metrics[0]?.nearDuplicate
        #expect(near?.page == 1 && (93...98).contains(near?.percent ?? 0), "\(String(describing: near))")
        #expect(IssueDetails(d, a).text(.nearDuplicateContent, page: 1) == "\(near?.percent ?? 0) % – https://e.com/0")
        // Порог меняется без обхода.
        d.config.thresholds.nearDuplicatePercent = 99
        a = try StoreAnalyzerTests.check(d)
        #expect(a.issues[.nearDuplicateContent] == nil && a.metrics[0]?.nearDuplicate == nil)
    }

    /// Копии одного текста сравниваются с похожими вместе, а не друг с другом.
    @Test func exactCopiesShareNeighbour() throws {
        let base = Self.sentences(1)
        var other = base
        other[3] = "Другое предложение"
        let a = try StoreAnalyzerTests.check(SFChecksTests.crawl([Self.textPage(0, base), Self.textPage(1, base), Self.textPage(2, other)]))
        #expect(a.issues[.nearDuplicateContent] == [0, 1, 2] && a.issues[.duplicateContent] == [0, 1])
        #expect((0...2).map { a.metrics[$0]?.nearDuplicate?.page } == [2, 2, 0])
    }

    @Test func nearDuplicateScope() throws {
        let base = Self.sentences(1)
        var other = base
        other[3] = "Другое предложение"
        var d = SFChecksTests.crawl([Self.textPage(0, base), Self.textPage(1, other) { $0.metaRobots = ["noindex"] }])
        #expect(try StoreAnalyzerTests.check(d).issues[.nearDuplicateContent] == nil)
        d.config.thresholds.nearDuplicateIndexableOnly = false
        #expect(try StoreAnalyzerTests.check(d).issues[.nearDuplicateContent] == [0, 1])
        // Короткие тексты без подписи: одно слово из 40 – это другой адрес или телефон, а не дубль.
        let short = Array(repeating: "слово", count: TextSketch.minWords - 1)
        #expect(TextSketch.make(short.joined(separator: " ")) == nil)
        #expect(TextSketch.make((short + ["ещё"]).joined(separator: " "))?.count == TextSketch.size)
    }

    /// Повтор слов – не одна тройка: иначе страницы из повторов (`/gen/` фикстуры) не были бы похожи.
    @Test func repeatedWordsCount() throws {
        func s(_ n: Int) throws -> Data {
            try #require(TextSketch.make("страница \(n) " + Array(repeating: "текст", count: 150).joined(separator: " ") + " \(n)"))
        }
        #expect(TextSketch.Matrix([try s(1), try s(2)]).similarity(0, 1) > 0.9)
    }

    /// Подписи и хеши якорей лежат в файлах обходов: расчёт меняться не должен.
    @Test func storedFormatsAreStable() throws {
        let sketch = try #require(TextSketch.make(Self.sentences(1).joined(separator: " ")))
        #expect(SchemaV2.key(sketch.map { String($0) }.joined(separator: ",")) == 4_107_335_341_124_958_737)
        #expect(PageAnchors.hash("доставка") == 16445)
        #expect(PageAnchors.pack([]).count == 2)
    }

    /// Все страницы в одних корзинах (общий шаблон): поиск с ограниченным перебором находит всё, что находит полный.
    @Test func boundedSearchFindsTwinsAmongTemplates() throws {
        let template = Self.sentences(1, 24)
        var texts = (0..<200).map { template + Self.sentences(100 + $0, 6) }
        for i in 0..<20 {
            var twin = texts[i * 7]
            twin[25] = "Одно предложение у близнеца своё"
            texts.append(twin)
        }
        let m = TextSketch.Matrix(try texts.map { try #require(TextSketch.make($0.joined(separator: " "))) })
        let found = TextSketch.nearest(m)
        for i in 0..<20 {
            #expect(found[i * 7].index == Int32(200 + i) && found[200 + i].index == Int32(i * 7), "\(i)")
            #expect(found[200 + i].similarity > 0.9)
        }
        #expect(TextSketch.nearest(TextSketch.Matrix([])).isEmpty)
    }

    // MARK: P-747-9

    @Test func fragments() {
        for (href, expected) in [("/a/#est", "est"), ("#Est", "Est"), (" /a#b\n", "b"), ("#%D0%B4", "%D0%B4"), ("#est:~:text=x", "est"),
                                 ("/a", nil), ("#", nil), ("/a/#", nil), ("#top", nil), ("#TOP", nil), ("#:~:text=чай", nil),
                                 ("#!/tab", nil), ("#/route", nil), ("#popup:form", nil), ("#elementor-action%3Aopen", nil), ("#tab=2", nil)] {
            #expect(PageAnchors.fragment(of: href) == expected, "\(href)")
        }
        let packed = Self.info("<h2 id='est'></h2><a name='old'></a><input name='field'><p id='доставка'></p><p id='%D0%B0'></p>").anchorIds
        for f in ["est", "old", "доставка", "%D0%B4%D0%BE%D1%81%D1%82%D0%B0%D0%B2%D0%BA%D0%B0", "%D0%B0"] { #expect(PageAnchors.contains(packed, f), "\(f)") }
        for f in ["Est", "field", "net"] { #expect(!PageAnchors.contains(packed, f), "\(f)") }
        // Обход старше: чего нет в файле, то не битое.
        #expect(PageAnchors.contains(nil, "est"))
    }

    /// Якоря внутри страницы проверяются при разборе: в записи остаются только те, которых на ней нет.
    @Test func anchorsOnTheSamePage() throws {
        let d = LinkAndURLChecksTests.crawl(["https://e.com/": """
            <h2 id="a">А</h2><a href="#a">А</a><a href="https://e.com/#a">А</a><a href="#b">Б</a><a href="https://e.com/#b">Б</a><a href="#top">Наверх</a>
            """])
        #expect(d.pages[0].html?.fragmentLinks == [FragmentLink(target: 0, fragment: "b")])
        // «#b» по-прежнему не ссылка: счётчики исходящих не меняются.
        #expect(d.links.count == 2 && d.urls == ["https://e.com/"])
        let a = try StoreAnalyzerTests.check(d)
        #expect(a.issues[.brokenAnchors] == [0] && IssueDetails(d, a).text(.brokenAnchors, page: 0) == "1: #b")
    }

    /// Молчит там, где якорей может быть не видно.
    @Test func anchorTargets() {
        func broken(_ edit: (inout PageRecord) -> Void) -> Bool {
            var target = SFChecksTests.page(1, "https://e.com/1") { $0.anchorIds = PageAnchors.pack([PageAnchors.hash("est")]) }
            edit(&target)
            return PageAnchors.isBroken(FragmentLink(target: 1, fragment: "net"), target: target)
        }
        #expect(broken { _ in })
        #expect(!broken { $0.html?.anchorIds = nil })
        #expect(!broken { $0.truncated = true })
        #expect(!broken { $0.statusCode = 404 })
        #expect(!broken { $0.html = nil })
        #expect(!broken { $0.html?.scriptCount = 1; $0.html?.wordCount = 3 })
        #expect(!PageAnchors.isBroken(FragmentLink(target: 1, fragment: "net"), target: nil))
    }

    // MARK: P-747-8

    @Test func chains() throws {
        func redirect(_ id: Int32, _ to: Int32?, _ code: Int = 301, url: String? = nil) -> PageRecord {
            var p = PageRecord(id: id, url: "https://e.com/r\(id)", state: .fetched)
            p.statusCode = code
            p.redirectTo = to
            p.redirectURL = url ?? to.map { "https://e.com/r\($0)" }
            return p
        }
        func canonical(_ s: Int32, _ t: Int32) -> LinkRecord { LinkRecord(source: s, target: t, anchor: "", rel: [], kind: .canonical, zone: .other, external: false) }
        var pages = [SFChecksTests.page(0, "https://e.com/")]
        pages += [redirect(1, 2), redirect(2, 3, 302), SFChecksTests.page(3, "https://e.com/r3"), redirect(4, 5), redirect(5, 4)]
        pages += [SFChecksTests.page(6, "https://e.com/r6"), redirect(7, 8), redirect(9, nil, url: "http://[bad"), SFChecksTests.page(10, "https://e.com/r10")]
        // 3 → canonical на 0; 0 – на себя; 6 ↔ 10 – петля canonical; 8 – чужой адрес, не загружался.
        var d = SFChecksTests.crawl(pages, links: [canonical(0, 0), canonical(3, 0), canonical(6, 10), canonical(10, 6)])
        d.urls[8] = "https://other.test/чай"
        let rows = try Dictionary(uniqueKeysWithValues: ChainRow.build(d, StoreAnalyzerTests.check(d)).map { ($0.id, $0) })
        #expect(rows.keys.sorted() == [1, 2, 3, 4, 5, 6, 7, 9, 10])
        #expect(rows[1]?.path == "/r1 → 301 → /r2 → 302 → /r3 → canonical → /")
        #expect(rows[1].map { [$0.redirects, $0.canonicals, $0.finalStatus] } == [2, 1, 200] && rows[1]?.finalURL == "https://e.com/" && rows[1]?.loop == "")
        #expect(rows[3]?.path == "/r3 → canonical → /")
        #expect(rows[4]?.path == "/r4 → 301 → /r5 → 301 → /r4" && rows[4]?.loop == "петля")
        #expect(rows[6]?.path == "/r6 → canonical → /r10 → canonical → /r6" && rows[6]?.loop == "петля")
        #expect(rows[7]?.path == "/r7 → 301 → https://other.test/чай" && rows[7]?.finalStatus == 0)
        #expect(rows[9]?.path == "/r9 → 301 → http://[bad")
    }
}

/// Через обходчик и файл. Расширение: заглушка сети общая, тесты идут по очереди.
extension CrawlSessionTests {
    static let html = ["Content-Type": "text/html; charset=utf-8"]

    /// Критерий TASKS-SF 2.5: нет якоря на /p1 – проблема, есть – нет; адресов и ссылок из-за якорей не прибавилось.
    @Test @MainActor func brokenAnchorsThroughCrawler() async throws {
        Self.site()
        StubProtocol.routes["/p1"] = (200, Self.html, "<html><body><h1 id='est'>Страница</h1><a href='/'>Главная</a></body></html>")
        StubProtocol.routes["/p2"] = (200, Self.html, """
            <html><body><h1>Страница</h1><a href='/p1#est'>Есть</a><a href='/p1#net-takogo'>Нет</a><a href='/p1#net-takogo'>Ещё раз</a>
            <a href='https://other.test/#x'>Чужая</a><a href='/moved#net'>Через редирект</a></body></html>
            """)
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(), protocolClasses: [StubProtocol.self])
        try await session.start(in: dir)
        await session.waitUntilIdle()
        try Self.checkMatchesFile(session)
        let d = session.data, a = session.analysis
        #expect(a.issues[.brokenAnchors]?.map(d.url) == ["http://stub.test/p2"])
        let p2 = try #require(d.pages.first { $0.url == "http://stub.test/p2" })
        #expect(IssueDetails(d, a).text(.brokenAnchors, page: p2.id) == "1: http://stub.test/p1#net-takogo")
        #expect(p2.html?.fragmentLinks.map(\.fragment) == ["est", "net-takogo", "net"])
        #expect(!d.urls.contains { $0.contains("#") } && Set(d.urls).count == d.urls.count)
        #expect(a.metrics[p2.id]?.outInternal == 4 && a.metrics[p2.id]?.outExternal == 1)
    }

    /// Обход, начатый до области контента, продолжается по-старому: слова, хеш и H2 – по всей странице. Новый – уже без меню.
    @Test @MainActor func oldCrawlKeepsWholeText() async throws {
        Self.site()
        let body = "<html><body><nav>Меню сайта</nav><h1>Страница</h1><footer><h2>Подвал</h2></footer></body></html>"
        for path in ["/p1", "/p20"] { StubProtocol.routes[path] = (200, Self.html, body) }
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paused = try await Self.pausedCrawl(Self.config(), in: dir)
        func words(_ s: CrawlSession, _ path: String) -> [Int?] {
            let h = s.data.pages.first { $0.url == "http://stub.test" + path }?.html
            return [h?.wordCount, h?.totalWords, h?.firstH2 == nil ? 0 : 1]
        }
        #expect(words(paused, "/p1") == [1, 4, 0] && paused.overview?.countsWholeText == false)

        // Файл 0.13: ни колонок, ни ключа в настройках.
        let file = dir.appendingPathComponent("old.seocrawl")
        try FileManager.default.copyItem(at: try #require(paused.fileURL), to: file)
        try {
            let db = try SQLiteDB(path: file.path, readOnly: false)
            for (name, _) in SchemaV2.addedColumns { try db.exec("ALTER TABLE pages DROP COLUMN \(name)") }
            try db.exec("UPDATE meta SET value = CAST(json_remove(value, '$.contentExclusion') AS BLOB) WHERE key = 'config'")
        }()
        let old = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        old.resume()
        await old.waitUntilIdle()
        #expect(old.state == .finished && old.overview?.countsWholeText == true)
        #expect(words(old, "/p20") == [4, nil, 1])
        #expect(old.data.pages.allSatisfy { $0.html?.totalWords == nil && $0.html?.textSketch == nil })
        // Настройки старого обхода годятся для нового: в них уже умолчание.
        #expect(old.config.contentExclusion == ContentExclusion())

        paused.resume()
        await paused.waitUntilIdle()
        #expect(words(paused, "/p20") == [1, 4, 0])
    }
}

extension TextSketch.Matrix {
    convenience init(_ sketches: [Data]) {
        self.init(count: sketches.count)
        for (i, s) in sketches.enumerated() { s.withUnsafeBytes { set(i, $0) } }
    }
}
