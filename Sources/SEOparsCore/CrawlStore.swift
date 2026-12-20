import Foundation
import SQLite3

public struct StoreError: Error, CustomStringConvertible {
    public var description: String
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Минимальная обёртка над SQLite.
final class SQLiteDB {
    private(set) var handle: OpaquePointer?

    init(path: String, readOnly: Bool) throws {
        var target = path
        var flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        // Только для чтения SQLite в macOS не открывает файл в режиме WAL, если рядом нет -wal
        // («unable to open database file», P-7). Без -wal писателя нет и все данные уже в самом файле,
        // поэтому его можно читать как неизменяемый. При живом -wal так нельзя: immutable не видит его страниц.
        if readOnly, !FileManager.default.fileExists(atPath: path + "-wal") {
            target = URL(fileURLWithPath: path).absoluteString + "?immutable=1"
            flags |= SQLITE_OPEN_URI
        }
        guard sqlite3_open_v2(target, &handle, flags | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { throw openError(path) }
        sqlite3_busy_timeout(handle, 3000)
        // SQLite читает файл лениво: проверяем сразу, чтобы ошибка была понятной, а не всплыла в первом запросе.
        var st: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, "SELECT count(*) FROM sqlite_master", -1, &st, nil) == SQLITE_OK ? sqlite3_step(st) : SQLITE_ERROR
        sqlite3_finalize(st)
        guard rc == SQLITE_ROW else { throw openError(path) }
    }

    /// Закрывает соединение (handle = nil, чтобы deinit не закрыл его второй раз) и описывает ошибку.
    private func openError(_ path: String) -> StoreError {
        let code = handle.map { sqlite3_errcode($0) } ?? SQLITE_CANTOPEN
        let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "?"
        sqlite3_close_v2(handle)
        handle = nil
        let hint = code == SQLITE_NOTADB ? "файл повреждён или это не файл обхода SEOpars" : "не удалось прочитать файл"
        return StoreError(description: "Не открыть файл обхода \(path): \(hint) (SQLite: \(msg))")
    }

    /// Переносит всё из -wal в сам файл и обнуляет -wal: после этого копия одного файла полная (P-7).
    func checkpoint() throws {
        guard sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK else {
            throw StoreError(description: "SQLite: \(String(cString: sqlite3_errmsg(handle)))")
        }
    }

    deinit { sqlite3_close_v2(handle) }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(handle, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "?"
            sqlite3_free(err)
            throw StoreError(description: "SQLite: \(msg)")
        }
    }

    func prepare(_ sql: String) throws -> Statement {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError(description: "SQLite: \(String(cString: sqlite3_errmsg(handle)))")
        }
        return Statement(stmt)
    }

    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}

final class Statement {
    let stmt: OpaquePointer
    init(_ stmt: OpaquePointer) { self.stmt = stmt }
    deinit { sqlite3_finalize(stmt) }

    @discardableResult
    func bind(_ values: Any?...) -> Statement {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        for (i, v) in values.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case nil: sqlite3_bind_null(stmt, idx)
            case let x as Int: sqlite3_bind_int64(stmt, idx, Int64(x))
            case let x as Int32: sqlite3_bind_int64(stmt, idx, Int64(x))
            case let x as Int64: sqlite3_bind_int64(stmt, idx, x)
            case let x as Bool: sqlite3_bind_int64(stmt, idx, x ? 1 : 0)
            case let x as UInt8: sqlite3_bind_int64(stmt, idx, Int64(x))
            case let x as String: sqlite3_bind_text(stmt, idx, x, -1, SQLITE_TRANSIENT)
            case let x as Data:
                x.withUnsafeBytes { buf in
                    _ = sqlite3_bind_blob(stmt, idx, buf.baseAddress, Int32(buf.count), SQLITE_TRANSIENT)
                }
            default: sqlite3_bind_null(stmt, idx)
            }
        }
        return self
    }

    func run() throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw StoreError(description: "SQLite: \(String(cString: sqlite3_errmsg(sqlite3_db_handle(stmt))))")
        }
    }

    func step() -> Bool { sqlite3_step(stmt) == SQLITE_ROW }

    func int(_ col: Int32) -> Int { Int(sqlite3_column_int64(stmt, col)) }
    func string(_ col: Int32) -> String? {
        guard let p = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: p)
    }
    func data(_ col: Int32) -> Data? {
        guard let p = sqlite3_column_blob(stmt, col) else { return nil }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, col)))
    }
}

