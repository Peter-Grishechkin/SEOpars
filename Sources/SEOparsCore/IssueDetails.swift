import Foundation

// Что нашла проверка на странице – тексты для таблицы проверки, CSV и ТЗ: `IssueDetails` – общие с issues.csv, `CrawlConnection.items` и `value` –
// остальные, `IssueID.valueTitle` – заголовок колонки.

/// Что именно нашла проверка на странице: число ссылок и цели, адреса ресурсов, повтор в адресе. Для таблицы проблемы и CSV.
/// Класс, а не структура, ради разобранных анкоров и адресов: меню одно и то же на тысячах страниц.
final class IssueDetails {
    /// Откуда брать данные: файл обхода (`CrawlConnection.issueDetails`), в тестах – и обход в памяти.
    struct Source {
        var page: (Int32) throws -> PageRecord?
        var metrics: (Int32) throws -> PageMetrics?
        var url: (Int32) throws -> String
        /// Ссылки страницы по порядку записи.
        var outlinks: (Int32) throws -> [LinkRecord]
        /// Такая же страница и сколько их всего (`DuplicateGroups.twin`).
        var twin: (IssueID, Int32) throws -> (page: Int32, total: Int)?
    }
    private let source: Source
    private let links: LinkChecks
    private var anchors = LinkChecks.KnownAnchors()
    private var addresses: [Int32: LinkChecks.Address] = [:]
    /// Прошлая «такая же страница»: у шаблонного сайта она одна на всех.
    private var lastTwin: (id: Int32, name: String)?
    /// Сколько разных целей перечислять.
    static let maxShown = IssueItems.maxShown

    init(_ source: Source, _ t: Thresholds) {
        self.source = source
        links = LinkChecks(t)
    }

    /// Проверки, у которых есть подробности: остальным страницу и читать незачем.
    static func has(_ issue: IssueID) -> Bool {
        switch issue {
        case .tooManyInternalOutlinks, .tooManyExternalOutlinks, .mixedContent, .nearDuplicateContent, .brokenAnchors, .lowWordCount,
             .jsonLDInvalid, .schemaFieldMissing: true
        default: issue.group == .urls || issue.duplicate != nil || LinkChecks.ids.contains(issue)
        }
    }

    /// Колонка «Подробности» в issues.csv. Проверок, которых нет здесь и в `items`, нет и там: их значение – в `CrawlConnection.items` и `value`, только
    /// для таблицы проверки, её CSV и ТЗ. Перенос `case` между ними меняет issues.csv; список закреплён в `IssueDetailsTests`.
    func details(_ issue: IssueID, page id: Int32) throws -> String? {
        if issue.duplicate != nil { return try twin(issue, id) }
        if let items = try items(issue, page: id) { return items.text }
        guard Self.has(issue), let p = try source.page(id), let m = try source.metrics(id) else { return nil }
        switch issue {
        case .tooManyInternalOutlinks: return "внутренних: \(m.outInternal)"
        case .tooManyExternalOutlinks: return "внешних: \(m.outExternal)"
        case .nearDuplicateContent:
            guard let near = m.nearDuplicate else { return nil }
            return "\(near.percent) % – \(URLNormalizer.display(try source.url(near.page)))"
        case .lowWordCount: return p.html.map { "слов: \($0.wordsSummary)" }
        case .jsonLDInvalid:
            let errors = (p.html?.jsonLDErrors ?? []).filter { !$0.reason.isLimit }
            return Self.list(errors.count, errors.prefix(Self.maxShown).map(\.text), of: errors.count)
        case .schemaFieldMissing:
            let faults = p.html?.schemaFaults ?? []
            return Self.list(faults.count, faults.prefix(Self.maxShown).map(\.text), of: faults.count)
        case .urlTooLong: return "символов: \(URLChecks.length(p.url))"
        case .urlRepeatedSegment: return "повтор: \(URLChecks.repeatedPart(CrawlScope.path(of: URLNormalizer.display(p.url))) ?? "")"
        // Закрытую страницу видно сразу: у неё исправлять нечего.
        case _ where issue.group == .urls: return m.indexability.title
        default: return nil
        }
    }

    /// «как у https://e.ru/a, всего одинаковых: 4».
    private func twin(_ issue: IssueID, _ id: Int32) throws -> String? {
        guard let (page, total) = try source.twin(issue, id) else { return nil }
        if lastTwin?.id != page { lastTwin = (page, URLNormalizer.display(try source.url(page))) }
        return (issue == .urlVariantDuplicate ? "" : "как у ") + lastTwin!.name + (total > 2 ? ", всего одинаковых: \(total)" : "")
    }

