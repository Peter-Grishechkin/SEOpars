import Foundation
import Synchronization
import Testing
@testable import SEOparsCore

/// Ядро под окном: список адресов из файла, запись страниц без разбора настроек, черновик настроек, предпросмотр зон (P-747-37, 45, 47).
@Suite struct WindowFixesTests {
    // MARK: Список адресов (P-747-37)

    static let list = "# мои страницы\r\nhttps://чай.рф/улун/\r\n\r\n  https://example.ru/b  \r\n#https://example.ru/c\r\n"

    /// Один файл – один список, в какой бы кодировке его ни сохранили.
    @Test(arguments: [
        ("UTF-8", Data(list.utf8)),
        ("UTF-8 с BOM", [0xEF, 0xBB, 0xBF] + Data(list.utf8)),
        ("windows-1251", list.data(using: .windowsCP1251)!),
        ("UTF-16 LE с BOM", [0xFF, 0xFE] + list.data(using: .utf16LittleEndian)!),
        ("UTF-16 BE с BOM", [0xFE, 0xFF] + list.data(using: .utf16BigEndian)!),
    ])
    func addressListInAnyEncoding(_ name: String, _ data: Data) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let file = dir.appendingPathComponent("list.txt")
            try data.write(to: file)
            #expect(try WeightReport.readList(contentsOf: file) == ["https://чай.рф/улун/", "https://example.ru/b"], "\(name)")
        }
    }

    /// Не текст и пропавший файл – ошибка с причиной, а не пустой список и не мусор вместо адресов.
    @Test func unreadableAddressListIsAnError() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let file = dir.appendingPathComponent("list.xlsx")
            #expect(throws: CocoaError.self) { try WeightReport.readList(contentsOf: file) }
            for data in [Data([0x50, 0x4B, 3, 4, 0x14, 0, 6, 0, 0xFF]), "https://example.ru/\n".data(using: .utf16LittleEndian)!] {
                try data.write(to: file)
                let error = #expect(throws: StoreError.self) { try WeightReport.readList(contentsOf: file) }
                #expect(error?.description.contains("Это не текстовый файл: list.xlsx") == true)
            }
        }
    }

    // MARK: Настройки (P-747-47)

    /// Настройки из файла обхода читаются до первой страницы, а не на каждую пачку: в них бывает список в полмиллиона адресов.
    @Test func pagesAreWrittenWithoutReadingConfigAgain() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var cfg = CrawlConfig()
            cfg.userAgentPreset = .yandexbot
            let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: cfg)
            func write(_ id: Int32) throws -> Bool {
                var page = PageRecord(id: id, url: "https://e.com/\(id)", state: .fetched)
                page.html = HTMLInfo()
                page.html?.metaYandex = ["noindex"]
                try store.write(StoreWrite(newURLs: [URLEntry(id: id, url: page.url)], pages: [page]))
                let st = try store.db.prepare("SELECT noindex FROM pages WHERE id = ?").bind(id)
                return try st.step() && st.int(0) == 1
            }
            #expect(try write(0))
            try store.setMeta("config", Data("не JSON".utf8))
            #expect(try write(1))
            // Настройки сменили через то же соединение: запомненный робот не остаётся прежним.
            cfg.userAgentPreset = .googlebot
            try store.saveConfig(cfg)
            #expect(try !write(2))
        }
    }

    /// Настройки в памяти: от настоящих даже после удаления остаётся файл в ~/Library/Preferences.
    final class MemoryDefaults: UserDefaults {
        nonisolated(unsafe) var stored: Data?
        override func data(forKey key: String) -> Data? { stored }
        override func set(_ value: Any?, forKey key: String) { stored = value as? Data }
    }

    static func config(_ start: String) -> CrawlConfig {
        var cfg = CrawlConfig()
        (cfg.startURL, cfg.listURLs) = (start, ["https://e.com/", "https://user:secret@e.com/"])
        return cfg
    }

    /// Правки подряд – одна запись, с последней; адресов с паролем в ней нет.
    @Test @MainActor func draftIsSavedAfterLastEdit() async throws {
        let defaults = MemoryDefaults(), draft = DraftStore(defaults, delay: .milliseconds(20))
        #expect(draft.load() == CrawlConfig())
        for i in 1...30 { draft.save(Self.config("https://e.com/\(i)")) }
        #expect(defaults.stored == nil)
        for _ in 0..<500 where defaults.stored == nil { try await Task.sleep(for: .milliseconds(10)) }
        let saved = draft.load()
        #expect(saved.startURL == "https://e.com/30" && saved.listURLs == ["https://e.com/"])
    }

    /// Выход из приложения: последняя правка пишется сразу, а запись, начатая раньше, её не затирает.
    @Test @MainActor func quitSavesLastEdit() async throws {
        let defaults = MemoryDefaults(), draft = DraftStore(defaults, delay: .milliseconds(1))
        for i in 1...20 {
            var old = Self.config("https://e.com/old")
            old.listURLs = (0..<2000).map { "https://e.com/\($0)" }
            draft.save(old)
            // В разные моменты прошлой записи: ждёт, кодирует, уже записала.
            try await Task.sleep(for: .milliseconds(i))
            draft.save(Self.config("https://e.com/\(i)"))
            draft.saveNow()
            #expect(draft.load().startURL == "https://e.com/\(i)")
            try await Task.sleep(for: .milliseconds(30))
            #expect(draft.load().startURL == "https://e.com/\(i)")
        }
        // Нечего записывать – ничего и не меняется.
        defaults.stored = nil
        draft.saveNow()
        #expect(defaults.stored == nil)
    }

    /// Предупреждение о пароле и сайт заголовков в режиме списка – по первому верному адресу, остальные не важны.
    @Test func firstValidAddressDecides() {
        var cfg = CrawlConfig()
        (cfg.mode, cfg.login, cfg.startURL) = (.list, "demo", "https://spider.ru/")
        for (list, site) in [(["", "#top", " www.stand.ru/a ", "http://b.ru/"], "stand.ru"), (["http://b.ru/", "https://stand.ru/"], "b.ru"), ([], nil)] as [([String], String?)] {
            cfg.listURLs = list
            #expect(cfg.headerSite == site && (cfg.passwordWarning != nil) == (site == "b.ru"), "\(list)")
        }
    }

    // MARK: Предпросмотр зон (P-747-45)

    @Test func zonePreviewShowsRulesAndHeuristic() {
        let html = "<body><nav><a href=\"/sale/\">Акции</a></nav><div class=\"promo\"><a href=\"/promo/\"></a></div></body>"
        // Регулярка в селекторе перебирала бы варианты без предела (P-747-59): правило с ней не применяется, как и правило с ошибкой.
        let rules = [ZoneRule(zone: .header, selector: "nav"), ZoneRule(zone: .aside, selector: "div::x"), ZoneRule(zone: .footer, selector: "div:matches(.*)")]
        #expect(ZoneRule.preview(rules, html: html) == [
            .init(link: "Акции – /sale/", zone: .header, heuristic: .nav),
            .init(link: "/promo/", zone: .other, heuristic: .other),
        ])
        #expect(ZoneRule.preview(rules, html: "<p>Без ссылок</p>").isEmpty)
        #expect(ZoneRule.preview([], html: String(repeating: "<a href=\"/a\">А</a>", count: 60)).count == 50)
    }
}

