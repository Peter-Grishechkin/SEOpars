import Foundation
import Observation

/// Модель обхода для интерфейса. После каждой записи обходчика дочитывает новое из файла обхода, держит данные
/// в памяти (до P-432) и пересчитывает анализ в фоне не чаще раза в `analysisInterval`.
@MainActor
@Observable
public final class CrawlSession {
    public private(set) var fileURL: URL?
    public var config: CrawlConfig
    public private(set) var data: CrawlData
    public private(set) var analysis = CrawlAnalysis.empty
    public private(set) var rows: [PageRow] = []
    public private(set) var redirectRows: [RedirectRow] = []
    public private(set) var state: CrawlState = .idle
    public private(set) var stats = CrawlStats()
    public private(set) var messages: [String] = []
    /// Растёт при каждом обновлении анализа: по нему таблицы понимают, что пора перестроиться.
    public private(set) var revision = 0
    /// Анализ сделан на полных данных (обход не идёт).
    public private(set) var analysisIsFinal = true
    /// Почему обход не продолжился: нет значений своих заголовков (P-23).
    public private(set) var lastError: String?

    @ObservationIgnored private(set) var crawler: Crawler?
    @ObservationIgnored private var readStore: CrawlStore?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var analysisRunning = false
    @ObservationIgnored private var analysisDirty = false
    @ObservationIgnored private var lastAnalysisAt = ContinuousClock.now - .seconds(10)
    @ObservationIgnored public var analysisInterval: Duration = .milliseconds(500)
    @ObservationIgnored private let protocolClasses: [AnyClass]?
    /// Значения своих заголовков (P-23).
    public nonisolated let headerVault: any HeaderVault

    public init(config: CrawlConfig = CrawlConfig(), headerVault: any HeaderVault = KeychainVault(), protocolClasses: [AnyClass]? = nil) {
        self.config = config
        data = CrawlData(config: config)
        self.headerVault = headerVault
        self.protocolClasses = protocolClasses
    }

    /// Открывает сохранённый обход.
    public static func open(_ url: URL, headerVault: any HeaderVault = KeychainVault(), protocolClasses: [AnyClass]? = nil) throws -> CrawlSession {
        let store = try CrawlStore.open(at: url)
        let stored = try store.load()
        let s = CrawlSession(config: stored.config, headerVault: headerVault, protocolClasses: protocolClasses)
        s.fileURL = url
        s.data = CrawlData(stored: stored)
        s.state = stored.state.isActive ? .interrupted : stored.state
        var st = CrawlStats()
        for p in stored.pages { st.add(p) }
        st.queued = stored.queue.filter { s.data.pageIndex[$0.id] == nil }.count
        s.stats = st
        s.readStore = try? CrawlStore.open(at: url, readOnly: true)
        let crawler = Crawler(config: stored.config, store: store, restored: stored, headerVault: headerVault, protocolClasses: protocolClasses)
        try s.listen(to: crawler, file: url)
        s.crawler = crawler
        s.scheduleAnalysis()
        return s
    }

    public var isRunning: Bool { state.isActive }
    public var canStart: Bool { crawler == nil && !state.isActive }
    public var canResume: Bool {
        crawler != nil && !state.isActive && (state == .paused || state == .interrupted || state == .finished) && stats.queued > 0
    }

    /// Новый обход: создаёт файл в `directory` и запускает.
    public func start(in directory: URL) throws {
        guard canStart else { return }
        if let problem = Crawler.startProblem(config) { throw StoreError(description: problem) }
        // До создания файла и один раз: Связка ключей может спросить разрешение.
        let headers = try config.headerValues(from: headerVault)
        let url = CrawlLibrary.newFileURL(for: config, in: directory)
        let crawler = Crawler(config: config, store: try CrawlStore.create(at: url, config: config), headerVault: headerVault, protocolClasses: protocolClasses)
        try listen(to: crawler, file: url)
        self.crawler = crawler
        fileURL = url
        data = CrawlData(config: config)
        analysis = .empty
        rows = []
        redirectRows = []
        messages = []
        readStore = try? CrawlStore.open(at: url, readOnly: true)
        // Состояние меняем сразу, чтобы интерфейс не ждал первой пачки от обходчика.
        state = .preparing
        startTask = Task {
            await crawler.useHeaders(headers)
            await crawler.start()
        }
    }

    public func resume() {
        guard let crawler, canResume else { return }
        state = .running
        lastError = nil
        let (concurrency, delayMs) = (data.config.concurrency, data.config.delayMs)
        startTask = Task { lastError = await crawler.start(concurrency: concurrency, delayMs: delayMs) }
    }

