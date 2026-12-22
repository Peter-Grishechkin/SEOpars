import Foundation

// MARK: - Настройки обхода

public struct Thresholds: Codable, Sendable, Equatable {
    /// Пороги длины — рабочие ориентиры, а не нормы поисковиков (см. SPEC, п. 1.5).
    public var titleMin = 30
    public var titleMax = 65
    public var descriptionMin = 70
    public var descriptionMax = 160
    /// Страницы глубже этого числа кликов от главной попадают в проблему «глубокие страницы».
    public var maxClickDepth = 3
    /// Меньше слов — проблема «мало текста».
    public var minWords = 200
    /// Медленный ответ, мс.
    public var slowResponseMs = 1500
    /// Страница с числом уникальных входящих от 1 до этого значения — «мало входящих ссылок».
    public var fewInlinksMax = 2
    /// H1 и первый H2 длиннее — замечание (порог Screaming Frog 18.4, SPEC п. 1.8).
    public var h1Max = 70
    public var h2Max = 70
    /// Alt картинки длиннее — замечание (порог Screaming Frog 18.4).
    public var altMax = 100
    /// Исходящих ссылок и символов в адресе больше – проблема (P-12, P-17; пороги Screaming Frog 18.4).
    public var outInternalMax = 1000
    public var outExternalMax = 10
    public var urlMax = 115
    /// Почти дубль – сходство текста не меньше, % (P-747-7; значение Screaming Frog 18.4). Как считается – `TextSketch`.
    public var nearDuplicatePercent = 90
    /// Искать почти дубли только среди индексируемых страниц.
    public var nearDuplicateIndexableOnly = true
    /// Неинформативные анкоры (P-747-11). Лежат здесь, а не в `CrawlConfig`: как и пороги, меняются без повторного обхода.
    public var nonDescriptiveAnchors = AnchorText.nonDescriptive

    public init() {}

    // Порогов становится больше: ключа нет в старом обходе или черновике — берём значение по умолчанию.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Thresholds()
        titleMin = try c.decodeIfPresent(Int.self, forKey: .titleMin) ?? d.titleMin
        titleMax = try c.decodeIfPresent(Int.self, forKey: .titleMax) ?? d.titleMax
        descriptionMin = try c.decodeIfPresent(Int.self, forKey: .descriptionMin) ?? d.descriptionMin
        descriptionMax = try c.decodeIfPresent(Int.self, forKey: .descriptionMax) ?? d.descriptionMax
        maxClickDepth = try c.decodeIfPresent(Int.self, forKey: .maxClickDepth) ?? d.maxClickDepth
        minWords = try c.decodeIfPresent(Int.self, forKey: .minWords) ?? d.minWords
        slowResponseMs = try c.decodeIfPresent(Int.self, forKey: .slowResponseMs) ?? d.slowResponseMs
        fewInlinksMax = try c.decodeIfPresent(Int.self, forKey: .fewInlinksMax) ?? d.fewInlinksMax
        h1Max = try c.decodeIfPresent(Int.self, forKey: .h1Max) ?? d.h1Max
        h2Max = try c.decodeIfPresent(Int.self, forKey: .h2Max) ?? d.h2Max
        altMax = try c.decodeIfPresent(Int.self, forKey: .altMax) ?? d.altMax
        outInternalMax = try c.decodeIfPresent(Int.self, forKey: .outInternalMax) ?? d.outInternalMax
        outExternalMax = try c.decodeIfPresent(Int.self, forKey: .outExternalMax) ?? d.outExternalMax
        urlMax = try c.decodeIfPresent(Int.self, forKey: .urlMax) ?? d.urlMax
        nearDuplicatePercent = try c.decodeIfPresent(Int.self, forKey: .nearDuplicatePercent) ?? d.nearDuplicatePercent
        nearDuplicateIndexableOnly = try c.decodeIfPresent(Bool.self, forKey: .nearDuplicateIndexableOnly) ?? d.nearDuplicateIndexableOnly
        nonDescriptiveAnchors = try c.decodeIfPresent([String].self, forKey: .nonDescriptiveAnchors) ?? d.nonDescriptiveAnchors
    }
}

/// Длина title или description относительно порогов — для ячеек таблиц, чтобы отклонение
/// было видно не только цветом (HANDOFF §10, вопрос 2). Сравнение то же, что в `CrawlAnalyzer`.
public enum LengthVerdict: Sendable, Equatable {
    /// Не HTML-страница с кодом 200: title и description не проверяются.
    case notApplicable
    case missing
    case tooShort
    case normal
    case tooLong

