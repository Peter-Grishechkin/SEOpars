import Foundation
import Testing
@testable import SEOparsCore

/// P-703: дробные числа в CSV – с запятой при разделителе «;», с точкой при «,».
@Suite struct CSVDecimalTests {
    /// Строка CSV после заголовка – поля как в файле.
    static func lines(_ write: (URL) throws -> Void) throws -> [String] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-csv-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(url)
        return String(decoding: try Data(contentsOf: url), as: UTF8.self).components(separatedBy: "\r\n")
    }

    /// Текст с точками и числа во всех видах: вес, размер, целые.
    static func row() throws -> PageRow {
        let d = PageRankTests.graphCrawl()
        var r = try #require(PageRow.build(d, CrawlAnalyzer.analyze(d)).first)
        r.url = "https://site.test/v1.2/7.525"
        r.contentType = "text/html; v=1.2"
        r.title = "Версия 1.2"
        r.description = "3.14"
        r.sizeKB = 12.3
        r.weight = 7.5254
        r.weightRank = 1
        r.responseMs = 1500
        return r
    }

    @Test func pages() throws {
        let r = try Self.row()
        func fields(_ d: CSVDelimiter) throws -> [String: String] {
            // Поле «Тип» содержит «;» и в файле с «;» стоит в кавычках: для разбора по разделителю оно заменяется.
            let line = try Self.lines { try CSVWriter.write([r], columns: CSVColumns.pages, delimiter: d, to: $0) }[1]
                .replacingOccurrences(of: "\"text/html; v=1.2\"", with: "text/html v=1.2")
            return Dictionary(uniqueKeysWithValues: zip(CSVColumns.pages.map(\.title), line.components(separatedBy: d.rawValue)))
        }
        let semicolon = try fields(.semicolon), comma = try fields(.comma)
        #expect(semicolon.count == CSVColumns.pages.count && comma.count == CSVColumns.pages.count)
        #expect(semicolon["Вес"] == "7,525" && comma["Вес"] == "7.525")
        #expect(semicolon["Размер, КБ"] == "12,3" && comma["Размер, КБ"] == "12.3")
        for f in [semicolon, comma] {
            #expect(f["Время ответа, мс"] == "1500" && f["Место среди всех страниц"] == "1")
            #expect(f["URL"] == "https://site.test/v1.2/7.525")
        }
        #expect(semicolon["Тип"] == "text/html v=1.2" && comma["Тип"] == "text/html; v=1.2")
        // В окне – по-прежнему с точкой.
        #expect(r.weightText == "7.525")
    }

    @Test(arguments: CSVDelimiter.allCases) func textKeepsDots(_ d: CSVDelimiter) throws {
        let r = try Self.row()
        let line = try Self.lines { try CSVWriter.write([r], columns: CSVColumns.meta, delimiter: d, to: $0) }[1]
        let fields = line.components(separatedBy: d.rawValue)
        #expect(fields[2] == "Версия 1.2" && fields[5] == "3.14")
    }

    @Test func noWeightIsEmpty() throws {
        var r = try Self.row()
        r.weight = -1
        let column = try #require(CSVColumns.pages.first { $0.title == "Вес" })
        #expect(CSVDelimiter.allCases.map { column.value(r, $0) } == ["", ""])
    }

    @Test func weights() throws {
        var d = PageRankTests.graphCrawl()
        d.links[13].anchor = "версия 1.2"   // 2 → /d
        let a = CrawlAnalyzer.analyze(d)
        func line(_ delimiter: CSVDelimiter) throws -> String {
            try Self.lines { try WeightReport.write(list: ["https://site.test/d"], data: d, analysis: a, delimiter: delimiter, to: $0) }[1]
        }
        let url = URLNormalizer.display("https://site.test/d")
        let b = URLNormalizer.display("https://site.test/b"), c = URLNormalizer.display("https://site.test/a")
        let semicolon = try line(.semicolon), comma = try line(.comma)
        #expect(semicolon.hasPrefix("https://site.test/d;\(url);из 7 страниц с весом;200;1,049;3;"))
        #expect(semicolon.contains(";\(b) (0,245) | \(c) (0,212);"))
        #expect(comma.hasPrefix("https://site.test/d,\(url),из 7 страниц с весом,200,1.049,3,"))
        #expect(comma.contains(",\(b) (0.245) | \(c) (0.212),"))
        #expect(semicolon.contains("«версия 1.2»") && comma.contains("«версия 1.2»"))
    }
}