/// Запись очереди обхода.
public struct QueueItem: Sendable, Equatable {
    public var id: Int32
    public var depth: Int
    /// 0 — найдено по ссылкам, 1 — из sitemap/списка.
    public var priority: Int
    public var seq: Int
}

/// Всё, что лежит в файле обхода.
public struct StoredCrawl: Sendable {
    public var config: CrawlConfig
    public var state: CrawlState
    public var createdAt: Date
    public var startId: Int32?
    public var robotsText: String?
    public var urls: [String]
    public var pages: [PageRecord]
    public var links: [LinkRecord]
    public var queue: [QueueItem]
    public var sitemapIds: [Int32]
    /// Файлы sitemap по URL (№ 104). В файлах старше 2026-11-12 таблицы нет — пусто.
    public var sitemapFiles: [SitemapEntry] = []
}

/// Изменения за один сброс на диск. Применяются одной транзакцией: если приложение упадёт,
/// файл останется согласованным — незаписанные страницы всё ещё будут в очереди.
struct StoreWrite {
    var newURLs: [URLEntry] = []
    var pages: [PageRecord] = []
    var links: [LinkRecord] = []
    var queueAdd: [QueueItem] = []
    var queueRemove: [Int32] = []
    var sitemapIds: [Int32] = []
    var sitemapFiles: [SitemapEntry] = []
    var meta: [String: Data] = [:]

    var isEmpty: Bool {
        newURLs.isEmpty && pages.isEmpty && links.isEmpty && queueAdd.isEmpty && queueRemove.isEmpty && sitemapIds.isEmpty
            && sitemapFiles.isEmpty && meta.isEmpty
    }
}

/// Файл обхода `.seocrawl` (SQLite).
public final class CrawlStore: @unchecked Sendable {
    public let fileURL: URL
    let db: SQLiteDB
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public static let fileExtension = "seocrawl"