    public static func of(length: Int, present: Bool, min: Int, max: Int, isContent: Bool = true) -> LengthVerdict {
        guard isContent else { return .notApplicable }
        guard present else { return .missing }
        if length < min { return .tooShort }
        if length > max { return .tooLong }
        return .normal
    }

    /// Текст ячейки: «72 ↑» — длиннее порога, «24 ↓» — короче, «нет» — пусто, «—» — не проверяется.
    public func cellText(_ length: Int) -> String {
        switch self {
        case .notApplicable: "—"
        case .missing: "нет"
        case .tooShort: "\(length) ↓"
        case .normal: "\(length)"
        case .tooLong: "\(length) ↑"
        }
    }

    /// Подпись для VoiceOver: стрелки он читает как символы.
    public func spokenText(_ length: Int) -> String {
        switch self {
        case .notApplicable: "не проверяется"
        case .missing: "нет"
        case .tooShort: "\(length), короче порога"
        case .normal: "\(length)"
        case .tooLong: "\(length), длиннее порога"
        }
    }
}

public enum CrawlMode: String, Codable, Sendable, CaseIterable {
    case spider, list
    public var title: String { self == .spider ? "Паук" : "Список URL" }
}

public enum CrawlScopeKind: String, Codable, Sendable, CaseIterable {
    case host, subdomains, subfolder
    public var title: String {
        switch self {
        case .host: "Только этот хост"
        case .subdomains: "С поддоменами"
        case .subfolder: "Только подпапка"
        }
    }
}

public enum UserAgentPreset: String, Codable, Sendable, CaseIterable {
    case seopars, googlebot, yandexbot, custom

    /// Версия SEOpars без последней цифры: в User-Agent и в шапке ТЗ. Полная – в scripts/build-app.sh.
    static let version = "0.15"

    public var title: String {
        switch self {
        case .seopars: "SEOpars (браузер)"
        case .googlebot: "Googlebot"
        case .yandexbot: "YandexBot"
        case .custom: "Свой"
        }
    }

    public var userAgent: String {
        switch self {
        case .seopars, .custom:
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) SEOpars/\(Self.version)"
        case .googlebot:
            "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
        case .yandexbot:
            "Mozilla/5.0 (compatible; YandexBot/3.0; +http://yandex.com/bots)"
        }
    }

    /// Токен для выбора группы в robots.txt.
    public var robotsToken: String {
        switch self {
        case .seopars, .custom: "seopars"
        case .googlebot: "googlebot"
        case .yandexbot: "yandexbot"
        }
    }
}

public struct CrawlConfig: Codable, Sendable, Equatable {
    public var startURL: String = ""
    public var mode: CrawlMode = .spider
    public var listURLs: [String] = []
    public var scope: CrawlScopeKind = .host
    /// 0 — без ограничения.
    public var maxDepth = 0
    public var concurrency = 3
    public var delayMs = 200
    public var timeoutSeconds = 20
    public var userAgentPreset: UserAgentPreset = .seopars
    public var customUserAgent = ""
    /// Доступ по белому списку владельца сайта (P-23). Здесь только имена заголовков: значения – в Связке ключей, `HeaderVault`.
    public var customHeaders: [CustomHeader] = []
    /// Вход на закрытый стенд, HTTP Basic (P-1069). Пусто – без входа. Пароль – в Связке ключей, как и значения заголовков.
    public var login = ""
    /// Cookie живут в памяти, пока открыт обход, и в файл не пишутся.
    public var acceptCookies = false
    public var respectRobots = true
    public var useSitemap = true
    /// Пусто — sitemap из robots.txt или /sitemap.xml.
    public var sitemapURL = ""
    public var crawlSitemapURLs = true
    public var includePatterns: [String] = []
    public var excludePatterns: [String] = []
    public var ignoredParams: [String] = ["utm_*", "yclid", "gclid", "fbclid", "_openstat", "ysclid"]
    /// Переписывание адресов до обхода (P-6), по порядку. Регистр пути сам не склеивается (SPEC, п. 1.2) – только этой настройкой.
    public var rewriteRules: [URLRewriteRule] = []
    public var lowercaseURLs = false
    /// Ссылки на такие файлы записываются, но не загружаются.
    public var skipExtensions: [String] = [
        "jpg", "jpeg", "png", "gif", "webp", "avif", "svg", "ico", "bmp", "tif", "tiff",
        "mp4", "webm", "mov", "avi", "mp3", "wav", "ogg",
        "zip", "rar", "7z", "gz", "tar", "dmg", "exe",
        "css", "js", "woff", "woff2", "ttf", "otf", "eot",
    ]
    public var maxBodyBytes = 10 * 1024 * 1024
    public var thresholds = Thresholds()
    /// Свои правила зон ссылок: срабатывают раньше эвристики (№ 115). Применяются во время обхода.
    public var zoneRules: [ZoneRule] = []
    /// Что не считать текстом страницы (P-5). Применяется во время обхода. В файле старше 2026-12-21 ключа нет, и читается
    /// умолчание: оно нужно черновику и новому обходу, а начатый старый `Crawler` продолжает без исключений.
    public var contentExclusion = ContentExclusion()
    /// Свои поля со страниц (P-1066): собираются во время обхода, HTML в файле не хранится.
    public var customFields: [CustomField] = []

