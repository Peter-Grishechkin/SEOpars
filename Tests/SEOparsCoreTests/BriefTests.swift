import AppKit
import Foundation
import Testing
@testable import SEOparsCore

/// ТЗ по найденным проблемам (P-1063). Решения – SPEC, «Кнопка «Подготовить ТЗ»».
@Suite struct BriefTests {
    // MARK: Тексты проверок

    /// ТЗ читают без SEOpars: про его окно и настройки – только в примечаниях для окна.
    @Test func textsAreForPeopleWithoutSEOpars() {
        for id in IssueID.allCases {
            for text in [id.problem, id.fix] {
                #expect(!text.isEmpty && text.hasSuffix(".") && !text.contains("  "), "\(id)")
                for word in ["инспектор", "вкладка «", "вкладке «", "Порогах и настройках", "молчит", "обходчик", "Область контента", "—", "SEOpars"] {
                    #expect(!text.contains(word), "\(id): \(word)")
                }
            }
            #expect(!id.help.contains("—") && !id.howToFix(Thresholds()).contains("—"), "\(id)")
        }
    }

    @Test func audiences() {
        for id in IssueID.allCases {
            #expect(BriefAudience.all.includes(id) && BriefAudience.developer.includes(id) != BriefAudience.content.includes(id), "\(id)")
        }
        #expect(IssueGroup.allCases.filter { g in IssueID.allCases.contains { $0.group == g && $0.audience == .content } } == [.title, .description, .h1, .headings, .content])
        #expect(IssueID.allCases.filter { !$0.isInBriefByDefault }.allSatisfy { $0.severity == .notice })
    }

    // MARK: Markdown

    /// Что увидит человек: текст без разметки и адреса ссылок. Разбирает Foundation (cmark-gfm).
    static func rendered(_ markdown: String) throws -> (text: String, links: [String]) {
        let a = try AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return (String(a.characters), a.runs.compactMap { $0.link?.absoluteString })
    }

    @Test(arguments: [
        "Чай | «Улун» *со скидкой* _сегодня_", "**жирный** __тоже__ ~~нет~~ ~5 км~", "<b>Чай</b> <script>", "`код` ``два``", "a \\ b \\| c", "[ссылка](https://e.ru/)", "![картинка](x)",
        "R&D &amp; &quot;чай&quot; &#39;", "* пункт", "# заголовок", "1. первый", "a_b_c *", "_a_b_", "чай_улун_/_x", "__init__", "\\", "|", "5 > 3 < 7",
    ])
    func foreignTextIsShownAsIs(_ s: String) throws {
        #expect(try Self.rendered("1. x – " + BriefText.value(s, origin: "")).text == "1. x – " + s)
        #expect(try Self.rendered(BriefText.code(s)).text == s)
        #expect(!BriefText.value(s, origin: "").contains("\n"))
    }

    @Test func whitespaceAndLongText() throws {
        #expect(BriefText.value(" Чай\n\tи  кофе\r\n", origin: "") == "Чай и кофе")
        #expect(BriefText.value("—", origin: "") == "")
        #expect(BriefText.value(String(repeating: "чай ", count: 400), origin: "").count == BriefText.maxLength + 1)
        #expect(BriefText.code("a\nb") == "`a b`")
    }

