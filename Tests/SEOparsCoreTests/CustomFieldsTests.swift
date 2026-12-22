import Foundation
import Testing
@testable import SEOparsCore

/// Свои поля со страниц (P-1066): SPEC, «Свои поля со страниц».
@Suite struct CustomFieldsTests {
    static let html = """
        <html><head><title>Чай</title><meta itemprop="sku" content=" PU-12 "><script type="application/ld+json">{"@type": "Offer", "price": "1290.00", "name": "Чай &amp; мёд"}</script></head>
        <body><header><span class="stock">В наличии</span></header><main><div class="old price">1&nbsp;490&nbsp;₽</div><div class="price"><p>1&nbsp;290</p><b>₽</b></div>
        <a class="doc">без адреса</a><a class="doc" href="/a.pdf">Паспорт</a><i class="empty"></i></main></body></html>
        """

    static func value(_ argument: String, _ html: String = html) throws -> FieldValue {
        let field = try #require(CustomField(argument: "Поле=>" + argument))
        #expect(field.problem == nil, "\(argument)")
        return CustomField.preview([field], html: html)[0]
    }

    /// Что берётся: первое совпадение и их число.
    @Test(arguments: [
        (".price", "1 490 ₽", 2), ("main .price:not(.old)", "1 290 ₽", 1), (".stock", "В наличии", 1), (".empty", "", 1), (".nope", nil, 0), ("head title", "Чай", 1),
        ("[itemprop=sku]=>@content", "PU-12", 1), ("a.doc=>@href", "/a.pdf", 1), (".price=>@data-sku", nil, 0), (".price=>count", "2", 1), (".nope=>count", "0", 1),
        (#"/"price":\s*"([\d.]+)"/"#, "1290.00", 1), (#"/\d+\.\d+/"#, "1290.00", 1), (#"/"name": "(.+?)"/"#, "Чай & мёд", 1), ("/(?i)PRICE/=>count", "3", 1), ("/net/", nil, 0),
        (#"/class="(?:old (price)|(price))"/"#, "price", 2), ("/>([^<]*₽)</", "1 490 ₽", 2),
    ] as [(String, String?, Int)]) func values(_ argument: String, _ text: String?, _ matches: Int) throws {
        let v = try Self.value(argument)
        #expect(v.text == text && v.matches == matches, "\(v)")
        #expect(v.isEmpty == (text ?? "").isEmpty && v.shown == text ?? "" && !v.isStopped)
    }

    @Test func longValueIsCut() throws {
        let v = try Self.value("p", "<p>" + String(repeating: "чай ", count: 400) + "</p>")
        #expect(v.text?.count == FieldValue.maxLength + 1 && v.text?.hasSuffix("…") == true)
    }

    /// Выражение, которое на странице перебирало бы варианты без конца, останавливается, остальные поля считаются.
    @Test func slowRegexStops() throws {
        let page = "<p class=price>5 ₽</p>" + String(repeating: "<p>" + String(repeating: "a", count: 60) + "-1</p>\n", count: 2000), start = ContinuousClock.now
        let values = CustomField.preview([CustomField(name: "А", source: .regex, pattern: "(a+)+$"), CustomField(name: "Б", pattern: ".price")], html: page)
        #expect(values == [.stopped, FieldValue("5 ₽", matches: 1)] && values[0].shown == "не посчитано" && !values[0].isEmpty)
        #expect(ContinuousClock.now - start < .seconds(8))
    }

    /// Поле с медленной регуляркой отключается после трёх страниц, обход доходит до конца.
    @Test func slowFieldDoesNotStopCrawl() async throws {
        let server = try await MiniServer { r in
            let links = r.path == "/" ? (1...6).map { "<a href=\"/\($0)\">\($0)</a>" }.joined() : ""
            return r.path == "/robots.txt" || r.path == "/sitemap.xml" ? nil : MiniServer.Reply("<html><title>\(r.path)</title><p class=price>5 ₽</p>\(links)<p>\(String(repeating: "a", count: 60))-1</p></html>")
        }
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.delayMs, cfg.concurrency, cfg.useSitemap) = (server.url("/"), 0, 1, false)
        cfg.customFields = [CustomField(name: "Медленное", source: .regex, pattern: "(a+)+$"), CustomField(name: "Цена", pattern: ".price")]
        let file = dir.appendingPathComponent("a.seocrawl"), crawler = Crawler(config: cfg, store: try CrawlStore.create(at: file, config: cfg), headerVault: MemoryVault([:]))
        let log = Task {
            var all: [String] = []
            for await batch in crawler.events { all += batch.messages; if batch.state == .finished { break } }
            return all
        }
        #expect(await crawler.start() == nil)
        await crawler.waitUntilIdle()
        let messages = await log.value.filter { $0.contains("«Медленное»") }
        #expect(messages.count == 2 && messages[0].hasSuffix("Обход идёт дальше.") && messages[1].contains("Таких страниц уже 3 из 3, поле отключено"), "\(messages)")
        let pages = try CrawlStore.open(at: file, readOnly: true).load().pages
        #expect(pages.count == 7 && pages.allSatisfy { $0.html?.customFields == [.stopped, FieldValue("5 ₽", matches: 1)] })
    }

    /// Тяжёлых страниц мало: поле считается дальше.
    @Test func fewSlowPagesKeepField() async throws {
        let server = try await MiniServer { r in
            let n = Int(r.path.dropFirst()) ?? 0, links = n == 0 ? (1...80).map { "<a href=\"/\($0)\">\($0)</a>" }.joined() : ""
            return r.path == "/robots.txt" ? nil : MiniServer.Reply("<html><title>\(r.path)</title>\(links)<p>\(String(repeating: "a", count: [68, 72, 76].contains(n) ? 60 : 3))-1</p></html>")
        }
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.delayMs, cfg.concurrency, cfg.useSitemap) = (server.url("/"), 0, 1, false)
        cfg.customFields = [CustomField(name: "Иногда", source: .regex, pattern: "<p>(a+)+$")]
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.seocrawl"), crawler = Crawler(config: cfg, store: try CrawlStore.create(at: file, config: cfg), headerVault: MemoryVault([:]))
        #expect(await crawler.start() == nil)
        await crawler.waitUntilIdle()
        let values = try CrawlStore.open(at: file, readOnly: true).load().pages.compactMap { $0.html?.customFields?[0] }
        #expect(values.count == 81 && values.count(where: \.isStopped) == 3, "\(values.count(where: \.isStopped)) из \(values.count)")
    }