    public init() {}

    public var userAgent: String {
        if userAgentPreset == .custom, !customUserAgent.trimmingCharacters(in: .whitespaces).isEmpty {
            return customUserAgent
        }
        return userAgentPreset.userAgent
    }

    // Новые поля добавляются с значениями по умолчанию, чтобы старые файлы обходов открывались.
    // Лимита числа страниц нет с P-2: `maxPages` из старых файлов не читается, такой обход можно продолжить до конца.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CrawlConfig.defaults
        startURL = try c.decodeIfPresent(String.self, forKey: .startURL) ?? d.startURL
        mode = try c.decodeIfPresent(CrawlMode.self, forKey: .mode) ?? d.mode
        listURLs = try c.decodeIfPresent([String].self, forKey: .listURLs) ?? d.listURLs
        scope = try c.decodeIfPresent(CrawlScopeKind.self, forKey: .scope) ?? d.scope
        maxDepth = try c.decodeIfPresent(Int.self, forKey: .maxDepth) ?? d.maxDepth
        concurrency = try c.decodeIfPresent(Int.self, forKey: .concurrency) ?? d.concurrency
        delayMs = try c.decodeIfPresent(Int.self, forKey: .delayMs) ?? d.delayMs
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? d.timeoutSeconds
        userAgentPreset = try c.decodeIfPresent(UserAgentPreset.self, forKey: .userAgentPreset) ?? d.userAgentPreset
        customUserAgent = try c.decodeIfPresent(String.self, forKey: .customUserAgent) ?? d.customUserAgent
        customHeaders = try c.decodeIfPresent([CustomHeader].self, forKey: .customHeaders) ?? d.customHeaders
        login = try c.decodeIfPresent(String.self, forKey: .login) ?? d.login
        acceptCookies = try c.decodeIfPresent(Bool.self, forKey: .acceptCookies) ?? d.acceptCookies
        respectRobots = try c.decodeIfPresent(Bool.self, forKey: .respectRobots) ?? d.respectRobots
        useSitemap = try c.decodeIfPresent(Bool.self, forKey: .useSitemap) ?? d.useSitemap
        sitemapURL = try c.decodeIfPresent(String.self, forKey: .sitemapURL) ?? d.sitemapURL
        crawlSitemapURLs = try c.decodeIfPresent(Bool.self, forKey: .crawlSitemapURLs) ?? d.crawlSitemapURLs
        includePatterns = try c.decodeIfPresent([String].self, forKey: .includePatterns) ?? d.includePatterns
        excludePatterns = try c.decodeIfPresent([String].self, forKey: .excludePatterns) ?? d.excludePatterns
        ignoredParams = try c.decodeIfPresent([String].self, forKey: .ignoredParams) ?? d.ignoredParams
        rewriteRules = try c.decodeIfPresent([URLRewriteRule].self, forKey: .rewriteRules) ?? d.rewriteRules
        lowercaseURLs = try c.decodeIfPresent(Bool.self, forKey: .lowercaseURLs) ?? d.lowercaseURLs
        skipExtensions = try c.decodeIfPresent([String].self, forKey: .skipExtensions) ?? d.skipExtensions
        maxBodyBytes = try c.decodeIfPresent(Int.self, forKey: .maxBodyBytes) ?? d.maxBodyBytes
        thresholds = try c.decodeIfPresent(Thresholds.self, forKey: .thresholds) ?? d.thresholds
        zoneRules = try c.decodeIfPresent([ZoneRule].self, forKey: .zoneRules) ?? d.zoneRules
        contentExclusion = try c.decodeIfPresent(ContentExclusion.self, forKey: .contentExclusion) ?? d.contentExclusion
        customFields = try c.decodeIfPresent([CustomField].self, forKey: .customFields) ?? d.customFields
    }

    static let defaults = CrawlConfig()
}

// MARK: - Данные страницы

public struct Heading: Codable, Sendable, Hashable {
    public var level: Int
    public var text: String
    /// true – заголовок стоит вне области контента (P-5): в меню, шапке, подвале. `nil` – в тексте страницы или обход старше.
    public var excluded: Bool?
    public init(level: Int, text: String, excluded: Bool? = nil) { self.level = level; self.text = text; self.excluded = excluded }
}

