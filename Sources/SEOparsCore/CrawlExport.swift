import Foundation

/// Выгрузки CSV из файла обхода (P-433) – одни для приложения и `seopars-cli`. Строки читаются курсором и сразу пишутся, обход в память не
/// загружается. Каждая выгрузка – своим соединением и одним снимком файла: обходчик или новый анализ посреди неё ничего не изменят.
public struct CrawlExport: Sendable {
    public enum Table: String, CaseIterable, Sendable {
        case pages, meta, headings, headingOutline = "headings-outline", links, redirects, chains, issues
        public var fileName: String { rawValue + ".csv" }
    }

    public let reader: CrawlReader
    private let delimiter: CSVDelimiter
    private let scale: WeightScale

    public init(_ reader: CrawlReader, delimiter: CSVDelimiter = .semicolon, scale: WeightScale = .average) {
        (self.reader, self.delimiter, self.scale) = (reader, delimiter, scale)
    }

    /// Все таблицы в папку.
    public func writeAll(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for t in Table.allCases { try write(t, to: directory.appendingPathComponent(t.fileName)) }
    }

    /// Таблица целиком, строки – по порядку id, ссылки – по порядку записи.
    public func write(_ table: Table, to url: URL) throws {
        switch table {
        case .pages: try writePages(pageColumns, to: url)
        case .meta: try writePages(CSVColumns.meta, to: url)
        case .headings: try writePages(CSVColumns.headings, to: url)
        case .headingOutline: try writeOutline(to: url)
        case .links: try writeLinks(to: url)
        case .redirects: try writeRedirects(to: url)
        case .chains: try writeChains(to: url)
        case .issues: try writeIssues(to: url)
        }
    }

    /// Одним снимком: результаты в файле должны быть те же, что у читателя.
    func snapshot(_ body: (CrawlConnection) throws -> Void) throws {
        let c = try reader.separate()
        try c.results.db.exec("BEGIN")
        defer { try? c.results.db.exec("COMMIT") }
        try c.results.checkIsCurrent()
        try body(c)
    }

    // MARK: Страницы

    /// Колонки pages.csv: вес – в выбранной шкале.
    public var pageColumns: [CSVColumn<PageRow>] { CSVColumns.pages(scale: scale, graphPages: reader.summary.graph?.pages ?? 0, fields: reader.config.customFields) }

    /// Таблица страниц. `ids` – показанный порядок (`CrawlReader.order`), nil – все страницы.
    public func writePages(_ columns: [CSVColumn<PageRow>], ids: [Int32]? = nil, to url: URL) throws {
        try snapshot { c in
            try CSVWriter.write(columns: columns, delimiter: delimiter, to: url) { write in
                if let ids {
                    for id in ids { if let r = try c.pageRow(id) { try write(r) } }
                } else {
                    try c.pages(PageFields.rowSources, 0, .max) { try write(try $0.pageRow()) }
                }
            }
        }
    }

    private func writeOutline(to url: URL) throws {
        try snapshot { c in
            try CSVWriter.write(columns: CSVColumns.headingOutline, delimiter: delimiter, to: url) { write in
                try c.pages(["url", "status", "word_count", "headings"], 0, .max) { p in
                    guard p.hasHTML, let json = p.r.data("headings") else { return }
                    for row in CSVColumns.OutlineRow.rows(try p.decoder.decode([Heading].self, from: json), url: p.url) { try write(row) }
                }
            }
        }
    }

    public func writeRedirects(ids: [Int32]? = nil, to url: URL) throws {
        try snapshot { c in
            try CSVWriter.write(columns: CSVColumns.redirects, delimiter: delimiter, to: url) { write in
                func row(_ r: NamedRow) throws { try write(CrawlConnection.redirectRow(r)) }
                if let ids { for id in ids { try c.each(CrawlConnection.redirects(one: true), [id], row) } } else { try c.each(CrawlConnection.redirects(one: false), [], row) }
            }
        }
    }

