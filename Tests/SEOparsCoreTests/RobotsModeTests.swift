import Foundation
import Testing
@testable import SEOparsCore

/// robots.txt: три режима, загрузка и сбой при старте (P-747-32).
@Suite struct RobotsModeTests {
    static let closing = "User-agent: *\nDisallow: /closed\n"

    /// Сайт, у которого robots.txt зависит от хоста и меняется по ходу теста: «код текст». Второй хост – localhost на том же порту.
    static func site(_ robots: Mutex2, other: Mutex2 = Mutex2("404 ")) async throws -> MiniServer {
        try await MiniServer { r in
            if r.path == "/robots.txt" {
                let answer = r.headers["host"]?.hasPrefix("localhost") == true ? other.value : robots.value
                return .init(String(answer.dropFirst(4)), type: "text/plain", status: "\(answer.prefix(3)) -")
            }
            if r.path == "/" { return .init("<html><head><title>Главная</title></head><body><a href=/closed/a>1</a> <a href=/open>2</a></body></html>") }
            if r.path == "/closed/404" { return .init("<h1>404</h1>", status: "404 Not Found") }
            return .init("<html><head><title>\(r.path)</title></head><body>текст</body></html>")
        }
    }

    /// Отметка «robots.txt хоста не загрузился» в файле обхода.
    static func fail(_ file: URL, _ origin: String) throws {
        try CrawlStore.open(at: file).setMeta("robotsFailures", JSONEncoder().encode([origin: RobotsFailure(reason: "код 503")]))
    }

    static func otherHost(_ server: MiniServer, _ path: String) -> String { server.url(path).replacingOccurrences(of: "127.0.0.1", with: "localhost") }

    @MainActor static func row(_ session: CrawlSession, _ url: String) throws -> PageRow {
        let reader = try #require(session.reader)
        return try #require(reader.rows(reader.order()).first { $0.rawURL == url }, "нет \(url)")
    }

    /// Правило берётся из robots.txt того хоста, где лежит страница, а не только стартового.
    @Test @MainActor func ruleOfAnotherHostIsShown() async throws {
        let server = try await Self.site(Mutex2("200 "), other: Mutex2("200 " + Self.closing))
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await CrawlEngineFixesTests.start(CrawlEngineFixesTests.config(server) {
            ($0.mode, $0.listURLs) = (.list, [server.url("/closed/a"), Self.otherHost(server, "/closed/a")])
        }, in: dir)
        await session.waitUntilIdle()
        #expect(try Self.row(session, server.url("/closed/a")).status == 200)
        let closed = try Self.row(session, Self.otherHost(server, "/closed/a"))
        #expect(closed.state == .blockedByRobots && closed.robotsRule == "Disallow: /closed (User-agent: *)")
    }

    /// robots.txt сменился между стартом и продолжением: страницы закрыты по новым правилам, и колонка называет их, а не ищет в старом тексте.
    @Test @MainActor func changedRobotsIsUsedAfterResume() async throws {
        let server = try await Self.site(Mutex2("200 User-agent: *\nDisallow: /a\n"))
        let dir = CrawlEngineFixesTests.folder()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try CLIArgumentsTests.pausedCrawl(server.url("/"), in: dir)
        try CrawlStore.open(at: file).setMeta("robots", Data(Self.closing.utf8))
        let session = try await CrawlSession.open(file)
        session.resume()
        await session.waitUntilIdle()
        let page = try Self.row(session, server.url("/a"))
        #expect(page.state == .blockedByRobots && page.robotsRule == "Disallow: /a (User-agent: *)")
        #expect(try CrawlStore.open(at: file, readOnly: true).robotsText() == "User-agent: *\nDisallow: /a\n")
    }

    /// RFC 9309, 2.3.1.2: за robots.txt идём не меньше чем через пять редиректов.
    @Test @MainActor func robotsBehindFiveRedirects() async throws {
        let server = try await MiniServer { r in
            let next = ["/robots.txt": "/r1", "/r1": "/r2", "/r2": "/r3", "/r3": "/r4", "/r4": "/r5"]
            if let to = next[r.path] { return .init("", status: "302 Found", location: to) }
            return r.path == "/r5" ? .init(Self.closing, type: "text/plain") : .init("<a href=/closed/a>1</a>")
        }
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await CrawlEngineFixesTests.start(CrawlEngineFixesTests.config(server), in: dir)
        await session.waitUntilIdle()
        #expect(try Self.row(session, server.url("/closed/a")).state == .blockedByRobots)
    }

    /// 503 при первом старте: обход идёт, но не молча. 404 – правил нет, и предупреждать не о чем.
    @Test(arguments: ["503", "429", "404", "403"]) @MainActor func failedRobotsAtStartIsReported(_ code: String) async throws {
        let server = try await Self.site(Mutex2(code + " "))
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await CrawlEngineFixesTests.start(CrawlEngineFixesTests.config(server), in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.data.pages.count == 3)
        // robots.txt нет – это тоже ответ: окно пишет «пусто или не найден», а не молчит.
        #expect(session.overview?.robotsText == "")
        let notes = session.messages.filter { $0.contains("robots.txt") }
        #expect(notes == (code.first == "4" && code != "429" ? [] : ["robots.txt не загрузился (код \(code)): обход идёт без его правил"]))
    }

    // MARK: Режимы

    @MainActor static func crawl(_ server: MiniServer, _ mode: RobotsMode, in dir: URL, _ change: (inout CrawlConfig) -> Void = { _ in }) async throws -> CrawlSession {
        let session = try await CrawlEngineFixesTests.start(CrawlEngineFixesTests.config(server) {
            $0.robotsMode = mode
            change(&$0)
        }, in: dir)
        await session.waitUntilIdle()
        return session
    }

