import Foundation

// MARK: - Индексируемость

public enum Indexability: Sendable, Equatable, Hashable {
    case indexable
    case blockedByRobots
    case failed
    case redirect(Int)
    case status(Int)
    /// Ответ 429 после всех повторов: что на странице, неизвестно (P-4).
    case notChecked
    case noindex
    case canonicalized

    public var isIndexable: Bool { self == .indexable }

    public var title: String {
        switch self {
        case .indexable: "Индексируется"
        case .blockedByRobots: "Закрыто в robots.txt"
        case .failed: "Нет ответа"
        case .redirect(let c): "Редирект \(c)"
        case .status(let c): "Код \(c)"
        case .notChecked: "Не проверен (429)"
        case .noindex: "noindex"
        case .canonicalized: "Canonical указывает на другой URL"
        }
    }

    /// Для узкой колонки таблицы (P-730): полный текст – `title`, в подсказке, инспекторе и CSV.
    public var shortTitle: String {
        switch self {
        case .canonicalized: "Canonical → другой URL"
        case .blockedByRobots: "robots.txt"
        default: title
        }
    }
}

// MARK: - Проблемы

/// Находки по уровням важности (P-730-8): находка – пара «проверка – страница».
public struct IssueCounts: Sendable, Equatable {
    public var errors = 0, warnings = 0, notices = 0

    /// `count` – сколько страниц с проблемой.
    public init(_ count: (IssueID) -> Int) {
        for id in IssueID.allCases {
            switch id.severity {
            case .error: errors += count(id)
            case .warning: warnings += count(id)
            case .notice: notices += count(id)
            }
        }
    }
}

public enum IssueSeverity: Int, Sendable, Comparable, CaseIterable {
    case error = 0, warning = 1, notice = 2
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    public var title: String {
        switch self {
        case .error: "Ошибка"
        case .warning: "Предупреждение"
        case .notice: "Замечание"
        }
    }
}

public enum IssueGroup: String, Sendable, CaseIterable {
    case title, description, h1, headings, responses, indexing, markup, hreflang, links, urls, content, schema
    public var title: String {
        switch self {
        case .markup: "Разметка HTML"
        case .hreflang: "Hreflang"
        case .title: "Title"
        case .description: "Description"
        case .h1: "H1"
        case .headings: "Заголовки"
        case .responses: "Ответы сервера"
        case .indexing: "Индексация"
        case .links: "Ссылки"
        case .urls: "Адреса страниц"
        case .content: "Контент"
        case .schema: "Микроразметка"
        }
    }
}

public enum IssueID: String, Sendable, CaseIterable, Hashable {
    case titleMissing, titleDuplicate, titleTooShort, titleTooLong, titleMultiple
    case descriptionMissing, descriptionDuplicate, descriptionTooShort, descriptionTooLong, descriptionMultiple
    case h1Missing, h1Multiple, h1Empty, h1Duplicate, h1EqualsTitle, h1TooLong
    case headingSkippedLevel, headingEmpty, headingBeforeH1, h2Missing, h2TooLong, h2Duplicate
    case client4xx, rateLimited429, server5xx, connectionError, redirect3xx, redirectChain, redirectLoop, slowResponse
    case metaRefresh, nonHTMLContentType
    case noindex, canonicalOther, canonicalToNon200, nonIndexableInSitemap, blockedByRobots, urlVariantDuplicate
    case canonicalMissing, canonicalMultipleSame, canonicalMultipleDifferent, canonicalRelative
    case notInSitemap, inMultipleSitemaps
    case headInvalidElement, headBodyMultiple, headBodyMissing
    case brokenInternalLinks, linksToRedirects, internalNofollow, orphanPages, deepPages, fewInlinks
    case nofollowInlinksOnly, nonIndexableInlinksOnly, noInternalOutlinks
    case tooManyInternalOutlinks, tooManyExternalOutlinks, localhostLinks, protocolRelativeLinks, blankWithoutNoopener
    case emptyAnchors, nonDescriptiveAnchors, insecureLinks, brokenAnchors
    case urlUnderscore, urlDoubleSlash, urlSpace, urlRepeatedSegment, urlTooLong, urlParameters, urlInternalSearch
    case hreflangNoReturn, hreflangNoSelf, hreflangNoXDefault, hreflangTargetNon200, hreflangInvalidCode
    case duplicateContent, nearDuplicateContent, lowWordCount, imagesWithoutAlt, imagesEmptyAlt, imagesLongAlt, jsRenderedContent, mixedContent
    case jsonLDInvalid, schemaFieldMissing

