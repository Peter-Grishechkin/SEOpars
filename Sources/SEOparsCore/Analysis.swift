import Foundation

// MARK: - Данные обхода в памяти

/// Всё, что известно об обходе. Значение (struct), чтобы анализ шёл на снимке в фоне.
public struct CrawlData: Sendable {
    public var config: CrawlConfig
    public var urls: [String] = []
    public var pages: [PageRecord] = []
    public var pageIndex: [Int32: Int] = [:]
    public var links: [LinkRecord] = []
    public var sitemapIds: Set<Int32> = []
    /// Файлы sitemap, где записан URL (№ 104). В обходах старше 2026-11-12 пусто.
    public var sitemapFiles: [Int32: [String]] = [:]
    public var startId: Int32?
    public var robotsText: String?

    public init(config: CrawlConfig) { self.config = config }

    public init(stored: StoredCrawl) {
        config = stored.config
        urls = stored.urls
        pages = stored.pages
        for (i, p) in pages.enumerated() { pageIndex[p.id] = i }
        links = stored.links
        sitemapIds = Set(stored.sitemapIds)
        addSitemapFiles(stored.sitemapFiles)
        startId = stored.startId
        robotsText = stored.robotsText
    }

    mutating func addSitemapFiles(_ entries: [SitemapEntry]) {
        for e in entries where !(sitemapFiles[e.id]?.contains(e.file) ?? false) {
            sitemapFiles[e.id, default: []].append(e.file)
        }
    }

    /// Дописывает новое из файла обхода; `c.urls` начинаются с id, равного `urls.count`.
    mutating func apply(_ c: StoredChanges) {
        urls += c.urls
        for p in c.pages {
            if let i = pageIndex[p.id] { pages[i] = p }
            else {
                pageIndex[p.id] = pages.count
                pages.append(p)
            }
        }
        links += c.links
        guard let s = c.start else { return }
        sitemapIds.formUnion(s.sitemapIds)
        addSitemapFiles(s.sitemapFiles)
        startId = s.startId
        robotsText = s.robotsText
    }

    public func url(_ id: Int32) -> String {
        let i = Int(id)
        return i >= 0 && i < urls.count ? urls[i] : ""
    }

    public func page(_ id: Int32) -> PageRecord? {
        pageIndex[id].map { pages[$0] }
    }

