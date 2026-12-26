import Foundation
import SQLite3
import Testing
@testable import SEOparsCore

/// Правила, которые раньше были записаны в нескольких местах (P-747-49): текст ошибки, порядок проверок, «обход не закончен», папка выгрузки.
@Suite struct SharedRulesTests {
    /// Свой текст ошибки виден как есть и через `localizedDescription` – так её показывают и окно, и CLI.
    @Test func storeErrorText() {
        let error: any Error = StoreError(description: "Файл не найден: a.seocrawl")
        #expect(error.localizedDescription == "Файл не найден: a.seocrawl" && "\(error)" == "Файл не найден: a.seocrawl")
    }

    /// Настройки в файле испорчены: названы файл и причина, а не «данные в неверном формате».
    @Test func brokenConfigNamesFile() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: CrawlConfig())
            try store.setMeta("config", Data(#"{"delayMs":"много"}"#.utf8))
            let error = #expect(throws: StoreError.self) { try store.config() }
            #expect(error.map { $0.description.contains("a.seocrawl не читаются") && $0.description.contains("delayMs") } == true, "\(error?.description ?? "")")
        }
    }

    @Test func foundIssuesAreOrdered() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let s = try StoreAnalyzer.analyze(StoreAnalyzerTests.save(CrawlReaderTests.crawl(2), in: dir)).summary, found = s.found
            #expect(Set(found) == Set(IssueID.allCases.filter { s.count($0) > 0 }) && Set(found.map(\.severity)).count == 3)
            #expect(zip(found, found.dropFirst()).allSatisfy { a, b in a.severity < b.severity || (a.severity == b.severity && s.count(a) >= s.count(b)) })
        }
    }

    @Test func exportCreatesFolder() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let out = dir.appendingPathComponent("нет/такой/папки"), file = try StoreAnalyzerTests.save(CompareTests.before, in: dir)
            try CrawlExport(CrawlReader(StoreAnalyzer.analyze(file, preliminary: true))).writeAll(to: out)
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).count == CrawlExport.Table.allCases.count)
        }
    }

    /// Отказы сайта считаются одинаково, в каком бы порядке ни шли страницы: при обходе – как ответили, в файле – по id.
    @Test func refusalsDoNotDependOnOrder() {
        let pages = (1...5).map { i in
            var p = PageRecord(id: Int32(i), url: "https://e.com/always\(i)/a", state: .fetched)
            p.statusCode = 429
            return p
        }
        func tally(_ pages: [PageRecord]) -> RefusalTally { pages.reduce(into: RefusalTally()) { $0.add($1) } }
        #expect(tally(pages) == tally(pages.reversed()) && tally(pages).total == 5 && tally(pages).sections.count == 3)
    }

    // MARK: «Обход не закончен»

    /// Что скажут о файле ТЗ, sitemap и сравнение.
    static func texts(_ file: URL) throws -> [String] {
        let export = CrawlExport(try CrawlReader(StoreAnalyzer.analyze(file, preliminary: true)))
        return [try export.brief([.titleMissing]), try export.sitemapPlan().warnings.joined(separator: "\n"), try CrawlComparison.make(before: file, after: file).summary.notes.joined(separator: "\n")]
    }

    /// Очередь пуста, а отметки о завершении нет: приложение упало или обход встал на паузу, когда обойдено было уже всё. Обход закончен.
    @Test(arguments: [CrawlState.running, .pausing, .preparing, .paused]) func crawlCutAtTheEndIsFinished(_ state: CrawlState) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            let file = try StoreAnalyzerTests.save(CompareTests.before, in: dir), store = try CrawlStore.open(at: file)
            try store.saveState(state)
            #expect(try store.unfinishedQueue() == nil && CrawlStore.summary(at: file)?.state == .finished)
            #expect(try Self.texts(file).allSatisfy { !$0.contains("не закончен") && !$0.contains("не начат") && !$0.contains("Предварительно") })
            // Остался хоть один адрес – не закончен.
            try store.write(StoreWrite(newURLs: [URLEntry(id: 900, url: "https://e.com/later")], queueAdd: [QueueItem(id: 900, depth: 1, priority: 1, seq: 1)]))
            #expect(try store.unfinishedQueue() == 1 && CrawlStore.summary(at: file)?.state == (state == .paused ? .paused : .interrupted))
            #expect(try Self.texts(file).allSatisfy { $0.contains("не закончен") && $0.contains("в очереди 1") })
        }
    }

    @Test(arguments: [CrawlState.idle, .preparing, .pausing, .paused]) func crawlWithoutStartIsNotStarted(_ state: CrawlState) throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            var cfg = CrawlConfig()
            cfg.startURL = "https://e.com/"
            let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: cfg)
            try store.saveState(state)
            #expect(try store.unfinishedQueue() == 0 && CrawlStore.summary(at: store.fileURL)?.state == (state == .paused ? .paused : .interrupted))
            let texts = try Self.texts(store.fileURL)
            #expect(texts[0].contains("**Обход не начат: страниц нет.**") && texts[1].hasPrefix("Обход не начат: страниц нет.") && texts[2].contains("Обход «до» не начат: страниц нет."), "\(texts)")
            #expect(texts.allSatisfy { !$0.contains("в очереди 0") })
        }
    }

    /// Сайт в ТЗ не начатого обхода – из настроек, а «Проблем не найдено» в нём нет: ничего не проверялось.
    @Test func briefOfUnstartedCrawl() throws {
        try StoreAnalyzerTests.inTemporaryDirectory { dir in
            func brief(_ name: String, _ change: (inout CrawlConfig) -> Void) throws -> String {
                var cfg = CrawlConfig()
                change(&cfg)
                let store = try CrawlStore.create(at: dir.appendingPathComponent(name), config: cfg)
                return try CrawlExport(CrawlReader(StoreAnalyzer.analyze(store.fileURL, preliminary: true))).brief([.titleMissing])
            }
            let spider = try brief("a.seocrawl") { $0.startURL = "чай.рф/улун" }, list = try brief("b.seocrawl") { ($0.mode, $0.listURLs) = (.list, ["https://e.com/a", "https://e.com/b"]) }
            #expect(spider.hasPrefix("# ТЗ для сайта чай.рф\n") && spider.contains("- Сайт: \(BriefText.link("https://чай.рф/улун"))\n"), "\(spider)")
            #expect(list.hasPrefix("# ТЗ для сайта e.com\n") && list.contains("- Список адресов: 2\n"), "\(list)")
            #expect([spider, list].allSatisfy { $0.contains("**Обход не начат: страниц нет.**") && !$0.contains("Проблем не найдено") && !$0.contains("[]()") })
        }
    }
}

