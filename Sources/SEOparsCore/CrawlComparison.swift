import Foundation

// Сравнение двух обходов одного сайта (P-1064): SPEC-2026-11-09.md, «Сравнение двух обходов». Оба файла только читаются.

/// Есть ли страница в обоих обходах. «Пропала» – обходчик её больше не нашёл, а не «удалена».
public enum CompareStatus: String, CaseIterable, Sendable {
    /// `merged` – после правил адрес «до» совпал с адресом другой страницы «до», которая и стала парой.
    case both, added, missing, merged

    public var title: String {
        switch self {
        case .both: "Есть в обоих"
        case .added: "Новая"
        case .missing: "Пропала"
        case .merged: "Склеилась"
        }
    }
}

/// Поля, изменения которых показываются. Вес и место – только справочно: при другом числе страниц они сдвигаются сами.
public enum CompareField: Int, CaseIterable, Sendable {
    case status, redirect, indexability, canonical, metaRobots, title, description, h1, words, text
    case depth, inlinks, uniqueInlinks, outInternal, outExternal
    /// Свои поля (P-1066), все вместе: в маске изменений на двадцать отдельных не хватило бы места.
    case customFields

    public var title: String {
        switch self {
        case .status: "Код"
        case .redirect: "Конечный адрес редиректа"
        case .indexability: "Индексируемость"
        case .canonical: "Canonical"
        case .metaRobots: "Meta robots"
        case .title: "Title"
        case .description: "Description"
        case .h1: "H1"
        case .words: "Слов"
        case .text: "Текст"
        case .depth: "Глубина"
        case .inlinks: "Входящие"
        case .uniqueInlinks: "Уникальные входящие"
        case .outInternal: "Исходящие внутренние"
        case .outExternal: "Исходящие внешние"
        case .customFields: "Свои поля"
        }
    }
}

/// Списки страниц: сначала готовые из спецификации, затем по статусу.
public enum CompareList: String, CaseIterable, Identifiable, Sendable {
    case newErrors, newRedirects, missingIndexable, becameNonIndexable, becameIndexable, titleChanged, descriptionChanged, h1Changed
    case different, added, missing, merged, changed, all

    public static let ready: [CompareList] = [.newErrors, .newRedirects, .missingIndexable, .becameNonIndexable, .becameIndexable, .titleChanged, .descriptionChanged, .h1Changed]
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .newErrors: "Новые 4xx и 5xx"
        case .newRedirects: "Новые редиректы"
        case .missingIndexable: "Пропали индексируемые"
        case .becameNonIndexable: "Перестали индексироваться"
        case .becameIndexable: "Стали индексироваться"
        case .titleChanged: "Изменился title"
        case .descriptionChanged: "Изменился description"
        case .h1Changed: "Изменился H1"
        case .different: "Все отличия"
        case .added: "Новые страницы"
        case .missing: "Пропавшие страницы"
        case .merged: "Склеились"
        case .changed: "Изменившиеся"
        case .all: "Все страницы"
        }
    }
    public var help: String {
        switch self {
        case .newErrors: "Страница отвечает 4xx или 5xx, а «до» не отвечала так или её не было. Код 429 сюда не входит: страница не проверена"
        case .newRedirects: "Страница отвечает 3xx, а «до» не была редиректом или её не было"
        case .missingIndexable: "Обходчик больше не нашёл страницу, а «до» она индексировалась"
        case .becameNonIndexable: "«До» индексировалась, теперь нет: noindex, canonical на другой адрес, robots.txt или нет ответа. Новые ошибки и редиректы – в своих списках"
        case .becameIndexable: "«До» не индексировалась, теперь индексируется"
        case .titleChanged, .descriptionChanged, .h1Changed: "Страницы с кодом 200 в обоих обходах, «было → стало»"
        case .different: "Новые, пропавшие, склеившиеся и изменившиеся страницы"
        case .added: "Страницы, которых «до» не было"
        case .missing: "Обходчик их больше не нашёл: удалены, без ссылок или не вошли в границы обхода. Код и входящие – «до»"
        case .merged: "Правила дали один адрес нескольким страницам «до». Парой стала та, чей адрес правила не меняли, остальные – здесь"
        case .changed: "Страницы из обоих обходов, у которых изменилось хотя бы одно поле"
        case .all: "Страницы обоих обходов"
        }
    }
    /// Список одного поля: в нём показывается только оно.
    public var field: CompareField? {
        switch self {
        case .titleChanged: .title
        case .descriptionChanged: .description
        case .h1Changed: .h1
        default: nil
        }
    }
}

/// Статус страницы в проверке.
public enum CompareIssueStatus: String, CaseIterable, Identifiable, Sendable {
    case appeared, added, fixed, missing

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .appeared: "Появилась в проблеме"
        case .added: "Новая с проблемой"
        case .fixed: "Ушла из проблемы"
        case .missing: "Пропала с проблемой"
        }
    }
    public var shortTitle: String {
        switch self {
        case .appeared: "Появилась"
        case .added: "Новая"
        case .fixed: "Ушла"
        case .missing: "Пропала"
        }
    }
    public var help: String {
        switch self {
        case .appeared: "Страница есть в обоих обходах, проблемы «до» не было"
        case .added: "Страницы «до» не было"
        case .fixed: "Страница есть в обоих обходах, проблемы больше нет – исправлено"
        case .missing: "Страницы больше нет: проблема не исправлена, а исчезла вместе со страницей"
        }
    }
}

/// Страница одного из обходов: то, что показывает сравнение.
public struct ComparePage: Sendable {
    public var id: Int32
    /// В читаемом виде.
    public var url: String
    public var state: PageState
    public var status: Int
    public var indexability: Indexability
    public var redirect: String
    public var canonical: String
    public var metaRobots: String
    /// nil – тега нет.
    public var title: String?, description: String?, h1: String?
    /// nil – HTML не разбирался.
    public var words: Int?
    public var depth: Int?
    public var inlinks: Int, uniqueInlinks: Int, outInternal: Int, outExternal: Int
    /// nil – страница не в графе ссылок.
    public var weight: Double?, weightRank: Int?
    /// Свои поля; пусто – у обходов их нет, они разные или страницу обошла версия старше.
    public var customFields: [(name: String, value: FieldValue)] = []

    public var statusText: String {
        switch state {
        case .blockedByRobots: "robots.txt"
        case .failed: "нет ответа"
        case .fetched: String(status)
        }
    }
    public var depthText: String { depth.map(String.init) ?? "–" }

    public func text(_ field: CompareField) -> String {
        func tag(_ s: String?) -> String { s.map { $0.isEmpty ? "(пусто)" : $0 } ?? "нет" }
        func some(_ s: String) -> String { s.isEmpty ? "нет" : s }
        return switch field {
        case .status: statusText
        case .redirect: some(redirect)
        case .indexability: indexability.title
        case .canonical: some(canonical)
        case .metaRobots: some(metaRobots)
        case .title: tag(title)
        case .description: tag(description)
        case .h1: tag(h1)
        case .words: words.map(String.init) ?? "–"
        case .text: ""
        case .depth: depthText
        case .inlinks: String(inlinks)
        case .uniqueInlinks: String(uniqueInlinks)
        case .outInternal: String(outInternal)
        case .outExternal: String(outExternal)
        case .customFields: customFields.map { "\($0.name): \(some($0.value.shown))" }.joined(separator: "; ")
        }
    }
}

