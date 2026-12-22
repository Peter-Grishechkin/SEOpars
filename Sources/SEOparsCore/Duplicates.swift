/// С какими страницами совпали текст, title, description, H1, первый H2 или адрес (P-747-27). Собирается по ключам, которые обходчик записал в `pages`,
/// и отметкам анализа: 12–16 байт на страницу с дублем.
struct DuplicateGroups: Sendable {
    /// Страница с дублем: ключ и уникальные входящие.
    struct Row { var key: Int64, inlinks: Int32, id: Int32 }

    /// Страницы по возрастанию id и номер группы каждой.
    private let ids: [Int32], groupOf: [Int32]
    /// Группы подряд, внутри – от страницы, на которую больше всего ссылок. `starts` – начало каждой группы и конец последней.
    private let members: [Int32], starts: [Int32]

    /// `rows` – по возрастанию id.
    init(_ rows: [Row]) {
        ids = rows.map(\.id)
        let order = rows.indices.sorted { a, b in
            let (x, y) = (rows[a], rows[b])
            return x.key != y.key ? x.key < y.key : x.inlinks != y.inlinks ? x.inlinks > y.inlinks : x.id < y.id
        }
        var groupOf = [Int32](repeating: 0, count: rows.count), starts: [Int32] = []
        for (n, i) in order.enumerated() {
            if n == 0 || rows[order[n - 1]].key != rows[i].key { starts.append(Int32(n)) }
            groupOf[i] = Int32(starts.count - 1)
        }
        self.groupOf = groupOf
        self.starts = starts + [Int32(rows.count)]
        members = order.map { rows[$0].id }
    }

    /// Номер группы; nil – дубля у страницы нет.
    func group(of id: Int32) -> Int? {
        var low = 0, high = ids.count
        while low < high {
            let mid = (low + high) / 2
            if ids[mid] < id { low = mid + 1 } else { high = mid }
        }
        return low < ids.count && ids[low] == id ? Int(groupOf[low]) : nil
    }

    /// Все страницы группы.
    func pages(_ group: Int) -> ArraySlice<Int32> { members[Int(starts[group])..<Int(starts[group + 1])] }

    /// Самая заметная страница из таких же, кроме неё самой, и сколько их всего вместе с ней.
    func twin(of id: Int32) -> (page: Int32, total: Int)? {
        guard let all = group(of: id).map(pages), let other = all.prefix(2).first(where: { $0 != id }) else { return nil }
        return (other, all.count)
    }
}

extension DuplicateGroups {
    /// По обходу в памяти – образец для тестов: группы ищутся по самим значениям, а не по ключам.
    init(_ data: CrawlData, _ analysis: CrawlAnalysis, _ issue: IssueID) {
        var numbers: [String: Int64] = [:], rows: [Row] = []
        for id in (analysis.issues[issue] ?? []).sorted() {
            guard let p = data.page(id), let h = p.html else { continue }
            let value = switch issue {
            case .titleDuplicate: CrawlAnalyzer.key(h.title)
            case .descriptionDuplicate: CrawlAnalyzer.key(h.description)
            case .h1Duplicate: CrawlAnalyzer.key(h.h1s.first)
            case .h2Duplicate: CrawlAnalyzer.key(h.firstH2)
            case .duplicateContent: h.contentHash
            default: CrawlAnalyzer.variantKey(p.url)
            }
            let key = numbers[value ?? ""] ?? Int64(numbers.count)
            numbers[value ?? ""] = key
            rows.append(.init(key: key, inlinks: Int32(analysis.metrics[id]?.uniqueInlinks ?? 0), id: id))
        }
        self.init(rows)
    }
}

extension IssueID {
    /// У проверок на повторы: ключ в `pages`, отметка анализа и как назвать то, что совпало.
    var duplicate: (key: String, flag: PageFlags, name: String)? {
        switch self {
        case .titleDuplicate: ("title_key", .titleDuplicate, "Title")
        case .descriptionDuplicate: ("description_key", .descriptionDuplicate, "Description")
        case .h1Duplicate: ("h1_key", .h1Duplicate, "H1")
        case .h2Duplicate: ("h2_key", .h2Duplicate, "Первый H2")
        case .duplicateContent: ("content_hash", .contentDuplicate, "Текст")
        case .urlVariantDuplicate: ("url_key", .urlDuplicate, "Адрес")
        default: nil
        }
    }
}

extension CrawlReader {
    /// Проход по страницам на всех ядрах, один на проверку: дальше ответ – двоичным поиском.
    func duplicates(_ issue: IssueID) throws -> DuplicateGroups {
        try scanLock.withLock {
            if let known = duplicateGroups[issue] { return known }
            guard let (key, flag, _) = issue.duplicate else { return DuplicateGroups([]) }
            let made = DuplicateGroups(try collect(upTo: context.lastURL) { c, range, out in
                try c.pages([key, "flags", "unique_inlinks"], range.lowerBound, range.upperBound) { p in
                    guard PageFlags(rawValue: UInt32(p.r.int("flags") ?? 0)).contains(flag) else { return }
                    let value = issue == .duplicateContent ? Int64(bitPattern: NearDuplicateSearch.hash(p.r.string(key) ?? "")) : Int64(p.r.int(key) ?? 0)
                    out.append(.init(key: value, inlinks: Int32(p.r.int("unique_inlinks") ?? 0), id: p.id))
                }
            })
            duplicateGroups[issue] = made
            return made
        }
    }

    /// Повторы страницы для инспектора: «Title», «как у https://…, всего одинаковых: 4». Отдельно от `page`: в первый раз на большом обходе это проход по нему.
    public func duplicateNotes(_ page: PageDetails) throws -> [(name: String, text: String)] {
        let issues = page.metrics.issues.filter { $0.duplicate != nil }
        for i in issues { _ = try duplicates(i) }
        return try short { c in
            let details = c.issueDetails()
            return try issues.compactMap { i in try details.details(i, page: page.page.id).map { (i.duplicate!.name, $0) } }
        }
    }
}
