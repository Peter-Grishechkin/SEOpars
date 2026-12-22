import Foundation
import Observation

/// Модель обхода для интерфейса. Страниц и ссылок здесь нет (P-432): они в файле обхода, окно читает их порциями через `reader`. В памяти –
/// состояние, счётчики, журнал, настройки и последние результаты анализа.
///
/// Чтение и счёт идут в фоне одной задачей по очереди (`run`): готовые результаты или страницы без них → счётчики → проверки. Одновременно они
/// отбирали бы друг у друга диск и ядра, и первая строка ждала бы дольше.
@MainActor
@Observable
public final class CrawlSession {
    public private(set) var fileURL: URL?
    public private(set) var config: CrawlConfig
    public private(set) var state: CrawlState = .idle
    public private(set) var stats = CrawlStats()
    public private(set) var messages: [String] = []
    /// Последние результаты анализа. nil – их ещё нет: обход только начат или файл ещё открывается. Пока считаются новые, на месте прежние.
    public private(set) var reader: CrawlReader?
    /// Итог анализа. nil – его ещё не было: обход только начат или показаны страницы без проверок.
    public var summary: AnalysisSummary? { reader.flatMap { $0.results.isDraft ? nil : $0.summary } }
    /// Числа для «Обзора», появляются чуть позже `reader`.
    public private(set) var overview: CrawlReader.Overview?
    /// Растёт с каждым новым `reader`: таблицы понимают, что пора перечитать строки.
    public private(set) var revision = 0
    /// Проверки посчитаны по всему обходу: он не идёт, и новых страниц нет.
    public private(set) var analysisIsFinal = true
    /// Почему обход не продолжился или проверки не посчитались: нет значений своих заголовков (P-23), файл не прочитался.
    public private(set) var lastError: String?
    /// Почему файл обхода нельзя менять: такой обход можно смотреть, но не продолжить. nil – можно.
    public private(set) var readOnlyReason: String?

    /// Держит соединение на запись, пока обход открыт: без `-wal` рядом читатели открыли бы файл как неизменяемый и новых записей не увидели бы.
    @ObservationIgnored private(set) var crawler: Crawler?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    /// «Продолжить» нажато, а обходчик ещё не начал: ждёт результатов или читает очередь из файла.
    @ObservationIgnored private var isStarting = false
    /// Счётчики ведёт обходчик, а не файл.
    @ObservationIgnored private var statsAreLive = false
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Отменяет то, чего сейчас ждёт `run`: паузу между расчётами, расчёт или чтение. Начатая запись результатов доходит до конца.
    @ObservationIgnored private var cancelJob: (() -> Void)?
    @ObservationIgnored private var needsOpening = false
    @ObservationIgnored private var needsAnalysis = false
    @ObservationIgnored private var isClosing = false
    @ObservationIgnored private var nextAnalysis = ContinuousClock.now
    /// Чаще предварительные результаты не обновляются.
    @ObservationIgnored public var analysisInterval: Duration = .milliseconds(500)
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private let protocolClasses: [AnyClass]?
    /// Значения своих заголовков (P-23).
    public nonisolated let headerVault: any HeaderVault

    public init(config: CrawlConfig = CrawlConfig(), headerVault: any HeaderVault = KeychainVault(), protocolClasses: [AnyClass]? = nil) {
        self.config = config
        self.headerVault = headerVault
        self.protocolClasses = protocolClasses
    }

    /// Открывает сохранённый обход. Возвращается, как только прочитаны настройки, страницы появляются потом (`reader`).
    public static func open(_ url: URL, headerVault: any HeaderVault = KeychainVault(), protocolClasses: [AnyClass]? = nil) async throws -> CrawlSession {
        let f = try await openFile(url, headerVault, protocolClasses)
        let s = CrawlSession(config: f.config, headerVault: headerVault, protocolClasses: protocolClasses)
        s.fileURL = url
        s.state = f.state.isActive ? .interrupted : f.state
        s.stats.queued = f.queued
        s.readOnlyReason = f.problem
        s.analysisIsFinal = false
        s.listen(to: f.crawler)
        s.needsOpening = true
        s.startWork()
        return s
    }

