import Foundation
import Testing
@testable import SEOparsCore

/// seopars-cli запускается как есть, в пустой временной папке: справка и ошибки в аргументах
/// не должны создавать файл обхода и ходить в сеть (P-8). Бинарник собирает `swift test`.
@Suite struct CLIArgumentsTests {
    static let products = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/debug")

    struct Result { var code: Int32; var out: String; var err: String; var files: [String] }

    /// `list` – содержимое файла list.txt в папке запуска.
    func run(_ arguments: [String], list: String? = nil, program: String = "seopars-cli", environment: [String: String] = [:]) throws -> Result {
        let binary = Self.products.appendingPathComponent(program)
        try #require(FileManager.default.isExecutableFile(atPath: binary.path), "Нет \(binary.path)")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try list?.write(to: dir.appendingPathComponent("list.txt"), atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = binary
        p.arguments = arguments
        p.currentDirectoryURL = dir
        p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Result(code: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self),
                      files: try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    @Test(arguments: [["--help"], ["help"], ["-h"], ["crawl", "--help"], ["crawl", "https://example.com/", "-h"],
                      ["resume", "--help"], ["report", "x.seocrawl", "--help"]])
    func helpPrintsUsageWithoutFiles(_ arguments: [String]) throws {
        let r = try run(arguments)
        #expect(r.code == 0)
        #expect(r.out.contains("Использование:") && r.out.contains("--exclude REGEX"))
        #expect(r.files.isEmpty)
    }

    @Test(arguments: [
        ([], "Использование:"),
        (["--version"], "Неизвестная команда: --version"),
        (["crawl", "-example.com"], "Неизвестный ключ: -example.com"),
        (["crawl", "https://example.com/", "--foo"], "Неизвестный ключ: --foo"),
        (["crawl", "https://example.com/", "--depth"], "У ключа --depth нет значения"),
        (["crawl", "https://example.com/", "--depth", "--threads", "4"], "У ключа --depth нет значения"),
        (["crawl", "https://example.com/", "https://example.org/"], "Лишний аргумент: https://example.org/"),
        (["crawl", "--depth", "10"], "Не указан адрес"),
        // Лимита страниц нет с P-2.
        (["crawl", "https://example.com/", "--max", "10"], "Неизвестный ключ: --max"),
        // «-amp» – значение --exclude, а не ключ: ошибка про следующий --foo.
        (["crawl", "https://example.com/", "--exclude", "-amp", "--foo"], "Неизвестный ключ: --foo"),
        (["resume", "-x"], "Неизвестный ключ: -x"),
        (["report", "--csv", "out", "--bar", "x.seocrawl"], "Неизвестный ключ: --bar"),
        // Раньше файлом считался первый аргумент, и сюда попадал «--csv».
        (["report", "--csv", "out", "nope.seocrawl"], "nope.seocrawl"),
        (["report", "nope.seocrawl", "--brief-for", "content"], "только вместе с --brief"),
        (["report", "nope.seocrawl", "--brief-notices"], "только вместе с --brief"),
        (["report", "nope.seocrawl", "--brief", "тз.md", "--brief-for", "seo"], "Неверное значение --brief-for: seo. Допустимые: all, developer, content."),
        (["report", "nope.seocrawl", "--sitemap"], "У ключа --sitemap нет значения"),
        (["compare", "a.seocrawl"], "Нужны два файла: обход «до» и обход «после»."),
        (["compare", "a.seocrawl", "b.seocrawl", "c.seocrawl"], "Лишний аргумент: c.seocrawl"),
        (["compare", "a.seocrawl", "b.seocrawl", "--rewrite", "^http://"], "Неверное значение --rewrite: ^http://"),
        (["compare", "a.seocrawl", "b.seocrawl", "--percent", "-1"], "Неверное значение --percent: -1"),
        (["compare", "--csv", "out", "a.seocrawl", "b.seocrawl"], "Файл не найден"),
        // Неверное значение раньше молча пропускалось, и обход шёл с настройками по умолчанию (P-220).
        (["crawl", "https://example.com/", "--depth", "abc"], "Неверное значение --depth: abc. Нужно целое число не меньше 0."),
        (["crawl", "https://example.com/", "--depth", "-1"], "Неверное значение --depth: -1"),
        (["crawl", "https://example.com/", "--threads", "0"], "Неверное значение --threads: 0. Нужно целое число не меньше 1."),
        (["crawl", "https://example.com/", "--threads", "abc"], "Неверное значение --threads: abc"),
        (["crawl", "https://example.com/", "--delay", "-5"], "Неверное значение --delay: -5. Нужно целое число не меньше 0."),
        (["crawl", "https://example.com/", "--delay", "abc"], "Неверное значение --delay: abc"),
        (["crawl", "https://example.com/", "--ua", "foo"], "Неверное значение --ua: foo. Допустимые: seopars, googlebot, yandexbot."),
        (["crawl", "https://example.com/", "--ua", "custom"], "Неверное значение --ua: custom"),
        (["crawl", "https://example.com/", "--scope", "foo"], "Неверное значение --scope: foo. Допустимые: host, subdomains, subfolder."),
        (["crawl", "https://example.com/", "--robots", "obey"], "Неверное значение --robots: obey. Допустимые: respect, ignore, warn."),
        (["crawl", "https://example.com/", "--robots", "warn", "--no-robots"], "Нужен один ключ: --robots или --no-robots."),
        (["crawl", "https://example.com/", "--robots", "warn", "--foo"], "Неизвестный ключ: --foo"),
        (["crawl", "https://example.com/", "--no-robots", "--foo"], "Неизвестный ключ: --foo"),
        (["crawl", "https://example.com/", "--exclude", "/ok/", "--exclude", "(amp"], "Ошибка в регулярном выражении фильтра URL: (amp"),
        (["crawl", "https://example.com/", "--exclude", ""], "Неверное значение --exclude: выражение пустое"),
        (["crawl", "https://example.com/", "--content-exclude", "nav, div > a"], "Область контента: нужно имя тега, .класс или #id, а не селектор: div > a"),
        (["crawl", "https://example.com/", "--content-exclude", "", "--foo"], "Неизвестный ключ: --foo"),
        (["crawl", "https://example.com/", "--field", ".price"], "Неверное значение --field: .price. Нужно 'имя=>селектор'"),
        (["crawl", "https://example.com/", "--field", "Цена=>.a", "--field", "цена=>.b"], "Поле «цена» задано дважды"),
        (["crawl", "https://example.com/", "--field", "Цена=>/(a/"], "Поле «Цена»: ошибка в регулярном выражении: (a"),
        (["crawl", "--list", "нет.txt"], "Не читается список адресов: нет.txt"),
        // Файла обхода нет, а ошибка – про ключ: значит, ключи проверены до его открытия.
        (["resume", "nope.seocrawl", "--delay", "abc"], "Неверное значение --delay: abc"),
        (["resume", "nope.seocrawl", "--delay", "-5"], "Неверное значение --delay: -5"),
        (["resume", "nope.seocrawl", "--threads", "0"], "Неверное значение --threads: 0"),
        // Верные значения, в том числе крайние, проходят: ошибка только про --foo.
        (["crawl", "https://example.com/", "--threads", "1", "--delay", "0", "--depth", "0", "--ua", "yandexbot", "--scope", "subfolder", "--foo"],
         "Неизвестный ключ: --foo"),
    ])
    func badArgumentsFailWithoutFiles(_ arguments: [String], expected: String) throws {
        let r = try run(arguments)
        #expect(r.code == 1)
        #expect(r.err.contains(expected), "\(r.err)")
        #expect(r.out.isEmpty)
        #expect(r.files.isEmpty)
    }

    @Test(arguments: ["", "\n  \n", "# только комментарий\n"])
    func emptyListFailsWithoutCrawlFile(_ list: String) throws {
        let r = try run(["crawl", "--list", "list.txt"], list: list)
        #expect(r.code == 1)
        #expect(r.err.contains("В файле list.txt нет адресов."), "\(r.err)")
        #expect(r.out.isEmpty)
        #expect(r.files == ["list.txt"])
    }

    // MARK: Успешный путь (P-747-46)

    /// Обход на паузе: главная обойдена, `/a` в очереди. Заголовок в настройках уже есть, если он задан.
    static func pausedCrawl(_ start: String, header: String? = nil, in dir: URL) throws -> URL {
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.delayMs, cfg.concurrency, cfg.customHeaders) = (start, 300, 1, header.map { [CustomHeader(name: $0)] } ?? [])
        let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: cfg)
        var home = PageRecord(id: 0, url: start, state: .fetched)
        home.statusCode = 200
        try store.write(StoreWrite(newURLs: [URLEntry(id: 0, url: start), URLEntry(id: 1, url: start + "a")], pages: [home],
                                   queueAdd: [QueueItem(id: 1, depth: 1, priority: 0, seq: 1)],
                                   meta: ["startId": Data("0".utf8), "state": Data(CrawlState.paused.rawValue.utf8)]))
        return store.fileURL
    }

    /// `resume` меняет в чужом файле только то, что задано ключами, каждый ключ – сам по себе, и доходит до конца очереди.
    @Test(arguments: [
        ([], 300, 1, [], ""),
        (["--delay", "0"], 0, 1, [], ""),
        (["--threads", "2"], 300, 2, [], ""),
        (["--header", "X-Token: 1"], 300, 1, ["X-Token"], ""),
        (["--user", "demo"], 300, 1, [], "demo"),
    ] as [([String], Int, Int, [String], String)])
    func resumeSavesGivenSettings(_ keys: [String], delay: Int, threads: Int, headers: [String], login: String) async throws {
        let server = try await MiniServer(["/a": .init("<title>А</title>")])
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try Self.pausedCrawl(server.url("/"), in: dir)
        var expected = try CrawlStore.open(at: file, readOnly: true).config()
        let r = try run(["resume", file.path] + keys, environment: ["SEOPARS_PASSWORD": "secret"])
        #expect(r.code == 0 && r.err.isEmpty, "\(r.err)")
        #expect(r.out.contains("Продолжаю: 1 страниц уже обойдено, в очереди 1") && r.out.contains("Страниц: 2, "), "\(r.out)")
        let store = try CrawlStore.open(at: file, readOnly: true), saved = try store.config()
        // У нового заголовка свой id, поэтому сравнивается имя.
        (expected.delayMs, expected.concurrency, expected.login, expected.customHeaders) = (delay, threads, login, saved.customHeaders)
        #expect(saved == expected && saved.customHeaders.map(\.name) == headers)
        #expect(try store.pages().map { CrawlScope.path(of: $0.url) } == ["/", "/a"] && store.queueCount() == 0 && store.state() == .finished)
        // Уже обойдённая страница второй раз не запрашивается.
        #expect(server.paths.filter { $0 != "/robots.txt" } == ["/a"])
    }

    /// Заголовок из файла обхода с новым значением: второй раз в настройки он не попадает, хотя буквы другие, а на сайт уходит.
    @Test func resumeDoesNotDuplicateHeader() async throws {
        let server = try await MiniServer(["/a": .init("<title>А</title>")])
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try Self.pausedCrawl(server.url("/"), header: "X-Token", in: dir)
        let r = try run(["resume", file.path, "--delay", "0", "--threads", "2", "--header", "x-token: 1"])
        #expect(r.code == 0, "\(r.err)")
        let cfg = try CrawlStore.open(at: file, readOnly: true).config()
        #expect(cfg.customHeaders.map(\.name) == ["X-Token"] && cfg.delayMs == 0 && cfg.concurrency == 2)
        #expect(server.paths.contains("/a") && server.requests.allSatisfy { $0.headers["x-token"] == "1" })
    }

    /// Итог сравнения и оба CSV; сами обходы не меняются.
    @Test func compareWritesCSV() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let files = [try StoreAnalyzerTests.save(CompareTests.before, in: dir), try StoreAnalyzerTests.save(CompareTests.after, in: dir)]
            let before = try files.map { try Data(contentsOf: $0) }, out = dir.appendingPathComponent("out")
            let r = try run(["compare", files[0].path, files[1].path, "--csv", out.path])
            #expect(r.code == 0 && r.err.isEmpty, "\(r.err)")
            #expect(r.out.contains("Страницы: новых 1, пропало 1, изменилось "), "\(r.out)")
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: out.path)) == [CrawlComparison.pagesFile, CrawlComparison.issuesFile])
            let pages = try String(contentsOf: out.appendingPathComponent(CrawlComparison.pagesFile), encoding: .utf8)
            let changed = pages.components(separatedBy: .newlines).dropFirst().filter { !$0.isEmpty }.map { CrawlScope.path(of: String($0.prefix { $0 != ";" })) }
            #expect(changed.sorted() == ["/fresh", "/gone", "/h1", "/moved", "/title"])
            #expect(try files.map { try Data(contentsOf: $0) } == before)
        }
    }

    /// Список для отчёта по весам – в windows-1251 и с комментарием (P-747-37).
    @Test func weightsForList() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let file = try StoreAnalyzerTests.save(CompareTests.before, in: dir), list = dir.appendingPathComponent("list.txt")
            try #require("# мои страницы\r\nhttps://e.com/p1\r\nhttps://e.com/нет\r\n".data(using: .windowsCP1251)).write(to: list)
            let r = try run(["report", file.path, "--weights", list.path])
            #expect(r.code == 0 && r.err.isEmpty && r.files == ["weights.csv"], "\(r.err)")
            #expect(r.out.contains("Отчёт по весам: 2 адресов, не найдено в обходе: 1"), "\(r.out)")
        }
    }

    /// Вместо текста – таблица Excel: названа причина, та же, что в окне.
    @Test(arguments: [["crawl", "--list"], ["report", "нет.seocrawl", "--weights"]]) func unreadableListNamesReason(_ arguments: [String]) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let list = dir.appendingPathComponent("list.xlsx")
            try Data([0x50, 0x4B, 3, 4, 0x14, 0, 6, 0]).write(to: list)
            let r = try run(arguments + [list.path])
            #expect(r.code == 1 && r.out.isEmpty && r.files.isEmpty)
            #expect(r.err.hasPrefix("Не читается список адресов: \(list.path). Это не текстовый файл: list.xlsx."), "\(r.err)")
        }
    }

    /// Ошибка системы – словами и с именем файла, а не «Error Domain=NSCocoaErrorDomain … UserInfo=…»; проверки в отчёте – в том же порядке, что в окне и ТЗ (P-747-49).
    @Test func reportOrderAndSystemError() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let file = try StoreAnalyzerTests.save(CrawlReaderTests.crawl(2), in: dir), summary = try StoreAnalyzer.analyze(file).summary
            let r = try run(["report", file.path, "--csv", file.path + "/папка"])
            #expect(r.code == 1 && r.err.hasPrefix("Ошибка: ") && r.err.contains(file.lastPathComponent) && !r.err.contains("Domain") && !r.err.contains("UserInfo"), "\(r.err)")
            let shown = r.out.components(separatedBy: "Проблемы:\n").last?.split(separator: "\n") ?? []
            #expect(shown.count == summary.found.count && zip(shown, summary.found).allSatisfy { $0.hasSuffix("  " + $1.title(summary.thresholds)) }, "\(r.out)")
        }
    }
}
