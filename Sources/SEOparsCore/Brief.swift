import Foundation

// ТЗ по найденным проблемам (P-1063): Markdown для тех, кто будет исправлять. Решения – SPEC-2026-11-09.md, «Кнопка «Подготовить ТЗ»».
// Тексты проверок – IssueHelp.swift.

/// Кому ТЗ.
public enum BriefAudience: String, CaseIterable, Identifiable, Sendable {
    case all, developer, content

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .all: "Всем"
        case .developer: "Программисту"
        case .content: "Контент-менеджеру"
        }
    }

    public func includes(_ issue: IssueID) -> Bool { self == .all || self == issue.audience }
}

extension IssueID {
    /// Кто исправляет: `.developer` или `.content`. Делится по группам, спорное правит человек в готовом ТЗ (SPEC, п. 2).
    /// Отрисовка скриптами и ресурсы по http – в группе «Контент», но правит их программист.
    public var audience: BriefAudience {
        if self == .jsRenderedContent || self == .mixedContent { return .developer }
        return switch group {
        case .responses, .indexing, .markup, .schema, .hreflang, .urls, .links: .developer
        case .title, .description, .h1, .headings, .content: .content
        }
    }

    /// Что попадает в ТЗ, пока человек не выбрал другое: ошибки и предупреждения.
    public var isInBriefByDefault: Bool { severity != .notice }
}

extension CrawlExport {
    /// Сколько адресов проблемы – в самом тексте. Рабочий ориентир.
    static let briefAddresses = 50

    /// ТЗ одним текстом, для буфера обмена. Проблемы без находок пропускаются.
    public func brief(_ issues: some Collection<IssueID>) throws -> String {
        try brief(issues) { _, ids in "И ещё страниц: \(ids.count - Self.briefAddresses). Здесь только первые \(Self.briefAddresses), полный список – по запросу." }
    }

    /// ТЗ в файл `url`, а рядом – CSV с полным списком страниц у проблем, где их больше, чем помещается в текст. Возвращает имена этих CSV.
    /// Чужое не перезаписывает: файл с таким именем уже есть – ошибка, и ничего не записано.
    @discardableResult
    public func writeBrief(_ issues: some Collection<IssueID>, to url: URL) throws -> [String] {
        let folder = url.deletingLastPathComponent(), manager = FileManager.default
        func file(_ issue: IssueID) -> URL { folder.appendingPathComponent("issue-\(issue.rawValue).csv") }
        let long = issues.filter { reader.summary.count($0) > Self.briefAddresses }
        if let taken = ([url] + long.map(file)).first(where: { manager.fileExists(atPath: $0.path) }) {
            throw StoreError(description: "Файл уже есть: \(taken.path). Для ТЗ выберите новую папку")
        }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var written: [URL] = []
        do {
            let text = try brief(issues) { issue, ids in
                let csv = file(issue)
                written.append(csv)
                try writeIssue(issue, ids: ids, to: csv)
                let name = csv.lastPathComponent
                return "И ещё страниц: \(ids.count - Self.briefAddresses). Полный список – в файле [\(name)](\(name))."
            }
            written.append(url)
            try Data(text.utf8).write(to: url)
        } catch {
            for file in written { try? manager.removeItem(at: file) }
            throw error
        }
        return written.dropLast().map(\.lastPathComponent)
    }