    public var group: IssueGroup {
        switch self {
        case .titleMissing, .titleDuplicate, .titleTooShort, .titleTooLong, .titleMultiple: .title
        case .descriptionMissing, .descriptionDuplicate, .descriptionTooShort, .descriptionTooLong, .descriptionMultiple: .description
        case .h1Missing, .h1Multiple, .h1Empty, .h1Duplicate, .h1EqualsTitle, .h1TooLong: .h1
        case .headingSkippedLevel, .headingEmpty, .headingBeforeH1, .h2Missing, .h2TooLong, .h2Duplicate: .headings
        case .client4xx, .rateLimited429, .server5xx, .connectionError, .redirect3xx, .redirectChain, .redirectLoop, .slowResponse,
             .metaRefresh, .nonHTMLContentType: .responses
        case .noindex, .canonicalOther, .canonicalToNon200, .nonIndexableInSitemap, .blockedByRobots, .urlVariantDuplicate,
             .canonicalMissing, .canonicalMultipleSame, .canonicalMultipleDifferent, .canonicalRelative,
             .notInSitemap, .inMultipleSitemaps: .indexing
        case .headInvalidElement, .headBodyMultiple, .headBodyMissing: .markup
        case .brokenInternalLinks, .linksToRedirects, .internalNofollow, .orphanPages, .deepPages, .fewInlinks,
             .nofollowInlinksOnly, .nonIndexableInlinksOnly, .noInternalOutlinks, .tooManyInternalOutlinks, .tooManyExternalOutlinks,
             .localhostLinks, .protocolRelativeLinks, .blankWithoutNoopener, .emptyAnchors, .nonDescriptiveAnchors, .insecureLinks, .brokenAnchors: .links
        case .urlUnderscore, .urlDoubleSlash, .urlSpace, .urlRepeatedSegment, .urlTooLong, .urlParameters, .urlInternalSearch: .urls
        case .hreflangNoReturn, .hreflangNoSelf, .hreflangNoXDefault, .hreflangTargetNon200, .hreflangInvalidCode: .hreflang
        case .duplicateContent, .nearDuplicateContent, .lowWordCount, .imagesWithoutAlt, .imagesEmptyAlt, .imagesLongAlt, .jsRenderedContent,
             .mixedContent: .content
        case .jsonLDInvalid, .schemaFieldMissing: .schema
        }
    }