    /// Находки по штукам – у проверок ссылок, смешанного контента и якорей; остальные – `CrawlConnection.items`. Имён не больше `limit`.
    func items(_ issue: IssueID, page id: Int32, limit: Int = maxShown) throws -> IssueItems? {
        switch issue {
        case .mixedContent:
            guard let h = try source.page(id)?.html else { return nil }
            return IssueItems(total: h.insecureResources ?? 0, items: h.insecureResourceSamples.prefix(limit).map { .init(name: URLNormalizer.display($0)) })
        case .brokenAnchors:
            let broken = try (source.page(id)?.html?.fragmentLinks ?? []).filter { PageAnchors.isBroken($0, target: try source.page($0.target)) }
            return IssueItems(total: broken.count, items: try broken.prefix(limit).map { l in
                .init(name: (l.target == id ? "" : URLNormalizer.display(try source.url(l.target))) + "#" + (l.fragment.removingPercentEncoding ?? l.fragment))
            })
        case _ where LinkChecks.ids.contains(issue):
            let from = try address(id)
            return try targets(id, withAnchors: issue == .nonDescriptiveAnchors, limit: limit) {
                links.mask($0, source: from, target: try address($0.target), &anchors) & LinkChecks.bit(issue) != 0
            }
        default: return nil
        }
    }

    private struct Found: Hashable {
        var target: Int32
        var anchor: String
    }

    /// Куда ведут ссылки страницы, подходящие под `matches`. С анкором – «подробнее» → e.ru/a.
    func targets(_ id: Int32, withAnchors: Bool = false, limit: Int = maxShown, _ matches: (LinkRecord) throws -> Bool) throws -> IssueItems {
        var place: [Found: Int] = [:]
        var found: [(link: Found, count: Int, zones: UInt8)] = []
        for l in try source.outlinks(id) where try matches(l) {
            let f = Found(target: l.target, anchor: withAnchors ? l.anchor : ""), n = place[f] ?? found.count
            if n == found.count {
                place[f] = n
                found.append((f, 0, 0))
            }
            found[n].count += 1
            found[n].zones |= 1 << l.zone.rawValue
        }
        return IssueItems(total: found.reduce(0) { $0 + $1.count }, items: try found.prefix(limit).map { f in
            .init(name: (withAnchors ? "«\(f.link.anchor)» → " : "") + URLNormalizer.display(try source.url(f.link.target)), count: f.count, zones: f.zones)
        }, distinct: found.count)
    }

    private func address(_ id: Int32) throws -> LinkChecks.Address {
        if let a = addresses[id] { return a }
        let a = LinkChecks.Address(try source.url(id))
        // Меню повторяется на каждой странице, остальное – редко: без предела здесь собрались бы адреса всего обхода.
        if addresses.count >= 20_000 { addresses.removeAll(keepingCapacity: true) }
        addresses[id] = a
        return a
    }

    static func list(_ total: Int, _ shown: [String], of distinct: Int) -> String {
        "\(total): " + (shown + (distinct > shown.count ? ["ещё \(distinct - shown.count)"] : [])).joined(separator: " | ")
    }
}

extension CrawlConnection {
    /// Ответ адреса; nil – не загружался.
    private func response(_ id: Int32) throws -> TargetResponse? {
        try first("SELECT state, status FROM pages WHERE id = ?", [id]) { r in
            TargetResponse(state: r.string("state").flatMap(PageState.init(rawValue:)) ?? .failed, status: r.int("status") ?? 0)
        }
    }

    private static func quoted(_ heading: String) -> String { heading.isEmpty ? "(пустой)" : "«\(heading)»" }

