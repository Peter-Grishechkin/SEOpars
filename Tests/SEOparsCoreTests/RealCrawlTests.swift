import Foundation
import Testing
@testable import SEOparsCore

/// Сверка рабочего движка с образцом (MemoryAnalyzer.swift) на настоящем обходе: на живых сайтах бывает то, чего нет ни в фикстуре, ни в случайных
/// обходах. До P-747-41 это делал `seopars-bench analyze --compare`. Запуск:
///
///     SEOPARS_REAL_CRAWL=/путь/обход.seocrawl ./scripts/test.sh --filter RealCrawlTests
///
/// Образец держит весь обход в памяти: сайт с миллионами ссылок займёт гигабайты. В тексте ошибок бывают адреса сайта – в репозиторий их не копировать.
@Suite struct RealCrawlTests {
    static let path = ProcessInfo.processInfo.environment["SEOPARS_REAL_CRAWL"]

    @Test(.enabled(if: path != nil, "Нужен файл обхода: SEOPARS_REAL_CRAWL=/путь/обход.seocrawl")) func enginesAgree() throws {
        let source = URL(fileURLWithPath: try #require(Self.path))
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            // Работаем с копией: анализ пишет результаты в файл. Без -wal копия открытого обхода была бы неполной, -shm SQLite создаст сам.
            let copy = dir.appendingPathComponent("copy.seocrawl")
            try FileManager.default.copyItem(at: source, to: copy)
            let wal = source.path + "-wal"
            if FileManager.default.fileExists(atPath: wal) { try FileManager.default.copyItem(atPath: wal, toPath: copy.path + "-wal") }

            let results = try StoreAnalyzer.analyze(copy, fresh: true)
            let data = CrawlData(stored: try CrawlStore.open(at: copy, readOnly: true).load())
            #expect(results.summary.pages == data.pages.count && !data.pages.isEmpty)
            let off = try results.differences(from: CrawlAnalyzer.analyze(data), data)
            #expect(off.isEmpty, "отличий \(off.count): \(off.prefix(20).joined(separator: "\n"))")
            print("Сверка: страниц \(data.pages.count), ссылок \(data.links.count), проблем \(IssueID.allCases.reduce(0) { $0 + results.summary.count($1) })")
        }
    }
}
