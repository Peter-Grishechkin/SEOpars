import Foundation
import Testing
@testable import SEOparsCore

/// Выгрузки из файла обхода (P-433) против прежнего кода, который собирал строки в памяти: файлы совпадают побайтно.
@Suite struct ExportTests {
    typealias Pair = CrawlReaderTests.Pair

    /// Что пишет `new`, то же пишет `old`.
    static func same(_ label: String, in dir: URL, _ new: (URL) throws -> Void, _ old: (URL) throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let a = dir.appendingPathComponent("new.csv"), b = dir.appendingPathComponent("old.csv")
        try new(a)
        try old(b)
        let (x, y) = (try Data(contentsOf: a), try Data(contentsOf: b))
        guard x != y else { return }
        let lines = zip(String(decoding: x, as: UTF8.self).components(separatedBy: "\r\n"), String(decoding: y, as: UTF8.self).components(separatedBy: "\r\n"))
        Issue.record("\(label): \(lines.first { $0 != $1 }.map { "«\($0)», было «\($1)»" } ?? "разная длина: \(x.count) и \(y.count)")", sourceLocation: sourceLocation)
    }

    /// Как писал CLI до P-433; у приложения отличались только issues.csv (без последних двух колонок), разделитель и шкала веса.
    static func writeOld(_ table: CrawlExport.Table, _ p: Pair, _ d: CSVDelimiter, _ scale: WeightScale, to url: URL) throws {
        let rows = PageRow.build(p.data, p.analysis), t = p.data.config.thresholds
        switch table {
        case .pages: try CSVWriter.write(rows, columns: CSVColumns.pages(scale: scale, graphPages: p.analysis.pageRank?.graph.nodeCount ?? 0, fields: p.data.config.customFields), delimiter: d, to: url)
        case .meta: try CSVWriter.write(rows, columns: CSVColumns.meta, delimiter: d, to: url)
        case .headings: try CSVWriter.write(rows, columns: CSVColumns.headings, delimiter: d, to: url)
        case .headingOutline: try CSVColumns.writeHeadingOutline(p.data, delimiter: d, to: url)
        case .links: try CSVWriter.write(p.links, columns: CSVColumns.links, delimiter: d, to: url)
        case .redirects: try CSVWriter.write(RedirectRow.build(p.data, p.analysis), columns: CSVColumns.redirects, delimiter: d, to: url)
        case .chains: try CSVWriter.write(ChainRow.build(p.data, p.analysis), columns: CSVColumns.chains, delimiter: d, to: url)
        case .issues:
            let details = IssueDetails(p.data, p.analysis)
            let lines = IssueID.allCases.flatMap { id in
                (p.analysis.issues[id] ?? []).map {
                    CSVColumns.IssueLine(issue: id.title(t), severity: id.severity.title, url: URLNormalizer.display(p.data.url($0)), fix: id.howToFix(t),
                                         details: details.text(id, page: $0) ?? "")
                }
            }
            try CSVWriter.write(lines, columns: CSVColumns.issues, delimiter: d, to: url)
        }
    }

