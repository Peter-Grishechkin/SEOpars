import Foundation
import SQLite3

/// Ошибка, готовый текст которой видит пользователь. Любую ошибку показывать через `localizedDescription`: у чужих `"\(error)"` – это «Error Domain=… UserInfo=…».
public struct StoreError: LocalizedError, CustomStringConvertible {
    public var description: String
    public var errorDescription: String? { description }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
/// Нулевой указатель SQLite понял бы как NULL, а не как пустую строку.
private nonisolated(unsafe) let emptyText = UnsafePointer(strdup("")!)

/// Минимальная обёртка над SQLite.
final class SQLiteDB {
    private(set) var handle: OpaquePointer?
    /// Временная база, подключённая к соединению: её файл удалится не раньше, чем оно закроется. Держать её в `CrawlResults` мало: запросы живут дольше.
    var attached: TemporaryFile?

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
        // Нет прав на запись – SQLite молча открывает для чтения, и ошибка всплыла бы только в первой записи.
        if !readOnly, sqlite3_db_readonly(handle, "main") == 1 { throw StoreError(description: "Файл обхода \(path) доступен только для чтения") }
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
            throw failure()
        }
    }

    /// Последняя ошибка соединения. С расширенным кодом: по словам «disk I/O error» не понять, что случилось, а кодов у неё три десятка.
    fileprivate func failure() -> StoreError {
        StoreError(description: "SQLite: \(String(cString: sqlite3_errmsg(handle))) (\(sqlite3_extended_errcode(handle)))")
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
            throw failure()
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
        default: throw db.failure()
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
struct QueueItem: Sendable, Equatable {
    var id: Int32
    var depth: Int
    /// 0 — найдено по ссылкам, 1 — из sitemap/списка.
    var priority: Int
    var seq: Int
}

/// Где остановилось чтение sitemap: «Продолжить» не запрашивает прочитанное (P-747-61). Лежит в `meta`, пока sitemap не дочитан.
struct SitemapProgress: Codable {
    static let key = "sitemapProgress"
    /// Ещё не прочитаны. Файл, который сейчас загружается, тоже здесь: он уходит в `read` вместе со своими адресами.
    var queue: [String] = []
    /// Запрошены: второй раз в этом прогоне не нужны.
    var read: Set<String> = []
    /// Из них не загрузились или оказались не sitemap: могла пропасть сеть, поэтому после «Продолжить» запрашиваются снова.
    var failed: [String] = []
}

/// Что нужно обходчику, чтобы продолжить обход: без содержимого страниц и ссылок.
struct StoredProgress {
    var startId: Int32?
    var urls: [String]
    var crawled: [Int32]
    var queue: [QueueItem]
    var sitemapIds: [Int32]
    /// nil – sitemap дочитан, ещё не читался или обход сделан в 0.16 и старше.
    var sitemapProgress: SitemapProgress?
    var stats: CrawlStats
    /// Есть страницы, где слова посчитаны по всему тексту: обход начат до области контента (P-5).
    var hasWholeTextPages: Bool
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
    /// Правила страниц, закрытых в обходе 0.15 и старше: там они не записаны.
    var closingRules: [(id: Int32, rule: String)] = []
    var meta: [String: Data] = [:]

    var isEmpty: Bool {
        newURLs.isEmpty && pages.isEmpty && links.isEmpty && queueAdd.isEmpty && queueRemove.isEmpty && sitemapIds.isEmpty
            && sitemapFiles.isEmpty && closingRules.isEmpty && meta.isEmpty
    }
}

/// Файл обхода `.seocrawl` (SQLite), схема – `SchemaV2`. Файлы 0.9.0 и старше не открываются (решение 2026-12-21).
public final class CrawlStore: @unchecked Sendable {
    public let fileURL: URL
    let db: SQLiteDB
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    /// Робот обхода для записи страниц. Запоминается: после начала обхода он не меняется, а разбирать на каждую пачку страниц все настройки вместе со списком
    /// URL долго – 500 тысяч адресов занимают 119 мс (P-747-47).
    private var preset: UserAgentPreset?

    public static let fileExtension = "seocrawl"

    private init(fileURL: URL, db: SQLiteDB) {
        self.fileURL = fileURL
        self.db = db
        encoder.outputFormatting = .withoutEscapingSlashes
    }

    private static let writerPragmas = "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"

    public static func create(at url: URL, config: CrawlConfig) throws -> CrawlStore {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = CrawlStore(fileURL: url, db: try SQLiteDB(path: url.path, readOnly: false))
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
        // Версия – до записи и другим соединением: файл, который эта версия не открывает, остаётся нетронутым.
        let reader = CrawlStore(fileURL: url, db: try SQLiteDB(path: url.path, readOnly: true))
        try reader.checkVersion()
        if readOnly { return reader }
        let store = CrawlStore(fileURL: url, db: try SQLiteDB(path: url.path, readOnly: false))
        try store.db.exec(writerPragmas)
        // Сначала без блокировки: во время обхода настройки сохраняются вторым соединением, колонки тогда уже есть.
        if try !SchemaV2.missingColumns(store.db).isEmpty { try store.db.transaction { try SchemaV2.addMissingColumns(store.db) } }
        return store
    }

    private func checkVersion() throws {
        guard let version = try version() else {
            // Настроек тоже нет – это не старый обход, а пустой файл или копия без -wal: о них скажет `config()`.
            _ = try config()
            throw StoreError(description: "Обход сделан в SEOpars 0.9.0 или старше, эта версия такие файлы не открывает: \(fileURL.path)")
        }
        guard version <= SchemaV2.version else {
            throw StoreError(description: "Файл обхода сделан в более новой версии SEOpars (формат \(version), эта версия читает до \(SchemaV2.version)). "
                + "Обновите SEOpars, чтобы его открыть: \(fileURL.path)")
        }
    }

    /// Версия схемы; nil – в файле её нет: он сделан в 0.9.0 или старше, пуст или скопирован без -wal.
    private func version() throws -> Int? {
        guard try db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'meta'").step(), let data = try meta("schema") else { return nil }
        let value = String(decoding: data, as: UTF8.self)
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
        preset = nil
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
            if !w.closingRules.isEmpty {
                let st = try db.prepare("UPDATE pages SET robots_rule = ? WHERE id = ? AND robots_rule IS NULL")
                for r in w.closingRules { try st.bind(r.rule, r.id).run() }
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
        let preset = try preset ?? config().userAgentPreset
        self.preset = preset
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

    public func config() throws -> CrawlConfig {
        let data: Data?
        do { data = try meta("config") } catch {
            // Так выглядит копия обхода до P-7, у которого данные остались в -wal.
            throw StoreError(description: "В файле нет данных обхода. Возможно, это копия без файла «.seocrawl-wal», который лежит рядом "
                + "с исходным обходом: скопируйте их вместе или откройте исходный обход в SEOpars и закройте приложение (\(error.localizedDescription))")
        }
        guard let data else { throw StoreError(description: "В файле нет настроек обхода") }
        // С подробностями: по общему «данные в неверном формате» не понять, какие и чьи.
        do { return try decoder.decode(CrawlConfig.self, from: data) } catch {
            throw StoreError(description: "Настройки обхода в файле \(fileURL.path) не читаются: \(error)")
        }
    }

    func state() throws -> CrawlState {
        try meta("state").flatMap { CrawlState(rawValue: String(decoding: $0, as: UTF8.self)) } ?? .idle
    }

    func createdAt() throws -> Date {
        try meta("createdAt").flatMap { Double(String(decoding: $0, as: UTF8.self)) }.map { Date(timeIntervalSince1970: $0) } ?? Date()
    }

    /// Адреса по порядку id. id выдаются подряд с нуля; на случай дыр – пустые строки.
    func urls() throws -> [String] {
        var urls: [String] = []
        let st = try db.prepare("SELECT id, url FROM urls ORDER BY id")
        while try st.step() {
            while urls.count < st.int(0) { urls.append("") }
            urls.append(st.string(1) ?? "")
        }
        return urls
    }

    private func number(_ sql: String) throws -> Int {
        let st = try db.prepare(sql)
        return try st.step() ? st.int(0) : 0
    }

    func lastLinkRow() throws -> Int { try number("SELECT MAX(rowid) FROM links") }

    func ids(_ table: String) throws -> [Int32] {
        var ids: [Int32] = []
        let st = try db.prepare("SELECT id FROM \(table)")
        while try st.step() { ids.append(Int32(st.int(0))) }
        return ids
    }

    func startId() throws -> Int32? { try meta("startId").flatMap { Int32(String(decoding: $0, as: UTF8.self)) } }
    /// Стартовый адрес, как его обошли; пусто – обход ещё не подготовлен.
    func startURL() throws -> String {
        let st = try db.prepare("SELECT url FROM urls WHERE id = ?").bind(try startId())
        return try st.step() ? st.string(0) ?? "" : ""
    }
    /// Ключ `meta`, где лежит robots.txt. Стартового сайта – без хоста: так его читают и прежние версии. Других хостов – каждый своей строкой (P-747-60):
    /// в списке URL их бывают тысячи, и общий список пришлось бы переписывать из-за каждого.
    static func robotsKey(_ origin: String? = nil) -> String { "robots" + (origin.map { ":" + $0 } ?? "") }

    /// robots.txt стартового сайта или другого хоста `origin`. Пусто – файла на сайте нет, nil – до него обход не дошёл. Пустое значение SQLite хранит
    /// как NULL, поэтому смотрим и на саму строку `meta`.
    func robotsText(of origin: String? = nil) throws -> String? {
        let st = try db.prepare("SELECT value FROM meta WHERE key = ?").bind(Self.robotsKey(origin))
        return try st.step() ? st.data(0).map { String(decoding: $0, as: UTF8.self) } ?? "" : nil
    }
    /// nil – обход сделан в 0.15 или старше: был ли сбой, там не записано.
    func robotsFailures() throws -> [String: RobotsFailure]? { try meta("robotsFailures").map { try decoder.decode([String: RobotsFailure].self, from: $0) } }
    /// Закрытые страницы без записанного правила.
    func closedWithoutRule() throws -> [URLEntry] {
        var found: [URLEntry] = []
        let st = try db.prepare("SELECT id, url FROM pages JOIN urls USING(id) WHERE state = '\(PageState.blockedByRobots.rawValue)' AND robots_rule IS NULL")
        while try st.step() { found.append(URLEntry(id: Int32(st.int(0)), url: st.string(1) ?? "")) }
        return found
    }

    func queue() throws -> [QueueItem] {
        var queue: [QueueItem] = []
        let qs = try db.prepare("SELECT id, depth, priority, seq FROM queue ORDER BY priority, seq")
        while try qs.step() { queue.append(QueueItem(id: Int32(qs.int(0)), depth: qs.int(1), priority: qs.int(2), seq: qs.int(3))) }
        return queue
    }

    /// Адресов, которые ещё предстоит обойти.
    public func queueCount() throws -> Int { try number("SELECT COUNT(*) FROM queue WHERE id NOT IN (SELECT id FROM pages)") }

    /// Сколько адресов осталось обойти. nil – обход закончен, 0 – не начат: robots.txt и sitemap не дочитаны, страниц нет. Решает очередь, а не отметка
    /// о завершении: её нет и у обхода, который оборвался, когда обойдено было уже всё. Очереди верить можно: страница, её ссылки и новые адреса
    /// пишутся одной транзакцией, а начатый адрес стоит в очереди, пока страница не записана (P-747-49).
    public func unfinishedQueue() throws -> Int? {
        let queued = try queueCount()
        if queued > 0 { return queued }
        return try startId() == nil && state() != .finished ? 0 : nil
    }

    /// Состояние обхода, который сейчас не идёт, – для окна и списка обходов. Обходить больше нечего – «Завершён», даже если он оборвался или встал на паузу
    /// на последней странице: «Прерван» и «Пауза» без «Продолжить» сбивали бы с толку (P-747-49).
    func restingState() throws -> CrawlState {
        let state = try state()
        if try state == .finished || unfinishedQueue() == nil { return .finished }
        return state.isActive || state == .idle ? .interrupted : state
    }

    /// Счётчики обхода по записанным страницам. Адрес и заголовки берутся только у отказов и редиректов – на них смотрит подсказка про закрытый
    /// сайт (P-765, P-1069), а разбирать заголовки каждой страницы дольше всего остального.
    public func stats() throws -> CrawlStats {
        var stats = CrawlStats()
        // Файл старше колонки, открытый только для чтения: `report` в CLI.
        let rule = try SchemaV2.missingColumns(db).contains { $0.0 == "robots_rule" } ? "NULL" : "robots_rule"
        let st = try db.prepare("""
            SELECT state, status, CASE WHEN special THEN (SELECT url FROM urls WHERE urls.id = p.id) END, CASE WHEN special THEN redirect_url END,
            CASE WHEN special THEN headers END, \(rule) FROM (SELECT *, status IN (401, 403, 429, 503) OR status BETWEEN 300 AND 399 OR status >= 600 AS special FROM pages) AS p
            """)
        while try st.step() {
            var p = PageRecord(id: 0, url: st.string(2) ?? "", state: st.string(0).flatMap(PageState.init(rawValue:)) ?? .failed)
            p.statusCode = st.int(1)
            p.redirectURL = st.string(3)
            p.headers = try st.data(4).map { try decoder.decode([String: String].self, from: $0) } ?? [:]
            p.robotsRule = st.string(5)
            stats.add(p)
        }
        stats.queued = try queueCount()
        return stats
    }

    func progress() throws -> StoredProgress {
        StoredProgress(startId: try startId(), urls: try urls(), crawled: try ids("pages"), queue: try queue(), sitemapIds: try ids("sitemap"),
                       sitemapProgress: try meta(SitemapProgress.key).flatMap { try? decoder.decode(SitemapProgress.self, from: $0) }, stats: try stats(),
                       hasWholeTextPages: try number("SELECT EXISTS(SELECT 1 FROM pages WHERE word_count IS NOT NULL AND total_words IS NULL)") != 0)
    }

    /// Краткие сведения для списка обходов.
    public struct Summary: Sendable, Hashable {
        public var fileURL: URL
        public var startURL: String
        public var createdAt: Date
        public var pages: Int
        /// `restingState()`: идёт ли обход сейчас, по файлу не узнать.
        public var state: CrawlState
        /// Файл 0.9.0 или старше: в списке он есть, но не открывается.
        public var isOutdated = false
    }

    /// Нечитаемый файл в список обходов не попадает.
    public static func summary(at url: URL) -> Summary? {
        try? readSummary(at: url)
    }

    /// Обход, который эта версия не открывает, в списке виден: иначе он выглядел бы пропавшим.
    private static func readSummary(at url: URL) throws -> Summary {
        let store = CrawlStore(fileURL: url, db: try SQLiteDB(path: url.path, readOnly: true))
        let cfg = try store.config(), state = try store.state()
        return Summary(fileURL: url, startURL: cfg.mode == .list ? (cfg.listURLs.first ?? "Список URL") : cfg.startURL, createdAt: try store.createdAt(),
                       pages: try store.pageCount(state), state: (try? store.restingState()) ?? .interrupted, isOutdated: try store.version() == nil)
    }

    /// Число страниц для списка. Счёт по таблице читает её всю, на 500 тысячах страниц – до полутора секунд (P-747-23), поэтому у стоящего обхода,
    /// где после анализа не прибавилось ссылок, оно берётся из отметки анализа.
    private func pageCount(_ state: CrawlState) throws -> Int {
        if !state.isActive, let data = try meta(AnalysisSummary.key), let summary = try? decoder.decode(AnalysisSummary.self, from: data),
           summary.source.lastLink == (try lastLinkRow()) { return summary.pages }
        return try number("SELECT COUNT(*) FROM pages")
    }
}
