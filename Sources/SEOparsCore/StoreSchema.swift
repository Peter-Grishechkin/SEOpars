import Foundation

/// Схема файла обхода v2 (P-428): страница – колонками, чтобы таблицы и проверки работали запросами SQL.
enum SchemaV2 {
    static let version = 2

    /// Колонки `pages`, появившиеся после выпуска v2 (0.10.0). Версия схемы прежняя: 0.10–0.13 такой файл читают и продолжают,
    /// лишние колонки им не мешают (проверено 2026-12-21 на 0.10.0 и 0.13.0). Новую колонку добавлять только сюда, в `row` и в `page`: `addMissingColumns` создаст её
    /// и в новом файле, и в уже существующем. NULL – обход старше колонки, проверка по ней молчит.
    static let addedColumns = [
        ("insecure_resources", "INTEGER"), ("insecure_resource_samples", "TEXT"),  // P-747-12
        ("total_words", "INTEGER"), ("content_area_empty", "INTEGER"),  // P-5
        ("text_sketch", "BLOB"),  // P-747-7, формат – TextSketch
        ("anchor_ids", "BLOB"), ("fragment_links", "TEXT"),  // P-747-9, формат – PageAnchors и JSON [{"t": id цели, "f": якорь}]
        ("schema_types", "TEXT"), ("schema_faults", "TEXT"), ("jsonld_errors", "TEXT"),  // P-1065: SchemaTypes.packed (пусто – разметки нет), JSON SchemaFault и JSONLDError
        ("custom_fields", "TEXT"),  // P-1066: JSON FieldValue в порядке полей из настроек обхода
        ("robots_rule", "TEXT"),  // P-747-32: NULL – и у страницы, которая не закрыта
    ]

    /// Условие «закрыта в robots.txt», как `PageRecord.isClosedByRobots`. `missing` – колонки, которых в файле нет.
    static func isClosedByRobots(missing: Set<String>) -> String {
        "(state = '\(PageState.blockedByRobots.rawValue)'" + (missing.contains("robots_rule") ? "" : " OR robots_rule IS NOT NULL") + ")"
    }

    /// Дописывает в `pages` колонки из `addedColumns`, которых в файле нет. Вызывать внутри транзакции.
    static func addMissingColumns(_ db: SQLiteDB) throws {
        for (name, type) in try missingColumns(db) { try db.exec("ALTER TABLE pages ADD COLUMN \(name) \(type)") }
    }

    static func missingColumns(_ db: SQLiteDB) throws -> [(String, String)] {
        let st = try db.prepare("SELECT name FROM pragma_table_info('pages')")
        var present: Set<String> = []
        while try st.step() { present.insert(st.string(0) ?? "") }
        return addedColumns.filter { !present.contains($0.0) }
    }