public struct Hreflang: Codable, Sendable, Hashable {
    public var lang: String
    public var href: String
}

public struct ImageAltSample: Codable, Sendable, Hashable {
    public var src: String
    public var length: Int
}

public enum LinkKind: UInt8, Codable, Sendable, CaseIterable {
    /// `hreflang` — `<link rel="alternate" hreflang>`, в анкоре код языка (№ 101).
    case anchor = 0, image = 1, canonical = 2, redirect = 3, hreflang = 4
    public var title: String {
        switch self {
        case .anchor: "ссылка"
        case .image: "картинка-ссылка"
        case .canonical: "canonical"
        case .redirect: "редирект"
        case .hreflang: "hreflang"
        }
    }
}

/// Блоки, которые не считаются текстом страницы (P-5): по ним не идут слова, хеш и подпись текста, первый H2.
/// `<header>` и `<footer>` внутри `<main>` или `<article>` остаются в тексте: темы часто держат там H1 и вступление.
/// Названные классом или id исключаются везде.
public struct ContentExclusion: Codable, Sendable, Equatable {
    public var tags = ["nav", "header", "footer"]
    public var classes: [String] = []
    public var ids: [String] = []

    public init() {}

    /// Список в одну строку: «nav, footer, .menu, #cookie». Пустая строка – считать весь текст. Обратное – `summary`.
    public init(list: String) {
        let names = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        tags = names.filter { !$0.hasPrefix(".") && !$0.hasPrefix("#") }
        classes = names.filter { $0.hasPrefix(".") }.map { String($0.dropFirst()) }
        ids = names.filter { $0.hasPrefix("#") }.map { String($0.dropFirst()) }
    }

    public var summary: String { (tags + classes.map { "." + Self.bare($0, ".") } + ids.map { "#" + Self.bare($0, "#") }).joined(separator: ", ") }

    /// Первая запись, которая ничего не исключит: селектор вместо имени («div > a», «footer.main»). Нужны имена, а не селекторы.
    public var invalidName: String? {
        tags.first { !$0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }
            ?? (classes + ids).first { $0.contains { $0.isWhitespace || ">,[".contains($0) } || Self.bare(Self.bare($0, "."), "#").isEmpty }
    }

    /// Имя без «.» или «#» в начале: в поле классов их пишут по привычке.
    static func bare(_ name: String, _ mark: String) -> String { name.hasPrefix(mark) ? String(name.dropFirst()) : name }
}

/// Правило «зона ← CSS-селектор предка»: ссылка внутри элемента, подходящего под селектор, получает эту зону.
public struct ZoneRule: Codable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var zone: LinkZone
    public var selector: String

    public init(zone: LinkZone, selector: String) {
        self.zone = zone
        self.selector = selector
    }

    /// Зоны, которые можно назначить правилом.
    public static let assignableZones: [LinkZone] = [.header, .nav, .content, .aside, .footer]
}

/// Зона на странице. Определяется своими правилами, затем эвристикой по разметке.
public enum LinkZone: UInt8, Codable, Sendable, CaseIterable {
    case other = 0, content = 1, nav = 2, header = 3, footer = 4, aside = 5
    public var title: String {
        switch self {
        case .other: "не определено"
        case .content: "контент"
        case .nav: "меню"
        case .header: "шапка"
        case .footer: "подвал"
        case .aside: "боковая колонка"
        }
    }
}

public struct RelFlags: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let nofollow = RelFlags(rawValue: 1)
    public static let sponsored = RelFlags(rawValue: 2)
    public static let ugc = RelFlags(rawValue: 4)
    // Признаки разметки, а не значения rel (P-12): лежат в той же колонке `links.rel`, чтобы не заводить новую.
    // В `title` не входят. В обходах старше 2026-12-21 их нет, и проверки молчат.
    /// Адрес в коде без протокола: `//example.ru/`.
    public static let protocolRelative = RelFlags(rawValue: 8)
    /// `target="_blank"` без `noopener` и `noreferrer`.
    public static let blankWithoutNoopener = RelFlags(rawValue: 16)

    public init(relAttribute: String, target: String = "", href: String = "") {
        var f: RelFlags = []
        if href.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("//") { f.insert(.protocolRelative) }
        if target.lowercased() == "_blank" { f.insert(.blankWithoutNoopener) }
        for token in relAttribute.lowercased().split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\t" }) {
            switch token {
            case "nofollow": f.insert(.nofollow)
            case "sponsored": f.insert(.sponsored)
            case "ugc": f.insert(.ugc)
            case "noopener", "noreferrer": f.remove(.blankWithoutNoopener)
            default: break
            }
        }
        self = f
    }

    public var title: String {
        var parts: [String] = []
        if contains(.nofollow) { parts.append("nofollow") }
        if contains(.sponsored) { parts.append("sponsored") }
        if contains(.ugc) { parts.append("ugc") }
        return parts.joined(separator: " ")
    }
}

