import Foundation
import SQLite3

public struct StoreError: Error, CustomStringConvertible {
    public var description: String
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
/// Нулевой указатель SQLite понял бы как NULL, а не как пустую строку.
private nonisolated(unsafe) let emptyText = UnsafePointer(strdup("")!)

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
        return Statement(stmt, db: self)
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
    /// Соединение не закроется, пока жив запрос.
    private let db: SQLiteDB
    init(_ stmt: OpaquePointer, db: SQLiteDB) { self.stmt = stmt; self.db = db }
    deinit { sqlite3_finalize(stmt) }

    @discardableResult
    func bind(_ values: Any?...) -> Statement { bind(list: values) }

    @discardableResult
    func bind(list values: [Any?]) -> Statement {
        reset()
        for (i, v) in values.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case nil: sqlite3_bind_null(stmt, idx)
            case let x as Int: sqlite3_bind_int64(stmt, idx, Int64(x))
            case let x as Int32: sqlite3_bind_int64(stmt, idx, Int64(x))
            case let x as Int64: sqlite3_bind_int64(stmt, idx, x)
            case let x as Bool: sqlite3_bind_int64(stmt, idx, x ? 1 : 0)
            case let x as UInt8: sqlite3_bind_int64(stmt, idx, Int64(x))
            case let x as Double: sqlite3_bind_double(stmt, idx, x)
            case let x as String: set(idx, x)
            case let x as Data:
                x.withUnsafeBytes { buf in
                    _ = sqlite3_bind_blob(stmt, idx, buf.baseAddress, Int32(buf.count), SQLITE_TRANSIENT)
                }
            default: preconditionFailure("Тип \(type(of: v)) в SQLite не пишется")
            }
        }
        return self
    }

    func reset() {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
    }

    // Привязка без `Any?`: ссылок миллионы, и приведение типов стоило бы столько же, сколько сама вставка.
    func set(_ idx: Int32, _ value: Int) { sqlite3_bind_int64(stmt, idx, Int64(value)) }
    func set(_ idx: Int32, _ value: Double) { sqlite3_bind_double(stmt, idx, value) }
    func setNull(_ idx: Int32) { sqlite3_bind_null(stmt, idx) }
    /// Готовит запрос к повтору, оставляя привязанные значения.
    func rewind() { sqlite3_reset(stmt) }
    /// С длиной, а не до нулевого байта: U+0000 внутри текста не должен его обрезать.
    func set(_ idx: Int32, _ value: String) {
        var value = value
        _ = value.withUTF8 { buf in
            buf.withMemoryRebound(to: CChar.self) { sqlite3_bind_text(stmt, idx, $0.baseAddress ?? emptyText, Int32($0.count), SQLITE_TRANSIENT) }
        }
    }

    func run() throws { _ = try step() }

    /// true – есть строка, false – строки кончились. Сбой чтения – ошибка, а не «строк больше нет»:
    /// иначе часть обхода пропала бы молча.
    func step() throws -> Bool {
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw StoreError(description: "SQLite: \(String(cString: sqlite3_errmsg(db.handle)))")
        }
    }

    var columnNames: [String] { (0..<sqlite3_column_count(stmt)).map { String(cString: sqlite3_column_name(stmt, $0)) } }
    func isNull(_ col: Int32) -> Bool { sqlite3_column_type(stmt, col) == SQLITE_NULL }
    func int(_ col: Int32) -> Int { Int(sqlite3_column_int64(stmt, col)) }
    func double(_ col: Int32) -> Double { sqlite3_column_double(stmt, col) }
    func string(_ col: Int32) -> String? {
        guard let p = sqlite3_column_text(stmt, col) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(stmt, col))), as: UTF8.self)
    }
    /// Текст или blob без копии: указатель жив до следующего `step()`.
    func bytes(_ col: Int32) -> UnsafeBufferPointer<UInt8> {
        let p = sqlite3_column_blob(stmt, col)?.assumingMemoryBound(to: UInt8.self)
        return UnsafeBufferPointer(start: p, count: p == nil ? 0 : Int(sqlite3_column_bytes(stmt, col)))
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

/// Новое в файле обхода с прошлого чтения: так окно догоняет обходчик (P-428).
struct StoredChanges: Sendable {
    /// Адреса по порядку id, начиная с запрошенного.
    var urls: [String] = []
    var pages: [PageRecord] = []
    var links: [LinkRecord] = []
    /// rowid последней прочитанной ссылки.
    var lastLinkRow = 0
    var start: StoredStart?
}

/// То, что пишется один раз, при подготовке обхода.
struct StoredStart: Sendable {
    var startId: Int32?
    var robotsText: String?
    var sitemapIds: [Int32]
    var sitemapFiles: [SitemapEntry]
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

/// Файл обхода `.seocrawl` (SQLite). Новые обходы – в схеме v2 (`SchemaV2`), файлы старых версий читаются
/// и продолжаются в своей (`SchemaV1`): различаются только таблица страниц и сохранённый HTML.
public final class CrawlStore: @unchecked Sendable {
    public let fileURL: URL
    let db: SQLiteDB
    /// 1 – файл версии до P-428, 2 – текущая схема. Больше – файл из более новой версии: `open` его не отдаёт.
    let schema: Int
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public static let fileExtension = "seocrawl"

    private init(fileURL: URL, db: SQLiteDB, schema: Int) {
        self.fileURL = fileURL
        self.db = db
        self.schema = schema
        encoder.outputFormatting = .withoutEscapingSlashes
    }

    private static let writerPragmas = "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"

    public static func create(at url: URL, config: CrawlConfig) throws -> CrawlStore {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = CrawlStore(fileURL: url, db: try SQLiteDB(path: url.path, readOnly: false), schema: SchemaV2.version)
        try store.db.exec(writerPragmas)
        // Одной транзакцией: файл без версии считался бы старым.
        try store.db.transaction {
            try store.db.exec(SchemaV2.ddl + SchemaV2.resultsDDL())
            try SchemaV2.addMissingColumns(store.db)
            try store.setMeta("schema", Data(String(SchemaV2.version).utf8))
            try store.setMeta("config", try store.encoder.encode(config))
            try store.setMeta("createdAt", Data(String(Date().timeIntervalSince1970).utf8))
            try store.setMeta("state", Data(CrawlState.idle.rawValue.utf8))
        }
        return store
    }

    public static func open(at url: URL, readOnly: Bool = false) throws -> CrawlStore {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StoreError(description: "Файл не найден: \(url.path)")
        }
        let db = try SQLiteDB(path: url.path, readOnly: readOnly)
        // Версия – до любой записи: файл незнакомой версии остаётся нетронутым.
        let schema = try schemaVersion(of: db)
        guard schema <= SchemaV2.version else {
            throw StoreError(description: "Файл обхода сделан в более новой версии SEOpars (формат \(schema), эта версия читает до \(SchemaV2.version)). "
                + "Обновите SEOpars, чтобы его открыть: \(url.path)")
        }
        if !readOnly {
            try db.exec(writerPragmas)
            if schema == 1 { try db.exec(SchemaV1.ddl) }
            // Сначала без блокировки: во время обхода настройки сохраняются вторым соединением, колонки тогда уже есть.
            else if try !SchemaV2.missingColumns(db).isEmpty { try db.transaction { try SchemaV2.addMissingColumns(db) } }
        }
        return CrawlStore(fileURL: url, db: db, schema: schema)
    }

    /// Обходы 0.9.0 и старше (схема v1) не поддерживаются (решение 2026-12-21). Файл открывается только для чтения и не меняется,
    /// поэтому вызывать до `open` на запись.
    public static func checkVersion(at url: URL) throws {
        let store = try open(at: url, readOnly: true)
        guard store.schema == 1 else { return }
        // Настроек нет – это не старый обход, а пустой файл или копия без -wal: о них скажет `config()`.
        _ = try store.config()
        throw StoreError(description: "Обход сделан в SEOpars 0.9.0 или старше, эта версия такие файлы не открывает: \(url.path)")
    }

    /// Версии в файле нет – формат v1. Таблицы `meta` нет в пустом файле и в копии без -wal: об этом скажет `load()`.
    private static func schemaVersion(of db: SQLiteDB) throws -> Int {
        guard try db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meta'").step() else { return 1 }
        let st = try db.prepare("SELECT value FROM meta WHERE key = 'schema'")
        guard try st.step() else { return 1 }
        let value = st.data(0).map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard let version = Int(value), version >= 2 else { throw StoreError(description: "Неизвестная версия формата файла обхода: «\(value)»") }
        return version
    }

    func setMeta(_ key: String, _ value: Data) throws {
        try db.prepare("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)").bind(key, value).run()
    }

    func meta(_ key: String) throws -> Data? {
        let st = try db.prepare("SELECT value FROM meta WHERE key = ?")
        st.bind(key)
        return try st.step() ? st.data(0) : nil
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
            if !w.pages.isEmpty { try insert(w.pages) }
            if !w.links.isEmpty {
                let st = try db.prepare("INSERT INTO links(source, target, anchor, rel, kind, zone, external) VALUES(?, ?, ?, ?, ?, ?, ?)")
                for l in w.links {
                    st.reset()
                    st.set(1, Int(l.source))
                    st.set(2, Int(l.target))
                    st.set(3, l.anchor)
                    st.set(4, Int(l.rel.rawValue))
                    st.set(5, Int(l.kind.rawValue))
                    st.set(6, Int(l.zone.rawValue))
                    st.set(7, l.external ? 1 : 0)
                    try st.run()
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

    private func insert(_ pages: [PageRecord]) throws {
        if schema == 1 {
            let st = try db.prepare("INSERT OR REPLACE INTO pages(id, record) VALUES(?, ?)")
            for p in pages { try st.bind(p.id, try encoder.encode(p)).run() }
            return
        }
        let preset = try config().userAgentPreset
        var st: Statement?
        for p in pages {
            let row = try SchemaV2.row(p, preset: preset, encoder: encoder)
            let insert = try st ?? db.prepare("INSERT OR REPLACE INTO pages(\(row.map(\.key).joined(separator: ", "))) "
                + "VALUES(\(row.map { _ in "?" }.joined(separator: ", ")))")
            st = insert
            try insert.bind(list: row.map(\.value)).run()
        }
    }

    // MARK: - Чтение

    func config() throws -> CrawlConfig {
        let data: Data?
        do { data = try meta("config") } catch {
            // Так выглядит копия обхода до P-7, у которого данные остались в -wal.
            throw StoreError(description: "В файле нет данных обхода. Возможно, это копия без файла «.seocrawl-wal», который лежит рядом "
                + "с исходным обходом: скопируйте их вместе или откройте исходный обход в SEOpars и закройте приложение (\(error))")
        }
        guard let data else { throw StoreError(description: "В файле нет настроек обхода") }
        return try decoder.decode(CrawlConfig.self, from: data)
    }

    private func state() throws -> CrawlState {
        try meta("state").flatMap { CrawlState(rawValue: String(decoding: $0, as: UTF8.self)) } ?? .idle
    }

    private func createdAt() throws -> Date {
        try meta("createdAt").flatMap { Double(String(decoding: $0, as: UTF8.self)) }.map { Date(timeIntervalSince1970: $0) } ?? Date()
    }

    /// Адреса по порядку id, начиная с `first`. id выдаются подряд с нуля; на случай дыр – пустые строки.
    public func urls(from first: Int = 0) throws -> [String] {
        var urls: [String] = []
        let st = try db.prepare("SELECT id, url FROM urls WHERE id >= ? ORDER BY id").bind(first)
        while try st.step() {
            let i = st.int(0) - first
            while urls.count < i { urls.append("") }
            urls.append(st.string(1) ?? "")
        }
        return urls
    }

    /// Все страницы по порядку id или только указанные, в их порядке.
    public func pages(_ ids: [Int32]? = nil) throws -> [PageRecord] {
        let st = try db.prepare((schema == 1 ? "SELECT record FROM pages" : "SELECT pages.*, urls.url FROM pages LEFT JOIN urls USING(id)")
            + (ids == nil ? " ORDER BY id" : " WHERE id = ?"))
        let row = NamedRow(st)
        func page() throws -> PageRecord {
            if schema == 1 { return try decoder.decode(PageRecord.self, from: st.data(0) ?? Data()) }
            return try SchemaV2.page(row, decoder: decoder)
        }
        var pages: [PageRecord] = []
        if let ids {
            for id in ids {
                guard try st.bind(id).step() else { throw StoreError(description: "В файле обхода нет страницы \(id)") }
                pages.append(try page())
            }
        } else {
            while try st.step() {
                // Нечитаемую запись старого файла пропускаем, как раньше.
                if schema == 1 { if let p = try? page() { pages.append(p) } } else { pages.append(try page()) }
            }
        }
        return pages
    }

    /// Ссылки в порядке записи: rowid только растёт, ссылки не удаляются.
    public func links(after row: Int = 0) throws -> (links: [LinkRecord], last: Int) {
        var links: [LinkRecord] = []
        var last = row
        let st = try db.prepare("SELECT source, target, anchor, rel, kind, zone, external, rowid FROM links WHERE rowid > ? ORDER BY rowid").bind(row)
        while try st.step() {
            links.append(LinkRecord(
                source: Int32(st.int(0)), target: Int32(st.int(1)), anchor: st.string(2) ?? "",
                rel: RelFlags(rawValue: UInt8(st.int(3))), kind: LinkKind(rawValue: UInt8(st.int(4))) ?? .anchor,
                zone: LinkZone(rawValue: UInt8(st.int(5))) ?? .other, external: st.int(6) != 0
            ))
            last = st.int(7)
        }
        return (links, last)
    }

    func lastLinkRow() throws -> Int {
        let st = try db.prepare("SELECT MAX(rowid) FROM links")
        return try st.step() ? st.int(0) : 0
    }

    private func start() throws -> StoredStart {
        var start = StoredStart(
            startId: try meta("startId").flatMap { Int32(String(decoding: $0, as: UTF8.self)) },
            robotsText: try meta("robots").map { String(decoding: $0, as: UTF8.self) }, sitemapIds: [], sitemapFiles: [])
        let ss = try db.prepare("SELECT id FROM sitemap")
        while try ss.step() { start.sitemapIds.append(Int32(ss.int(0))) }
        // Таблицы нет в файлах старше 2026-11-12, а только для чтения она не создаётся (`report`): тогда пусто.
        if let fs = try? db.prepare("SELECT id, file FROM sitemap_files ORDER BY rowid") {
            while try fs.step() { start.sitemapFiles.append(SitemapEntry(id: Int32(fs.int(0)), file: fs.string(1) ?? "")) }
        }
        return start
    }

    /// Новое в файле одним снимком: ссылка не может прийти раньше своего адреса, даже если обходчик как раз пишет.
    func changes(urlsFrom first: Int, pages ids: [Int32], linksAfter row: Int, withStart: Bool) throws -> StoredChanges {
        try db.exec("BEGIN")
        defer { try? db.exec("COMMIT") }
        let (links, last) = try links(after: row)
        return StoredChanges(urls: try urls(from: first), pages: try pages(ids), links: links, lastLinkRow: last, start: withStart ? try start() : nil)
    }

    public func load() throws -> StoredCrawl {
        let config = try config()
        let start = try start()
        var queue: [QueueItem] = []
        let qs = try db.prepare("SELECT id, depth, priority, seq FROM queue ORDER BY priority, seq")
        while try qs.step() {
            queue.append(QueueItem(id: Int32(qs.int(0)), depth: qs.int(1), priority: qs.int(2), seq: qs.int(3)))
        }
        return StoredCrawl(config: config, state: try state(), createdAt: try createdAt(), startId: start.startId, robotsText: start.robotsText,
                           urls: try urls(), pages: try pages(), links: try links().links, queue: queue,
                           sitemapIds: start.sitemapIds, sitemapFiles: start.sitemapFiles)
    }

    /// Исходный код, сохранённый во время обхода: есть только в файлах версий до P-425.
    public func html(for id: Int32) -> String? {
        guard schema == 1, let st = try? db.prepare("SELECT html FROM pages WHERE id = ?").bind(id),
              (try? st.step()) == true, let blob = st.data(0),
              let raw = try? (blob as NSData).decompressed(using: .lzfse) as Data else { return nil }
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

    /// Версию схемы не проверяет: обход из более новой версии SEOpars виден в списке, а при открытии будет понятная ошибка.
    private static func readSummary(at url: URL) throws -> Summary {
        let db = try SQLiteDB(path: url.path, readOnly: true)
        let store = CrawlStore(fileURL: url, db: db, schema: try schemaVersion(of: db))
        let cfg = try store.config()
        var count = 0
        if let st = try? db.prepare("SELECT COUNT(*) FROM pages"), try st.step() { count = st.int(0) }
        let start = cfg.mode == .list ? (cfg.listURLs.first ?? "Список URL") : cfg.startURL
        return Summary(fileURL: url, startURL: start, createdAt: try store.createdAt(), pages: count, state: try store.state())
    }
}
