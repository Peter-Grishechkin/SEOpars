import Foundation
import Testing
@testable import SEOparsCore

/// Модель окна на файле обхода (P-432): открытие без результатов, продолжение, пороги, выход, файл только для чтения. Расширение, а не отдельный
/// набор: заглушка сети общая, тесты идут по очереди.
extension CrawlSessionTests {
    /// Копия обхода, поставленного на паузу, без результатов анализа – как после выхода посреди анализа или файл из CLI.
    @MainActor static func withoutResults(_ session: CrawlSession, _ name: String = "copy.seocrawl") throws -> URL {
        let file = try #require(session.fileURL), copy = file.deletingLastPathComponent().appendingPathComponent(name)
        try FileManager.default.copyItem(at: file, to: copy)
        let db = try SQLiteDB(path: copy.path, readOnly: false)
        try db.exec("DELETE FROM meta WHERE key = 'analysis'; DELETE FROM metrics; DELETE FROM issues; DELETE FROM redirects")
        try db.checkpoint()
        return copy
    }

    /// Страницы без проверок: то, что записал обходчик, индексируемость, canonical и sitemap – как после анализа, остальное отмечено как неизвестное.
    @Test func draftShowsPagesBeforeAnalysis() throws {
        try CrawlReaderTests.each(0..<12) { p, seed in
            let file = p.file.deletingLastPathComponent().appendingPathComponent("draft-\(seed).seocrawl")
            try FileManager.default.copyItem(at: p.file, to: file)
            let results = try CrawlResults.draft(of: file, thresholds: p.data.config.thresholds), draft = try CrawlReader(results)
            #expect(try results.isDraft && results.reopen().isDraft && draft.pageCount == p.data.pages.count)
            let rows = try draft.rows(draft.order())
            let expected = PageRow.build(p.data, p.analysis).map { r in
                var r = r
                (r.depth, r.inlinks, r.uniqueInlinks, r.outInternal, r.outExternal, r.issuesCount) = (-1, -1, -1, -1, -1, -1)
                (r.weight, r.weightRank, r.headingIssues) = (-1, .max, "")
                return r
            }
            #expect(rows == expected, "\(seed)")
            for f in [PageFilter.indexable, .inSitemap, .canonicalOther, .clientError, .blocked] { #expect(try draft.order(filter: f) == p.reader.order(filter: f), "\(seed) \(f)") }
            #expect(try draft.order(sort: [.init(.title, descending: true)]) == p.reader.order(sort: [.init(.title, descending: true)]))
            for i in [IssueID.titleMissing, .redirect3xx] { #expect(try draft.order(issue: i).isEmpty) }
            #expect(try draft.redirectOrder().isEmpty)
            #expect(try draft.links(LinkQuery(filter: .broken), limit: 1000) .rows == p.reader.links(LinkQuery(filter: .broken), limit: 1000).rows)
            if let id = rows.first?.id {
                let a = try #require(try draft.page(id)), b = try #require(try p.reader.page(id))
                #expect(a.page == b.page && a.incoming == b.incoming && a.outgoing == b.outgoing && a.canonicalURL == b.canonicalURL && a.redirects == b.redirects)
            }
            #expect(try draft.overview().stats == p.reader.overview().stats)
        }
    }

    /// Файл без результатов: сначала страницы, потом проверки, при следующем открытии – сразу готовые. Файл с результатами не пересчитывается.
    @Test @MainActor func openedCrawlShowsPagesThenResults() async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paused = try await Self.pausedCrawl(Self.config(), in: dir)
        let file = try Self.withoutResults(paused)

        let session = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        #expect(session.state == .paused && session.stats.queued == paused.stats.queued && session.canResume && !session.analysisIsFinal)
        var drafts = 0
        while !session.analysisIsFinal {
            if let r = session.reader, r.results.isDraft {
                drafts += 1
                #expect(session.summary == nil && r.pageCount == 6)
            }
            await Task.yield()
        }
        #expect(drafts > 0)
        await session.waitUntilIdle()
        try Self.checkMatchesFile(session)
        #expect(session.stats.crawled == 6 && session.stats.status2xx == 6)

        let written = try #require(try CrawlStore.open(at: file, readOnly: true).meta(AnalysisSummary.key))
        let again = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        await again.waitUntilIdle()
        #expect(again.revision == 1 && again.notSaved == nil)
        try Self.checkMatchesFile(again)
        #expect(try CrawlStore.open(at: file, readOnly: true).meta(AnalysisSummary.key) == written)
    }

    /// «Продолжить» сразу после открытия, пока проверок ещё нет: обходчик дождался их, ничего не потеряно и не запрошено дважды.
    @Test @MainActor func resumeRightAfterOpening() async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try Self.withoutResults(try await Self.pausedCrawl(Self.config(), in: dir))
        StubProtocol.log = []
        defer { StubProtocol.log = nil }
        let session = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        #expect(session.reader == nil)
        session.resume()
        #expect(session.isRunning && !session.canResume)
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.crawled == 33 && session.lastError == nil)
        try Self.checkMatchesFile(session)
        let log = StubProtocol.log ?? []
        #expect(Set(log).count == log.count && !log.contains("/") && !log.contains("/p5"))
    }

    /// «Пауза» раньше, чем обходчик успел начать: обход остаётся как был, и его можно продолжить.
    @Test @MainActor func pauseBeforeCrawlerStarts() async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try Self.withoutResults(try await Self.pausedCrawl(Self.config(), in: dir))
        StubProtocol.log = []
        defer { StubProtocol.log = nil }
        let session = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        session.resume()
        session.pause()
        #expect(session.state == .pausing)
        await session.waitUntilIdle()
        #expect(session.state == .paused && session.canResume && session.stats.crawled == 6 && StubProtocol.log == [])
        try Self.checkMatchesFile(session)
        session.resume()
        await session.waitUntilIdle()
        #expect(session.state == .finished && session.stats.crawled == 33)
        try Self.checkMatchesFile(session)
    }

    /// Старт → пауза → продолжить → закрыть → открыть → продолжить, а «вкладки» всё это время читают: страницы не потеряны, не задвоены, и каждый
    /// ответ целый – все id разные, строк столько же, сколько id.
    @Test @MainActor func crawlWithOpenTabs() async throws {
        Self.site()
        StubProtocol.log = []
        defer { StubProtocol.log = nil }
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var cfg = Self.config()
        (cfg.delayMs, cfg.concurrency) = (40, 2)
        func tabs(_ session: CrawlSession) -> Task<Int, any Error> {
            Task {
                var reads = 0, last = 0
                while !Task.isCancelled {
                    if let r = session.reader {
                        #expect(session.revision >= last)
                        last = session.revision
                        let n = try await Task.detached {
                            let ids = try r.order(sort: [.init(.title, descending: true)]), rows = try r.rows(ids)
                            #expect(Set(ids).count == ids.count && rows.map(\.id) == ids && ids.count == r.pageCount)
                            let links = try r.links(LinkQuery(filter: .internalLinks, sort: [.init(.target)]), limit: 5000)
                            #expect(links.rows.count == links.matched)
                            if let id = ids.first { #expect(try r.page(id) != nil) }
                            _ = try r.overview()
                            return ids.count
                        }.value
                        if n > 0 { reads += 1 }
                    }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return reads
            }
        }
        func waitFor(_ pages: Int, _ s: CrawlSession) async throws {
            for _ in 0..<1000 where s.stats.crawled < pages { try await Task.sleep(for: .milliseconds(5)) }
            #expect(s.stats.crawled >= pages)
        }

        let first = CrawlSession(config: cfg, protocolClasses: [StubProtocol.self])
        first.analysisInterval = .milliseconds(20)
        let reading = tabs(first)
        try await first.start(in: dir)
        try await waitFor(4, first)
        first.pause()
        await first.waitUntilIdle()
        try Self.checkMatchesFile(first)
        let atPause = first.stats.crawled
        first.resume()
        try await waitFor(atPause + 3, first)
        await first.prepareForQuit()
        reading.cancel()
        #expect(try await reading.value > 1)
        let file = try #require(first.fileURL), closed = first.stats.crawled
        #expect(first.state == .paused && closed < 33)

        let second = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        let readingAgain = tabs(second)
        await second.waitUntilIdle()
        #expect(second.stats.crawled == closed && second.canResume)
        try Self.checkMatchesFile(second)
        second.resume()
        await second.waitUntilIdle()
        readingAgain.cancel()
        _ = try await readingAgain.value
        #expect(second.state == .finished && second.stats.crawled == 33 && second.stats.queued == 0)
        try Self.checkMatchesFile(second)
        #expect(Set(second.data.pages.map(\.url)).count == 33)
        // robots.txt после повторного открытия загружается заново, остальное – по разу.
        let log = (StubProtocol.log ?? []).filter { $0 != "/robots.txt" }
        #expect(Set(log).count == log.count)
        #expect(second.messages.allSatisfy { !$0.hasPrefix("Не удалось") })
    }

    /// Новые пороги пересчитываются без обхода, сохраняются в файл, и при открытии результаты уже по ним.
    @Test @MainActor func thresholdsRecalculate() async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = CrawlSession(config: Self.config(), protocolClasses: [StubProtocol.self])
        try await session.start(in: dir)
        await session.waitUntilIdle()
        #expect(session.summary?.count(.titleTooShort) == 31)
        StubProtocol.log = []
        defer { StubProtocol.log = nil }
        var t = session.config.thresholds
        // Два изменения подряд: показаны и сохранены последние.
        for min in [9, 1] {
            t.titleMin = min
            session.updateThresholds(t)
        }
        await session.waitUntilIdle()
        #expect(session.summary?.count(.titleTooShort) == 0 && session.summary?.thresholds == t && session.notSaved == nil)
        try Self.checkMatchesFile(session)
        let revision = session.revision
        session.updateThresholds(t)
        await session.waitUntilIdle()
        #expect(session.revision == revision && StubProtocol.log == [])

        let reopened = try await CrawlSession.open(try #require(session.fileURL), protocolClasses: [StubProtocol.self])
        await reopened.waitUntilIdle()
        #expect(reopened.revision == 1 && reopened.summary?.count(.titleTooShort) == 0)
    }

    /// Выход сразу после «Паузы»: запись результатов либо закончена, либо не начата, а сам файл – полный и без -wal (P-7).
    @Test(arguments: [0, 1, 2, 3, 5, 8, 13, 21]) @MainActor func quitDuringAnalysis(_ delay: Int) async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let copyDir = dir.appendingPathComponent("копия", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)
        let file = try Self.withoutResults(try await Self.pausedCrawl(Self.config(), in: dir))
        let session = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        try await Task.sleep(for: .milliseconds(delay))
        await session.prepareForQuit()
        let copy = try Self.copyAlone(session, to: copyDir)
        #expect(try CrawlStore.open(at: copy, readOnly: true).load().pages.count == 6)
        if let saved = try CrawlResults.saved(in: copy) {
            let data = CrawlData(stored: try CrawlStore.open(at: copy, readOnly: true).load())
            #expect(try saved.differences(from: CrawlAnalyzer.analyze(data), data) == [])
        }
        #expect(try V1File.schema(copy).filter { $0.contains("_new") } == [])
    }

    /// Файл или папка только для чтения: обход открывается целиком, проверки – во временной базе, продолжить нельзя, причина названа, файл не меняется.
    @Test(arguments: [true, false]) @MainActor func readOnlyCrawlOpens(_ wholeDirectory: Bool) async throws {
        Self.site()
        let dir = try StoreFormatTests.temporaryDirectory(), manager = FileManager.default
        defer { try? manager.removeItem(at: dir) }
        let paused = try await Self.pausedCrawl(Self.config(), in: dir)
        let locked = dir.appendingPathComponent("архив", isDirectory: true)
        try manager.createDirectory(at: locked, withIntermediateDirectories: true)
        let file = locked.appendingPathComponent("a.seocrawl")
        try manager.moveItem(at: try Self.withoutResults(paused), to: file)
        if wholeDirectory { try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path) }
        else { try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path) }
        defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let before = try Data(contentsOf: file)

        let session = try await CrawlSession.open(file, protocolClasses: [StubProtocol.self])
        await session.waitUntilIdle()
        #expect(session.readOnlyReason?.isEmpty == false && !session.canResume && session.stats.queued > 0)
        #expect(session.analysisIsFinal && session.notSaved != nil && session.reader?.pageCount == 6)
        #expect(try session.reader?.results.differences(from: session.analysis, session.data) == [])
        var t = session.config.thresholds
        t.titleMin = 1
        session.updateThresholds(t)
        await session.waitUntilIdle()
        #expect(session.summary?.count(.titleTooShort) == 0 && session.messages.isEmpty)
        // Окно читает до последнего: выход не должен отнять у него временную базу – ни у открытых соединений, ни у новых.
        let reader = try #require(session.reader), order = try reader.order(sort: [.init(.inlinks, descending: true)])
        await session.prepareForQuit()
        #expect(try Data(contentsOf: file) == before)
        #expect(try reader.rows(order).count == 6 && reader.order(sort: [.init(.uniqueInlinks, descending: true)]).count == 6)
        #expect(try reader.links(LinkQuery(filter: .internalLinks), limit: 10).rows.count == 10 && reader.overview().content == 6)
        guard case .loaded = await session.loadSource("http://stub.test/") else {
            Issue.record("исходный код не загрузился")
            return
        }
    }

    /// Временные базы прошлых запусков удаляются, а базы живых процессов, своего и чужих, и посторонние файлы – нет.
    @Test func leftoversOfDeadProcessesAreRemoved() throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let kept = ["seopars-results-\(getpid())-A.sqlite", "seopars-results-1-A.sqlite", "seopars-results-A.sqlite", "seopars-analysis-A.sqlite", "другой-\(gone.processIdentifier)-A"]
        for name in kept + ["seopars-results-\(gone.processIdentifier)-A.sqlite"] { try Data().write(to: dir.appendingPathComponent(name)) }
        TemporaryFile.removeLeftovers(in: dir)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path).map(\.precomposedStringWithCanonicalMapping)) == Set(kept.map(\.precomposedStringWithCanonicalMapping)))
    }

    /// Отменённый анализ останавливается, а результаты в файле остаются прежними.
    @Test func cancelledAnalysisChangesNothing() async throws {
        let dir = try StoreFormatTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try StoreAnalyzerTests.save(CrawlReaderTests.crawl(2), in: dir)
        let old = try StoreAnalyzer.analyze(file).summary
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try StoreAnalyzer.analyze(file, fresh: true)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try CrawlResults.saved(in: file)?.summary == old)
    }
}
