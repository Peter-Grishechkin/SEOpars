import Foundation

/// Общее для всех соединений с одним обходом: настройки и то, что по ним посчитано.
struct CrawlContext: Sendable {
    let config: CrawlConfig
    /// Пороги, с которыми посчитаны результаты.
    let thresholds: Thresholds
    let startId: Int32?
    let startURL: String
    /// Схема, хост и порт стартового адреса в читаемом виде («https://сайт.рф»): по нему таблицы сокращают адреса своего сайта.
    let origin: String
    let robotsText: String?
    private let robots: RobotsTxt?
    /// robots.txt, которые не загрузились, по хостам, и то же одной фразой: «robots.txt не загрузился (код 503)»; nil – сбоев не было.
    let robotsFailures: [String: RobotsFailure]
    var robotsNote: String? { RobotsFailure.note(robotsFailures, start: startOrigin) }
    /// Обход оборвался на sitemap – стартового адреса в файле ещё нет, а robots.txt уже мог не загрузиться.
    var startOrigin: String? { CrawlScope.origin(of: startURL) ?? Crawler.startURLs(config).first.flatMap(CrawlScope.origin) }
    /// То же только о хосте `origin`.
    func robotsNote(of origin: String?) -> String? { RobotsFailure.note(robotsFailures.filter { $0.key == origin }, start: startOrigin) }
    /// Колонки `pages`, которых нет в файле, сделанном версией старше.
    let missing: Set<String>
    /// Последний id в `urls` и `rowid` последней ссылки, попавшей в анализ.
    let lastURL: Int
    let lastLink: Int

    init(_ results: CrawlResults) throws {
        let store = try CrawlStore.open(at: results.file, readOnly: true)
        config = try store.config()
        thresholds = results.summary.thresholds
        startId = try store.startId()
        startURL = try store.startURL()
        origin = CrawlScope.origin(of: startURL).map(URLNormalizer.display) ?? ""
        robotsText = try store.robotsText()
        robots = robotsText.map(RobotsTxt.init(text:))
        robotsFailures = try store.robotsFailures() ?? [:]
        missing = Set(try SchemaV2.missingColumns(store.db).map(\.0))
        let last = try store.db.prepare("SELECT MAX(id) FROM urls")
        lastURL = try last.step() ? last.int(0) : 0
        lastLink = results.summary.source.lastLink
    }

    /// Правило, закрывшее страницу: `stored` – записанное при обходе. Обходы 0.15 и старше его не записывали, у них оно ищется в сохранённом robots.txt,
    /// а он там только стартового хоста: у закрытого адреса поддомена правила нет.
    func robotsRule(_ stored: String?, _ state: PageState, _ url: String) -> String {
        if let stored { return stored }
        guard state == .blockedByRobots, CrawlScope.origin(of: url) == startOrigin else { return "" }
        return robots?.blockingRule(for: url, token: config.userAgentPreset.robotsToken) ?? ""
    }
}

/// Поля текущей строки запроса о страницах – в том виде, в каком их показывают таблицы и CSV. Одно определение и для готовой строки (`PageRow`),
/// и для сортировки, и для фильтра: они читают из файла только свои колонки (`sources`).
struct PageFields {
    let r: NamedRow
    let context: CrawlContext
    let decoder: JSONDecoder

    /// Всё о страницах – от `metrics`: страницы, записанные обходчиком после анализа, в таблицы не попадают. Таблицу, из которой ничего не взято,
    /// SQLite не читает.
    static func sql(_ sources: Set<String>, missing: Set<String>) -> String {
        let columns = sources.sorted().map { name in
            switch name {
            case "url": "urls.url AS url"
            case "canonical_url": "(SELECT c.url FROM urls c WHERE c.id = canonical_target) AS canonical_url"
            case "heading_issues":
                "(SELECT group_concat(issue) FROM issues WHERE issue IN (\(headingIssueNames.map { "'\($0.id.rawValue)'" }.joined(separator: ", "))) "
                    + "AND page = metrics.id) AS heading_issues"
            default: missing.contains(name) ? "NULL AS \(name)" : name
            }
        }
        return "SELECT " + (["metrics.id AS id"] + columns).joined(separator: ", ")
            + " FROM metrics LEFT JOIN pages ON pages.id = metrics.id LEFT JOIN urls ON urls.id = metrics.id "
    }