    /// Находки проверки на странице по штукам; nil – у проверки они не перечисляются. Имён не больше `limit`.
    func items(_ i: IssueID, _ id: Int32, _ details: IssueDetails, limit: Int = IssueItems.maxShown) throws -> IssueItems? {
        guard IssueItems.has(i) else { return nil }
        if let items = try details.items(i, page: id, limit: limit) { return items }
        /// Число и список из одной строки `pages`: вся запись страницы с её шестью десятками полей разбирается в разы дольше.
        func number(_ column: String) throws -> Int { try count("SELECT \(column) FROM pages WHERE id = ?", [id]) }
        func list<T: Decodable>(_ column: String) throws -> [T] {
            try first("SELECT \(column) FROM pages WHERE id = ?", [id]) { r in try r.data(column).map { try decoder.decode([T].self, from: $0) } } ?? []
        }
        func target(_ id: Int32) throws -> LinkTarget {
            let all = try targets.get()
            return all.indices.contains(Int(id)) ? all[Int(id)] : LinkTarget(state: nil, status: 0)
        }
        /// Внутренние ссылки `<a>` страницы – как в счётчиках `StoreAnalyzer`.
        func own(_ matches: (LinkRecord) throws -> Bool) throws -> IssueItems {
            try details.targets(id, limit: limit) { l in try !l.external && (l.kind == .anchor || l.kind == .image) && matches(l) }
        }
        /// Повторы – один раз. Картинка прямо в коде (data:) – килобайты, хватит начала.
        func images(_ total: Int, _ samples: [String]) -> IssueItems {
            var items: [IssueItems.Item] = []
            for src in samples {
                let name = src.isEmpty ? "(нет src)" : src.hasPrefix("data:") ? src.prefix(40) + "…" : src
                if let n = items.firstIndex(where: { $0.name == name }) { items[n].count += 1 } else { items.append(.init(name: name)) }
            }
            return IssueItems(total: total, items: items)
        }
        func headings(_ all: [String]) -> IssueItems { IssueItems(total: all.count, items: all.map { .init(name: $0) }) }
        switch i {
        // Сами ссылки, а не только их число: исправлять будут по этому списку.
        case .brokenInternalLinks: return try own { try target($0.target).isBroken }
        case .linksToRedirects:
            return try own { l in
                let t = try target(l.target)
                return t.isRedirect && !t.isBroken
            }
        case .internalNofollow: return try own { $0.rel.contains(.nofollow) }
        case .imagesWithoutAlt:
            return images(try number("images_without_alt"), try list("images_without_alt_samples"))
        case .imagesEmptyAlt:
            return images(try number("images_empty_alt"), try list("images_empty_alt_samples"))
        case .imagesLongAlt:
            let max = context.thresholds.altMax, all: [Int] = try list("alt_lengths"), longest: [ImageAltSample] = try list("longest_alts")
            return images(all.count { $0 > max }, longest.filter { $0.length > max }.map { "\($0.src) (\($0.length))" })
        case .headingSkippedLevel:
            let all: [Heading] = try list("headings")
            return headings(zip(all, all.dropFirst()).filter { $1.level > $0.level + 1 }.map { "H\($0.level) → H\($1.level) \(Self.quoted($1.text))" })
        case .headingEmpty:
            // Самого заголовка на странице не видно: место – по прошлому.
            let all: [Heading] = try list("headings")
            return headings(all.indices.filter { all[$0].level > 1 && all[$0].text.isEmpty }.map { n in
                "H\(all[n].level)" + (all[..<n].last { !$0.text.isEmpty }.map { " после «\($0.text)»" } ?? "")
            })
        case .headingBeforeH1:
            let all: [Heading] = try list("headings")
            return headings(all.prefix { $0.level > 1 }.map { "H\($0.level) \(Self.quoted($0.text))" })
        default: return nil
        }
    }