/// Ссылка в разметке до нормализации.
public struct RawLink: Sendable, Hashable {
    public var href: String
    public var anchor: String
    public var rel: RelFlags
    public var kind: LinkKind
    public var zone: LinkZone
}

/// Ссылка с якорем на страницу этого сайта (P-747-9). Короткие ключи: пункты меню с якорями повторяются на каждой странице.
public struct FragmentLink: Codable, Sendable, Hashable {
    public var target: Int32
    /// Как в коде, без «#».
    public var fragment: String

    public init(target: Int32, fragment: String) { self.target = target; self.fragment = fragment }

    enum CodingKeys: String, CodingKey { case target = "t", fragment = "f" }
}

/// Результат разбора HTML.
public struct HTMLInfo: Codable, Sendable, Equatable {
    public var titles: [String] = []
    public var descriptions: [String] = []
    public var keywords: String?
    public var metaRobots: [String] = []
    public var metaGooglebot: [String] = []
    public var metaYandex: [String] = []
    public var canonicals: [String] = []
    public var hreflang: [Hreflang] = []
    public var lang: String?
    public var viewport: String?
    public var ogTitle: String?
    public var ogDescription: String?
    public var ogImage: String?
    public var twitterCard: String?
    /// Значение `content` у `<meta http-equiv="refresh">` как в коде.
    public var metaRefresh: String?
    /// Адрес перехода из meta refresh после нормализации (№ 103). Нет — перезагрузка той же страницы или старый обход.
    public var metaRefreshURL: String?
    /// Сколько тегов `<head>` и `<body>` в исходном коде (№ 112). `nil` — обход старше 2026-11-12, не считалось.
    public var headCount: Int?
    public var bodyCount: Int?
    /// Первый недопустимый в `<head>` элемент, после которого стоят canonical или meta robots: «<img>», «текст «…»» (№ 112).
    public var headBreaker: String?
    /// Какие теги стоят после него: «canonical», «meta robots».
    public var headHiddenTags: [String] = []
    public var headings: [Heading] = []
    /// Слова в области контента (P-5). Вне исключённых блоков текста нет – слова всей страницы, см. `contentAreaIsEmpty`.
    public var wordCount = 0
    public var contentHash = ""
    /// Слова всего видимого текста, с исключёнными блоками. `nil` – обход старше 2026-12-21, `wordCount` и хеш – по всему тексту.
    public var totalWords: Int?
    /// Весь текст страницы лежит в исключённых блоках: слова и хеш взяты по всей странице, чтобы не показать «0 слов».
    /// Первый H2 и подпись – тоже, если в этих блоках и H1; иначе страницу, похоже, рисует JavaScript, и они не считаются.
    public var contentAreaIsEmpty: Bool?
    /// Подпись текста для поиска почти дублей (P-747-7), `TextSketch`. `nil` – текст короткий или обход старше.
    public var textSketch: Data?
    /// Хеши `id` и `<a name>` страницы (P-747-9), `PageAnchors`. `nil` – обход старше 2026-12-21.
    public var anchorIds: Data?
    /// Ссылки с якорем на страницы этого сайта, без повторов. Ссылка внутри страницы – только если такого якоря на ней нет.
    public var fragmentLinks: [FragmentLink] = []
    /// Признаки отрисовки JavaScript (2026-12-02). `nil` – обход старше, не считалось.
    /// Исполняемые `<script>`: с src и встроенные, кроме данных JSON-LD.
    public var scriptCount: Int?
    /// Внутренние адреса страниц, которые есть во встроенных скриптах, но не стоят ссылками `<a>`/`<area>`.
    public var scriptOnlyLinks: Int?
    /// Уникальные внутренние цели ссылок `<a>`/`<area>` на странице, посчитанные тем же способом.
    public var anchorTargets: Int?
    /// До 5 примеров адресов только из скриптов.
    public var scriptOnlyLinkSamples: [String] = []
    public var imagesCount = 0
    /// Картинки без атрибута alt.
    public var imagesWithoutAlt = 0
    public var imagesWithoutAltSamples: [String] = []
    /// Картинки с пустым `alt=""` (или из одних пробелов): допустимо для декора.
    public var imagesEmptyAlt = 0
    public var imagesEmptyAltSamples: [String] = []
    /// Длины непустых alt: порог «alt длиннее N» меняется без повторного обхода.
    public var altLengths: [Int] = []
    /// Картинки с самыми длинными alt (до 5), по убыванию длины.
    public var longestAlts: [ImageAltSample] = []
    /// Разных адресов ресурсов, которые https-страница грузит по `http://` (P-747-12): картинки, скрипты, стили, iframe,
    /// видео и звук. На http-странице – 0, `nil` – обход старше 2026-12-21, не считалось.
    public var insecureResources: Int?
    /// До 20 примеров, полными адресами.
    public var insecureResourceSamples: [String] = []
    /// Микроразметка schema.org (P-1065), `StructuredData`. `nil` – обход старше 2026-12-22, не считалось.
    public var schemaTypes: SchemaTypes?
    /// Каких обязательных полей не хватает, до 50 разных.
    public var schemaFaults: [SchemaFault] = []
    /// Блоки JSON-LD, которые не разобраны, до 50.
    public var jsonLDErrors: [JSONLDError] = []
    /// Значения своих полей (P-1066) в порядке `CrawlConfig.customFields`. `nil` – обход без них.
    public var customFields: [FieldValue]?

