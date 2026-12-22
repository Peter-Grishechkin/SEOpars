import Foundation

/// Плоская строка страницы для таблиц и CSV.
public struct PageRow: Identifiable, Sendable, Hashable {
    public var id: Int32
    public var url: String
    public var rawURL: String
    public var status: Int
    public var statusText: String
    /// Загружена, закрыта в robots.txt или нет ответа: по нему, а не по `statusText`, отличать такие строки.
    public var state: PageState
    /// HTML разобран и код 200 – как `PageRecord.isContentPage` (плитка «HTML с кодом 200»).
    public var hasHTML: Bool
    public var indexable: Bool
    public var indexability: String
    /// Короткий статус индексируемости для колонки таблицы, полный – `indexability`.
    public var indexabilityShort: String
    /// Строка robots.txt, запретившая адрес (№ 105). Пусто — не запрещён.
    public var robotsRule: String
    public var contentType: String
    public var responseMs: Int
    public var sizeKB: Double
    /// -1 — неизвестно.
    public var depth: Int
    public var inlinks: Int
    public var uniqueInlinks: Int
    /// Внутренний PageRank × число страниц графа (P-18), -1 – нет веса (редирект, режим списка URL).
    public var weight: Double
    /// Место по весу, `Int.max` – нет места: при сортировке по возрастанию такие строки в конце.
    public var weightRank: Int
    public var outInternal: Int
    public var outExternal: Int
    public var words: Int
    public var title: String
    public var titleLength: Int
    public var titleCount: Int
    public var description: String
    public var descriptionLength: Int
    public var h1: String
    public var h1Count: Int
    /// Первый H2.
    public var h2: String
    public var h2Count: Int
    public var h3Count: Int
    public var h4Count: Int
    public var h5Count: Int
    public var h6Count: Int
    public var headingIssues: String
    public var canonical: String
    public var canonicalState: String
    public var metaRobots: String
    public var inSitemap: String
    public var redirectTarget: String
    public var imagesWithoutAlt: Int
    public var imagesEmptyAlt: Int
    /// Картинок с alt длиннее порога `altMax`.
    public var imagesLongAlt: Int
    public var issuesCount: Int
    public var charset: String
    /// «Product, Offer (JSON-LD)», «нет», «не прочитана» или пусто: не страница с контентом либо обход старше разметки (P-1065).
    public var schemaTypes = ""
    /// Свои поля в порядке `CrawlConfig.customFields` (P-1066); nil – не страница с контентом или обход без них.
    public var customFields: [FieldValue]?

    public var depthText: String { depth < 0 ? "—" : String(depth) }
    public var weightRankText: String { weightRank == .max ? "–" : String(weightRank) }

    /// Три знака после точки, как размер в КБ.
    public static func formatWeight(_ w: Double) -> String { String(format: "%.3f", w) }
    /// HTML-страница с кодом 200: только у неё проверяются title, description, H1, canonical.
    public var isContent: Bool { status == 200 && contentType.contains("html") }
    public var responseClass: ResponseClass { .of(state: state, status: status) }

