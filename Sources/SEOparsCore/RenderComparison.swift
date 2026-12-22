import Foundation

/// Что видно в HTML страницы: по этим полям ответ сервера сравнивается со страницей после JavaScript (P-30).
public struct PageContent: Sendable, Equatable {
    public var h1s: [String]
    public var firstH2: String?
    public var words: Int
    /// Внутренние адреса из `<a>` и `<area>` без повторов, в порядке появления.
    public var internalLinks: [String]

    /// Разбор тот же, что при обходе: поэтому числа ответа сервера и отрисованной страницы сравнимы.
    init(html: String, url: URL, normalizer: URLNormalizer, scope: CrawlScope) {
        // Пустой список исключений – весь текст, со счётом слов как в новых обходах (P-747-20).
        let parsed = HTMLAnalyzer.parse(html, exclusion: ContentExclusion(list: ""))
        let base = parsed.baseHref.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL } ?? url
        var seen: Set<String> = []
        h1s = parsed.info.h1s
        firstH2 = parsed.info.firstH2
        words = parsed.info.wordCount
        internalLinks = parsed.links
            .compactMap { normalizer.normalize($0.href, base: base) }
            .filter { scope.isInternal($0) && seen.insert($0).inserted }
    }
}

/// Ответ сервера рядом со страницей после JavaScript (P-30). В файл обхода не пишется.
public struct RenderComparison: Sendable, Equatable {
    public enum Change: Sendable, Equatable { case same, added, changed, removed }

    public struct Row: Sendable, Equatable {
        public var name: String
        public var server: String
        public var rendered: String
        public var change: Change
        /// «появился после JavaScript», «+120», «появилось 25, исчезло 2».
        public var note: String
    }

    public var server: PageContent
    public var rendered: PageContent

    /// Внутренние адреса, которых нет в ответе сервера.
    public var addedLinks: [String] {
        let known = Set(server.internalLinks)
        return rendered.internalLinks.filter { !known.contains($0) }
    }

    /// Адреса из ответа сервера, которых после JavaScript на странице нет.
    public var removedLinks: [String] {
        let known = Set(rendered.internalLinks)
        return server.internalLinks.filter { !known.contains($0) }
    }

    public var rows: [Row] {
        let words = rendered.words - server.words
        let (added, removed) = (addedLinks.count, removedLinks.count)
        return [
            Self.text("H1", server.h1s, rendered.h1s),
            Self.text("Первый H2", [server.firstH2].compactMap { $0 }, [rendered.firstH2].compactMap { $0 }),
            Row(name: "Слов", server: "\(server.words)", rendered: "\(rendered.words)",
                change: Self.change(added: max(words, 0), removed: max(-words, 0)),
                note: words == 0 ? Self.sameNote : (words > 0 ? "+\(words)" : "−\(-words)")),
            Row(name: "Внутренних ссылок, без повторов", server: "\(server.internalLinks.count)", rendered: "\(rendered.internalLinks.count)",
                change: Self.change(added: added, removed: removed),
                note: added + removed == 0 ? Self.sameNote
                    : [added > 0 ? "появилось \(added)" : "", removed > 0 ? "исчезло \(removed)" : ""].filter { !$0.isEmpty }.joined(separator: ", ")),
        ]
    }

    private static let sameNote = "без изменений"

    private static func change(added: Int, removed: Int) -> Change {
        switch (added > 0, removed > 0) {
        case (false, false): .same
        case (true, false): .added
        case (false, true): .removed
        case (true, true): .changed
        }
    }

    private static func text(_ name: String, _ a: [String], _ b: [String]) -> Row {
        func shown(_ s: [String]) -> String { s.isEmpty ? "нет" : s.map { $0.isEmpty ? "(пусто)" : $0 }.joined(separator: " | ") }
        let change: Change = a == b ? .same : (a.isEmpty ? .added : (b.isEmpty ? .removed : .changed))
        let note = switch change {
        case .same: sameNote
        case .added: "появился после JavaScript"
        case .changed: "изменился после JavaScript"
        case .removed: "исчез после JavaScript"
        }
        return Row(name: name, server: shown(a), rendered: shown(b), change: change, note: note)
    }
}