    /// Слова и хеши обхода – по всему тексту страницы, без области контента (P-5): обход старше 2026-12-21 или список исключений
    /// пуст. `nil` – страниц с HTML ещё нет.
    public var countsWholeText: Bool? {
        guard let h = pages.first(where: { $0.html != nil })?.html else { return nil }
        return h.totalWords == nil || config.contentExclusion.summary.isEmpty
    }
}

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

    public init(_ issues: [IssueID: [Int32]]) {
        for (id, pages) in issues {
            switch id.severity {
            case .error: errors += pages.count
            case .warning: warnings += pages.count
            case .notice: notices += pages.count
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
    case title, description, h1, headings, responses, indexing, markup, hreflang, links, urls, content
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
        }
    }

    public var severity: IssueSeverity {
        switch self {
        case .titleMissing, .h1Missing, .client4xx, .server5xx, .connectionError, .redirectLoop,
             .brokenInternalLinks, .canonicalToNon200, .duplicateContent, .titleDuplicate, .canonicalMultipleDifferent,
             .headInvalidElement, .localhostLinks, .mixedContent:
            .error
        case .titleTooLong, .titleTooShort, .titleMultiple, .descriptionMissing, .descriptionDuplicate,
             .descriptionMultiple, .h1Multiple, .h1Empty, .h1Duplicate, .redirectChain, .noindex,
             .nonIndexableInSitemap, .linksToRedirects, .orphanPages, .urlVariantDuplicate, .headingEmpty, .slowResponse,
             .imagesWithoutAlt, .canonicalMultipleSame, .nofollowInlinksOnly, .nonIndexableInlinksOnly,
             .hreflangNoReturn, .hreflangNoSelf, .hreflangNoXDefault, .hreflangTargetNon200, .hreflangInvalidCode,
             .metaRefresh, .nonHTMLContentType, .headBodyMultiple, .headBodyMissing, .jsRenderedContent, .rateLimited429,
             .tooManyInternalOutlinks, .emptyAnchors, .insecureLinks, .brokenAnchors, .nearDuplicateContent,
             .urlUnderscore, .urlDoubleSlash, .urlSpace, .urlRepeatedSegment, .urlInternalSearch:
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
        case .canonicalRelative: "Canonical с относительным адресом"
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
        }
    }

    /// Что сделать с проблемой (№ 117): для вкладки «Проблемы» и колонки в `issues.csv`. Тексты свои, не из Screaming Frog.
    /// Без `default`: новая проверка не соберётся без своего текста.
    public func howToFix(_ t: Thresholds) -> String {
        let guide = "Порог – рабочий ориентир SEOpars, а не норма Яндекса или Google, меняется в «Порогах и настройках»."
        switch self {
        case .titleMissing:
            return "Пропишите title: о чём страница и чем она отличается от соседних. В CMS это обычно поле «SEO-заголовок» или шаблон title для раздела."
        case .titleDuplicate:
            return "Сделайте title каждой страницы своим: добавьте отличие — товар, раздел, город, номер страницы. Если страницы на самом деле одинаковые, оставьте одну, а остальные склейте редиректом 301 или canonical."
        case .titleTooShort:
            return "Допишите title: что на странице, для кого, где. " + guide
        case .titleTooLong:
            return "Сократите title: главное — в начало, название сайта и служебные хвосты — в конец или убрать. " + guide
        case .titleMultiple:
            return "Оставьте один <title>. Второй обычно выводит тема или второй SEO-плагин: найдите, кто добавляет лишний, и отключите вывод."
        case .descriptionMissing:
            return "Добавьте meta description: одно-два предложения о содержании страницы. Без него поисковик соберёт сниппет из текста страницы сам."
        case .descriptionDuplicate:
            return "Напишите description под каждую страницу или задайте шаблон с переменными: название товара, раздел, цена."
        case .descriptionTooShort:
            return "Расширьте description: о чём страница и чем она полезна. " + guide
        case .descriptionTooLong:
            return "Сократите description, важное — в первую фразу. " + guide
        case .descriptionMultiple:
            return "Оставьте один meta description. Лишний обычно выводит тема или второй SEO-плагин."
        case .h1Missing:
            return "Добавьте один заголовок H1 с темой страницы. Часто название страницы оформлено крупным шрифтом в <div> или <p> вместо <h1>."
        case .h1Multiple:
            return "Оставьте один H1, остальные заголовки сделайте H2. Обычно лишний H1 — логотип или заголовки блоков в шаблоне."
        case .h1Empty:
            return "Впишите в H1 текст или удалите пустой тег. Если в H1 только картинка, добавьте рядом текст."
        case .h1Duplicate:
            return "Сделайте H1 разным на разных страницах: уточните товар, раздел, город. Если страницы на самом деле одинаковые, склейте их редиректом 301 или canonical."
        case .h1EqualsTitle:
            return "Это не ошибка. При желании сделайте title полнее (с уточнением или городом), а H1 — короче и проще для читателя."
        case .h1TooLong:
            return "Сократите H1 до сути, подробности перенесите в подзаголовок или первый абзац. " + guide
        case .headingSkippedLevel:
            return "Поставьте уровни по порядку: после H2 — H3, а не H4. Если тег выбран ради размера шрифта, задайте размер в CSS."
        case .headingEmpty:
            return "Удалите пустые теги H2–H6 или впишите в них текст. Их часто оставляют пустые блоки конструктора."
        case .headingBeforeH1:
            return "Сделайте H1 первым заголовком страницы. Подписи в шапке, меню и боковой колонке разметьте обычными элементами со стилями, а не H2–H6."
        case .h2Missing:
            return "Разбейте длинный текст подзаголовками H2. На короткой служебной странице (контакты, корзина) можно ничего не менять."
        case .h2TooLong:
            return "Сократите H2 до короткой подписи раздела. " + guide
        case .h2Duplicate:
            return "Одинаковый первый H2 — обычно заголовок шаблонного блока («Похожие товары», «Отзывы»). Поставьте выше него H2 по теме страницы или разметьте заголовок блока без H2."
        case .client4xx:
            return "Если страница нужна — верните её. Если удалена навсегда — поставьте редирект 301 на близкую по смыслу страницу или оставьте 404 и уберите ссылки на неё (вкладка «Входящие» инспектора)."
        case .rateLimited429:
            return "Это не ошибка страницы: сайт не ответил обходчику, потому что запросы шли слишком часто. Обойдите сайт заново с большей паузой и меньшим числом потоков, тогда адрес будет проверен."
        case .server5xx:
            return "Причину ищите в логах сервера или CMS. Если ошибка то появляется, то нет, перепроверьте адрес позже и уменьшите число потоков обхода."
        case .connectionError:
            return "Проверьте, открывается ли адрес в браузере. Тайм-аут и обрыв бывают от защиты от ботов или перегрузки сервера: уменьшите потоки, увеличьте задержку и тайм-аут в настройках обхода."
        case .redirect3xx:
            return "Это не ошибка. Проверьте, что редирект нужен и ведёт куда надо, а внутренние ссылки на этот адрес замените конечным адресом."
        case .redirectChain:
            return "Настройте редирект сразу на конечный адрес, без промежуточных шагов (весь путь — во вкладке «Редиректы»), и замените внутренние ссылки конечным адресом."
        case .redirectLoop:
            return "Разорвите петлю: один из адресов должен отдавать 200. Обычно петлю создают два противоречащих правила, например про слэш на конце в настройках сервера и в CMS."
        case .slowResponse:
            return "Сначала перепроверьте страницу отдельно: ответ мог замедлиться от нагрузки самого обхода. Если подтверждается — смотрите кэширование страниц, медленные запросы к базе, тяжёлые плагины. " + guide
        case .metaRefresh:
            return "Если страница переехала, замените meta refresh редиректом 301 на сервере. Если страница перезагружает саму себя ради свежих данных, обновляйте их скриптом без перезагрузки."
        case .nonHTMLContentType:
            return "Настройте сервер или CMS, чтобы HTML отдавался с заголовком «Content-Type: text/html; charset=utf-8» (или с вашей кодировкой). С text/plain браузер показывает код страницы как текст."
        case .noindex:
            return "Если страница должна быть в поиске, уберите noindex из meta robots или заголовка X-Robots-Tag. Если она закрыта специально, достаточно убрать её из sitemap."
        case .canonicalOther:
            return "Для дублей (фильтры, сортировки, версии для печати) это нормально. Если страница самостоятельная и должна быть в поиске, поставьте canonical на неё саму."
        case .canonicalToNon200:
            return "Укажите в canonical адрес, который отдаёт 200: не редирект, не ошибку и не адрес, закрытый в robots.txt."
        case .nonIndexableInSitemap:
            return "Уберите из sitemap адреса с noindex, редиректами, ошибками и canonical на другую страницу: в sitemap — только страницы для индекса. Обычно это настройка генератора sitemap в CMS."
        case .blockedByRobots:
            return "Если адрес должен индексироваться, уберите или уточните правило robots.txt (сработавшее — в колонке «Правило robots.txt»). Если закрыт специально, ничего делать не нужно."
        case .urlVariantDuplicate:
            return "Выберите один вариант адреса (со слэшем на конце или без, в нижнем регистре), настройте на него редирект 301 с остальных и ставьте ссылки только на него."
        case .canonicalMissing:
            return "Добавьте <link rel=\"canonical\"> с полным адресом самой страницы. В большинстве SEO-плагинов CMS это одна настройка."
        case .canonicalMultipleSame:
            return "Оставьте один canonical. Повтор обычно появляется, когда его выводят и тема, и SEO-плагин."
        case .canonicalMultipleDifferent:
            return "Оставьте один canonical с нужным адресом и найдите, откуда берётся второй: тема, плагин или заголовок Link от сервера."
        case .canonicalRelative:
            return "Укажите в canonical полный адрес со схемой и доменом, например https://example.ru/page/."
        case .notInSitemap:
            return "Добавьте страницу в sitemap. Если она не должна быть в поиске (служебная страница, дубль), закройте её noindex или поставьте canonical на основную."
        case .inMultipleSitemaps:
            return "Оставьте адрес в одном файле sitemap. Повтор обычно значит, что sitemap собирают два генератора или разделы пересекаются."
        case .headInvalidElement:
            return "Перенесите в <body> элемент, на котором оборвался <head> (он показан в инспекторе), или поставьте canonical и meta robots выше него. В <head> допустимы только title, meta, link, script, style, base, noscript и template."
        case .headBodyMultiple:
            return "Оставьте по одному <head> и <body>. Лишний тег обычно приходит из шаблона или вставки — виджета, кода счётчика, куска другой HTML-страницы."
        case .headBodyMissing:
            return "Добавьте явные <head> и <body>. HTML разрешает их опускать, но без них легко не заметить, как canonical и meta robots оказались в <body>."
        case .brokenInternalLinks:
            return "Замените или удалите ссылки на адреса с ошибкой. Список — вкладка «Исходящие» инспектора или «Ссылки» с фильтром «Битые»."
        case .linksToRedirects:
            return "Замените в ссылках адрес на конечный адрес редиректа. Список — «Ссылки» → «На редирект»."
        case .internalNofollow:
            return "Уберите rel=\"nofollow\" у ссылок на страницы, которые должны быть в поиске. Страницу, которая в поиске не нужна, закройте noindex, а не ссылку на неё."
        case .orphanPages:
            return "Поставьте на страницу ссылки из меню, раздела или похожих страниц. Если страница устарела, уберите её из sitemap."
        case .deepPages:
            return "Сократите путь от главной: ссылки из меню и разделов, блоки «Популярное», пагинация с номерами страниц. " + guide
        case .fewInlinks:
            return "Добавьте ссылки на страницу из близких по теме разделов и материалов. " + guide
        case .nofollowInlinksOnly:
            return "Уберите nofollow хотя бы у части ссылок на эту страницу или поставьте на неё обычную ссылку из меню или раздела."
        case .nonIndexableInlinksOnly:
            return "Поставьте на страницу ссылку с индексируемой страницы: из меню, раздела или похожего материала."
        case .noInternalOutlinks:
            return "Добавьте ссылки на связанные страницы: раздел, похожие товары, следующий шаг. Если ссылки строит JavaScript, проверьте, что они есть в исходном HTML."
        case .tooManyInternalOutlinks:
            return "Обычно столько ссылок даёт мегаменю, которое выводится на каждой странице. Оставьте в меню разделы и главные подразделы, остальное – на страницах разделов. " + guide
        case .tooManyExternalOutlinks:
            return "Проверьте, что все внешние ссылки нужны и ведут туда, куда надо: сквозные блоки партнёров и соцсетей, ссылки из комментариев. Рекламные пометьте rel=\"sponsored\", чужие – rel=\"ugc\". " + guide
        case .localhostLinks:
            return "Замените адрес рабочим или удалите ссылку: localhost и 127.0.0.1 открываются только на компьютере разработчика. Проверьте шаблон и базу – такие ссылки остаются после переноса сайта с тестовой копии."
        case .protocolRelativeLinks:
            return "Укажите адрес с протоколом: https://example.ru/. Без протокола ссылка берёт его у страницы, а на странице по http поведёт на http."
        case .blankWithoutNoopener:
            return "Добавьте rel=\"noopener\". Современные браузеры делают это сами, атрибут нужен для старых: без него открытая страница может подменить адрес вкладки, из которой её открыли."
        case .emptyAnchors:
            return "Впишите в ссылку текст, а картинке-ссылке – alt: по ним поисковик понимает, о чём страница, на которую она ведёт. У ссылки-иконки можно задать aria-label. Пустую ссылку без картинки удалите."
        case .nonDescriptiveAnchors:
            return "Замените «подробнее» и «здесь» названием страницы, на которую ведёт ссылка: «условия доставки», а не «подробнее». На карточке в каталоге сделайте ссылкой и название товара. Список фраз меняется в «Порогах и настройках»."
        case .insecureLinks:
            return "Замените в ссылках http:// на https://: каждая такая ссылка – лишний редирект или http-копия страницы. Чаще всего адреса остаются в меню, шаблоне и текстах после переезда на https."
        case .brokenAnchors:
            return "Проверьте, есть ли у нужного заголовка или блока id и совпадает ли он с адресом ссылки, включая регистр. Чаще всего заголовок переименовали, а оглавление осталось старым. Если блок убрали, уберите и пункт оглавления."
        case .urlUnderscore:
            return "Google советует разделять слова в адресе дефисом, а не подчёркиванием. Новым страницам давайте адреса с дефисом. Старые меняйте только вместе с редизайном или переездом: нужен редирект 301 и правка ссылок."
        case .urlDoubleSlash:
            return "Найдите, где адрес собирается с лишним слэшем (шаблон ссылки, базовый адрес в настройках), исправьте ссылки и поставьте редирект 301 на адрес с одним слэшем."
        case .urlSpace:
            return "Уберите пробел или замените его дефисом и поставьте редирект 301 со старого адреса. Часто пробел попадает в адрес из названия файла или из конца ссылки в тексте."
        case .urlRepeatedSegment:
            return "Проверьте, откуда взялся адрес: обычно в ссылке нет слэша в начале, и «catalog/» на странице /catalog/ ведёт на /catalog/catalog/. Поставьте полный путь, а лишний адрес пусть отдаёт 404 или редирект 301."
        case .urlTooLong:
            return "Для новых страниц делайте адреса короче: раздел и суть, без повтора всего заголовка. Работающий адрес ради длины не меняйте. " + guide
        case .urlParameters:
            return "Если это фильтр, сортировка или метка, поставьте canonical на адрес без параметров, а для Яндекса опишите параметр в Clean-param. Страницу фильтра, которая нужна в поиске, переведите на обычный адрес. Параметр, который ничего не меняет, добавьте в «Игнорировать параметры» в настройках обхода."
        case .urlInternalSearch:
            return "Закройте страницы поиска от индексации (noindex или robots.txt) и уберите на них ссылки. Нужную для поиска подборку сделайте обычной страницей раздела. Если страница уже закрыта, ничего делать не нужно."
        case .hreflangNoReturn:
            return "Добавьте на страницу-перевод hreflang обратно на эту страницу: каждая языковая версия перечисляет все версии, включая себя."
        case .hreflangNoSelf:
            return "Добавьте в набор hreflang ссылку страницы на саму себя с её кодом языка."
        case .hreflangNoXDefault:
            return "Добавьте hreflang=\"x-default\" на версию для остальных языков — обычно главную или страницу выбора языка."
        case .hreflangTargetNon200:
            return "Укажите в hreflang адреса, которые отдают 200: без редиректов и ошибок."
        case .hreflangInvalidCode:
            return "Исправьте код: язык по ISO 639-1 и при необходимости регион по ISO 3166-1 через дефис — ru, en-GB, а не ru-RUS или en-UK."
        case .duplicateContent:
            return "Оставьте одну страницу, остальные склейте редиректом 301 или canonical. Если страницы должны быть разными, сделайте разным их текст."
        case .nearDuplicateContent:
            return "Сравните страницу с самой похожей. Если это одно и то же (цвет, размер, город без своих условий), оставьте одну, остальные склейте редиректом 301 или canonical. Если страницы нужны обе, допишите каждой свой текст: характеристики, условия, отзывы. " + guide
        case .lowWordCount:
            return "Если страница должна приводить посетителей из поиска, добавьте полезный текст. На контактах, корзине и подобных страницах можно ничего не менять. Меню, шапка и подвал в счёт не идут – список меняется в настройках нового обхода, «Область контента». " + guide
        case .imagesWithoutAlt:
            return "Добавьте атрибут alt: у содержательной картинки — короткое описание, у декоративной — пустой alt=\"\"."
        case .imagesEmptyAlt:
            return "Проверьте, что пустой alt стоит только у декоративных картинок. Товару, схеме, фото нужен текст."
        case .imagesLongAlt:
            return "Сократите alt до короткого описания картинки, без перечня ключевых слов. " + guide
        case .jsRenderedContent:
            return "Откройте страницу на вкладке «JavaScript» инспектора и сравните её с ответом сервера. То, что появилось только после JavaScript – H1, текст, меню, ссылки на товары, – рисует JavaScript: SEOpars и роботы, которые не выполняют скрипты, этого не видят. Отдавайте H1, основной текст и ссылки меню и каталога в HTML ответа сервера (серверная отрисовка или пререндеринг), а кнопку «Показать ещё» дополните ссылками на страницы пагинации."
        case .mixedContent:
            return "Замените http:// на https:// в адресах картинок, скриптов и стилей. Если чужой сервер не отвечает по https, перенесите файл к себе. Адреса чаще всего остаются в шаблоне и в текстах после переезда на https, а у всех файлов сразу – из-за <base href=\"http://…\">."
        }
    }

    /// Признаки, что содержимое страницы рисует JavaScript, по HTML ответа сервера.
    /// shortcut: пороги (20 адресов, 10 слов) подобраны 2026-12-02 по одному реальному сайту и публичным (прототип – 10 страниц, проверка CLI – 7 сайтов); контент,
    /// который скрипт загружает запросом к серверу, так не виден. Переделать, когда появится отрисовка через WKWebView (этап 3).
    public static func looksClientRendered(_ h: HTMLInfo) -> Bool {
        // Ссылки меню и каталога лежат данными в скриптах, а ссылок <a> на странице меньше, чем таких адресов.
        if let only = h.scriptOnlyLinks, only >= 20, only > (h.anchorTargets ?? 0) { return true }
        // Пустая оболочка приложения: скрипты есть, текста почти нет. Так же выглядит заглушка защиты от роботов.
        // Слова – по всей странице: меню и подвал в HTML значат, что она не пустая (P-5).
        if let scripts = h.scriptCount, scripts > 0, h.totalWords ?? h.wordCount < 10 { return true }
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
    /// Все canonical страницы (HTML и заголовок Link) после нормализации, по порядку.
    public var canonicalTargets: [Int32] = []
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
    public static func redirectChain(from id: Int32, in data: CrawlData) -> [RedirectStep] {
        guard var cur = data.page(id), cur.isRedirect else { return [] }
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
            guard let np = data.page(next) else {
                steps.append(RedirectStep(url: data.url(next), status: nil))
                break
            }
            steps.append(step(np))
            if !visited.insert(next).inserted { break }
            cur = np
        }
        return steps
    }
}

