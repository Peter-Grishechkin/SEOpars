import Foundation

// MARK: - Проверки по отдельным ссылкам (P-12, P-747-11, P-747-12)

/// Проверки, которые решаются по одной исходящей ссылке `<a>`. Одно правило и для списка проблем, и для подробностей
/// с целями. Всё нужное лежит в файле обхода: адреса, анкор и биты `links.rel`.
struct LinkChecks: Sendable {
    static let ids: [IssueID] = [.localhostLinks, .protocolRelativeLinks, .blankWithoutNoopener, .emptyAnchors, .nonDescriptiveAnchors, .insecureLinks]

    /// Что проверкам нужно от адреса источника или цели. Ссылок в десятки раз больше, чем адресов, поэтому анализ
    /// разбирает каждый адрес один раз, а не при каждой ссылке.
    struct Address: Sendable {
        let isHTTPS, isHTTP, isLocalhost: Bool

        init(_ url: String) {
            isHTTPS = url.hasPrefix("https://")
            isHTTP = url.hasPrefix("http://")
            let host = url.dropFirst(isHTTPS ? 8 : 7)
            isLocalhost = (host.hasPrefix("localhost") || host.hasPrefix("127.0.0.1")) && ["localhost", "127.0.0.1"].contains(CrawlScope.host(of: url))
        }

        /// Адрес по http:// в ссылке со страницы по https://.
        func isInsecure(from source: Address) -> Bool { isHTTP && source.isHTTPS }
    }

    private let phrases: Set<String>
    /// Байт UTF-8 в самой длинной фразе.
    private let maxPhrase: Int

    init(_ config: CrawlConfig) {
        phrases = AnchorText.phrases(config.thresholds.nonDescriptiveAnchors)
        maxPhrase = phrases.map(\.utf8.count).max() ?? 0
    }

    /// Проверки, в которые попадает ссылка. `anchors` – уже разобранные анкоры: в меню они повторяются на каждой странице.
    func issues(_ l: LinkRecord, source: Address, target: Address, anchors: inout [String: IssueID?]) -> [IssueID] {
        guard l.kind == .anchor || l.kind == .image else { return [] }
        var out: [IssueID] = []
        if l.rel.contains(.protocolRelative) { out.append(.protocolRelativeLinks) }
        if l.external {
            // Своя страница в новой вкладке не опасна, поэтому только внешние – как «Unsafe Cross-Origin Links» в Screaming Frog.
            if l.rel.contains(.blankWithoutNoopener) { out.append(.blankWithoutNoopener) }
            // Сайт, который сам открыт на localhost, сюда не попадает: его ссылки внутренние.
            if target.isLocalhost { out.append(.localhostLinks) }
            return out
        }
        // Схема – у страницы-источника, а не у стартового адреса: он мог быть http с редиректом на https.
        if target.isInsecure(from: source) { out.append(.insecureLinks) }
        // Анкор ссылки на саму себя ничего не говорит о других страницах.
        if l.source != l.target, let i = anchorIssue(l.anchor, &anchors) { out.append(i) }
        return out
    }

    private func anchorIssue(_ anchor: String, _ known: inout [String: IssueID?]) -> IssueID? {
        // Анкор длиннее любой фразы, а обрезать по краям нечего: ни пустым, ни фразой он не окажется. Таких на сайте большинство.
        if anchor.utf8.count > maxPhrase, let first = anchor.unicodeScalars.first, let last = anchor.unicodeScalars.last,
           !AnchorText.edge.contains(first), !AnchorText.edge.contains(last) { return nil }
        if let i = known[anchor] { return i }
        let key = AnchorText.normalized(anchor)
        let i: IssueID? = key.isEmpty ? .emptyAnchors : phrases.contains(key) ? .nonDescriptiveAnchors : nil
        known[anchor] = .some(i)
        return i
    }
}

// MARK: - Проверки адреса страницы (P-17)

/// Проверки по одному адресу. Кириллица и заглавные буквы – не проблема (SPEC п. 1.8, «Не берём»).
enum URLChecks {
    /// `url` – после нормализации: игнорируемые параметры уже убраны, пробел – `%20`, `%5F` – `_`.
    static func issues(_ url: String, _ t: Thresholds) -> [IssueID] {
        let path = CrawlScope.path(of: url)
        let query = url.split(separator: "?", maxSplits: 1).dropFirst().first
        var out: [IssueID] = []
        if path.contains("_") { out.append(.urlUnderscore) }
        if path.contains("//") { out.append(.urlDoubleSlash) }
        if url.contains("%20") { out.append(.urlSpace) }
        if repeatedPart(path) != nil { out.append(.urlRepeatedSegment) }
        // Читаемый вид никогда не длиннее сохранённого.
        if url.utf8.count > t.urlMax, length(url) > t.urlMax { out.append(.urlTooLong) }
        if query != nil { out.append(.urlParameters) }
        if isInternalSearch(path, query) { out.append(.urlInternalSearch) }
        return out
    }