    public static func build(_ data: CrawlData, _ a: CrawlAnalysis) -> [PageRow] {
        let robots = data.robotsText.map(RobotsTxt.init(text:))
        return data.pages.map { p in
            let m = a.metrics[p.id] ?? PageMetrics()
            let h = p.html
            let levels = h?.headings.map(\.level) ?? []
            func count(_ l: Int) -> Int { levels.filter { $0 == l }.count }
            var headingIssues: [String] = []
            if m.issues.contains(.h1TooLong) { headingIssues.append("длинный H1") }
            if m.issues.contains(.h2Missing) { headingIssues.append("нет H2") }
            if m.issues.contains(.h2TooLong) { headingIssues.append("длинный H2") }
            if m.issues.contains(.h2Duplicate) { headingIssues.append("H2 повторяется") }
            if m.issues.contains(.headingSkippedLevel) { headingIssues.append("пропуск уровня") }
            if m.issues.contains(.headingEmpty) { headingIssues.append("пустые") }
            if m.issues.contains(.headingBeforeH1) { headingIssues.append("до H1") }
            let canonicalURL = m.canonicalTarget.map { data.url($0) } ?? ""
            let canonicalState: String
            if let ct = m.canonicalTarget { canonicalState = ct == p.id ? "на себя" : "на другой" }
            else { canonicalState = p.isContentPage ? "нет" : "" }
            let statusText: String
            switch p.state {
            case .blockedByRobots: statusText = "robots.txt"
            case .failed: statusText = p.error ?? "ошибка"
            case .fetched: statusText = String(p.statusCode)
            }
            let title = h?.title ?? ""
            let desc = h?.description ?? ""
            return PageRow(
                id: p.id,
                url: URLNormalizer.display(p.url),
                rawURL: p.url,
                status: p.statusCode,
                statusText: statusText,
                state: p.state,
                hasHTML: p.isContentPage,
                indexable: m.indexability.isIndexable,
                indexability: m.indexability.title,
                indexabilityShort: m.indexability.shortTitle,
                robotsRule: data.robotsRule(for: p, parsed: robots),
                contentType: p.contentType.split(separator: ";").first.map(String.init) ?? "",
                responseMs: p.responseTimeMs,
                sizeKB: (Double(p.sizeBytes) / 1024 * 10).rounded() / 10,
                depth: m.depth ?? -1,
                inlinks: m.inlinks,
                uniqueInlinks: m.uniqueInlinks,
                weight: m.weight ?? -1,
                weightRank: m.weightRank ?? .max,
                outInternal: m.outInternal,
                outExternal: m.outExternal,
                words: h?.wordCount ?? 0,
                title: title,
                titleLength: title.count,
                titleCount: h?.titles.count ?? 0,
                description: desc,
                descriptionLength: desc.count,
                h1: h?.h1s.first ?? "",
                h1Count: count(1),
                h2: h?.firstH2 ?? "",
                h2Count: count(2),
                h3Count: count(3),
                h4Count: count(4),
                h5Count: count(5),
                h6Count: count(6),
                headingIssues: headingIssues.joined(separator: ", "),
                canonical: URLNormalizer.display(canonicalURL),
                canonicalState: canonicalState,
                metaRobots: (h?.metaRobots ?? []).joined(separator: "; "),
                inSitemap: data.sitemapIds.contains(p.id) ? "да" : "",
                redirectTarget: p.redirectURL.map(URLNormalizer.display) ?? "",
                imagesWithoutAlt: h?.imagesWithoutAlt ?? 0,
                imagesEmptyAlt: h?.imagesEmptyAlt ?? 0,
                imagesLongAlt: h?.longAltCount(max: data.config.thresholds.altMax) ?? 0,
                issuesCount: m.issues.count,
                charset: p.charset,
                schemaTypes: p.isContentPage ? h?.schemaTypesSummary ?? "" : "",
                customFields: p.isContentPage ? h?.customFields : nil
            )
        }
    }
}

extension RobotsTxt {
    /// Правило, запретившее адрес, с группой: «Disallow: /blocked/ (User-agent: *)». Пусто – адрес не запрещён.
    /// shortcut: в обходе хранится robots.txt только стартового хоста – для других хостов (режим «С поддоменами»)
    /// правило не показывается. Переделать, если понадобится: запоминать правило в записи страницы при обходе.
    func blockingRule(for url: String, start: String, preset: UserAgentPreset) -> String {
        guard CrawlScope.origin(of: url) == CrawlScope.origin(of: start),
              let decided = decisiveRule(RobotsTxt.pathAndQuery(of: url), token: preset.robotsToken), !decided.rule.allow
        else { return "" }
        return "\(decided.rule.line) (User-agent: \(decided.agent))"
    }
}

extension CrawlData {
    /// `RobotsTxt.blockingRule` страницы, закрытой в robots.txt. Считается по сохранённому тексту robots.txt, поэтому работает и на старых обходах.
    public func robotsRule(for p: PageRecord, parsed: RobotsTxt? = nil) -> String {
        guard p.state == .blockedByRobots, let robots = parsed ?? robotsText.map(RobotsTxt.init(text:)), let start = startId else { return "" }
        return robots.blockingRule(for: p.url, start: url(start), preset: config.userAgentPreset)
    }
}