    private nonisolated static func openFile(_ url: URL, _ headerVault: any HeaderVault, _ protocolClasses: [AnyClass]?) async throws
        -> (config: CrawlConfig, state: CrawlState, queued: Int, crawler: Crawler, problem: String?) {
        // Прочитать до соединения на запись: без -wal рядом это соединение считает файл неизменяемым.
        let file = try CrawlStore.open(at: url, readOnly: true), config = try file.config(), state = try file.state(), queued = try file.queueCount()
        var store: CrawlStore?, problem: String?
        do { store = try CrawlStore.open(at: url) } catch { problem = "\(error)" }
        let crawler = Crawler(config: config, store: store, resuming: true, headerVault: headerVault, protocolClasses: protocolClasses)
        return (config, state, queued, crawler, problem)
    }

    public var isRunning: Bool { state.isActive }
    public var canStart: Bool { crawler == nil && !state.isActive }
    public var canResume: Bool {
        crawler != nil && readOnlyReason == nil && !state.isActive && (state == .paused || state == .interrupted || state == .finished) && stats.queued > 0
    }

    /// Новый обход: создаёт файл в `directory` и запускает.
    public func start(in directory: URL) async throws {
        guard canStart else { return }
        if let problem = Crawler.startProblem(config) { throw StoreError(description: problem) }
        // До создания файла и один раз: Связка ключей может спросить разрешение.
        let headers = try config.headerValues(from: headerVault)
        // Состояние меняем сразу: второй «Старт» не создаст второй файл, а интерфейс не ждёт первого сообщения обходчика.
        state = .preparing
        let url = CrawlLibrary.newFileURL(for: config, in: directory), store: CrawlStore
        do { store = try await Self.createFile(at: url, config) } catch {
            state = .idle
            throw error
        }
        let crawler = Crawler(config: config, store: store, headerVault: headerVault, protocolClasses: protocolClasses)
        fileURL = url
        listen(to: crawler)
        startTask = Task {
            await crawler.useHeaders(headers)
            await crawler.start()
        }
    }

    private nonisolated static func createFile(at url: URL, _ config: CrawlConfig) async throws -> CrawlStore { try CrawlStore.create(at: url, config: config) }

    public func resume() {
        guard let crawler, canResume else { return }
        let before = state
        (state, lastError, isStarting) = (.running, nil, true)
        // Прежний расчёт устареет с первой же страницей.
        if isReady { cancelJob?() }
        startTask = Task {
            // Черновик и счётчики из файла верны, только пока страниц не прибавляется.
            if !isReady { await work?.value }
            if !Task.isCancelled { lastError = await crawler.start(concurrency: config.concurrency, delayMs: config.delayMs) }
            isStarting = false
            if Task.isCancelled || lastError != nil, state.isActive {
                state = before
                analyze()
            }
        }
    }

    public func pause() { interrupt { await $0.pause() } }
    public func stop() { interrupt { await $0.stop() } }

    private func interrupt(_ body: @escaping @Sendable (Crawler) async -> Void) {
        guard let crawler, state.isActive else { return }
        if isStarting {
            startTask?.cancel()
            state = .pausing
        }
        Task { await body(crawler) }
    }