/// Удаление обхода в корзину (P-747-30). Настоящая Корзина не нужна: файлы переносятся в соседнюю папку.
@Suite @MainActor struct TrashTests {
    /// Папка обходов и вместо Корзины – папка рядом.
    struct Place {
        let crawls: URL, trash: URL
        /// Что переместили и что при этом заметили, по порядку.
        let moved = Moved()

        final class Moved: Sendable {
            private let list = Mutex<[String]>([])
            var names: [String] { list.withLock { $0 } }
            func add(_ name: String) { list.withLock { $0.append(name) } }
        }

        func move(_ file: URL) throws {
            try FileManager.default.moveItem(at: file, to: trash.appendingPathComponent(file.lastPathComponent))
            moved.add(file.lastPathComponent)
        }

        var left: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: crawls.path)) ?? []).sorted() }
    }

    static func withPlace(_ body: @MainActor (Place) async throws -> Void) async throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let place = Place(crawls: dir.appendingPathComponent("Crawls", isDirectory: true), trash: dir.appendingPathComponent("Trash", isDirectory: true))
        for d in [place.crawls, place.trash] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try await body(place)
    }

    /// Обход с одной страницей, которая есть только в -wal.
    static func crawl(in dir: URL) throws -> CrawlStore {
        let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: CrawlConfig())
        try store.write(StoreWrite(newURLs: [URLEntry(id: 0, url: "https://e.com/")], pages: [PageRecord(id: 0, url: "https://e.com/", state: .failed)]))
        return store
    }

    /// Основной файл не переместился: ошибка поднята, -wal и -shm остались при нём, и обход читается целиком.
    @Test func failedMoveKeepsWAL() async throws {
        try await Self.withPlace { place in
            let store = try Self.crawl(in: place.crawls), names = ["a.seocrawl", "a.seocrawl-shm", "a.seocrawl-wal"]
            #expect(place.left == names)
            let error = await #expect(throws: StoreError.self) {
                try await CrawlLibrary.moveToTrash(store.fileURL, closing: []) { file in
                    if file.lastPathComponent == "a.seocrawl" { throw CocoaError(.fileWriteNoPermission) }
                    try place.move(file)
                }
            }
            #expect(error?.description.hasPrefix("Не удалось переместить в корзину файл a.seocrawl: ") == true)
            #expect(place.left == names && place.moved.names.isEmpty)
            #expect(try CrawlStore.open(at: store.fileURL, readOnly: true).pages().count == 1)
        }
    }

    /// Прошлый запуск оборвался и оставил записи в -wal: они переносятся в сам файл, и из корзины хватит вернуть его один.
    @Test func wholeCrawlIsMoved() async throws {
        try await Self.withPlace { place in
            // Копия вместе с -wal, снятая при открытом соединении, – то же, что остаётся после сбоя.
            let store = try Self.crawl(in: place.trash), file = place.crawls.appendingPathComponent("b.seocrawl")
            for suffix in ["", "-wal"] {
                try FileManager.default.copyItem(atPath: store.fileURL.path + suffix, toPath: file.path + suffix)
            }
            try await CrawlLibrary.moveToTrash(file, closing: [], move: place.move)
            #expect(place.left.isEmpty && place.moved.names.first == "b.seocrawl")
            let alone = place.crawls.appendingPathComponent("alone.seocrawl")
            try FileManager.default.copyItem(at: place.trash.appendingPathComponent("b.seocrawl"), to: alone)
            #expect(try CrawlStore.open(at: alone, readOnly: true).pages().count == 1)
        }
    }

    /// Файл держит кто-то ещё: сначала сам файл, потом -wal и -shm. Не переместился -wal – ошибка тоже видна.
    @Test func filesAreMovedInOrder() async throws {
        try await Self.withPlace { place in
            let store = try Self.crawl(in: place.crawls)
            let error = await #expect(throws: StoreError.self) {
                try await CrawlLibrary.moveToTrash(store.fileURL, closing: []) { file in
                    if file.lastPathComponent.hasSuffix("-shm") { throw CocoaError(.fileWriteNoPermission) }
                    try place.move(file)
                }
            }
            #expect(error?.description.contains("a.seocrawl-shm") == true)
            #expect(place.moved.names == ["a.seocrawl", "a.seocrawl-wal"] && place.left == ["a.seocrawl-shm"])
        }
    }

    /// Файл без прав на запись, не обход и файл 0.9.0: перенести -wal нельзя или незачем, но удалить их можно.
    @Test func anyFileCanBeDeleted() async throws {
        try await Self.withPlace { place in
            func file(_ name: String) -> URL { place.crawls.appendingPathComponent(name) }
            try V1File.write(CrawlConfig(), to: file("old.seocrawl"))
            for name in ["junk.seocrawl", "junk.seocrawl-wal", "locked.seocrawl", "locked.seocrawl-wal"] { try Data("не база".utf8).write(to: file(name)) }
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file("locked.seocrawl").path)
            for name in ["old", "junk", "locked"] { try await CrawlLibrary.moveToTrash(file("\(name).seocrawl"), closing: [], move: place.move) }
            #expect(place.left.isEmpty)
            // Файла уже нет: ошибка, и сама она пустой файл не создаёт.
            try Data("хвост".utf8).write(to: file("old.seocrawl-wal"))
            await #expect(throws: StoreError.self) { try await CrawlLibrary.moveToTrash(file("old.seocrawl"), closing: [], move: place.move) }
            #expect(place.left == ["old.seocrawl-wal"])
        }
    }
}