    public func writeChains(ids: [Int32]? = nil, to url: URL) throws {
        try snapshot { c in
            try CSVWriter.write(columns: CSVColumns.chains, delimiter: delimiter, to: url) { write in
                func row(_ id: Int32) throws { if let r = try c.chainRow(id) { try write(r) } }
                if let ids { try ids.forEach(row) } else { try c.each(CrawlConnection.chainStarts) { try row(Int32($0.int("id") ?? 0)) } }
            }
        }
    }

    // MARK: Проблемы

    private func writeIssues(to url: URL) throws {
        let t = reader.context.thresholds
        try snapshot { c in
            let details = c.issueDetails()
            try CSVWriter.write(columns: CSVColumns.issues, delimiter: delimiter, to: url) { write in
                for issue in IssueID.allCases {
                    let (title, fix) = (issue.title(t), issue.howToFix(t))
                    try c.each("SELECT page, url FROM issues JOIN urls ON urls.id = page WHERE issue = ? ORDER BY page", [issue.rawValue]) { r in
                        try write(.init(issue: title, severity: issue.severity.title, url: URLNormalizer.display(r.string("url") ?? ""), fix: fix,
                                        details: try details.details(issue, page: Int32(r.int("page") ?? 0)) ?? ""))
                    }
                }
            }
        }
    }

    /// Страницы одной проверки – таблица справа на вкладке «Проблемы». `ids` – её порядок.
    public func writeIssue(_ issue: IssueID, ids: [Int32], to url: URL) throws {
        struct Row { var page: PageRow; var value: String }
        let fix = issue.howToFix(reader.context.thresholds)
        let columns: [CSVColumn<Row>] = [
            .init("URL") { $0.page.url },
            .init("Код") { $0.page.statusText },
            .init(issue.valueTitle) { $0.value },
            .init("Уникальные входящие") { String($0.page.uniqueInlinks) },
            .init("Глубина") { $0.page.depthText },
            .init("Как исправить") { _ in fix },
        ]
        try snapshot { c in
            let details = c.issueDetails()
            try CSVWriter.write(columns: columns, delimiter: delimiter, to: url) { write in
                for id in ids { if let r = try c.pageRow(id) { try write(Row(page: r, value: try c.value(issue, r, details))) } }
            }
        }
    }

    // MARK: Ссылки

    /// Ссылки под фильтр, поиск и сортировку, без предела строк. На страницу приходятся десятки ссылок, поэтому строка собирается байтами,
    /// а не из `LinkRow`: 500 тысяч страниц `/gen/` – 42 миллиона строк.
    public func writeLinks(_ query: LinkQuery = LinkQuery(), to url: URL) throws {
        try snapshot { c in
            let file = try LinkFile(c, url, delimiter)
            let columns = "source, target, anchor, rel, kind, zone, external"
            if query.sort.isEmpty {
                var match = try reader.linkMatch(query)
                try c.query("SELECT \(columns) FROM links WHERE \(CrawlReader.condition(query.scope)) AND rowid <= ? ORDER BY rowid", query.scope.page + [c.context.lastLink]) { r in
                    while try r.st.step() { if match.matches(r.st) { try file.write(r.st) } }
                }
            } else {
                // shortcut: ссылки по порядку сортировки – порциями по 500 тысяч: проход по всей таблице на порцию и поиск каждой строки по номеру.
                // На 4 миллионах ссылок – 12 с и 280 МБ; если будут сортировать десятки миллионов, нужна сортировка на диске.
                let portion = 500_000
                var after: UInt128?
                repeat {
                    let keys = try reader.linkKeys(query, after: after, limit: portion).keys
                    for k in keys {
                        try c.query("SELECT \(columns) FROM links WHERE rowid = ?", [CrawlReader.row(k)]) { r in if try r.st.step() { try file.write(r.st) } }
                    }
                    after = keys.count < portion ? nil : keys.last
                } while after != nil
            }
            try file.close()
        }
    }

    // MARK: Вес