    private init(fileURL: URL, readOnly: Bool) throws {
        self.fileURL = fileURL
        db = try SQLiteDB(path: fileURL.path, readOnly: readOnly)
        if !readOnly {
            // pages.html с P-425 не заполняется: HTML лежит только в файлах старых версий. Колонка остаётся,
            // чтобы 0.8.0 и старше открывали и продолжали новые обходы.
            try db.exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value BLOB);
            CREATE TABLE IF NOT EXISTS urls(id INTEGER PRIMARY KEY, url TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS pages(id INTEGER PRIMARY KEY, record BLOB NOT NULL, html BLOB);
            CREATE TABLE IF NOT EXISTS links(source INTEGER, target INTEGER, anchor TEXT, rel INTEGER, kind INTEGER, zone INTEGER, external INTEGER);
            CREATE TABLE IF NOT EXISTS queue(id INTEGER PRIMARY KEY, depth INTEGER, priority INTEGER, seq INTEGER);
            CREATE TABLE IF NOT EXISTS sitemap(id INTEGER PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS sitemap_files(id INTEGER, file TEXT, PRIMARY KEY(id, file));
            """)
        }
    }

    public static func create(at url: URL, config: CrawlConfig) throws -> CrawlStore {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = try CrawlStore(fileURL: url, readOnly: false)
        try store.setMeta("config", try store.encoder.encode(config))
        try store.setMeta("createdAt", Data(String(Date().timeIntervalSince1970).utf8))
        try store.setMeta("state", Data(CrawlState.idle.rawValue.utf8))
        return store
    }

    public static func open(at url: URL, readOnly: Bool = false) throws -> CrawlStore {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StoreError(description: "Файл не найден: \(url.path)")
        }
        return try CrawlStore(fileURL: url, readOnly: readOnly)
    }

    func setMeta(_ key: String, _ value: Data) throws {
        try db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)").bind(key, value).run()
    }

    func meta(_ key: String) throws -> Data? {
        let st = try db.prepare("SELECT value FROM meta WHERE key = ?")
        st.bind(key)
        return st.step() ? st.data(0) : nil
    }

    public func saveConfig(_ config: CrawlConfig) throws {
        try setMeta("config", try encoder.encode(config))
    }

    public func saveState(_ state: CrawlState) throws {
        try setMeta("state", Data(state.rawValue.utf8))
    }

    func write(_ w: StoreWrite) throws {
        guard !w.isEmpty else { return }
        try db.transaction {
            if !w.newURLs.isEmpty {
                let st = try db.prepare("INSERT OR IGNORE INTO urls(id, url) VALUES(?, ?)")
                for u in w.newURLs { try st.bind(u.id, u.url).run() }
            }
            if !w.pages.isEmpty {
                let st = try db.prepare("INSERT OR REPLACE INTO pages(id, record) VALUES(?, ?)")
                for p in w.pages { try st.bind(p.id, try encoder.encode(p)).run() }
            }
            if !w.links.isEmpty {
                let st = try db.prepare("INSERT INTO links(source, target, anchor, rel, kind, zone, external) VALUES(?, ?, ?, ?, ?, ?, ?)")
                for l in w.links {
                    try st.bind(l.source, l.target, l.anchor, l.rel.rawValue, l.kind.rawValue, l.zone.rawValue, l.external).run()
                }
            }
            if !w.queueAdd.isEmpty {
                let st = try db.prepare("INSERT OR REPLACE INTO queue(id, depth, priority, seq) VALUES(?, ?, ?, ?)")
                for q in w.queueAdd { try st.bind(q.id, q.depth, q.priority, q.seq).run() }
            }
            if !w.queueRemove.isEmpty {
                let st = try db.prepare("DELETE FROM queue WHERE id = ?")
                for id in w.queueRemove { try st.bind(id).run() }
            }
            if !w.sitemapIds.isEmpty {
                let st = try db.prepare("INSERT OR IGNORE INTO sitemap(id) VALUES(?)")
                for id in w.sitemapIds { try st.bind(id).run() }
            }
            if !w.sitemapFiles.isEmpty {
                let st = try db.prepare("INSERT OR IGNORE INTO sitemap_files(id, file) VALUES(?, ?)")
                for e in w.sitemapFiles { try st.bind(e.id, e.file).run() }
            }
            for (k, v) in w.meta { try setMeta(k, v) }
        }
        // Обход встал (пауза, завершение): переносим всё из -wal в сам файл. Приложение держит соединение
        // открытым, и без этого страницы лежат только в -wal, а копия одного .seocrawl пустая (P-7).
        // Данные уже записаны, поэтому сбой переноса – не ошибка записи: -wal перенесётся при закрытии.
        if let s = w.meta["state"].flatMap({ CrawlState(rawValue: String(decoding: $0, as: UTF8.self)) }), !s.isActive {
            try? db.checkpoint()
        }
    }

    public func load() throws -> StoredCrawl {
        let configData: Data?
        do { configData = try meta("config") } catch {
            // Так выглядит копия обхода до P-7, у которого данные остались в -wal.
            throw StoreError(description: "В файле нет данных обхода. Возможно, это копия без файла «.seocrawl-wal», который лежит рядом "
                + "с исходным обходом: скопируйте их вместе или откройте исходный обход в SEOpars и закройте приложение (\(error))")
        }
        guard let cfgData = configData else { throw StoreError(description: "В файле нет настроек обхода") }
        let config = try decoder.decode(CrawlConfig.self, from: cfgData)
        let state = try meta("state").flatMap { CrawlState(rawValue: String(decoding: $0, as: UTF8.self)) } ?? .idle
        let created = try meta("createdAt").flatMap { Double(String(decoding: $0, as: UTF8.self)) }.map { Date(timeIntervalSince1970: $0) } ?? Date()
        let startId = try meta("startId").flatMap { Int32(String(decoding: $0, as: UTF8.self)) }
        let robots = try meta("robots").map { String(decoding: $0, as: UTF8.self) }

        var urls: [String] = []
        let us = try db.prepare("SELECT id, url FROM urls ORDER BY id")
        while us.step() {
            let id = us.int(0)
            // id выдаются подряд с нуля; на случай дыр заполняем пустыми строками.
            while urls.count < id { urls.append("") }
            urls.append(us.string(1) ?? "")
        }

        var pages: [PageRecord] = []
        let ps = try db.prepare("SELECT record FROM pages ORDER BY rowid")
        while ps.step() {
            if let d = ps.data(0), let p = try? decoder.decode(PageRecord.self, from: d) { pages.append(p) }
        }

        var links: [LinkRecord] = []
        let ls = try db.prepare("SELECT source, target, anchor, rel, kind, zone, external FROM links ORDER BY rowid")
        while ls.step() {
            links.append(LinkRecord(
                source: Int32(ls.int(0)), target: Int32(ls.int(1)), anchor: ls.string(2) ?? "",
                rel: RelFlags(rawValue: UInt8(ls.int(3))), kind: LinkKind(rawValue: UInt8(ls.int(4))) ?? .anchor,
                zone: LinkZone(rawValue: UInt8(ls.int(5))) ?? .other, external: ls.int(6) != 0
            ))
        }

        var queue: [QueueItem] = []
        let qs = try db.prepare("SELECT id, depth, priority, seq FROM queue ORDER BY priority, seq")
        while qs.step() {
            queue.append(QueueItem(id: Int32(qs.int(0)), depth: qs.int(1), priority: qs.int(2), seq: qs.int(3)))
        }

        var sitemapIds: [Int32] = []
        let ss = try db.prepare("SELECT id FROM sitemap")
        while ss.step() { sitemapIds.append(Int32(ss.int(0))) }

        // Таблицы нет в файлах старше 2026-11-12, а только для чтения она не создаётся (`report`): тогда пусто.
        var sitemapFiles: [SitemapEntry] = []
        if let fs = try? db.prepare("SELECT id, file FROM sitemap_files ORDER BY rowid") {
            while fs.step() { sitemapFiles.append(SitemapEntry(id: Int32(fs.int(0)), file: fs.string(1) ?? "")) }
        }

        return StoredCrawl(config: config, state: state, createdAt: created, startId: startId, robotsText: robots,
                           urls: urls, pages: pages, links: links, queue: queue, sitemapIds: sitemapIds, sitemapFiles: sitemapFiles)
    }

    /// Исходный код, сохранённый во время обхода: есть только в файлах версий до P-425.
    public func html(for id: Int32) -> String? {
        guard let st = try? db.prepare("SELECT html FROM pages WHERE id = ?") else { return nil }
        st.bind(id)
        guard st.step(), let blob = st.data(0) else { return nil }
        guard let raw = try? (blob as NSData).decompressed(using: .lzfse) as Data else { return nil }
        return String(decoding: raw, as: UTF8.self)
    }

    /// Краткие сведения для списка обходов.
    public struct Summary: Sendable, Hashable {
        public var fileURL: URL
        public var startURL: String
        public var createdAt: Date
        public var pages: Int
        public var state: CrawlState
    }

    /// Нечитаемый файл в список обходов не попадает.
    public static func summary(at url: URL) -> Summary? {
        try? readSummary(at: url)
    }

    private static func readSummary(at url: URL) throws -> Summary {
        let store = try CrawlStore(fileURL: url, readOnly: true)
        guard let cfgData = try store.meta("config") else { throw StoreError(description: "В файле нет настроек обхода") }
        let cfg = try store.decoder.decode(CrawlConfig.self, from: cfgData)
        let state = try store.meta("state").flatMap { CrawlState(rawValue: String(decoding: $0, as: UTF8.self)) } ?? .idle
        let created = try store.meta("createdAt").flatMap { Double(String(decoding: $0, as: UTF8.self)) }.map { Date(timeIntervalSince1970: $0) } ?? Date()
        var count = 0
        if let st = try? store.db.prepare("SELECT COUNT(*) FROM pages"), st.step() { count = st.int(0) }
        let start = cfg.mode == .list ? (cfg.listURLs.first ?? "Список URL") : cfg.startURL
        return Summary(fileURL: url, startURL: start, createdAt: created, pages: count, state: state)
    }
}