    public var severity: IssueSeverity {
        switch self {
        case .titleMissing, .h1Missing, .client4xx, .server5xx, .connectionError, .redirectLoop,
             .brokenInternalLinks, .canonicalToNon200, .duplicateContent, .titleDuplicate, .canonicalMultipleDifferent,
             .headInvalidElement, .localhostLinks, .mixedContent, .jsonLDInvalid:
            .error
        case .titleTooLong, .titleTooShort, .titleMultiple, .descriptionMissing, .descriptionDuplicate,
             .descriptionMultiple, .h1Multiple, .h1Empty, .h1Duplicate, .redirectChain, .noindex,
             .nonIndexableInSitemap, .linksToRedirects, .orphanPages, .urlVariantDuplicate, .headingEmpty, .slowResponse,
             .imagesWithoutAlt, .canonicalMultipleSame, .nofollowInlinksOnly, .nonIndexableInlinksOnly,
             .hreflangNoReturn, .hreflangNoSelf, .hreflangNoXDefault, .hreflangTargetNon200, .hreflangInvalidCode,
             .metaRefresh, .nonHTMLContentType, .headBodyMultiple, .headBodyMissing, .jsRenderedContent, .rateLimited429,
             .tooManyInternalOutlinks, .emptyAnchors, .insecureLinks, .brokenAnchors, .nearDuplicateContent,
             .urlUnderscore, .urlDoubleSlash, .urlSpace, .urlRepeatedSegment, .urlInternalSearch, .schemaFieldMissing:
            .warning
        case .descriptionTooShort, .descriptionTooLong, .h1EqualsTitle, .headingSkippedLevel, .headingBeforeH1,
             .redirect3xx, .canonicalOther, .blockedByRobots, .internalNofollow, .deepPages, .fewInlinks,
             .lowWordCount, .imagesEmptyAlt, .imagesLongAlt, .h1TooLong, .h2Missing, .h2TooLong, .h2Duplicate,
             .canonicalMissing, .canonicalRelative, .noInternalOutlinks, .notInSitemap, .inMultipleSitemaps,
             .tooManyExternalOutlinks, .protocolRelativeLinks, .blankWithoutNoopener, .nonDescriptiveAnchors, .urlTooLong, .urlParameters:
            .notice
        }
    }