    /// Имена таблиц те же, что в 0.9.0 и старше, а `pages.record` нет: эти версии на таком файле останавливаются с ошибкой и ничего в нём
    /// не меняют.
    ///
    /// `pages`: необязательное поле записи без значения – NULL, пустой список – тоже NULL, непустой – JSON.
    /// `word_count` NULL – HTML не разбирался (`PageRecord.html == nil`). Адрес страницы лежит только в `urls`.
    /// Колонки под строкой «считаются при записи» – то, чего SQLite сам не посчитает: длина в символах, как в Swift,
    /// ключи дублей без учёта регистра (`lower()` в SQLite знает только латиницу), разбор директив и кодов языка.
    static let ddl = """
    CREATE TABLE meta(key TEXT PRIMARY KEY, value BLOB);
    CREATE TABLE urls(id INTEGER PRIMARY KEY, url TEXT NOT NULL);
    CREATE TABLE pages(
        id INTEGER PRIMARY KEY, state TEXT NOT NULL, status INTEGER NOT NULL, error TEXT,
        redirect_url TEXT, redirect_to INTEGER,
        content_type TEXT NOT NULL, charset TEXT NOT NULL, sniffed_html INTEGER,
        response_ms INTEGER NOT NULL, size_bytes INTEGER NOT NULL, truncated INTEGER NOT NULL,
        discovery_depth INTEGER NOT NULL,
        crawled_at REAL NOT NULL, -- секунды от 2001-01-01 UTC, как в Date: datetime(crawled_at + 978307200, 'unixepoch')
        headers TEXT,
        title TEXT, title_count INTEGER, titles TEXT, -- titles и descriptions – JSON, только когда тегов больше одного
        description TEXT, description_count INTEGER, descriptions TEXT,
        keywords TEXT, meta_robots TEXT, meta_googlebot TEXT, meta_yandex TEXT, canonicals TEXT, hreflang TEXT,
        lang TEXT, viewport TEXT, og_title TEXT, og_description TEXT, og_image TEXT, twitter_card TEXT,
        meta_refresh TEXT, meta_refresh_url TEXT,
        head_count INTEGER, body_count INTEGER, head_breaker TEXT, head_hidden_tags TEXT,
        headings TEXT, word_count INTEGER, content_hash TEXT,
        script_count INTEGER, script_only_links INTEGER, anchor_targets INTEGER, script_only_link_samples TEXT,
        images_count INTEGER, images_without_alt INTEGER, images_without_alt_samples TEXT,
        images_empty_alt INTEGER, images_empty_alt_samples TEXT, alt_lengths TEXT, longest_alts TEXT,
        -- считаются при записи, при чтении записи не нужны
        url_key INTEGER, title_length INTEGER, title_key INTEGER, description_length INTEGER, description_key INTEGER,
        h1 TEXT, h1_key INTEGER, h1_max_length INTEGER, h1_equals_title INTEGER, h2 TEXT, h2_key INTEGER, h2_max_length INTEGER,
        h1_count INTEGER, h2_count INTEGER, h3_count INTEGER, h4_count INTEGER, h5_count INTEGER, h6_count INTEGER,
        noindex INTEGER, nofollow INTEGER, meta_refresh_valid INTEGER, hreflang_invalid INTEGER
    );
    CREATE TABLE links(source INTEGER, target INTEGER, anchor TEXT, rel INTEGER, kind INTEGER, zone INTEGER, external INTEGER);
    CREATE INDEX links_source ON links(source);
    CREATE INDEX links_target ON links(target);
    CREATE TABLE queue(id INTEGER PRIMARY KEY, depth INTEGER, priority INTEGER, seq INTEGER);
    CREATE TABLE sitemap(id INTEGER PRIMARY KEY);
    CREATE TABLE sitemap_files(id INTEGER, file TEXT, PRIMARY KEY(id, file));
    """

    /// Таблицы результатов анализа (P-430, P-431). Это кэш: `StoreAnalyzer` каждый раз пишет их заново рядом, с окончанием в имени, и подменяет
    /// прежние вместе с отметкой в `meta`. Поэтому колонки здесь меняются свободно, вместе с `StoreAnalyzer.rulesVersion`,
    /// а в 0.10–0.13 эти таблицы пустые и не читаются.
    ///
    /// `metrics` – как `PageMetrics`. `near_page` и `near_percent` – самая похожая страница без порога, `flags` – `PageFlags`,
    /// `out_degree` – уникальных целей ссылок, на них делится вес. `issues.issue` – `IssueID.rawValue`, `redirects` – как `RedirectInfo`.
    static let resultTables = ["metrics", "issues", "redirects"]
    static func resultsDDL(suffix: String = "") -> String { """
    CREATE TABLE metrics\(suffix)(
        id INTEGER PRIMARY KEY, depth INTEGER, inlinks INTEGER, unique_inlinks INTEGER, out_internal INTEGER, out_external INTEGER,
        broken_outlinks INTEGER, redirect_outlinks INTEGER, nofollow_outlinks INTEGER,
        canonical_target INTEGER, indexability TEXT, issues_count INTEGER, weight REAL, weight_rank INTEGER,
        out_degree INTEGER, near_page INTEGER, near_percent INTEGER, flags INTEGER
    );
    CREATE TABLE issues\(suffix)(issue TEXT, page INTEGER, PRIMARY KEY(issue, page)) WITHOUT ROWID;
    CREATE TABLE redirects\(suffix)(id INTEGER PRIMARY KEY, final_id INTEGER, final_url TEXT, final_status INTEGER, hops INTEGER, loop INTEGER);
    """ }

