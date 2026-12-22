import Foundation
import Testing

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
        (["crawl", "https://example.com/", "--exclude", "/ok/", "--exclude", "(amp"], "Ошибка в регулярном выражении --exclude: (amp"),
        (["crawl", "https://example.com/", "--content-exclude", "nav, div > a"], "Неверное значение --content-exclude: div > a"),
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
}