    public func title(_ t: Thresholds) -> String {
        switch self {
        case .titleMissing: "Title отсутствует или пустой"
        case .titleDuplicate: "Title повторяется на разных страницах"
        case .titleTooShort: "Title короче \(t.titleMin) символов"
        case .titleTooLong: "Title длиннее \(t.titleMax) символов"
        case .titleMultiple: "Несколько title на странице"
        case .descriptionMissing: "Description отсутствует или пустой"
        case .descriptionDuplicate: "Description повторяется"
        case .descriptionTooShort: "Description короче \(t.descriptionMin) символов"
        case .descriptionTooLong: "Description длиннее \(t.descriptionMax) символов"
        case .descriptionMultiple: "Несколько description на странице"
        case .h1Missing: "Нет H1"
        case .h1Multiple: "Несколько H1"
        case .h1Empty: "Пустой H1"
        case .h1Duplicate: "H1 повторяется на разных страницах"
        case .h1EqualsTitle: "H1 совпадает с title"
        case .h1TooLong: "H1 длиннее \(t.h1Max) символов"
        case .headingSkippedLevel: "Пропуск уровня заголовка (например, H2 → H4)"
        case .headingEmpty: "Пустые заголовки H2–H6"
        case .headingBeforeH1: "H2–H6 стоят раньше H1"
        case .h2Missing: "Нет H2"
        case .h2TooLong: "H2 длиннее \(t.h2Max) символов"
        case .h2Duplicate: "Первый H2 повторяется на разных страницах"
        case .client4xx: "Код 4xx"
        case .rateLimited429: "Код 429: сайт ограничил частоту запросов, страница не проверена"
        case .server5xx: "Код 5xx"
        case .connectionError: "Нет ответа"
        case .redirect3xx: "Редирект 3xx"
        case .redirectChain: "Цепочка из 2+ редиректов"
        case .redirectLoop: "Петля редиректов"
        case .slowResponse: "Ответ дольше \(t.slowResponseMs) мс"
        case .metaRefresh: "Meta refresh: переход или перезагрузка без кода 3xx"
        case .nonHTMLContentType: "HTML отдаётся без Content-Type text/html"
        case .notInSitemap: "Индексируемая страница не в sitemap"
        case .inMultipleSitemaps: "URL в нескольких файлах sitemap"
        case .headInvalidElement: "Недопустимый элемент в <head> раньше canonical или meta robots"
        case .headBodyMultiple: "Несколько <head> или <body>"
        case .headBodyMissing: "Нет <head> или <body>"
        case .noindex: "noindex"
        case .canonicalOther: "Canonical указывает на другой URL"
        case .canonicalToNon200: "Canonical ведёт на страницу не с кодом 200"
        case .nonIndexableInSitemap: "Неиндексируемая страница в sitemap"
        case .blockedByRobots: "Закрыто в robots.txt"
        case .urlVariantDuplicate: "Дубль URL: слэш на конце или регистр"
        case .canonicalMissing: "Нет canonical"
        case .canonicalMultipleSame: "Несколько одинаковых canonical"
        case .canonicalMultipleDifferent: "Несколько разных canonical"
        case .canonicalRelative: "Canonical с неполным или неверным адресом"
        case .hreflangNoReturn: "Hreflang: нет обратной ссылки со страницы-перевода"
        case .hreflangNoSelf: "Hreflang: нет ссылки на саму страницу"
        case .hreflangNoXDefault: "Hreflang: нет x-default"
        case .hreflangTargetNon200: "Hreflang ведёт на страницу не с кодом 200"
        case .hreflangInvalidCode: "Hreflang: неверный код языка или региона"
        case .brokenInternalLinks: "Есть битые внутренние ссылки"
        case .linksToRedirects: "Есть ссылки на редиректы"
        case .internalNofollow: "Есть внутренние ссылки с nofollow"
        case .orphanPages: "Сирота: есть в sitemap, входящих ссылок нет"
        case .deepPages: "Глубже \(t.maxClickDepth) кликов от главной"
        case .fewInlinks: "Мало входящих ссылок (1–\(t.fewInlinksMax))"
        case .nofollowInlinksOnly: "На страницу ведут только ссылки с nofollow"
        case .nonIndexableInlinksOnly: "На страницу ссылаются только неиндексируемые страницы"
        case .noInternalOutlinks: "Тупик: нет ссылок на другие внутренние страницы"
        case .tooManyInternalOutlinks: "Внутренних исходящих ссылок больше \(t.outInternalMax)"
        case .tooManyExternalOutlinks: "Внешних исходящих ссылок больше \(t.outExternalMax)"
        case .localhostLinks: "Ссылка на localhost или 127.0.0.1"
        case .protocolRelativeLinks: "Ссылка без протокола (//example.ru/)"
        case .blankWithoutNoopener: "Внешняя ссылка с target=\"_blank\" без noopener или noreferrer"
        case .emptyAnchors: "Внутренние ссылки с пустым анкором"
        case .nonDescriptiveAnchors: "Внутренние ссылки с неинформативным анкором"
        case .insecureLinks: "Внутренние ссылки на http:// с https-страницы"
        case .brokenAnchors: "Ссылка на якорь #id, которого нет на странице"
        case .urlUnderscore: "Подчёркивание в адресе"
        case .urlDoubleSlash: "Двойной слэш в адресе"
        case .urlSpace: "Пробел в адресе"
        case .urlRepeatedSegment: "Повтор сегмента в адресе (/catalog/catalog/)"
        case .urlTooLong: "Адрес длиннее \(t.urlMax) символов"
        case .urlParameters: "Параметры в адресе"
        case .urlInternalSearch: "Страница внутреннего поиска (?s=, /search)"
        case .duplicateContent: "Полный дубль текста"
        case .nearDuplicateContent: "Почти дубль: текст совпадает на \(t.nearDuplicatePercent) % и больше"
        case .lowWordCount: "Меньше \(t.minWords) слов"
        case .imagesWithoutAlt: "Картинки без атрибута alt"
        case .imagesEmptyAlt: "Картинки с пустым alt"
        case .imagesLongAlt: "Alt длиннее \(t.altMax) символов"
        case .jsRenderedContent: "Похоже, часть содержимого рисует JavaScript"
        case .mixedContent: "Смешанный контент: ресурсы по http:// на https-странице"
        case .jsonLDInvalid: "JSON-LD не разбирается"
        case .schemaFieldMissing: "Микроразметка: нет обязательного поля"
        }
    }