public struct CrawlAnalysis: Sendable {
    public var metrics: [Int32: PageMetrics] = [:]
    public var issues: [IssueID: [Int32]] = [:]
    public var redirects: [Int32: RedirectInfo] = [:]
    /// Индексы ссылок в `CrawlData.links` по цели и по источнику.
    public var inlinks: [Int32: [Int]] = [:]
    public var outlinks: [Int32: [Int]] = [:]
    public var linkCount = 0
    public var pageCount = 0
    /// Граф ссылок и вес страниц (P-18). nil – режим списка URL.
    public var pageRank: PageRankResult?

    public init() {}
    public static let empty = CrawlAnalysis()
}

public enum CrawlAnalyzer {
    public static func analyze(_ data: CrawlData) -> CrawlAnalysis {
        var a = CrawlAnalysis()
        let t = data.config.thresholds
        a.linkCount = data.links.count
        a.pageCount = data.pages.count
        for p in data.pages { a.metrics[p.id] = PageMetrics() }

        // 1. Ссылки: индексы, входящие/исходящие, битые.
        var uniqueSources: [Int32: Set<Int32>] = [:]
        var adjacency: [Int32: [Int32]] = [:]
        /// Цели hreflang по странице-источнику.
        var hreflangTargets: [Int32: [Int32]] = [:]
        /// № 102: цели, на которые есть хоть одна внутренняя ссылка без nofollow с другой страницы,
        /// и страницы, у которых есть внутренняя ссылка на другую страницу (ссылка на себя тупик не отменяет).
        var followedTargets: Set<Int32> = []
        var linksToOthers: Set<Int32> = []
        /// Проверки по отдельным ссылкам (P-12, P-747-11, P-747-12): что нужно от каждого адреса, разобранные анкоры, итог по страницам.
        let linkChecks = LinkChecks(data.config)
        let addresses = data.urls.map(LinkChecks.Address.init)
        func address(_ id: Int32) -> LinkChecks.Address { addresses.indices.contains(Int(id)) ? addresses[Int(id)] : LinkChecks.Address("") }
        var anchorIssues: [String: IssueID?] = [:]
        var linkIssues: [Int32: Set<IssueID>] = [:]
        for (i, l) in data.links.enumerated() {
            a.outlinks[l.source, default: []].append(i)
            a.inlinks[l.target, default: []].append(i)
            switch l.kind {
            case .canonical:
                if a.metrics[l.source]?.canonicalTarget == nil { a.metrics[l.source]?.canonicalTarget = l.target }
                a.metrics[l.source]?.canonicalTargets.append(l.target)
                continue
            case .redirect:
                if !l.external { adjacency[l.source, default: []].append(l.target) }
                continue
            case .hreflang:
                hreflangTargets[l.source, default: []].append(l.target)
                continue
            case .anchor, .image:
                break
            }
            for i in linkChecks.issues(l, source: address(l.source), target: address(l.target), anchors: &anchorIssues) {
                linkIssues[l.source, default: []].insert(i)
            }
            if l.external {
                a.metrics[l.source]?.outExternal += 1
                continue
            }
            a.metrics[l.source]?.outInternal += 1
            adjacency[l.source, default: []].append(l.target)
            if l.rel.contains(.nofollow) { a.metrics[l.source]?.nofollowOutlinks += 1 }
            if l.target != l.source {
                a.metrics[l.target]?.inlinks += 1
                uniqueSources[l.target, default: []].insert(l.source)
                linksToOthers.insert(l.source)
                if !l.rel.contains(.nofollow) { followedTargets.insert(l.target) }
            }
            if let target = data.page(l.target) {
                if target.state == .failed || (target.statusCode >= 400 && !target.isRateLimited) { a.metrics[l.source]?.brokenOutlinks += 1 }
                else if target.isRedirect { a.metrics[l.source]?.redirectOutlinks += 1 }
            }
        }
        for (id, set) in uniqueSources { a.metrics[id]?.uniqueInlinks = set.count }

        // 2. Глубина: кратчайший путь по ссылкам от стартовой страницы.
        if data.config.mode == .spider, let start = data.startId {
            var depth: [Int32: Int] = [start: 0]
            var queue = [start]
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                // Идём дальше только от загруженных страниц.
                guard data.pageIndex[cur] != nil, let d = depth[cur] else { continue }
                for next in adjacency[cur] ?? [] where depth[next] == nil {
                    depth[next] = d + 1
                    queue.append(next)
                }
            }
            for (id, d) in depth where a.metrics[id] != nil { a.metrics[id]?.depth = d }
        }

