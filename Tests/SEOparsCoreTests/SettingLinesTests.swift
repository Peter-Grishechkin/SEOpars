import Foundation
import Testing
@testable import SEOparsCore

/// Настройки обхода одним списком: лист настроек, сравнение и шапка ТЗ (P-747-44).
@Suite struct SettingLinesTests {
    private static func object(_ c: CrawlConfig) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
    }

    private static func config(_ object: [String: Any]) throws -> CrawlConfig {
        try JSONDecoder().decode(CrawlConfig.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// Каждая настройка меняет какую-то строку и видна в сравнении – или названа здесь. Новую сначала потребует `everySettingIsRead`, потом этот тест.
    @Test func everySettingHasLine() throws {
        // Что обходили – в заголовке окна, сравнение сверяет это само; скорость и пороги на собранное не влияют, в листе их меняют; `respectRobots` – прежний ключ `robotsMode`.
        let apart: Set = ["startURL", "listURLs", "concurrency", "delayMs", "thresholds", "respectRobots"]
        // Строка своего User-Agent действует, только если он выбран.
        let needs = ["customUserAgent": "userAgentPreset"]
        let full = try Self.object(CompatibilityTests.fullConfig()), base = try Self.object(CrawlConfig())
        #expect(apart.isSubset(of: full.keys))
        for key in full.keys.sorted() {
            var was = base
            if let other = needs[key] { was[other] = full[other] }
            var now = was
            now[key] = full[key]
            let (a, b) = (try Self.config(was), try Self.config(now))
            #expect((a.settingLines() != b.settingLines()) == !apart.contains(key), "\(key)")
            if !apart.contains(key) { #expect(CrawlComparison.differences(a, b, start: ("", ""), comparesText: true).count == 1, "\(key)") }
        }
    }

    @Test func linesOfFullConfig() {
        var c = CompatibilityTests.fullConfig()
        (c.mode, c.useSitemap, c.maxBodyBytes) = (.spider, true, 3 * 1024 * 1024)
        c.zoneRules.append(ZoneRule(zone: .footer, selector: " "))
        #expect(c.settingLines().map { "\($0.name): \($0.value)" } == [
            "Режим: Паук", "Границы: Только подпапка", "Предел глубины: 1", "User-Agent: Робот", "Запреты robots.txt: не соблюдались, закрытые страницы помечены",
            "Sitemap: /s.xml, адреса из него не обходились", "Только адреса по правилам: /a", "Без адресов по правилам: /b", "Игнорируемые параметры: нет",
            "Переписывание адресов: a → b, нижний регистр", "Свои поля: Цена=>.price", "Свои правила зон ссылок: шапка ← .top", "Не загружались файлы: нет",
            "Предел размера страницы: 3 МБ", "Тайм-аут: 5 с", "Вход по паролю: логин demo", "Свои заголовки: X-Token", "Cookie: да", "Не считалось текстом: nav, .menu",
        ])
        // В режиме списка предела глубины нет, и с «Пауком» его не сравнивают; подпапка не действует – отличием от одного хоста не считается.
        c.mode = .list
        #expect(!c.settingLines().contains { $0.name == "Предел глубины" })
        var host = c
        host.scope = .host
        #expect(c.settingLines().contains(.init(name: "Границы", value: "Только этот хост")) && host.settingLines() == c.settingLines())
        // Адреса из sitemap по списку URL не обходятся в любом случае.
        host.crawlSitemapURLs = true
        #expect(host.settingLines() == c.settingLines() && host.settingLines().contains(.init(name: "Sitemap", value: "/s.xml")))
        #expect(CrawlComparison.differences(CrawlConfig(), c, start: ("", ""), comparesText: true).first == .init(name: "Режим", before: "Паук", after: "Список URL"))
    }

    /// В шапке ТЗ – те же названия, а о robots.txt и те же слова.
    @Test func briefUsesSameNames() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var d = CompareTests.site([])
            (d.config.maxDepth, d.config.includePatterns, d.config.excludePatterns, d.config.robotsMode) = (3, ["/a"], ["/b"], .warn)
            let file = try StoreAnalyzerTests.save(d, in: dir), failures = ["https://e.com": RobotsFailure(reason: "код 503")]
            try CrawlStore.open(at: file).setMeta("robotsFailures", JSONEncoder().encode(failures))
            let brief = try CrawlExport(CrawlReader(StoreAnalyzer.analyze(file, preliminary: true))).brief([.titleMissing])
            let lines = d.config.settingLines(failures, start: "https://e.com")
            for name in ["Предел глубины", "Только адреса по правилам", "Без адресов по правилам", "Запреты robots.txt", "User-Agent"] {
                #expect(lines.contains { $0.name == name } && brief.contains("\n- \(name): "), "\(name)")
            }
            let robots = try #require(lines.first { $0.name == "Запреты robots.txt" })
            #expect(robots.value.contains("код 503") && brief.contains("- Запреты robots.txt: \(robots.value)\n"))
        }
    }

    /// Пароля и значений заголовков нет ни в листе, ни в сравнении – в том числе тех, что остались внутри адресов в старых файлах.
    @Test @MainActor func secretsAreNotShown() async throws {
        var c = CrawlConfig()
        (c.startURL, c.login, c.customHeaders) = ("https://stand.ru/", "demo", [CustomHeader(name: "X-Token")])
        let vault = MemoryVault()
        try c.saveHeaderValues([c.customHeaders[0].id: "s3cret-token", CrawlConfig.passwordField: "s3cret"], to: vault)
        var old = c
        (old.login, old.sitemapURL) = ("demo:s3cret", "https://demo:s3cret@stand.ru/sitemap.xml")
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (i, config) in [c, old].enumerated() {
            let file = dir.appendingPathComponent("\(i).seocrawl")
            _ = try CrawlStore.create(at: file, config: config)
            let session = try await CrawlSession.open(file, headerVault: vault)
            await session.waitUntilIdle()
            let differences = CrawlComparison.differences(CrawlConfig(), config, start: ("", ""), comparesText: true)
            let shown = session.settingLines.map { "\($0.name): \($0.value)" } + differences.map { "\($0.before) \($0.after)" }
            #expect(shown.contains("Вход по паролю: логин demo") && shown.contains("Свои заголовки: X-Token"))
            #expect(shown.allSatisfy { !$0.contains("s3cret") }, "\(shown)")
        }
    }

    /// В листе – не только что задано, но и как вышло: robots.txt не загрузился, а в обходе старше 2026-12-21 слова посчитаны по всей странице.
    @Test @MainActor func openedCrawlShowsWhatHappened() async throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for isOld in [false, true] {
            var d = CompareTests.site([])
            if isOld { d.pages[0].html?.totalWords = nil }
            let file = try StoreAnalyzerTests.save(d, in: dir)
            if isOld { try CrawlStore.open(at: file).setMeta("robotsFailures", JSONEncoder().encode(["https://e.com": RobotsFailure(reason: "код 503")])) }
            let session = try await CrawlSession.open(file)
            await session.waitUntilIdle()
            let lines = Dictionary(uniqueKeysWithValues: session.settingLines.map { ($0.name, $0.value) })
            #expect(lines["Запреты robots.txt"] == (isOld ? "не соблюдались: robots.txt не загрузился (код 503)" : "соблюдались"))
            // Без robots.txt адрес sitemap взять неоткуда, кроме обычного места.
            #expect(lines["Sitemap"] == (isOld ? "/sitemap.xml" : "из robots.txt или /sitemap.xml"))
            #expect(lines["Не считалось текстом"] == (isOld ? "ничего, слова – по всей странице" : "nav, header, footer"))
        }
    }

    /// Обход оборвался на sitemap, robots.txt к тому времени был прочитан, а при продолжении не загрузился: действуют сохранённые правила, и сбоем это не считается
    /// (стык P-747-54 и P-747-32).
    @Test @MainActor func unstartedCrawlKeepsSavedRobots() async throws {
        let robots = Mutex2("503 "), server = try await RobotsModeTests.site(robots)
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for failedBefore in [false, true] {
            let store = try CrawlStore.create(at: dir.appendingPathComponent("\(failedBefore).seocrawl"), config: CrawlEngineFixesTests.config(server))
            try store.setMeta("robots", Data((failedBefore ? "" : RobotsModeTests.closing).utf8))
            try store.saveState(.preparing)
            if failedBefore {
                // Не загрузился и в первый раз: теперь загрузился – страниц без правил нет, отметка снимается.
                try store.setMeta("robotsFailures", JSONEncoder().encode([String(server.url("/").dropLast()): RobotsFailure(reason: "код 503")]))
                robots.value = "200 " + RobotsModeTests.closing
            }
            let session = try await CrawlSession.open(store.fileURL)
            session.resume()
            await session.waitUntilIdle()
            #expect(session.state == .finished && session.stats.crawled == 3 && session.stats.blocked == 1, "\(failedBefore) \(session.stats)")
            #expect(try store.robotsFailures() == [:] && store.robotsText() == RobotsModeTests.closing && session.overview?.robotsNote == nil)
            #expect(session.messages.contains { $0.contains("действуют правила, сохранённые в файле обхода") } == !failedBefore, "\(session.messages)")
        }
        #expect(!server.paths.contains("/closed/a"))
    }
}