    static let headingIssueNames: [(id: IssueID, name: String)] = [
        (.h1TooLong, "длинный H1"), (.h2Missing, "нет H2"), (.h2TooLong, "длинный H2"), (.h2Duplicate, "H2 повторяется"),
        (.headingSkippedLevel, "пропуск уровня"), (.headingEmpty, "пустые"), (.headingBeforeH1, "до H1"),
    ]

    private func int(_ name: String) -> Int { r.int(name) ?? 0 }
    private func text(_ name: String) -> String { r.string(name) ?? "" }
    private func list<T: Decodable>(_ name: String) throws -> [T] { try r.string(name).map { try decoder.decode([T].self, from: Data($0.utf8)) } ?? [] }

    var id: Int32 { Int32(int("id")) }
    var rawURL: String { text("url") }
    var url: String { URLNormalizer.display(rawURL) }
    var status: Int { int("status") }
    var state: PageState { r.string("state").flatMap(PageState.init(rawValue:)) ?? .failed }
    var responseClass: ResponseClass { .of(state: state, status: status) }
    var statusText: String {
        switch state {
        case .blockedByRobots: "robots.txt"
        case .failed: r.string("error") ?? "ошибка"
        case .fetched: String(status)
        }
    }
    /// Как `PageRecord.isContentPage`. Content-Type не смотрим: у ответа без тела он тоже text/html, а проверять там нечего (P-747-36).
    var hasHTML: Bool { status == 200 && r.int("word_count") != nil }
    var indexability: Indexability { Indexability(code: text("indexability"), status: status) }
    var isClosedByRobots: Bool { PageRecord.isClosedByRobots(state, rule: r.string("robots_rule")) }
    var robotsRule: String { context.robotsRule(r.string("robots_rule"), state, rawURL) }
    var contentType: String { text("content_type").split(separator: ";").first.map(String.init) ?? "" }
    var sizeKB: Double { (Double(int("size_bytes")) / 1024 * 10).rounded() / 10 }
    var depth: Int { r.int("depth") ?? -1 }
    var weight: Double { r.int("weight_rank") == nil ? -1 : r.double("weight") }
    var weightRank: Int { r.int("weight_rank") ?? .max }
    var inSitemap: Bool { PageFlags(rawValue: UInt32(int("flags"))).contains(.inSitemap) }
    var canonicalState: String {
        // Тег есть, а адрес в нём пустой или не разбирается: это не «нет», как и у проверки «Нет canonical» (P-747-36).
        guard let target = r.int("canonical_target") else { return !hasHTML ? "" : r.string("canonicals") == nil ? "нет" : "не разобран" }
        return target == Int(id) ? "на себя" : "на другой"
    }
    var headingIssues: String {
        guard let found = r.string("heading_issues")?.split(separator: ",") else { return "" }
        return Self.headingIssueNames.filter { found.contains(Substring($0.id.rawValue)) }.map(\.name).joined(separator: ", ")
    }
    /// `nil` – не страница с контентом или обход старше разметки (P-1065).
    var schemaTypes: SchemaTypes? { hasHTML ? r.string("schema_types").map(SchemaTypes.init(packed:)) : nil }
    private var hasUnreadSchema: Bool { r.string("jsonld_errors") != nil }
    var schemaText: String { schemaTypes?.text(unread: hasUnreadSchema) ?? "" }
    /// Свои поля (P-1066); nil – не страница с контентом или обход без них.
    func customFields() throws -> [FieldValue]? { hasHTML && r.string("custom_fields") != nil ? try list("custom_fields") : nil }
    func metaRobots() throws -> String { try (list("meta_robots") as [String]).joined(separator: "; ") }