    /// Каждый режим на одном сайте. В третьем закрытая страница загружена, её код и title настоящие, но она закрыта везде: в проверке, фильтре, счётчике,
    /// индексируемости и sitemap.xml.
    @Test(arguments: RobotsMode.allCases) @MainActor func everyMode(_ mode: RobotsMode) async throws {
        let server = try await Self.site(Mutex2("200 " + Self.closing + "Crawl-delay: 0.3\n"))
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.crawl(server, mode, in: dir), reader = try #require(session.reader)
        let page = try Self.row(session, server.url("/closed/a")), closed = mode != .ignore, loaded = mode != .respect
        #expect(server.paths.contains("/closed/a") == loaded)
        #expect(page.state == (loaded ? .fetched : .blockedByRobots) && page.status == (loaded ? 200 : 0) && page.title == (loaded ? "/closed/a" : ""))
        #expect(page.robotsRule == (closed ? "Disallow: /closed (User-agent: *)" : ""))
        #expect(page.indexability == (closed ? "Закрыто в robots.txt" : "Индексируется"))
        #expect(try reader.order(filter: .blocked) == (closed ? [page.id] : []) && reader.results.pages(with: .blockedByRobots) == (closed ? [page.id] : []))
        #expect(session.stats.blocked == (closed ? 1 : 0) && session.stats.status2xx == (loaded ? 3 : 2) && session.stats.crawled == 3)
        #expect(try reader.page(page.id)?.robotsRule == page.robotsRule)
        #expect(try CrawlExport(reader).sitemapPlan().pages == (closed ? 2 : 3))
        #expect(try CrawlExport(reader).sitemapPlan().warnings.contains { $0.contains("без учёта robots.txt") } == (mode == .ignore))
        // Пауза – просьба к роботу, который соблюдает правила.
        #expect(await session.crawler?.delay == .milliseconds(mode == .respect ? 300 : 0))
        #expect(try reader.results.pages(with: .brokenInternalLinks) == [] && session.accessNotice == nil)
        let brief = try CrawlExport(reader).brief([.blockedByRobots])
        #expect(brief.contains("Запреты robots.txt: " + ["соблюдались\n", "не соблюдались\n", "не соблюдались, закрытые страницы помечены\n"][RobotsMode.allCases.firstIndex(of: mode)!]))
        try CrawlSessionTests.checkMatchesFile(session)
    }

    /// Clean-param – не запрет: в третьем режиме адреса склеиваются так же, как в первых двух.
    @Test(arguments: RobotsMode.allCases) @MainActor func cleanParamWorksInEveryMode(_ mode: RobotsMode) async throws {
        let server = try await MiniServer { r in
            r.path == "/robots.txt" ? .init("User-agent: *\nClean-param: ref\n", type: "text/plain") : .init("<a href='/a?ref=1'>1</a><a href='/a?ref=2'>2</a>")
        }
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.crawl(server, mode, in: dir) { $0.userAgentPreset = .yandexbot }
        #expect(session.data.pages.map(\.url) == [server.url("/"), server.url("/a")])
    }

    /// Запрет – раньше кода ответа, а сам код и его проверка остаются. Canonical на закрытую страницу – ошибка, даже когда она отвечает 200.
    @Test func closedPageKeepsItsResponse() throws {
        var d = CompareTests.site([.init("/closed"), .init("/closed/404") { $0.status = 404 }])
        for i in [1, 2] { d.pages[i].robotsRule = "Disallow: /closed (User-agent: *)" }
        d.links.removeAll { $0.source == 0 && $0.kind == .canonical }
        d.links.append(LinkRecord(source: 0, target: 1, anchor: "", rel: [], kind: .canonical, zone: .other, external: false))
        d.links.sort { $0.source < $1.source }
        let a = try StoreAnalyzerTests.check(d)
        #expect(a.issues[.blockedByRobots] == [1, 2] && a.issues[.client4xx] == [2] && a.metrics[2]?.indexability == .blockedByRobots)
        #expect(a.issues[.canonicalToNon200]?.contains(0) == true)
    }

    /// Стенд с `Disallow: /` в третьем режиме загружается целиком, но половина проверок молчит – об этом сказано.
    @Test @MainActor func closedStandIsExplainedInWarnMode() async throws {
        let server = try await Self.site(Mutex2("200 User-agent: *\nDisallow: /\n"))
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.crawl(server, .warn, in: dir)
        #expect(session.stats.status2xx == 3 && session.stats.blocked == 3)
        #expect(session.accessNotice?.hasPrefix("robots.txt запрещает весь сайт (User-agent: *, Disallow: /): все страницы считаются закрытыми") == true, "\(session.accessNotice ?? "нет")")
        #expect(session.messages.contains(session.accessNotice ?? ""))
    }

    /// Сайт с `Disallow: /` ещё и не пускает робота: причина – отказы, а «Игнорировать» не помогло бы.
    @Test func robotsNoticeDoesNotHideRefusals() {
        func notice(_ mode: RobotsMode, _ codes: [Int]) -> String? {
            var stats = CrawlStats(), config = CrawlConfig()
            config.robotsMode = mode
            for (i, code) in codes.enumerated() {
                var p = PageRecord(id: Int32(i), url: "https://e.com/a\(i)/", state: mode == .respect ? .blockedByRobots : code == 0 ? .failed : .fetched)
                (p.statusCode, p.robotsRule) = (mode == .respect ? 0 : code, "Disallow: / (User-agent: *)")
                stats.add(p)
            }
            return stats.accessNotice(config, robotsText: "User-agent: *\nDisallow: /\n", final: true)
        }
        for code in [403, 503] { #expect(notice(.warn, Array(repeating: code, count: 30))?.hasPrefix("Сайт, похоже, защищён от роботов") == true) }
        // Сайт не отвечает или отдаёт одни 404: дело опять не в robots.txt.
        for code in [0, 404] { #expect(notice(.warn, [code]) == nil) }
        #expect(notice(.warn, [200, 403])?.contains("все страницы считаются закрытыми") == true)
        #expect(notice(.respect, [0])?.contains("поэтому страницы не загружались") == true)
    }

    // MARK: Настройка и старые файлы

    /// Старый переключатель читается прежним смыслом и пишется рядом: версии, которые о режимах не знают, не начнут соблюдать то, что велено игнорировать.
    @Test func oldSettingKeepsItsMeaning() throws {
        func read(_ json: String) throws -> RobotsMode { try JSONDecoder().decode(CrawlConfig.self, from: Data(json.utf8)).robotsMode }
        #expect(try read("{}") == .respect && read(#"{"respectRobots":true}"#) == .respect && read(#"{"respectRobots":false}"#) == .ignore)
        #expect(try read(#"{"respectRobots":false,"robotsMode":"warn"}"#) == .warn)
        for mode in RobotsMode.allCases {
            var c = CrawlConfig()
            c.robotsMode = mode
            let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Any])
            #expect(json["respectRobots"] as? Bool == (mode == .respect) && json["robotsMode"] as? String == mode.rawValue)
            #expect(try JSONDecoder().decode(CrawlConfig.self, from: JSONEncoder().encode(c)) == c)
        }
    }