    /// Признаки, что содержимое страницы рисует JavaScript, по HTML ответа сервера.
    /// shortcut: пороги (20 адресов, 10 слов) подобраны 2026-12-02 по одному реальному сайту и публичным (прототип – 10 страниц, проверка CLI – 7 сайтов); контент,
    /// который скрипт загружает запросом к серверу, так не виден. Переделать, когда появится отрисовка через WKWebView (этап 3).
    public static func looksClientRendered(_ h: HTMLInfo) -> Bool {
        looksClientRendered(scriptOnlyLinks: h.scriptOnlyLinks, anchorTargets: h.anchorTargets, scriptCount: h.scriptCount, words: h.totalWords ?? h.wordCount)
    }

    /// `words` – слова всей страницы: меню и подвал в HTML значат, что она не пустая (P-5). В обходах старше 2026-12-02
    /// счётчиков нет (nil) – ответ всегда «нет».
    static func looksClientRendered(scriptOnlyLinks: Int?, anchorTargets: Int?, scriptCount: Int?, words: Int) -> Bool {
        // Ссылки меню и каталога лежат данными в скриптах, а ссылок <a> на странице меньше, чем таких адресов.
        if let only = scriptOnlyLinks, only >= 20, only > (anchorTargets ?? 0) { return true }
        // Пустая оболочка приложения: скрипты есть, текста почти нет. Так же выглядит заглушка защиты от роботов.
        if let scriptCount, scriptCount > 0, words < 10 { return true }
        return false
    }

    /// Проблемы, которые точны только после завершения обхода.
    public var needsFullCrawl: Bool {
        switch self {
        case .titleDuplicate, .descriptionDuplicate, .h1Duplicate, .h2Duplicate, .duplicateContent, .urlVariantDuplicate,
             .orphanPages, .deepPages, .fewInlinks, .brokenInternalLinks, .linksToRedirects, .canonicalToNon200,
             .redirectChain, .redirectLoop, .hreflangNoReturn, .hreflangTargetNon200,
             .nofollowInlinksOnly, .nonIndexableInlinksOnly, .brokenAnchors, .nearDuplicateContent:
            true
        default:
            false
        }
    }
}

// MARK: - Результат анализа

public struct PageMetrics: Sendable, Equatable {
    public var depth: Int?
    public var inlinks = 0
    public var uniqueInlinks = 0
    public var outInternal = 0
    public var outExternal = 0
    public var brokenOutlinks = 0
    public var redirectOutlinks = 0
    public var nofollowOutlinks = 0
    public var canonicalTarget: Int32?
    public var indexability: Indexability = .indexable
    public var issues: [IssueID] = []
    /// Внутренний PageRank × число страниц графа (P-18): 1 – средняя страница. nil – страница не в графе
    /// (редирект, режим списка URL).
    public var weight: Double?
    /// Место по весу среди страниц графа, 1 – самый большой вес.
    public var weightRank: Int?
    /// Самая похожая страница, если сходство не ниже порога (P-747-7).
    public var nearDuplicate: NearDuplicate?
}

public struct RedirectInfo: Sendable, Equatable {
    public var finalId: Int32?
    public var finalURL: String
    public var finalStatus: Int
    public var hops: Int
    public var loop: Bool
}

/// Шаг цепочки редиректов для инспектора (п. 1.3): адрес и код ответа, `nil` – адрес не загружался.
public struct RedirectStep: Sendable, Equatable {
    public var url: String
    public var status: Int?
}