    public init() {}

    // Полей становится больше, а записи страниц в старых обходах без них: ключа нет — значение по умолчанию.
    // Без этого `CrawlStore.load()` молча пропустил бы такие страницы.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titles = try c.decodeIfPresent([String].self, forKey: .titles) ?? []
        descriptions = try c.decodeIfPresent([String].self, forKey: .descriptions) ?? []
        keywords = try c.decodeIfPresent(String.self, forKey: .keywords)
        metaRobots = try c.decodeIfPresent([String].self, forKey: .metaRobots) ?? []
        metaGooglebot = try c.decodeIfPresent([String].self, forKey: .metaGooglebot) ?? []
        metaYandex = try c.decodeIfPresent([String].self, forKey: .metaYandex) ?? []
        canonicals = try c.decodeIfPresent([String].self, forKey: .canonicals) ?? []
        hreflang = try c.decodeIfPresent([Hreflang].self, forKey: .hreflang) ?? []
        lang = try c.decodeIfPresent(String.self, forKey: .lang)
        viewport = try c.decodeIfPresent(String.self, forKey: .viewport)
        ogTitle = try c.decodeIfPresent(String.self, forKey: .ogTitle)
        ogDescription = try c.decodeIfPresent(String.self, forKey: .ogDescription)
        ogImage = try c.decodeIfPresent(String.self, forKey: .ogImage)
        twitterCard = try c.decodeIfPresent(String.self, forKey: .twitterCard)
        metaRefresh = try c.decodeIfPresent(String.self, forKey: .metaRefresh)
        metaRefreshURL = try c.decodeIfPresent(String.self, forKey: .metaRefreshURL)
        headCount = try c.decodeIfPresent(Int.self, forKey: .headCount)
        bodyCount = try c.decodeIfPresent(Int.self, forKey: .bodyCount)
        headBreaker = try c.decodeIfPresent(String.self, forKey: .headBreaker)
        headHiddenTags = try c.decodeIfPresent([String].self, forKey: .headHiddenTags) ?? []
        headings = try c.decodeIfPresent([Heading].self, forKey: .headings) ?? []
        wordCount = try c.decodeIfPresent(Int.self, forKey: .wordCount) ?? 0
        contentHash = try c.decodeIfPresent(String.self, forKey: .contentHash) ?? ""
        totalWords = try c.decodeIfPresent(Int.self, forKey: .totalWords)
        contentAreaIsEmpty = try c.decodeIfPresent(Bool.self, forKey: .contentAreaIsEmpty)
        textSketch = try c.decodeIfPresent(Data.self, forKey: .textSketch)
        anchorIds = try c.decodeIfPresent(Data.self, forKey: .anchorIds)
        fragmentLinks = try c.decodeIfPresent([FragmentLink].self, forKey: .fragmentLinks) ?? []
        scriptCount = try c.decodeIfPresent(Int.self, forKey: .scriptCount)
        scriptOnlyLinks = try c.decodeIfPresent(Int.self, forKey: .scriptOnlyLinks)
        anchorTargets = try c.decodeIfPresent(Int.self, forKey: .anchorTargets)
        scriptOnlyLinkSamples = try c.decodeIfPresent([String].self, forKey: .scriptOnlyLinkSamples) ?? []
        imagesCount = try c.decodeIfPresent(Int.self, forKey: .imagesCount) ?? 0
        imagesWithoutAlt = try c.decodeIfPresent(Int.self, forKey: .imagesWithoutAlt) ?? 0
        imagesWithoutAltSamples = try c.decodeIfPresent([String].self, forKey: .imagesWithoutAltSamples) ?? []
        imagesEmptyAlt = try c.decodeIfPresent(Int.self, forKey: .imagesEmptyAlt) ?? 0
        imagesEmptyAltSamples = try c.decodeIfPresent([String].self, forKey: .imagesEmptyAltSamples) ?? []
        altLengths = try c.decodeIfPresent([Int].self, forKey: .altLengths) ?? []
        longestAlts = try c.decodeIfPresent([ImageAltSample].self, forKey: .longestAlts) ?? []
        insecureResources = try c.decodeIfPresent(Int.self, forKey: .insecureResources)
        insecureResourceSamples = try c.decodeIfPresent([String].self, forKey: .insecureResourceSamples) ?? []
        schemaTypes = try c.decodeIfPresent(SchemaTypes.self, forKey: .schemaTypes)
        schemaFaults = try c.decodeIfPresent([SchemaFault].self, forKey: .schemaFaults) ?? []
        jsonLDErrors = try c.decodeIfPresent([JSONLDError].self, forKey: .jsonLDErrors) ?? []
        customFields = try c.decodeIfPresent([FieldValue].self, forKey: .customFields)
    }

    /// Сколько картинок с alt длиннее порога.
    public func longAltCount(max: Int) -> Int { altLengths.filter { $0 > max }.count }

    /// «переход на https://e.ru/about/ через 0 с» или «перезагрузка этой же страницы через 30 с» (№ 103).
    public var metaRefreshSummary: String? {
        guard let raw = metaRefresh else { return nil }
        guard let p = HTMLAnalyzer.parseMetaRefresh(raw) else { return "значение не разобрано: \(raw)" }
        let delay = "через \(Int(p.delay)) с"
        if let url = metaRefreshURL.map(URLNormalizer.display) ?? p.url { return "переход на \(url) \(delay)" }
        return "перезагрузка этой же страницы \(delay)"
    }

    /// Ошибки разметки `<head>` и `<body>` одной строкой (№ 112). `nil` — ошибок нет или обход старый.
    public var headMarkupSummary: String? {
        var parts: [String] = []
        if let b = headBreaker { parts.append("<head> обрывается на \(b), после него: \(headHiddenTags.joined(separator: ", "))") }
        if let h = headCount, let b = bodyCount, h != 1 || b != 1 { parts.append("<head>: \(h), <body>: \(b)") }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// Признаки отрисовки JavaScript одной строкой: «адресов только в скриптах: 435, ссылок <a>: 20, например: e.ru/x/».
    /// `nil` – обход старше 2026-12-02.
    public var jsRenderingSummary: String? {
        guard let scripts = scriptCount else { return nil }
        var parts: [String] = []
        if let only = scriptOnlyLinks, only > 0 {
            var s = "адресов только в скриптах: \(only), ссылок <a>: \(anchorTargets ?? 0)"
            if !scriptOnlyLinkSamples.isEmpty {
                s += ", например: " + scriptOnlyLinkSamples.prefix(3).map(URLNormalizer.display).joined(separator: ", ")
            }
            parts.append(s)
        }
        parts.append("слов в HTML: \(totalWords ?? wordCount), скриптов: \(scripts)")
        return parts.joined(separator: "; ")
    }

    /// «120 (на всей странице 480)» – слова области контента и всего текста, если они разные (P-5).
    public var wordsSummary: String {
        if contentAreaIsEmpty == true { return "\(wordCount) (весь текст – в исключённых блоках, поэтому посчитан весь)" }
        guard let totalWords, totalWords != wordCount else { return "\(wordCount)" }
        return "\(wordCount) (на всей странице \(totalWords))"
    }

    public var title: String? { titles.first }
    public var description: String? { descriptions.first }
    public var h1s: [String] { headings.filter { $0.level == 1 }.map(\.text) }
    /// Первый H2 в области контента; в обходах старше 2026-12-21 – первый на странице.
    public var firstH2: String? { headings.first { $0.level == 2 && $0.excluded != true }?.text }
}