    /// `rest` – строка под первыми адресами, когда поместились не все; `ids` – страницы проблемы целиком, по убыванию входящих.
    private func brief(_ issues: some Collection<IssueID>, rest: (IssueID, [Int32]) throws -> String) throws -> String {
        let t = reader.context.thresholds, summary = reader.summary
        let found = IssueID.allCases.filter { issues.contains($0) && summary.count($0) > 0 }
        let parts = [BriefAudience.developer, .content].map { who in
            (who, issues: found.filter(who.includes).sorted { ($0.severity, -summary.count($0)) < ($1.severity, -summary.count($1)) })
        }.filter { !$0.issues.isEmpty }
        let store = try CrawlStore.open(at: reader.results.file, readOnly: true), queued = try store.queueCount()
        let isUnfinished = try queued > 0 || store.state().isActive

        var out = try header(parts.map(\.0), date: store.createdAt(), queued: isUnfinished ? queued : nil)
        if parts.isEmpty { out.append("Проблем не найдено.") }
        var number = 0
        try snapshot { c in
            let details = c.issueDetails()
            for (who, issues) in parts {
                out.append("## \(who.title)")
                for issue in issues {
                    try Task.checkCancellation()
                    number += 1
                    let title = BriefText.prose(issue.title(t))
                    out.append("### \(number). \(title)")
                    out.append("**\(issue.severity.title) · страниц: \(summary.count(issue))**"
                        + (isUnfinished && issue.needsFullCrawl ? "\n\n*Предварительно: обход не закончен, и после него число может измениться.*" : ""))
                    out.append("**Что не так.** " + BriefText.prose(issue.problem))
                    out.append("**Как исправить.** " + BriefText.prose(issue.fix))
                    if issue.hasThreshold { out.append("Порог – рабочий ориентир, а не норма Яндекса или Google.") }
                    out.append("**Готово, когда** " + (issue.mayBeIntended
                        ? "по каждой странице подтверждено, что так задумано, или исправлено."
                        : "повторный обход SEOpars с теми же настройками не находит этих страниц в проверке «\(title)»."))

                    let ids = try reader.order(issue: issue, sort: [ColumnSort(.uniqueInlinks, descending: true)])
                    var rows = try ids.prefix(Self.briefAddresses).compactMap { id in try c.pageRow(id).map { (url: $0.url, value: try c.value(issue, $0, details)) } }
                    // «Индексируется» у каждой страницы ничего не добавляет, а рядом с «noindex» у соседней – да.
                    if rows.allSatisfy({ $0.value == Indexability.indexable.title }) { rows = rows.map { ($0.url, "") } }
                    let values = rows.map { BriefText.value($0.value, origin: reader.origin) }
                    let what = issue.valueTitle
                    // «Самая похожая страница» посреди строки – со строчной, «Title», «H1» и «Content-Type» – как есть.
                    let isRussian = what.unicodeScalars.first.map { ("А"..."Я").contains($0) } ?? false
                    let hasLengths = [.title, .description].contains(issue.group) || [.h1TooLong, .h2TooLong, .h2Duplicate, .imagesLongAlt].contains(issue)
                    out.append("**Страницы**" + (values.contains { !$0.isEmpty }
                        ? ", после адреса – \(isRussian ? what.prefix(1).lowercased() + what.dropFirst() : what)" + (hasLengths ? ", в скобках – длина" : "") : "") + ":")
                    out.append(rows.indices.map { i in
                        "\(i + 1). \(BriefText.link(rows[i].url, origin: reader.origin))" + (values[i].isEmpty ? "" : (values[i].hasPrefix("→") ? " " : " – ") + values[i])
                    }.joined(separator: "\n"))
                    if ids.count > Self.briefAddresses { out.append(try rest(issue, ids)) }
                }
            }
        }
        return out.joined(separator: "\n\n") + "\n"
    }

    /// `queued` – сколько адресов ждут обхода; nil – обход закончен.
    private func header(_ parts: [BriefAudience], date: Date, queued: Int?) -> [String] {
        let config = reader.config, start = URLNormalizer.display(reader.startURL)
        let site = CrawlScope.host(of: reader.startURL).map { Punycode.decodeHost($0) }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "dd.MM.yyyy"
        func rules(_ patterns: [String]) -> String { patterns.map(BriefText.code).joined(separator: ", ") }

        var lines: [String] = []
        if config.mode == .list { lines.append("Проверен список адресов: \(config.listURLs.count)") } else { lines.append("Сайт: \(BriefText.link(start))") }
        lines.append("Дата обхода: \(day.string(from: date))")
        lines.append("Обойдено страниц: \(reader.summary.pages)")
        if config.maxDepth > 0 { lines.append("Предел глубины: \(config.maxDepth)") }
        if !config.includePatterns.isEmpty { lines.append("Только адреса по правилам: \(rules(config.includePatterns))") }
        if !config.excludePatterns.isEmpty { lines.append("Без адресов по правилам: \(rules(config.excludePatterns))") }
        lines.append("Запреты robots.txt: \(config.respectRobots ? "соблюдались" : "не соблюдались")")
        lines.append("User-Agent: \(BriefText.code(config.userAgent))")
        lines.append("Чем проверяли: SEOpars \(UserAgentPreset.version), программа для проверки сайтов")
        if parts.count > 1 { lines += parts.map { "\($0 == .developer ? "Исполнитель, программист" : "Исполнитель, контент-менеджер"):" } } else { lines.append("Исполнитель:") }
        lines.append("Срок:")

        var out = ["# ТЗ" + (site.map { " для сайта \(BriefText.escape($0))" } ?? "")]
        if let queued { out.append("**Обход не закончен: обойдено \(reader.summary.pages), в очереди \(queued).** Проверены не все страницы, проблем может оказаться больше.") }
        out.append(lines.map { "- " + $0 }.joined(separator: "\n"))
        if !parts.isEmpty { out.append("Сначала идут ошибки, потом предупреждения и замечания. Адреса в каждой задаче – от страниц, на которые больше всего ссылок внутри сайта.") }
        return out
    }
}