/// Строка сравнения.
public struct CompareRow: Identifiable, Sendable {
    /// Страница «после» – её id, а та, что есть только «до», – `CrawlComparison.row(before:)`: номера у обходов свои.
    public var id: Int32
    public var status: CompareStatus
    public var before: ComparePage?
    public var after: ComparePage?
    /// Что изменилось. Пусто у страниц, которые есть только в одном обходе.
    public var changed: [CompareField] = []
    /// С какой страницей «после» склеилась.
    public var mergedInto = ""

    /// Страница «после», а если её нет – «до».
    public var page: ComparePage { (after ?? before)! }
    public var url: String { page.url }
    /// Адрес «до», если правила его изменили.
    public var urlBefore: String { status == .both && before!.url != after!.url ? before!.url : "" }

    /// «было → стало»; у текста – «изменился»: сам он в файле обхода не хранится.
    public func change(_ field: CompareField) -> String {
        // Только изменившиеся, каждое со своим названием.
        if field == .customFields {
            return zip(before?.customFields ?? [], after?.customFields ?? []).filter { $0.value.differs(from: $1.value) }
                .map { was, now in "\(now.name): \(was.value.isEmpty ? "нет" : was.value.shown) → \(now.value.isEmpty ? "нет" : now.value.shown)" }.joined(separator: "; ")
        }
        return field == .text ? "изменился" : "\(before?.text(field) ?? "") → \(after?.text(field) ?? "")"
    }
    /// Изменения одной строкой. `only` – список одного поля.
    public func changesText(only: CompareField? = nil) -> String {
        if let only { return changed.contains(only) ? change(only) : "" }
        if status == .merged { return "с \(mergedInto)" }
        return changed.map { $0 == .customFields ? change($0) : "\($0.title): \(change($0))" }.joined(separator: "; ")
    }
}

public enum CompareColumn: String, CaseIterable, Sendable { case url, page, status, inlinks, depth, weight }

/// Какие страницы показать и в каком порядке.
public struct CompareQuery: Hashable, Sendable {
    public var list = CompareList.different
    /// Только страницы с этим статусом в проверке.
    public var issue: IssueID?
    public var issueStatus = CompareIssueStatus.appeared
    /// Подстрока адреса.
    public var search = ""
    public var sort: [ColumnSort<CompareColumn>] = []

    public init(list: CompareList = .different, issue: IssueID? = nil, issueStatus: CompareIssueStatus = .appeared, search: String = "", sort: [ColumnSort<CompareColumn>] = []) {
        (self.list, self.issue, self.issueStatus, self.search, self.sort) = (list, issue, issueStatus, search, sort)
    }
}

/// Два обхода, сопоставленные по адресам. Страниц и адресов в памяти нет: на страницу – пара id, признаки и что изменилось, около 20 байт.
/// Строки, списки проверок и CSV читаются из обоих файлов запросами. Обращаться можно из нескольких потоков, но не из главного.
///
/// Файлы не меняются: пороги «после» считаются для «до» во временной базе (`StoreAnalyzer`, `preliminary`).
public final class CrawlComparison: @unchecked Sendable {
    public struct Options: Hashable, Sendable {
        /// Правила для адресов «до», по порядку: смена домена, http → https, новая структура.
        public var rules: [URLRewriteRule]
        public var lowercase: Bool
        /// Числа слов и ссылок показываются изменившимися, если разница больше этой доли от «до», %. Рабочий ориентир.
        public var percent: Int

        public init(rules: [URLRewriteRule] = [], lowercase: Bool = false, percent: Int = 10) {
            (self.rules, self.lowercase, self.percent) = (rules, lowercase, percent)
        }
        fileprivate var rewriter: URLRewriter? { URLRewriter(rules: rules, lowercase: lowercase, scope: nil) }

        /// Поле проверки «адрес до / после», тем же кодом. nil – введён не адрес.
        public func preview(_ address: String) -> (before: String, after: String, problem: String?)? {
            guard let before = URLNormalizer().normalize(Crawler.withScheme(address)) else { return nil }
            guard let rewriter else { return (before, before, nil) }
            let after = rewriter.rewrite(before)
            return (before, after, rewriter.takeProblems().first)
        }
    }

    /// Проверка в двух обходах.
    public struct IssueDiff: Sendable, Equatable {
        public var counts: [CompareIssueStatus: Int] = [:]
        /// Проблема есть только в одном обходе, а в другом о ней ничего не известно: там её не искали или страница не загрузилась.
        public var unknownBefore = 0, unknownAfter = 0
        /// Проблема есть только в одном обходе, но текст страницы в них посчитан по-разному.
        public var countedDifferently = 0

        public func count(_ s: CompareIssueStatus) -> Int { counts[s] ?? 0 }
        public var isEmpty: Bool { !isChanged && unknownBefore + unknownAfter + countedDifferently == 0 }
        public var isChanged: Bool { counts.values.contains { $0 > 0 } }

