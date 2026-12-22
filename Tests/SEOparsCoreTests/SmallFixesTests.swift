import Foundation
import Testing
@testable import SEOparsCore

/// Мелкие пункты «Находок»: обход без хоста (P-747-1), ключи seopars-bench (P-747-2), обрезка посреди символа (P-747-4),
/// битые байты в UTF-8 (P-747-18).
@Suite struct SmallFixesTests {
    static func config(_ start: String = "", list: [String]? = nil) -> CrawlConfig {
        var cfg = CrawlConfig()
        cfg.startURL = start
        if let list { (cfg.mode, cfg.listURLs) = (.list, list) }
        return cfg
    }

    static let noHost = ["http://", "https://", "https:///catalog/", "http://?a=1", "http://:8080/", "http://./", "", "  ", "#top"]

    @Test(arguments: noHost) func startWithoutHostIsRejected(_ address: String) {
        #expect(Crawler.startProblem(Self.config(address))?.contains("«\(address)»") == true)
        #expect(Crawler.startProblem(Self.config(list: [address, "http://"])) != nil)
        // Одного верного адреса в списке хватает.
        #expect(Crawler.startProblem(Self.config(list: [address, "example.com"])) == nil)
    }

    @Test(arguments: ["example.com", "http://example.com", "HTTPS://Example.com./a", "чай.рф", "http://127.0.0.1:18995/", "localhost:8080"])
    func normalStartIsAccepted(_ address: String) {
        #expect(Crawler.startProblem(Self.config(address)) == nil)
    }

