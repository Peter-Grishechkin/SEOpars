import Foundation
import Testing
@testable import SEOparsCore

/// Микроразметка schema.org (P-1065). Правила и источники – SPEC, «Микроразметка schema.org».
@Suite struct StructuredDataTests {
    static func info(_ body: String, truncated: Bool = false) -> HTMLInfo { HTMLAnalyzer.parse("<html><head></head><body><h1>Чай</h1>\n\(body)</body></html>").info }
    static func ld(_ json: String...) -> String { json.map { "<script type=\"application/ld+json\">\($0)</script>" }.joined() }
    /// Чего не хватает: «Offer.price Google, Яндекс».
    static func faults(_ body: String) -> [String] {
        info(body).schemaFaults.map { "\($0.type).\($0.field) \($0.source.text)" + ($0.count > 1 ? " ×\($0.count)" : "") }
    }

    // MARK: JSON

    /// Причина и место ошибки: номер байта в блоке. `nil` – разобран.
    static func failure(_ s: String) -> String? {
        let b = Array(s.utf8)
        var p = JSONLDParser(b, JSONLDParser.body(of: b))
        do { _ = try p.parse() } catch let e as JSONLDParser.Failure { return "\(e.reason) \(e.at)" } catch {}
        return nil
    }

    @Test(arguments: [
        (#"{"a": 1,}"#, "comma 7"), ("[1, 2 , ]", "comma 6"), ("{\"a\": \"x\ny\"}", "control 8"), ("{\"a\": \"x\ty\"}", "control 8"),
        (#"{"a": "x\'y"}"#, "escape 8"), (#"{"a": "\u12G4"}"#, "escape 7"), (#"{"a": "\u+123"}"#, "escape 7"), ("{&quot;a&quot;: 1}", "entity 1"), (#"{"a": &quot;b&quot;}"#, "entity 6"),
        (#"{"a": 1 "b": 2}"#, "separator 8"), (#"{"name": "ООО "Чай""}"#, "separator 18"), (#"{"a": 012}"#, "number 6"), (#"{"a": 1.}"#, "number 6"), (#"{"a": -}"#, "number 6"),
        ("{a: 1}", "token 1"), ("{'a': 1}", "token 1"), (#"{"a" 1}"#, "token 5"), (#"{"a": True}"#, "token 6"), (#"{"a": , "b": 1}"#, "token 6"), ("{,}", "token 1"),
        (#"{"a": 1}; "#, "extra 8"), (#"{"a": 1}{"b": 2}"#, "extra 8"), (#"{"a": [1, 2"#, "end 11"), (#"{"a": "xy"#, "end 6"), (#"{"a":"#, "end 5"), ("текст", "token 0"),
        (String(repeating: "[", count: 101) + String(repeating: "]", count: 101), "tooDeep 100"),
    ])
    func badJSON(_ s: String, _ expected: String) { #expect(Self.failure(s) == expected) }

    @Test func goodJSON() throws {
        for s in [#"{}"#, "[]", #" {"a": [1, -0.5e+3, true, null, {}], "b": "\"\\\/\b\f\n\r\t"} "#, "\u{FEFF}{\"a\": 1}", String(repeating: "[", count: 100) + String(repeating: "]", count: 100),
                  "<!--\n{\"a\": \"-->\"}\n-->", "//<![CDATA[\n[1]\n//]]>", "/*<![CDATA[*/ [1] /*]]>*/", "<!-- Товар -->\n{\"a\": 1}\n<!-- конец -->"] {
            #expect(Self.failure(s) == nil, "\(s)")
        }
        let bytes = Array(#"{"a": "\ud83c\udf75 \u0447\u0430\u0439 \ud83c", "a": 2}"#.utf8)
        var p = JSONLDParser(bytes, 0..<bytes.count)
        guard case .text(let s)? = try p.parse()["a"] else { Issue.record("нет поля"); return }
        #expect(s == "🍵 чай \u{FFFD}")
    }

    /// Место – строка и символ в коде страницы. Остальные блоки разбираются, пустой – не ошибка, слишком большой – не проверен, и проверка о нём молчит.
    @Test func placeInPage() {
        let h = Self.info(Self.ld(" ", #"{"@type": "WebSite"}"#, "\n{\"@type\": \"Product\",\n \"name\": \"Чай\",}"))
        #expect(h.jsonLDErrors == [JSONLDError(block: 3, line: 4, column: 15, inPage: true, reason: .comma)])
        #expect(h.jsonLDErrorsSummary == "блок 3, строка 4 страницы, символ 15: лишняя запятая перед закрывающей скобкой")
        #expect(h.schemaTypes == SchemaTypes(jsonLD: ["WebSite"]))
        #expect(Self.info(Self.ld("{,}")).schemaTypesSummary == "не прочитана")

        let big = SFChecksTests.page(0, "https://e.com/") { $0 = Self.info(Self.ld("[\"" + String(repeating: "a", count: StructuredData.maxBlockBytes) + "\"]")) }
        #expect(big.html?.jsonLDErrorsSummary == "блок 1 не проверен: блок больше 1024 КБ")
        #expect(CrawlAnalyzer.analyze(SFChecksTests.crawl([big])).issues[.jsonLDInvalid] == nil)
    }

    /// Чужая разметка не раздувает файл обхода.
    @Test func listsAreLimited() {
        let types = (0..<200).map { "{\"@type\": \"T\($0)\"}" }.joined(separator: ",")
        let h = Self.info(Self.ld("[\(types)]") + Self.ld(Array(repeating: "{,}", count: 200).joined(separator: "</script><script type=\"application/ld+json\">")))
        #expect(h.schemaTypes?.jsonLD.count == 50 && h.jsonLDErrors.count == 50)
        #expect(Self.info(Self.ld(#"{"@type": ["\#(String(repeating: "T", count: 65))", "A,B", "Чай", "Tea;"]}"#)).schemaTypes?.isEmpty == true)
    }

    /// Предел глубины держит и разбор, и обход сущностей: на потоке обходчика стек – 512 КБ.
    @Test func deepNesting() async {
        let h = await Task.detached {
            func nested(_ open: String, _ close: String) -> String { String(repeating: open, count: 99) + #"{"@type": "Offer"}"# + String(repeating: close, count: 99) }
            return Self.info(Self.ld(nested(#"{"@type": "Product", "offers": "#, "}"), nested("[", "]"), nested(#"{"@list": "#, "}"), "{\"a\": \(nested("[", "]"))}"))
        }.value
        #expect(h.schemaTypes?.jsonLD == ["Product", "Offer"] && h.jsonLDErrors.map(\.reason) == [.tooDeep])
    }

    // MARK: Типы

    @Test func types() {
        let h = Self.info(Self.ld(
            #"{"@context": {"@vocab": "http://schema.org/"}, "@graph": [{"@type": "WebPage", "mainEntity": {"@type": "Person"}}, {"@type": ["https://schema.org/Store", "schema:Place"]}]}"#,
            #"{"@context": "https:\/\/schema.org", "@type": "WebPage"}"#,
            // Не schema.org: ни типов, ни проверок.
            #"{"@context": "https://www.w3.org/ns/activitystreams", "@type": "Product", "aggregateRating": {"@type": "AggregateRating"}}"#) + """
            <div itemscope itemtype="http://schema.org/Article https://schema.org/NewsArticle"><p itemprop="author" itemscope itemtype="//schema.org/Person"></p></div>
            <div itemscope itemtype="http://data-vocabulary.org/Breadcrumb"></div><div itemscope itemtype="Product"></div>
            """)
        #expect(h.schemaTypes == SchemaTypes(jsonLD: ["WebPage", "Store", "Place", "Person"], microdata: ["Article", "NewsArticle"]))
        #expect(h.schemaFaults.map(\.type) == ["Store", "Store", "Store", "Store"])
        #expect(h.schemaTypesSummary == "WebPage, Store, Place, Person (JSON-LD); Article, NewsArticle (microdata)")
        for t in [SchemaTypes(), SchemaTypes(jsonLD: ["A", "B"]), SchemaTypes(microdata: ["A"]), SchemaTypes(jsonLD: ["A"], microdata: ["B", "C"])] { #expect(SchemaTypes(packed: t.packed) == t) }
        // «Нет разметки» и «не считалось» – разное.
        #expect(Self.info("").schemaTypesSummary == "нет" && HTMLInfo().schemaTypesSummary == nil)
    }

    // MARK: Обязательные поля

    static let offer = #"{"@type": "Offer", "price": 0, "priceCurrency": "RUB", "availability": "InStock"}"#
    static func product(_ fields: String, name: String = "Пуэр") -> String {
        #"{"@context": "https://schema.org", "@type": "Product", "name": "\#(name)", "image": "/a.jpg", "brand": "SEOpars"\#(fields.isEmpty ? "" : ", " + fields)}"#
    }

    @Test func productFields() {
        func check(_ fields: String, _ expected: [String]) { #expect(Self.faults(Self.ld(Self.product(fields))) == expected, "\(fields)") }
        check(#""offers": \#(Self.offer)"#, [])
        check(#""offers": [\#(Self.offer), \#(Self.offer)], "review": [], "aggregateRating": null"#, [])
        check("", ["Product.offers|review|aggregateRating Google", "Product.offers Яндекс"])
        check(#""offers": """#, ["Product.offers|review|aggregateRating Google", "Product.offers Яндекс"])
        check(#""review": {"author": "Гость", "reviewRating": {"ratingValue": 5}}"#, ["Product.offers Яндекс"])
        check(#""offers": {"@type": "Offer", "price": "", "priceCurrency": null}"#,
              ["Offer.price Google, Яндекс", "Offer.priceCurrency Google для продавцов, Яндекс", "Offer.availability Яндекс"])
        // Google читает цену и из priceSpecification, Яндекс такого поля не называет.
        check(#""offers": {"@type": "Offer", "availability": "InStock", "priceSpecification": [{"price": 5, "priceCurrency": "RUB"}]}"#, ["Offer.price Яндекс", "Offer.priceCurrency Яндекс"])
        check(#""offers": {"@type": "AggregateOffer", "lowPrice": 5, "priceCurrency": "RUB", "offers": [\#(Self.offer)]}"#, [])
        check(#""offers": {"@type": "AggregateOffer", "price": 5}"#, ["AggregateOffer.lowPrice Google", "AggregateOffer.priceCurrency Google, Яндекс", "AggregateOffer.availability Яндекс"])
        check(#""offers": [{}, {"@type": "Offer"}, {"@type": "Offer", "price": 1, "priceCurrency": "RUB"}]"#, ["Offer.price Google, Яндекс", "Offer.priceCurrency Google для продавцов, Яндекс", "Offer.availability Яндекс ×2"])
        // Ссылка на предложение вне страницы: о нём ничего не известно.
        check(#""offers": {"@id": "/catalog#offer"}"#, [])
        #expect(Self.faults(Self.ld(#"{"@type": "Product", "offers": \#(Self.offer)}"#)) == ["Product.name Google, Яндекс", "Product.image Google для продавцов, Яндекс", "Product.brand Яндекс"])
    }

    /// Поисковики показывают товар только со страницы одного товара: список, группа вариантов, похожие и чужие товары не проверяются.
    @Test func otherProductsAreSkipped() {
        let bare = #"{"@type": "Product", "name": "Чай"}"#
        #expect(Self.faults(Self.ld(bare)).count == 4)
        #expect(Self.faults(Self.ld("[\(bare), \(bare)]")) == [])
        #expect(Self.faults(Self.ld(#"{"@type": "ProductGroup", "hasVariant": [\#(bare)]}"#)) == [])
        #expect(Self.faults(Self.ld(#"{"@type": "ItemList", "itemListElement": [{"@type": "ListItem", "item": \#(bare)}]}"#)) == [])
        #expect(Self.faults(Self.ld(Self.product(#""offers": \#(Self.offer), "isSimilarTo": [\#(bare)]"#))) == [])
        #expect(Self.faults(Self.ld(#"{"@type": "ItemPage", "mainEntity": \#(bare)}"#)).count == 4)
    }

    /// Блоки с одним `@id` – одно и то же, порядок не важен.
    @Test func sameIdIsMerged() {
        let rating = #"{"@type": "AggregateRating", "@id": "_:rating", "ratingValue": 5, "ratingCount": 3}"#
        #expect(Self.faults(Self.ld(#"{"@id": "_:p", "aggregateRating": {"@id": "_:rating"}}"#, rating, Self.product(#""@id": "_:p", "offers": {"@id": "_:offer"}"#),
                                    #"{"@id": "_:offer", "price": 5}"#)) == ["Offer.priceCurrency Google для продавцов, Яндекс", "Offer.availability Яндекс"])
        // Рейтинг сам по себе – без него непонятно, что оценивали.
        #expect(Self.faults(Self.ld(rating)) == ["AggregateRating.itemReviewed Google"])
    }

    @Test func ratingsAndReviews() {
        func check(_ fields: String, _ expected: [String]) { #expect(Self.faults(Self.ld(#"{"@type": "Recipe", \#(fields)}"#)) == expected, "\(fields)") }
        check(#""aggregateRating": {"ratingValue": 5, "reviewCount": 1}"#, [])
        check(#""aggregateRating": {"@type": "AggregateRating"}"#, ["AggregateRating.ratingValue Google", "AggregateRating.ratingCount|reviewCount Google"])
        check(#""review": [{"author": "А", "datePublished": "2026-12-01"}, {"author": "Б"}, {"reviewRating": {"@type": "Rating"}, "datePublished": "2026-12-01"}]"#,
              ["Review.reviewRating Google", "Review.author Google", "Review.reviewRating.ratingValue Google"])
        #expect(Self.faults(Self.ld(#"{"@type": "Review", "author": "А", "reviewRating": {"ratingValue": 5}}"#)) == ["Review.itemReviewed Google"])
    }

    @Test func breadcrumbs() {
        func check(_ items: String, _ expected: [String]) { #expect(Self.faults(Self.ld(#"{"@type": "BreadcrumbList", "itemListElement": [\#(items)]}"#)) == expected, "\(items)") }
        let home = #"{"@type": "ListItem", "position": 1, "name": "Главная", "item": "/"}"#, last = #"{"@type": "ListItem", "position": "2", "name": "Чай"}"#
        check(home + ", " + last, [])
        // Последняя – по position, а не по месту в коде.
        check(last + ", " + home, [])
        check(last + ", " + home.replacingOccurrences(of: "1", with: "3"), ["ListItem.item Google"])
        check(#"{"name": "Главная"}, {"item": {"@id": "/tea"}}, {"item": {"@id": "/tea", "name": "Чай"}}"#, ["ListItem.position Google ×3", "ListItem.item Google"])
        check(#"{"position": 1, "item": "/"}"#, ["ListItem.name Google"])
        check("", ["BreadcrumbList.itemListElement Google"])
        // Крошки проверяются и внутри страницы.
        #expect(Self.faults(Self.ld(#"{"@type": "WebPage", "breadcrumb": {"@type": "BreadcrumbList"}}"#)) == ["BreadcrumbList.itemListElement Google"])
    }

    @Test func organizations() {
        func check(_ json: String, _ expected: [String]) { #expect(Self.faults(Self.ld(json)) == expected, "\(json)") }
        check(#"{"@type": "Dentist"}"#, ["Dentist.name Google, Яндекс", "Dentist.address Google, Яндекс", "Dentist.url Яндекс", "Dentist.telephone Яндекс"])
        check(#"{"@type": ["Organization", "Store"], "name": "А", "url": "/", "address": {"@type": "PostalAddress"}, "telephone": "1"}"#, [])
        check(#"{"@type": "Corporation", "telephone": "1"}"#, ["Corporation.name Яндекс", "Corporation.url Яндекс", "Corporation.address Яндекс"])
        // Издатель, бренд, продавец и владелец сайта – не карточка организации.
        check(#"{"@type": "Organization", "name": "А", "url": "/", "logo": "/a.png"}"#, [])
        check(#"{"@graph": [{"@type": "WebSite", "publisher": {"@id": "_:o"}}, {"@type": "Organization", "@id": "_:o", "telephone": "1"}]}"#, [])
        check(#"{"@type": "Article", "publisher": {"@type": "Organization", "telephone": "1"}, "author": {"@type": "Store"}}"#, [])
        // У статьи и FAQ обязательных полей нет.
        check(#"[{"@type": "Article"}, {"@type": "NewsArticle"}, {"@type": "FAQPage"}]"#, [])
    }

    /// Значение – там, где его ищет стандарт HTML, и `itemref`.
    @Test func microdata() {
        #expect(Self.faults("""
            <div itemscope itemtype="https://schema.org/Product" itemref="more missing"><h2 itemprop="name">Улун</h2><img itemprop="image" src="/a.jpg"><i itemprop="isRelatedTo" itemscope itemtype="https://schema.org/Product"></i>
            <div><div itemprop="offers" itemscope itemtype="https://schema.org/Offer"><data itemprop="price lowPrice" value="9">девять</data><span itemprop="priceCurrency" content="RUB"></span></div></div></div>
            <div id="more"><meta itemprop="brand" content="SEOpars"><link itemprop="availability" href="https://schema.org/InStock"></div>
            """) == ["Offer.availability Яндекс"])
        #expect(Self.faults("""
            <div itemscope itemtype="https://schema.org/Product"><b itemprop="name"> </b><img itemprop="image" src=""><a itemprop="url"></a><meta itemprop="brand"></div>
            """) == ["Product.name Google, Яндекс", "Product.image Яндекс", "Product.brand Яндекс", "Product.offers|review|aggregateRating Google", "Product.offers Яндекс"])
        let crumbs = """
            <ol itemscope itemtype="https://schema.org/BreadcrumbList"><li itemprop="itemListElement" itemscope itemtype="https://schema.org/ListItem"><a itemprop="item" href="/"><span itemprop="name">Главная</span></a><meta itemprop="position" content="1"></li>
            <li itemprop="itemListElement" itemscope itemtype="https://schema.org/ListItem"><a itemprop="item" itemscope itemtype="https://schema.org/WebPage" itemid="/tea" href="/tea"><span itemprop="name">Чай</span></a><meta itemprop="position" content="2"></li>
            <li itemprop="itemListElement" itemscope itemtype="https://schema.org/ListItem"><span itemprop="name">Пуэр</span><meta itemprop="position" content="3"></li></ol>
            """
        #expect(Self.faults(crumbs) == [])
        #expect(Self.faults(crumbs.replacingOccurrences(of: "itemprop=\"item\" href=\"/\"", with: "href=\"/\"")) == ["ListItem.item Google"])
        // Предложение рядом с товаром, но без itemprop="offers" – не его.
        #expect(Self.faults("""
            <div itemscope itemtype="https://schema.org/Product"><b itemprop="name">Чай</b><img itemprop="image" src="/a"><i itemprop="brand">А</i><div itemscope itemtype="https://schema.org/Offer"></div></div>
            """) == ["Product.offers|review|aggregateRating Google", "Product.offers Яндекс"])
    }

    // MARK: Проверки

    @Test func issuesAndDetails() throws {
        func page(_ id: Int32, _ body: String, truncated: Bool = false) -> PageRecord {
            var p = SFChecksTests.page(id, "https://e.com/\(id)")
            let h = Self.info(body)
            (p.html!.schemaTypes, p.html!.schemaFaults, p.html!.jsonLDErrors) = (h.schemaTypes, h.schemaFaults, h.jsonLDErrors)
            p.truncated = truncated
            return p
        }
        let broken = Self.ld("{,}", #"{"@type": "BreadcrumbList"}"#)
        let d = SFChecksTests.crawl([page(0, ""), page(1, Self.ld(Self.product(#""offers": \#(Self.offer)"#))), page(2, broken), page(3, broken, truncated: true)])
        let a = CrawlAnalyzer.analyze(d), details = IssueDetails(d, a)
        #expect(a.issues[.jsonLDInvalid] == [2] && a.issues[.schemaFieldMissing] == [2])
        #expect(details.text(.jsonLDInvalid, page: 2) == "1: блок 1, строка 2 страницы, символ 37: здесь должно быть поле или значение в двойных кавычках")
        #expect(details.text(.schemaFieldMissing, page: 2) == "1: BreadcrumbList: itemListElement (Google), JSON-LD")
        #expect(PageRow.build(d, a).map(\.schemaTypes) == ["нет", "Product, Offer (JSON-LD)", "BreadcrumbList (JSON-LD)", "BreadcrumbList (JSON-LD)"])
        #expect(IssueID.jsonLDInvalid.severity == .error && IssueID.schemaFieldMissing.severity == .warning)
        #expect([IssueID.jsonLDInvalid, .schemaFieldMissing].allSatisfy { $0.group == .schema && !$0.needsFullCrawl })
        #expect(SchemaFault(type: "AggregateRating", field: "ratingCount|reviewCount", source: .google, microdata: true, count: 3).text
            == "AggregateRating: ratingCount или reviewCount ×3 (Google), microdata")
        try StoreAnalyzerTests.check(d)
    }
}
