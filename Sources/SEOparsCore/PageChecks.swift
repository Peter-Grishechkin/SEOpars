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

    /// Проверки ссылки – биты по порядку `ids`.
    typealias Mask = UInt8
    static func bit(_ i: IssueID) -> Mask { ids.firstIndex(of: i).map { 1 << $0 } ?? 0 }
    private static let localhost = bit(.localhostLinks), protocolRelative = bit(.protocolRelativeLinks), blank = bit(.blankWithoutNoopener)
    private static let empty = bit(.emptyAnchors), nonDescriptive = bit(.nonDescriptiveAnchors), insecure = bit(.insecureLinks)

    private let phrases: Set<String>
    /// Байт UTF-8 в самой длинной фразе.
    private let maxPhrase: Int

    init(_ t: Thresholds) {
        phrases = AnchorText.phrases(t.nonDescriptiveAnchors)
        maxPhrase = phrases.map(\.utf8.count).max() ?? 0
    }

    /// Проверки, в которые попадает ссылка. `known` – уже разобранные анкоры: в меню они повторяются на каждой странице.
    func mask(_ l: LinkRecord, source: Address, target: Address, _ known: inout KnownAnchors) -> Mask {
        guard l.kind == .anchor || l.kind == .image else { return 0 }
        var anchor = l.anchor
        return anchor.withUTF8 { mask(rel: l.rel, external: l.external, toSelf: l.source == l.target, source: source, target: target, anchor: $0, &known) }
    }

    /// То же по полям ссылки `<a>`: анкор – байтами прямо из файла обхода, без строки на каждую ссылку.
    func mask(rel: RelFlags, external: Bool, toSelf: Bool, source: Address, target: Address, anchor: UnsafeBufferPointer<UInt8>,
              _ known: inout KnownAnchors) -> Mask {
        var out: Mask = rel.contains(.protocolRelative) ? Self.protocolRelative : 0
        if external {
            // Своя страница в новой вкладке не опасна, поэтому только внешние – как «Unsafe Cross-Origin Links» в Screaming Frog.
            if rel.contains(.blankWithoutNoopener) { out |= Self.blank }
            // Сайт, который сам открыт на localhost, сюда не попадает: его ссылки внутренние.
            if target.isLocalhost { out |= Self.localhost }
            return out
        }
        // Схема – у страницы-источника, а не у стартового адреса: он мог быть http с редиректом на https.
        if target.isInsecure(from: source) { out |= Self.insecure }
        // Анкор ссылки на саму себя ничего не говорит о других страницах.
        return toSelf ? out : out | anchorMask(anchor, &known)
    }

    /// Разобранные анкоры: таблица постоянного размера, новый анкор вытесняет прежний из своей ячейки. Словарь рос бы вместе
    /// с сайтом: у карточек товаров анкоры разные.
    struct KnownAnchors {
        fileprivate var hashes = [UInt64](repeating: 0, count: 4096)
        fileprivate var masks = [Mask](repeating: 0, count: 4096)
    }

    private func anchorMask(_ anchor: UnsafeBufferPointer<UInt8>, _ known: inout KnownAnchors) -> Mask {
        guard let first = anchor.first, let last = anchor.last else { return Self.empty }
        // Анкор длиннее любой фразы, а обрезать по краям нечего: ни пустым, ни фразой он не окажется. Таких на сайте большинство.
        if anchor.count > maxPhrase {
            if Self.isLetterOrDigit(first), Self.isLetterOrDigit(last) { return 0 }
            let text = String(decoding: anchor, as: UTF8.self).unicodeScalars
            if let first = text.first, let last = text.last, !AnchorText.edge.contains(first), !AnchorText.edge.contains(last) { return 0 }
        }
        let h = UInt64(bitPattern: SchemaV2.key(anchor))
        let slot = Int(truncatingIfNeeded: (h ^ (h >> 32)) & 4095)
        if known.hashes[slot] == h { return known.masks[slot] }
        let key = AnchorText.normalized(String(decoding: anchor, as: UTF8.self))
        let m = key.isEmpty ? Self.empty : phrases.contains(key) ? Self.nonDescriptive : 0
        known.hashes[slot] = h
        known.masks[slot] = m
        return m
    }

    private static func isLetterOrDigit(_ b: UInt8) -> Bool {
        b < 0x80 && (UInt8(ascii: "0")...UInt8(ascii: "9") ~= b || UInt8(ascii: "a")...UInt8(ascii: "z") ~= b | 0x20)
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

// MARK: - Проверки страницы

/// Как проверки оценивают ответ цели: ссылки, canonical, hreflang. 429 – страница не проверена, а не битая (P-4).
struct TargetResponse: Sendable {
    var state: PageState
    var status: Int
    /// `PageRecord.isClosedByRobots`. Нужно canonical и индексируемости; ссылка на закрытую страницу – не битая.
    var isClosed = false

    var isRedirect: Bool { (300..<400).contains(status) }
    var isRateLimited: Bool { state == .fetched && status == 429 }
    var isBroken: Bool { state == .failed || (status >= 400 && !isRateLimited) }
    /// Canonical должен вести на код 200, закрытый в robots.txt адрес тоже не годится.
    var isWrongForCanonical: Bool { isClosed || state != .fetched || (status != 200 && !isRateLimited) }
    var isWrongForHreflang: Bool { state == .failed || (state == .fetched && status != 200 && !isRateLimited) }
}

/// Что проверкам нужно от записи страницы. `StoreAnalyzer` берёт это из колонок `pages`, образец в тестах – из `PageRecord`,
/// правила у них одни – `PageRules`.
struct PageFacts {
    var state = PageState.fetched
    var status = 0
    var isClosedByRobots = false
    var responseMs = 0
    var sniffedHTML = false
    /// nil – не страница с контентом (`PageRecord.isContentPage`).
    var content: Content?

    struct Content {
        /// Значение, которое браузер не примет (`content=""`, `url=/x` без времени), ничего не делает и сюда не попадает.
        var metaRefresh = false
        var headBroken = false
        /// № 112. В обходах старше 2026-11-12 счётчиков нет (nil) – проверки молчат.
        var headCount: Int?, bodyCount: Int?
        var titleLength = 0, titleCount = 0, descriptionLength = 0, descriptionCount = 0
        var h1Count = 0, h1MaxLength = 0, h1EqualsTitle = false
        /// H2 в области контента (P-5); длина – по всем H2 страницы.
        var hasH2 = false, h2MaxLength = 0
        var headings = HeadingFaults()
        var hasCanonicalTag = false, canonicalRelative = false
        var hasHreflang = false, hreflangInvalid = false, hreflangXDefault = false
        var words = 0
        var imagesWithoutAlt = 0, imagesEmptyAlt = 0, altMaxLength = 0
        var clientRendered = false
        var insecureResources = 0
        /// На странице, обрезанной по размеру, конца разметки не видно: обе молчат.
        var jsonLDInvalid = false, schemaFieldMissing = false
    }

    /// Ошибки порядка и пустоты заголовков.
    struct HeadingFaults {
        var emptyH1 = false, emptyOther = false, beforeH1 = false, skippedLevel = false

        init() {}
        init(_ all: [Heading]) {
            emptyH1 = all.contains { $0.level == 1 && $0.text.isEmpty }
            emptyOther = all.contains { $0.level > 1 && $0.text.isEmpty }
            if let h1 = all.firstIndex(where: { $0.level == 1 }) { beforeH1 = all[..<h1].contains { $0.level > 1 } }
            skippedLevel = CrawlAnalyzer.hasSkippedLevel(all)
        }
    }

    init() {}
}

extension Hreflang {
    var isXDefault: Bool { lang.lowercased() == "x-default" }
}

/// Что проверкам известно о странице не из неё самой: из ссылок, дублей и sitemap. В файле обхода – `metrics.flags`: по ним
/// смена порогов пересчитывает проблемы, не читая ссылок. Биты в файле, поэтому номера не менять, а дописывать
/// (или поднять `StoreAnalyzer.rulesVersion`).
struct PageFlags: OptionSet, Sendable {
    var rawValue: UInt32
    /// Биты 0–5 – `LinkChecks.Mask`.
    static let linkIssues = PageFlags(rawValue: 0x3f)
    static let inSitemap = PageFlags(rawValue: 1 << 6)
    static let inSeveralSitemaps = PageFlags(rawValue: 1 << 7)
    /// № 102. Есть внутренняя ссылка на другую страницу: ссылка на себя тупик не отменяет.
    static let linksToOthers = PageFlags(rawValue: 1 << 8)
    /// № 102. На страницу есть хоть одна внутренняя ссылка без nofollow с другой страницы.
    static let followedInlink = PageFlags(rawValue: 1 << 9)
    /// На страницу ссылается хоть одна индексируемая страница.
    static let indexableInlink = PageFlags(rawValue: 1 << 10)
    static let severalCanonicals = PageFlags(rawValue: 1 << 11)
    /// Canonical сравниваются после нормализации, чтобы `/about/` и полный адрес были одним.
    static let differentCanonicals = PageFlags(rawValue: 1 << 12)
    static let wrongCanonicalTarget = PageFlags(rawValue: 1 << 13)
    /// Обходчик записал связи hreflang: в обходах до 2026-11-11 их нет, и без этого «нет ссылки на себя» было бы везде.
    static let hreflangLinks = PageFlags(rawValue: 1 << 14)
    static let hreflangSelf = PageFlags(rawValue: 1 << 15)
    static let wrongHreflangTarget = PageFlags(rawValue: 1 << 16)
    static let hreflangNoReturn = PageFlags(rawValue: 1 << 17)
    static let redirectChain = PageFlags(rawValue: 1 << 18)
    static let redirectLoop = PageFlags(rawValue: 1 << 19)
    static let brokenAnchors = PageFlags(rawValue: 1 << 20)
    static let titleDuplicate = PageFlags(rawValue: 1 << 21)
    static let descriptionDuplicate = PageFlags(rawValue: 1 << 22)
    static let h1Duplicate = PageFlags(rawValue: 1 << 23)
    static let h2Duplicate = PageFlags(rawValue: 1 << 24)
    static let contentDuplicate = PageFlags(rawValue: 1 << 25)
    static let urlDuplicate = PageFlags(rawValue: 1 << 26)
}

/// Правила проверок страницы – одни для `StoreAnalyzer` и образца в тестах (обход в памяти).
/// Изменилось правило или то, что считается до него, – поднять `StoreAnalyzer.rulesVersion`: готовые результаты в файлах обхода устареют.
struct PageRules {
    let t: Thresholds
    /// Входящие считаются только в режиме «паук»: в списке URL они неполные.
    let isSpider: Bool
    let startId: Int32?
    /// Без sitemap «не в sitemap» была бы каждая страница.
    let sitemapLoaded: Bool

    /// Дописывает в `out` проблемы страницы, в порядке показа. `m.nearDuplicate` – только не ниже порога.
    func issues(_ p: PageFacts, id: Int32, url: String, _ m: PageMetrics, _ f: PageFlags, into out: inout [IssueID]) {
        func add(_ i: IssueID, _ condition: Bool = true) { if condition { out.append(i) } }
        let indexable = m.indexability.isIndexable

        add(.blockedByRobots, p.isClosedByRobots)
        switch p.state {
        case .blockedByRobots: break
        case .failed: add(.connectionError)
        case .fetched:
            if p.status == 429 { add(.rateLimited429) } else { add(.client4xx, (400..<500).contains(p.status)) }
            add(.server5xx, p.status >= 500)
            if (300..<400).contains(p.status) {
                add(.redirect3xx)
                if f.contains(.redirectLoop) { add(.redirectLoop) } else { add(.redirectChain, f.contains(.redirectChain)) }
            }
            add(.slowResponse, p.responseMs > t.slowResponseMs)
            add(.nonHTMLContentType, p.status == 200 && p.sniffedHTML)
        }

        add(.noindex, m.indexability == .noindex)
        add(.canonicalOther, m.indexability == .canonicalized)
        add(.canonicalToNon200, f.contains(.wrongCanonicalTarget))
        add(.nonIndexableInSitemap, f.contains(.inSitemap) && !indexable)
        add(.inMultipleSitemaps, f.contains(.inSeveralSitemaps))

        guard let c = p.content else { return }
        add(.metaRefresh, c.metaRefresh)
        add(.notInSitemap, sitemapLoaded && indexable && !f.contains(.inSitemap))
        add(.headInvalidElement, c.headBroken)
        add(.headBodyMultiple, (c.headCount ?? 0) > 1 || (c.bodyCount ?? 0) > 1)
        add(.headBodyMissing, c.headCount == 0 || c.bodyCount == 0)

        if c.titleLength == 0 { add(.titleMissing) } else {
            add(.titleTooShort, c.titleLength < t.titleMin)
            add(.titleTooLong, c.titleLength > t.titleMax)
        }
        add(.titleMultiple, c.titleCount > 1)
        add(.titleDuplicate, f.contains(.titleDuplicate))

        if c.descriptionLength == 0 { add(.descriptionMissing) } else {
            add(.descriptionTooShort, c.descriptionLength < t.descriptionMin)
            add(.descriptionTooLong, c.descriptionLength > t.descriptionMax)
        }
        add(.descriptionMultiple, c.descriptionCount > 1)
        add(.descriptionDuplicate, f.contains(.descriptionDuplicate))

        add(.h1Missing, c.h1Count == 0)
        add(.h1Multiple, c.h1Count > 1)
        add(.h1Empty, c.headings.emptyH1)
        add(.h1Duplicate, f.contains(.h1Duplicate))
        add(.h1EqualsTitle, c.h1EqualsTitle)
        add(.h1TooLong, c.h1MaxLength > t.h1Max)

        add(.headingSkippedLevel, c.headings.skippedLevel)
        add(.headingEmpty, c.headings.emptyOther)
        add(.headingBeforeH1, c.headings.beforeH1)
        add(.h2Missing, !c.hasH2)
        add(.h2TooLong, c.h2MaxLength > t.h2Max)
        add(.h2Duplicate, f.contains(.h2Duplicate))

        add(.canonicalMissing, m.canonicalTarget == nil && !c.hasCanonicalTag)
        if f.contains(.severalCanonicals) { add(f.contains(.differentCanonicals) ? .canonicalMultipleDifferent : .canonicalMultipleSame) }
        add(.canonicalRelative, c.canonicalRelative)

        if c.hasHreflang {
            add(.hreflangInvalidCode, c.hreflangInvalid)
            add(.hreflangNoXDefault, !c.hreflangXDefault)
            add(.hreflangNoSelf, f.contains(.hreflangLinks) && !f.contains(.hreflangSelf))
            add(.hreflangTargetNon200, f.contains(.wrongHreflangTarget))
            add(.hreflangNoReturn, f.contains(.hreflangNoReturn))
        }

        add(.duplicateContent, f.contains(.contentDuplicate))
        add(.nearDuplicateContent, m.nearDuplicate != nil)
        add(.urlVariantDuplicate, f.contains(.urlDuplicate))
        add(.lowWordCount, c.words < t.minWords)
        add(.imagesWithoutAlt, c.imagesWithoutAlt > 0)
        add(.imagesEmptyAlt, c.imagesEmptyAlt > 0)
        add(.imagesLongAlt, c.altMaxLength > t.altMax)
        add(.jsRenderedContent, c.clientRendered)
        add(.mixedContent, c.insecureResources > 0)
        add(.jsonLDInvalid, c.jsonLDInvalid)
        add(.schemaFieldMissing, c.schemaFieldMissing)

        add(.brokenInternalLinks, m.brokenOutlinks > 0)
        add(.linksToRedirects, m.redirectOutlinks > 0)
        add(.internalNofollow, m.nofollowOutlinks > 0)
        add(.noInternalOutlinks, !f.contains(.linksToOthers))
        add(.tooManyInternalOutlinks, m.outInternal > t.outInternalMax)
        add(.tooManyExternalOutlinks, m.outExternal > t.outExternalMax)
        if !f.isDisjoint(with: .linkIssues) {
            for i in LinkChecks.ids { add(i, LinkChecks.Mask(truncatingIfNeeded: f.rawValue) & LinkChecks.bit(i) != 0) }
        }
        add(.brokenAnchors, f.contains(.brokenAnchors))
        out += URLChecks.issues(url, t)

        // Неиндексируемой странице вес не нужен, поэтому проверки по входящим – только для индексируемых.
        guard isSpider, indexable, id != startId else { return }
        add(.orphanPages, f.contains(.inSitemap) && m.uniqueInlinks == 0)
        if let d = m.depth { add(.deepPages, d > t.maxClickDepth) }
        add(.fewInlinks, (1...max(1, t.fewInlinksMax)).contains(m.uniqueInlinks))
        if m.uniqueInlinks > 0 {
            add(.nofollowInlinksOnly, !f.contains(.followedInlink))
            add(.nonIndexableInlinksOnly, !f.contains(.indexableInlink))
        }
    }
}