    func pageRow() throws -> PageRow {
        let indexability = indexability
        return PageRow(
            id: id, url: url, rawURL: rawURL, status: status, statusText: statusText, state: state, hasHTML: hasHTML,
            indexable: indexability.isIndexable, indexability: indexability.title, indexabilityShort: indexability.shortTitle, robotsRule: robotsRule,
            contentType: contentType, responseMs: int("response_ms"), sizeKB: sizeKB, depth: depth, inlinks: int("inlinks"),
            uniqueInlinks: int("unique_inlinks"), weight: weight, weightRank: weightRank, outInternal: int("out_internal"), outExternal: int("out_external"),
            words: int("word_count"), title: text("title"), titleLength: int("title_length"), titleCount: int("title_count"),
            description: text("description"), descriptionLength: int("description_length"), h1: text("h1"), h1Count: int("h1_count"),
            h2: text("h2"), h2Count: int("h2_count"), h3Count: int("h3_count"), h4Count: int("h4_count"), h5Count: int("h5_count"), h6Count: int("h6_count"),
            headingIssues: headingIssues, canonical: URLNormalizer.display(text("canonical_url")), canonicalState: canonicalState,
            metaRobots: try metaRobots(), inSitemap: inSitemap ? "да" : "", redirectTarget: r.string("redirect_url").map(URLNormalizer.display) ?? "",
            issuesCount: int("issues_count"), charset: text("charset"),
            schemaTypes: schemaText, customFields: try customFields())
    }

    /// Всё, что нужно `pageRow()`.
    static let rowSources = PageColumn.allCases.reduce(into: Set<String>()) { $0.formUnion($1.sources) }
        .union(["error", "title_count", "h2", "redirect_url", "charset", "custom_fields"])

    func key(_ column: PageColumn) throws -> SortKey {
        switch column {
        case .url: .text(url)
        case .status: .number(status)
        case .indexability: .text(indexability.title)
        case .issuesCount: .number(int("issues_count"))
        case .inlinks: .number(int("inlinks"))
        case .uniqueInlinks: .number(int("unique_inlinks"))
        case .depth: .number(depth)
        case .weight: .number(weight)
        case .weightRank: .number(weightRank)
        case .responseMs: .number(int("response_ms"))
        case .sizeKB: .number(sizeKB)
        case .outInternal: .number(int("out_internal"))
        case .outExternal: .number(int("out_external"))
        case .words: .number(int("word_count"))
        case .inSitemap: .number(inSitemap ? 1 : 0)
        case .contentType: .text(contentType)
        case .robotsRule: .text(robotsRule)
        case .title: .text(text("title"))
        case .titleLength: .number(int("title_length"))
        case .description: .text(text("description"))
        case .descriptionLength: .number(int("description_length"))
        case .canonicalState: .text(canonicalState)
        case .canonical: .text(URLNormalizer.display(text("canonical_url")))
        case .metaRobots: .text(try metaRobots())
        case .h1: .text(text("h1"))
        case .h1Count: .number(int("h1_count"))
        case .h2Count: .number(int("h2_count"))
        case .h3Count: .number(int("h3_count"))
        case .h4Count: .number(int("h4_count"))
        case .h5Count: .number(int("h5_count"))
        case .h6Count: .number(int("h6_count"))
        case .headingIssues: .text(headingIssues)
        case .schemaTypes: .text(schemaText)
        }
    }