public enum PageState: String, Codable, Sendable {
    /// Загружена (код ответа есть).
    case fetched
    /// Запрещена в robots.txt, не загружалась.
    case blockedByRobots
    /// Ошибка соединения: нет кода ответа или ответ 2xx оборвался посреди тела.
    case failed
}

/// Класс ответа страницы (P-730): одна классификация для счётчиков обхода (`CrawlStats`)
/// и фильтров таблиц, чтобы число на плитке «Обзора» совпадало с числом строк в открытом списке.
public enum ResponseClass: Sendable, Equatable {
    case ok, redirect, notChecked, clientError, serverError, noResponse, blockedByRobots, other

    public static func of(state: PageState, status: Int) -> ResponseClass {
        switch state {
        case .blockedByRobots: return .blockedByRobots
        case .failed: return .noResponse
        case .fetched:
            switch status {
            case 200..<300: return .ok
            case 300..<400: return .redirect
            case 429: return .notChecked  // не проверено, в 4xx не входит (P-4)
            case 400..<500: return .clientError
            case 500..<600: return .serverError
            default: return .other
            }
        }
    }
}

public struct PageRecord: Codable, Sendable, Identifiable, Equatable {
    public var id: Int32
    public var url: String
    public var state: PageState
    public var statusCode: Int = 0
    public var error: String?
    public var redirectURL: String?
    public var redirectTo: Int32?
    public var contentType: String = ""
    public var charset: String = ""
    public var responseTimeMs: Int = 0
    public var sizeBytes: Int = 0
    public var truncated = false
    public var headers: [String: String] = [:]
    /// Тело похоже на HTML, а заголовка Content-Type с html нет: `text/plain` или заголовка нет вовсе (№ 103).
    /// Optional, чтобы записи старых обходов без этого ключа читались.
    public var sniffedHTML: Bool?
    public var html: HTMLInfo?
    /// Глубина обнаружения при обходе (-1 — пришла из sitemap или списка).
    public var discoveryDepth: Int = 0
    public var crawledAt: Date = Date()

