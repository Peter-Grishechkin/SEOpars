import Foundation
import Testing

/// seopars-cli запускается как есть, в пустой временной папке: справка и ошибки в аргументах
/// не должны создавать файл обхода и ходить в сеть (P-8). Бинарник собирает `swift test`.
@Suite struct CLIArgumentsTests {
    static let binary = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/debug/seopars-cli")

    struct Result { var code: Int32; var out: String; var err: String; var files: [String] }

    func run(_ arguments: [String]) throws -> Result {
        try #require(FileManager.default.isExecutableFile(atPath: Self.binary.path), "Нет \(Self.binary.path)")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = Process()
        p.executableURL = Self.binary
        p.arguments = arguments
        p.currentDirectoryURL = dir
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
    ])
    func badArgumentsFailWithoutFiles(_ arguments: [String], expected: String) throws {
        let r = try run(arguments)
        #expect(r.code == 1)
        #expect(r.err.contains(expected), "\(r.err)")
        #expect(r.out.isEmpty)
        #expect(r.files.isEmpty)
    }
}