    /// Отчёт по весам для списка адресов (P-18). Возвращает число строк и сколько адресов не нашлось.
    @discardableResult
    public func writeWeights(_ list: [String], to url: URL) throws -> (rows: Int, notFound: Int) {
        var rows: [WeightReportRow] = []
        try snapshot { rows = try WeightReport.build(list, $0) }
        try CSVWriter.write(rows, columns: WeightReport.columns(scale: scale, graphPages: reader.summary.graph?.pages ?? 0), delimiter: delimiter, to: url)
        return (rows.count, rows.count { $0.url.isEmpty })
    }
}

/// Запись links.csv. Адреса в читаемом виде – одним куском UTF-8 с концом каждого: на 500 тысяч адресов это 20 МБ, массив строк занял бы 60.
/// shortcut: память растёт с числом и длиной адресов (миллион по 130 байт – 130 МБ); понадобится меньше – положить кусок во временный файл и отобразить через mmap.
private final class LinkFile {
    private var bytes: [UInt8] = []
    private var ends: [UInt32] = [0]
    /// Код ответа цели по id адреса.
    private var responses: [LinkTarget]
    private let file: CSVFile
    // Подписи по значению поля.
    private let kinds = (0...255).map { Array((LinkKind(rawValue: UInt8($0)) ?? .anchor).title.utf8) }
    private let rels = (0...255).map { Array(RelFlags(rawValue: UInt8($0)).title.utf8) }
    private let zones = (0...255).map { Array((LinkZone(rawValue: UInt8($0)) ?? .other).title.utf8) }
    private let places = ["внутренняя", "внешняя"].map { Array($0.utf8) }

    init(_ c: CrawlConnection, _ url: URL, _ delimiter: CSVDelimiter) throws {
        file = try CSVFile(url, titles: CSVColumns.links.map(\.title), delimiter: delimiter)
        responses = [LinkTarget](repeating: LinkTarget(state: nil, status: 0), count: c.context.lastURL + 1)
        ends.reserveCapacity(c.context.lastURL + 2)
        // Читаемый адрес не длиннее сохранённого. Без запаса массив рос бы удвоением и в пике занимал втрое больше.
        bytes.reserveCapacity(try c.count("SELECT SUM(LENGTH(url)) FROM urls"))
        try c.query("SELECT id, url FROM urls WHERE id <= ? ORDER BY id", [c.context.lastURL]) { r in
            while try r.st.step() {
                while ends.count <= r.st.int(0) { ends.append(UInt32(bytes.count)) }
                bytes += URLNormalizer.display(r.st.string(1) ?? "").utf8
                ends.append(UInt32(bytes.count))
            }
        }
        try c.query("SELECT id, state, status FROM pages") { r in
            while try r.st.step() {
                guard responses.indices.contains(r.st.int(0)) else { continue }
                responses[r.st.int(0)] = LinkTarget(state: r.st.string(1).flatMap(PageState.init(rawValue:)), status: r.st.int(2))
            }
        }
    }

    /// Поля запроса: source, target, anchor, rel, kind, zone, external. Порядок полей – как у `CSVColumns.links`.
    func write(_ st: Statement) throws {
        let target = st.int(1)
        address(st.int(0))
        address(target)
        file.field(st.bytes(2))
        kinds[Int(UInt8(st.int(4)))].withUnsafeBufferPointer(file.field)
        rels[Int(UInt8(st.int(3)))].withUnsafeBufferPointer(file.field)
        zones[Int(UInt8(st.int(5)))].withUnsafeBufferPointer(file.field)
        places[st.int(6) != 0 ? 1 : 0].withUnsafeBufferPointer(file.field)
        file.field(responses.indices.contains(target) ? responses[target].text : "")
        try file.endRow()
    }

    private func address(_ id: Int) {
        guard id >= 0, id + 1 < ends.count else { return file.field("") }
        bytes.withUnsafeBufferPointer { file.field(UnsafeBufferPointer(rebasing: $0[Int(ends[id])..<Int(ends[id + 1])])) }
    }

    func close() throws { try file.close() }
}
