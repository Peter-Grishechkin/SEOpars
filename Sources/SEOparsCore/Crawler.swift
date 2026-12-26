import Foundation

/// Простая очередь FIFO.
struct FIFO<T> {
    private var items: [T] = []
    private var head = 0
    var count: Int { items.count - head }
    var isEmpty: Bool { count == 0 }
    mutating func append(_ x: T) { items.append(x) }
    mutating func popFirst() -> T? {
        guard head < items.count else { return nil }
        let x = items[head]
        head += 1
        if head > 4096, head * 2 > items.count {
            items.removeFirst(head)
            head = 0
        }
        return x
    }
    /// Возвращает взятый элемент перед теми, кто стоял за ним.
    mutating func putBack(_ x: T, before isLater: (T) -> Bool) {
        items.insert(x, at: items[head...].firstIndex(where: isLater) ?? items.endIndex)
    }
}

/// Границы обхода.
public struct CrawlScope: Sendable, Equatable {
    public var kind: CrawlScopeKind
    /// Хосты без `www.`.
    public var hosts: Set<String>
    /// Папка стартового адреса со слэшем на конце; «/» – весь сайт.
    public var pathPrefix: String

    public init(kind: CrawlScopeKind, startURLs: [String]) {
        self.kind = kind
        hosts = Set(startURLs.compactMap { Self.host(of: $0) }.map(Self.baseHost))
        if kind == .subfolder, let first = startURLs.first {
            let path = Self.path(of: first)
            if path.hasSuffix("/") {
                pathPrefix = path
            } else if let last = path.split(separator: "/").last, last.contains(".") {
                pathPrefix = String(path[...(path.lastIndex(of: "/") ?? path.startIndex)])
            } else {
                pathPrefix = path + "/"
            }
        } else {
            pathPrefix = "/"
        }
    }

    public static func host(of url: String) -> String? {
        guard let r = url.range(of: "://") else { return nil }
        let rest = url[r.upperBound...]
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == ":" || $0 == "#" }) ?? rest.endIndex
        let h = rest[..<end]
        return h.isEmpty ? nil : String(h)
    }

    public static func origin(of url: String) -> String? {
        guard let r = url.range(of: "://") else { return nil }
        let rest = url[r.upperBound...]
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        return String(url[..<end])
    }

    static func path(of url: String) -> String {
        let pq = RobotsTxt.pathAndQuery(of: url)
        return String(pq.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "/")
    }

    static func baseHost(_ h: String) -> String { h.hasPrefix("www.") ? String(h.dropFirst(4)) : h }

    /// Внутренний ли адрес (тот же сайт). `www.` и без него — один сайт.
    public func isInternal(_ url: String) -> Bool {
        guard let h = Self.host(of: url) else { return false }
        let b = Self.baseHost(h)
        if kind == .subdomains {
            return hosts.contains { b == $0 || b.hasSuffix("." + $0) }
        }
        return hosts.contains(b)
    }

    /// Попадает ли адрес в границы обхода (с учётом подпапки).
    public func inCrawlScope(_ url: String) -> Bool {
        guard isInternal(url) else { return false }
        guard kind == .subfolder else { return true }
        // «/blog» – та же папка, что «/blog/»: с него начинают обход и на него ссылаются (P-747-53). «/blog-old» – другая.
        let path = Self.path(of: url)
        return path.hasPrefix(pathPrefix) || path + "/" == pathPrefix
    }
}

/// Исходный код страницы, загруженный по кнопке в инспекторе, или текст ошибки.
public enum SourceLoad: Sendable, Equatable {
    /// `truncatedAt` – предел в байтах, на котором ответ обрезан; nil – код полный.
    case loaded(text: String, at: Date, truncatedAt: Int?)
    case failed(String)
}