    @Test(arguments: [
        ("https://e.ru/a_b/*c*(1)", "/a_b/*c*(1)", "https://e.ru/a_b/*c*%281%29"),
        ("https://e.ru/", "https://e.ru/", "https://e.ru/"),
        ("https://e.ru/чай/?q=a%20b&t[]=1|2", "/чай/?q=a%20b&t[]=1|2", "https://e.ru/%D1%87%D0%B0%D0%B9/?q=a%20b&t%5B%5D=1%7C2"),
        ("https://сайт.рф:8443/чай", "https://сайт.рф:8443/чай", "https://xn--80aswg.xn--p1ai:8443/%D1%87%D0%B0%D0%B9"),
        ("https://e.ru/a\"<b>\\`", "/a\"<b>\\`", "https://e.ru/a%22%3Cb%3E%5C%60"),
    ])
    func links(_ shown: String, _ text: String, _ target: String) throws {
        let r = try Self.rendered("1. " + BriefText.link(shown, origin: "https://e.ru"))
        #expect(r.text == "1. " + text && r.links == [target])
        // Адрес запроса восстановлен: читаемый вид у него тот же.
        #expect(URLNormalizer.display(target).replacingOccurrences(of: "%28", with: "(").replacingOccurrences(of: "%29", with: ")")
            .replacingOccurrences(of: "%5B", with: "[").replacingOccurrences(of: "%5D", with: "]") == shown)
    }

    /// Адреса внутри подробностей – тоже ссылки, теги в наших текстах видны.
    @Test func detailsAndTags() throws {
        let r = try Self.rendered(BriefText.value("3: «под*робнее» → https://e.ru/a_b | https://x.ru/ ×2, например: https://e.ru/c, https://e.ru/d; всё", origin: "https://e.ru"))
        #expect(r.text == "3: «под*робнее» → /a_b | https://x.ru/ ×2, например: /c, /d; всё")
        #expect(r.links == ["https://e.ru/a_b", "https://x.ru/", "https://e.ru/c", "https://e.ru/d"])
        #expect(BriefText.escape("privacy_policy _да_") == "privacy_policy \\_да\\_")
        #expect(BriefText.prose("Тег <h1> и <meta http-equiv=\"refresh\">, но 5 < 7 и utm_*") == "Тег `<h1>` и `<meta http-equiv=\"refresh\">`, но 5 \\< 7 и utm\\_\\*")
        for id in IssueID.allCases {
            for text in [id.problem, id.fix, id.title(Thresholds())] { #expect(try Self.rendered(BriefText.prose(text)).text == text, "\(id)") }
        }
    }

    // MARK: ТЗ целиком

    static let date = Date(timeIntervalSince1970: 1_798_027_200) // полдень UTC: почти в любом поясе это 23.12.2026

    /// 60 страниц без title, у первой из них – больше всего входящих; главная с битой ссылкой и неудобным title; страница под noindex.
    static func crawl() -> CrawlData {
        var d = CrawlData(config: CrawlConfig())
        d.config.startURL = "https://e.com/"
        d.config.userAgentPreset = .googlebot
        d.config.excludePatterns = ["/a|b`c/"]
        func add(_ url: String, status: Int = 200, _ html: (inout HTMLInfo) -> Void = { _ in }) -> Int32 {
            let id = Int32(d.urls.count)
            var p = PageRecord(id: id, url: url, state: .fetched), h = HTMLInfo()
            p.statusCode = status
            p.contentType = "text/html"
            if status == 200 {
                (h.titles, h.descriptions, h.wordCount) = (["Чай \(id) – каталог китайского чая с доставкой"], ["Описание \(id): " + String(repeating: "чай ", count: 20)], 500)
                h.headings = [Heading(level: 1, text: "Чай \(id)"), Heading(level: 2, text: "Сорта \(id)")]
                h.canonicals = [url]
                html(&h)
                p.html = h
            }
            d.urls.append(url)
            d.pageIndex[id] = d.pages.count
            d.pages.append(p)
            d.links.append(LinkRecord(source: id, target: id, anchor: "", rel: [], kind: .canonical, zone: .other, external: false))
            return id
        }
        func link(_ from: Int32, _ to: Int32) { d.links.append(LinkRecord(source: from, target: to, anchor: "чай", rel: [], kind: .anchor, zone: .content, external: false)) }
        let home = add("https://e.com/") { $0.titles = ["Чай | *улун*\n<b>и</b> пуэр"] }, gone = add("https://e.com/%D0%BD%D0%B5%D1%82", status: 404)
        let closed = add("https://e.com/closed") { $0.metaRobots = ["noindex"] }
        d.startId = home
        link(home, gone)
        link(home, closed)
        link(closed, home)
        var bare: [Int32] = []
        for i in 0..<60 { bare.append(add("https://e.com/p\(i)") { $0.titles = [] }) }
        // Входящих: у последней больше всех, у остальных поровну – они по порядку id.
        for id in bare { link(home, id); link(closed, id); link(id, home); link(id, closed); if id != bare[59] { link(id, bare[59]) } }
        return d
    }

    static func reader(_ d: CrawlData, queue: [String] = [], in dir: URL) throws -> CrawlReader {
        let file = try StoreAnalyzerTests.save(d, in: dir), store = try CrawlStore.open(at: file)
        try store.setMeta("createdAt", Data(String(date.timeIntervalSince1970).utf8))
        if !queue.isEmpty {
            let first = d.urls.count
            try store.write(StoreWrite(newURLs: queue.enumerated().map { URLEntry(id: Int32(first + $0.offset), url: $0.element) }, queueAdd: queue.indices.map { QueueItem(id: Int32(first + $0), depth: 1, priority: 0, seq: $0) }))
        }
        return try CrawlReader(StoreAnalyzer.analyze(file))
    }

    @Test func sample() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let export = CrawlExport(try Self.reader(Self.crawl(), in: dir)), out = dir.appendingPathComponent("тз/тз.md")
            let issues: [IssueID] = [.titleMissing, .titleTooShort, .noindex, .brokenInternalLinks, .client4xx, .h1Missing]
            #expect(try export.writeBrief(issues, to: out) == ["issue-titleMissing.csv"])
            let text = try String(contentsOf: out, encoding: .utf8)
            let pages = "1. [/p59](https://e.com/p59)\n" + (0..<49).map { "\($0 + 2). [/p\($0)](https://e.com/p\($0))" }.joined(separator: "\n")
            let sample = """
                # ТЗ для сайта e.com

                - Сайт: [https://e.com/](https://e.com/)
                - Дата обхода: 23.12.2026
                - Обойдено страниц: 63
                - Без адресов по правилам: `` /a|b`c/ ``
                - Запреты robots.txt: соблюдались
                - User-Agent: `Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)`
                - Чем проверяли: SEOpars \(UserAgentPreset.version), программа для проверки сайтов
                - Исполнитель, программист:
                - Исполнитель, контент-менеджер:
                - Срок:

                Сначала идут ошибки, потом предупреждения и замечания. Адреса в каждой задаче – от страниц, на которые больше всего ссылок внутри сайта.

                ## Программисту

                ### 1. Код 4xx

                **Ошибка · страниц: 1**

                **Что не так.** Адрес не открывается: сервер отвечает ошибкой 4xx, чаще всего 404 – «страница не найдена».

                **Как исправить.** Если страница нужна – верните её. Если удалена навсегда – поставьте редирект 301 на близкую по смыслу страницу или оставьте 404 и уберите ссылки на неё.

                **Готово, когда** повторный обход SEOpars с теми же настройками не находит этих страниц в проверке «Код 4xx».

                **Страницы**, после адреса – ответ:

                1. [/нет](https://e.com/%D0%BD%D0%B5%D1%82) – 404, 0 мс

                ### 2. Есть битые внутренние ссылки

                **Ошибка · страниц: 1**

                **Что не так.** На странице есть ссылки на адреса этого сайта, которые не открываются: сервер отвечает ошибкой 4xx, 5xx или не отвечает.

                **Как исправить.** Поставьте вместо них рабочие адреса или удалите ссылки.

                **Готово, когда** повторный обход SEOpars с теми же настройками не находит этих страниц в проверке «Есть битые внутренние ссылки».

                **Страницы**, после адреса – ссылки:

                1. [https://e.com/](https://e.com/) – 1: [/нет](https://e.com/%D0%BD%D0%B5%D1%82)

                ### 3. noindex

                **Предупреждение · страниц: 1**

                **Что не так.** Страница закрыта от поиска: в её коде или в ответе сервера стоит noindex, и в результаты поиска она не попадёт.

                **Как исправить.** Если страница должна быть в поиске, уберите noindex из meta robots или заголовка X-Robots-Tag. Если она закрыта специально, достаточно убрать её из sitemap.

                **Готово, когда** по каждой странице подтверждено, что так задумано, или исправлено.

                **Страницы**, после адреса – индексируемость:

                1. [/closed](https://e.com/closed) – noindex

                ## Контент-менеджеру

                ### 4. Title отсутствует или пустой

                **Ошибка · страниц: 60**

                **Что не так.** У страницы нет title – заголовка, который поисковик показывает в результатах поиска, а браузер – на вкладке. Поисковик тогда подбирает заголовок сам.

                **Как исправить.** Пропишите title: о чём страница и чем она отличается от соседних. В CMS это обычно поле «SEO-заголовок» или шаблон title для раздела.

                **Готово, когда** повторный обход SEOpars с теми же настройками не находит этих страниц в проверке «Title отсутствует или пустой».

                **Страницы**:

                \(pages)

                И ещё страниц: 10. Полный список – в файле [issue-titleMissing.csv](issue-titleMissing.csv).

                ### 5. Title короче 30 символов

                **Предупреждение · страниц: 1**

                **Что не так.** Title – заголовок страницы в результатах поиска – слишком короткий: из него мало что понятно о странице.

                **Как исправить.** Допишите title: что на странице, для кого, где.

                Порог – рабочий ориентир, а не норма Яндекса или Google.

                **Готово, когда** повторный обход SEOpars с теми же настройками не находит этих страниц в проверке «Title короче 30 символов».

                **Страницы**, после адреса – Title, в скобках – длина:

                1. [https://e.com/](https://e.com/) – Чай \\| \\*улун\\* \\<b\\>и\\</b\\> пуэр (26)

                """
            // Построчно: в сообщении об ошибке видна строка, а не весь текст.
            for (new, old) in zip(text.components(separatedBy: "\n"), sample.components(separatedBy: "\n")) where new != old { Issue.record("«\(new)», в образце «\(old)»") }
            #expect(text.count == sample.count)
            // В CSV – все страницы, в том же порядке.
            let csv = try String(contentsOf: out.deletingLastPathComponent().appendingPathComponent("issue-titleMissing.csv"), encoding: .utf8).components(separatedBy: "\r\n").dropFirst().dropLast()
            #expect(csv.map { $0.split(separator: ";")[0] } == ["https://e.com/p59"] + (0..<59).map { "https://e.com/p\($0)" })
        }
    }

    /// Без файлов рядом: в буфере обмена на CSV не ссылаемся. Одному исполнителю – одна часть.
    @Test func copied() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let export = CrawlExport(try Self.reader(Self.crawl(), in: dir)), text = try export.brief([.titleMissing])
            #expect(text.contains("И ещё страниц: 10. Полный список – по запросу.") && !text.contains(".csv"))
            #expect(text.contains("- Исполнитель:\n") && !text.contains("## Программисту") && text.contains("## Контент-менеджеру"))
            #expect(try export.brief([.h1Missing]).hasSuffix("Проблем не найдено.\n"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { !$0.contains("seocrawl") } == [])
        }
    }

    @Test func unfinishedCrawl() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let export = CrawlExport(try Self.reader(Self.crawl(), queue: ["https://e.com/x1", "https://e.com/x2"], in: dir))
            let sections = try export.brief([.titleMissing, .brokenInternalLinks]).components(separatedBy: "\n### ")
            #expect(sections[0].contains("**Обход не закончен: обойдено 63, в очереди 2.** Проверены не все страницы"))
            #expect(sections[1].contains("Есть битые внутренние ссылки") && sections[1].contains("*Предварительно: обход не закончен"))
            #expect(sections[2].contains("Title отсутствует") && !sections[2].contains("Предварительно"))
        }
    }

    /// Чужие файлы на месте, а неудачная попытка своих не оставляет.
    @Test func nothingIsOverwritten() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let export = CrawlExport(try Self.reader(Self.crawl(), in: dir)), folder = dir.appendingPathComponent("тз"), out = folder.appendingPathComponent("тз.md")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("чужое".utf8).write(to: out)
            #expect(throws: StoreError.self) { try export.writeBrief([.titleMissing], to: out) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["тз.md"] && Data(contentsOf: out) == Data("чужое".utf8))
            try FileManager.default.removeItem(at: out)
            // Результаты в файле сменились: ошибка посреди работы.
            var t = Thresholds()
            t.titleMax = 1
            _ = try StoreAnalyzer.analyze(export.reader.results.file, thresholds: t)
            #expect(throws: StoreError.self) { try export.writeBrief([.titleMissing], to: out) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [])
        }
    }

    /// Второе ТЗ в ту же папку: прежние файлы целы, у нового CSV свой номер, и ссылка в тексте ведёт на него.
    @Test func secondBriefJoinsTheSameFolder() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let export = CrawlExport(try Self.reader(Self.crawl(), in: dir)), folder = dir.appendingPathComponent("тз"), part = dir.appendingPathComponent("тз.part")
            let first = CrawlExport.freeName("ТЗ", "md", in: [folder])
            #expect(try export.writeBrief([.titleMissing], to: folder.appendingPathComponent(first)) == ["issue-titleMissing.csv"])
            let before = try Data(contentsOf: folder.appendingPathComponent(first)), second = CrawlExport.freeName("ТЗ", "md", in: [folder])
            #expect(first == "ТЗ.md" && second == "ТЗ-2.md")
            #expect(try export.writeBrief([.titleMissing], to: part.appendingPathComponent(second), joining: folder) == ["issue-titleMissing-2.csv"])
            #expect(try String(contentsOf: part.appendingPathComponent(second), encoding: .utf8).contains("[issue-titleMissing-2.csv](issue-titleMissing-2.csv)"))
            #expect(try Data(contentsOf: folder.appendingPathComponent(first)) == before)
        }
    }

    // MARK: docx

    /// Документ читает система: текст, ссылки и чужие знаки на месте, разметки Markdown в нём нет.
    @Test func docx() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let export = CrawlExport(try Self.reader(Self.crawl(), in: dir)), out = dir.appendingPathComponent("тз.docx")
            let issues: [IssueID] = [.titleMissing, .titleTooShort, .brokenInternalLinks, .client4xx]
            try export.writeBrief(issues, to: out)
            let text = try NSAttributedString(url: out, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
            #expect(text.string.contains("ТЗ для сайта e.com") && text.string.contains("Без адресов по правилам: /a|b`c/") && text.string.contains("Готово, когда"))
            #expect(!text.string.contains("**") && !text.string.contains("](") && !text.string.contains("## ") && !text.string.contains("\\"))
            #expect(text.string.contains("\n1. /p59"))
            // Ссылки в docx система не читает даже из своих документов, поэтому – прямо из файла.
            let unzip = Process(), pipe = Pipe()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            (unzip.arguments, unzip.standardOutput) = (["-p", out.path, "word/_rels/document.xml.rels"], pipe)
            try unzip.run()
            let links = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(links.contains("Target=\"https://e.com/p59\"") && links.contains("Target=\"issue-titleMissing.csv\""))
        }
        let odd = try BriefDocument.docx("# A\u{1}\\*\\<b\\> & \"q\"\n\n1. ``x`y`` **жирный \\*\\***\n   - [т\\]](https://e.com/?a=1&b=2)\n\n1. снова\n")
        let text = try NSAttributedString(data: odd, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil).string
        #expect(text.contains("A*<b> & \"q\"") && text.contains("x`y жирный **") && text.contains("т]"), "\(text)")
    }

    // MARK: Повторы и шаблон

    /// Группа повторов целиком, самая заметная страница – первой; у каждой страницы видно, с какой она совпала и сколько их.
    @Test func duplicatesAreGrouped() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var d = Self.crawl()
            for (i, id) in [10, 20, 30, 40, 50].enumerated() {
                d.pages[id].html?.titles = [i < 3 ? "- Чай *улун*" : "Пуэр"]
                d.pages[id].html?.contentHash = i < 2 ? "a" : ""
            }
            for source: Int32 in [5, 6, 7] { d.links.append(LinkRecord(source: source, target: 30, anchor: "чай", rel: [], kind: .anchor, zone: .content, external: false)) }
            let reader = try Self.reader(d, in: dir), text = try CrawlExport(reader).brief([.titleDuplicate, .duplicateContent])
            #expect(text.contains("""
                **Группы страниц: 1**, в каждой группе текст один и тот же:

                1. страниц: 2
                   - [/p7](https://e.com/p7)
                   - [/p17](https://e.com/p17)
                """), "\(text)")
            #expect(text.contains("""
                **Группы страниц: 2**, у каждой группы один title:

                1. «- Чай \\*улун\\*» – страниц: 3
                   - [/p27](https://e.com/p27)
                   - [/p7](https://e.com/p7)
                   - [/p17](https://e.com/p17)
                2. «Пуэр» – страниц: 2
                """), "\(text)")
            #expect(try reader.values(of: .titleDuplicate, reader.rows([10, 30, 40])) == [
                "- Чай *улун* (12) – как у https://e.com/p27, всего одинаковых: 3", "- Чай *улун* (12) – как у https://e.com/p7, всего одинаковых: 3", "Пуэр (4) – как у https://e.com/p47",
            ])
            let page = try reader.page(10), notes = try reader.duplicateNotes(#require(page))
            #expect(notes.map { "\($0.name): \($0.text)" } == ["Title: как у https://e.com/p27, всего одинаковых: 3", "Текст: как у https://e.com/p17"])
        }
    }

    /// Одна группа на все страницы места не занимает: первые адреса и сколько ещё. У следующих групп адреса тоже есть.
    @Test func bigGroupIsCut() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var d = Self.crawl()
            for id in 3..<63 { d.pages[id].html?.titles = [id < 60 ? "Чай" : "Пуэр"] }
            let text = try CrawlExport(Self.reader(d, in: dir)).brief([.titleDuplicate]), lines = text.components(separatedBy: "\n")
            #expect(lines.count { $0.hasPrefix("   - [") } == 28 && lines.contains("   - и ещё страниц: 32") && lines.contains("1. «Пуэр» – страниц: 3"), "\(text)")
            #expect(text.hasSuffix("\n\nПолный список – по запросу.\n"))
        }
    }

    /// Битая ссылка меню и картинка подвала – по одному пункту, страницы со своей ошибкой – отдельно и только с ней. CSV – прежний, со всем.
    @Test func templateIsOneItem() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var d = Self.crawl()
            let lost = Int32(d.urls.count)
            d.urls.append("https://e.com/lost")
            var p = PageRecord(id: lost, url: "https://e.com/lost", state: .fetched)
            p.statusCode = 500
            d.pageIndex[lost] = d.pages.count
            d.pages.append(p)
            func link(_ from: Int32, _ to: Int32, _ zone: LinkZone) { d.links.append(LinkRecord(source: from, target: to, anchor: "чай", rel: [], kind: .anchor, zone: zone, external: false)) }
            for id: Int32 in 3..<63 {
                link(id, 1, .nav)
                link(id, 1, .footer)
                d.pages[Int(id)].html?.imagesWithoutAlt = id == 9 ? 3 : 1
                d.pages[Int(id)].html?.imagesWithoutAltSamples = id == 9 ? ["/logo.svg", "/own.jpg", "/own.jpg"] : ["/logo.svg"]
            }
            link(8, lost, .content)
            let export = CrawlExport(try Self.reader(d, in: dir)), text = try export.brief([.brokenInternalLinks, .imagesWithoutAlt])
            #expect(text.contains("""
                **Повторяется на многих страницах** – похоже, это шаблон: меню, подвал или общий блок. Там и исправляйте, один раз:

                - [/нет](https://e.com/%D0%BD%D0%B5%D1%82) – на страницах: 61 (контент, меню, подвал), например [https://e.com/](https://e.com/)

                **Страницы, где есть и другое:** 1, после адреса – ссылки:

                1. [/p5](https://e.com/p5) – 1: [/lost](https://e.com/lost)

                Полный список – по запросу.
                """), "\(text)")
            #expect(text.contains("- /logo.svg – на страницах: 60, например [/p59](https://e.com/p59)\n"), "\(text)")
            #expect(text.contains("1. [/p6](https://e.com/p6) – 2: /own.jpg\n"), "\(text)")
            let row = try export.reader.rows([9])
            #expect(try export.reader.values(of: .imagesWithoutAlt, row) == ["3: /logo.svg | /own.jpg"])

            // Обход хранит 20 картинок: здесь все они – шаблон, но без alt на странице 25. Что это за остальные, неизвестно, и страница не теряется.
            let icons = IssueItems(total: 25, items: (0..<20).map { .init(name: "\($0).svg") })
            #expect(icons.own(without: Set(icons.items.map(\.name)))?.text == "5: ещё 5")
            #expect(IssueItems(total: 3, items: [.init(name: "a", count: 3)]).own(without: ["a"]) == nil)

            // Доли: меню – от 5 %, остальное – от 20 %, и не меньше 10 страниц.
            #expect(IssueTemplate.isTemplate(pages: 10, inMenu: 5, of: 200) && !IssueTemplate.isTemplate(pages: 10, inMenu: 4, of: 200))
            #expect(IssueTemplate.isTemplate(pages: 40, inMenu: 0, of: 200) && !IssueTemplate.isTemplate(pages: 9, inMenu: 9, of: 9))
        }
    }

    /// В шаблоне больше пунктов, чем помещается: сколько осталось, видно.
    @Test func bigTemplateIsCounted() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var d = Self.crawl()
            for n in 0..<60 {
                let id = Int32(d.urls.count)
                d.urls.append("https://e.com/old\(n)")
                var p = PageRecord(id: id, url: d.urls[Int(id)], state: .fetched)
                p.statusCode = 404
                d.pageIndex[id] = d.pages.count
                d.pages.append(p)
                for source: Int32 in 3..<63 { d.links.append(LinkRecord(source: source, target: id, anchor: "чай", rel: [], kind: .anchor, zone: .nav, external: false)) }
            }
            let text = try CrawlExport(Self.reader(d, in: dir)).brief([.brokenInternalLinks]), lines = text.components(separatedBy: "\n")
            #expect(lines.count { $0.contains(" – на страницах: 60 (меню)") } == 50 && lines.contains("- и ещё пунктов: 10"), "\(text)")
        }
    }

    /// `report --brief` даёт то же, что окно: по умолчанию – ошибки и предупреждения. Готовый файл не трогает.
    @Test func cli() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let reader = try Self.reader(CrawlReaderTests.crawl(501), in: dir), file = reader.results.file.path, folder = dir.appendingPathComponent("тз")
            func run(_ name: String, _ keys: [String]) throws -> String? {
                let r = try CLIArgumentsTests().run(["report", file, "--brief", folder.appendingPathComponent(name).path] + keys)
                return r.code == 0 && r.out.contains("ТЗ: ") ? try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) : nil
            }
            let export = CrawlExport(reader), main = IssueID.allCases.filter(\.isInBriefByDefault)
            #expect(try run("a.md", []) == export.brief(main))
            #expect(try run("b.md", ["--brief-for", "content"]) == export.brief(main.filter(BriefAudience.content.includes)))
            #expect(try run("c.md", ["--brief-for", "developer", "--brief-notices"]) == export.brief(IssueID.allCases.filter(BriefAudience.developer.includes)))
            let again = try CLIArgumentsTests().run(["report", file, "--brief", folder.appendingPathComponent("a.md").path])
            #expect(again.code == 1 && again.err.contains("Файл уже существует") && again.out.isEmpty)
        }
    }

    /// Каждая проверка – один раз, у своего исполнителя, с тем же числом страниц, что во вкладке «Проблемы»; в CSV – все страницы.
    @Test func everyIssueOnce() throws {
        var seen: Set<IssueID> = []
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            try CrawlReaderTests.each(500..<530) { p, seed in
                let folder = dir.appendingPathComponent("\(seed)"), out = folder.appendingPathComponent("тз.md"), t = p.data.config.thresholds
                let csv = try CrawlExport(p.reader).writeBrief(IssueID.allCases, to: out), text = try String(contentsOf: out, encoding: .utf8)
                let parts = text.components(separatedBy: "\n## ").dropFirst().map { $0.components(separatedBy: "\n### ") }
                for (issue, pages) in p.analysis.issues where !pages.isEmpty {
                    seen.insert(issue)
                    let found = parts.flatMap { part in part.dropFirst().filter { $0.contains(". \(BriefText.prose(issue.title(t)))\n") }.map { (part[0], $0) } }
                    try #require(found.count == 1, "\(issue), seed \(seed)")
                    let (who, section) = found[0]
                    #expect(who.hasPrefix(issue.audience.title), "\(issue), seed \(seed)")
                    #expect(section.contains("**\(issue.severity.title) · страниц: \(pages.count)**"), "\(issue), seed \(seed)")
                    // Повторы – группами, поэтому адреса там пунктами второго уровня. Общее для многих страниц – отдельно, и сами страницы тогда не перечисляются.
                    let listed = section.components(separatedBy: "\n").count { $0.range(of: issue.duplicate == nil ? "^[0-9]+\\. \\[" : "^   - \\[", options: .regularExpression) != nil }
                    #expect(section.contains("Повторяется на многих страницах") ? listed < pages.count : listed == min(50, pages.count), "\(issue), seed \(seed)")
                    #expect(csv.contains("issue-\(issue.rawValue).csv") == (pages.count > 50), "\(issue), seed \(seed)")
                }
                #expect(parts.flatMap { $0.dropFirst() }.count == p.analysis.issues.values.count { !$0.isEmpty }, "seed \(seed)")
            }
        }
        #expect(seen.count > 60)
    }
}