/// Строка таблицы ссылок.
public struct LinkRow: Identifiable, Sendable, Hashable {
    /// Индекс в `CrawlData.links`; у строк из файла обхода (`CrawlReader`) – `rowid` ссылки.
    public var id: Int
    public var sourceId: Int32
    public var targetId: Int32
    public var source: String
    public var target: String
    public var anchor: String
    public var kind: String
    public var rel: String
    public var zone: String
    public var external: Bool
    public var place: String { external ? "внешняя" : "внутренняя" }
    /// Код ответа цели, если она загружена: 0 — не загружалась.
    public var targetStatus: Int
    public var targetStatusText: String

    public static func make(_ i: Int, _ l: LinkRecord, _ data: CrawlData, display: [String]? = nil) -> LinkRow {
        func show(_ id: Int32) -> String {
            if let display, Int(id) < display.count { return display[Int(id)] }
            return URLNormalizer.display(data.url(id))
        }
        let target = data.page(l.target)
        let statusText: String
        if let t = target {
            switch t.state {
            case .blockedByRobots: statusText = "robots.txt"
            case .failed: statusText = "ошибка"
            case .fetched: statusText = String(t.statusCode)
            }
        } else {
            statusText = ""
        }
        return LinkRow(
            id: i, sourceId: l.source, targetId: l.target,
            source: show(l.source),
            target: show(l.target),
            anchor: l.anchor, kind: l.kind.title, rel: l.rel.title, zone: l.zone.title,
            external: l.external,
            targetStatus: target?.statusCode ?? 0,
            targetStatusText: statusText
        )
    }

    /// 429 – цель не проверена (сайт ограничил частоту), а не битая (P-4).
    public var isBroken: Bool { (targetStatus >= 400 && targetStatus != 429) || targetStatusText == "ошибка" }
    public var isToRedirect: Bool { (300..<400).contains(targetStatus) }
}

/// Строка таблицы редиректов.
public struct RedirectRow: Identifiable, Sendable, Hashable {
    public var id: Int32
    public var url: String
    public var status: Int
    public var target: String
    public var finalURL: String
    public var finalStatus: Int
    public var hops: Int
    public var loop: String
    public var inlinks: Int

    public static func build(_ data: CrawlData, _ a: CrawlAnalysis) -> [RedirectRow] {
        data.pages.filter(\.isRedirect).map { p in
            let r = a.redirects[p.id]
            return RedirectRow(
                id: p.id, url: URLNormalizer.display(p.url), status: p.statusCode,
                target: p.redirectURL.map(URLNormalizer.display) ?? "",
                finalURL: r.map { URLNormalizer.display($0.finalURL) } ?? "",
                finalStatus: r?.finalStatus ?? 0, hops: r?.hops ?? 1,
                loop: r?.loop == true ? "петля" : "",
                inlinks: a.metrics[p.id]?.inlinks ?? 0
            )
        }
    }
}

/// Строка таблицы цепочек (P-747-8): весь путь от адреса до конечной страницы, шаги – редиректы и canonical.
/// Строка есть у каждого редиректа и у каждой страницы, canonical которой ведёт на другой адрес.
public struct ChainRow: Identifiable, Sendable, Hashable {
    public var id: Int32
    public var url: String
    /// «/old-page → 301 → /redirect-step → 302 → /about/», адреса своего сайта – путём.
    public var path: String
    public var redirects: Int
    public var canonicals: Int
    public var finalURL: String
    /// 0 – конечный адрес не загружался.
    public var finalStatus: Int
    public var loop: String
    public var inlinks: Int

    public static func build(_ data: CrawlData, _ a: CrawlAnalysis) -> [ChainRow] {
        let origin = data.startId.flatMap { CrawlScope.origin(of: data.url($0)) }.map(URLNormalizer.display) ?? ""
        return data.pages.compactMap {
            make(from: $0, inlinks: a.metrics[$0.id]?.inlinks ?? 0, origin: origin, page: data.page, canonical: { a.metrics[$0]?.canonicalTarget }, url: data.url)
        }
    }