    /// Длина – по читаемому виду, как адрес показан в таблице: одна кириллическая буква в коде – шесть символов
    /// (`%D0%BA`), и порог превышал бы почти любой русский адрес.
    static func length(_ url: String) -> Int { URLNormalizer.display(url).count }

    /// Часть пути, которая стоит два раза подряд: «catalog» в `/catalog/catalog/`, «a/b» в `/a/b/a/b/` (так множатся
    /// относительные ссылки). Повтор из одних цифр – дата или номер (`/2025/12/12/`), не ошибка.
    static func repeatedPart(_ path: String) -> String? {
        let s = path.split(separator: "/")
        guard s.count > 1 else { return nil }
        for size in 1...(s.count / 2) {
            for i in 0...(s.count - 2 * size) where s[i..<(i + size)] == s[(i + size)..<(i + 2 * size)] {
                let part = s[i..<(i + size)].joined(separator: "/")
                if !part.allSatisfy({ $0.isNumber || $0 == "/" }) { return part }
            }
        }
        return nil
    }

    /// Сегмент `/search` (и `/search.php`) или параметр `s`. Целиком, а не по началу: `/search-engine/` – обычная страница.
    static func isInternalSearch(_ path: String, _ query: Substring?) -> Bool {
        path.split(separator: "/").contains { $0.prefix { $0 != "." }.lowercased() == "search" }
            || (query?.split(separator: "&").contains { $0.prefix { $0 != "=" } == "s" } ?? false)
    }
}

// MARK: - Якоря (P-747-9)

/// Ссылки на якорь, которого нет на странице. Якоря страницы лежат в файле обхода хешами по 2 байта: сами `id` заняли бы
/// в десятки раз больше, а заранее не известно, на какие страницы сошлются с якорем. Совпадение хешей у разных `id`
/// может только спрятать битый якорь: на странице с сотней `id` – один из 650, лишнего срабатывания не бывает.
enum PageAnchors {
    static func hash(_ name: String) -> UInt16 {
        let h = UInt64(bitPattern: SchemaV2.key(name) ?? 0)
        return UInt16(truncatingIfNeeded: h ^ (h >> 16) ^ (h >> 32) ^ (h >> 48))
    }