    /// Перед выходом из приложения: идущий обход ставится на паузу (ждём не дольше `timeout`), начатая запись результатов анализа доходит до конца
    /// (на 500 тысячах страниц – до 2,5 с, недосчитанный анализ бросается), и всё из -wal переносится в сам файл обхода, чтобы копия одного
    /// .seocrawl была полной (P-7).
    public func prepareForQuit(timeout: Duration = .seconds(5)) async {
        isClosing = true
        cancelJob?()
        if state.isActive {
            pause()
            let deadline = ContinuousClock.now + timeout
            while state.isActive, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        }
        await work?.value
        await saving?.value
        // Пока обходчик пишет, перенос из второго соединения блокирует его запись: тогда файл не трогаем,
        // при следующем открытии обход будет «Прерван», а -wal рядом с файлом его дополнит.
        guard !state.isActive, readOnlyReason == nil, let url = fileURL else { return }
        await Self.checkpoint(url)
    }

    private nonisolated static func checkpoint(_ url: URL) async { try? CrawlStore.open(at: url).db.checkpoint() }

    /// Ждёт окончания текущего прогона обходчика, анализа и сохранения настроек (для тестов и стенда).
    public func waitUntilIdle() async {
        await startTask?.value
        await crawler?.waitUntilIdle()
        // Последнее сообщение обходчика может быть ещё в пути.
        for _ in 0..<400 where state.isActive { try? await Task.sleep(for: .milliseconds(25)) }
        await work?.value
        await saving?.value
    }

    private func listen(to crawler: Crawler) {
        self.crawler = crawler
        let stream = crawler.events
        eventsTask = Task { [weak self] in for await batch in stream { self?.apply(batch) } }
    }

    private func apply(_ batch: CrawlBatch) {
        let grew = batch.stats.crawled != stats.crawled, stopped = state.isActive && !batch.state.isActive
        (stats, statsAreLive) = (batch.stats, true)
        if batch.state != state { state = batch.state }
        if !batch.messages.isEmpty { messages += batch.messages }
        if grew { analysisIsFinal = false }
        if stopped { cancelJob?() }
        if grew || stopped { analyze() }
    }

    // MARK: - Результаты анализа

    /// Есть результаты и счётчики, а не черновик.
    private var isReady: Bool { summary != nil && overview != nil }

    private func analyze() {
        needsAnalysis = true
        startWork()
    }

    private func startWork() {
        guard work == nil, !isClosing else { return }
        work = Task { await run() }
    }

    private func run() async {
        if needsOpening { await update { try await Self.saved($0, $1) } }
        while needsAnalysis, !isClosing {
            // Анализ занимает ядра, поэтому во время обхода между расчётами – четыре длительности прошлого (SCALE-PLAN, «Как пользоваться»).
            if state.isActive {
                let pause = nextAnalysis - .now
                if pause > .zero { try? await job { try await Task.sleep(for: pause) } }
                if isClosing { break }
            }
            needsAnalysis = false
            let live = state.isActive, start = ContinuousClock.now
            await update { try await Self.analyzed($0, $1, live: live) }
            nextAnalysis = .now + max(analysisInterval, (.now - start) * 4)
        }
        work = nil
    }

    /// Новые результаты и счётчики по ним. Не получилось – на экране остаются прежние.
    private func update(_ load: @escaping @Sendable (URL, Thresholds) async throws -> CrawlReader) async {
        guard let file = fileURL else { return }
        let live = state.isActive, thresholds = config.thresholds
        needsOpening = false
        do {
            let new = try await job { try await load(file, thresholds) }
            if new.results.isDraft { needsAnalysis = true }
            reader = new
            analysisIsFinal = !new.results.isDraft && !live && !state.isActive
            revision += 1
            if !statsAreLive { stats.crawled = new.pageCount }
            let numbers = try await job { try await Self.overview(new) }
            overview = numbers
            if !statsAreLive { stats = numbers.stats }
        } catch is CancellationError {
        } catch {
            let m = "Не удалось посчитать проверки по файлу обхода, на экране не все данные: \(error). Если так и останется, откройте обход заново."
            if messages.last != m { messages.append(m) }
            // Обход стоит, и сама ошибка не исчезнет: журнал виден только на «Обзоре», а о ней надо сказать сразу.
            if !live { lastError = m }
        }
    }