/// Удаление и остановка идущего обхода – рядом с остальными обходами на заглушке сети: у неё общее состояние, и её тесты идут по одному.
extension CrawlSessionTests {
    /// Обход, которому сервер держит ответ `/p5`, пока не дан сигнал.
    @MainActor static func heldCrawl(in dir: URL) async throws -> (session: CrawlSession, answer: DispatchSemaphore) {
        site()
        let gate = (path: "/p5", reached: DispatchSemaphore(value: 0), open: DispatchSemaphore(value: 0))
        StubProtocol.gate = gate
        defer { StubProtocol.gate = nil }
        let session = CrawlSession(config: config(), protocolClasses: [StubProtocol.self])
        try await session.start(in: dir)
        let reached = await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: gate.reached.wait(timeout: .now() + 30) == .success) }
        }
        #expect(reached)
        return (session, gate.open)
    }

    /// Удаляет обход до ответа сервера: обходчик уже встаёт, но ничего не перемещается, пока страница не дописана.
    @MainActor static func trashRunningCrawl(in place: TrashTests.Place, move: @escaping @Sendable (URL) throws -> Void) async throws -> (file: URL, result: Result<Void, any Error>) {
        let (session, answer) = try await heldCrawl(in: place.crawls), file = try #require(session.fileURL)
        let deletion = Task { try await CrawlLibrary.moveToTrash(file, closing: [session], move: move) }
        for _ in 0..<2000 where session.state != .pausing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.state == .pausing && place.moved.names.isEmpty && place.left.contains(file.lastPathComponent))
        answer.signal()
        let result = await deletion.result
        #expect(!session.isRunning)
        return (file, result)
    }

    /// Файл переезжает после того, как обходчик дописал страницу и встал.
    @Test @MainActor func runningCrawlStopsBeforeTrash() async throws {
        try await TrashTests.withPlace { place in
            let (file, result) = try await Self.trashRunningCrawl(in: place) { file in
                if place.moved.names.isEmpty { place.moved.add(try CrawlStore.open(at: file, readOnly: true).state().rawValue) }
                try place.move(file)
            }
            try result.get()
            #expect(place.moved.names.prefix(2) == ["paused", file.lastPathComponent] && place.left.isEmpty)
            let trashed = try CrawlStore.open(at: place.trash.appendingPathComponent(file.lastPathComponent), readOnly: true)
            #expect(try trashed.pages().count == 6 && trashed.queueCount() > 0)
        }
    }

    /// Не удалился – обход цел: он в списке, открывается заново и продолжается, ни одна страница не потеряна и не запрошена дважды.
    @Test @MainActor func crawlSurvivesFailedDeletion() async throws {
        StubProtocol.log = []
        defer { StubProtocol.log = nil }
        try await TrashTests.withPlace { place in
            let (file, result) = try await Self.trashRunningCrawl(in: place) { _ in throw CocoaError(.fileWriteNoPermission) }
            #expect(throws: StoreError.self) { try result.get() }
            #expect(CrawlLibrary.list(in: place.crawls).map(\.fileURL.lastPathComponent) == [file.lastPathComponent])
            let again = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
            await again.waitUntilIdle()
            #expect(again.state == .paused && again.stats.crawled == 6 && again.canResume)
            again.resume()
            await again.waitUntilIdle()
            #expect(again.state == .finished && again.stats.crawled == 33 && again.lastError == nil)
            let log = (StubProtocol.log ?? []).filter { $0 != "/robots.txt" }
            #expect(Set(log).count == log.count)
        }
    }
    /// «Остановить» после «Паузы», пока обход ещё встаёт: он завершается, а не остаётся на паузе (P-747-39).
    @Test @MainActor func stopAfterPause() async throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (session, answer) = try await Self.heldCrawl(in: dir)
        session.pause()
        for _ in 0..<2000 where session.state != .pausing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.state == .pausing)
        session.stop()
        // «Остановить» уходит обходчику отдельной задачей: сначала она, потом этот вопрос, потом ответ сервера.
        await Task {}.value
        _ = await session.crawler?.state
        answer.signal()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.messages.contains("Обход остановлен вручную"))
        #expect(session.stats.crawled == 6 && session.canResume)
        #expect(try CrawlStore.open(at: try #require(session.fileURL), readOnly: true).state() == .finished)
    }
}