/// Чужой текст внутри Markdown. Title с «|», «*» или «<b>» должен читаться в ТЗ так же, как на сайте.
enum BriefText {
    /// Title или H1 длиннее этого обрезается: целиком он есть на самой странице. В списки (до `IssueDetails.maxShown` строк) предел укладывается.
    static let maxLength = 1000

    static func escape(_ s: String) -> String {
        let text = Array(s.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        func isWord(_ i: Int) -> Bool { text.indices.contains(i) && (text[i].isLetter || text[i].isNumber) }
        var out = ""
        for (i, ch) in text.enumerated() {
            // «_» внутри слова ничего не выделяет, а в адресах без «\» он читается легче.
            if "\\`*[]<>|~".contains(ch) || (ch == "_" && !(isWord(i - 1) && isWord(i + 1))) { out.append("\\") }
            out.append(ch)
        }
        // «&quot;» в заголовке – это опечатка на сайте, а не кавычка.
        return out.replacingOccurrences(of: "&(#?[A-Za-z0-9]+;)", with: "\\\\&$1", options: .regularExpression)
    }

    /// Дословно, моноширинным. Ограничитель длиннее любого ряда обратных кавычек внутри.
    static func code(_ s: String) -> String {
        let text = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let longest = text.split { $0 != "`" }.map(\.count).max() ?? 0
        let fence = String(repeating: "`", count: longest + 1), space = longest > 0 ? " " : ""
        return fence + space + text + space + fence
    }

    /// Наш текст, где теги написаны как есть: `<h1>` – моноширинным, иначе в Markdown он пропал бы.
    static func prose(_ s: String) -> String {
        var out = "", rest = s[...]
        while let tag = rest.range(of: "</?[a-z][^<>]*>", options: .regularExpression) {
            out += spaced(rest[..<tag.lowerBound]) + code(String(rest[tag]))
            rest = rest[tag.upperBound...]
        }
        return out + spaced(rest)
    }

    /// `escape` убирает пробелы по краям, а до и после тега они нужны.
    private static func spaced(_ s: Substring) -> String {
        s.isEmpty ? "" : (s.first == " " ? " " : "") + escape(String(s)) + (s.last == " " && s.count > 1 ? " " : "")
    }

    /// Значение колонки подробностей: адреса – ссылками, остальное – дословно. «—» в таблице значит «пусто».
    static func value(_ s: String, origin: String) -> String {
        if s == "—" { return "" }
        // Список адресов не режется: ссылка оборвалась бы посередине.
        let isLong = s.count > maxLength && !s.contains("://"), text = isLong ? s.prefix(maxLength) + "…" : s
        let words = text.split(whereSeparator: \.isWhitespace).map { word in
            guard word.hasPrefix("https://") || word.hasPrefix("http://") else { return escape(String(word)) }
            let end = word.last.map { ",;".contains($0) } ?? false
            return link(String(end ? word.dropLast() : word), origin: origin) + (end ? String(word.last!) : "")
        }
        return words.joined(separator: " ")
    }

    /// Адрес в читаемом виде → ссылка. Текст у своего сайта – путь (P-31), сам адрес – только из ASCII: голый кириллический адрес
    /// Google Документ при вставке может обрезать.
    static func link(_ shown: String, origin: String = "") -> String {
        let path = URLNormalizer.pathDisplay(shown, origin: origin)
        return "[\(escape(path == "/" ? shown : path))](\(target(shown)))"
    }

    /// Обратное `URLNormalizer.display`: домен – punycode, остальное – %XX. Скобки кодируются, потому что ими кончается ссылка в Markdown.
    static func target(_ shown: String) -> String {
        guard let scheme = shown.range(of: "://") else { return shown }
        let end = shown[scheme.upperBound...].firstIndex { "/?#".contains($0) } ?? shown.endIndex
        let origin = String(shown[..<end])
        return (URL(string: origin)?.absoluteString ?? origin) + shown[end...].utf8.map { b in
            b > 0x20 && b < 0x7F && !"\"<>\\^`{|}()[]".utf8.contains(b) ? String(UnicodeScalar(b)) : String(format: "%%%02X", b)
        }.joined()
    }
}
