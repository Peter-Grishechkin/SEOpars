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
}

/// Границы обхода.
public struct CrawlScope: Sendable, Equatable {
    public var kind: CrawlScopeKind
    /// Хосты без `www.`.
    public var hosts: Set<String>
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
        if kind == .subfolder { return Self.path(of: url).hasPrefix(pathPrefix) }
        return true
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
    private var seq = 0
    private var startId: Int32?

    public private(set) var state: CrawlState = .idle
    private var stats = CrawlStats()
    private var lastEmittedStats = CrawlStats()
    private var lastEmittedState: CrawlState = .idle
    private var completions: [ContinuousClock.Instant] = []

    private(set) var delay: Duration
    private var nextSlot = ContinuousClock.now
    private var robotsCache: [String: RobotsTxt] = [:]
    private var robotsTasks: [String: Task<RobotsTxt, Never>] = [:]
    /// robots.txt стартового сайта из файла обхода – на случай, если при продолжении он не загрузится (P-747-13).
    private var savedRobots: (origin: String, robots: RobotsTxt)?

    private var pendingBatch = CrawlBatch()
    /// То, чего ещё нет в файле. После ошибки записи остаётся здесь до следующей попытки.
    private var pendingWrite = StoreWrite()
    private var writeFailed = false
    private var runTask: Task<Void, Never>?
    private var pauseRequested = false
    private var stopRequested = false

    // Ответы 429 (P-4, решение Петра 2026-12-16): адрес возвращается в очередь до `maxRateLimitRetries` раз,
    // все потоки ждут `Retry-After` (без заголовка – `defaultRateLimitPause`); «массово» – больше 10 % из
    // последних 100 ответов, тогда в журнал один раз (и ещё раз после смены скорости) пишется совет снизить скорость.
    static let maxRateLimitRetries = 3
    static let defaultRateLimitPause: Duration = .seconds(5)
    /// Больше не ждём, даже если сайт просит: иначе «Пауза» и «Стоп» ждали бы вместе с потоком.
    static let maxRateLimitPause: Duration = .seconds(60)
    private var rateLimitRetries: [Int32: Int] = [:]
    private var recentRateLimited: [Bool] = []
    private var rateLimitAdvised = false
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