    /// Строка `pages`. `preset` – робот обхода: от него зависят noindex и nofollow, после начала обхода он не меняется.
    static func row(_ p: PageRecord, preset: UserAgentPreset, encoder: JSONEncoder) throws -> KeyValuePairs<String, Any?> {
        func json(_ v: (some Encodable & Collection)?) throws -> String? {
            guard let v, !v.isEmpty else { return nil }
            return String(decoding: try encoder.encode(v), as: UTF8.self)
        }
        let h = p.html
        func texts(_ level: Int) -> [String]? { h?.headings.filter { $0.level == level }.map(\.text) }
        func count(_ level: Int) -> Int? { h?.headings.count { $0.level == level } }
        let h1 = texts(1), h2 = texts(2)
        return [
            "id": p.id, "state": p.state.rawValue, "status": p.statusCode, "error": p.error,
            "redirect_url": p.redirectURL, "redirect_to": p.redirectTo,
            "content_type": p.contentType, "charset": p.charset, "sniffed_html": p.sniffedHTML,
            "response_ms": p.responseTimeMs, "size_bytes": p.sizeBytes, "truncated": p.truncated,
            "discovery_depth": p.discoveryDepth, "crawled_at": p.crawledAt.timeIntervalSinceReferenceDate,
            "headers": try json(p.headers),
            "title": h?.title, "title_count": h?.titles.count, "titles": try h.flatMap { $0.titles.count > 1 ? try json($0.titles) : nil },
            "description": h?.description, "description_count": h?.descriptions.count,
            "descriptions": try h.flatMap { $0.descriptions.count > 1 ? try json($0.descriptions) : nil },
            "keywords": h?.keywords, "meta_robots": try json(h?.metaRobots), "meta_googlebot": try json(h?.metaGooglebot),
            "meta_yandex": try json(h?.metaYandex), "canonicals": try json(h?.canonicals), "hreflang": try json(h?.hreflang),
            "lang": h?.lang, "viewport": h?.viewport, "og_title": h?.ogTitle, "og_description": h?.ogDescription,
            "og_image": h?.ogImage, "twitter_card": h?.twitterCard,
            "meta_refresh": h?.metaRefresh, "meta_refresh_url": h?.metaRefreshURL,
            "head_count": h?.headCount, "body_count": h?.bodyCount, "head_breaker": h?.headBreaker,
            "head_hidden_tags": try json(h?.headHiddenTags),
            "headings": try json(h?.headings), "word_count": h?.wordCount, "content_hash": h?.contentHash,
            "script_count": h?.scriptCount, "script_only_links": h?.scriptOnlyLinks, "anchor_targets": h?.anchorTargets,
            "script_only_link_samples": try json(h?.scriptOnlyLinkSamples),
            "images_count": h?.imagesCount, "images_without_alt": h?.imagesWithoutAlt,
            "images_without_alt_samples": try json(h?.imagesWithoutAltSamples),
            "images_empty_alt": h?.imagesEmptyAlt, "images_empty_alt_samples": try json(h?.imagesEmptyAltSamples),
            "alt_lengths": try json(h?.altLengths), "longest_alts": try json(h?.longestAlts),
            "insecure_resources": h?.insecureResources, "insecure_resource_samples": try json(h?.insecureResourceSamples),
            "total_words": h?.totalWords, "content_area_empty": h?.contentAreaIsEmpty, "text_sketch": h?.textSketch,
            "anchor_ids": h?.anchorIds, "fragment_links": try json(h?.fragmentLinks),
            "schema_types": h?.schemaTypes?.packed, "schema_faults": try json(h?.schemaFaults), "jsonld_errors": try json(h?.jsonLDErrors),
            "custom_fields": try json(h?.customFields), "robots_rule": p.robotsRule,

            "url_key": key(CrawlAnalyzer.variantKey(p.url)),
            "title_length": h?.title?.count, "title_key": textKey(h?.title),
            "description_length": h?.description?.count, "description_key": textKey(h?.description),
            "h1": h1?.first, "h1_key": textKey(h1?.first), "h1_max_length": h1?.map(\.count).max(),
            "h1_equals_title": h1?.first.map { !$0.isEmpty && $0.lowercased() == (h?.title ?? "").lowercased() },
            // h2 и h2_key – первый H2 области контента (P-5), остальное по H2 – по всем заголовкам страницы.
            "h2": h?.firstH2, "h2_key": textKey(h?.firstH2), "h2_max_length": h2?.map(\.count).max(),
            "h1_count": h1?.count, "h2_count": h2?.count, "h3_count": count(3), "h4_count": count(4), "h5_count": count(5), "h6_count": count(6),
            "noindex": CrawlAnalyzer.isNoindex(p, preset: preset),
            "nofollow": CrawlAnalyzer.hasNofollow(p, preset: preset),
            "meta_refresh_valid": h?.metaRefresh.map { HTMLAnalyzer.parseMetaRefresh($0) != nil },
            "hreflang_invalid": h.map { $0.hreflang.contains { !CrawlAnalyzer.isValidHreflang($0.lang) } },
        ]
    }