        // 3. Редиректы: конечная точка и число шагов.
        for p in data.pages where p.isRedirect {
            var hops = 1
            var visited: Set<Int32> = [p.id]
            var cur = p
            var loop = false
            while let next = cur.redirectTo, let np = data.page(next) {
                if visited.contains(next) { loop = true; break }
                visited.insert(next)
                cur = np
                if np.isRedirect { hops += 1 } else { break }
            }
            let finalURL = cur.isRedirect ? (cur.redirectURL ?? cur.url) : cur.url
            a.redirects[p.id] = RedirectInfo(finalId: cur.isRedirect ? cur.redirectTo : cur.id, finalURL: finalURL,
                                             finalStatus: cur.isRedirect ? (data.page(cur.redirectTo ?? -1)?.statusCode ?? 0) : cur.statusCode,
                                             hops: hops, loop: loop)
        }

        // 3а. Внутренний PageRank (P-18): только в режиме «паук», в списке URL граф неполный, как и входящие.
        if data.config.mode == .spider {
            let pr = PageRank.run(data, analysis: a)
            for (n, id) in pr.graph.pages.enumerated() {
                a.metrics[id]?.weight = pr.weight[n]
                a.metrics[id]?.weightRank = Int(pr.rank[n])
            }
            a.pageRank = pr
        }