    // MARK: Настройки

    @Test(arguments: [
        ("Цена=>.price", CustomField(name: "Цена", pattern: ".price")), (" Цена => .a > .b => @data-x ", CustomField(name: "Цена", pattern: ".a > .b", take: .attribute, attribute: "data-x")),
        ("Отзывов=>.review=>count", CustomField(name: "Отзывов", pattern: ".review", take: .count)), ("Ц=>/a=>b/", CustomField(name: "Ц", source: .regex, pattern: "a=>b")),
        ("Ц=>/a=>b/=>count", CustomField(name: "Ц", source: .regex, pattern: "a=>b", take: .count)), ("=>x", CustomField(pattern: "x")), ("Ц=>", CustomField(name: "Ц")),
    ]) func argument(_ text: String, _ expected: CustomField) throws {
        let field = try #require(CustomField(argument: text))
        #expect(CustomField.isSame([field], [expected]) && field.source == expected.source && field.take == expected.take, "\(field)")
        #expect(CustomField(argument: field.summary).map { CustomField.isSame([$0], [field]) } == true)
    }

    @Test func problems() {
        func problem(_ arguments: String...) -> String? { CustomField.problem(in: arguments.map { CustomField(argument: $0)! }) }
        #expect(CustomField(argument: "Цена") == nil)
        #expect(problem() == nil && problem("Цена=>.price", "Код=>/x(y)/") == nil)
        #expect(problem("=>.price") == "У поля нет названия" && problem("Цена=>") == "Поле «Цена»: не указано, что искать")
        #expect(problem("Цена=>div[") == "Поле «Цена»: ошибка в селекторе: div[" && problem("Цена=>/(a/") == "Поле «Цена»: ошибка в регулярном выражении: (a")
        #expect(problem("Цена=>.a", " цена =>.b") == "Поле «цена» задано дважды")
        for selector in ["p:matches((a+)+$)", "p:MatchesOwn(a)", "[class~=(a+)+$]", "div [class ~= 'a.b'] p"] { #expect(problem("Ц=>\(selector)")?.contains("нельзя регулярку") == true, "\(selector)") }
        for selector in ["[class~=price]", "[class~='цена-2']", "h1 ~ p", "h1 ~ [data-x=a.b]", "a[href*=.pdf]"] { #expect(problem("Ц=>\(selector)") == nil, "\(selector)") }
        #expect(problem("Ц=>.a=>@") == "Поле «Ц»: нужно имя HTML-атрибута, например content" && problem("Ц=>/a/=>@href")?.contains("только по селектору") == true)
        let many = (0...CustomField.maxCount).map { CustomField(name: "\($0)", pattern: "p") }
        #expect(CustomField.problem(in: many) == "Своих полей 21, а можно не больше 20" && CustomField.problem(in: Array(many.dropLast())) == nil)
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.customFields) = ("https://e.com/", [CustomField(name: "Цена", pattern: "div[")])
        #expect(Crawler.startProblem(cfg) == "Поле «Цена»: ошибка в селекторе: div[")
    }

    /// Настройка лежит в файле обхода, у обхода старше её нет.
    @Test func config() throws {
        var cfg = CrawlConfig()
        cfg.customFields = [CustomField(name: "Цена", pattern: ".price"), CustomField(name: "Код", source: .regex, pattern: "a", take: .count)]
        #expect(try JSONDecoder().decode(CrawlConfig.self, from: JSONEncoder().encode(cfg)) == cfg)
        #expect(try JSONDecoder().decode(CrawlConfig.self, from: Data(#"{"startURL":"https://e.com/"}"#.utf8)).customFields == [])
        #expect(CustomField.columnTitles([.init(name: "Цена"), .init(name: " код "), .init(name: "Код (поле)"), .init(name: "A\nB")], taken: ["Код"]) == ["Цена", "код (поле)", "Код (поле) (поле)", "A B"])
    }

    // MARK: Числа и сортировка

    @Test(arguments: [
        ("1 290 ₽", 1290), ("1\u{a0}290,50\u{202f}руб.", 1290.5), ("от 2 450,50 ₽", 2450.5), ("$1,290.50", 1290.5), ("1.290 ₽", 1290), ("1.290.000", 1_290_000), ("0,250 кг", 0.25), ("0", 0),
        ("−5 °C", -5), ("1290.00", 1290), ("1290.000", 1290), ("12 отзывов", 12), ("5 10", 5), ("1 2901", 1), ("12.05.2026", nil), ("1.2.3", nil), ("12:30", nil), ("12/05", nil), ("По запросу", nil), ("", nil),
        ("Улун 50 г", nil), ("PU-12", nil), ("12345678901234", 12_345_678_901_234),
    ] as [(String, Double?)]) func numbers(_ text: String, _ expected: Double?) { #expect(FieldValue.number(in: text) == expected) }

    @Test func order() throws {
        func sorted(_ values: [String]) -> [String] { SortRanks.order(values.count, by: [(FieldValue.ranks(values), false)]).map { values[Int($0)] } }
        #expect(sorted(["900 ₽", "По запросу", "1 290 ₽", "", "от 1 000 ₽", "50 ₽"]) == ["", "50 ₽", "900 ₽", "от 1 000 ₽", "1 290 ₽", "По запросу"])
        // Чисел меньше половины – текст.
        #expect(sorted(["Улун 50 г", "Габа", "100", "", "Пуэр"]) == ["", "100", "Габа", "Пуэр", "Улун 50 г"])
        #expect(sorted(["", ""]) == ["", ""])
        #expect(["url", "field.0", "field.12"].map { PageSortKey(rawValue: $0)?.rawValue } == ["url", "field.0", "field.12"])
        #expect(PageSortKey(rawValue: "field.x") == nil && PageSortKey(rawValue: "нет") == nil)
    }

    // MARK: Фикстура

    static let shopFields = ["Цена=>.price", "Артикул=>[data-sku]=>@data-sku", "Отзывов=>.review=>count", #"Код=>/"price":\s*"?([\d.]+)/"#, "Наличие=>.stock"]

    /// Обход раздела `/shop/` фикстуры командой: колонки pages.csv, продолжение и отчёт берут поля из файла.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/python3"))) func fixtureShop() async throws {
        let (fixture, port) = try PageRendererTests.startFixture()
        defer { fixture.terminate() }
        let dir = try StoreFormatTests.temporaryDirectory(), file = dir.appendingPathComponent("shop.seocrawl"), start = "http://127.0.0.1:\(port)/shop/"
        defer { try? FileManager.default.removeItem(at: dir) }
        for _ in 0..<50 where (try? await URLSession.shared.data(from: URL(string: start)!)) == nil { try await Task.sleep(for: .milliseconds(100)) }
        let r = try CLIArgumentsTests().run(["crawl", start, "--no-sitemap", "--delay", "0", "--out", file.path, "--csv", dir.path] + Self.shopFields.flatMap { ["--field", $0] })
        #expect(r.code == 0, "\(r.err)")
        let lines = try String(contentsOf: dir.appendingPathComponent("pages.csv"), encoding: .utf8).split(separator: "\r\n").map { $0.split(separator: ";", omittingEmptySubsequences: false).map(String.init) }
        #expect(lines[0].suffix(6) == ["Микроразметка", "Цена", "Артикул", "Отзывов", "Код (поле)", "Наличие"])
        let rows = Dictionary(uniqueKeysWithValues: lines.dropFirst().map { ($0[0].components(separatedBy: "/shop/")[1], Array($0.suffix(5))) })
        #expect(rows == ["": ["", "", "0", "", ""], "puer": ["1 290 ₽", "PU-0012", "0", "1290.00", "В наличии"], "oolong": ["1 100 ₽", "OO-0002", "3", "900.00", "В наличии"],
                         "gaba": ["от 2 450,50 ₽", "GA-0103", "1", "2450.50", "Под заказ"], "request": ["По запросу", "NA-0001", "0", "", "Под заказ"], "no-price": ["", "", "0", "", ""]])

        let reader = try CrawlReader(try #require(try CrawlResults.saved(in: file)))
        func names(_ ids: [Int32]) throws -> [String] { try reader.rows(ids).map { $0.url.components(separatedBy: "/shop/")[1] } }
        #expect(try names(reader.order(filter: .fieldFilled, field: 0, sortedBy: [.init(.field(0))])) == ["oolong", "puer", "gaba", "request"])
        #expect(try Set(names(reader.order(filter: .fieldEmpty, field: 1, sortedBy: []))) == ["", "no-price"])
    }
}