        /// Почему часть страниц не сравнивается: «нет данных «до»: 12 стр.». nil – сравниваются все.
        public var unknownText: String? {
            let parts = [("нет данных «до»", unknownBefore), ("нет данных «после»", unknownAfter), ("текст посчитан по-разному", countedDifferently)]
                .filter { $0.1 > 0 }.map { "\($0.0): \($0.1) стр." }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    public struct Setting: Sendable, Equatable { public var name: String, before: String, after: String }

    public struct Summary: Sendable {
        public var lists: [CompareList: Int] = [:]
        public var issues: [IssueID: IssueDiff] = [:]
        /// Отличия в настройках, из-за которых может отличаться и результат.
        public var settings: [Setting] = []
        /// Что ещё знать, читая сравнение: другой сайт, обход не закончен, чего в старом обходе нет.
        public var notes: [String] = []
        /// Какой из обходов не закончен: «Пропала» и проверки по графу тогда предварительные.
        public var isUnfinished = false

        public func count(_ list: CompareList) -> Int { lists[list] ?? 0 }
        public func diff(_ issue: IssueID) -> IssueDiff { issues[issue] ?? IssueDiff() }
        /// Проверки, где есть что показать, в порядке показа.
        public var changedIssues: [IssueID] { IssueID.allCases.filter { !diff($0).isEmpty } }
    }

    public let before: CrawlReader, after: CrawlReader
    public let options: Options
    public private(set) var summary = Summary()
    private let rewriter: URLRewriter?
    /// Свои поля обходов одни и те же (P-1066): иначе сравнивать не с чем.
    private let comparesFields: Bool
    private let old: Side, new: Side
    /// По id «после»: биты `CompareField` и `h1Spaces`.
    private let changes: Slots<UInt32>
    /// H1 отличается только пробелами, а собран разными версиями SEOpars.
    private static let h1Spaces: UInt32 = 1 << 31
    /// Все строки: страницы «после» по порядку id, затем те, что есть только «до».
    private let rows: [Int32]
    // Под `lock`: места значений для сортировки и соединения для порций строк.
    private let lock = NSLock()
    private var ranks: [CompareColumn: [Int32]] = [:]
    private var main: Connections?

    /// Строка страницы, которая есть только «до».
    public static func row(before id: Int32) -> Int32 { -1 - id }
    /// Обратное `row(before:)`; nil – строка страницы «после».
    public static func beforeId(_ row: Int32) -> Int32? { row < 0 ? -1 - row : nil }

    // MARK: - Расчёт

    /// Читает оба файла. Результаты анализа берутся готовые, а чего в файле нет – считается во временную базу.
    public static func make(before: URL, after: URL, options: Options = Options(), onStage: ((String) -> Void)? = nil) throws -> CrawlComparison {
        onStage?("Читаю обход «после»")
        let reader = try CrawlReader(CrawlResults.saved(in: after) ?? StoreAnalyzer.analyze(after, preliminary: true))
        return try make(before: before, after: reader, options: options, onStage: onStage)
    }

    /// `after` – открытый обход. Пороги для обоих берутся из него.
    public static func make(before file: URL, after: CrawlReader, options: Options = Options(), onStage: ((String) -> Void)? = nil) throws -> CrawlComparison {
        onStage?("Проверяю страницы обхода «до»")
        let thresholds = after.summary.thresholds
        let before = try CrawlReader(CrawlResults.saved(in: file, thresholds: thresholds) ?? StoreAnalyzer.analyze(file, thresholds: thresholds, preliminary: true))
        return try CrawlComparison(before, after, options) { onStage?($0) }
    }

    private init(_ before: CrawlReader, _ after: CrawlReader, _ options: Options, _ onStage: (String) -> Void) throws {
        onStage("Сопоставляю адреса")
        (self.before, self.after, self.options) = (before, after, options)
        let rewriter = options.rewriter
        self.rewriter = rewriter
        comparesFields = !after.config.customFields.isEmpty && CustomField.isSame(before.config.customFields, after.config.customFields)
        old = try Side(before) { url in rewriter?.rewrite(url) ?? url }
        new = try Side(after) { $0 }
        old.match(new)
        changes = Slots(new.marks.count, 0)
        rows = new.ids + old.ids.filter { [old] in old.partner[Int($0)] < 0 }.map(Self.row(before:))
        try Task.checkCancellation()
        onStage("Сравниваю страницы")
        try compareFields()
        try Task.checkCancellation()
        onStage("Сравниваю проверки")

        for list in CompareList.allCases { summary.lists[list] = rows.count { matches(list, $0) } }
        let issues = IssueID.allCases.filter { before.summary.count($0) + after.summary.count($0) > 0 }
        final class Found { var diffs: [(IssueID, IssueDiff)] = [] }
        let found = try Parallel.run(issues.count, threads: Self.threads, { (try Connections(self), Found()) }) { w, i in
            w.1.diffs.append((issues[i], try self.pages(issues[i], w.0) { _, _ in }))
        }
        summary.issues = Dictionary(uniqueKeysWithValues: found.flatMap(\.1.diffs))
        try describe()
    }

    /// С восемью потоками 500 тысяч страниц сравниваются за 2,0 с вместо 2,2, а памяти нужно на четверть больше.
    fileprivate static let threads = min(4, ProcessInfo.processInfo.activeProcessorCount)

    /// Соединение с обходом для одного потока. Сменились результаты анализа в файле – ошибка, а не смесь двух анализов.
    fileprivate static func connect(_ reader: CrawlReader) throws -> CrawlConnection {
        let c = CrawlConnection(try reader.results.reopen(), reader.context)
        try c.results.checkIsCurrent()
        // Обе таблицы читаются по порядку, большой кеш страниц файла не нужен, а соединений – по два на поток.
        try c.results.db.exec("PRAGMA cache_size = -500")
        return c
    }

    /// Соединения потока с обоими обходами.
    private final class Connections {
        let before, after: CrawlConnection
        init(_ c: CrawlComparison) throws { (before, after) = (try connect(c.before), try connect(c.after)) }
    }

    /// Признаки страницы, которых хватает спискам и проверкам.
    fileprivate struct Marks: OptionSet {
        var rawValue: UInt16
        static let page = Marks(rawValue: 1), content = Marks(rawValue: 2), indexable = Marks(rawValue: 4)
        /// Код 4xx или 5xx, кроме 429.
        static let error = Marks(rawValue: 8), redirect = Marks(rawValue: 16)
        /// 429: страница не проверена.
        static let unchecked = Marks(rawValue: 32)
        /// Нет ответа или закрыта в robots.txt.
        static let notLoaded = Marks(rawValue: 64)
        // Чего обходчик не записал: страницу обошла версия старше (`SchemaV2.addedColumns`). Только у страниц с контентом.
        /// Слова, хеш и первый H2 – по всему тексту страницы, а не по области контента (P-5).
        static let wholeText = Marks(rawValue: 256)
        /// Смешанный контент (P-747-12) и признаки ссылок `RelFlags` (P-12): их стали записывать вместе.
        static let noLinkMarks = Marks(rawValue: 512)
        static let noAnchors = Marks(rawValue: 1024), noSchema = Marks(rawValue: 2048)
        static let gaps: [Marks] = [.wholeText, .noLinkMarks, .noAnchors, .noSchema]
    }

    /// Страницы одного обхода. Всё – по id адреса.
    private final class Side: @unchecked Sendable {
        let reader: CrawlReader
        let marks: Slots<Marks>
        /// «До»: id пары «после», -1 – нет, меньше – склеилась с парой другой страницы (`-2 - id`). «После»: id пары «до» или -1.
        let partner: Slots<Int32>
        /// Страницы по порядку.
        let ids: [Int32]
        /// Каких данных нет хотя бы у одной страницы и у скольких.
        private(set) var gaps: [(gap: Marks, pages: Int)] = []
        private(set) var contentPages = 0
        /// Хеши адресов нужны только для сопоставления.
        private var hashes: Slots<UInt64>?
        /// Адреса, которые правила не изменили.
        private let unchanged: Slots<Bool>

        init(_ reader: CrawlReader, _ rewrite: @Sendable (String) -> String) throws {
            self.reader = reader
            let count = reader.context.lastURL + 1
            let (marks, hashes, unchanged) = (Slots(count, Marks()), Slots(count, UInt64(0)), Slots(count, true))
            let missing = reader.context.missing
            func isMissing(_ column: String) -> String { (missing.contains(column) ? "1" : "\(column) IS NULL") + " AS no_\(column)" }
            let sql = """
                SELECT metrics.id, url, state, status, indexability, word_count IS NOT NULL, \(isMissing("total_words")), \(isMissing("insecure_resources")), \(isMissing("anchor_ids")),
                \(isMissing("schema_types")) FROM metrics LEFT JOIN pages ON pages.id = metrics.id LEFT JOIN urls ON urls.id = metrics.id WHERE metrics.id >= ? AND metrics.id < ?
                """
            _ = try CrawlComparison.eachPart(of: reader) { c, range in
                try c.query(sql, [range.lowerBound, range.upperBound]) { r in
                    while try r.st.step() {
                        let id = r.st.int(0), url = r.st.string(1) ?? "", address = rewrite(url)
                        hashes[id] = UInt64(bitPattern: SchemaV2.key(address) ?? 0)
                        if address != url { unchanged[id] = false }
                        let status = r.st.int(3)
                        var m: Marks = .page
                        switch ResponseClass.of(state: r.st.string(2).flatMap(PageState.init(rawValue:)) ?? .failed, status: status) {
                        case .clientError, .serverError: m.insert(.error)
                        case .redirect: m.insert(.redirect)
                        case .notChecked: m.insert(.unchecked)
                        case .noResponse, .blockedByRobots: m.insert(.notLoaded)
                        case .ok, .other: break
                        }
                        if r.st.string(4) == Indexability.indexable.code { m.insert(.indexable) }
                        if status == 200, r.st.int(5) != 0 {
                            m.insert(.content)
                            for (column, gap) in [(6, Marks.wholeText), (7, .noLinkMarks), (8, .noAnchors), (9, .noSchema)] where r.st.int(Int32(column)) != 0 { m.insert(gap) }
                        }
                        marks[id] = m
                    }
                }
            }
            (self.marks, self.hashes, self.unchanged) = (marks, hashes, unchanged)
            partner = Slots(count, -1)
            ids = (0..<Int32(count)).filter { marks[Int($0)].contains(.page) }
            guard ids.count == reader.summary.pages else { throw StoreError(description: "Результаты анализа сменились, сравните обходы заново: \(reader.results.file.path)") }
            contentPages = ids.count { marks[Int($0)].contains(.content) }
            gaps = Marks.gaps.map { gap in (gap, ids.count { marks[Int($0)].contains(gap) }) }.filter { $0.1 > 0 }
        }

        func has(_ gap: Marks) -> Bool { gaps.contains { $0.gap == gap } }
        var hasOnlyWholeText: Bool { gaps.contains { $0.gap == .wholeText && $0.pages == contentPages } }

        /// Находит пары по хешам адресов: 64 бита, случайное совпадение на 500 тысячах страниц – порядка 10⁻⁸.
        func match(_ new: Side) {
            guard let mine = hashes, let theirs = new.hashes else { return }
            let sorted = new.ids.sorted { theirs[Int($0)] < theirs[Int($1)] }
            for id in ids {
                let hash = mine[Int(id)]
                var low = 0, high = sorted.count
                while low < high {
                    let mid = (low + high) / 2
                    if theirs[Int(sorted[mid])] < hash { low = mid + 1 } else { high = mid }
                }
                guard low < sorted.count, theirs[Int(sorted[low])] == hash else { continue }
                let page = sorted[low], taken = new.partner[Int(page)]
                // Пара – та, чей адрес правила не меняли, а если менялись все – первая по порядку обхода.
                if taken >= 0, !unchanged[Int(id)] || unchanged[Int(taken)] {
                    partner[Int(id)] = -2 - page
                    continue
                }
                if taken >= 0 { partner[Int(taken)] = -2 - page }
                partner[Int(id)] = page
                new.partner[Int(page)] = id
            }
            (hashes, new.hashes) = (nil, nil)
        }
    }

    /// Проход по страницам обхода кусками id, на всех потоках.
    @discardableResult
    private static func eachPart(of reader: CrawlReader, _ body: @Sendable (CrawlConnection, Range<Int>) throws -> Void) throws -> [CrawlConnection] {
        let last = reader.context.lastURL, size = max(500, last / 256 + 1)
        return try Parallel.run(last / size + 1, threads: threads, { try connect(reader) }) { try body($0, $1 * size..<($1 + 1) * size) }
    }

    // MARK: Поля

    /// Что изменилось у страниц из обоих обходов. Страницы «после» – подряд, пара каждой – по id.
    private func compareFields() throws {
        let sql = """
            SELECT metrics.id, state, status, indexability, canonical_target, depth, inlinks, unique_inlinks, out_internal, out_external, word_count, content_hash, meta_robots,
            title, description, h1, CASE WHEN status BETWEEN 300 AND 399 THEN (SELECT final_url FROM redirects WHERE redirects.id = metrics.id) END,
            \(comparesFields ? "custom_fields" : "NULL") FROM metrics LEFT JOIN pages ON pages.id = metrics.id WHERE
            """ + " "
        // В списке URL глубины нет, а входящие неполные.
        let hasDepth = before.summary.graph != nil && after.summary.graph != nil, percent = options.percent
        let hasInlinks = (before.summary.graph == nil) == (after.summary.graph == nil)
        let last = after.context.lastURL, size = max(500, last / 256 + 1)
        _ = try Parallel.run(last / size + 1, threads: Self.threads, { try Connections(self) }) { [old, new, changes, rewriter] c, i in
            try c.after.query(sql + "metrics.id >= ? AND metrics.id < ?", [i * size, (i + 1) * size]) { row in
                let a = row.st
                while try a.step() {
                    let id = a.int(0), pair = new.partner[id]
                    guard pair >= 0 else { continue }
                    try c.before.query(sql + "metrics.id = ?", [pair]) { row in
                        let b = row.st
                        guard try b.step() else { return }
                        var mask: UInt32 = 0
                        func check(_ f: CompareField, _ isChanged: Bool) { if isChanged { mask |= 1 << UInt32(f.rawValue) } }
                        func differ(_ column: Int32) -> Bool { !b.bytes(column).elementsEqual(a.bytes(column)) }
                        /// Число сместилось заметно, на долю от «до».
                        func moved(_ column: Int32) -> Bool { abs(a.int(column) - b.int(column)) * 100 > percent * max(1, b.int(column)) }

                        check(.status, differ(1) || a.int(2) != b.int(2))
                        check(.indexability, differ(3))
                        let (from, to) = (b.string(16) ?? "", a.string(16) ?? "")
                        check(.redirect, from != to && (from.isEmpty || rewriter?.rewrite(from) ?? from != to))
                        check(.depth, hasDepth && (a.isNull(5) != b.isNull(5) || a.int(5) != b.int(5)))
                        check(.inlinks, hasInlinks && moved(6))
                        check(.uniqueInlinks, hasInlinks && moved(7))

                        let (mb, ma) = (old.marks[Int(pair)], new.marks[id])
                        // У редиректа и ошибки содержимого нет: «title пропал» только повторило бы новый код.
                        if mb.contains(.content), ma.contains(.content) {
                            check(.outInternal, moved(8))
                            check(.outExternal, moved(9))
                            if self.hasSameText(mb, ma) {
                                check(.words, moved(10))
                                check(.text, differ(11))
                            }
                            // NULL – страницу обошла версия без своих полей: что в них было, неизвестно.
                            if !b.isNull(17), !a.isNull(17), differ(17) {
                                func values(_ s: Statement) throws -> [FieldValue] { try c.after.decoder.decode([FieldValue].self, from: s.data(17) ?? Data()) }
                                check(.customFields, zip(try values(b), try values(a)).contains { $0.differs(from: $1) })
                            }
                            check(.metaRobots, differ(12))
                            check(.title, differ(13))
                            check(.description, differ(14))
                            if differ(15) {
                                // До 0.14 слова соседних тегов склеивались (P-747-21): «Чай<br>улун» – «Чайулун».
                                func letters(_ s: Statement) -> [Character] { (s.string(15) ?? "").filter { !$0.isWhitespace } }
                                if mb.contains(.wholeText) != ma.contains(.wholeText), letters(b) == letters(a) { mask |= Self.h1Spaces } else { check(.h1, true) }
                            }
                            switch (b.isNull(4) ? nil : b.int(4), a.isNull(4) ? nil : a.int(4)) {
                            case (nil, nil): break
                            case let (x?, y?) where x == Int(pair) && y == id: break
                            case let (x?, y?):
                                let from = try c.before.url(Int32(x))
                                check(.canonical, rewriter?.rewrite(from) ?? from != (try c.after.url(Int32(y))))
                            default: check(.canonical, true)
                            }
                        }
                        changes[id] = mask
                    }
                }
            }
        }
    }

    /// Слова, хеш и первый H2 посчитаны по одному и тому же тексту: оба по всей странице или с одним списком исключений.
    private func hasSameText(_ before: Marks, _ after: Marks) -> Bool {
        before.contains(.wholeText) || after.contains(.wholeText) ? before.contains(.wholeText) && after.contains(.wholeText) : hasSameExclusion
    }
    private var hasSameExclusion: Bool { Self.names(before.config.contentExclusion) == Self.names(after.config.contentExclusion) }
    private static func names(_ e: ContentExclusion) -> Set<String> { Set(ContentExclusion(list: e.summary).summary.split(separator: ", ").map { $0.lowercased() }) }

    // MARK: Списки

    private func matches(_ list: CompareList, _ row: Int32) -> Bool {
        if let id = Self.beforeId(row) {
            let isMissing = old.partner[Int(id)] == -1
            switch list {
            case .all, .different: return true
            case .missing: return isMissing
            case .merged: return !isMissing
            case .missingIndexable: return isMissing && old.marks[Int(id)].contains(.indexable)
            default: return false
            }
        }
        let now = new.marks[Int(row)], pair = new.partner[Int(row)], mask = changes[Int(row)] & ~Self.h1Spaces
        let was = pair < 0 ? nil : old.marks[Int(pair)]
        switch list {
        case .all: return true
        case .different: return was == nil || mask != 0
        case .changed: return mask != 0
        case .added: return was == nil
        case .missing, .merged, .missingIndexable: return false
        case .newErrors: return now.contains(.error) && was?.contains(.error) != true
        case .newRedirects: return now.contains(.redirect) && was?.contains(.redirect) != true
        case .becameNonIndexable: return was?.contains(.indexable) == true && now.isDisjoint(with: [.indexable, .error, .redirect, .unchecked])
        case .becameIndexable: return was.map { $0.isDisjoint(with: [.indexable, .unchecked]) } == true && now.contains(.indexable)
        case .titleChanged, .descriptionChanged, .h1Changed: return mask & (1 << UInt32(list.field!.rawValue)) != 0
        }
    }

    // MARK: Проверки

    /// Страницы проверки по статусам. `visit` получает строки статуса по порядку id. Склеившиеся не участвуют: они в своём списке.
    /// Списки читаются курсором и в памяти не лежат: на шаблонном сайте в одной проверке бывают все страницы.
    private func pages(_ issue: IssueID, _ c: Connections, _ visit: (CompareIssueStatus, Int32) throws -> Void) throws -> IssueDiff {
        var diff = IssueDiff()
        func found(_ status: CompareIssueStatus, _ row: Int32) throws {
            diff.counts[status, default: 0] += 1
            try visit(status, row)
        }
        func each(_ c: CrawlConnection, _ body: (Int32) throws -> Void) throws {
            try c.query("SELECT page FROM issues WHERE issue = ? ORDER BY page", [issue.rawValue]) { r in while try r.st.step() { try body(Int32(r.st.int(0))) } }
        }
        // По id «после»: 1 – проблема была у пары, 2 – есть у самой страницы.
        let has = Slots(new.marks.count, UInt8(0))
        try each(c.before) { id in
            let page = old.partner[Int(id)]
            if page >= 0 { has[Int(page)] |= 1 } else if page == -1 { try found(.missing, Self.row(before: id)) }
        }
        try each(c.after) { id in
            has[Int(id)] |= 2
            let pair = new.partner[Int(id)]
            if pair < 0 { return try found(.added, id) }
            guard has[Int(id)] & 1 == 0 else { return }
            switch doubt(issue, in: old, pair, other: id) {
            case .noData: diff.unknownBefore += 1
            case .countedDifferently: diff.countedDifferently += 1
            case nil: try found(.appeared, id)
            }
        }
        for page in new.ids where has[Int(page)] == 1 {
            switch doubt(issue, in: new, page, other: new.partner[Int(page)]) {
            case .noData: diff.unknownAfter += 1
            case .countedDifferently: diff.countedDifferently += 1
            case nil: try found(.fixed, page)
            }
        }
        return diff
    }

    /// Проверки, которым загружать страницу не нужно.
    private static let knownWithoutPage: Set<IssueID> = Set(IssueID.allCases.filter { $0.group == .responses }).subtracting([.metaRefresh, .nonHTMLContentType])
        .union([.blockedByRobots, .nonIndexableInSitemap, .inMultipleSitemaps])
    private static let sitemapIssues: Set<IssueID> = [.notInSitemap, .nonIndexableInSitemap, .inMultipleSitemaps, .orphanPages]
    private static let textIssues: Set<IssueID> = [.lowWordCount, .h2Missing, .h2Duplicate, .duplicateContent, .nearDuplicateContent]
    /// Ответ зависит и от других страниц: хватит одной без данных, чтобы он был неполным.
    private static let sharedIssues: Set<IssueID> = [.h2Duplicate, .duplicateContent, .nearDuplicateContent, .brokenAnchors]
    private static let h1Issues: Set<IssueID> = [.h1EqualsTitle, .h1TooLong, .h1Duplicate]

    /// Почему нельзя верить, что проблемы нет.
    private enum Doubt { case noData, countedDifferently }

    /// Проблемы у страницы `id` в обходе `side` нет, а у её пары `other` есть. Проверка молчит и когда данных для неё не записано: тогда это не
    /// «появилась» и не «исправлена». nil – ответу можно верить.
    private func doubt(_ issue: IssueID, in side: Side, _ id: Int32, other: Int32) -> Doubt? {
        if Self.sitemapIssues.contains(issue), side.reader.summary.source.sitemap == 0 { return .noData }
        // В списке URL цели ссылок и остальные страницы не загружаются: битых ссылок, дублей и сирот там не видно.
        if issue.needsFullCrawl, side.reader.summary.graph == nil, (side === old ? new : old).reader.summary.graph != nil { return .noData }
        let m = side.marks[Int(id)]
        if m.contains(.unchecked) { return issue == .rateLimited429 ? nil : .noData }
        if m.contains(.notLoaded) { return Self.knownWithoutPage.contains(issue) ? nil : .noData }
        guard m.contains(.content) else { return nil }
        if Self.textIssues.contains(issue) {
            // У общих проверок способ должен быть один на все страницы обоих обходов.
            let isSame = Self.sharedIssues.contains(issue) && (old.has(.wholeText) || new.has(.wholeText)) ? old.hasOnlyWholeText && new.hasOnlyWholeText
                : hasSameText(m, (side === old ? new : old).marks[Int(other)])
            return isSame ? nil : .countedDifferently
        }
        for gap in [Marks.noLinkMarks, .noAnchors, .noSchema] where Self.gapIssues(gap)!.1.contains(issue) {
            return m.contains(gap) || Self.sharedIssues.contains(issue) && side.has(gap) ? .noData : nil
        }
        // H1 собран по-разному: длина, дубли и совпадение с title – тоже.
        return Self.h1Issues.contains(issue) && changes[Int(side === old ? other : id)] & Self.h1Spaces != 0 ? .countedDifferently : nil
    }

    // MARK: Предупреждения

    private func describe() throws {
        let from = before.startURL, to = after.startURL, start = rewriter?.rewrite(from) ?? from
        func host(_ url: String) -> String { CrawlScope.host(of: url).map { Punycode.decodeHost($0) } ?? "" }
        var notes: [String] = []
        if !from.isEmpty, !to.isEmpty, !Self.isSameSite(start, to) { notes.append("Обходы разных сайтов: \(host(from)) и \(host(to)).") }
        if rows.count > new.ids.count, new.ids.allSatisfy({ new.partner[Int($0)] < 0 }), !new.ids.isEmpty {
            notes.append("Ни одна страница не совпала. Если сайт переехал или сменил структуру, задайте правила для адресов «до»"
                + (Self.suggestedRule(from: from, to: to).map { ", например «\($0.pattern)» → «\($0.replacement)»" } ?? "") + ".")
        }
        notes += (rewriter?.takeProblems() ?? [])
        for (name, side) in [("до", old), ("после", new)] {
            let store = try CrawlStore.open(at: side.reader.results.file, readOnly: true), queued = try store.queueCount()
            guard try queued > 0 || store.state().isActive else { continue }
            summary.isUnfinished = true
            notes.append("Обход «\(name)» не закончен: обойдено \(side.ids.count), в очереди \(queued). "
                + "\(name == "до" ? "«Новая»" : "«Пропала»") и проверки по ссылкам и дублям – предварительно.")
        }
        let (was, now) = (before.config.thresholds, after.summary.thresholds)
        if was != now {
            let changed = IssueID.allCases.filter { $0.title(was) != $0.title(now) }.map { "«\($0.title(now))»" }
            notes.append("Пороги проверок у обходов разные, для обоих взяты из «после»: числа проблем «до» могут не совпасть с теми, что видны в нём самом."
                + (changed.isEmpty ? "" : " Отличаются: \(changed.joined(separator: ", "))."))
        }
        if !comparesFields, !before.config.customFields.isEmpty, !after.config.customFields.isEmpty {
            notes.append("Свои поля у обходов заданы по-разному и поэтому не сравниваются.")
        }
        notes += gapNotes()
        summary.notes = notes
        summary.settings = Self.differences(before.config, after.config, start: (start, to), comparesText: !old.has(.wholeText) && !new.has(.wholeText))
    }

    private func gapNotes() -> [String] {
        func pages(_ n: Int, _ side: Side) -> String { n == side.contentPages ? "" : " у \(n) из \(side.contentPages) страниц" }
        func way(_ side: Side) -> String {
            let whole = "по всему тексту страницы"
            guard let gap = side.gaps.first(where: { $0.gap == .wholeText }) else {
                let list = side.reader.config.contentExclusion.summary
                return list.isEmpty ? whole : "без \(list)"
            }
            return whole + pages(gap.pages, side) + ", SEOpars 0.13 или старше"
        }
        var notes: [String] = []
        if old.has(.wholeText) != new.has(.wholeText) || !old.has(.wholeText) && !hasSameExclusion {
            notes.append("Текст посчитан по-разному: «до» – \(way(old)); «после» – \(way(new)). Число слов, «Текст», мало слов, полные и почти дубли, «Нет H2» и повторы H2 у таких страниц не сравниваются.")
        }
        if old.has(.wholeText) != new.has(.wholeText) {
            notes.append("До 0.14 слова соседних тегов в H1 и анкорах склеивались («Чай<br>улун» – «Чайулун»): H1 сравнивается без учёта пробелов, а проверки анкоров могут немного отличаться.")
        }
        for (name, side) in [("до", old), ("после", new)] {
            for (gap, n) in side.gaps {
                guard let (what, issues) = Self.gapIssues(gap) else { continue }
                // В другом обходе таких проблем нет – и сравнивать нечего.
                guard issues.contains(where: { let d = summary.diff($0); return (side === old ? d.unknownBefore : d.unknownAfter) > 0 }) else { continue }
                notes.append("В обходе «\(name)» нет данных\(pages(n, side)): \(what). Версия SEOpars, которой он сделан, этого не записывала, поэтому проверки не сравниваются.")
            }
            let hasSitemap = side.reader.summary.source.sitemap > 0, other = side === old ? new : old
            if !hasSitemap, other.reader.summary.source.sitemap > 0 { notes.append("В обходе «\(name)» нет sitemap: проверки по нему не сравниваются.") }
            if side.reader.summary.graph == nil, other.reader.summary.graph != nil {
                notes.append("Обход «\(name)» – по списку URL: глубина, входящие, вес и проверки, которым нужен весь сайт (дубли, битые ссылки, сироты), не сравниваются.")
            }
        }
        return notes
    }

    /// Проверки, которые без этих данных молчат, и как их назвать. nil – о тексте своя строка.
    private static func gapIssues(_ gap: Marks) -> (String, [IssueID])? {
        switch gap {
        case .noLinkMarks: ("смешанный контент, ссылки без протокола и «_blank» без noopener", [.mixedContent, .protocolRelativeLinks, .blankWithoutNoopener])
        case .noAnchors: ("битые якоря", [.brokenAnchors])
        case .noSchema: ("микроразметка", [.jsonLDInvalid, .schemaFieldMissing])
        default: nil
        }
    }

    /// Отличия настроек, влияющие на результат. Скорости здесь нет, о порогах – отдельная строка: они для обоих из «после».
    static func differences(_ b: CrawlConfig, _ a: CrawlConfig, start: (before: String, after: String), comparesText: Bool) -> [Setting] {
        var out: [Setting] = []
        func add(_ name: String, _ value: (CrawlConfig) -> String) {
            let (x, y) = (value(b), value(a))
            if x != y { out.append(Setting(name: name, before: x, after: y)) }
        }
        func list(_ items: [String]) -> String { items.isEmpty ? "нет" : items.joined(separator: ", ") }
        func yes(_ v: Bool) -> String { v ? "да" : "нет" }
        add("Режим") { $0.mode.title }
        if b.mode == .list, a.mode == .list, b.listURLs != a.listURLs {
            out.append(Setting(name: "Список URL", before: "\(b.listURLs.count) адресов", after: "\(a.listURLs.count) адресов" + (b.listURLs.count == a.listURLs.count ? ", другие" : "")))
        }
        if b.mode == .spider, a.mode == .spider {
            if start.before != start.after, !start.before.isEmpty, !start.after.isEmpty {
                out.append(Setting(name: "Стартовый адрес", before: URLNormalizer.display(start.before), after: URLNormalizer.display(start.after)))
            }
            add("Границы") { $0.scope.title }
            add("Предел глубины") { $0.maxDepth == 0 ? "нет" : String($0.maxDepth) }
        }
        add("User-Agent") { $0.userAgentPreset == .custom ? $0.userAgent : $0.userAgentPreset.title }
        add("Запреты robots.txt") { $0.respectRobots ? "соблюдались" : "не соблюдались" }
        add("Sitemap") { !$0.useSitemap ? "не читался" : ($0.sitemapURL.isEmpty ? "из robots.txt" : $0.sitemapURL) + ($0.crawlSitemapURLs ? "" : ", адреса из него не обходились") }
        add("Только адреса по правилам") { list($0.includePatterns) }
        add("Без адресов по правилам") { list($0.excludePatterns) }
        add("Игнорируемые параметры") { list($0.ignoredParams.sorted()) }
        // У правил и заголовков свои id: одинаковые по смыслу они были бы не равны.
        add("Переписывание адресов") { list($0.rewriteRules.map(\.summary) + ($0.lowercaseURLs ? ["нижний регистр"] : [])) }
        add("Свои поля") { list($0.customFields.map(\.summary)) }
        add("Не загружались файлы") { list($0.skipExtensions.sorted()) }
        add("Предел размера страницы") { "\($0.maxBodyBytes / 1024 / 1024) МБ" }
        add("Тайм-аут") { "\($0.timeoutSeconds) с" }
        add("Вход по паролю") { $0.login.isEmpty ? "без входа" : "логин \($0.login)" }
        add("Свои заголовки") { list($0.customHeaders.map(\.name).sorted()) }
        add("Cookie") { yes($0.acceptCookies) }
        // Старый обход считал весь текст, что бы ни стояло в настройках: о нём – отдельная строка.
        if comparesText, names(b.contentExclusion) != names(a.contentExclusion) { add("Не считалось текстом") { list([$0.contentExclusion.summary].filter { !$0.isEmpty }) } }
        return out
    }

    /// Тот же хост, с `www.` или без.
    public static func isSameSite(_ a: String, _ b: String) -> Bool {
        func host(_ url: String) -> String? { URLNormalizer().normalize(Crawler.withScheme(url)).flatMap(CrawlScope.host).map(CrawlScope.baseHost) }
        return host(a) == host(b)
    }

    /// Правило, которое сводит сайты с разными адресами: «https://старый.ru» → «https://новый.ru». nil – начало адресов то же.
    public static func suggestedRule(from: String, to: String) -> URLRewriteRule? {
        func origin(_ url: String) -> String? { URLNormalizer().normalize(Crawler.withScheme(url)).flatMap(CrawlScope.origin) }
        guard let old = origin(from), let new = origin(to), old != new else { return nil }
        // «/» в регулярке экранировать незачем, а читать «https:\/\/» труднее.
        let pattern = NSRegularExpression.escapedPattern(for: old).replacingOccurrences(of: "\\/", with: "/")
        return URLRewriteRule(pattern: "^\(pattern)/", replacement: NSRegularExpression.escapedTemplate(for: new) + "/")
    }

    // MARK: - Чтение

    /// Строки сравнения под фильтр, поиск и сортировку. Без сортировки – страницы «после» по порядку обхода, затем те, что есть только «до».
    public func order(_ q: CompareQuery) throws -> [Int32] {
        var masks: [(Int) -> Bool] = [{ self.matches(q.list, self.rows[$0]) }]
        if let issue = q.issue {
            var found: Set<Int32> = []
            _ = try pages(issue, Connections(self)) { if $0 == q.issueStatus { found.insert($1) } }
            masks.append { [found] in found.contains(self.rows[$0]) }
        }
        let text = CrawlReader.normalized(q.search)
        if !text.isEmpty {
            let found = try values { URLNormalizer.display($0.string("url") ?? "").lowercased().contains(text) }
            masks.append { found[$0] }
        }
        let order = SortRanks.order(rows.count, by: try q.sort.map { (try ranks($0.column), $0.descending) })
        return order.compactMap { i in masks.allSatisfy { $0(Int(i)) } ? rows[Int(i)] : nil }
    }

    /// Значение каждой строки, по порядку `rows`: у пары – страница «после».
    private func values<T: Sendable>(_ value: @escaping @Sendable (NamedRow) throws -> T) throws -> [T] {
        func read(_ side: Side) throws -> [T] {
            let lock = NSLock()
            nonisolated(unsafe) var parts: [(Int, [T])] = []
            try Self.eachPart(of: side.reader) { c, range in
                var part: [T] = []
                try c.each("""
                    SELECT url, status, depth, unique_inlinks, weight, weight_rank FROM metrics LEFT JOIN pages ON pages.id = metrics.id LEFT JOIN urls ON urls.id = metrics.id
                    WHERE metrics.id >= ? AND metrics.id < ? ORDER BY metrics.id
                    """, [range.lowerBound, range.upperBound]) { part.append(try value($0)) }
                lock.withLock { parts.append((range.lowerBound, part)) }
            }
            return parts.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
        let was = rows.count > new.ids.count ? try read(old) : []
        return try read(new) + zip(old.ids, was).filter { old.partner[Int($0.0)] < 0 }.map(\.1)
    }

    private func ranks(_ column: CompareColumn) throws -> [Int32] {
        if let known = lock.withLock({ ranks[column] }) { return known }
        let made: [Int32]
        switch column {
        case .url: made = SortRanks.of(try values { URLNormalizer.display($0.string("url") ?? "") })
        case .page: made = SortRanks.of(rows.map { Double(CompareStatus.allCases.firstIndex(of: status($0))!) })
        case .status: made = SortRanks.of(try values { Double($0.int("status") ?? 0) })
        case .inlinks: made = SortRanks.of(try values { Double($0.int("unique_inlinks") ?? 0) })
        case .depth: made = SortRanks.of(try values { Double($0.int("depth") ?? -1) })
        case .weight: made = SortRanks.of(try values { $0.int("weight_rank") == nil ? -1 : $0.double("weight") })
        }
        lock.withLock { ranks[column] = made }
        return made
    }

    private func status(_ row: Int32) -> CompareStatus {
        if let id = Self.beforeId(row) { return old.partner[Int(id)] == -1 ? .missing : .merged }
        return new.partner[Int(row)] < 0 ? .added : .both
    }

    /// Строки таблицы в том же порядке.
    public func rows(_ ids: some Sequence<Int32>) throws -> [CompareRow] {
        try lock.withLock {
            let c = try main ?? Connections(self)
            main = c
            return try ids.compactMap { try row($0, c) }
        }
    }

    private func row(_ id: Int32, _ c: Connections) throws -> CompareRow? {
        let status = status(id)
        if let page = Self.beforeId(id) {
            guard let was = try self.page(page, c.before) else { return nil }
            var row = CompareRow(id: id, status: status, before: was)
            if status == .merged { row.mergedInto = URLNormalizer.display(try c.after.url(-2 - old.partner[Int(page)])) }
            return row
        }
        guard let now = try self.page(id, c.after) else { return nil }
        guard status == .both else { return CompareRow(id: id, status: status, after: now) }
        let mask = changes[Int(id)]
        return CompareRow(id: id, status: status, before: try self.page(new.partner[Int(id)], c.before), after: now,
                          changed: CompareField.allCases.filter { mask & (1 << UInt32($0.rawValue)) != 0 })
    }

    private func page(_ id: Int32, _ c: CrawlConnection) throws -> ComparePage? {
        let fields = comparesFields ? after.config.customFields : []
        return try c.first("""
            SELECT url, state, status, indexability, (SELECT u.url FROM urls u WHERE u.id = canonical_target) AS canonical_url, meta_robots, title, description, h1, word_count, depth,
            inlinks, unique_inlinks, out_internal, out_external, weight, weight_rank, (SELECT final_url FROM redirects WHERE redirects.id = metrics.id) AS final_url,
            \(comparesFields ? "custom_fields" : "NULL AS custom_fields")
            FROM metrics LEFT JOIN pages ON pages.id = metrics.id LEFT JOIN urls ON urls.id = metrics.id WHERE metrics.id = ?
            """, [id]) { r in
            func shown(_ name: String) -> String { r.string(name).map(URLNormalizer.display) ?? "" }
            let status = r.int("status") ?? 0, robots = try r.data("meta_robots").map { try c.decoder.decode([String].self, from: $0) } ?? []
            let values = try r.data("custom_fields").map { try c.decoder.decode([FieldValue].self, from: $0) } ?? []
            return ComparePage(
                id: id, url: shown("url"), state: r.string("state").flatMap(PageState.init(rawValue:)) ?? .failed, status: status,
                indexability: Indexability(code: r.string("indexability") ?? "", status: status), redirect: shown("final_url"), canonical: shown("canonical_url"),
                metaRobots: robots.joined(separator: "; "), title: r.string("title"), description: r.string("description"), h1: r.string("h1"), words: r.int("word_count"),
                depth: r.int("depth"), inlinks: r.int("inlinks") ?? 0, uniqueInlinks: r.int("unique_inlinks") ?? 0, outInternal: r.int("out_internal") ?? 0,
                outExternal: r.int("out_external") ?? 0, weight: r.int("weight_rank") == nil ? nil : r.double("weight"), weightRank: r.int("weight_rank"),
                customFields: zip(fields, values).map { ($0.title, $1) })
        }
    }

    // MARK: - CSV

    public static let pagesFile = "compare-pages.csv", issuesFile = "compare-issues.csv"

    /// Обе таблицы в папку.
    public func writeAll(to directory: URL, delimiter: CSVDelimiter = .semicolon) throws {
        try writePages(to: directory.appendingPathComponent(Self.pagesFile), delimiter: delimiter)
        try writeIssues(to: directory.appendingPathComponent(Self.issuesFile), delimiter: delimiter)
    }

    /// Страницы под `query`, по умолчанию – все, у которых есть отличия.
    public func writePages(_ query: CompareQuery = CompareQuery(), to url: URL, delimiter: CSVDelimiter = .semicolon) throws {
        let c = try Connections(self)
        try CSVWriter.write(columns: Self.columns(withFields: comparesFields), delimiter: delimiter, to: url) { write in
            for id in try order(query) { if let r = try row(id, c) { try write(r) } }
        }
    }

    private static func columns(withFields: Bool) -> [CSVColumn<CompareRow>] {
        @Sendable func number(_ page: ComparePage?, _ value: (ComparePage) -> Int) -> String { page.map { String(value($0)) } ?? "" }
        @Sendable func weight(_ page: ComparePage?, _ d: CSVDelimiter) -> String { page?.weight.map { d.decimal(WeightScale.average.format($0, pages: 0)) } ?? "" }
        return [
            .init("URL") { $0.url }, .init("URL до") { $0.urlBefore }, .init("Статус") { $0.status.title + ($0.status == .merged ? " с \($0.mergedInto)" : "") },
            .init("Код до") { $0.before?.statusText ?? "" }, .init("Код после") { $0.after?.statusText ?? "" },
            .init("Уникальные входящие до") { number($0.before, \.uniqueInlinks) }, .init("Уникальные входящие после") { number($0.after, \.uniqueInlinks) },
            .init("Что изменилось") { $0.changed.map(\.title).joined(separator: ", ") },
        ] + CompareField.allCases.filter { withFields || $0 != .customFields }.map { field in .init(field.title) { $0.changed.contains(field) ? $0.change(field) : "" } } + [
            .init("Вес до", byDelimiter: { weight($0.before, $1) }), .init("Вес после", byDelimiter: { weight($0.after, $1) }),
            .init("Место до") { $0.before?.weightRank.map(String.init) ?? "" }, .init("Место после") { $0.after?.weightRank.map(String.init) ?? "" },
        ]
    }

    /// Проверка, статус, адрес. Проверка без данных в одном из обходов – строкой без адреса.
    public func writeIssues(to url: URL, delimiter: CSVDelimiter = .semicolon) throws {
        struct Line { var issue: String, severity: String, status: String, url: String }
        let columns: [CSVColumn<Line>] = [.init("Проблема") { $0.issue }, .init("Важность") { $0.severity }, .init("Статус") { $0.status }, .init("URL") { $0.url }]
        let c = try Connections(self), t = after.summary.thresholds
        try CSVWriter.write(columns: columns, delimiter: delimiter, to: url) { write in
            for issue in summary.changedIssues {
                let title = issue.title(t), severity = issue.severity.title
                let diff = try pages(issue, c) { status, row in
                    let address = try Self.beforeId(row).map(c.before.url) ?? c.after.url(row)
                    try write(Line(issue: title, severity: severity, status: status.title, url: URLNormalizer.display(address)))
                }
                if let unknown = diff.unknownText { try write(Line(issue: title, severity: severity, status: "Не сравнивается: \(unknown)", url: "")) }
            }
        }
    }
}