        // 4. Индексируемость.
        let preset = data.config.userAgentPreset
        for p in data.pages {
            let ct = a.metrics[p.id]?.canonicalTarget
            a.metrics[p.id]?.indexability = indexability(of: p, canonicalTarget: ct, preset: preset)
        }

        // 5. Дубли среди индексируемых страниц с контентом.
        var titles: [String: [Int32]] = [:]
        var descs: [String: [Int32]] = [:]
        var h1s: [String: [Int32]] = [:]
        var h2s: [String: [Int32]] = [:]
        var hashes: [String: [Int32]] = [:]
        var variants: [String: [Int32]] = [:]
        for p in data.pages where p.isContentPage && a.metrics[p.id]?.indexability.isIndexable == true {
            guard let h = p.html else { continue }
            if let s = key(h.title) { titles[s, default: []].append(p.id) }
            if let s = key(h.description) { descs[s, default: []].append(p.id) }
            if let s = key(h.h1s.first) { h1s[s, default: []].append(p.id) }
            if let s = key(h.firstH2) { h2s[s, default: []].append(p.id) }
            if !h.contentHash.isEmpty, h.wordCount > 0 { hashes[h.contentHash, default: []].append(p.id) }
            variants[variantKey(p.url), default: []].append(p.id)
        }
        for (id, near) in nearDuplicates(data, pages: data.pages.indices.filter { i in
            let p = data.pages[i]
            return p.isContentPage && (!t.nearDuplicateIndexableOnly || a.metrics[p.id]?.indexability.isIndexable == true)
        }) { a.metrics[id]?.nearDuplicate = near }
        func dupSet(_ m: [String: [Int32]]) -> Set<Int32> {
            Set(m.values.filter { $0.count > 1 }.flatMap { $0 })
        }
        let dupTitles = dupSet(titles), dupDescs = dupSet(descs), dupH1 = dupSet(h1s), dupH2 = dupSet(h2s)
        let dupContent = dupSet(hashes), dupVariants = dupSet(variants)