    /// Значение в таблице проверки и в её CSV: подробности, а где их нет – то, на что проверка смотрела. В issues.csv идёт только `IssueDetails.details`.
    func value(_ i: IssueID, _ r: PageRow, _ details: IssueDetails) throws -> String {
        let found = try details.details(i, page: r.id)
        // Что повторяется, видно по самой строке, а где ещё – в подробностях.
        let twin = i.duplicate == nil ? "" : found.map { " – " + $0 } ?? ""
        if let found, i.duplicate == nil || [.duplicateContent, .urlVariantDuplicate].contains(i) { return found }
        if let items = try items(i, r.id, details) { return items.text }
        func html() throws -> HTMLInfo? { try record(r.id)?.html }
        func listed(_ all: [String]) -> String { IssueItems(total: all.count, items: all.map { .init(name: $0) }).text }
        switch i.group {
        case .title: return (r.title.isEmpty ? "—" : "\(r.title) (\(r.titleLength))") + twin
        case .description: return (r.description.isEmpty ? "—" : "\(r.description) (\(r.descriptionLength))") + twin
        case .h1, .headings:
            // Остальным хватает строки таблицы, заголовки страницы им читать незачем.
            let needsAll: Set<IssueID> = [.h1Multiple, .h1Empty, .h1TooLong, .h2TooLong]
            let all = needsAll.contains(i) ? try html()?.headings ?? [] : []
            func long(_ level: Int, _ max: Int) -> String { listed(all.filter { $0.level == level && $0.text.count > max }.map { "\($0.text) (\($0.text.count))" }) }
            switch i {
            case .h1Multiple, .h1Empty: return listed(all.filter { $0.level == 1 }.map { Self.quoted($0.text) })
            case .h1TooLong: return long(1, context.thresholds.h1Max)
            case .h2TooLong: return long(2, context.thresholds.h2Max)
            case .h2Duplicate: return "\(r.h2) (\(r.h2.count))" + twin
            case .h2Missing: return r.h2Count == 0 ? "H2: 0" : "только вне текста страницы: \(r.h2Count)"
            default: return r.h1 + twin
            }
        case .responses:
            switch i {
            case .metaRefresh: return try html()?.metaRefreshSummary ?? ""
            case .nonHTMLContentType: return try record(r.id)?.headers["content-type"] ?? "заголовка нет"
            // Весь путь: по первому шагу не видно, на какой адрес ставить редирект.
            case .redirectChain, .redirectLoop: return try chainRow(r.id)?.path ?? ""
            default: return r.redirectTarget.isEmpty ? "\(r.statusText), \(r.responseMs) мс" : "→ \(r.redirectTarget)"
            }
        case .markup: return try html()?.headMarkupSummary ?? ""
        case .indexing:
            switch i {
            case .inMultipleSitemaps: return try sitemapFiles(r.id).map(URLNormalizer.display).joined(separator: " | ")
            case .canonicalMultipleSame, .canonicalMultipleDifferent:
                return try outlinks(r.id).filter { $0.kind == .canonical }.map { URLNormalizer.display(try url($0.target)) }.joined(separator: " | ")
            case .canonicalRelative: return (try html()?.canonicals ?? []).map { $0.isEmpty ? "(пустой)" : $0 }.joined(separator: " | ")
            // Правила может не быть только у обхода 0.15 и старше.
            case .blockedByRobots: return r.robotsRule.isEmpty ? r.indexability : r.robotsRule
            default: return r.canonicalState == "на другой" ? "\(r.indexability) → \(r.canonical)" : r.indexability
            }
        case .hreflang:
            switch i {
            // Язык – анкор такой ссылки. Правила – как у `StoreAnalyzer`.
            case .hreflangTargetNon200: return try details.targets(r.id, withAnchors: true) { try $0.kind == .hreflang && response($0.target)?.isWrongForHreflang ?? false }.text
            case .hreflangNoReturn:
                return try details.targets(r.id, withAnchors: true) { l in
                    guard l.kind == .hreflang, l.target != r.id, try step(l.target)?.isContentPage ?? false else { return false }
                    return try !outlinks(l.target).contains { $0.kind == .hreflang && $0.target == r.id }
                }.text
            default: return (try html()?.hreflang ?? []).map(\.lang).joined(separator: ", ")
            }
        case .links:
            switch i {
            // У тупика все внутренние исходящие – ссылки на себя.
            case .deepPages: return "кликов: \(r.depthText)"
            case .noInternalOutlinks: return "на себя: \(r.outInternal), внешних: \(r.outExternal)"
            default: return "входящих: \(r.inlinks), уникальных: \(r.uniqueInlinks)"
            }
        case .urls: return r.indexability
        case .content:
            switch i {
            case .jsRenderedContent: return try html()?.jsRenderingSummary ?? ""
            default: return r.title
            }
        // Подробности есть у обеих проверок.
        case .schema: return r.schemaTypes
        }
    }
}

extension IssueID {
    /// Заголовок колонки со значением в таблице проверки и в её CSV (`CrawlConnection.value`).
    public var valueTitle: String {
        switch self {
        case .metaRefresh: return "Meta refresh"
        case .nonHTMLContentType: return "Content-Type"
        case .inMultipleSitemaps: return "Файлы sitemap"
        case .jsRenderedContent: return "Признаки"
        case .mixedContent: return "Ресурсы"
        case .nearDuplicateContent: return "Самая похожая страница"
        case .duplicateContent: return "Такой же текст"
        case .urlVariantDuplicate: return "Другой вариант адреса"
        case .lowWordCount: return "Слова"
        case .urlTooLong: return "Длина"
        case .urlRepeatedSegment: return "Повтор"
        case .deepPages: return "Глубина"
        case .imagesWithoutAlt, .imagesEmptyAlt, .imagesLongAlt: return "Картинки"
        case .redirectChain, .redirectLoop: return "Цепочка"
        case .blockedByRobots: return "Правило robots.txt"
        case .canonicalMultipleSame, .canonicalMultipleDifferent, .canonicalRelative: return "Canonical"
        default: break
        }
        return switch group {
        case .title: "Title"
        case .description: "Description"
        case .h1: "H1"
        case .headings: [.h2Missing, .h2TooLong, .h2Duplicate].contains(self) ? "H2" : "Заголовки"
        case .responses: "Ответ"
        case .indexing: "Индексируемость"
        case .markup: "Разметка"
        case .hreflang: "hreflang"
        case .links: "Ссылки"
        case .urls: "Индексируемость"
        case .content: "Title"
        case .schema: "Микроразметка"
        }
    }
}