        scope = CrawlScope(kind: config.scope, startURLs: Self.startURLs(config))
        if resuming, let text = try? store?.robotsText(), !text.isEmpty {
            let robots = RobotsTxt(text: text)
            if config.userAgentPreset == .yandexbot { normalizer.cleanParams = robots.cleanParams }
            if let origin = (try? store?.startURL()).flatMap(CrawlScope.origin) { savedRobots = (origin, robots) }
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

    /// Почему обход нельзя начать: стартового адреса нет, в нём нет домена или в правилах ошибка. Проверять до создания файла
    /// обхода, иначе от `http://` остаётся пустой .seocrawl (P-747-1). nil – начать можно.
    public static func startProblem(_ config: CrawlConfig) -> String? {
        if let bad = config.rewriteRules.first(where: \.isInvalid) {
            return "Ошибка в регулярном выражении правила переписывания: \(bad.pattern)"
        }
        // Обходчик такое выражение пропускает, и с ошибкой в «Обходить только» обошёл бы весь сайт.
        if let bad = (config.includePatterns + config.excludePatterns).first(where: BoundedRegex.isInvalid) {
            return "Ошибка в регулярном выражении фильтра URL: \(bad)"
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
        do { _ = try config.headerValues(from: vault) } catch { return "\(error)" }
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

    public var hasPendingWork: Bool { !queueMain.isEmpty || !queueSecondary.isEmpty }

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
        do { try restore() } catch { return "Не удалось продолжить обход: \(error)" }
        do { try loadHeaders() } catch {
            pendingBatch.messages.append("Обход не запущен. \(error)")
            setState(.paused)
            return "\(error)"
        }
        if let warning = config.passwordWarning { pendingBatch.messages.append(warning) }
        setSpeed(concurrency: concurrency ?? config.concurrency, delayMs: delayMs ?? config.delayMs)
        pauseRequested = false
        stopRequested = false
        writeFailed = false
        accessAdvised = false
        runTask = Task { await self.run() }
        return nil
    }

    private func setSpeed(concurrency: Int, delayMs: Int) {
        guard concurrency != config.concurrency || delayMs != config.delayMs else { return }
        if concurrency != config.concurrency { fetcher = Fetcher(fetcher, maxConnections: concurrency, access: fetcher.access) }
        config.concurrency = concurrency
        config.delayMs = delayMs
        // Crawl-delay больше новой паузы вернёт `refreshRobotsOnResume`.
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
        pauseRequested = true
        stopRequested = true
        setState(.pausing)
    }

    /// Ждёт окончания текущего прогона (для CLI и тестов).
    public func waitUntilIdle() async {
        await runTask?.value
    }

    private func run() async {
        if startId == nil {
            setState(.preparing)
            await prepare()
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

        // С незаписанными страницами обход не завершён: после «Продолжить» они допишутся.
        if writeFailed || (pauseRequested && !stopRequested) {
            setState(.paused)
        } else {
            if stopRequested { pendingBatch.messages.append("Обход остановлен вручную") }
            setState(.finished)
        }
        runTask = nil
    }

    // MARK: - Подготовка

    private func prepare() async {
        let normalized = Self.startURLs(config, normalizer: normalizer)
        guard let first = normalized.first else {
            pendingBatch.messages.append("Некорректный стартовый адрес")
            pauseRequested = true
            stopRequested = true
            return
        }

        if let origin = CrawlScope.origin(of: first) {
            let robots = await robots(for: origin)
            pendingWrite.meta["robots"] = Data(robots.raw.utf8)
            if config.userAgentPreset == .yandexbot { normalizer.cleanParams = robots.cleanParams }
            if config.respectRobots, let cd = robots.crawlDelay(token: token), cd > 0 {
                let ms = Int(cd * 1000)
                if ms > config.delayMs {
                    delay = .milliseconds(ms)
                    pendingBatch.messages.append("Crawl-delay из robots.txt: \(cd) с")
                }
            }
            if config.useSitemap {
                var list = robots.sitemaps
                if !config.sitemapURL.trimmingCharacters(in: .whitespaces).isEmpty {
                    list = [Self.withScheme(config.sitemapURL)]
                } else if list.isEmpty {
                    list = [origin + "/sitemap.xml"]
                }
                await loadSitemaps(list)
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
    }

    private func refreshRobotsOnResume() async {
        guard let sid = startId, let origin = CrawlScope.origin(of: urlList[Int(sid)]) else { return }
        let robots = await robots(for: origin)
        if config.userAgentPreset == .yandexbot { normalizer.cleanParams = robots.cleanParams }
        if config.respectRobots, let cd = robots.crawlDelay(token: token), Int(cd * 1000) > config.delayMs {
            delay = .milliseconds(Int(cd * 1000))
        }
    }

    /// Пределы чтения sitemap (P-427). По протоколу в индексе до 50 000 файлов по 50 000 адресов; тысячи файлов
    /// и миллиона адресов хватает с запасом на цель в 500 тысяч страниц, а бесконечный индекс не зациклит обход.
    static let maxSitemapFiles = 1_000
    static let maxSitemapURLs = 1_000_000
    /// Предел распакованного .gz: по протоколу файл sitemap – до 50 МБ без сжатия, берём с запасом.
    static let maxSitemapBytes = 200 * 1024 * 1024

    private func loadSitemaps(_ initial: [String]) async {
        var queue = initial
        var visited = Set<String>()
        var files = 0
        var found = 0
        while !queue.isEmpty, files < Self.maxSitemapFiles, found < Self.maxSitemapURLs {
            let sm = queue.removeFirst()
            guard !visited.contains(sm), let url = URL(string: sm) else { continue }
            visited.insert(sm)
            files += 1
            let res = await fetchFollowingRedirects(url, maxHops: 5)
            guard res.statusCode == 200, !res.body.isEmpty else {
                pendingBatch.messages.append("sitemap \(URLNormalizer.display(sm)): \(res.error ?? "код \(res.statusCode)")")
                continue
            }
            var body = res.body
            if Gzip.isGzip(body) {
                guard let plain = Gzip.decompress(body, limit: Self.maxSitemapBytes) else {
                    pendingBatch.messages.append("sitemap \(URLNormalizer.display(sm)): не удалось распаковать .gz (повреждён, обрезан или больше \(Self.maxSitemapBytes / 1_048_576) МБ)")
                    continue
                }
                body = plain
            }
            let parsed = SitemapParser.parse(body)
            queue += parsed.sitemaps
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
                    found += 1
                }
            }
        }
        pendingBatch.messages.append("sitemap: \(found) URL из \(files) файл(ов)")
        if queue.contains(where: { !visited.contains($0) }) {
            pendingBatch.messages.append("sitemap прочитан не весь: предел – \(Self.maxSitemapFiles) файлов или \(Self.maxSitemapURLs) URL")
        }
    }

    private func fetchFollowingRedirects(_ url: URL, maxHops: Int) async -> FetchResult {
        var current = url
        var res = FetchResult()
        for _ in 0...maxHops {
            res = await fetcher.fetch(current, userAgent: config.userAgent, maxBytes: 50 * 1024 * 1024) { _ in true }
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
        let fetcher = self.fetcher
        let ua = config.userAgent
        let saved = savedRobots?.origin == origin ? savedRobots?.robots : nil
        let task = Task<RobotsTxt, Never> {
            guard let url = URL(string: origin + "/robots.txt") else { return RobotsTxt() }
            var current = url
            for _ in 0..<5 {
                let res = await fetcher.fetch(current, userAgent: ua, maxBytes: 512 * 1024) { _ in true }
                if (300..<400).contains(res.statusCode), let loc = res.location, let next = URL(string: loc, relativeTo: current)?.absoluteURL {
                    current = next
                    continue
                }
                if res.statusCode == 200 {
                    return RobotsTxt(text: HTMLTextDecoder.decode(res.body, contentType: res.contentType, truncated: res.truncated).text)
                }
                // 429, 5xx и обрыв не значат, что правил нет: действуют сохранённые. 404 и другие 4xx – значат.
                if let saved, res.error != nil || res.statusCode == 429 || res.statusCode >= 500 {
                    pendingBatch.messages.append("robots.txt сейчас не загружается (\(res.error ?? "код \(res.statusCode)")): действуют правила, сохранённые в файле обхода")
                    return saved
                }
                return RobotsTxt()
            }
            return RobotsTxt()
        }
        robotsTasks[origin] = task
        let r = await task.value
        robotsCache[origin] = r
        return r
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
            + "Адрес не обойдён, обход поставлен на паузу, чтобы не выйти за заданные границы. Упростите выражение и начните новый обход "
            + "или продолжите этот: такие адреса будут пропускаться.")
        pauseRequested = true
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

    /// Общая пауза между запросами для всех потоков.
    private func reserveSlot() -> Duration {
        let now = ContinuousClock.now
        let slot = max(now, nextSlot)
        nextSlot = slot + delay
        return slot - now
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
        if config.respectRobots, let origin = CrawlScope.origin(of: job.url) {
            let robots = await robots(for: origin)
            if !robots.isAllowed(RobotsTxt.pathAndQuery(of: job.url), token: token) {
                await complete(job, PageRecord(id: job.item.id, url: job.url, state: .blockedByRobots), [])
                return
            }
        }
        let wait = await reserveSlot()
        if wait > .zero { try? await Task.sleep(for: wait) }

        let res = await fetchPage(url)
        if await retryRateLimited(job, res) { return }
        let (record, links) = Self.buildRecord(job: job, url: url, res: res, zoneRules: config.zoneRules, exclusion: await contentExclusion, fields: await fields)
        await complete(job, record, links)
    }

    /// Один запрос страницы – общий для обхода и для загрузки исходного кода в инспекторе.
    private nonisolated func fetchPage(_ url: URL) async -> FetchResult {
        let (fetcher, config) = await (self.fetcher, self.config)
        func fetch() async -> FetchResult {
            await fetcher.fetch(url, userAgent: config.userAgent, maxBytes: config.maxBodyBytes, wantBody: Self.wantsBody)
        }
        var res = await fetch()
        // Сайт поставил cookie и ведёт на этот же адрес проверить её: с cookie он отвечает уже самой страницей. Повторов два,
        // дальше ответ пишется как есть.
        for _ in 0..<2 where config.acceptCookies && res.isCookieCheck(url) {
            let wait = await reserveSlot()
            if wait > .zero { try? await Task.sleep(for: wait) }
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
        do { try await loadHeaders() } catch { return .failed("\(error)") }
        let res = await fetchPage(url)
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
        nextSlot = max(nextSlot, ContinuousClock.now + pause)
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

    static func canonicalFromLinkHeader(_ header: String) -> String? {
        for part in header.split(separator: ",") {
            let s = String(part)
            guard s.lowercased().contains("canonical"),
                  let open = s.firstIndex(of: "<"), let close = s.firstIndex(of: ">"), open < close else { continue }
            return String(s[s.index(after: open)..<close])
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
                pendingBatch.messages.append("Не удалось записать файл обхода: \(error). Обход встаёт на паузу. Устраните причину "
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
        switch ResponseClass.of(state: p.state, status: p.statusCode) {
        case .blockedByRobots: blocked += 1
        case .noResponse: errors += 1
        case .ok: status2xx += 1
        case .redirect: status3xx += 1
        case .notChecked: rateLimited += 1
        case .clientError: status4xx += 1
        case .serverError: status5xx += 1
        case .other: break
        }
    }
}