    func matches(_ filter: PageFilter) throws -> Bool {
        let t = context.thresholds
        switch filter {
        case .all: return true
        case .ok: return status == 200
        case .indexable: return indexability.isIndexable
        case .nonIndexable: return !indexability.isIndexable
        case .redirects: return responseClass == .redirect
        case .errors: return [.clientError, .serverError, .noResponse].contains(responseClass)
        case .content: return hasHTML
        case .clientError: return responseClass == .clientError
        case .serverError: return responseClass == .serverError
        case .noResponse: return responseClass == .noResponse
        case .blocked: return isClosedByRobots
        case .notChecked: return responseClass == .notChecked
        case .inSitemap: return inSitemap
        case .html: return contentType.lowercased().contains("html")
        case .deep: return depth > t.maxClickDepth
        case .orphans: return hasHTML && int("unique_inlinks") == 0
        case .noTitle: return hasHTML && int("title_length") == 0
        case .titleLength:
            let n = int("title_length")
            return hasHTML && n > 0 && (n < t.titleMin || n > t.titleMax)
        case .noDescription: return hasHTML && int("description_length") == 0
        case .descriptionLength:
            let n = int("description_length")
            return hasHTML && n > 0 && (n < t.descriptionMin || n > t.descriptionMax)
        case .noCanonical: return canonicalState == "нет"
        case .canonicalOther: return hasHTML && canonicalState == "на другой"
        case .noH1: return hasHTML && int("h1_count") == 0
        case .multipleH1: return hasHTML && int("h1_count") > 1
        case .headingIssues: return r.string("heading_issues") != nil
        case .withSchema: return schemaTypes?.isEmpty == false
        case .noSchema: return schemaTypes?.isEmpty == true && !hasUnreadSchema
        case .fieldEmpty, .fieldFilled: return try customFields()?.contains(where: filter.matches) ?? false
        }
    }
}

/// Колонки таблиц страниц: вкладки «Страницы», «Мета-теги», «Заголовки» и страницы проверки. Имена – как у полей `PageRow`.
public enum PageColumn: String, CaseIterable, Sendable {
    case url, status, indexability, issuesCount, inlinks, uniqueInlinks, depth, weight, weightRank, responseMs, sizeKB, outInternal, outExternal, words
    case inSitemap, contentType, robotsRule
    case title, titleLength, description, descriptionLength, canonicalState, canonical, metaRobots
    case h1, h1Count, h2Count, h3Count, h4Count, h5Count, h6Count, headingIssues
    case schemaTypes

    /// Что прочитать из файла.
    var sources: Set<String> {
        switch self {
        case .url: ["url"]
        case .status: ["status"]
        case .indexability: ["indexability", "status"]
        case .issuesCount: ["issues_count"]
        case .inlinks: ["inlinks"]
        case .uniqueInlinks: ["unique_inlinks"]
        case .depth: ["depth"]
        case .weight, .weightRank: ["weight", "weight_rank"]
        case .responseMs: ["response_ms"]
        case .sizeKB: ["size_bytes"]
        case .outInternal: ["out_internal"]
        case .outExternal: ["out_external"]
        case .words: ["word_count"]
        case .inSitemap: ["flags"]
        case .contentType: ["content_type"]
        case .robotsRule: ["state", "url", "robots_rule"]
        case .title: ["title"]
        case .titleLength: ["title_length"]
        case .description: ["description"]
        case .descriptionLength: ["description_length"]
        case .canonicalState: ["canonical_target", "canonicals", "status", "word_count"]
        case .canonical: ["canonical_url"]
        case .metaRobots: ["meta_robots"]
        case .h1: ["h1"]
        case .h1Count: ["h1_count"]
        case .h2Count: ["h2_count"]
        case .h3Count: ["h3_count"]
        case .h4Count: ["h4_count"]
        case .h5Count: ["h5_count"]
        case .h6Count: ["h6_count"]
        case .headingIssues: ["heading_issues"]
        case .schemaTypes: ["schema_types", "jsonld_errors", "status", "word_count"]
        }
    }
}

/// По чему сортирует таблица «Страницы»: колонка или своё поле обхода, по номеру в `CrawlConfig.customFields` (P-1066).
public enum PageSortKey: RawRepresentable, Hashable, Sendable {
    case column(PageColumn), field(Int)