    /// Цепочка от страницы, nil – с неё никуда не ведёт. `canonical` – первый canonical страницы, `url` – адрес по id.
    static func make(from start: PageRecord, inlinks: Int, origin: String, page: (Int32) throws -> PageRecord?, canonical: (Int32) throws -> Int32?,
                     url: (Int32) throws -> String) rethrows -> ChainRow? {
        func short(_ url: String) -> String { URLNormalizer.pathDisplay(URLNormalizer.display(url), origin: origin) }
        /// Шаг со страницы: подпись и адрес, id – если адрес известен обходу.
        func step(_ p: PageRecord) throws -> (label: String, url: String, id: Int32?)? {
            if p.isRedirect {
                guard let to = try p.redirectTo.map(url) ?? p.redirectURL else { return nil }
                return (String(p.statusCode), to, p.redirectTo)
            }
            guard p.isContentPage, let ct = try canonical(p.id), ct != p.id else { return nil }
            return ("canonical", try url(ct), ct)
        }
        guard try step(start) != nil else { return nil }
        var row = ChainRow(id: start.id, url: URLNormalizer.display(start.url), path: short(start.url), redirects: 0, canonicals: 0,
                           finalURL: "", finalStatus: 0, loop: "", inlinks: inlinks)
        var visited: Set<Int32> = [start.id]
        var last: (url: String, page: PageRecord?) = (start.url, start)
        while let p = last.page, let next = try step(p) {
            row.path += " → \(next.label) → \(short(next.url))"
            if p.isRedirect { row.redirects += 1 } else { row.canonicals += 1 }
            last = (next.url, try next.id.flatMap(page))
            if let id = next.id, !visited.insert(id).inserted {
                row.loop = "петля"
                break
            }
        }
        row.finalURL = URLNormalizer.display(last.url)
        row.finalStatus = last.page?.statusCode ?? 0
        return row
    }
}

// MARK: - CSV

public struct CSVColumn<Row>: Sendable {
    public var title: String
    public var value: @Sendable (Row, CSVDelimiter) -> String
    public init(_ title: String, _ value: @escaping @Sendable (Row) -> String) {
        self.title = title
        self.value = { row, _ in value(row) }
    }
    /// Колонка с дробными числами: их вид зависит от разделителя файла, см. `CSVDelimiter.decimal`.
    public init(_ title: String, byDelimiter value: @escaping @Sendable (Row, CSVDelimiter) -> String) {
        self.title = title
        self.value = value
    }
}

public enum CSVDelimiter: String, CaseIterable, Sendable {
    case semicolon = ";", comma = ","
    public var title: String { self == .semicolon ? "Точка с запятой (Excel, русская локаль)" : "Запятая" }

    /// Готовое число с точкой → как его читает Excel (P-703): в файле с «;» (русская локаль) – с запятой,
    /// в файле с «,» – с точкой. Только для чисел, не для текста.
    func decimal(_ number: String) -> String {
        self == .semicolon ? number.replacingOccurrences(of: ".", with: ",") : number
    }
}

/// Файл CSV, который пишется порциями (P-426): целиком в памяти не собирается. UTF-8 с BOM, строки через CRLF – Excel и Numbers
/// открывают кириллицу без настройки.
final class CSVFile {
    private static let chunk = 1 << 20
    private let handle: FileHandle
    private let delimiter: UInt8
    private var buf: [UInt8] = [0xEF, 0xBB, 0xBF]
    private var isFirst = true

    init(_ url: URL, titles: [String], delimiter: CSVDelimiter) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        handle = try FileHandle(forWritingTo: url)
        self.delimiter = delimiter.rawValue.utf8.first!
        buf.reserveCapacity(Self.chunk + 65_536)
        titles.forEach(field)
        try endRow()
    }

    func field(_ text: String) {
        var text = text
        text.withUTF8(field)
    }

    /// Поле уже байтами UTF-8: выгрузка ссылок не создаёт строку на каждое.
    func field(_ bytes: UnsafeBufferPointer<UInt8>) {
        if !isFirst { buf.append(delimiter) }
        isFirst = false
        CSVWriter.append(bytes, to: &buf, delimiter: delimiter)
    }

    func endRow() throws {
        buf.append(0x0D)
        buf.append(0x0A)
        isFirst = true
        if buf.count >= Self.chunk { try flush() }
    }

    private func flush() throws {
        // Выгрузку отменили.
        try Task.checkCancellation()
        try handle.write(contentsOf: buf)
        buf.removeAll(keepingCapacity: true)
    }

    /// Без него последние строки в файл не попадут.
    func close() throws {
        try flush()
        try handle.close()
    }
}