    private func job<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        if isClosing { throw CancellationError() }
        let task = Task { try await body() }
        cancelJob = { task.cancel() }
        defer { cancelJob = nil }
        return try await task.value
    }

    private nonisolated static func saved(_ file: URL, _ t: Thresholds) async throws -> CrawlReader {
        try CrawlReader(CrawlResults.saved(in: file, thresholds: t) ?? .draft(of: file, thresholds: t))
    }

    private nonisolated static func analyzed(_ file: URL, _ t: Thresholds, live: Bool) async throws -> CrawlReader {
        if live { return try CrawlReader(StoreAnalyzer.analyze(file, thresholds: t, preliminary: true, threads: 2)) }
        return try CrawlReader(CrawlResults.saved(in: file, thresholds: t) ?? StoreAnalyzer.analyze(file, thresholds: t))
    }

    private nonisolated static func overview(_ reader: CrawlReader) async throws -> CrawlReader.Overview { try reader.overview() }

    /// Результаты анализа не попали в файл обхода, и при следующем открытии посчитаются заново: причина. nil – сохранены или ещё считаются.
    public var notSaved: String? { analysisIsFinal ? reader?.results.notSaved : nil }

    // MARK: - Сеть

    /// Загружает исходный код страницы с сайта сейчас, с настройками этого обхода. В файл ничего не пишет.
    public func loadSource(_ url: String) async -> SourceLoad {
        guard let crawler else { return .failed("Обход не открыт") }
        return await crawler.loadSource(url)
    }

    /// Загрузчик обхода: отрисовка (P-30) просит страницу с теми же заголовками и cookie.
    public var fetcher: Fetcher? { get async { await crawler?.fetcher } }

    /// Подсказка, что сайт закрыт: паролем, в robots.txt, от роботов (P-23-4) или весь в noindex (P-1069). nil – не похоже.
    public var accessNotice: String? {
        stats.accessNotice(config, robotsText: overview?.robotsText, final: !state.isActive) ?? (analysisIsFinal ? overview?.noindexNotice : nil)
    }

    /// Сравнивает ответ сервера с HTML страницы после JavaScript (P-30). В файл ничего не пишет.
    public func compareRendered(_ url: String, server: String, rendered: String) async -> RenderComparison? {
        await crawler?.compareRendered(url, server: server, rendered: rendered)
    }

    /// Схема, хост и порт стартового адреса в читаемом виде («https://сайт.рф»): по нему таблицы
    /// сокращают адреса своего сайта до пути (`URLNormalizer.pathDisplay`). Пусто, пока обход не начат.
    public var displayOrigin: String { reader?.origin ?? "" }

    // MARK: - Настройки

    /// Новые пороги: проверки пересчитываются без повторного обхода.
    public func updateThresholds(_ t: Thresholds) {
        guard t != config.thresholds else { return }
        config.thresholds = t
        saveConfig()
        if isReady { cancelJob?() }
        analyze()
    }

    /// Новая скорость начатого обхода (P-661): сразу пишется в файл, обходчик получает её в `resume()`.
    /// Пока обход идёт или продолжать нечего, не меняется.
    public func updateSpeed(concurrency: Int, delayMs: Int) {
        guard canResume, concurrency != config.concurrency || delayMs != config.delayMs else { return }
        config.concurrency = concurrency
        config.delayMs = delayMs
        saveConfig()
    }

    /// Всегда пишет `config` целиком: в нём и пороги, и скорость. Записи идут по очереди, последняя – с последними настройками.
    private func saveConfig() {
        guard let url = fileURL, readOnlyReason == nil else { return }
        let (config, previous) = (config, saving)
        saving = Task {
            await previous?.value
            do { try await Self.save(config, to: url) } catch { messages.append("Не удалось сохранить настройки обхода: \(error)") }
        }
    }

    private nonisolated static func save(_ config: CrawlConfig, to url: URL) async throws { try CrawlStore.open(at: url).saveConfig(config) }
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