    /// Файл 0.15.0: колонки `robots_rule` нет, в настройках – старый ключ. Без записи в файл он читается, правило ищется в сохранённом robots.txt; продолженный
    /// обход записывает правила уже сам, прежние страницы остаются как были.
    @Test @MainActor func fileOf015OpensAndResumes() async throws {
        let server = try await Self.site(Mutex2("200 User-agent: *\nDisallow: /a\nDisallow: /closed\n"))
        let dir = CrawlEngineFixesTests.folder()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try CLIArgumentsTests.pausedCrawl(server.url("/"), in: dir)
        try {
            let store = try CrawlStore.open(at: file)
            try store.write(StoreWrite(newURLs: [URLEntry(id: 2, url: server.url("/closed/a"))], pages: [PageRecord(id: 2, url: server.url("/closed/a"), state: .blockedByRobots)],
                                       meta: ["robots": Data(Self.closing.utf8)]))
            let saved = try #require(try store.meta("config"))
            var config = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
            config["robotsMode"] = nil
            try store.setMeta("config", JSONSerialization.data(withJSONObject: config))
            try store.db.exec("ALTER TABLE pages DROP COLUMN robots_rule")
            try store.db.checkpoint()
        }()
        let old = "Disallow: /closed (User-agent: *)", columns = { try SchemaV2.missingColumns(CrawlStore.open(at: file, readOnly: true).db).map(\.0) }
        for results in [try StoreAnalyzer.analyze(file, preliminary: true), try CrawlResults.draft(of: file, thresholds: Thresholds())] {
            let reader = try CrawlReader(results)
            #expect(try reader.rows([2])[0].robotsRule == old && reader.page(2)?.robotsRule == old && reader.order(filter: .blocked) == [2])
            #expect(try reader.overview().stats.blocked == 1 && reader.config.robotsMode == .respect)
        }
        #expect(try columns() == ["robots_rule"])

        let session = try await CrawlSession.open(file)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.blocked == 2)
        #expect(try columns() == [] && Self.row(session, server.url("/a")).robotsRule == "Disallow: /a (User-agent: *)" && Self.row(session, server.url("/closed/a")).robotsRule == old)
        // robots.txt сменился: правило прежней страницы записано по старому тексту.
        #expect(session.data.pages.first { $0.id == 2 }?.robotsRule == old)
    }

    // MARK: robots.txt не загрузился

    /// Сбой при старте остаётся в файле обхода, и ТЗ с sitemap.xml о нём говорят; в третьем режиме – ещё и что пометок нет.
    @Test(arguments: [RobotsMode.respect, .warn, .ignore]) @MainActor func failureIsRemembered(_ mode: RobotsMode) async throws {
        let robots = Mutex2("503 "), server = try await Self.site(robots)
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.crawl(server, mode, in: dir), file = try #require(session.fileURL)
        #expect(session.stats.status2xx == 3 && session.stats.blocked == 0)
        #expect(session.messages.filter { $0.contains("robots.txt") } == (mode == .ignore ? [] : ["robots.txt не загрузился (код 503): обход идёт без его правил"
            + (mode == .warn ? ", пометок у закрытых в нём страниц не будет" : "")]))
        func text() throws -> (brief: String, warnings: [String], note: String?) {
            let export = CrawlExport(try CrawlReader(StoreAnalyzer.analyze(file)))
            let line = try export.brief([.titleMissing]).components(separatedBy: "\n").first { $0.contains("Запреты robots.txt") }
            return (line ?? "", try export.sitemapPlan().warnings.filter { $0.contains("robots.txt") }, try export.reader.overview().robotsNote)
        }
        let failed = try text()
        #expect(failed.brief == "- Запреты robots.txt: " + (mode == .ignore ? "не соблюдались" : mode == .warn
            ? "не соблюдались, закрытые страницы не помечены: robots.txt не загрузился (код 503)" : "не соблюдались: robots.txt не загрузился (код 503)"))
        #expect(failed.note == "robots.txt не загрузился (код 503)")
        #expect(failed.warnings == [mode == .ignore ? "Обход шёл без учёта robots.txt: в файл могли попасть закрытые в нём адреса."
            : "robots.txt не загрузился (код 503): в файл могли попасть закрытые в нём адреса."])

        // «Продолжить» в том же сеансе пробует снова. Уже обойдённое этим не исправить – отметка остаётся.
        robots.value = "200 " + Self.closing
        await session.crawler?.start()
        await session.waitUntilIdle()
        let resolved = try text()
        #expect(resolved.brief == "- Запреты robots.txt: " + (mode == .ignore ? "не соблюдались" : mode == .warn
            ? "не соблюдались, закрытые страницы помечены не все: robots.txt сначала не загрузился (код 503)" : "соблюдались не везде: robots.txt сначала не загрузился (код 503)"))
        #expect(session.messages.contains { $0.hasPrefix("robots.txt загрузился: ") && $0.contains("(3)") } == (mode != .ignore))
        let store = try CrawlStore.open(at: file, readOnly: true)
        #expect(try store.robotsText() == Self.closing)

        // Правил не оказалось – сбой ни на что не повлиял.
        guard mode == .respect else { return }
        try CrawlStore.open(at: file).setMeta("robotsFailures", JSONEncoder().encode([String(server.url("/").dropLast()): RobotsFailure(reason: "код 503")]))
        try CrawlStore.open(at: file).setMeta("robots", Data())
        try CrawlStore.open(at: file).write(StoreWrite(newURLs: [URLEntry(id: 50, url: server.url("/late"))], queueAdd: [QueueItem(id: 50, depth: 1, priority: 0, seq: 50)]))
        robots.value = "404 "
        let again = try await CrawlSession.open(file)
        again.resume()
        await again.waitUntilIdle()
        #expect(try again.stats.crawled == 4 && CrawlStore.open(at: file, readOnly: true).robotsFailures() == [:])
        #expect(try text().brief == "- Запреты robots.txt: соблюдались")
    }

    /// При продолжении robots.txt не загрузился, а сохранённый текст пуст. С отметкой о сбоях это ответ: файла на сайте не было, запретов нет. Без неё обход
    /// сделан в 0.15 или старше, а там так же выглядел и сбой при старте: правила неизвестны.
    @Test(arguments: [true, false]) @MainActor func emptySavedRobotsIsKnownOnlyWithMark(_ hasMark: Bool) async throws {
        let server = try await Self.site(Mutex2("503 "))
        let dir = CrawlEngineFixesTests.folder()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try CLIArgumentsTests.pausedCrawl(server.url("/"), in: dir)
        try CrawlStore.open(at: file).setMeta("robots", Data())
        if hasMark { try CrawlStore.open(at: file).setMeta("robotsFailures", Data("{}".utf8)) }
        let session = try await CrawlSession.open(file)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.crawled == 2)
        #expect(session.messages.filter { $0.contains("robots.txt") } == [hasMark ? "robots.txt сейчас не загружается (код 503): раньше запретов в нём не было, обход идёт дальше"
            : "robots.txt не загрузился (код 503): обход идёт без его правил"])
        #expect(session.overview?.robotsNote == (hasMark ? nil : "robots.txt не загрузился (код 503)"))
        #expect(try CrawlExport(try #require(session.reader)).brief([.titleMissing]).contains("Запреты robots.txt: " + (hasMark ? "соблюдались\n" : "не соблюдались: robots.txt не загрузился")))
    }

    /// Новый обход пишет отметку всегда: robots.txt на сайте нет – это известно и после того, как при продолжении он не загрузился.
    @Test @MainActor func absentRobotsIsRememberedByNewCrawl() async throws {
        let robots = Mutex2("404 "), server = try await Self.site(robots)
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.crawl(server, .respect, in: dir), file = try #require(session.fileURL)
        try CrawlStore.open(at: file).write(StoreWrite(newURLs: [URLEntry(id: 50, url: server.url("/late"))], queueAdd: [QueueItem(id: 50, depth: 1, priority: 0, seq: 50)]))
        robots.value = "503 "
        let again = try await CrawlSession.open(file)
        again.resume()
        await again.waitUntilIdle()
        #expect(again.stats.crawled == 4 && again.overview?.robotsNote == nil)
        #expect(again.messages.contains("robots.txt сейчас не загружается (код 503): раньше запретов в нём не было, обход идёт дальше"))
    }

    /// При продолжении robots.txt другого хоста не загрузился: действуют его правила из файла обхода, а не «запретов нет» (P-747-60). Не было файла – тоже
    /// известно. Хосты – поддомены или сайты из списка: у стартового robots.txt свой.
    @Test(arguments: [("200 " + closing, true), ("404 ", true), ("503 ", false)]) @MainActor func savedRobotsOfAnotherHost(_ first: String, _ isKnown: Bool) async throws {
        let hook = Hook(), other = Mutex2(first)
        let server = try await MiniServer { r in
            let isOther = r.headers["host"]?.hasPrefix("localhost") == true
            if r.path == "/robots.txt" { return isOther ? .init(String(other.value.dropFirst(4)), type: "text/plain", status: "\(other.value.prefix(3)) -") : .init("", type: "text/plain") }
            if r.path == "/open", isOther { hook.fire() }
            return .init("<title>\(r.path)</title>")
        }
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: CrawlEngineFixesTests.config(server) {
            ($0.mode, $0.concurrency) = (.list, 1)
            $0.listURLs = [server.url("/closed/a")] + ["/closed/a", "/open", "/closed/b", "/last"].map { Self.otherHost(server, $0) }
        })
        hook.set { [session] in await session.crawler?.pause() }
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.state == .paused && session.stats.crawled == 3)

        other.value = "503 "
        let again = try await CrawlSession.open(try #require(session.fileURL)), isClosed = first.hasPrefix("200"), host = String(Self.otherHost(server, "/").dropLast())
        again.resume()
        await again.waitUntilIdle()
        #expect(again.state == .finished && again.stats.crawled == 5 && server.paths.contains("/closed/b") == !isClosed)
        let page = try Self.row(again, Self.otherHost(server, "/closed/b"))
        #expect(page.robotsRule == (isClosed ? "Disallow: /closed (User-agent: *)" : "") && page.state == (isClosed ? .blockedByRobots : .fetched))
        #expect(again.messages.filter { $0.contains("robots.txt") } == ["robots.txt на \(host) " + (!isKnown ? "не загрузился (код 503): обход идёт без его правил"
            : "сейчас не загружается (код 503): " + (isClosed ? "действуют правила, сохранённые в файле обхода" : "раньше запретов в нём не было, обход идёт дальше"))])
        #expect((again.overview?.robotsNote == nil) == isKnown)
        // Стартовый сайт – по-прежнему отдельно: у него запретов нет.
        #expect(try Self.row(again, server.url("/closed/a")).status == 200 && CrawlStore.open(at: try #require(again.fileURL), readOnly: true).robotsText() == "")
    }

    /// Файл 0.15.0: у закрытой страницы правила нет, оно ищется в сохранённом robots.txt. Сайт сменил его к продолжению – прежнее правило остаётся, а не пропадает
    /// и не подменяется новым.
    @Test(arguments: ["User-agent: *\nDisallow: /a\n", "User-agent: *\nDisallow: /\n", ""]) @MainActor func oldPagesKeepTheirRule(_ text: String) async throws {
        let server = try await Self.site(Mutex2("200 " + text))
        let dir = CrawlEngineFixesTests.folder()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try CLIArgumentsTests.pausedCrawl(server.url("/"), in: dir)
        // /b в сохранённом тексте не закрыта: правила у неё нет, и новое к ней не относится.
        let closed = [2: "/closed/a", 3: "/b"].map { PageRecord(id: $0, url: server.url($1), state: .blockedByRobots) }
        try CrawlStore.open(at: file).write(StoreWrite(newURLs: closed.map { URLEntry(id: $0.id, url: $0.url) }, pages: closed, meta: ["robots": Data(Self.closing.utf8)]))
        let session = try await CrawlSession.open(file)
        session.resume()
        await session.waitUntilIdle()
        #expect(try CrawlStore.open(at: file, readOnly: true).robotsText() == text)
        #expect(try Self.row(session, server.url("/closed/a")).robotsRule == "Disallow: /closed (User-agent: *)")
        #expect(try Self.row(session, server.url("/b")).robotsRule == "")
    }

    /// «Игнорировать» не отменяет Clean-param: robots.txt не загрузился – сказано, что он не действует, и «Обзор» не называет файл пустым. ТЗ о сбое молчит:
    /// запреты не соблюдались и так.
    @Test @MainActor func ignoredRobotsStillMattersForCleanParam() async throws {
        let answer = Mutex2("503 ")
        let server = try await MiniServer { r in
            r.path == "/robots.txt" ? .init(String(answer.value.dropFirst(4)), type: "text/plain", status: "\(answer.value.prefix(3)) -") : .init("<a href='/a?ref=1'>1</a><a href='/a?ref=2'>2</a>")
        }
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.crawl(server, .ignore, in: dir) { $0.userAgentPreset = .yandexbot }
        #expect(session.data.pages.count == 3 && session.overview?.robotsShown == "robots.txt не загрузился (код 503)")
        #expect(session.messages.filter { $0.contains("robots.txt") }
            == ["robots.txt не загрузился (код 503): его Clean-param не действует, и адреса, которые отличаются только параметрами, не склеиваются"])
        #expect(try CrawlExport(try #require(session.reader)).brief([.titleMissing]).contains("Запреты robots.txt: не соблюдались\n"))
        #expect(RobotsMode.ignore.report(["https://e.com": RobotsFailure(reason: "код 503", isResolved: true)], start: "https://e.com") == "не соблюдались")

        answer.value = "200 User-agent: *\nClean-param: ref\n"
        await session.crawler?.start()
        await session.waitUntilIdle()
        #expect(session.messages.last { $0.contains("robots.txt") } == "robots.txt загрузился: дальше действует его Clean-param, у уже найденных адресов параметры остались")
    }

    /// Сбой у другого хоста, а на стартовом robots.txt просто нет: «Обзор» показывает стартовый.
    @Test @MainActor func overviewShowsRobotsOfStart() async throws {
        let server = try await Self.site(Mutex2("404 "), other: Mutex2("503 "))
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.crawl(server, .respect, in: dir) { ($0.mode, $0.listURLs) = (.list, [server.url("/open"), Self.otherHost(server, "/open")]) }
        #expect(session.overview?.robotsShown == "(пусто или не найден)" && session.overview?.robotsNote?.contains("localhost") == true)
    }

    /// Обход оборвался на sitemap: стартового адреса в файле ещё нет, но сбой – его.
    @Test func failureOfUnstartedCrawlIsOfStart() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var config = CrawlConfig()
            config.startURL = "e.com"
            let file = dir.appendingPathComponent("u.seocrawl")
            try CrawlStore.create(at: file, config: config).setMeta("robots", Data())
            try Self.fail(file, "https://e.com")
            let reader = try CrawlReader(StoreAnalyzer.analyze(file, preliminary: true))
            #expect(try reader.overview().robotsShown == "robots.txt не загрузился (код 503)")
            #expect(try CrawlExport(reader).brief([.titleMissing]).contains("Запреты robots.txt: не соблюдались: robots.txt не загрузился (код 503)\n"))
        }
    }

    /// Не загрузился robots.txt поддомена или другого сайта из списка: названо, какого, а стартовый работает как обычно.
    @Test @MainActor func failureOfAnotherHostIsNamed() async throws {
        let server = try await Self.site(Mutex2("200 " + Self.closing), other: Mutex2("503 "))
        let dir = CrawlEngineFixesTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = try await Self.crawl(server, .respect, in: dir) {
            ($0.mode, $0.listURLs) = (.list, [server.url("/closed/a"), Self.otherHost(server, "/closed/a"), Self.otherHost(server, "/open")])
        }
        let host = String(Self.otherHost(server, "/").dropLast())
        #expect(session.messages.filter { $0.contains("robots.txt") } == ["robots.txt на \(host) не загрузился (код 503): обход идёт без его правил"])
        #expect(session.stats.blocked == 1 && session.overview?.robotsNote == "robots.txt на \(host) не загрузился (код 503)")
        #expect(try CrawlExport(try #require(session.reader)).brief([.titleMissing]).contains("Запреты robots.txt: соблюдались не везде: robots.txt на "))
    }

    /// sitemap.xml – файл одного хоста: сбой robots.txt другого его не касается.
    @Test func sitemapWarnsOnlyAboutItsHost() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            for (host, isOwn) in [("https://e.com", true), ("https://blog.e.com", false)] {
                let file = try StoreAnalyzerTests.save(CompareTests.site([.init("/a")]), in: dir)
                try Self.fail(file, host)
                let plan = try CrawlExport(CrawlReader(StoreAnalyzer.analyze(file, preliminary: true))).sitemapPlan()
                #expect(plan.origin == "https://e.com" && plan.warnings == (isOwn ? ["robots.txt не загрузился (код 503): в файл могли попасть закрытые в нём адреса."] : []))
            }
        }
    }

    // MARK: Сравнение

    /// Обход, который правила игнорировал или не получил, не знает, закрыта ли страница: «нет данных», а не «исправлено». Так – у всех четырёх проверок, где
    /// запрет сам и есть проблема: у страницы, у цели её canonical и у страниц, которые на неё ссылаются.
    @Test func comparisonDoesNotCallUnknownFixed() throws {
        func site(_ mode: RobotsMode, closed: Bool) -> CrawlData {
            var d = CompareTests.site([.init("/closed"), .init("/canon"), .init("/linked")])
            d.config.robotsMode = mode
            if closed { d.pages[1].robotsRule = "Disallow: /closed (User-agent: *)" }
            // Canonical /canon – на закрытую страницу, на /linked ссылается только она.
            d.links.removeAll { $0.kind == .canonical && $0.source == 2 || $0.kind == .anchor && $0.target == 3 }
            d.links.append(LinkRecord(source: 2, target: 1, anchor: "", rel: [], kind: .canonical, zone: .other, external: false))
            d.links.append(LinkRecord(source: 1, target: 3, anchor: "раздел", rel: [], kind: .anchor, zone: .content, external: false))
            return d
        }
        let issues: [IssueID] = [.blockedByRobots, .nonIndexableInSitemap, .canonicalToNon200, .nonIndexableInlinksOnly]
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            func compare(_ after: CrawlData, failure: Bool = false) throws -> CrawlComparison {
                let file = try StoreAnalyzerTests.save(after, in: dir)
                if failure { try CrawlStore.open(at: file).setMeta("robotsFailures", JSONEncoder().encode(["https://e.com": RobotsFailure(reason: "Тайм-аут")])) }
                return try CrawlComparison.make(before: StoreAnalyzerTests.save(site(.warn, closed: true), in: dir), after: file, options: .init())
            }
            let ignored = try compare(site(.ignore, closed: false)), failed = try compare(site(.warn, closed: false), failure: true), fixed = try compare(site(.warn, closed: false))
            for issue in issues {
                for c in [ignored, failed] { #expect(c.summary.diff(issue).unknownAfter == 1 && c.summary.diff(issue).count(.fixed) == 0, "\(issue)") }
                #expect(fixed.summary.diff(issue).unknownAfter == 0 && fixed.summary.diff(issue).count(.fixed) == 1, "\(issue)")
            }
            #expect(ignored.summary.settings == [.init(name: "Запреты robots.txt", before: "не соблюдались, закрытые страницы помечены", after: "не соблюдались")])
            #expect(failed.summary.notes.contains { $0.hasPrefix("В обходе «после» robots.txt не загрузился (Тайм-аут)") }, "\(failed.summary.notes)")

            // Оба обхода правила игнорировали, а причина была не в них: снятый noindex – исправление.
            var before = site(.ignore, closed: false)
            before.pages[1].html?.metaRobots = ["noindex"]
            let both = try CrawlComparison.make(before: StoreAnalyzerTests.save(before, in: dir), after: StoreAnalyzerTests.save(site(.ignore, closed: false), in: dir), options: .init())
            for issue in [IssueID.nonIndexableInSitemap, .nonIndexableInlinksOnly] { #expect(both.summary.diff(issue).count(.fixed) == 1 && both.summary.diff(issue).unknownAfter == 0, "\(issue)") }
        }
    }

    /// Обход сайта, где закрыт /closed: в каком режиме и загрузился ли robots.txt.
    struct Look: CustomStringConvertible {
        var mode: RobotsMode
        var hasRobots = true
        static let all = [Look(mode: .respect), Look(mode: .warn), Look(mode: .ignore), Look(mode: .respect, hasRobots: false)]
        var isSkipped: Bool { mode == .respect && hasRobots }
        var description: String { mode.rawValue + (hasRobots ? "" : ", сбой") }
    }

    /// Закрытая страница, с которой связано всё, что может измениться от режима: повторы и почти дубль, canonical, hreflang, якорь, редирект и ссылка на неё, ссылка с неё.
    static func text(_ n: Int) -> Data? { TextSketch.make((0..<300).map { "слово\($0)" }.joined(separator: " ") + " страница\(n)") }

    static func linked(_ look: Look, _ extra: [CompareTests.Page] = [], inSitemap: Bool = false, _ edit: (inout CompareTests.Page) -> Void = { _ in }) -> CrawlData {
        var d = CompareTests.site([
            .init("/closed") {
                $0.html.textSketch = text(1)
                look.isSkipped ? $0.state = .blockedByRobots : edit(&$0)
            },
            .init("/twin") {
                let twin = CompareTests.Page("/closed").html
                ($0.html.titles, $0.html.descriptions, $0.html.headings, $0.html.contentHash) = (twin.titles, twin.descriptions, twin.headings, twin.contentHash)
            },
            .init("/near") { $0.html.textSketch = text(2) },
            .init("/canon"), .init("/lang") { $0.html.hreflang = [Hreflang(lang: "ru", href: "/lang"), Hreflang(lang: "en", href: "/closed")] },
            .init("/anchor") { $0.html.fragmentLinks = [FragmentLink(target: 1, fragment: "нет")] },
            .init("/to") { ($0.status, $0.redirect) = (301, "/closed") }, .init("/linked"), .init("/link"),
        ] + extra)
        d.config.robotsMode = look.mode
        // /linked – на втором клике, через закрытую.
        d.config.thresholds.maxClickDepth = 1
        if !inSitemap { d.sitemapIds.remove(1) }
        if look.hasRobots, look.mode != .ignore { d.pages[1].robotsRule = "Disallow: /closed (User-agent: *)" }
        func link(_ from: Int32, _ to: Int32, _ kind: LinkKind, _ anchor: String = "Чай") {
            d.links.append(LinkRecord(source: from, target: to, anchor: anchor, rel: [], kind: kind, zone: .content, external: false))
        }
        d.links.removeAll { $0.kind == .canonical && $0.source == 4 }
        d.links.removeAll { $0.kind == .anchor && $0.target == 8 }
        link(4, 1, .canonical)
        link(5, 5, .hreflang, "ru")
        link(5, 1, .hreflang, "en")
        for i in [6, 9] as [Int32] { link(i, 1, .anchor) }
        if d.pages[1].html != nil { link(1, 8, .anchor) }
        d.links.sort { $0.source < $1.source }
        return d
    }

    static func save(_ look: Look, _ data: CrawlData, in dir: URL) throws -> URL {
        let file = try StoreAnalyzerTests.save(data, in: dir)
        if !look.hasRobots { try fail(file, "https://e.com") }
        return file
    }

    /// Сайт один и тот же, а обойдён по-разному: ничего не «появилось», не «ушло» и не попало в готовые списки, чем бы закрытая страница ни отвечала.
    @Test(arguments: [200, 204, 301, 404, 500, 0, -1, -2], [false, true]) func otherModeIsNotAChangeOfSite(_ status: Int, inSitemap: Bool) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var unknown: Set<IssueID> = []
            let files = try Look.all.map { look in
                var d = Self.linked(look, inSitemap: inSitemap) {
                    switch status {
                    case 0: $0.state = .failed
                    case 301: ($0.status, $0.redirect) = (301, "/")
                    case -1: $0.html.metaRobots = ["noindex"]
                    default: $0.status = max(200, status)
                    }
                }
                if status == -2, d.pages[1].html != nil {
                    d.links.removeAll { $0.source == 1 && $0.kind == .canonical }
                    d.links.insert(LinkRecord(source: 1, target: 0, anchor: "", rel: [], kind: .canonical, zone: .other, external: false), at: d.links.firstIndex { $0.source > 0 } ?? 0)
                }
                return try Self.save(look, d, in: dir)
            }
            for (a, before) in zip(Look.all, files) {
                for (b, after) in zip(Look.all, files) {
                    let s = try CrawlComparison.make(before: before, after: after).summary
                    let changed = IssueID.allCases.filter { s.diff($0).count(.appeared) + s.diff($0).count(.fixed) > 0 }
                    #expect(changed == [], "\(a) → \(b)")
                    unknown.formUnion(IssueID.allCases.filter { s.diff($0).unknownText != nil })
                    for list in [CompareList.newErrors, .newRedirects, .becameIndexable, .becameNonIndexable] { #expect(s.count(list) == 0, "\(a) → \(b): \(list.title)") }
                }
            }
            // Тест не пустой: каждая связь с закрытой страницей и правда что-то меняла.
            let expected: [IssueID] = switch status {
            case 200: [.titleDuplicate, .descriptionDuplicate, .h1Duplicate, .h2Duplicate, .duplicateContent, .nearDuplicateContent, .canonicalToNon200, .hreflangNoReturn,
                       .brokenAnchors, .orphanPages, .deepPages, .fewInlinks, .nonIndexableInlinksOnly, inSitemap ? .nonIndexableInSitemap : .notInSitemap]
            case 301: [.redirect3xx, .linksToRedirects, .redirectChain, .hreflangTargetNon200]
            case 404: [.client4xx, .brokenInternalLinks, .hreflangTargetNon200]
            case -1: [.noindex]
            case -2: [.canonicalOther]
            default: []
            }
            #expect(unknown.isSuperset(of: expected), "\(Set(expected).subtracting(unknown))")
        }
    }

    /// Почти дубли велено искать и среди закрытых: тогда мешает не запрет, а то, что страницу не загрузили.
    @Test func nearDuplicateOfClosedPageIsUnknown() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            func site(_ mode: RobotsMode) throws -> URL {
                var d = Self.linked(Look(mode: mode))
                d.config.thresholds.nearDuplicateIndexableOnly = false
                return try StoreAnalyzerTests.save(d, in: dir)
            }
            for mode in [RobotsMode.warn, .ignore] {
                let there = try CrawlComparison.make(before: site(.respect), after: site(mode)).summary.diff(.nearDuplicateContent)
                let back = try CrawlComparison.make(before: site(mode), after: site(.respect)).summary.diff(.nearDuplicateContent)
                #expect(there == .init(unknownBefore: 2) && back == .init(unknownAfter: 2), "\(mode): \(there), \(back)")
            }
            #expect(try !CrawlComparison.make(before: site(.warn), after: site(.ignore)).summary.diff(.nearDuplicateContent).isChanged)
        }
    }

    /// Ссылка с якорем на корзину стоит в меню, а корзину закрыли – в том же режиме или в одном из обходов её загрузили. Исправленный якорь на открытую страницу –
    /// «ушла», и новый – «появилась»; «нет данных» – только у страниц, где битый якорь вёл лишь в корзину. То же с обратной ссылкой hreflang.
    @Test(arguments: [Look(mode: .respect, hasRobots: false), Look(mode: .warn), Look(mode: .ignore)], [IssueID.brokenAnchors, .hreflangNoReturn])
    func knownTargetIsBlamedFirst(_ loaded: Look, _ issue: IssueID) throws {
        /// /cart (1) открыта или закрыта и не загружена, /a (2) ссылается на неё и на /b (3), /c (4) – только на неё. Ошибка на /b – пока `isBroken`.
        func site(_ look: Look, isBroken: Bool) -> CrawlData {
            var d = CompareTests.site([.init("/cart") { if look.isSkipped { $0.state = .blockedByRobots } }, .init("/a"), .init("/b"), .init("/c")])
            d.config.robotsMode = look.mode
            if look.hasRobots, look.mode != .ignore { d.pages[1].robotsRule = "Disallow: /cart (User-agent: *)" }
            for (from, targets) in [(2, [1, 3]), (4, [1])] as [(Int32, [Int32])] {
                if issue == .brokenAnchors {
                    d.pages[Int(from)].html?.fragmentLinks = targets.map { FragmentLink(target: $0, fragment: $0 == 1 || isBroken ? "нет" : "top") }
                    d.links += targets.map { LinkRecord(source: from, target: $0, anchor: "Чай", rel: [], kind: .anchor, zone: .content, external: false) }
                } else {
                    d.pages[Int(from)].html?.hreflang = [Hreflang(lang: "en", href: "/x")]
                    d.links += ([from] + targets).map { LinkRecord(source: from, target: $0, anchor: "en", rel: [], kind: .hreflang, zone: .other, external: false) }
                }
            }
            if issue == .hreflangNoReturn, !isBroken { d.links.append(LinkRecord(source: 3, target: 2, anchor: "ru", rel: [], kind: .hreflang, zone: .other, external: false)) }
            d.links.sort { $0.source < $1.source }
            return d
        }
        // Сбоя нет: просто открытая корзина.
        func save(_ d: CrawlData, in dir: URL) throws -> URL { try StoreAnalyzerTests.save(d, in: dir) }
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let closed = Look(mode: .respect)
            let fixed = try CrawlComparison.make(before: save(site(loaded, isBroken: true), in: dir), after: save(site(closed, isBroken: false), in: dir))
            #expect(try CompareTests.paths(fixed, issue, .fixed) == ["/a"])
            #expect(fixed.summary.diff(issue) == .init(counts: [.fixed: 1], unknownAfter: 1))
            let new = try CrawlComparison.make(before: save(site(closed, isBroken: false), in: dir), after: save(site(loaded, isBroken: true), in: dir))
            #expect(try CompareTests.paths(new, issue, .appeared) == ["/a"])
            #expect(new.summary.diff(issue) == .init(counts: [.appeared: 1], unknownBefore: 1))
            // Битой была только корзина: и у /a, и у /c данных нет.
            let lost = try CrawlComparison.make(before: save(site(loaded, isBroken: false), in: dir), after: save(site(closed, isBroken: false), in: dir))
            #expect(lost.summary.diff(issue) == .init(unknownAfter: 2))
        }
    }

    /// Настоящие изменения видны и при другом режиме: «нет данных» – только там, где без закрытой страницы проблемы не было бы.
    @Test func realChangesAreSeenInOtherMode() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            func site(_ look: Look, isAfter: Bool) throws -> URL {
                var d = Self.linked(look, [.init("/gone") { if isAfter { $0.status = 404 } }, .init("/t1") { $0.html.titles = ["Улун – одинаковый заголовок у двух страниц"] },
                                           .init("/t2") { if !isAfter { $0.html.titles = ["Улун – одинаковый заголовок у двух страниц"] } }]) { if look.mode == .warn { $0.status = 404 } }
                // /link ведёт и на закрытую, и на пропавшую, /anchor – только на закрытую.
                d.links.append(LinkRecord(source: 9, target: 10, anchor: "Чай", rel: [], kind: .anchor, zone: .content, external: false))
                d.links.sort { $0.source < $1.source }
                return try Self.save(look, d, in: dir)
            }
            let links = try CrawlComparison.make(before: site(Look(mode: .respect), isAfter: false), after: site(Look(mode: .warn), isAfter: true))
            #expect(try CompareTests.paths(links, .brokenInternalLinks, .appeared) == ["/", "/link"] && links.summary.diff(.brokenInternalLinks).unknownBefore == 1)
            #expect(try CompareTests.paths(links, .client4xx, .appeared) == ["/gone"] && links.summary.diff(.client4xx).unknownBefore == 1)
            #expect(try CompareTests.paths(links, .newErrors) == ["/gone"])
            let titles = try CrawlComparison.make(before: site(Look(mode: .ignore), isAfter: false), after: site(Look(mode: .warn, hasRobots: true), isAfter: true))
            #expect(try CompareTests.paths(titles, .titleDuplicate, .fixed) == ["/t1", "/t2"] && titles.summary.diff(.titleDuplicate).unknownAfter == 2)
        }
    }

    /// Режим тот же, и закрытая страница та же: исправленное – исправлено. Сняли запрет – это видно, даже если robots.txt не загрузился у другого хоста.
    @Test func sameModeComparesAsBefore() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            func site(isAfter: Bool) throws -> URL {
                let look = Look(mode: .respect)
                return try Self.save(look, Self.linked(look, [.init("/gone") { if !isAfter { $0.status = 404 } }, .init("/t1") { $0.html.titles = ["Чай /t2 – каталог китайского чая с доставкой"] },
                                                              .init("/t2") { if isAfter { $0.html.titles = ["Улун – новый заголовок страницы каталога чая"] } }]), in: dir)
            }
            let same = try CrawlComparison.make(before: site(isAfter: false), after: site(isAfter: true))
            for (issue, pages) in [(IssueID.client4xx, ["/gone"]), (.brokenInternalLinks, ["/"]), (.titleDuplicate, ["/t1", "/t2"])] {
                #expect(try CompareTests.paths(same, issue, .fixed) == pages && same.summary.diff(issue).unknownText == nil, "\(issue)")
            }

            let closed = Look(mode: .respect), open = try StoreAnalyzerTests.save(Self.linked(Look(mode: .respect, hasRobots: false)), in: dir)
            for host in ["https://blog.e.com", "https://e.com"] {
                try Self.fail(open, host)
                let c = try CrawlComparison.make(before: Self.save(closed, Self.linked(closed), in: dir), after: open), isKnown = host != "https://e.com"
                #expect(try CompareTests.paths(c, .becameIndexable) == (isKnown ? ["/closed"] : []))
                #expect(c.summary.diff(.blockedByRobots) == .init(counts: isKnown ? [.fixed: 1] : [:], unknownAfter: isKnown ? 0 : 1))
            }
        }
    }
}