public enum CSVWriter {
    /// Строки берутся из последовательности по одной.
    public static func write<S: Sequence>(_ rows: S, columns: [CSVColumn<S.Element>], delimiter: CSVDelimiter = .semicolon, to url: URL) throws {
        try write(columns: columns, delimiter: delimiter, to: url) { write in for r in rows { try write(r) } }
    }

    /// Строки приносит `rows`: чтение из файла обхода может прерваться ошибкой, а последовательность её не передаёт.
    static func write<Row>(columns: [CSVColumn<Row>], delimiter: CSVDelimiter, to url: URL, rows: ((Row) throws -> Void) throws -> Void) throws {
        let file = try CSVFile(url, titles: columns.map(\.title), delimiter: delimiter)
        try rows { row in
            for c in columns { file.field(c.value(row, delimiter)) }
            try file.endRow()
        }
        try file.close()
    }

    /// Одно поле. Работает по байтам UTF-8: разделитель, кавычка и перевод строки – ASCII.
    static func append(_ p: UnsafeBufferPointer<UInt8>, to buf: inout [UInt8], delimiter d: UInt8) {
        guard let first = p.first, let last = p.last else { return }
        // Защита от выполнения формул в Excel.
        let formula = first == UInt8(ascii: "=") || first == UInt8(ascii: "+") || first == UInt8(ascii: "@")
        let space = UInt8(ascii: " "), quote = UInt8(ascii: "\"")
        let quoted = first == space || last == space || p.contains { $0 == d || $0 == quote || $0 == 0x0A || $0 == 0x0D }
        if quoted { buf.append(quote) }
        if formula { buf.append(UInt8(ascii: "'")) }
        if quoted {
            for b in p {
                if b == quote { buf.append(quote) }
                buf.append(b)
            }
            buf.append(quote)
        } else {
            buf.append(contentsOf: p)
        }
    }
}

public enum CSVColumns {
    public static let pages = pages(scale: .average, graphPages: 0)

    /// `graphPages` – страниц в графе ссылок (`LinkGraph.nodeCount`): нужно шкале с суммой 1. Свои поля обхода (P-1066) – последними.
    public static func pages(scale: WeightScale, graphPages: Int, fields: [CustomField] = []) -> [CSVColumn<PageRow>] {
        let columns = pages(scale, graphPages)
        return columns + CustomField.columnTitles(fields, taken: columns.map(\.title)).enumerated().map { i, title in
            .init(title) { r in r.customFields.flatMap { $0.indices.contains(i) ? $0[i].shown : nil } ?? "" }
        }
    }

    private static func pages(_ scale: WeightScale, _ graphPages: Int) -> [CSVColumn<PageRow>] { [
        .init("URL") { $0.url },
        .init("Код") { $0.statusText },
        .init("Индексируемость") { $0.indexability },
        .init("Правило robots.txt") { $0.robotsRule },
        .init("Тип") { $0.contentType },
        .init("Время ответа, мс") { String($0.responseMs) },
        .init("Размер, КБ", byDelimiter: { $1.decimal(String($0.sizeKB)) }),
        .init("Глубина") { $0.depthText },
        .init("Входящие") { String($0.inlinks) },
        .init("Уникальные входящие") { String($0.uniqueInlinks) },
        .init(scale.columnTitle, byDelimiter: { $0.weight < 0 ? "" : $1.decimal(scale.format($0.weight, pages: graphPages)) }),
        .init("Место среди всех страниц") { $0.weightRank == .max ? "" : $0.weightRankText },
        .init("Исходящие внутренние") { String($0.outInternal) },
        .init("Исходящие внешние") { String($0.outExternal) },
        .init("Слов") { String($0.words) },
        .init("В sitemap") { $0.inSitemap },
        .init("Редирект на") { $0.redirectTarget },
        .init("Кодировка") { $0.charset },
        .init("Проблем") { String($0.issuesCount) },
        .init("Микроразметка") { $0.schemaTypes },
    ] }