extension CrawlAnalyzer {
    /// Цепочка от страницы-редиректа до конечной страницы, каждый шаг с кодом. Последний шаг – первая страница
    /// не с кодом 3xx, адрес, который не загружался, или повтор адреса при петле. Для не-редиректа – пусто.
    static func redirectChain(from id: Int32, page: (Int32) throws -> PageRecord?, url: (Int32) throws -> String) rethrows -> [RedirectStep] {
        guard var cur = try page(id), cur.isRedirect else { return [] }
        func step(_ p: PageRecord) -> RedirectStep {
            RedirectStep(url: p.url, status: p.state == .fetched ? p.statusCode : nil)
        }
        var steps = [step(cur)]
        var visited: Set<Int32> = [cur.id]
        while cur.isRedirect {
            guard let next = cur.redirectTo else {
                if let url = cur.redirectURL { steps.append(RedirectStep(url: url, status: nil)) }
                break
            }
            guard let np = try page(next) else {
                steps.append(RedirectStep(url: try url(next), status: nil))
                break
            }
            steps.append(step(np))
            if !visited.insert(next).inserted { break }
            cur = np
        }
        return steps
    }
}

/// Правила анализа: по ним обходчик заполняет колонки `pages` (`SchemaV2.row`), а `StoreAnalyzer` считает проверки. Прежний анализ, по обходу
/// в памяти, – образец для тестов: Tests/SEOparsCoreTests/MemoryAnalyzer.swift.
public enum CrawlAnalyzer {
    static func key(_ s: String?) -> String? {
        guard let s else { return nil }
        let k = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return k.isEmpty ? nil : k
    }

    /// Ключ для поиска дублей URL, отличающихся слэшем на конце или регистром пути.
    static func variantKey(_ url: String) -> String {
        var u = url.lowercased()
        if let q = u.firstIndex(of: "?") {
            let path = u[..<q]
            if path.hasSuffix("/"), path.filter({ $0 == "/" }).count > 3 { u = String(path.dropLast()) + u[q...] }
        } else if u.hasSuffix("/"), u.filter({ $0 == "/" }).count > 3 {
            u.removeLast()
        }
        return u
    }