    @Test func tablesMatchOldCode() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            try CrawlReaderTests.each(300..<340) { p, seed in
                let (d, scale): (CSVDelimiter, WeightScale) = seed % 2 == 0 ? (.semicolon, .average) : (.comma, .sum)
                let export = CrawlExport(p.reader, delimiter: d, scale: scale)
                for table in CrawlExport.Table.allCases {
                    try Self.same("\(table), seed \(seed)", in: dir, { try export.write(table, to: $0) }, { try Self.writeOld(table, p, d, scale, to: $0) })
                }
            }
            #expect(CSVColumns.issues.map(\.title) == ["Проблема", "Важность", "URL", "Как исправить", "Подробности"])
            #expect(CrawlExport.Table.allCases.map(\.fileName).sorted()
                == ["chains.csv", "headings-outline.csv", "headings.csv", "issues.csv", "links.csv", "meta.csv", "pages.csv", "redirects.csv"])
        }
    }

    /// Файл 0.10–0.13: колонок, появившихся позже, нет, а таблицы результатов другие. Он открыт только для чтения, как в `report`.
    @Test func fileWithoutAddedColumns() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            for seed in 370..<380 {
                let file = try StoreAnalyzerTests.save(CrawlReaderTests.crawl(seed), in: dir)
                try {
                    let db = try SQLiteDB(path: file.path, readOnly: false)
                    for (name, _) in SchemaV2.addedColumns { try db.exec("ALTER TABLE pages DROP COLUMN \(name)") }
                    try db.exec("DROP TABLE metrics; DROP TABLE redirects; CREATE TABLE metrics(id INTEGER PRIMARY KEY, depth INTEGER)")
                    try db.checkpoint()
                }()
                let p = try Pair(file: file, preliminary: true), export = CrawlExport(p.reader)
                for table in CrawlExport.Table.allCases {
                    try Self.same("\(table), seed \(seed)", in: dir, { try export.write(table, to: $0) }, { try Self.writeOld(table, p, .semicolon, .average, to: $0) })
                }
                for (issue, pages) in p.analysis.issues {
                    let rows = try p.reader.rows(pages)
                    #expect(try p.reader.values(of: issue, rows) == rows.map { CrawlReaderTests.detailValue(issue, $0, p) }, "\(issue), seed \(seed)")
                }
                #expect(try p.reader.overview().countsWholeText == Self.countsWholeText(p.data))
            }
        }
    }

    /// Выгрузка показанной таблицы (⌘E): с её фильтром, поиском и порядком.
    @Test func shownTablesMatchOldCode() throws {
        var withTypes = 0
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            try CrawlReaderTests.each(340..<365) { p, seed in
                let export = CrawlExport(p.reader), rows = PageRow.build(p.data, p.analysis), t = p.data.config.thresholds
                let sort = [ColumnSort(PageColumn.title, descending: true), ColumnSort(.url)]
                let ids = try p.reader.order(filter: .indexable, search: "ч", sort: sort)
                try Self.same("страницы, seed \(seed)", in: dir, { try export.writePages(CSVColumns.meta, ids: ids, to: $0) },
                              { try CSVWriter.write(CrawlReaderTests.displayed(rows, .indexable, "ч", sort, t), columns: CSVColumns.meta, to: $0) })

                // Фильтр «Есть микроразметка» с выбранным типом.
                for (type, _) in try p.reader.schemaTypes().prefix(2) {
                    withTypes += 1
                    try Self.same("\(type), seed \(seed)", in: dir, { try export.writePages(export.pageColumns, ids: p.reader.order(filter: .withSchema, schemaType: type, sort: sort), to: $0) }, {
                        let shown = CrawlReaderTests.displayed(rows, .withSchema, "", sort, t).filter { p.data.page($0.id)?.html?.schemaTypes?.contains(type) == true }
                        try CSVWriter.write(shown, columns: CSVColumns.pages(scale: .average, graphPages: p.analysis.pageRank?.graph.nodeCount ?? 0, fields: p.data.config.customFields), to: $0)
                    })
                }

                for query in [LinkQuery(filter: .internalLinks), LinkQuery(search: "чай"), LinkQuery(.incoming(0)), LinkQuery(.outgoing(0), filter: .external), LinkQuery(filter: .content, search: "e.com", sort: [.init(.anchor, descending: true), .init(.target)])] {
                    try Self.same("\(query), seed \(seed)", in: dir, { try export.writeLinks(query, to: $0) },
                                  { try CSVWriter.write(CrawlReaderTests.filtered(p.links, query), columns: CSVColumns.links, to: $0) })
                }

                let redirects = Array(try p.reader.redirectOrder([.init(.url, descending: true)])), chains = Array(try p.reader.chainOrder([.init(.path)]))
                let byId = Dictionary(uniqueKeysWithValues: RedirectRow.build(p.data, p.analysis).map { ($0.id, $0) }), chainById = Dictionary(uniqueKeysWithValues: ChainRow.build(p.data, p.analysis).map { ($0.id, $0) })
                try Self.same("редиректы, seed \(seed)", in: dir, { try export.writeRedirects(ids: redirects, to: $0) }, { try CSVWriter.write(redirects.map { byId[$0]! }, columns: CSVColumns.redirects, to: $0) })
                try Self.same("цепочки, seed \(seed)", in: dir, { try export.writeChains(ids: chains, to: $0) }, { try CSVWriter.write(chains.map { chainById[$0]! }, columns: CSVColumns.chains, to: $0) })

                // `IssueDetail.export` из OtherViews.swift.
                for (issue, pages) in p.analysis.issues {
                    let fix = issue.howToFix(t)
                    let columns: [CSVColumn<PageRow>] = [
                        .init("URL") { $0.url }, .init("Код") { $0.statusText }, .init(issue.valueTitle) { CrawlReaderTests.detailValue(issue, $0, p) },
                        .init("Уникальные входящие") { String($0.uniqueInlinks) }, .init("Глубина") { $0.depthText }, .init("Как исправить") { _ in fix },
                    ]
                    try Self.same("\(issue), seed \(seed)", in: dir, { try export.writeIssue(issue, ids: pages, to: $0) },
                                  { try CSVWriter.write(rows.filter { pages.contains($0.id) }, columns: columns, to: $0) })
                }
            }
        }
        #expect(withTypes > 10)
    }

    @Test func weightsMatchOldCode() throws {
        var withDonors = 0
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            try CrawlReaderTests.each(400..<460) { p, seed in
                // Все адреса обхода, без схемы, с заглавным хостом, повтор и чужой.
                let list = p.data.urls + p.data.urls.prefix(5).map { String($0.drop { $0 != ":" }.dropFirst(3)) } + ["HTTPS://E.COM/p1", p.data.urls[0], "https://nope.test/", "чепуха"]
                let old = WeightReport.build(list, data: p.data, analysis: p.analysis)
                withDonors += old.count { !$0.topDonors.isEmpty }
                let export = CrawlExport(p.reader)
                try Self.same("seed \(seed)", in: dir, { url in
                    let r = try export.writeWeights(list, to: url)
                    #expect(r.rows == list.count && r.notFound == old.count { $0.url.isEmpty })
                }, { try WeightReport.write(list: list, data: p.data, analysis: p.analysis, to: $0) })
            }
        }
        #expect(withDonors > 100)
    }

    /// Пока выгрузка ждала, файл проанализировали с другими порогами: ошибка, а не строки из двух анализов.
    @Test func changedResultsAreNotMixed() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let p = try Pair(CrawlReaderTests.crawl(1), in: dir), out = dir.appendingPathComponent("a.csv")
            var t = p.data.config.thresholds
            t.titleMax = 1
            _ = try StoreAnalyzer.analyze(p.file, thresholds: t)
            #expect(throws: StoreError.self) { try CrawlExport(p.reader).write(.pages, to: out) }
            #expect(throws: StoreError.self) { try CrawlExport(p.reader).writeLinks(to: out) }
            #expect(!FileManager.default.fileExists(atPath: out.path))
        }
    }

    // MARK: CLI

    /// Содержимое файлов папки. Без `-shm`: там не данные обхода, а блокировки SQLite, их ставит и читатель.
    static func files(_ dir: URL) throws -> [String: Data] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { !$0.path.hasSuffix("-shm") }
            .reduce(into: [:]) { $0[$1.lastPathComponent] = try Data(contentsOf: $1) }
    }

    /// `report` пишет те же CSV и не меняет чужой файл обхода, даже если результатов анализа в нём нет.
    @Test func cliReportKeepsCrawlFile() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let crawl = dir.appendingPathComponent("crawl", isDirectory: true), out = dir.appendingPathComponent("csv", isDirectory: true)
            try FileManager.default.createDirectory(at: crawl, withIntermediateDirectories: true)
            let file = try StoreAnalyzerTests.save(CrawlReaderTests.crawl(7), in: crawl)
            let before = try Self.files(crawl)
            let r = try CLIArgumentsTests().run(["report", file.path, "--csv", out.path])
            #expect(r.code == 0, "\(r.err)")
            #expect(try Self.files(crawl) == before)
            #expect(try CrawlResults.saved(in: file) == nil)

            let data = CrawlData(stored: try CrawlStore.open(at: file, readOnly: true).load()), analysis = CrawlAnalyzer.analyze(data)
            #expect(r.out.contains("Страниц: \(data.pages.count), индексируются: \(analysis.metrics.values.count { $0.indexability.isIndexable }), ссылок: \(data.links.count), "
                + "URL в sitemap: \(data.sitemapIds.count), в очереди: 0"), "\(r.out)")
            for (issue, pages) in analysis.issues { #expect(r.out.contains(String(format: " %4d  %@", pages.count, issue.title(data.config.thresholds)))) }
            #expect(try Self.files(out).keys.sorted() == CrawlExport.Table.allCases.map(\.fileName).sorted())
        }
    }

    /// По первой странице с HTML, как это делало окно.
    static func countsWholeText(_ d: CrawlData) -> Bool? {
        d.pages.first { $0.html != nil }?.html.map { $0.totalWords == nil || d.config.contentExclusion.summary.isEmpty }
    }

    /// Обход 0.9.0 и старше: понятное сообщение, ненулевой код, файл как был.
    @Test(arguments: ["report", "resume"]) func cliRefusesOldCrawl(_ command: String) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            try V1File.write(CrawlConfig(), to: dir.appendingPathComponent("old.seocrawl"))
            let before = try Self.files(dir)
            let r = try CLIArgumentsTests().run([command, dir.appendingPathComponent("old.seocrawl").path])
            #expect(r.code == 1 && r.err.contains("Обход сделан в SEOpars 0.9.0 или старше, эта версия такие файлы не открывает"), "\(r.err)")
            #expect(try Self.files(dir) == before)
        }
    }

    /// Копия без -wal – не «старый обход»: прежнее сообщение (P-7).
    @Test func cliExplainsFileWithoutData() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let file = dir.appendingPathComponent("empty.seocrawl")
            try Data().write(to: file)
            for command in ["report", "resume"] {
                let r = try CLIArgumentsTests().run([command, file.path])
                #expect(r.code == 1 && r.err.contains("В файле нет данных обхода") && !r.err.contains("0.9.0"), "\(r.err)")
            }
        }
    }
}