    private static let prefix = "field."
    public init?(rawValue: String) {
        if rawValue.hasPrefix(Self.prefix) {
            guard let i = Int(rawValue.dropFirst(Self.prefix.count)) else { return nil }
            self = .field(i)
        } else {
            guard let column = PageColumn(rawValue: rawValue) else { return nil }
            self = .column(column)
        }
    }
    public var rawValue: String {
        switch self {
        case .column(let c): c.rawValue
        case .field(let i): Self.prefix + String(i)
        }
    }

    var sources: Set<String> {
        switch self {
        case .column(let c): c.sources
        case .field: ["custom_fields", "status", "word_count"]
        }
    }
}

public enum PageFilter: String, CaseIterable, Identifiable, Sendable {
    case all, ok, indexable, nonIndexable, redirects, errors, html, deep, orphans
    // Фильтры плиток «Обзора» (P-730-1): те же классы ответа, что в счётчиках обхода.
    case content, clientError, serverError, noResponse, blocked, notChecked, inSitemap
    case noTitle, titleLength, noDescription, descriptionLength, noCanonical, canonicalOther
    case noH1, multipleH1, headingIssues
    case withSchema, noSchema
    /// Свои поля (P-1066): хотя бы одно, а какое именно – `CrawlReader.order(field:)`.
    case fieldEmpty, fieldFilled

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "Все"
        case .ok: "Код 200"
        case .indexable: "Индексируемые"
        case .nonIndexable: "Неиндексируемые"
        case .redirects: "Редиректы"
        case .errors: "4xx, 5xx и нет ответа"
        case .content: "HTML с кодом 200"
        case .clientError: "Ошибки 4xx"
        case .serverError: "Ошибки 5xx"
        case .noResponse: "Нет ответа"
        case .blocked: "Закрыто в robots.txt"
        case .notChecked: "Не проверено (429)"
        case .inSitemap: "В sitemap"
        case .html: "Только HTML"
        case .deep: "Глубокие"
        case .orphans: "Без входящих"
        case .noTitle: "Нет title"
        case .titleLength: "Длина title вне порога"
        case .noDescription: "Нет description"
        case .descriptionLength: "Длина description вне порога"
        case .noCanonical: "Нет canonical"
        case .canonicalOther: "Canonical на другой URL"
        case .noH1: "Нет H1"
        case .multipleH1: "Несколько H1"
        case .headingIssues: "Проблемы заголовков"
        case .withSchema: "Есть микроразметка"
        case .noSchema: "Нет микроразметки"
        case .fieldEmpty: "Своё поле пустое"
        case .fieldFilled: "Своё поле заполнено"
        }
    }

    /// Подходит ли значение поля. Не посчитанное – ни пустое, ни заполненное.
    func matches(_ value: FieldValue) -> Bool { self == .fieldEmpty ? value.isEmpty : self == .fieldFilled && !value.isEmpty && !value.isStopped }

    var sources: Set<String> {
        switch self {
        case .all: []
        case .ok: ["status"]
        case .indexable, .nonIndexable: ["indexability", "status"]
        case .redirects, .errors, .clientError, .serverError, .noResponse, .notChecked: ["state", "status"]
        case .blocked: ["state", "robots_rule"]
        case .content: ["status", "word_count"]
        case .inSitemap: ["flags"]
        case .html: ["content_type"]
        case .deep: ["depth"]
        case .orphans: ["status", "word_count", "unique_inlinks"]
        case .noTitle, .titleLength: ["status", "word_count", "title_length"]
        case .noDescription, .descriptionLength: ["status", "word_count", "description_length"]
        case .noCanonical, .canonicalOther: PageColumn.canonicalState.sources
        case .noH1, .multipleH1: ["status", "word_count", "h1_count"]
        case .headingIssues: ["heading_issues"]
        case .withSchema, .noSchema: PageColumn.schemaTypes.sources
        case .fieldEmpty, .fieldFilled: PageSortKey.field(0).sources
        }
    }
}