    static let isoLanguages = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier).filter { $0.count == 2 })
    /// EU, EZ, UN, QO есть в списке Foundation, но это зарезервированные коды, а не страны ISO 3166-1.
    /// Google: EU, UN и UK в hreflang не действуют (developers.google.com, «Localized versions», проверено 2026-11-11).
    static let isoRegions = Set(Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 && $0.allSatisfy(\.isLetter) })
        .subtracting(["EU", "EZ", "UN", "QO"])

    /// Код hreflang: `x-default` или язык ISO 639-1, затем необязательные письменность ISO 15924 (4 буквы)
    /// и регион ISO 3166-1 alpha-2 через дефис: `ru`, `en-GB`, `zh-Hant-TW`. `ru-RUS`, `en-UK`, `en_US` — неверные.
    public static func isValidHreflang(_ code: String) -> Bool {
        let c = code.trimmingCharacters(in: .whitespaces)
        if c.lowercased() == "x-default" { return true }
        var parts = c.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, isoLanguages.contains(parts.removeFirst().lowercased()) else { return false }
        if let script = parts.first, script.count == 4 {
            guard Locale.Script(script.prefix(1).uppercased() + script.dropFirst().lowercased()).isISOScript else { return false }
            parts.removeFirst()
        }
        if let region = parts.first {
            guard isoRegions.contains(region.uppercased()) else { return false }
            parts.removeFirst()
        }
        return parts.isEmpty
    }

    /// Адрес в canonical – не полный адрес страницы: неполный (`/page`, `//example.ru/page`), пустой, не разбирается (`http://`) или вообще не
    /// страница (`mailto:`). Без базового адреса нормализация ни один из них не примет.
    public static func isIncompleteURL(_ href: String) -> Bool { URLNormalizer().normalize(href) == nil }

    static func hasSkippedLevel(_ headings: [Heading]) -> Bool {
        var prev = 0
        for h in headings {
            if prev > 0, h.level > prev + 1 { return true }
            prev = h.level
        }
        return false
    }

    /// `canonicalized` – первый canonical ведёт на другой адрес. Запрет robots.txt – раньше кода ответа: робот, который его соблюдает, кода не увидит,
    /// и в режимах «Соблюдать» и «Игнорировать, но предупреждать» закрыты одни и те же страницы.
    static func indexability(_ r: TargetResponse, noindex: @autoclosure () -> Bool, canonicalized: Bool) -> Indexability {
        if r.isClosed { return .blockedByRobots }
        if r.state == .failed { return .failed }
        if r.isRedirect { return .redirect(r.status) }
        if r.isRateLimited { return .notChecked }
        if r.status != 200 { return .status(r.status) }
        if noindex() { return .noindex }
        return canonicalized ? .canonicalized : .indexable
    }

    static func isNoindex(_ p: PageRecord, preset: UserAgentPreset) -> Bool {
        let (directives, bot) = robotsDirectives(of: p, preset: preset)
        return hasNoindex(directives) || xRobotsNoindex(p.xRobotsTag, bot: bot)
    }

    /// Конец цепочки редиректов. `next` – загруженная страница, на которую ведёт эта, `nil` – дальше обходчик не ходил.
    static func followRedirects(from start: Int32, next: (Int32) -> Int32?, isRedirect: (Int32) -> Bool) -> (last: Int32, hops: Int, loop: Bool) {
        var hops = 1, visited: Set<Int32> = [start], last = start
        while let n = next(last) {
            if !visited.insert(n).inserted { return (last, hops, true) }
            last = n
            guard isRedirect(n) else { break }
            hops += 1
        }
        return (last, hops, false)
    }

    /// Значения meta robots и meta своего робота, имя робота для префикса в X-Robots-Tag.
    static func robotsDirectives(of p: PageRecord, preset: UserAgentPreset) -> (values: [String], bot: String) {
        let base = p.html?.metaRobots ?? []
        switch preset {
        case .googlebot: return (base + (p.html?.metaGooglebot ?? []), "googlebot")
        case .yandexbot: return (base + (p.html?.metaYandex ?? []), "yandex")
        case .seopars, .custom: return (base + (p.html?.metaGooglebot ?? []) + (p.html?.metaYandex ?? []), "")
        }
    }

    /// meta robots или X-Robots-Tag запрещают переходить по ссылкам страницы (P-18): их вес пропадает, как у nofollow.
    static func hasNofollow(_ p: PageRecord, preset: UserAgentPreset) -> Bool {
        let (directives, bot) = robotsDirectives(of: p, preset: preset)
        return hasDirective(directives, ["nofollow", "none"]) || xRobotsDirective(p.xRobotsTag, bot: bot, ["nofollow", "none"])
    }

    static func hasNoindex(_ values: [String]) -> Bool { hasDirective(values, ["noindex", "none"]) }

    static func hasDirective(_ values: [String], _ names: Set<String>) -> Bool {
        values.contains { v in
            v.lowercased().split(separator: ",").contains { names.contains($0.trimmingCharacters(in: .whitespaces)) }
        }
    }

    static func xRobotsNoindex(_ header: String, bot: String) -> Bool { xRobotsDirective(header, bot: bot, ["noindex", "none"]) }

    /// X-Robots-Tag может быть с префиксом робота: `googlebot: noindex`.
    static func xRobotsDirective(_ header: String, bot: String, _ names: Set<String>) -> Bool {
        guard !header.isEmpty else { return false }
        var currentBot = ""
        for part in header.lowercased().split(separator: ",") {
            var d = part.trimmingCharacters(in: .whitespaces)
            if let colon = d.firstIndex(of: ":") {
                let prefix = d[..<colon].trimmingCharacters(in: .whitespaces)
                if !["unavailable_after", "max-snippet", "max-image-preview", "max-video-preview"].contains(prefix) {
                    currentBot = prefix
                    d = d[d.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
            let applies = currentBot.isEmpty || bot.isEmpty || bot.hasPrefix(currentBot) || currentBot.hasPrefix(bot)
            if applies, names.contains(d) { return true }
        }
        return false
    }
}