    /// «top» есть у любой страницы. Заодно запись не бывает пустой: пустую SQLite вернул бы как «не считалось».
    static func pack(_ names: Set<UInt16>) -> Data {
        Data(names.union([hash("top")]).sorted().flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
    }

    /// Есть ли на странице такой якорь. Браузер ищет сначала как в коде, затем раскодированный: `#%D0%B4` находит `id="д"`.
    static func contains(_ packed: Data?, _ fragment: String) -> Bool {
        guard let packed else { return true }
        func has(_ h: UInt16) -> Bool {
            packed.withUnsafeBytes { b in stride(from: 0, to: b.count - 1, by: 2).contains { UInt16(b[$0]) | UInt16(b[$0 + 1]) << 8 == h } }
        }
        if has(hash(fragment)) { return true }
        guard fragment.contains("%"), let decoded = fragment.removingPercentEncoding else { return false }
        return has(hash(decoded))
    }

    /// Якорь из адреса ссылки или `nil`, если проверять нечего: `#`, `#top`, указатель на текст `#:~:text=…` и команды скриптам –
    /// `#!/x`, `#/x`, `#popup:form`, `#tab=2`. Команды отличаются знаками, которых в `id` почти не бывает.
    static func fragment(of href: String) -> String? {
        guard let mark = href.firstIndex(of: "#") else { return nil }
        var f = String(href[href.index(after: mark)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        f.removeAll { $0 == "\n" || $0 == "\r" || $0 == "\t" }
        if let directive = f.range(of: ":~:") { f = String(f[..<directive.lowerBound]) }
        let shown = f.removingPercentEncoding ?? f
        guard !shown.isEmpty, shown.lowercased() != "top", shown.first != "!", shown.first != "/", !shown.contains(where: { $0 == ":" || $0 == "=" })
        else { return nil }
        return f
    }

    /// Молчит, если HTML цели не разобран, обрезан по размеру или похож на страницу, которую рисует JavaScript: там якоря не видны.
    static func isBroken(_ link: FragmentLink, target: PageRecord?) -> Bool {
        guard let target, target.isContentPage, !target.truncated, let h = target.html, !IssueID.looksClientRendered(h) else { return false }
        return !contains(h.anchorIds, link.fragment)
    }
}

// MARK: - Подробности

/// Что именно нашла проверка на странице: число ссылок и цели, адреса ресурсов, повтор в адресе. Для таблицы проблемы и CSV.
/// Класс, а не структура, ради разобранных анкоров и адресов: меню одно и то же на тысячах страниц.
public final class IssueDetails {
    private let data: CrawlData
    private let analysis: CrawlAnalysis
    private let links: LinkChecks
    private var anchors: [String: IssueID?] = [:]
    private var addresses: [Int32: LinkChecks.Address] = [:]
    /// Сколько разных целей перечислять.
    static let maxShown = 10

    public init(_ data: CrawlData, _ analysis: CrawlAnalysis) {
        self.data = data
        self.analysis = analysis
        links = LinkChecks(data.config)
    }

    /// `nil` – у проверки подробностей здесь нет: у старых проверок их собирает таблица приложения.
    public func text(_ issue: IssueID, page id: Int32) -> String? {
        guard let p = data.page(id), let m = analysis.metrics[id] else { return nil }
        switch issue {
        case .tooManyInternalOutlinks: return "внутренних: \(m.outInternal)"
        case .tooManyExternalOutlinks: return "внешних: \(m.outExternal)"
        case .mixedContent:
            let samples = p.html?.insecureResourceSamples ?? []
            let total = p.html?.insecureResources ?? 0
            return Self.list(total, samples.prefix(Self.maxShown).map(URLNormalizer.display), of: total)
        case .nearDuplicateContent:
            guard let near = m.nearDuplicate else { return nil }
            return "\(near.percent) % – \(URLNormalizer.display(data.url(near.page)))"
        case .brokenAnchors:
            let broken = (p.html?.fragmentLinks ?? []).filter { PageAnchors.isBroken($0, target: data.page($0.target)) }
            let shown = broken.prefix(Self.maxShown).map { l in
                (l.target == id ? "" : URLNormalizer.display(data.url(l.target))) + "#" + (l.fragment.removingPercentEncoding ?? l.fragment)
            }
            return Self.list(broken.count, shown, of: broken.count)
        case .lowWordCount: return p.html.map { "слов: \($0.wordsSummary)" }
        case .urlTooLong: return "символов: \(URLChecks.length(p.url))"
        case .urlRepeatedSegment: return "повтор: \(URLChecks.repeatedPart(CrawlScope.path(of: URLNormalizer.display(p.url))) ?? "")"
        // Закрытую страницу видно сразу: у неё исправлять нечего.
        case _ where issue.group == .urls: return m.indexability.title
        case _ where LinkChecks.ids.contains(issue): return linkTargets(issue, page: id)
        default: return nil
        }
    }

    private struct Found: Hashable {
        var target: Int32
        var anchor: String
    }

    /// «3: «подробнее» → e.ru/a | «здесь» → e.ru/b ×2».
    private func linkTargets(_ issue: IssueID, page id: Int32) -> String {
        var counts: [Found: Int] = [:]
        var order: [Found] = []
        let source = address(id)
        for i in analysis.outlinks[id] ?? [] {
            let l = data.links[i]
            guard links.issues(l, source: source, target: address(l.target), anchors: &anchors).contains(issue) else { continue }
            let f = Found(target: l.target, anchor: issue == .nonDescriptiveAnchors ? l.anchor : "")
            if counts.updateValue(counts[f, default: 0] + 1, forKey: f) == nil { order.append(f) }
        }
        let shown = order.prefix(Self.maxShown).map { f in
            (issue == .nonDescriptiveAnchors ? "«\(f.anchor)» → " : "") + URLNormalizer.display(data.url(f.target)) + (counts[f]! > 1 ? " ×\(counts[f]!)" : "")
        }
        return Self.list(counts.values.reduce(0, +), shown, of: order.count)
    }

    private func address(_ id: Int32) -> LinkChecks.Address {
        if let a = addresses[id] { return a }
        let a = LinkChecks.Address(data.url(id))
        addresses[id] = a
        return a
    }

    private static func list(_ total: Int, _ shown: [String], of distinct: Int) -> String {
        "\(total): " + (shown + (distinct > shown.count ? ["ещё \(distinct - shown.count)"] : [])).joined(separator: " | ")
    }
}