    public init(id: Int32, url: String, state: PageState) {
        self.id = id; self.url = url; self.state = state
    }

    public var isHTML: Bool { contentType.lowercased().contains("html") }
    public var isRedirect: Bool { (300..<400).contains(statusCode) }
    /// Ответ 429: сайт ограничил частоту запросов, страница не проверена – это не ошибка 4xx (P-4).
    public var isRateLimited: Bool { state == .fetched && statusCode == 429 }
    /// Страница с контентом: HTML и код 200.
    public var isContentPage: Bool { statusCode == 200 && html != nil }
    public var xRobotsTag: String { headers["x-robots-tag"] ?? "" }
}

/// Ссылка между URL. URL хранятся числовыми id (см. CrawlData.urls).
public struct LinkRecord: Codable, Sendable, Equatable {
    public var source: Int32
    public var target: Int32
    public var anchor: String
    public var rel: RelFlags
    public var kind: LinkKind
    public var zone: LinkZone
    public var external: Bool

    public init(source: Int32, target: Int32, anchor: String, rel: RelFlags, kind: LinkKind, zone: LinkZone, external: Bool) {
        self.source = source; self.target = target; self.anchor = anchor
        self.rel = rel; self.kind = kind; self.zone = zone; self.external = external
    }
}

// MARK: - Состояние обхода

public enum CrawlState: String, Codable, Sendable {
    case idle, preparing, running, pausing, paused, finished, interrupted

    public var title: String {
        switch self {
        case .idle: "Не запущен"
        case .preparing: "Загружаю robots.txt и sitemap"
        case .running: "Идёт обход"
        case .pausing: "Останавливаю"
        case .paused: "Пауза"
        case .finished: "Завершён"
        case .interrupted: "Прерван"
        }
    }

    public var isActive: Bool { self == .preparing || self == .running || self == .pausing }
}

public struct CrawlStats: Sendable, Equatable {
    public var crawled = 0
    public var queued = 0
    public var inFlight = 0
    public var errors = 0
    public var blocked = 0
    public var status2xx = 0
    public var status3xx = 0
    public var status4xx = 0
    /// Ответы 429 после всех повторов: страница не проверена, в 4xx не входит (P-4).
    public var rateLimited = 0
    public var status5xx = 0
    public var urlsPerSecond: Double = 0
    /// Отказы роботу, `accessNotice` (P-23-4).
    var refusals = RefusalTally()
    public init() {}
}

public struct URLEntry: Sendable, Equatable {
    public var id: Int32
    public var url: String
}

/// URL и файл sitemap, где он записан (№ 104). Адрес файла — как его запросил обходчик.
public struct SitemapEntry: Sendable, Equatable, Hashable {
    public var id: Int32
    public var file: String
    public init(id: Int32, file: String) { self.id = id; self.file = file }
}

/// Сообщение обходчика интерфейсу после записи в файл: счётчики, состояние, журнал. Самих страниц и ссылок в нём нет, они уже в файле обхода.
public struct CrawlBatch: Sendable {
    public var stats = CrawlStats()
    public var state: CrawlState = .idle
    public var messages: [String] = []
    public init() {}
}