/// Проверяет файл обхода после каждой записанной транзакции – в том виде, в каком он остался бы, если бы приложение упало сразу после неё.
private final class CommitCheck: @unchecked Sendable {
    let file: URL, total: Int
    private(set) var problems: [String] = [], partial = 0, retried = false

    /// `total` – сколько всего страниц у обхода.
    init(_ store: CrawlStore, total: Int) {
        (file, self.total) = (store.fileURL, total)
        sqlite3_wal_hook(store.db.handle, { check, _, _, _ in
            Unmanaged<CommitCheck>.fromOpaque(check!).takeUnretainedValue().check()
            return SQLITE_OK
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func check() {
        do {
            let store = try CrawlStore.open(at: file, readOnly: true), s = try store.load()
            let pages = Set(s.pages.map(\.id)), queue = Set(s.queue.map(\.id)).subtracting(pages), known = pages.union(queue)
            guard let start = s.startId else {
                if !known.isEmpty { problems.append("страницы или очередь раньше стартового адреса") }
                return
            }
            let found = Set(s.links.filter { !$0.external && $0.target != $0.source }.map(\.target)).union(s.sitemapIds).union([start])
            if !found.isSubset(of: known) { problems.append("найдены, но их нет ни среди страниц, ни в очереди: \(found.subtracting(known).sorted().map { s.urls[Int($0)] })") }
            if !pages.isSuperset(of: s.links.map(\.source)) { problems.append("ссылки без своей страницы") }
            if !pages.isEmpty, !queue.isEmpty { partial += 1 }
            if try store.unfinishedQueue() == nil, pages.count != total { problems.append("закончен, а страниц \(pages.count) из \(total)") }
        } catch { problems.append("\(error)") }
    }
}

/// Рядом с остальными обходами на заглушке сети: у неё общее состояние, и её тесты идут по одному.
extension CrawlSessionTests {
    static func sitemap(_ paths: [String]) -> (Int, [String: String], String) {
        (200, ["Content-Type": "application/xml"], "<urlset>" + paths.map { "<url><loc>http://stub.test\($0)</loc></url>" }.joined() + "</urlset>")
    }

    /// На этом держится `unfinishedQueue()`: какую бы транзакцию ни записали последней, каждый найденный адрес – страница или в очереди. Ссылки, картинки-ссылки,
    /// редирект, адреса из sitemap (они во второй очереди) и повтор после 429; чужой сайт в очередь не попадает.
    @Test func everyCommitKeepsFoundAddresses() async throws {
        Self.site()
        StubProtocol.routes["/"]?.2 += "<a href=\"/pic\"><img src=\"/i.png\" alt=\"Чай\"></a><a href=\"http://other.test/\">Чужой</a>"
        StubProtocol.routes["/sitemap.xml"] = Self.sitemap(["/p1", "/orphan1", "/orphan2"])
        for path in ["/pic", "/orphan1", "/orphan2"] { StubProtocol.routes[path] = (200, ["Content-Type": "text/html"], "<title>\(path)</title><a href=\"/from\(path)\">Дальше</a>") }
        (StubProtocol.rateLimited, StubProtocol.hits) = (["/p7": 1, "/orphan1": 1], [:])
        defer { (StubProtocol.rateLimited, StubProtocol.hits) = ([:], [:]) }
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = Self.config()
        (cfg.delayMs, cfg.concurrency) = (10, 3)
        let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: cfg)
        // 33 страницы сайта, /pic, две сироты и по ссылке с каждой из трёх.
        let check = CommitCheck(store, total: 39), crawler = Crawler(config: cfg, store: store, protocolClasses: [StubProtocol.self])
        await crawler.start()
        // Записывать чаще, чем раз в 400 мс: больше разных состояний файла.
        let flushes = Task { while !Task.isCancelled { await crawler.flush(); try? await Task.sleep(for: .milliseconds(5)) } }
        await crawler.waitUntilIdle()
        flushes.cancel()
        await flushes.value
        #expect(check.problems == [] && check.partial > 5, "\(check.partial)")
        #expect(try store.state() == .finished && store.unfinishedQueue() == nil && store.ids("pages").count == 39)
    }

    /// Приложение закрыли, пока читался sitemap: из двух файлов прочитан один, страниц и очереди ещё нет. «Продолжить» начинает с подготовки и доходит до конца (P-747-54).
    @Test @MainActor func crawlCutWhileReadingSitemapContinues() async throws {
        Self.site()
        StubProtocol.routes["/sitemap.xml"] = (200, ["Content-Type": "application/xml"],
                                               "<sitemapindex><sitemap><loc>http://stub.test/s1.xml</loc></sitemap><sitemap><loc>http://stub.test/s2.xml</loc></sitemap></sitemapindex>")
        StubProtocol.routes["/s1.xml"] = Self.sitemap(["/p1", "/orphan1"])
        StubProtocol.routes["/s2.xml"] = Self.sitemap(["/orphan2"])
        for path in ["/orphan1", "/orphan2"] { StubProtocol.routes[path] = (200, ["Content-Type": "text/html"], "<title>\(path)</title>") }
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = (path: "/s2.xml", reached: DispatchSemaphore(value: 0), open: DispatchSemaphore(value: 0))
        StubProtocol.gate = gate
        defer { StubProtocol.gate = nil }
        let session = CrawlSession(config: Self.config(), protocolClasses: [StubProtocol.self])
        try await session.start(in: dir)
        let reached = await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: gate.reached.wait(timeout: .now() + 30) == .success) }
        }
        #expect(reached)
        // Выход ставит обход на паузу – прочитанное записывается – и дальше пяти секунд не ждёт. Копия файла – то, что от обхода осталось.
        await session.crawler?.pause()
        let file = try #require(session.fileURL), cut = dir.appendingPathComponent("cut.seocrawl")
        for suffix in ["", "-wal"] { try FileManager.default.copyItem(atPath: file.path + suffix, toPath: cut.path + suffix) }
        StubProtocol.gate = nil
        gate.open.signal()
        await session.waitUntilIdle()