    /// Путь окна: ошибка до создания файла, сессию можно запустить снова с верным адресом.
    @Test @MainActor func sessionWithoutHostCreatesNoFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config("http://"))
        await #expect(throws: StoreError.self) { try await session.start(in: dir) }
        #expect(session.canStart && session.fileURL == nil && session.state == .idle)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test(arguments: ["http://", "http://./"]) func cliWithoutHostCreatesNoFile(_ address: String) throws {
        let r = try CLIArgumentsTests().run(["crawl", address])
        #expect(r.code == 1)
        #expect(r.err.contains("Некорректный адрес: «\(address)»") && r.err.contains("Справка: seopars-cli --help"), "\(r.err)")
        #expect(r.out.isEmpty && r.files.isEmpty)
    }

    @Test func cliListWithoutAddressesCreatesNoFile() throws {
        let r = try CLIArgumentsTests().run(["crawl", "--list", "list.txt"], list: "http://\nhttps:///a\n")
        #expect(r.code == 1)
        #expect(r.err.contains("В списке нет ни одного корректного адреса."), "\(r.err)")
        #expect(r.out.isEmpty && r.files == ["list.txt"])
    }

    @Test(arguments: [
        (["--threads", "abc"], "Неверное значение --threads: abc. Нужно целое число не меньше 1."),
        (["--threads", "0"], "Неверное значение --threads: 0"),
        (["--delay", "-5"], "Неверное значение --delay: -5. Нужно целое число не меньше 0."),
        (["--delay", "1.5"], "Неверное значение --delay: 1.5"),
        (["--threads"], "У ключа --threads нет значения."),
        (["--threads", "--delay", "0"], "У ключа --threads нет значения."),
        (["--foo", "1"], "Неизвестный ключ: --foo."),
        (["https://example.org/"], "Лишний аргумент: https://example.org/."),
        // Верные значения проходят: ошибка только про --foo.
        (["--threads", "1", "--delay", "0", "--foo"], "Неизвестный ключ: --foo."),
    ]) func benchRejectsBadOptions(_ options: [String], expected: String) throws {
        let r = try CLIArgumentsTests().run(["live", "https://example.com/", "--dir", "."] + options, program: "seopars-bench")
        #expect(r.code == 1)
        #expect(r.err.contains(expected), "\(r.err)")
        #expect(r.files.isEmpty)
    }

    @Test(arguments: [(["live", "http://", "--dir", "."], "Некорректный адрес: «http://»"),
                      (["live", "--dir", "."], "Не указан адрес.")])
    func benchRejectsBadAddress(_ arguments: [String], expected: String) throws {
        let r = try CLIArgumentsTests().run(arguments, program: "seopars-bench")
        #expect(r.code == 1)
        #expect(r.err.contains(expected), "\(r.err)")
        #expect(r.files.isEmpty)
    }

    // MARK: - Обрезка посреди символа

    static let charsets: [(contentType: String?, meta: String)] = [
        ("text/html; charset=utf-8", ""), ("text/html", "<meta charset=\"utf-8\">"), ("text/html", ""), (nil, ""),
    ]

    /// Последний символ – 2, 3 и 4 байта, обрезан после каждого его байта, кроме последнего.
    @Test(arguments: ["й", "₽", "🍵"]) func utf8CutInsideCharacter(_ last: String) {
        for (contentType, meta) in Self.charsets {
            let whole = meta + "<p>Привет, чай"
            for cut in 1..<last.utf8.count {
                let r = HTMLTextDecoder.decode(Data((whole + last).utf8).dropLast(cut), contentType: contentType, truncated: true)
                #expect(r.text == whole, "\(last), без \(cut) байт, \(contentType ?? "–") \(meta)")
                #expect(r.charset == "utf-8")
            }
            // Целый символ в конце обрезанного ответа не теряется.
            #expect(HTMLTextDecoder.decode(Data((whole + last).utf8), contentType: contentType, truncated: true).text == whole + last)
        }
        // С BOM.
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data(("<p>Чай" + last).utf8).dropLast(1)
        #expect(HTMLTextDecoder.decode(bom, contentType: nil, truncated: true) == ("<p>Чай", "utf-8"))
    }

    /// UTF-16: обрезка посреди суррогатной пары (10 МБ – чётное число байтов).
    @Test func utf16CutInsideSurrogatePair() {
        let data = Data([0xFF, 0xFE]) + "<p>Чай🍵".data(using: .utf16LittleEndian)!.dropLast(2)
        #expect(HTMLTextDecoder.decode(data, contentType: nil, truncated: true).text == "<p>Чай")
    }

    @Test func truncated1251StaysItself() throws {
        // Последние буквы в windows-1251 – байты 0xD0 и 0xF0: с них же начинаются символы UTF-8.
        for text in ["<title>Привет, мир</title><p>чай Р", "<p>чай р", "<p>пуэр"] {
            let data = try #require(text.data(using: .windowsCP1251))
            for contentType in ["text/html", "text/html; charset=windows-1251"] {
                let r = HTMLTextDecoder.decode(data, contentType: contentType, truncated: true)
                #expect(r.text == text && r.charset == "windows-1251")
            }
        }
        // Целый короткий ответ с одной русской буквой в конце: без обрезки это windows-1251, байт не отбрасывается.
        let short = try #require("tea Р".data(using: .windowsCP1251))
        #expect(HTMLTextDecoder.decode(short, contentType: "text/html") == ("tea Р", "windows-1251"))
    }

    // MARK: - Битые байты в UTF-8 (P-747-18)

    static let brokenLabel = "utf-8 (с ошибками)"
    static let page = "<title>Чай улун</title><p>Купить чай с доставкой</p>"
    /// Половина символа, лишнее продолжение, байт не из UTF-8, буква из другой кодировки.
    static let brokenBytes: [UInt8] = [0xD0, 0x98, 0xFF, 0xE9]

    static func cp1251(_ s: String) -> Data { s.data(using: .windowsCP1251)! }

    /// Один битый байт в начале, внутри title, внутри слова и в конце – кодировка объявлена заголовком, meta, BOM или никак.
    @Test(arguments: brokenBytes) func brokenByteDoesNotChangeEncoding(_ byte: UInt8) {
        for (contentType, meta) in Self.charsets + [(nil, "\u{FEFF}")] {
            for place in ["", "<title>Чай", "<title>Чай улун</title><p>Куп", Self.page] {
                let tail = Self.page.dropFirst(place.count)
                let r = HTMLTextDecoder.decode(Data((meta + place).utf8) + [byte] + Data(tail.utf8), contentType: contentType)
                #expect(r.text == meta.replacing("\u{FEFF}", with: "") + place + "\u{FFFD}" + tail, "\(contentType ?? "–") \(meta), после «\(place)»")
                #expect(r.charset == Self.brokenLabel)
            }
        }
    }

    /// Так режет описание substr в PHP: половина буквы, дальше обычный текст.
    @Test func textCutByBytesInsidePage() {
        let data = Data("<title>Чай улун</title><meta name=\"description\" content=\"Купить ч".utf8).dropLast(1) + Data("…\"><h1>Чай</h1>".utf8)
        #expect(HTMLTextDecoder.decode(data, contentType: "text/html; charset=utf-8").text
            == "<title>Чай улун</title><meta name=\"description\" content=\"Купить \u{FFFD}…\"><h1>Чай</h1>")
    }

    /// Обратный случай: байты в windows-1251, а объявлена UTF-8 – или ничего. Длинная страница, короткая и прописные с кавычками:
    /// «Й»» и «Ё» с пробелом рядом складываются в верный UTF-8 и сбивают с толку сильнее всего.
    @Test(arguments: [page, "<title>Чай</title>", "<p>Да", "ЧАЙ»", "<h1>ООО «ЧАЙ» – ВСЁ О ЧАЕ</h1>"])
    func real1251WithWrongDeclaration(_ text: String) {
        for (contentType, meta) in Self.charsets {
            let r = HTMLTextDecoder.decode(Self.cp1251(meta + text), contentType: contentType)
            #expect(r.text == meta + text && r.charset == "windows-1251", "\(contentType ?? "–") \(meta)")
        }
        // BOM от другого файла в начале страницы.
        #expect(HTMLTextDecoder.decode([0xEF, 0xBB, 0xBF] + Self.cp1251(text), contentType: nil) == (text, "windows-1251"))
    }

    /// Порог «больше половины»: каждый отрывок в 20 знаков из текста с прописными, кавычками, «ё» и № – в windows-1251
    /// и в UTF-8 с битым байтом на каждом месте.
    @Test func thresholdOnShortFragments() {
        let text = Array("Всё о чае: ООО «ЧАЙНЫЙ ДОМ» – ЕЩЁ БОЛЬШЕ СКИДОК! Улун «Те Гуань Инь», № 5, 250 ₽… В наличии; доставка от 1 дня. ПОДЪЁМ В 7:00")
        for start in 0...(text.count - 20) {
            let fragment = String(text[start..<(start + 20)])
            let ansi = Self.cp1251(fragment.replacing("₽", with: "р"))
            #expect(!HTMLTextDecoder.isBrokenUTF8(ansi, declared: true) && !HTMLTextDecoder.isBrokenUTF8(ansi, declared: false), "\(fragment)")
            let bytes = Data(fragment.utf8)
            for i in 0...bytes.count {
                #expect(HTMLTextDecoder.isBrokenUTF8(bytes.prefix(i) + [0xFF] + bytes.dropFirst(i), declared: false), "\(fragment), байт \(i)")
            }
        }
    }

    /// Почти вся страница – ASCII: объявленной UTF-8 верим, как браузер; без объявления одиночный байт – windows-1251, как раньше.
    @Test func lonelyBytesOnASCIIPage() {
        let data = Data("<p>caf".utf8) + [0xE9] + Data(" and caf".utf8) + [0xE9]
        #expect(HTMLTextDecoder.decode(data, contentType: "text/html; charset=utf-8") == ("<p>caf\u{FFFD} and caf\u{FFFD}", Self.brokenLabel))
        #expect(HTMLTextDecoder.decode(data, contentType: "text/html") == ("<p>cafй and cafй", "windows-1251"))
    }

    /// BOM → заголовок → meta. Объявление, которому байты не соответствуют, пропускается.
    @Test func declarationOrder() throws {
        let utf8 = Data(Self.page.utf8), ansi = Self.cp1251(Self.page)
        let header1251 = "text/html; charset=windows-1251", headerUTF8 = "text/html; charset=UTF-8"
        #expect(HTMLTextDecoder.decode([0xEF, 0xBB, 0xBF] + utf8, contentType: header1251) == (Self.page, "utf-8"))
        #expect(HTMLTextDecoder.decode(Data("<meta charset=koi8-r>".utf8) + ansi, contentType: header1251).text.hasSuffix(Self.page))
        // Заголовок – UTF-8, в meta – настоящая кодировка.
        #expect(HTMLTextDecoder.decode(Data("<meta charset=cp1251>".utf8) + ansi, contentType: headerUTF8).text.hasSuffix(Self.page))
        let koi8 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.KOI8_R.rawValue)))
        let koi = HTMLTextDecoder.decode(Data("<meta charset=koi8-r>".utf8) + (try #require(Self.page.data(using: koi8))), contentType: headerUTF8)
        #expect(koi.text.hasSuffix(Self.page) && koi.charset == "koi8-r")
        // Заголовок – UTF-8, байты – UTF-8 с битым байтом: лишний meta с windows-1251 его не перебивает.
        #expect(HTMLTextDecoder.decode(Data("<meta charset=cp1251>".utf8) + utf8 + [0xD0], contentType: headerUTF8).text.hasSuffix(Self.page + "\u{FFFD}"))
    }

    /// 0x98 – единственный незанятый байт windows-1251: и он не должен уводить страницу в другую кодировку.
    @Test(arguments: ["text/html", "text/html; charset=windows-1251", "text/html; charset=utf-8"])
    func unusedByteIn1251(_ contentType: String) {
        let r = HTMLTextDecoder.decode(Self.cp1251("<title>Чай ") + [0x98] + Self.cp1251("улун</title>"), contentType: contentType)
        #expect(r == ("<title>Чай \u{FFFD}улун</title>", "windows-1251"))
    }
}