        // 6. Проблемы по страницам.
        let isSpider = data.config.mode == .spider
        for p in data.pages {
            guard var m = a.metrics[p.id] else { continue }
            var issues: [IssueID] = []
            func add(_ i: IssueID) { issues.append(i) }

            switch p.state {
            case .blockedByRobots: add(.blockedByRobots)
            case .failed: add(.connectionError)
            case .fetched:
                if p.isRateLimited { add(.rateLimited429) } else if (400..<500).contains(p.statusCode) { add(.client4xx) }
                if p.statusCode >= 500 { add(.server5xx) }
                if p.isRedirect {
                    add(.redirect3xx)
                    if let r = a.redirects[p.id] {
                        if r.loop { add(.redirectLoop) } else if r.hops >= 2 { add(.redirectChain) }
                    }
                }
                if p.responseTimeMs > t.slowResponseMs { add(.slowResponse) }
                if p.statusCode == 200, p.sniffedHTML == true { add(.nonHTMLContentType) }
            }

            switch m.indexability {
            case .noindex: add(.noindex)
            case .canonicalized: add(.canonicalOther)
            default: break
            }
            if let ct = m.canonicalTarget, ct != p.id, let target = data.page(ct), target.state != .fetched || (target.statusCode != 200 && !target.isRateLimited) {
                add(.canonicalToNon200)
            }
            if data.sitemapIds.contains(p.id), !m.indexability.isIndexable { add(.nonIndexableInSitemap) }
            if (data.sitemapFiles[p.id]?.count ?? 0) > 1 { add(.inMultipleSitemaps) }

            if p.isContentPage, let h = p.html {
                // Значение, которое браузер не примет (`content=""`, `url=/x` без времени), ничего не делает.
                if let raw = h.metaRefresh, HTMLAnalyzer.parseMetaRefresh(raw) != nil { add(.metaRefresh) }
                // Только если sitemap загрузился: без него «не в sitemap» была бы каждая страница.
                if !data.sitemapIds.isEmpty, m.indexability.isIndexable, !data.sitemapIds.contains(p.id) { add(.notInSitemap) }
                // № 112. В обходах старше 2026-11-12 счётчиков нет (nil) — проверки молчат.
                if h.headBreaker != nil { add(.headInvalidElement) }
                if (h.headCount ?? 0) > 1 || (h.bodyCount ?? 0) > 1 { add(.headBodyMultiple) }
                if h.headCount == 0 || h.bodyCount == 0 { add(.headBodyMissing) }

                let title = h.title ?? ""
                if title.isEmpty { add(.titleMissing) }
                else {
                    if title.count < t.titleMin { add(.titleTooShort) }
                    if title.count > t.titleMax { add(.titleTooLong) }
                }
                if h.titles.count > 1 { add(.titleMultiple) }
                if dupTitles.contains(p.id) { add(.titleDuplicate) }

                let desc = h.description ?? ""
                if desc.isEmpty { add(.descriptionMissing) }
                else {
                    if desc.count < t.descriptionMin { add(.descriptionTooShort) }
                    if desc.count > t.descriptionMax { add(.descriptionTooLong) }
                }
                if h.descriptions.count > 1 { add(.descriptionMultiple) }
                if dupDescs.contains(p.id) { add(.descriptionDuplicate) }

                let h1 = h.h1s
                if h1.isEmpty { add(.h1Missing) }
                if h1.count > 1 { add(.h1Multiple) }
                if h1.contains(where: { $0.isEmpty }) { add(.h1Empty) }
                if dupH1.contains(p.id) { add(.h1Duplicate) }
                if let first = h1.first, !first.isEmpty, first.lowercased() == title.lowercased() { add(.h1EqualsTitle) }
                if h1.contains(where: { $0.count > t.h1Max }) { add(.h1TooLong) }

                if hasSkippedLevel(h.headings) { add(.headingSkippedLevel) }
                if h.headings.contains(where: { $0.level > 1 && $0.text.isEmpty }) { add(.headingEmpty) }
                if let firstH1 = h.headings.firstIndex(where: { $0.level == 1 }), h.headings[..<firstH1].contains(where: { $0.level > 1 }) {
                    add(.headingBeforeH1)
                }
                if h.firstH2 == nil { add(.h2Missing) }
                if h.headings.contains(where: { $0.level == 2 && $0.text.count > t.h2Max }) { add(.h2TooLong) }
                if dupH2.contains(p.id) { add(.h2Duplicate) }

                // Canonical: адреса сравниваются после нормализации, чтобы `/about/` и полный адрес были одним.
                if m.canonicalTargets.isEmpty, h.canonicals.isEmpty { add(.canonicalMissing) }
                if m.canonicalTargets.count > 1 {
                    add(Set(m.canonicalTargets).count > 1 ? .canonicalMultipleDifferent : .canonicalMultipleSame)
                }
                if h.canonicals.contains(where: isRelativeURL) { add(.canonicalRelative) }

                if !h.hreflang.isEmpty {
                    if h.hreflang.contains(where: { !isValidHreflang($0.lang) }) { add(.hreflangInvalidCode) }
                    if !h.hreflang.contains(where: { $0.lang.lowercased() == "x-default" }) { add(.hreflangNoXDefault) }
                    // Проверки по целям — только если обходчик записал связи hreflang:
                    // в обходах до 2026-11-11 их нет, и без этого условия «нет ссылки на себя» было бы везде.
                    let targets = hreflangTargets[p.id] ?? []
                    if !targets.isEmpty {
                        if !targets.contains(p.id) { add(.hreflangNoSelf) }
                        if targets.contains(where: { t in data.page(t).map { $0.state == .failed || ($0.state == .fetched && $0.statusCode != 200 && !$0.isRateLimited) } ?? false }) {
                            add(.hreflangTargetNon200)
                        }
                        let noReturn = targets.contains { t in
                            guard t != p.id, let tp = data.page(t), tp.isContentPage else { return false }
                            return !(hreflangTargets[t] ?? []).contains(p.id)
                        }
                        if noReturn { add(.hreflangNoReturn) }
                    }
                }

                if dupContent.contains(p.id) { add(.duplicateContent) }
                if m.nearDuplicate != nil { add(.nearDuplicateContent) }
                if dupVariants.contains(p.id) { add(.urlVariantDuplicate) }
                if h.wordCount < t.minWords { add(.lowWordCount) }
                if h.imagesWithoutAlt > 0 { add(.imagesWithoutAlt) }
                if h.imagesEmptyAlt > 0 { add(.imagesEmptyAlt) }
                if h.longAltCount(max: t.altMax) > 0 { add(.imagesLongAlt) }
                // В обходах старше 2026-12-02 признаков нет (nil) – проверка молчит.
                if IssueID.looksClientRendered(h) { add(.jsRenderedContent) }
                if (h.insecureResources ?? 0) > 0 { add(.mixedContent) }

                if m.brokenOutlinks > 0 { add(.brokenInternalLinks) }
                if m.redirectOutlinks > 0 { add(.linksToRedirects) }
                if m.nofollowOutlinks > 0 { add(.internalNofollow) }
                if !linksToOthers.contains(p.id) { add(.noInternalOutlinks) }
                if m.outInternal > t.outInternalMax { add(.tooManyInternalOutlinks) }
                if m.outExternal > t.outExternalMax { add(.tooManyExternalOutlinks) }
                if let found = linkIssues[p.id] { for i in LinkChecks.ids where found.contains(i) { add(i) } }
                if h.fragmentLinks.contains(where: { PageAnchors.isBroken($0, target: data.page($0.target)) }) { add(.brokenAnchors) }
                for i in URLChecks.issues(p.url, t) { add(i) }

                // Входящие считаются только в режиме «паук»: в списке URL они неполные.
                // Неиндексируемой странице вес не нужен, поэтому проверки по входящим — только для индексируемых.
                if isSpider, m.indexability.isIndexable, p.id != data.startId {
                    if data.sitemapIds.contains(p.id), m.uniqueInlinks == 0 { add(.orphanPages) }
                    if let d = m.depth, d > t.maxClickDepth { add(.deepPages) }
                    if (1...max(1, t.fewInlinksMax)).contains(m.uniqueInlinks) { add(.fewInlinks) }
                    if let sources = uniqueSources[p.id], !sources.isEmpty {
                        if !followedTargets.contains(p.id) { add(.nofollowInlinksOnly) }
                        if !sources.contains(where: { a.metrics[$0]?.indexability.isIndexable == true }) { add(.nonIndexableInlinksOnly) }
                    }
                }
            }

            m.issues = issues
            a.metrics[p.id] = m
            for i in issues { a.issues[i, default: []].append(p.id) }
        }
        return a
    }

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

    /// Адрес без схемы: `/page`, `page`, `//example.ru/page`. Пустой не считается.
    public static func isRelativeURL(_ href: String) -> Bool {
        let s = href.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !s.isEmpty && !s.hasPrefix("http://") && !s.hasPrefix("https://")
    }

    static func hasSkippedLevel(_ headings: [Heading]) -> Bool {
        var prev = 0
        for h in headings {
            if prev > 0, h.level > prev + 1 { return true }
            prev = h.level
        }
        return false
    }

    static func indexability(of p: PageRecord, canonicalTarget: Int32?, preset: UserAgentPreset) -> Indexability {
        switch p.state {
        case .blockedByRobots: return .blockedByRobots
        case .failed: return .failed
        case .fetched: break
        }
        if p.isRedirect { return .redirect(p.statusCode) }
        if p.isRateLimited { return .notChecked }
        if p.statusCode != 200 { return .status(p.statusCode) }
        let (directives, botName) = robotsDirectives(of: p, preset: preset)
        if hasNoindex(directives) || xRobotsNoindex(p.xRobotsTag, bot: botName) { return .noindex }
        if let ct = canonicalTarget, ct != p.id { return .canonicalized }
        return .indexable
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