        let store = try CrawlStore.open(at: cut, readOnly: true)
        #expect(try store.state() == .pausing && store.startId() == nil && store.ids("sitemap").count == 2 && store.unfinishedQueue() == 0)
        let again = try await CrawlSession.open(cut, protocolClasses: [StubProtocol.self])
        await again.waitUntilIdle()
        #expect(again.state == .interrupted && again.canResume && again.unfinishedQueue == 0 && again.stats.crawled == 0)
        StubProtocol.log = []
        defer { StubProtocol.log = nil }
        again.resume()
        await again.waitUntilIdle()
        #expect(again.state == .finished && again.stats.crawled == 35 && !again.canResume && again.unfinishedQueue == nil && again.lastError == nil)
        try Self.checkMatchesFile(again)
        #expect(again.data.sitemapIds.count == 3)
        // Второй файл в момент выхода загружался: он не прочитан, а индекс и первый – прочитаны (P-747-61).
        #expect(StubProtocol.log?.filter { $0.hasSuffix(".xml") } == ["/s2.xml"])
    }

    /// Файл создан, а обход не начался. Нет значения заголовка – «Продолжить» остаётся, появилось – обход идёт.
    @Test @MainActor func unstartedCrawlWaitsForHeader() async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = Self.config()
        cfg.customHeaders = [CustomHeader(name: "X-Token")]
        let file = dir.appendingPathComponent("a.seocrawl"), vault = MemoryVault()
        _ = try CrawlStore.create(at: file, config: cfg)
        let session = try await CrawlSession.open(file, headerVault: vault, protocolClasses: [StubProtocol.self])
        #expect(session.state == .interrupted && session.canResume)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .paused && session.lastError?.contains("X-Token") == true && session.canResume)
        try vault.save("1", site: "stub.test", name: "X-Token")
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.crawled == 33 && !session.canResume)
    }

    /// Стартовый адрес есть, а обходить нечего (так заканчивается P-747-53): обход завершён, и «Продолжить» по кругу не предлагается – ни сразу, ни после открытия.
    @Test(arguments: [CrawlState.finished, .running, .paused]) @MainActor func crawlWithoutPagesIsNotResumed(_ state: CrawlState) async throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try CrawlStore.create(at: dir.appendingPathComponent("a.seocrawl"), config: Self.config())
        try store.write(StoreWrite(newURLs: [URLEntry(id: 0, url: "http://stub.test/blog")], meta: ["startId": Data("0".utf8), "state": Data(state.rawValue.utf8)]))
        let session = try await CrawlSession.open(store.fileURL, protocolClasses: [StubProtocol.self])
        await session.waitUntilIdle()
        #expect(session.state == .finished && !session.canResume && session.unfinishedQueue == nil)
    }

    /// Не начатый обход, у которого после подготовки обходить нечего: заканчивается с одного раза.
    @Test @MainActor func unstartedCrawlWithNothingToCrawlEnds() async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = Self.config()
        (cfg.startURL, cfg.scope) = ("http://stub.test/blog", .subfolder)
        let file = dir.appendingPathComponent("a.seocrawl")
        _ = try CrawlStore.create(at: file, config: cfg)
        let session = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        #expect(session.canResume)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && !session.canResume)
        let again = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        #expect(again.state == .finished && !again.canResume)
        await again.waitUntilIdle()
    }

    /// Упали, когда всё уже обойдено: в окне «Завершён», продолжать нечего.
    @Test @MainActor func crawlCutAfterLastPageOpensFinished() async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(), protocolClasses: [StubProtocol.self])
        try await session.start(in: dir)
        await session.waitUntilIdle()
        let file = try #require(session.fileURL)
        try CrawlStore.open(at: file).saveState(.running)
        let again = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        await again.waitUntilIdle()
        #expect(again.state == .finished && !again.canResume && again.stats.crawled == 33)
        #expect(CrawlLibrary.list(in: dir).map(\.state) == [.finished])
    }
}