    /// Ключ дубля для текста. «й» одним знаком и двумя (так копируется с Mac) – одна буква, как при сравнении строк в Swift (P-747-24).
    static func textKey(_ text: String?) -> Int64? { key(CrawlAnalyzer.key(text)?.precomposedStringWithCanonicalMapping) }

    /// Ключ дубля: FNV-1a, 64 бита. Одинаковые тексты дают одинаковое число, случайное совпадение разных
    /// на 500 тысячах страниц – порядка 10⁻⁸.
    static func key(_ text: String?) -> Int64? {
        guard var text else { return nil }
        return text.withUTF8(key)
    }
    /// То же по байтам UTF-8 из файла обхода: анкоров миллионы, строка на каждый не нужна.
    static func key(_ bytes: UnsafeBufferPointer<UInt8>) -> Int64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in bytes { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return Int64(bitPattern: h)
    }

    /// Запись страницы из строки `pages` с адресом в колонке `url`.
    static func page(_ r: NamedRow, decoder: JSONDecoder) throws -> PageRecord {
        func list<T: Decodable>(_ name: String) throws -> [T] {
            try r.string(name).map { try decoder.decode([T].self, from: Data($0.utf8)) } ?? []
        }
        func bool(_ name: String) -> Bool? { r.int(name).map { $0 != 0 } }
        guard let id = r.int("id"), let url = r.string("url"), let state = r.string("state").flatMap(PageState.init(rawValue:)) else {
            throw StoreError(description: "В файле обхода повреждена запись страницы \(r.int("id") ?? -1)")
        }
        var p = PageRecord(id: Int32(id), url: url, state: state)
        p.statusCode = r.int("status") ?? 0
        p.error = r.string("error")
        p.redirectURL = r.string("redirect_url")
        p.redirectTo = r.int("redirect_to").map(Int32.init)
        p.contentType = r.string("content_type") ?? ""
        p.charset = r.string("charset") ?? ""
        p.sniffedHTML = bool("sniffed_html")
        p.responseTimeMs = r.int("response_ms") ?? 0
        p.sizeBytes = r.int("size_bytes") ?? 0
        p.truncated = bool("truncated") ?? false
        p.discoveryDepth = r.int("discovery_depth") ?? 0
        p.crawledAt = Date(timeIntervalSinceReferenceDate: r.double("crawled_at"))
        p.headers = try r.string("headers").map { try decoder.decode([String: String].self, from: Data($0.utf8)) } ?? [:]
        p.robotsRule = r.string("robots_rule")
        guard let words = r.int("word_count") else { return p }

        var h = HTMLInfo()
        h.titles = try r.string("titles") == nil ? r.string("title").map { [$0] } ?? [] : list("titles")
        h.descriptions = try r.string("descriptions") == nil ? r.string("description").map { [$0] } ?? [] : list("descriptions")
        h.keywords = r.string("keywords")
        h.metaRobots = try list("meta_robots")
        h.metaGooglebot = try list("meta_googlebot")
        h.metaYandex = try list("meta_yandex")
        h.canonicals = try list("canonicals")
        h.hreflang = try list("hreflang")
        h.lang = r.string("lang")
        h.viewport = r.string("viewport")
        h.ogTitle = r.string("og_title")
        h.ogDescription = r.string("og_description")
        h.ogImage = r.string("og_image")
        h.twitterCard = r.string("twitter_card")
        h.metaRefresh = r.string("meta_refresh")
        h.metaRefreshURL = r.string("meta_refresh_url")
        h.headCount = r.int("head_count")
        h.bodyCount = r.int("body_count")
        h.headBreaker = r.string("head_breaker")
        h.headHiddenTags = try list("head_hidden_tags")
        h.headings = try list("headings")
        h.wordCount = words
        h.contentHash = r.string("content_hash") ?? ""
        h.scriptCount = r.int("script_count")
        h.scriptOnlyLinks = r.int("script_only_links")
        h.anchorTargets = r.int("anchor_targets")
        h.scriptOnlyLinkSamples = try list("script_only_link_samples")
        h.imagesCount = r.int("images_count") ?? 0
        h.imagesWithoutAlt = r.int("images_without_alt") ?? 0
        h.imagesWithoutAltSamples = try list("images_without_alt_samples")
        h.imagesEmptyAlt = r.int("images_empty_alt") ?? 0
        h.imagesEmptyAltSamples = try list("images_empty_alt_samples")
        h.altLengths = try list("alt_lengths")
        h.longestAlts = try list("longest_alts")
        h.insecureResources = r.int("insecure_resources")
        h.insecureResourceSamples = try list("insecure_resource_samples")
        h.totalWords = r.int("total_words")
        h.contentAreaIsEmpty = bool("content_area_empty")
        h.textSketch = r.data("text_sketch")
        h.anchorIds = r.data("anchor_ids")
        h.fragmentLinks = try list("fragment_links")
        h.schemaTypes = r.string("schema_types").map(SchemaTypes.init(packed:))
        h.schemaFaults = try list("schema_faults")
        h.jsonLDErrors = try list("jsonld_errors")
        if r.string("custom_fields") != nil { h.customFields = try list("custom_fields") }
        p.html = h
        return p
    }
}

/// Текущая строка запроса с доступом по имени колонки: полей у страницы больше пятидесяти, по номерам легко ошибиться.
struct NamedRow {
    let st: Statement
    private let columns: [String: Int32]

    init(_ st: Statement) {
        self.st = st
        columns = Dictionary(uniqueKeysWithValues: st.columnNames.enumerated().map { ($0.element, Int32($0.offset)) })
    }

    /// Колонки из `addedColumns` может не быть: файл старше неё открыт только для чтения. Нет другой – ошибка в коде, а не в файле.
    private func column(_ name: String) -> Int32? {
        guard let c = columns[name] else {
            precondition(SchemaV2.addedColumns.contains { $0.0 == name }, "Нет колонки \(name)")
            return nil
        }
        return st.isNull(c) ? nil : c
    }
    func int(_ name: String) -> Int? { column(name).map(st.int) }
    func double(_ name: String) -> Double { column(name).map(st.double) ?? 0 }
    func string(_ name: String) -> String? { column(name).flatMap(st.string) }
    func data(_ name: String) -> Data? { column(name).flatMap(st.data) }
}
