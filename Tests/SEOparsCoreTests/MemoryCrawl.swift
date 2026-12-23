import Foundation
@testable import SEOparsCore

// Обход целиком в памяти: так его держали окно и CLI до P-432 и P-433. Теперь это нужно только тестам: по нему работает образец
// (`CrawlAnalyzer.analyze`, MemoryAnalyzer.swift) и сценарии, которым файл не нужен. В ядре – только чтение по файлу (P-747-41).

/// Весь обход в памяти.
struct CrawlData: Sendable {
    var config: CrawlConfig
    var urls: [String] = []
    var pages: [PageRecord] = []
    var pageIndex: [Int32: Int] = [:]
    var links: [LinkRecord] = []
    var sitemapIds: Set<Int32> = []
    /// Файлы sitemap, где записан URL (№ 104). В обходах старше 2026-11-12 пусто.
    var sitemapFiles: [Int32: [String]] = [:]
    var startId: Int32?
    var robotsText: String?

    init(config: CrawlConfig) { self.config = config }

    init(stored: StoredCrawl) {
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

    func url(_ id: Int32) -> String {
        let i = Int(id)
        return i >= 0 && i < urls.count ? urls[i] : ""
    }

    func page(_ id: Int32) -> PageRecord? {
        pageIndex[id].map { pages[$0] }
    }
}

/// Всё, что лежит в файле обхода.
struct StoredCrawl: Sendable {
    var config: CrawlConfig
    var state: CrawlState
    var createdAt: Date
    var startId: Int32?
    var robotsText: String?
    var urls: [String]
    var pages: [PageRecord]
    var links: [LinkRecord]
    var queue: [QueueItem]
    var sitemapIds: [Int32]
    /// Файлы sitemap по URL (№ 104). В файлах старше 2026-11-12 таблицы нет – пусто.
    var sitemapFiles: [SitemapEntry] = []
}

extension CrawlStore {
    /// Весь обход в память.
    func load() throws -> StoredCrawl {
        // Одним снимком: обходчик может в это время писать.
        try db.exec("BEGIN")
        defer { try? db.exec("COMMIT") }
        var files: [SitemapEntry] = []
        let fs = try db.prepare("SELECT id, file FROM sitemap_files ORDER BY rowid")
        while try fs.step() { files.append(SitemapEntry(id: Int32(fs.int(0)), file: fs.string(1) ?? "")) }
        return StoredCrawl(config: try config(), state: try state(), createdAt: try createdAt(), startId: try startId(), robotsText: try robotsText(),
                           urls: try urls(), pages: try pages(), links: try links(), queue: try queue(), sitemapIds: try ids("sitemap"), sitemapFiles: files)
    }

    /// Все страницы по порядку id или только указанные, в их порядке.
    func pages(_ ids: [Int32]? = nil) throws -> [PageRecord] {
        let st = try db.prepare("SELECT pages.*, urls.url FROM pages LEFT JOIN urls USING(id)" + (ids == nil ? " ORDER BY id" : " WHERE id = ?"))
        let row = NamedRow(st), decoder = JSONDecoder()
        var pages: [PageRecord] = []
        if let ids {
            for id in ids {
                guard try st.bind(id).step() else { throw StoreError(description: "В файле обхода нет страницы \(id)") }
                pages.append(try SchemaV2.page(row, decoder: decoder))
            }
        } else {
            while try st.step() { pages.append(try SchemaV2.page(row, decoder: decoder)) }
        }
        return pages
    }

    /// Ссылки в порядке записи: rowid только растёт, ссылки не удаляются.
    func links() throws -> [LinkRecord] {
        var links: [LinkRecord] = []
        let st = try db.prepare("SELECT source, target, anchor, rel, kind, zone, external FROM links ORDER BY rowid")
        while try st.step() {
            links.append(LinkRecord(
                source: Int32(st.int(0)), target: Int32(st.int(1)), anchor: st.string(2) ?? "",
                rel: RelFlags(rawValue: UInt8(st.int(3))), kind: LinkKind(rawValue: UInt8(st.int(4))) ?? .anchor,
                zone: LinkZone(rawValue: UInt8(st.int(5))) ?? .other, external: st.int(6) != 0
            ))
        }
        return links
    }

    func saveState(_ state: CrawlState) throws {
        try setMeta("state", Data(state.rawValue.utf8))
    }
}
