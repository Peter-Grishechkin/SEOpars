import Foundation
import Testing

/// Ключи и аргументы seopars-bench проверяются одинаково в каждой команде и до замера (P-747-42): раньше `export файл --onyl links`
/// молча выгружал всё.
@Suite struct BenchArgumentsTests {
    @Test(arguments: [
        ("open", ["нет.seocrawl"], "файл"), ("analyze", ["нет.seocrawl"], "файл"), ("read", ["нет.seocrawl"], "файл"),
        ("export", ["нет.seocrawl"], "файл"), ("graph", ["нет.seocrawl"], "файл"), ("compare", ["нет.seocrawl", "нет-2.seocrawl"], "файл «после»"),
        ("during", ["https://example.com/"], "адрес"), ("live", ["https://example.com/"], "адрес"),
    ])
    func everyCommandRejectsBadArguments(_ command: String, _ arguments: [String], _ last: String) throws {
        for (given, expected) in [
            (arguments + ["--onyl", "links"], "Неизвестный ключ: --onyl."),
            (arguments + ["лишний"], "Лишний аргумент: лишний."),
            (arguments.dropLast(), "Не указан \(last)."),
        ] {
            let r = try CLIArgumentsTests().run([command] + given, program: "seopars-bench")
            #expect(r.code == 1 && r.err == expected + "\n", "\(command) \(given): \(r.err)")
            #expect(r.files.isEmpty)
        }
    }
}