    public static let meta: [CSVColumn<PageRow>] = [
        .init("URL") { $0.url },
        .init("Код") { $0.statusText },
        .init("Title") { $0.title },
        .init("Длина title") { String($0.titleLength) },
        .init("Title на странице") { String($0.titleCount) },
        .init("Description") { $0.description },
        .init("Длина description") { String($0.descriptionLength) },
        .init("Canonical") { $0.canonical },
        .init("Canonical — куда") { $0.canonicalState },
        .init("Meta robots") { $0.metaRobots },
        .init("Индексируемость") { $0.indexability },
    ]

    public static let headings: [CSVColumn<PageRow>] = [
        .init("URL") { $0.url },
        .init("H1") { $0.h1 },
        .init("Число H1") { String($0.h1Count) },
        .init("H2") { String($0.h2Count) },
        .init("H3") { String($0.h3Count) },
        .init("H4") { String($0.h4Count) },
        .init("H5") { String($0.h5Count) },
        .init("H6") { String($0.h6Count) },
        .init("Проблемы заголовков") { $0.headingIssues },
        .init("Title") { $0.title },
    ]

    public static let links: [CSVColumn<LinkRow>] = [
        .init("Источник") { $0.source },
        .init("Цель") { $0.target },
        .init("Анкор") { $0.anchor },
        .init("Тип") { $0.kind },
        .init("rel") { $0.rel },
        .init("Зона") { $0.zone },
        .init("Внутренняя/внешняя") { $0.place },
        .init("Код цели") { $0.targetStatusText },
    ]

    public static let redirects: [CSVColumn<RedirectRow>] = [
        .init("URL") { $0.url },
        .init("Код") { String($0.status) },
        .init("Куда") { $0.target },
        .init("Конечный URL") { $0.finalURL },
        .init("Код конечного") { $0.finalStatus == 0 ? "" : String($0.finalStatus) },
        .init("Шагов") { String($0.hops) },
        .init("Петля") { $0.loop },
        .init("Входящие") { String($0.inlinks) },
    ]

    public static let chains: [CSVColumn<ChainRow>] = [
        .init("URL") { $0.url },
        .init("Цепочка") { $0.path },
        .init("Редиректов") { String($0.redirects) },
        .init("Canonical") { String($0.canonicals) },
        .init("Конечный URL") { $0.finalURL },
        .init("Код конечного") { $0.finalStatus == 0 ? "" : String($0.finalStatus) },
        .init("Петля") { $0.loop },
        .init("Входящие") { String($0.inlinks) },
    ]

    /// Все заголовки страниц по порядку – по строке на заголовок.
    public static func writeHeadingOutline(_ data: CrawlData, delimiter: CSVDelimiter = .semicolon, to url: URL) throws {
        let rows = data.pages.lazy.filter(\.isContentPage).flatMap { OutlineRow.rows($0.html?.headings ?? [], url: URLNormalizer.display($0.url)) }
        try CSVWriter.write(rows, columns: headingOutline, delimiter: delimiter, to: url)
    }

    struct OutlineRow {
        var url: String, order: Int, heading: Heading
        static func rows(_ headings: [Heading], url: String) -> [OutlineRow] {
            headings.enumerated().map { OutlineRow(url: url, order: $0.offset + 1, heading: $0.element) }
        }
    }
    static let headingOutline: [CSVColumn<OutlineRow>] = [
        .init("URL") { $0.url }, .init("№") { String($0.order) },
        .init("Уровень") { "H\($0.heading.level)" }, .init("Текст") { $0.heading.text },
    ]

    /// Строка issues.csv: проблема на странице.
    struct IssueLine { var issue: String; var severity: String; var url: String; var fix: String; var details: String }
    static let issues: [CSVColumn<IssueLine>] = [
        .init("Проблема") { $0.issue }, .init("Важность") { $0.severity }, .init("URL") { $0.url },
        .init("Как исправить") { $0.fix }, .init("Подробности") { $0.details },
    ]
}