/// Рядом с остальными обходами на заглушке сети: у неё общее состояние, и её тесты идут по одному.
extension CrawlSessionTests {
    /// Предел размера попал внутрь буквы: в обходе и в «Загрузить исходный код» страница остаётся UTF-8 (P-747-4).
    @Test @MainActor func pageCutInsideCharacterStaysUTF8() async throws {
        Self.site()
        let head = "<title>Чай улун</title><h1>Привет</h1>"
        StubProtocol.routes["/"] = (200, ["Content-Type": "text/html"], head + "чай")
        var cfg = SmallFixesTests.config("http://stub.test/")
        cfg.delayMs = 0
        cfg.maxBodyBytes = head.utf8.count + 3
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        try await session.start(in: dir)
        await session.waitUntilIdle()
        let page = try #require(session.data.pages.first { $0.url == "http://stub.test/" })
        #expect(page.charset == "utf-8")
        #expect(page.html?.titles.first == "Чай улун")
        guard case .loaded(let text, _, let limit?) = await session.loadSource(for: page.id) else {
            Issue.record("исходный код не загрузился")
            return
        }
        #expect(text == head + "ч" && limit == cfg.maxBodyBytes)
    }

    /// Битый байт в странице и в robots.txt: title и правило с кириллицей читаются, исходный код – тоже (P-747-18).
    @Test @MainActor func brokenByteInPageAndRobots() async throws {
        Self.site()
        StubProtocol.binary = [
            "/robots.txt": Data("# Чай ".utf8) + [0xD0] + Data("\nUser-agent: *\nDisallow: /каталог\n".utf8),
            "/": Data("<title>Чай улун</title><p>".utf8) + [0xD0] + Data("</p><a href=\"/каталог\">Каталог</a>".utf8),
        ]
        defer { StubProtocol.binary = [:] }
        var cfg = SmallFixesTests.config("http://stub.test/")
        cfg.delayMs = 0
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        try await session.start(in: dir)
        await session.waitUntilIdle()
        let page = try #require(session.data.pages.first { $0.url == "http://stub.test/" })
        #expect(page.html?.titles.first == "Чай улун")
        #expect(page.charset == SmallFixesTests.brokenLabel)
        #expect(session.data.pages.first { URLNormalizer.display($0.url) == "http://stub.test/каталог" }?.state == .blockedByRobots)
        guard case .loaded(let text, _, nil) = await session.loadSource(for: page.id) else {
            Issue.record("исходный код не загрузился")
            return
        }
        #expect(text.hasPrefix("<title>Чай улун</title><p>\u{FFFD}</p>"))
    }
}