    public func pause() {
        guard let crawler else { return }
        Task { await crawler.pause() }
    }

    public func stop() {
        guard let crawler else { return }
        Task { await crawler.stop() }
    }

    /// Перед выходом из приложения: идущий обход ставится на паузу (ждём не дольше `timeout`),
    /// всё из -wal переносится в сам файл обхода, чтобы копия одного .seocrawl была полной (P-7).
    public func prepareForQuit(timeout: Duration = .seconds(5)) async {
        if state.isActive {
            pause()
            let deadline = ContinuousClock.now + timeout
            while state.isActive, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        }
        // Пока обходчик пишет, перенос из второго соединения блокирует его запись: тогда файл не трогаем,
        // при следующем открытии обход будет «Прерван», а -wal рядом с файлом его дополнит.
        guard !state.isActive, let url = fileURL else { return }
        try? CrawlStore.open(at: url).db.checkpoint()
    }

    /// Ждёт окончания текущего прогона обходчика и последнего анализа (для тестов и CLI).
    public func waitUntilIdle() async {
        await startTask?.value
        await crawler?.waitUntilIdle()
        // Дать дочитать события и досчитать анализ.
        for _ in 0..<400 {
            if !state.isActive, !analysisRunning, !analysisDirty, analysis.pageCount == data.pages.count { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// Переходный шаг до P-432: обходчик сообщает, что записал новое, а страницы и ссылки сессия дочитывает из файла
    /// в фоне, по порядку. Состояние и счётчики применяются вместе с данными, поэтому «Завершён» не опередит страницы.
    private func listen(to crawler: Crawler, file: URL) throws {
        // Своё соединение: `readStore` в это время может читать главный поток.
        let reader = try CrawlStore.open(at: file, readOnly: true)
        var lastLink = try reader.lastLinkRow()
        var unread: [Int32] = []
        let stream = crawler.events
        eventsTask = Task { [weak self] in
            for await batch in stream {
                unread += batch.writtenPages
                guard let first = self?.data.urls.count, let withStart = self.map({ $0.data.startId == nil }) else { return }
                let (ids, after) = (unread, lastLink)
                do {
                    let changes = try await Task.detached(priority: .userInitiated) {
                        try reader.changes(urlsFrom: first, pages: ids, linksAfter: after, withStart: withStart)
                    }.value
                    unread = []
                    lastLink = changes.lastLinkRow
                    self?.apply(batch, changes)
                } catch {
                    // Место чтения не сдвинулось: со следующим сообщением обходчика сессия прочитает то же самое.
                    self?.apply(batch, StoredChanges())
                    self?.reportReadError(error)
                }
            }
        }
    }

    private func reportReadError(_ error: Error) {
        let m = "Не удалось прочитать новые страницы из файла обхода, на экране не все данные: \(error). Если так и останется, откройте обход заново."
        if messages.last != m { messages.append(m) }
    }

    private func apply(_ batch: CrawlBatch, _ changes: StoredChanges) {
        data.apply(changes)
        stats = batch.stats
        if batch.state != state {
            state = batch.state
        }
        if !batch.messages.isEmpty { messages += batch.messages }
        if !changes.pages.isEmpty || !changes.links.isEmpty || !state.isActive || changes.start?.sitemapIds.isEmpty == false {
            scheduleAnalysis()
        }
    }

    private func scheduleAnalysis() {
        if analysisRunning {
            analysisDirty = true
            return
        }
        analysisRunning = true
        analysisDirty = false
        Task { [weak self] in
            guard let self else { return }
            let since = ContinuousClock.now - self.lastAnalysisAt
            if since < self.analysisInterval, self.state.isActive {
                try? await Task.sleep(for: self.analysisInterval - since)
            }
            let snapshot = self.data
            let final = !self.state.isActive
            let (a, rows, redirects) = await Task.detached(priority: .userInitiated) {
                let a = CrawlAnalyzer.analyze(snapshot)
                return (a, PageRow.build(snapshot, a), RedirectRow.build(snapshot, a))
            }.value
            self.analysis = a
            self.rows = rows
            self.redirectRows = redirects
            self.analysisIsFinal = final
            self.revision += 1
            self.lastAnalysisAt = .now
            self.analysisRunning = false
            if self.analysisDirty || (final != !self.state.isActive) || a.pageCount != self.data.pages.count {
                self.scheduleAnalysis()
            }
        }
    }

    // MARK: - Доступ к данным

    public func page(_ id: Int32) -> PageRecord? { data.page(id) }
    public func url(_ id: Int32) -> String { data.url(id) }
    /// HTML, сохранённый в файле обхода старой версии; в новых обходах его нет (P-425).
    public func html(for id: Int32) -> String? { readStore?.html(for: id) }

    /// Загружает исходный код страницы с сайта сейчас, с настройками этого обхода. В файл ничего не пишет.
    public func loadSource(for id: Int32) async -> SourceLoad {
        guard let crawler else { return .failed("Обход не открыт") }
        return await crawler.loadSource(url(id))
    }

    /// Загрузчик обхода: отрисовка (P-30) просит страницу с теми же заголовками и cookie.
    public var fetcher: Fetcher? { get async { await crawler?.fetcher } }

    /// Подсказка, что сайт не пускает робота (P-23-4). nil – не похоже.
    public var accessNotice: String? { stats.accessNotice(userAgent: data.config.userAgent, final: !state.isActive) }

    /// Сравнивает ответ сервера с HTML страницы после JavaScript (P-30). В файл ничего не пишет.
    public func compareRendered(for id: Int32, server: String, rendered: String) async -> RenderComparison? {
        await crawler?.compareRendered(url(id), server: server, rendered: rendered)
    }

    public func linkRows(_ indices: [Int]) -> [LinkRow] {
        let display = displayURLs()
        return indices.compactMap { i in i < data.links.count ? LinkRow.make(i, data.links[i], data, display: display) : nil }
    }

    /// Все ссылки строками таблицы; строится в фоне.
    public func allLinkRows() async -> [LinkRow] {
        let snapshot = data
        let display = displayURLs()
        return await Task.detached(priority: .userInitiated) {
            snapshot.links.enumerated().map { LinkRow.make($0.offset, $0.element, snapshot, display: display) }
        }.value
    }

    @ObservationIgnored private var displayCache: [String] = []

    /// Читаемые адреса по id (кэш растёт вместе со списком URL).
    public func displayURLs() -> [String] {
        if displayCache.count < data.urls.count {
            displayCache += data.urls[displayCache.count...].map(URLNormalizer.display)
        }
        return displayCache
    }

    public func displayURL(_ id: Int32) -> String {
        let d = displayURLs()
        return Int(id) < d.count ? d[Int(id)] : ""
    }

    /// Схема, хост и порт стартового адреса в читаемом виде («https://сайт.рф»): по нему таблицы
    /// сокращают адреса своего сайта до пути (`URLNormalizer.pathDisplay`). Пусто, пока обход не начат.
    public var displayOrigin: String {
        data.startId.flatMap { CrawlScope.origin(of: data.url($0)) }.map(URLNormalizer.display) ?? ""
    }

    /// Пересохранить настройки (например, пороги) — анализ пересчитается.
    public func updateThresholds(_ t: Thresholds) {
        config.thresholds = t
        data.config.thresholds = t
        saveConfig()
        scheduleAnalysis()
    }

    /// Новая скорость начатого обхода (P-661): сразу пишется в файл, обходчик получает её в `resume()`.
    /// Пока обход идёт или продолжать нечего, не меняется.
    public func updateSpeed(concurrency: Int, delayMs: Int) {
        guard canResume, concurrency != data.config.concurrency || delayMs != data.config.delayMs else { return }
        config.concurrency = concurrency
        config.delayMs = delayMs
        data.config.concurrency = concurrency
        data.config.delayMs = delayMs
        saveConfig()
    }

    /// Всегда пишет `data.config` целиком: в нём и пороги, и скорость, поэтому одно сохранение не затирает другое.
    private func saveConfig() {
        guard let url = fileURL else { return }
        do { try CrawlStore.open(at: url).saveConfig(data.config) } catch {
            messages.append("Не удалось сохранить настройки обхода: \(error)")
        }
    }
}

/// Папка с обходами.
public enum CrawlLibrary {
    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SEOpars/Crawls", isDirectory: true)
    }

    public static func newFileURL(for config: CrawlConfig, in directory: URL) -> URL {
        let start = config.mode == .list ? (config.listURLs.first ?? "list") : config.startURL
        let normalized = URLNormalizer().normalize(Crawler.withScheme(start)) ?? start
        var host = CrawlScope.host(of: normalized).map { Punycode.decodeHost($0) } ?? "crawl"
        host = host.replacingOccurrences(of: "/", with: "-")
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let name = "\(host)-\(f.string(from: Date())).\(CrawlStore.fileExtension)"
        return directory.appendingPathComponent(name)
    }

    public static func list(in directory: URL = defaultDirectory) -> [CrawlStore.Summary] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == CrawlStore.fileExtension }
            .compactMap { CrawlStore.summary(at: $0) }
            .sorted { $0.createdAt > $1.createdAt }
    }
}