/// Обходчик сайта. Владеет очередью и пишет в файл обхода; интерфейсу после каждой записи отдаёт счётчики,
/// состояние и сообщения через `events`.
public actor Crawler {
    /// После создания меняется только скорость – потоки и пауза, и только между прогонами (`start`, P-661).
    public private(set) var config: CrawlConfig
    public nonisolated let events: AsyncStream<CrawlBatch>
    private(set) var fetcher: Fetcher
    nonisolated let token: String
    let store: CrawlStore?
    private let headerVault: any HeaderVault
    private var preparedHeaders: [String: HeaderValue]?
    private let continuation: AsyncStream<CrawlBatch>.Continuation

    private var scope: CrawlScope
    private var normalizer: URLNormalizer
    private let includes: [BoundedRegex]
    private let excludes: [BoundedRegex]
    /// Выражения фильтров, о большом переборе в которых уже сказано (P-747-22).
    private var slowFilters: Set<String> = []
    private let skipExtensions: Set<String>
    /// Область контента (P-5). `nil` – обход начат до 2026-12-21: слова и хеши в нём по всему тексту, и продолжение считает
    /// так же, иначе страницы одного обхода нельзя было бы сравнить.
    private var contentExclusion: ContentExclusion?
    /// Свои поля (P-1066), на скольких страницах они собирались и на скольких регулярка каждого не уложилась во время.
    private var fields: FieldExtractor?
    private var fieldPages = 0
    private var slowPages: [Int: Int] = [:]
    /// Поле с медленной регуляркой отключается, когда таких страниц не меньше трёх и больше 5 %: по секунде на каждую страницу обход не кончился бы, а
    /// несколько тяжёлых страниц большого сайта – не повод бросать остальные. Рабочие ориентиры.
    private static let minSlowPages = 3, maxSlowPercent = 5
    /// Обход уже начат, а что в нём сделано, из файла ещё не прочитано (`restore`).
    private var needsRestore: Bool

    private var urlIds: [String: Int32] = [:]
    private var urlList: [String] = []
    private var queueMain = FIFO<QueueItem>()
    private var queueSecondary = FIFO<QueueItem>()
    private var seen = Set<Int32>()
    private var done = Set<Int32>()
    private var inFlight = Set<Int32>()
    private var sitemapSet = Set<Int32>()
    /// nil – sitemap дочитан или ещё не читался. Пока он есть, его пишет каждая запись в файл.
    private var sitemapProgress: SitemapProgress?
    private var seq = 0
    private var startId: Int32?

    public private(set) var state: CrawlState = .idle
    private var stats = CrawlStats()
    private var lastEmittedStats = CrawlStats()
    private var lastEmittedState: CrawlState = .idle
    private var completions: [ContinuousClock.Instant] = []

    private(set) var delay: Duration
    private var nextSlot = ContinuousClock.now
    /// До этого времени сайт просил не приходить (429). Отдельно от `nextSlot`: тот на «Паузе» сдаётся назад.
    private var rateLimitedUntil = ContinuousClock.now
    private var robotsCache: [String: RobotsTxt] = [:]
    private var robotsTasks: [String: Task<RobotsTxt, Never>] = [:]
    /// robots.txt стартового сайта, который уже действовал, – на случай, если при продолжении он не загрузится (P-747-13). Пустой – тоже ответ:
    /// файла не было, и запретов нет. nil – не загружался ни разу. Других хостов – сразу в файле обхода (P-747-60).
    private var savedRobots: RobotsTxt?
    private var robotsFailures: [String: RobotsFailure] = [:] { didSet { saveRobotsFailures() } }

    private var pendingBatch = CrawlBatch()
    /// То, чего ещё нет в файле. После ошибки записи остаётся здесь до следующей попытки.
    private var pendingWrite = StoreWrite()
    private var writeFailed = false
    private var runTask: Task<Void, Never>?
    private var pauseRequested = false
    private var stopRequested = false
    /// Прервать и чтение sitemap. Обычная «Пауза» ждёт его до конца.
    private var preparationCancelled = false

    // Ответы 429 (P-4, решение Петра 2026-12-16): адрес возвращается в очередь до `maxRateLimitRetries` раз,
    // все потоки ждут `Retry-After` (без заголовка – `defaultRateLimitPause`); «массово» – больше 10 % из
    // последних 100 ответов, тогда в журнал один раз (и ещё раз после смены скорости) пишется совет снизить скорость.
    static let maxRateLimitRetries = 3
    static let defaultRateLimitPause: Duration = .seconds(5)
    /// Больше не ждём, даже если сайт просит: обход стоял бы часами.
    static let maxRateLimitPause: Duration = .seconds(60)
    private var rateLimitRetries: [Int32: Int] = [:]
    private var recentRateLimited: [Bool] = []
    private var rateLimitAdvised = false
    /// Обход встал из-за медленного выражения фильтра.
    private var pausedByFilter = false
    /// Подсказка про закрытый сайт – одна запись в журнале за прогон (P-23-4); после «Продолжить» – ещё раз, если отказов всё так же много.
    private var accessAdvised = false

    /// `resuming` – обход из файла `store` уже начат. Здесь из него берётся только robots.txt, остальное – при `start()`: адреса, очередь и множества
    /// на 500 тысячах страниц – это секунды и больше сотни мегабайт, а открытый обход чаще смотрят, чем продолжают (P-432).
    public init(config: CrawlConfig, store: CrawlStore?, resuming: Bool = false, headerVault: any HeaderVault = KeychainVault(),
                protocolClasses: [AnyClass]? = nil) {
        self.config = config
        self.store = store
        self.headerVault = headerVault
        fetcher = Fetcher(timeout: TimeInterval(config.timeoutSeconds), maxConnections: config.concurrency, access: SiteAccess(config),
                          protocolClasses: protocolClasses)
        token = config.userAgentPreset.robotsToken
        (events, continuation) = AsyncStream.makeStream(of: CrawlBatch.self, bufferingPolicy: .unbounded)
        normalizer = URLNormalizer(config)
        delay = .milliseconds(max(0, config.delayMs))
        includes = config.includePatterns.compactMap(BoundedRegex.init)
        excludes = config.excludePatterns.compactMap(BoundedRegex.init)
        skipExtensions = Set(config.skipExtensions.map { $0.lowercased() })
        contentExclusion = config.contentExclusion
        fields = FieldExtractor(config.customFields)
        needsRestore = resuming

        // Адреса списка заданы явно, подпапка первого из них отбросила бы остальные (P-747-34).
        scope = CrawlScope(kind: config.mode == .list && config.scope == .subfolder ? .host : config.scope, startURLs: Self.startURLs(config))
        let failures = resuming ? try? store?.robotsFailures() : nil
        robotsFailures = failures ?? [:]
        // Пустой текст без отметки о сбоях – обход 0.15 или старше, а там и сбой при старте выглядел так же, как «robots.txt на сайте нет».
        if resuming, let text = try? store?.robotsText(), !text.isEmpty || failures != nil {
            let robots = RobotsTxt(text: text)
            if config.userAgentPreset == .yandexbot { normalizer.cleanParams = robots.cleanParams }
            // Обход оборвался на sitemap – стартового адреса в файле ещё нет, а robots.txt уже есть (P-747-54).
            if let origin = (try? store?.startURL()).flatMap(CrawlScope.origin) ?? Self.startURLs(config).first.flatMap(CrawlScope.origin), robotsFailures[origin]?.isResolved != false { savedRobots = robots }
        }
    }

    /// Дочитывает начатый обход из файла. Вызывать до любой записи: без этого обход начался бы заново.
    private func restore() throws {
        guard needsRestore, let store else { return }
        let p = try store.progress()
        urlList = p.urls
        urlIds = Dictionary(minimumCapacity: p.urls.count)
        for (i, u) in p.urls.enumerated() where !u.isEmpty { urlIds[u] = Int32(i) }
        startId = p.startId
        done = Set(p.crawled)
        for q in p.queue where !done.contains(q.id) {
            if q.priority == 0 { queueMain.append(q) } else { queueSecondary.append(q) }
            seq = max(seq, q.seq)
        }
        seen = done.union(p.queue.map(\.id))
        sitemapSet = Set(p.sitemapIds)
        sitemapProgress = p.sitemapProgress
        stats = p.stats
        if p.hasWholeTextPages { contentExclusion = nil }
        needsRestore = false
    }

    static func withScheme(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.lowercased().hasPrefix("http://") || t.lowercased().hasPrefix("https://") { return t }
        return "https://" + t
    }

    /// Стартовые адреса, как их ввели, со схемой.
    static func startAddresses(_ config: CrawlConfig) -> [String] {
        (config.mode == .list ? config.listURLs : [config.startURL]).map(withScheme)
    }

    /// Стартовые адреса после нормализации.
    static func startURLs(_ config: CrawlConfig, normalizer: URLNormalizer? = nil) -> [String] {
        let normalizer = normalizer ?? URLNormalizer(config)
        return startAddresses(config).compactMap { normalizer.normalize($0) }
    }

    /// Почему обход нельзя начать: стартового адреса нет, в нём нет домена или настройка с ошибкой – обходчик молча пропустил бы её, а исправить
    /// можно только новым обходом (P-747-35). Одна проверка для окна и CLI; продолжение обхода её не спрашивает. Проверять до создания файла
    /// обхода, иначе от `http://` остаётся пустой .seocrawl (P-747-1). nil – начать можно.
    public static func startProblem(_ config: CrawlConfig) -> String? {
        if let bad = config.rewriteRules.first(where: \.isInvalid) {
            return "Ошибка в регулярном выражении правила переписывания: \(bad.pattern)"
        }
        // Обходчик такое выражение пропускает, и с ошибкой в «Обходить только» обошёл бы весь сайт.
        if let bad = (config.includePatterns + config.excludePatterns).first(where: BoundedRegex.isInvalid) {
            return "Ошибка в регулярном выражении фильтра URL: \(bad)"
        }
        if let bad = config.contentExclusion.invalidName { return "Область контента: нужно имя тега, .класс или #id, а не селектор: \(bad)" }
        // Пустую строку обходчик заменил бы на свою.
        if config.userAgentPreset == .custom, let problem = CustomHeader.valueProblem(config.customUserAgent, name: "User-Agent") { return problem }
        for rule in config.zoneRules where !rule.selector.allSatisfy(\.isWhitespace) {
            if let error = HTMLAnalyzer.selectorError(rule.selector) { return "Зона ссылок «\(rule.zone.title)»: \(error.prefix(1).lowercased() + error.dropFirst())" }
        }
        if let problem = config.addressProblem ?? config.loginProblem ?? CustomField.problem(in: config.customFields) { return problem }
        for (i, h) in config.customHeaders.enumerated() {
            if let problem = CustomHeader.nameProblem(h.name) { return problem }
            if config.customHeaders[..<i].contains(where: { $0.name.lowercased() == h.name.lowercased() }) { return "Заголовок \(h.name) задан дважды" }
        }
        guard startURLs(config).isEmpty else { return nil }
        return config.mode == .list ? "В списке нет ни одного корректного адреса."
            : "Некорректный адрес: «\(config.startURL)». Нужен адрес сайта, например https://example.ru/."
    }

    /// Почему нельзя отправить свои заголовки, логин и пароль: нет значения или Связка ключей не отвечает (P-23). nil – можно.
    /// Проверять до начала и до продолжения: молча обходить без заголовка нельзя, сайт ответил бы как чужому роботу.
    public static func accessProblem(_ config: CrawlConfig, vault: any HeaderVault) -> String? {
        do { _ = try config.headerValues(from: vault) } catch { return error.localizedDescription }
        return nil
    }

    /// Значения читаются перед запросами, а не при открытии файла: Связка может спросить разрешение. Сменилось значение –
    /// robots.txt загружается заново: без доступа вместо него мог прийти отказ.
    ///
    /// Каждое чтение Связки – возможный системный запрос, поэтому оно одно на запуск: проверка ошибки идёт здесь же, а новому
    /// обходу значения отдаёт сессия, которая прочитала их до создания файла.
    private func loadHeaders() throws {
        var access = fetcher.access
        access.headers = try preparedHeaders ?? config.headerValues(from: headerVault)
        preparedHeaders = nil
        guard access != fetcher.access else { return }
        fetcher = Fetcher(fetcher, maxConnections: config.concurrency, access: access)
        (robotsCache, robotsTasks) = ([:], [:])
    }

    func useHeaders(_ values: [String: HeaderValue]) { preparedHeaders = values }

    private var hasPendingWork: Bool { !queueMain.isEmpty || !queueSecondary.isEmpty }

    // MARK: - Управление

    /// Запускает обход или продолжает его после паузы. Новая скорость (P-661) применяется здесь же, пока потоков нет:
    /// очередь, счётчики повторов и пауза после 429 остаются как были. Возвращает причину, если для заголовков нет значений.
    @discardableResult
    public func start(concurrency: Int? = nil, delayMs: Int? = nil) -> String? {
        guard runTask == nil else { return nil }
        // Без файла обходчик нужен только для загрузки исходного кода: страницы складывать некуда.
        guard store != nil else {
            pendingBatch.messages.append("Обход не начат: нет файла, куда его записывать")
            flush()
            return nil
        }
        // Раньше заголовков: отказ в них сообщает окну счётчики.
        do { try restore() } catch { return "Не удалось продолжить обход: \(error.localizedDescription)" }
        do { try loadHeaders() } catch {
            pendingBatch.messages.append("Обход не запущен. \(error.localizedDescription)")
            setState(.paused)
            return error.localizedDescription
        }
        if let warning = config.passwordWarning { pendingBatch.messages.append(warning) }
        setSpeed(concurrency: concurrency ?? config.concurrency, delayMs: delayMs ?? config.delayMs)
        (pauseRequested, stopRequested, preparationCancelled, pausedByFilter) = (false, false, false, false)
        writeFailed = false
        accessAdvised = false
        // Не загрузился в прошлый раз – попробовать снова, остальные в этом сеансе уже известны.
        for (origin, failure) in robotsFailures where !failure.isResolved { (robotsCache[origin], robotsTasks[origin]) = (nil, nil) }
        runTask = Task { await self.run() }
        return nil
    }

    private func setSpeed(concurrency: Int, delayMs: Int) {
        guard concurrency != config.concurrency || delayMs != config.delayMs else { return }
        if concurrency != config.concurrency { fetcher = Fetcher(fetcher, maxConnections: concurrency, access: fetcher.access) }
        config.concurrency = concurrency
        config.delayMs = delayMs
        // Crawl-delay больше новой паузы вернёт `applyRobots`.
        delay = .milliseconds(max(0, delayMs))
        // Доля 429 считается заново: если сайт ограничивает и на новой скорости, совет появится ещё раз с новыми числами.
        recentRateLimited = []
        rateLimitAdvised = false
    }

    public func pause() {
        guard runTask != nil else { return }
        pauseRequested = true
        setState(.pausing)
    }

    public func stop() {
        guard runTask != nil else { return }
        (pauseRequested, stopRequested, preparationCancelled) = (true, true, true)
        setState(.pausing)
    }

    /// «Пауза», которая не ждёт и sitemap: приложение закрывают или обход удаляют.
    func suspend() {
        guard runTask != nil else { return }
        (pauseRequested, preparationCancelled) = (true, true)
        setState(.pausing)
    }

    /// Ждёт окончания текущего прогона (для CLI и тестов).
    public func waitUntilIdle() async {
        await runTask?.value
    }

    private func run() async {
        var isPrepared = true
        if startId == nil {
            setState(.preparing)
            isPrepared = await prepare()
        } else {
            await refreshRobotsOnResume()
        }
        if !pauseRequested { setState(.running) }

        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                await self?.flush()
            }
        }
        let workers = max(1, config.concurrency)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workers {
                group.addTask { await self.workerLoop() }
            }
        }
        ticker.cancel()
        save()
        adviseAccess(final: true)

        if stopRequested { pendingBatch.messages.append("Обход остановлен вручную") }
        // Не завершён: страницы не записаны – после «Продолжить» допишутся; подготовка прервана – повторится; на паузе есть что обходить. Пауза на последней
        // странице – уже конец.
        let end: CrawlState = writeFailed || !isPrepared || pauseRequested && !stopRequested && hasPendingWork ? .paused : .finished
        // Останется ли что обходить, раньше неизвестно: медленный адрес мог быть последним.
        if pausedByFilter, end == .paused {
            pendingBatch.messages.append("Обход поставлен на паузу из-за медленного выражения фильтра, чтобы не выйти за заданные границы. Упростите выражение и начните новый "
                + "обход или продолжите этот: такие адреса будут пропускаться.")
        }
        setState(end)
        runTask = nil
    }

    // MARK: - Подготовка

    /// false – чтение sitemap прервано. Стартовый адрес и очередь тогда не записаны, и «Продолжить» возвращается к подготовке, sitemap – с места остановки:
    /// иначе страницы из непрочитанных файлов не обошлись бы, а остальные числились бы «не в sitemap».
    private func prepare() async -> Bool {
        let normalized = Self.startURLs(config, normalizer: normalizer)
        guard let first = normalized.first else {
            pendingBatch.messages.append("Некорректный стартовый адрес")
            pauseRequested = true
            stopRequested = true
            return true
        }

        if let origin = CrawlScope.origin(of: first) {
            let robots = await robots(for: origin)
            applyRobots(robots, of: origin)
            if config.useSitemap {
                var list = robots.sitemaps
                if !config.sitemapURL.trimmingCharacters(in: .whitespaces).isEmpty {
                    list = [Self.withScheme(config.sitemapURL)]
                } else if list.isEmpty {
                    list = [origin + "/sitemap.xml"]
                }
                // Файлы читаются с той же паузой, что и страницы: о Crawl-delay сказать до этого, а не после.
                flush()
                guard await loadSitemaps(list) else { return false }
            }
        }

        let (sid, _) = intern(first)
        startId = sid
        pendingWrite.meta["startId"] = Data(String(sid).utf8)

        if config.mode == .spider {
            enqueue(sid, depth: 0, priority: 0, force: true)
            if config.crawlSitemapURLs {
                for id in sitemapSet.sorted() { enqueue(id, depth: -1, priority: 1, force: false) }
            }
        } else {
            for u in normalized {
                let (id, _) = intern(u)
                enqueue(id, depth: 0, priority: 1, force: true)
            }
        }
        flush()
        return true
    }

    private func refreshRobotsOnResume() async {
        guard let sid = startId, let origin = CrawlScope.origin(of: urlList[Int(sid)]) else { return }
        let robots = await robots(for: origin)
        // Правило страниц, закрытых в 0.15 и старше, ищется в сохранённом тексте (`CrawlContext.robotsRule`). Сайт его сменил – оно записывается по прежнему, иначе
        // пропало бы или нашлось чужое. Не нашлось и в прежнем – пусто.
        if stats.blocked > 0, let store, let text = try? store.robotsText(), text != robots.raw {
            let old = RobotsTxt(text: text)
            pendingWrite.closingRules = ((try? store.closedWithoutRule()) ?? []).filter { CrawlScope.origin(of: $0.url) == origin }
                .map { ($0.id, old.blockingRule(for: $0.url, token: token) ?? "") }
        }
        applyRobots(robots, of: origin)
    }

    private func saveRobotsFailures() { pendingWrite.meta["robotsFailures"] = try? JSONEncoder().encode(robotsFailures) }

    /// Применяет robots.txt стартового сайта: Clean-param, Crawl-delay и текст в файле обхода. И при старте, и при продолжении: сайт мог его сменить.
    /// Clean-param – не запрет, а сведения о параметрах адреса, поэтому действует в любом режиме. Паузу просят у робота, который правила соблюдает.
    private func applyRobots(_ robots: RobotsTxt, of origin: String) {
        if config.userAgentPreset == .yandexbot { normalizer.cleanParams = robots.cleanParams }
        pendingWrite.meta["robots"] = Data(robots.raw.utf8)
        saveRobotsFailures()
        savedRobots = robotsFailures[origin]?.isResolved == false ? nil : robots
        let asked = config.robotsMode == .respect ? robots.crawlDelay(token: token) ?? 0 : 0
        let new = Duration.milliseconds(max(0, config.delayMs, Int(asked * 1000)))
        if new != delay, Int(asked * 1000) > config.delayMs {
            pendingBatch.messages.append("Crawl-delay из robots.txt: \(asked) с" + (asked < RobotsTxt.maxCrawlDelay ? "" : ": дольше SEOpars не ждёт, даже если сайт просит"))
        }
        delay = new
        // Паузу могли уменьшить: ждать остаток прежней незачем.
        nextSlot = min(nextSlot, .now + delay)
    }

    /// Пределы чтения sitemap (P-427). По протоколу в индексе до 50 000 файлов по 50 000 адресов; тысячи файлов
    /// и миллиона адресов хватает с запасом на цель в 500 тысяч страниц, а бесконечный индекс не зациклит обход.
    static let maxSitemapFiles = 1_000
    static let maxSitemapURLs = 1_000_000
    /// Предел распакованного .gz: по протоколу файл sitemap – до 50 МБ без сжатия, берём с запасом.
    static let maxSitemapBytes = 200 * 1024 * 1024
    /// Предел скачанного файла: столько же, сколько по протоколу.
    static let maxSitemapDownload = 50 * 1024 * 1024

    /// false – чтение прервано, и прочитано не всё. Прерванное раньше продолжается: `initial` тогда мог и смениться – вместе с robots.txt.
    private func loadSitemaps(_ initial: [String]) async -> Bool {
        var progress = sitemapProgress ?? SitemapProgress()
        progress.read.subtract(progress.failed)
        progress.queue = initial + progress.failed + progress.queue
        progress.failed = []
        sitemapProgress = progress
        var isCancelled = false
        // Файлы и адреса – по всему обходу: часть могла прочитаться до прерванной подготовки.
        while let sm = progress.queue.first, progress.read.count < Self.maxSitemapFiles, sitemapSet.count < Self.maxSitemapURLs {
            guard !progress.read.contains(sm), let url = URL(string: sm) else {
                progress.queue.removeFirst()
                continue
            }
            guard await waitForSlot(unless: { $0.preparationCancelled }) else {
                isCancelled = true
                break
            }
            let res = await fetchFollowingRedirects(url, maxHops: 5, maxBytes: Self.maxSitemapDownload)
            // Только теперь и до следующего ожидания: файл обхода запишется либо без этого файла sitemap, либо вместе со всеми его адресами.
            progress.queue.removeFirst()
            progress.read.insert(sm)
            defer { sitemapProgress = progress }
            guard res.statusCode == 200, !res.body.isEmpty else {
                progress.failed.append(sm)
                pendingBatch.messages.append("sitemap \(URLNormalizer.display(sm)): \(res.error ?? "код \(res.statusCode)")")
                continue
            }
            var body = res.body
            if Gzip.isGzip(body) {
                guard let plain = Gzip.decompress(body, limit: Self.maxSitemapBytes) else {
                    progress.failed.append(sm)
                    pendingBatch.messages.append("sitemap \(URLNormalizer.display(sm)): не удалось распаковать .gz (повреждён, обрезан или больше \(Self.maxSitemapBytes / 1_048_576) МБ)")
                    continue
                }
                body = plain
            }
            let parsed = SitemapParser.parse(body)
            if let problem = Self.sitemapProblem(sm, parsed, truncated: res.truncated) { pendingBatch.messages.append(problem) }
            if !parsed.isSitemap { progress.failed.append(sm) }
            progress.queue += parsed.sitemaps
            var inThisFile = Set<Int32>()
            for u in parsed.urls {
                guard let n = normalizer.normalize(u) else { continue }
                let (id, _) = intern(n)
                // Пара «URL — файл» до проверки на новизну URL: иначе второй файл с тем же URL не запомнится (№ 104).
                if inThisFile.insert(id).inserted {
                    pendingWrite.sitemapFiles.append(SitemapEntry(id: id, file: sm))
                }
                if sitemapSet.insert(id).inserted {
                    pendingWrite.sitemapIds.append(id)
                }
            }
        }
        pendingBatch.messages.append("sitemap: \(sitemapSet.count) URL из \(progress.read.count) файл(ов)")
        let unread = Set(progress.queue).subtracting(progress.read).count
        if unread > 0 {
            pendingBatch.messages.append("sitemap прочитан не весь: " + (isCancelled ? "обход остановлен, не прочитано файлов: \(unread). «Продолжить» прочитает остальное"
                : "предел – \(Self.maxSitemapFiles) файлов или \(Self.maxSitemapURLs) URL"))
        }
        if !isCancelled {
            sitemapProgress = nil
            pendingWrite.meta[SitemapProgress.key] = Data()
        }
        return !isCancelled
    }

    /// Файл прочитан не до конца (P-747-33): где и почему. nil – разобран целиком. У обрезанного по размеру ошибка XML – следствие, о ней не говорим.
    static func sitemapProblem(_ file: String, _ parsed: SitemapParser.Result, truncated: Bool) -> String? {
        // На угаданном /sitemap.xml сайт часто отвечает своей страницей с кодом 200.
        if !parsed.isSitemap { return "sitemap \(URLNormalizer.display(file)): это не XML-файл sitemap, адреса из него не прочитаны" }
        guard let line = parsed.errorLine else { return nil }
        return "sitemap \(URLNormalizer.display(file)) прочитан не до конца: "
            + (truncated ? "файл больше \(maxSitemapDownload / 1_048_576) МБ, прочитан до строки \(line)" : "ошибка XML в строке \(line)")
            + ". Прочитано адресов: \(parsed.urls.count + parsed.sitemaps.count), остальные SEOpars не видит: "
            + "проверка «\(IssueID.notInSitemap.title(Thresholds()))» может сработать на них зря."
    }

    private func fetchFollowingRedirects(_ url: URL, maxHops: Int, maxBytes: Int) async -> FetchResult {
        var current = url
        var res = FetchResult()
        for _ in 0...maxHops {
            res = await fetcher.fetch(current, userAgent: config.userAgent, maxBytes: maxBytes) { _ in true }
            guard (300..<400).contains(res.statusCode), let loc = res.location,
                  let next = URL(string: loc, relativeTo: current)?.absoluteURL else { return res }
            current = next
        }
        return res
    }

    // MARK: - robots.txt

    func robots(for origin: String) async -> RobotsTxt {
        if let r = robotsCache[origin] { return r }
        if let t = robotsTasks[origin] { return await t.value }
        let task = Task { await loadRobots(origin) }
        robotsTasks[origin] = task
        let r = await task.value
        robotsCache[origin] = r
        return r
    }

    /// 404 и другие 4xx значат, что правил нет. 429, 5xx и обрыв – что правила неизвестны: действуют те, что уже были у обхода, а если их не было, обход
    /// идёт дальше без них, и об этом сказано в журнале и в файле обхода (решение Петра 2026-12-22).
    private func loadRobots(_ origin: String) async -> RobotsTxt {
        guard let url = URL(string: origin + "/robots.txt") else { return RobotsTxt() }
        // RFC 9309, 2.3.1.2 и 2.5: не меньше пяти редиректов и 500 КБ.
        let res = await fetchFollowingRedirects(url, maxHops: 5, maxBytes: 512 * 1024)
        let start = startId.map { urlList[Int($0)] } ?? Self.startURLs(config, normalizer: normalizer).first
        let isStart = start.flatMap(CrawlScope.origin) == origin
        let name = "robots.txt" + (isStart ? "" : " на \(URLNormalizer.display(origin))")
        /// В режиме «Игнорировать» из всего файла важен только Clean-param.
        func report(_ what: String, respect: String, warn: String, cleanParam: String) {
            let result: String? = switch config.robotsMode {
            case .respect: respect
            case .warn: warn
            case .ignore: config.userAgentPreset == .yandexbot ? cleanParam : nil
            }
            if let result { pendingBatch.messages.append("\(name) \(what): \(result)") }
        }
        guard let reason = res.error ?? (res.statusCode == 429 || res.statusCode >= 500 ? "код \(res.statusCode)" : nil) else {
            let robots = res.statusCode == 200 ? RobotsTxt(text: HTMLTextDecoder.decode(res.body, contentType: res.contentType, truncated: res.truncated).text) : RobotsTxt()
            if robotsFailures[origin]?.isResolved == false {
                // Правил не оказалось или обойти ещё ничего не успели: сбой ни на что не повлиял.
                if robots.raw.isEmpty || stats.crawled == 0 { robotsFailures[origin] = nil } else {
                    robotsFailures[origin]?.isResolved = true
                    // Сколько из обойдённых страниц – другого хоста, здесь неизвестно.
                    let count = isStart ? " (\(stats.crawled))" : ""
                    report("загрузился", respect: "дальше действуют его правила, уже обойдённые страницы\(count) по ним не проверены",
                           warn: "закрытые в нём страницы дальше помечаются, уже обойдённые\(count) остались без пометок",
                           cleanParam: "дальше действует его Clean-param, у уже найденных адресов параметры остались")
                }
            }
            // Стартового сайта – запишет `applyRobots`.
            if !isStart { pendingWrite.meta[CrawlStore.robotsKey(origin)] = Data(robots.raw.utf8) }
            return robots
        }
        if let saved = isStart ? savedRobots : (try? store?.robotsText(of: origin)).map(RobotsTxt.init(text:)) {
            if config.robotsMode != .ignore {
                pendingBatch.messages.append("\(name) сейчас не загружается (\(reason)): "
                    + (saved.raw.isEmpty ? "раньше запретов в нём не было, обход идёт дальше" : "действуют правила, сохранённые в файле обхода"))
            }
            return saved
        }
        robotsFailures[origin] = RobotsFailure(reason: reason)
        report("не загрузился (\(reason))", respect: "обход идёт без его правил", warn: "обход идёт без его правил, пометок у закрытых в нём страниц не будет",
               cleanParam: "его Clean-param не действует, и адреса, которые отличаются только параметрами, не склеиваются")
        return RobotsTxt()
    }

    // MARK: - Очередь

    private func intern(_ url: String) -> (Int32, Bool) {
        if let id = urlIds[url] { return (id, false) }
        let id = Int32(urlList.count)
        urlList.append(url)
        urlIds[url] = id
        pendingWrite.newURLs.append(URLEntry(id: id, url: url))
        return (id, true)
    }

    private func enqueue(_ id: Int32, depth: Int, priority: Int, force: Bool) {
        guard !seen.contains(id) else { return }
        let url = urlList[Int(id)]
        guard scope.inCrawlScope(url) else { return }
        if !force {
            if config.maxDepth > 0, depth > config.maxDepth { return }
            if hasSkippedExtension(url) { return }
            do { if try isFilteredOut(url) { return } } catch {
                seen.insert(id)  // второй раз этот адрес не проверяется
                pauseOnSlowFilter(error.pattern, url)
                return
            }
        }
        seen.insert(id)
        seq += 1
        let item = QueueItem(id: id, depth: depth, priority: priority, seq: seq)
        if priority == 0 { queueMain.append(item) } else { queueSecondary.append(item) }
        pendingWrite.queueAdd.append(item)
    }

    private func isFilteredOut(_ url: String) throws(BoundedRegex.TooSlow) -> Bool {
        func matches(_ filters: [BoundedRegex]) throws(BoundedRegex.TooSlow) -> Bool {
            for f in filters where try f.matches(url) { return true }
            return false
        }
        if !includes.isEmpty, try !matches(includes) { return true }
        return try matches(excludes)
    }

    /// Подходит ли адрес под фильтр, узнать не удалось (P-747-22). Адрес не обходится, и обход встаёт на паузу: отключить выражение
    /// значило бы молча выйти за границы – обойти исключённое или весь сайт вместо раздела. После «Продолжить» такие адреса пропускаются.
    private func pauseOnSlowFilter(_ pattern: String, _ url: String) {
        guard slowFilters.insert(pattern).inserted else { return }
        pendingBatch.messages.append("Выражение фильтра «\(pattern)» перебирает слишком много вариантов на адресе \(URLNormalizer.display(url)). "
            + "Адрес не обойдён.")
        (pauseRequested, pausedByFilter) = (true, true)
        if state == .running { state = .pausing }
    }

    private func hasSkippedExtension(_ url: String) -> Bool {
        let path = CrawlScope.path(of: url)
        guard let last = path.split(separator: "/").last, let dot = last.lastIndex(of: ".") else { return false }
        return skipExtensions.contains(last[last.index(after: dot)...].lowercased())
    }

    struct Job: Sendable {
        var item: QueueItem
        var url: String
        var normalizer: URLNormalizer
    }

    enum Next: Sendable {
        case job(Job), wait, done
    }

    private func nextJob() -> Next {
        if pauseRequested { return .done }
        while let item = queueMain.popFirst() ?? queueSecondary.popFirst() {
            if done.contains(item.id) || inFlight.contains(item.id) { continue }
            inFlight.insert(item.id)
            return .job(Job(item: item, url: urlList[Int(item.id)], normalizer: normalizer))
        }
        return inFlight.isEmpty ? .done : .wait
    }

    /// Ждёт своей очереди на запрос: пауза между запросами общая для всех потоков. Спит кусками, чтобы «Пауза» и «Стоп» не ждали Crawl-delay
    /// (P-747-39). false – ожидание прервано, запрос не делать; занятое время сдано, иначе после «Продолжить» обход ждал бы и за тех, кто не дошёл.
    private func waitForSlot(unless interrupted: @Sendable (isolated Crawler) -> Bool) async -> Bool {
        var slot = max(.now, nextSlot, rateLimitedUntil)
        nextSlot = slot + delay
        while !interrupted(self) {
            // 429 пришёл, пока поток спал: он встаёт в очередь заново, за этой паузой.
            if slot < rateLimitedUntil {
                slot = max(nextSlot, rateLimitedUntil)
                nextSlot = slot + delay
            }
            let wait = slot - .now
            // В отменённой задаче сон кончается сразу: запрос в ней сам ответит «Отменено».
            if wait <= .zero || Task.isCancelled { return true }
            try? await Task.sleep(for: min(wait, .milliseconds(500)))
        }
        nextSlot = min(nextSlot, slot)
        return false
    }

    /// Возвращает адрес, до запроса которого не дошло, на его место в очереди. В файле обхода он из неё и не уходил.
    private func putBack(_ job: Job) {
        let item = job.item
        inFlight.remove(item.id)
        // Повторы после 429 стоят во второй очереди с любым приоритетом.
        if item.priority == 0, rateLimitRetries[item.id] == nil {
            queueMain.putBack(item) { $0.seq > item.seq }
        } else {
            queueSecondary.putBack(item) { $0.seq > item.seq }
        }
    }

    // MARK: - Работа потока

    private nonisolated func workerLoop() async {
        while true {
            switch await nextJob() {
            case .done: return
            case .wait: try? await Task.sleep(for: .milliseconds(80))
            case .job(let job): await process(job)
            }
        }
    }

    private nonisolated func process(_ job: Job) async {
        let config = await self.config
        guard let url = URL(string: job.url) else {
            var rec = PageRecord(id: job.item.id, url: job.url, state: .failed)
            rec.error = "Некорректный URL"
            await complete(job, rec, [])
            return
        }
        var robotsRule: String?
        if config.robotsMode != .ignore, let origin = CrawlScope.origin(of: job.url) {
            robotsRule = await robots(for: origin).blockingRule(for: job.url, token: token)
            if config.robotsMode == .respect, robotsRule != nil {
                var rec = PageRecord(id: job.item.id, url: job.url, state: .blockedByRobots)
                rec.robotsRule = robotsRule
                await complete(job, rec, [])
                return
            }
        }
        guard await waitForSlot(unless: { $0.pauseRequested }), let res = await fetchPage(url, unless: { $0.pauseRequested }) else {
            await putBack(job)
            return
        }
        if await retryRateLimited(job, res) { return }
        var (record, links) = Self.buildRecord(job: job, url: url, res: res, zoneRules: config.zoneRules, exclusion: await contentExclusion, fields: await fields)
        record.robotsRule = robotsRule
        await complete(job, record, links)
    }

    /// Один запрос страницы – общий для обхода и для загрузки исходного кода в инспекторе. nil – ожидание второго запроса прервано.
    private nonisolated func fetchPage(_ url: URL, unless interrupted: @Sendable (isolated Crawler) -> Bool) async -> FetchResult? {
        let (fetcher, config) = await (self.fetcher, self.config)
        func fetch() async -> FetchResult {
            await fetcher.fetch(url, userAgent: config.userAgent, maxBytes: config.maxBodyBytes, wantBody: Self.wantsBody)
        }
        var res = await fetch()
        // Сайт поставил cookie и ведёт на этот же адрес проверить её: с cookie он отвечает уже самой страницей. Повторов два,
        // дальше ответ пишется как есть.
        for _ in 0..<2 where config.acceptCookies && res.isCookieCheck(url) {
            guard await waitForSlot(unless: interrupted) else { return nil }
            res = await fetch()
        }
        return res
    }

    /// text/plain тоже скачивается: в нём бывает HTML с неверным Content-Type (№ 103).
    static func wantsBody(_ contentType: String) -> Bool {
        let c = contentType.lowercased()
        return c.isEmpty || c.contains("html") || c.hasPrefix("text/plain")
    }

    /// Исходный код для инспектора: HTML в файле обхода не хранится (P-425), страница загружается заново тем же запросом,
    /// что и при обходе (User-Agent, предел размера, без перехода по редиректу), и никуда не сохраняется.
    nonisolated func loadSource(_ address: String) async -> SourceLoad {
        guard let url = URL(string: address) else { return .failed("Некорректный URL") }
        do { try await loadHeaders() } catch { return .failed(error.localizedDescription) }
        // Код смотрят и на паузе: её здесь не слушаем.
        guard let res = await fetchPage(url, unless: { _ in false }) else { return .failed("Отменено") }
        if let error = res.error { return .failed(error) }
        if (300..<400).contains(res.statusCode), let loc = res.location {
            let target = URL(string: loc, relativeTo: url)?.absoluteString ?? loc
            return .failed("Сейчас страница отвечает редиректом \(res.statusCode) на \(URLNormalizer.display(target))")
        }
        guard (200..<300).contains(res.statusCode) else { return .failed("Сейчас страница отвечает кодом \(res.statusCode)") }
        guard Self.wantsBody(res.contentType) else { return .failed("Это не HTML-страница: Content-Type – \(res.contentType)") }
        guard !res.body.isEmpty else { return .failed("Ответ пришёл без содержимого") }
        let text = HTMLTextDecoder.decode(res.body, contentType: res.contentType, truncated: res.truncated).text
        return .loaded(text: text, at: Date(), truncatedAt: res.truncated ? await config.maxBodyBytes : nil)
    }

    /// Сравнение ответа сервера с отрисованной страницей для инспектора (P-30): адреса ссылок – после той же
    /// нормализации и с теми же границами сайта, что при обходе. Разбор идёт не на потоке обходчика.
    nonisolated func compareRendered(_ address: String, server: String, rendered: String) async -> RenderComparison? {
        guard let url = URL(string: address) else { return nil }
        let (normalizer, scope) = await (self.normalizer, self.scope)
        func content(_ html: String) -> PageContent { PageContent(html: html, url: url, normalizer: normalizer, scope: scope) }
        return RenderComparison(server: content(server), rendered: content(rendered))
    }

    /// Учитывает ответ в доле 429 и, если это 429, придерживает все потоки и возвращает адрес в конец очереди.
    /// false – ответ обычный или повторы кончились: адрес записывается как есть.
    private func retryRateLimited(_ job: Job, _ res: FetchResult) -> Bool {
        let limited = res.error == nil && res.statusCode == 429
        recentRateLimited.append(limited)
        if recentRateLimited.count > 100 { recentRateLimited.removeFirst() }
        guard limited else { return false }

        let pause = min(Self.retryAfter(res.headers["retry-after"]) ?? Self.defaultRateLimitPause, Self.maxRateLimitPause)
        rateLimitedUntil = max(rateLimitedUntil, ContinuousClock.now + pause)
        let hits = recentRateLimited.filter { $0 }.count
        if !rateLimitAdvised, recentRateLimited.count >= 20, hits * 10 > recentRateLimited.count {
            rateLimitAdvised = true
            pendingBatch.messages.append("Сайт ограничивает частоту запросов: код 429 у \(hits) из последних \(recentRateLimited.count) ответов. "
                + "Такие адреса переобходятся до \(Self.maxRateLimitRetries) раз с паузой. Чтобы обход шёл ровнее, поставьте его на паузу, "
                + "в «Порогах и настройках» увеличьте паузу между запросами (сейчас \(config.delayMs) мс) и уменьшите число потоков "
                + "(сейчас \(config.concurrency)), затем продолжите. В CLI – resume с ключами --delay и --threads.")
        }

        let id = job.item.id
        let tries = rateLimitRetries[id, default: 0]
        guard tries < Self.maxRateLimitRetries else { return false }
        rateLimitRetries[id] = tries + 1
        // Из файла обхода адрес не убирался (это делает complete), поэтому там он остаётся в очереди и после паузы.
        inFlight.remove(id)
        seq += 1
        queueSecondary.append(QueueItem(id: id, depth: job.item.depth, priority: job.item.priority, seq: seq))
        return true
    }

    /// Заголовок Retry-After: число секунд или дата HTTP. nil – заголовка нет или он не разобран.
    static func retryAfter(_ value: String?, now: Date = Date()) -> Duration? {
        guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
        if let s = Int(v) { return .seconds(max(0, s)) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = f.date(from: v) else { return nil }
        return .milliseconds(max(0, Int(date.timeIntervalSince(now) * 1000)))
    }

    struct ResolvedLink: Sendable {
        var url: String
        var anchor: String
        var rel: RelFlags
        var kind: LinkKind
        var zone: LinkZone
        /// Якорь из адреса (P-747-9), если его есть что проверять.
        var fragment: String?
    }

    /// Превращает ответ сервера в запись страницы и список ссылок. Без состояния — тестируется отдельно.
    static func buildRecord(job: Job, url: URL, res: FetchResult, zoneRules: [ZoneRule] = [],
                            exclusion: ContentExclusion? = nil, fields: FieldExtractor? = nil) -> (PageRecord, [ResolvedLink]) {
        var rec = PageRecord(id: job.item.id, url: job.url, state: res.error == nil ? .fetched : .failed)
        rec.statusCode = res.statusCode
        rec.error = res.error
        rec.headers = res.headers
        // Значение cookie – ключ к сессии, в файле обхода ему не место (P-23): остаются имена.
        if let cookies = res.headers["set-cookie"] { rec.headers["set-cookie"] = Self.cookieNames(cookies, url) }
        rec.contentType = res.contentType
        rec.responseTimeMs = res.responseTimeMs
        rec.truncated = res.truncated
        rec.sizeBytes = res.body.isEmpty ? (Int(res.headers["content-length"] ?? "") ?? 0) : res.body.count
        rec.discoveryDepth = job.item.depth

        var links: [ResolvedLink] = []

        if (300..<400).contains(res.statusCode), let loc = res.location {
            // Без правил переписывания (P-6): сервер ведёт на этот адрес, а не на переписанный. Сайт, который сам приводит адреса
            // к слэшу, регистру или https, с правилом «наоборот» дал бы ложную петлю или запрос по адресу, которого нет.
            if let target = job.normalizer.resolve(loc, base: url) {
                rec.redirectURL = target
                links.append(ResolvedLink(url: target, anchor: "", rel: [], kind: .redirect, zone: .other))
            } else {
                rec.redirectURL = loc
            }
        }

        let ct = res.contentType.lowercased()
        let untypedHTML = ct.isEmpty && Self.sniffHTML(res.body)
        // HTML с text/plain не разбирается: браузер покажет его текстом. Без заголовка — разбирается, как и раньше.
        let plainHTML = ct.hasPrefix("text/plain") && Self.startsLikeHTML(res.body)
        let ok = (200..<300).contains(res.statusCode)
        if ok, untypedHTML || plainHTML { rec.sniffedHTML = true }
        let looksHTML = ct.contains("html") || untypedHTML
        if ok, looksHTML, !res.body.isEmpty {
            let (text, charset) = HTMLTextDecoder.decode(res.body, contentType: res.contentType, truncated: res.truncated)
            rec.charset = charset
            if ct.isEmpty { rec.contentType = "text/html" }
            let parsed = HTMLAnalyzer.parse(text, zoneRules: zoneRules, exclusion: exclusion, fields: fields)
            rec.html = parsed.info
            let base = parsed.baseHref.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL } ?? url
            if let raw = parsed.info.metaRefresh, let target = HTMLAnalyzer.parseMetaRefresh(raw)?.url {
                rec.html?.metaRefreshURL = job.normalizer.resolve(target, base: base) ?? target
            }
            for l in parsed.links {
                let n = job.normalizer.normalize(l.href, base: base, page: job.url)
                var fragment = PageAnchors.fragment(of: l.href)
                // Якорь этой же страницы проверяется сразу, в файл идут только те, которых на ней нет. «#x» – всегда эта страница,
                // даже при <base href="/">: по такой ссылке обычно работает скрипт вкладок, а не переход.
                if let f = fragment, n == job.url || (n == nil && l.href.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#")) {
                    let link = FragmentLink(target: job.item.id, fragment: f)
                    if !PageAnchors.contains(parsed.info.anchorIds, f), rec.html?.fragmentLinks.contains(link) == false { rec.html?.fragmentLinks.append(link) }
                    fragment = nil
                }
                if let n { links.append(ResolvedLink(url: n, anchor: l.anchor, rel: l.rel, kind: l.kind, zone: l.zone, fragment: fragment)) }
            }
            // Признаки отрисовки JavaScript (2026-12-02): адреса этого же сайта из скриптов, которых нет среди ссылок
            // <a>/<area>. Обе стороны – после одной нормализации, «тот же сайт» – хост без www, как у CrawlScope.
            let pageHost = CrawlScope.host(of: job.url).map(CrawlScope.baseHost)
            func sameSite(_ u: String) -> Bool { CrawlScope.host(of: u).map(CrawlScope.baseHost) == pageHost }
            let anchorTargets = Set(links.filter { ($0.kind == .anchor || $0.kind == .image) && sameSite($0.url) }.map(\.url))
            var scriptOnly: [String] = []
            var seenScript: Set<String> = []
            for raw in parsed.scriptURLs {
                guard let n = job.normalizer.normalize(raw, base: base, page: job.url), sameSite(n), !anchorTargets.contains(n),
                      seenScript.insert(n).inserted else { continue }
                scriptOnly.append(n)
            }
            rec.html?.anchorTargets = anchorTargets.count
            rec.html?.scriptOnlyLinks = scriptOnly.count
            rec.html?.scriptOnlyLinkSamples = Array(scriptOnly.prefix(5))
            // Смешанный контент бывает только на https-странице (P-747-12).
            let insecure = job.url.hasPrefix("https://") ? parsed.insecureResources : []
            rec.html?.insecureResources = insecure.count
            rec.html?.insecureResourceSamples = insecure.prefix(20).map { URL(string: $0, relativeTo: base)?.absoluteString ?? $0 }
            var canonicals = parsed.info.canonicals
            if let header = res.headers["link"], let c = Self.canonicalFromLinkHeader(header) { canonicals.append(c) }
            for c in canonicals {
                if let n = job.normalizer.normalize(c, base: base, page: job.url) {
                    links.append(ResolvedLink(url: n, anchor: "", rel: [], kind: .canonical, zone: .other))
                }
            }
            for h in parsed.info.hreflang {
                if let n = job.normalizer.normalize(h.href, base: base, page: job.url) {
                    links.append(ResolvedLink(url: n, anchor: h.lang, rel: [], kind: .hreflang, zone: .other))
                }
            }
        }
        return (rec, links)
    }

    /// «sid, lang – значения не записаны» из заголовка Set-Cookie; несколько таких заголовков URLSession склеивает в один.
    static func cookieNames(_ header: String, _ url: URL) -> String {
        let names = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url).map(\.name)
        return names.isEmpty ? "(значение не записано)" : names.joined(separator: ", ") + " (значения не записаны)"
    }

    static func sniffHTML(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(512), as: UTF8.self).lowercased()
        return head.contains("<html") || head.contains("<!doctype html") || head.contains("<head")
    }

    /// Строже, чем `sniffHTML`: документ начинается с `<!doctype html`, `<html` или `<head` (после BOM, пробелов
    /// и комментариев). Для text/plain, чтобы текст с примером HTML-кода внутри не считался страницей.
    static func startsLikeHTML(_ data: Data) -> Bool {
        var s = Substring(String(decoding: data.prefix(2048), as: UTF8.self).lowercased())
        while true {
            s = s.drop(while: { $0.isWhitespace || $0 == "\u{FEFF}" })
            guard s.hasPrefix("<!--"), let end = s.range(of: "-->") else { break }
            s = s[end.upperBound...]
        }
        if s.hasPrefix("<!doctype html") { return true }
        for tag in ["<html", "<head"] where s.hasPrefix(tag) {
            let after = s.dropFirst(tag.count).first
            if after == nil || after == ">" || after!.isWhitespace { return true }
        }
        return false
    }

    /// Адрес с rel=canonical из заголовка Link (RFC 8288): `<адрес>; параметр=значение, <адрес>; …`. Запятые и слово «canonical» бывают
    /// и в самом адресе, поэтому делится заголовок по «<», а смотрится только параметр rel – в нём может быть несколько слов.
    /// shortcut: «<» или «;» внутри title="…" собьёт разбор, переделать, если встретится на сайте.
    static func canonicalFromLinkHeader(_ header: String) -> String? {
        for link in header.split(separator: "<") {
            guard let close = link.firstIndex(of: ">") else { continue }
            let isCanonical = link[close...].dropFirst().split(separator: ";").contains { param in
                let pair = param.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"', \t")).lowercased() }
                return pair.count == 2 && pair[0] == "rel" && pair[1].split(separator: " ").contains("canonical")
            }
            if isCanonical { return String(link[..<close]) }
        }
        return nil
    }

    private func complete(_ job: Job, _ record: PageRecord, _ links: [ResolvedLink]) {
        let id = job.item.id
        inFlight.remove(id)
        done.insert(id)
        var rec = record
        var linkRecords: [LinkRecord] = []
        linkRecords.reserveCapacity(links.count)
        var fragments: Set<FragmentLink> = []
        for l in links {
            let (tid, _) = intern(l.url)
            let external = !scope.isInternal(l.url)
            linkRecords.append(LinkRecord(source: id, target: tid, anchor: l.anchor, rel: l.rel, kind: l.kind, zone: l.zone, external: external))
            if l.kind == .redirect { rec.redirectTo = tid }
            if let f = l.fragment, !external, fragments.insert(FragmentLink(target: tid, fragment: f)).inserted {
                rec.html?.fragmentLinks.append(FragmentLink(target: tid, fragment: f))
            }
            guard !external, tid != id else { continue }
            switch l.kind {
            case .redirect:
                enqueue(tid, depth: max(job.item.depth, 0), priority: 0, force: false)
            case .anchor, .image, .canonical, .hreflang:
                // Цели hreflang загружаются, чтобы проверить код ответа и обратные ссылки.
                if config.mode == .spider {
                    enqueue(tid, depth: max(job.item.depth, 0) + 1, priority: 0, force: false)
                }
            }
        }
        if fields != nil { checkSlowFields(rec) }
        completions.append(.now)
        pendingWrite.pages.append(rec)
        pendingWrite.links += linkRecords
        pendingWrite.queueRemove.append(id)
    }

    /// Регулярка поля перебирала слишком много вариантов: значение на странице не посчитано, а если таких страниц много – и дальше.
    private func checkSlowFields(_ page: PageRecord) {
        guard let values = page.html?.customFields else { return }
        fieldPages += 1
        for (i, value) in values.enumerated() where value.isStopped && fields?.disabled.contains(i) == false {
            let slow = slowPages[i, default: 0] + 1
            slowPages[i] = slow
            let text = "Регулярка поля «\(config.customFields[i].title)» перебирает слишком много вариантов на \(URLNormalizer.display(page.url)): значение не посчитано. "
            if slow == 1 { pendingBatch.messages.append(text + "Обход идёт дальше.") }
            if slow >= Self.minSlowPages, slow * 100 > fieldPages * Self.maxSlowPercent {
                fields?.disabled.insert(i)
                pendingBatch.messages.append(text + "Таких страниц уже \(slow) из \(fieldPages), поле отключено до конца обхода. Упростите выражение и начните новый.")
            }
        }
    }

    private func adviseAccess(final: Bool) {
        let robots = startId.flatMap { CrawlScope.origin(of: urlList[Int($0)]) }.flatMap { robotsCache[$0]?.raw }
        guard !accessAdvised, let notice = stats.accessNotice(config, robotsText: robots, final: final) else { return }
        accessAdvised = true
        pendingBatch.messages.append(notice)
    }

    // MARK: - Сброс изменений

    private func setState(_ s: CrawlState) {
        state = s
        flush()
    }

    /// Пишет накопленное в файл. Счётчики – по записанным страницам, поэтому всегда сходятся с файлом.
    private func save() {
        guard !pendingWrite.isEmpty || state != lastEmittedState else { return }
        pendingWrite.meta["state"] = Data(state.rawValue.utf8)
        if let sitemapProgress { pendingWrite.meta[SitemapProgress.key] = try? JSONEncoder().encode(sitemapProgress) }
        do {
            try store?.write(pendingWrite)
            pendingWrite.pages.forEach { stats.add($0) }
            pendingWrite = StoreWrite()
            writeFailed = false
            adviseAccess(final: false)
        } catch {
            // Место на диске кончилось или файл недоступен: незаписанное остаётся в памяти и пробуется снова,
            // а обход встаёт, чтобы оно не копилось и сайт не обходился впустую.
            if !writeFailed {
                pendingBatch.messages.append("Не удалось записать файл обхода: \(error.localizedDescription). Обход встаёт на паузу. Устраните причину "
                    + "и продолжите: загруженное, но не записанное допишется. Если закрыть обход раньше, эти страницы загрузятся заново.")
            }
            writeFailed = true
            pauseRequested = true
            if state == .running { state = .pausing }
        }
    }

    /// Сообщает окну о новом – только после записи: к этому моменту всё новое уже можно прочитать из файла.
    func flush() {
        if let rewriter = normalizer.rewriter { pendingBatch.messages += rewriter.takeProblems() }
        save()

        let now = ContinuousClock.now
        completions.removeAll { now - $0 > .seconds(5) }
        stats.urlsPerSecond = Double(completions.count) / 5
        // Незаписанные страницы в файле всё ещё стоят в очереди.
        stats.queued = queueMain.count + queueSecondary.count + pendingWrite.pages.count
        stats.inFlight = inFlight.count

        if !pendingBatch.messages.isEmpty || stats != lastEmittedStats || state != lastEmittedState {
            var batch = pendingBatch
            batch.stats = stats
            batch.state = state
            continuation.yield(batch)
            pendingBatch = CrawlBatch()
            lastEmittedStats = stats
            lastEmittedState = state
        }
    }
}

extension CrawlStats {
    public mutating func add(_ p: PageRecord) {
        crawled += 1
        if p.state == .fetched { refusals.add(p) }
        if p.isClosedByRobots { blocked += 1 }
        switch ResponseClass.of(state: p.state, status: p.statusCode) {
        case .noResponse: errors += 1
        case .ok: status2xx += 1
        case .redirect: status3xx += 1
        case .notChecked: rateLimited += 1
        case .clientError: status4xx += 1
        case .serverError: status5xx += 1
        case .blockedByRobots, .other: break
        }
    }
}
