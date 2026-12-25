import Foundation

// Сравнение двух обходов одного сайта (P-1064): docs/SPEC-2026-11-09.md, «Сравнение двух обходов». Оба файла только читаются.

/// Есть ли страница в обоих обходах. «Пропала» – обходчик её больше не нашёл, а не «удалена».
enum CompareStatus: String, CaseIterable, Sendable {
    /// `merged` – после правил адрес «до» совпал с адресом другой страницы «до», которая и стала парой.
    case both, added, missing, merged

    var title: String {
        switch self {
        case .both: "Есть в обоих"
        case .added: "Новая"
        case .missing: "Пропала"
        case .merged: "Склеилась"
        }
    }
}

/// Поля, изменения которых показываются. Вес и место – только справочно: при другом числе страниц они сдвигаются сами.
enum CompareField: Int, CaseIterable, Sendable {
    case status, redirect, indexability, canonical, metaRobots, title, description, h1, words, text
    case depth, inlinks, uniqueInlinks, outInternal, outExternal
    /// Свои поля (P-1066), все вместе: в маске изменений на двадцать отдельных не хватило бы места.
    case customFields

    var title: String {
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
public enum CompareList: String, CaseIterable, Sendable {
    case newErrors, newRedirects, missingIndexable, becameNonIndexable, becameIndexable, titleChanged, descriptionChanged, h1Changed
    case different, added, missing, merged, changed, all

    public static let ready: [CompareList] = [.newErrors, .newRedirects, .missingIndexable, .becameNonIndexable, .becameIndexable, .titleChanged, .descriptionChanged, .h1Changed]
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
    /// Поле, которым отличаются страницы списка.
    var field: CompareField? {
        switch self {
        case .titleChanged: .title
        case .descriptionChanged: .description
        case .h1Changed: .h1
        default: nil
        }
    }
}

/// Статус страницы в проверке.
public enum CompareIssueStatus: String, CaseIterable, Sendable {
    case appeared, added, fixed, missing

    public var title: String {
        switch self {
        case .appeared: "Появилась в проблеме"
        case .added: "Новая с проблемой"
        case .fixed: "Ушла из проблемы"
        case .missing: "Пропала с проблемой"
        }
    }
}

/// Страница одного из обходов: то, что показывает сравнение.
struct ComparePage: Sendable {
    var id: Int32
    /// В читаемом виде.
    var url: String
    var state: PageState
    var status: Int
    var indexability: Indexability
    var redirect: String
    var canonical: String
    var metaRobots: String
    /// nil – тега нет.
    var title: String?, description: String?, h1: String?
    /// nil – HTML не разбирался.
    var words: Int?
    var depth: Int?
    var inlinks: Int, uniqueInlinks: Int, outInternal: Int, outExternal: Int
    /// nil – страница не в графе ссылок.
    var weight: Double?, weightRank: Int?
    /// Свои поля; пусто – у обходов их нет, они разные или страницу обошла версия старше.
    var customFields: [(name: String, value: FieldValue)] = []

    var statusText: String {
        switch state {
        case .blockedByRobots: "robots.txt"
        case .failed: "нет ответа"
        case .fetched: String(status)
        }
    }
    var depthText: String { depth.map(String.init) ?? "–" }

    func text(_ field: CompareField) -> String {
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
struct CompareRow: Identifiable, Sendable {
    /// Страница «после» – её id, а та, что есть только «до», – `CrawlComparison.row(before:)`: номера у обходов свои.
    var id: Int32
    var status: CompareStatus
    var before: ComparePage?
    var after: ComparePage?
    /// Что изменилось. Пусто у страниц, которые есть только в одном обходе.
    var changed: [CompareField] = []
    /// С какой страницей «после» склеилась.
    var mergedInto = ""

    /// Страница «после», а если её нет – «до».
    var page: ComparePage { (after ?? before)! }
    var url: String { page.url }
    /// Адрес «до», если правила его изменили.
    var urlBefore: String { status == .both && before!.url != after!.url ? before!.url : "" }

    /// «было → стало»; у текста – «изменился»: сам он в файле обхода не хранится.
    func change(_ field: CompareField) -> String {
        // Только изменившиеся, каждое со своим названием.
        if field == .customFields {
            return zip(before?.customFields ?? [], after?.customFields ?? []).filter { $0.value.differs(from: $1.value) }
                .map { was, now in "\(now.name): \(was.value.isEmpty ? "нет" : was.value.shown) → \(now.value.isEmpty ? "нет" : now.value.shown)" }.joined(separator: "; ")
        }
        return field == .text ? "изменился" : "\(before?.text(field) ?? "") → \(after?.text(field) ?? "")"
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
    /// Есть хоть одна такая пара страниц: без них проверкам закрытые страницы не мешают.
    private let anyRulesDiffer: Bool, anyLinksDiffer: Bool
    /// По id «после»: биты `CompareField` и `h1Spaces`.
    private let changes: Slots<UInt32>
    /// H1 отличается только пробелами, а собран разными версиями SEOpars.
    private static let h1Spaces: UInt32 = 1 << 31
    /// Все строки: страницы «после» по порядку id, затем те, что есть только «до».
    let rows: [Int32]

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
        (anyRulesDiffer, anyLinksDiffer) = (new.hasPair(in: old, where: Self.rulesDiffer), new.hasPair(in: old, where: Self.linksDiffer))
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
        let c = try reader.separate()
        try c.results.checkIsCurrent()
        // Обе таблицы читаются по порядку, большой кеш страниц файла не нужен, а соединений – по два на поток.
        try c.results.db.exec("PRAGMA cache_size = -500")
        return c
    }

    /// Соединения потока с обоими обходами.
    final class Connections {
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
        static let failed = Marks(rawValue: 64)
        /// Закрыта в robots.txt, загружалась она или нет.
        static let closed = Marks(rawValue: 128)
        /// Закрыта и не загружалась: ни кода ответа, ни ссылок не знаем.
        static let skipped = Marks(rawValue: 4096)
        /// Закрыта ли, неизвестно: обход игнорировал robots.txt или не получил его с хоста этой страницы.
        static let rulesUnknown = Marks(rawValue: 8192)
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
            let ignoresRobots = reader.config.robotsMode == .ignore, failures = reader.context.robotsFailures
            func isMissing(_ column: String) -> String { (missing.contains(column) ? "1" : "\(column) IS NULL") + " AS no_\(column)" }
            let sql = """
                SELECT metrics.id, url, state, status, indexability, word_count IS NOT NULL, \(isMissing("total_words")), \(isMissing("insecure_resources")), \(isMissing("anchor_ids")),
                \(isMissing("schema_types")) FROM metrics LEFT JOIN pages ON pages.id = metrics.id LEFT JOIN urls ON urls.id = metrics.id WHERE metrics.id >= ? AND metrics.id < ?
                """
            _ = try Parallel.run(ids: count - 1, threads: CrawlComparison.threads, { try CrawlComparison.connect(reader) }) { c, range in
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
                        case .noResponse: m.insert(.failed)
                        case .blockedByRobots: m.insert(.skipped)
                        case .ok, .other: break
                        }
                        switch r.st.string(4) {
                        case Indexability.indexable.code: m.insert(.indexable)
                        case Indexability.blockedByRobots.code: m.insert(.closed)
                        default: break
                        }
                        if !m.contains(.closed), ignoresRobots || !failures.isEmpty && failures[CrawlScope.origin(of: url) ?? ""] != nil { m.insert(.rulesUnknown) }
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
        /// Признаки пары страницы в обходе `other`; nil – пары нет.
        func pair(_ id: Int32, in other: Side) -> Marks? { partner[Int(id)] < 0 ? nil : other.marks[Int(partner[Int(id)])] }
        func hasPair(in other: Side, where rule: (Marks, Marks) -> Bool) -> Bool { ids.contains { id in pair(id, in: other).map { rule(marks[Int(id)], $0) } ?? false } }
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
        _ = try Parallel.run(ids: after.context.lastURL, threads: Self.threads, { try Connections(self) }) { [old, new, changes, rewriter] c, ids in
            try c.after.query(sql + "metrics.id >= ? AND metrics.id < ?", [ids.lowerBound, ids.upperBound]) { row in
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

    func matches(_ list: CompareList, _ row: Int32) -> Bool {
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
        let hasSameRules = was.map { !Self.rulesDiffer($0, now) } ?? true
        switch list {
        case .all: return true
        case .different: return was == nil || mask != 0
        case .changed: return mask != 0
        case .added: return was == nil
        case .missing, .merged, .missingIndexable: return false
        case .newErrors: return now.contains(.error) && was?.isDisjoint(with: [.error, .skipped]) != false
        case .newRedirects: return now.contains(.redirect) && was?.isDisjoint(with: [.redirect, .skipped]) != false
        case .becameNonIndexable: return hasSameRules && was?.contains(.indexable) == true && now.isDisjoint(with: [.indexable, .error, .redirect, .unchecked])
        case .becameIndexable: return hasSameRules && was.map { $0.isDisjoint(with: [.indexable, .unchecked]) } == true && now.contains(.indexable)
        case .titleChanged, .descriptionChanged, .h1Changed: return mask & (1 << UInt32(list.field!.rawValue)) != 0
        }
    }

    // MARK: Проверки

    /// Страницы проверки по статусам. `visit` получает строки статуса по порядку id. Склеившиеся не участвуют: они в своём списке.
    /// Списки читаются курсором и в памяти не лежат: на шаблонном сайте в одной проверке бывают все страницы.
    func pages(_ issue: IssueID, _ c: Connections, _ visit: (CompareIssueStatus, Int32) throws -> Void) throws -> IssueDiff {
        var diff = IssueDiff()
        func found(_ status: CompareIssueStatus, _ row: Int32) throws {
            diff.counts[status, default: 0] += 1
            try visit(status, row)
        }
        func each(_ c: CrawlConnection, _ body: (Int32) throws -> Void) throws {
            try c.query("SELECT page FROM issues WHERE issue = ? ORDER BY page", [issue.rawValue]) { r in while try r.st.step() { try body(Int32(r.st.int(0))) } }
        }
        let isUnexplained = try unexplained(issue, c)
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
            switch try isUnexplained(old, pair, id) ? .noData : doubt(issue, in: old, pair, other: id) {
            case .noData: diff.unknownBefore += 1
            case .countedDifferently: diff.countedDifferently += 1
            case nil: try found(.appeared, id)
            }
        }
        for page in new.ids where has[Int(page)] == 1 {
            let pair = new.partner[Int(page)]
            switch try isUnexplained(new, page, pair) ? .noData : doubt(issue, in: new, page, other: pair) {
            case .noData: diff.unknownAfter += 1
            case .countedDifferently: diff.countedDifferently += 1
            case nil: try found(.fixed, page)
            }
        }
        return diff
    }

    /// Проверки, которым загружать страницу не нужно.
    private static let knownWithoutPage: Set<IssueID> = [.blockedByRobots, .nonIndexableInSitemap, .inMultipleSitemaps]
    /// Нет ответа – тоже ответ: кода 404 у страницы больше нет.
    private static let knownWithoutAnswer = knownWithoutPage.union(IssueID.allCases.filter { $0.group == .responses }).subtracting([.metaRefresh, .nonHTMLContentType])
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
        if m.contains(.failed) { return Self.knownWithoutAnswer.contains(issue) ? nil : .noData }
        if m.contains(.skipped) { return Self.knownWithoutPage.contains(issue) ? nil : .noData }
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

    // MARK: Запреты robots.txt

    /// Страница закрыта в одном обходе, а другой о запретах не знает: индексируемость не сравнить.
    private static func rulesDiffer(_ a: Marks, _ b: Marks) -> Bool { a.contains(.closed) && b.contains(.rulesUnknown) || a.contains(.rulesUnknown) && b.contains(.closed) }

    /// Страницу не загрузил только один обход, и дело в режиме, а не в снятом запрете: её ссылок в нём нет.
    private static func linksDiffer(_ a: Marks, _ b: Marks) -> Bool {
        a.contains(.skipped) != b.contains(.skipped) && !a.isDisjoint(with: [.closed, .rulesUnknown]) && !b.isDisjoint(with: [.closed, .rulesUnknown])
    }

    /// Проверки, которые смотрят на индексируемость самой страницы. Повторы – тоже (`IssueID.duplicate`).
    private static let indexabilityIssues: Set<IssueID> = [.blockedByRobots, .noindex, .canonicalOther, .nonIndexableInSitemap, .notInSitemap,
                                                           .orphanPages, .deepPages, .fewInlinks, .nofollowInlinksOnly, .nonIndexableInlinksOnly]
    private static let inlinkIssues: Set<IssueID> = [.orphanPages, .fewInlinks, .nofollowInlinksOnly, .nonIndexableInlinksOnly]

    /// Проверки, где дело в ответе страницы, на которую ведёт ссылка, и какой он тогда. nil – цель одна.
    private static func targetCause(_ issue: IssueID) -> (kinds: [LinkKind], target: Marks?)? {
        switch issue {
        case .brokenInternalLinks: ([.anchor, .image], [.error, .failed])
        case .linksToRedirects: ([.anchor, .image], .redirect)
        case .hreflangTargetNon200: ([.hreflang], [.error, .redirect, .failed])
        case .canonicalToNon200: ([.canonical], nil)
        case .redirectChain, .redirectLoop: ([.redirect], nil)
        default: nil
        }
    }

    /// Проблема есть только в одном обходе, а причина – закрытая страница, о которой другой обход не знает: без неё проблемы не было бы и здесь. Тогда это не
    /// «появилась» и не «ушла», а «нет данных». Есть и другая причина – ответу можно верить. Спрашивают об обходе `side`, где проблемы у страницы `id` нет,
    /// `other` – её пара с проблемой.
    private func unexplained(_ issue: IssueID, _ c: Connections) throws -> (_ side: Side, _ id: Int32, _ other: Int32) throws -> Bool {
        let near = issue == .nearDuplicateContent && after.summary.thresholds.nearDuplicateIndexableOnly
        let isOwn = anyRulesDiffer && (near || issue.duplicate != nil || Self.indexabilityIssues.contains(issue))
        func other(_ side: Side) -> Side { side === old ? new : old }
        func connection(_ side: Side) -> CrawlConnection { side === old ? c.before : c.after }
        /// О странице `page` обхода с проблемой `source` другой обход знает меньше.
        func isHidden(_ page: Int32, _ source: Side) -> Bool {
            let marks = source.marks[Int(page)]
            guard let twin = source.pair(page, in: other(source)) else { return false }
            if issue.duplicate != nil || near || issue == .canonicalToNon200 { return Self.rulesDiffer(marks, twin) }
            return twin.contains(.skipped) && !marks.contains(.skipped)
        }
        // Страницы с проблемой, у которых есть ссылка на скрытую цель, а где виноватых может быть несколько – ссылка на другую виноватую.
        var linked: [(isHidden: Bool, pages: Set<Int32>)?] = [nil, nil]
        if let (kinds, target) = Self.targetCause(issue) {
            let sql = "SELECT source FROM links WHERE target = ? AND kind IN (\(kinds.map { String($0.rawValue) }.joined(separator: ", ")))"
            linked = try [old, new].map { source in
                let hidden = source.ids.filter { isHidden($0, source) }
                if hidden.isEmpty { return nil }
                var pages: Set<Int32> = []
                for id in target.map({ t in source.ids.filter { !source.marks[Int($0)].isDisjoint(with: t) && !isHidden($0, source) } }) ?? hidden {
                    try connection(source).query(sql, [id]) { r in while try r.st.step() { pages.insert(Int32(r.st.int(0))) } }
                }
                return (target == nil, pages)
            }
        }
        // Виновата ли цель, по её ответу не видно: у битого якоря смотрим на её якоря, у hreflang – на её ссылки. Только у страниц, о которых спросили.
        let asksTargets = issue == .brokenAnchors || issue == .hreflangNoReturn
        let hasHidden = [old, new].map { source in asksTargets && source.ids.contains { isHidden($0, source) } }
        /// Проблема есть и из-за цели, которую знают оба обхода.
        func hasKnownCause(_ page: Int32, _ source: Side) throws -> Bool {
            let c = connection(source)
            if issue == .brokenAnchors {
                guard let links = try c.first("SELECT fragment_links FROM pages WHERE id = ?", [page], { r in r.data("fragment_links") }) else { return false }
                return try c.anchors.get().hasBroken(links) { !isHidden($0, source) }
            }
            // «+» – искать среди ссылок цели, а не среди всех ссылок на страницу: на главную их сотни тысяч.
            return try c.query("""
                SELECT target FROM links WHERE source = ?1 AND kind = \(LinkKind.hreflang.rawValue) AND target != ?1
                AND NOT EXISTS (SELECT 1 FROM links AS back WHERE back.source = links.target AND +back.target = ?1 AND back.kind = \(LinkKind.hreflang.rawValue))
                """, [page]) { r in
                while try r.st.step() {
                    let target = Int32(r.st.int(0))
                    if source.marks[Int(target)].contains(.content), !isHidden(target, source) { return true }
                }
                return false
            }
        }
        /// На страницу ссылается та, чьих ссылок или индексируемости не знает один из обходов.
        func hasHiddenInlink(_ page: Int32, _ side: Side) throws -> Bool {
            var found = false
            try connection(side).query("SELECT source FROM links WHERE target = ? AND kind IN (\(LinkKind.anchor.rawValue), \(LinkKind.image.rawValue))", [page]) { r in
                while try !found && r.st.step() {
                    let from = Int32(r.st.int(0))
                    guard let twin = side.pair(from, in: other(side)) else { continue }
                    found = Self.linksDiffer(side.marks[Int(from)], twin) || issue == .nonIndexableInlinksOnly && Self.rulesDiffer(side.marks[Int(from)], twin)
                }
            }
            return found
        }
        return { [self] side, id, pair in
            let source = other(side)
            if isOwn, Self.rulesDiffer(side.marks[Int(id)], source.marks[Int(pair)]) { return true }
            if let (isHidden, pages) = linked[source === old ? 0 : 1] { return pages.contains(pair) == isHidden }
            if hasHidden[source === old ? 0 : 1] { return try !hasKnownCause(pair, source) }
            if anyRulesDiffer, issue.duplicate != nil {
                let groups = try source.reader.duplicates(issue)
                return groups.group(of: pair).map { !groups.pages($0).contains { $0 != pair && !isHidden($0, source) } } ?? false
            }
            // Почти дубли ищутся и среди закрытых – тогда мешает только то, что страница не загружена.
            if issue == .nearDuplicateContent, near ? anyRulesDiffer : anyLinksDiffer { return isHidden(Int32(try connection(source).count("SELECT near_page FROM metrics WHERE id = ?", [pair])), source) }
            // Глубина зависит от всего пути, а не от одной ссылки.
            if anyLinksDiffer, issue == .deepPages { return true }
            guard Self.inlinkIssues.contains(issue), anyLinksDiffer || anyRulesDiffer && issue == .nonIndexableInlinksOnly else { return false }
            return try hasHiddenInlink(pair, source) || hasHiddenInlink(id, side)
        }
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
            guard let queued = try CrawlStore.open(at: side.reader.results.file, readOnly: true).unfinishedQueue() else { continue }
            notes.append(queued == 0 ? "Обход «\(name)» не начат: страниц нет." : "Обход «\(name)» не закончен: обойдено \(side.ids.count), в очереди \(queued). "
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
            // Обход, который запреты игнорировал, виден по настройкам.
            if side.reader.config.robotsMode != .ignore, let note = side.reader.context.robotsNote { notes.append("В обходе «\(name)» \(note): какие страницы в нём закрыты, известно не о всех.") }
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
        if b.mode == .list, a.mode == .list, b.listURLs != a.listURLs {
            out.append(Setting(name: "Список URL", before: "\(b.listURLs.count) адресов", after: "\(a.listURLs.count) адресов" + (b.listURLs.count == a.listURLs.count ? ", другие" : "")))
        }
        if b.mode == .spider, a.mode == .spider, start.before != start.after, !start.before.isEmpty, !start.after.isEmpty {
            out.append(Setting(name: "Стартовый адрес", before: URLNormalizer.display(start.before), after: URLNormalizer.display(start.after)))
        }
        // О сбое robots.txt – отдельная строка в предупреждениях: это не настройка.
        let after = Dictionary(uniqueKeysWithValues: a.settingLines().map { ($0.name, $0.value) })
        for line in b.settingLines() {
            // Строки нет – в этом режиме настройка не действует.
            guard let value = after[line.name], value != line.value else { continue }
            // Старый обход считал весь текст, что бы ни стояло в настройках: о нём – тоже отдельная строка.
            if line.name == SettingLine.content, !comparesText || names(b.contentExclusion) == names(a.contentExclusion) { continue }
            out.append(Setting(name: line.name, before: line.value, after: value))
        }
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

    private func status(_ row: Int32) -> CompareStatus {
        if let id = Self.beforeId(row) { return old.partner[Int(id)] == -1 ? .missing : .merged }
        return new.partner[Int(row)] < 0 ? .added : .both
    }

    func row(_ id: Int32, _ c: Connections) throws -> CompareRow? {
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

    /// Обе таблицы в папку. Нет её – создаётся.
    public func writeAll(to directory: URL, delimiter: CSVDelimiter = .semicolon) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try writePages(to: directory.appendingPathComponent(Self.pagesFile), delimiter: delimiter)
        try writeIssues(to: directory.appendingPathComponent(Self.issuesFile), delimiter: delimiter)
    }

    /// Страницы, у которых есть отличия.
    public func writePages(to url: URL, delimiter: CSVDelimiter = .semicolon) throws {
        let c = try Connections(self)
        try CSVWriter.write(columns: Self.columns(withFields: comparesFields), delimiter: delimiter, to: url) { write in
            for id in rows where matches(.different, id) { if let r = try row(id, c) { try write(r) } }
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
