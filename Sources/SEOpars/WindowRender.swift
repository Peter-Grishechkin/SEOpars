import AppKit
import SEOparsCore
import SwiftUI

/// `--render-window`: настоящее окно обхода – боковая панель, вкладки, инспектор – без показа и без выхода на передний план (P-432): снимок в PNG
/// и замеры. Окно создаётся, но на экран не выводится: загрузка строк, раскладка и прокрутка в нём те же.
///
/// Своя домашняя папка на время запуска: обходы пользователя не читаются и не меняются, сам файл обхода – тоже, открывается его копия. Настройки
/// домашняя папка не отделяет, поэтому только сборка из .build: у неё они свои (`SEOpars`, без идентификатора приложения), после снимка удаляются.
@MainActor
enum WindowRender {
    static let usage = """
    SEOpars --render-window <обход.seocrawl> <картинка.png> [обзор | страницы | мета | заголовки | ссылки | граф | редиректы | проблемы | сравнение]
                            [строка:<номер>] [инспектор:<вкладка>] [проверка:<id>] [по:<колонка>] [вниз] [цепочки]
                            [фильтр:<id>] [выбрать:<пункт списка>] [инспектор-ниже:<точек>] [тз] [sitemap]
                            [без-инспектора] [тёмная] [узкий] [замер] [без-проверок]
                            [до:<обход.seocrawl>] [ещё:<пункт списка>]… [выбор] – для вкладки «сравнение»

    """
    static let tabs: [(name: String, tab: CrawlTab)] = [("обзор", .overview), ("страницы", .pages), ("мета", .meta), ("заголовки", .headings),
                                                        ("ссылки", .links), ("граф", .graph), ("редиректы", .redirects), ("проблемы", .issues),
                                                        ("сравнение", .compare)]

    static func run(_ args: [String]) -> Int32 {
        guard args.count >= 2 else { return fail(usage) }
        guard Bundle.main.bundleIdentifier == nil else { return fail("Запускайте сборку из .build: собранное приложение изменило бы свои настройки\n") }
        guard let home = ProcessInfo.processInfo.environment["SEOPARS_RENDER_HOME"] else { return restart(args[0]) }
        let forgetSettings = { UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName) }
        forgetSettings()
        defer {
            forgetSettings()
            try? FileManager.default.removeItem(atPath: home)
        }
        func option(_ name: String) -> String? { args.dropFirst(2).first { $0.hasPrefix(name + ":") }.map { String($0.dropFirst(name.count + 1)) } }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: args.contains("тёмная") ? .darkAqua : .aqua)

        let model = AppModel()
        model.showInspector = !args.contains("без-инспектора")
        model.crawlTab = tabs.first { args.dropFirst(2).contains($0.name) }?.tab ?? .pages
        if let tab = InspectorTab.allCases.first(where: { $0.title == option("инспектор") }) { UserDefaults.standard.set(tab.rawValue, forKey: "inspectorTab") }
        model.issueToShow = option("проверка").flatMap(IssueID.init)
        model.pagesFilterToShow = option("фильтр").flatMap(PageFilter.init)
        let probe = Probe(model, size: NSSize(width: args.contains("узкий") ? 1100 : 1440, height: 900))
        let file = CrawlLibrary.defaultDirectory.appendingPathComponent(URL(fileURLWithPath: args[0]).lastPathComponent)

        model.open(file)
        guard probe.wait("обход открыт", { model.session != nil || model.errorMessage != nil }), let session = model.session else {
            return fail("Обход не открылся: \(model.errorMessage ?? "")\n")
        }
        let start = probe.opened
        func mark(_ name: String) { print(String(format: "%@: %.2f с, %@", name, ms(ContinuousClock.now - start) / 1000, memory())) }
        // На «Обзоре» и графе таблицы нет.
        if probe.main != nil, probe.wait("первая строка", probe.isSettled) { mark("первая строка, строк \(probe.main?.numberOfRows ?? 0)") }
        // Страницы уже показаны, проверки ещё считаются.
        if args.contains("без-проверок") { return probe.png().map { (try? $0.write(to: URL(fileURLWithPath: args[1]))) == nil ? 1 : 0 } ?? 1 }
        guard probe.wait("проверки посчитаны", { session.analysisIsFinal && session.overview != nil }) else { return fail("Проверки не посчитались\n") }
        mark("проверки готовы, страниц \(session.stats.crawled)")
        if model.crawlTab == .graph, session.summary?.graph != nil {
            if probe.wait("граф", { LinkGraphView.onScreen.layout != nil }) { mark("граф на экране") }
            if probe.wait("подсказки", { !LinkGraphView.onScreen.isBusy }) { mark("подсказки") }
        }
        probe.settle()
        if args.contains("тз") || args.contains("sitemap") {
            let png = args.contains("тз") ? Probe.png(of: BriefSheet(session: session).environment(model)) : Probe.png(of: SitemapSheet(session: session))
            return png.map { (try? $0.write(to: URL(fileURLWithPath: args[1]))) == nil ? 1 : 0 } ?? 1
        }
        if let item = option("выбрать") { probe.choose(item) }

        if let file = option("до") {
            // Вкладка уже показана: на ней приглашение, а не таблица.
            let start = ContinuousClock.now
            _ = probe.takeLongest()
            model.compare(.file(URL(fileURLWithPath: file)))
            guard probe.wait("сравнение", { probe.main != nil && probe.isSettled() }) else { return fail("Обходы не сравнились\n") }
            print(String(format: "сравнение на экране: %.2f с, окно не отвечало %.0f мс, %@", ms(ContinuousClock.now - start) / 1000, probe.takeLongest(), memory()))
            probe.settle()
            if args.contains("выбор") {
                let compare = CompareModel()
                compare.start(session, with: URL(fileURLWithPath: file), .init(rules: [URLRewriteRule(pattern: "^http://(.+)$", replacement: "https://$1")]))
                probe.wait("сравнение") { compare.result != nil }
                let png = Probe.png(of: CompareSheet(session: session, model: compare).environment(model))
                return png.map { (try? $0.write(to: URL(fileURLWithPath: args[1]))) == nil ? 1 : 0 } ?? 1
            }
            for item in args.dropFirst(2) where item.hasPrefix("ещё:") { probe.choose(String(item.dropFirst(4))) }
        }

        // До снимка: он сам занимает сотню мегабайт. На снимке тогда – то, чем кончился замер.
        if args.contains("замер") { if model.crawlTab == .graph { probe.measureGraph(session) } else { probe.measure(session) } }
        if let key = option("по") {
            probe.change { probe.main?.sortDescriptors = [NSSortDescriptor(key: key, ascending: !args.contains("вниз"))] }
        }
        if args.contains("цепочки") { probe.pick("Цепочки с canonical") }
        let row = Int(option("строка") ?? "0") ?? 0
        if let table = probe.main, row < table.numberOfRows {
            table.scrollRowToVisible(row)
            table.selectRowIndexes([row], byExtendingSelection: false)
            probe.settle()
            // Окно не активно, а снимок – как в активном.
            table.rowView(atRow: row, makeIfNecessary: false)?.isEmphasized = true
        }
        probe.settle()
        if let points = option("инспектор-ниже").flatMap(Double.init) { probe.scrollInspector(points) }
        if model.crawlTab == .graph, session.summary?.graph != nil { probe.waitForGraph() }
        guard let png = probe.png(), (try? png.write(to: URL(fileURLWithPath: args[1]))) != nil else { return fail("Снимок не получился\n") }
        return 0
    }

    private static func fail(_ text: String) -> Int32 {
        FileHandle.standardError.write(Data(text.utf8))
        return 1
    }

    /// Тот же процесс заново, с пустой домашней папкой и копией обхода в ней. До первого обращения к настройкам: потом папку уже не сменить.
    private static func restart(_ file: String) -> Int32 {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("seopars-render-\(UUID().uuidString)")
        let crawls = home.appendingPathComponent("Library/Application Support/SEOpars/Crawls")
        do {
            try FileManager.default.createDirectory(at: crawls, withIntermediateDirectories: true)
            for suffix in ["", "-wal"] where suffix.isEmpty || FileManager.default.fileExists(atPath: file + suffix) {
                try FileManager.default.copyItem(atPath: file + suffix, toPath: crawls.path + "/" + URL(fileURLWithPath: file).lastPathComponent + suffix)
            }
        } catch {
            return fail("Не скопировать обход: \(error)\n")
        }
        for name in ["HOME", "CFFIXED_USER_HOME", "SEOPARS_RENDER_HOME"] { setenv(name, home.path, 1) }
        var arguments = CommandLine.arguments.map { strdup($0) } + [nil]
        execv(Bundle.main.executablePath ?? CommandLine.arguments[0], &arguments)
        return fail("Не перезапуститься: \(String(cString: strerror(errno)))\n")
    }

    static func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

    /// phys_footprint, как «Память» в Мониторе активности.
    static func memory() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return String(format: "%.0f МБ, пик %.0f МБ", Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }

    /// Невидимое окно приложения.
    @MainActor final class Probe {
        let model: AppModel, window: NSWindow, host: NSView, opened: ContinuousClock.Instant
        private let clock = ContinuousClock()
        /// Самый долгий оборот цикла событий с прошлого `takeLongest`: столько окно не отвечало.
        private var longest = 0.0

        init(_ model: AppModel, size: NSSize) {
            self.model = model
            let view = NSHostingView(rootView: ContentView().environment(model).frame(minWidth: 1100, minHeight: 700))
            view.sceneBridgingOptions = .all
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
            window.contentView = view
            window.setContentSize(size)
            host = view.superview ?? view
            opened = clock.now
        }

        /// Ленивые таблицы окна: вкладки и инспектора.
        private var tables: [MenuTableView] {
            func find(_ v: NSView) -> [MenuTableView] { (v as? MenuTableView).map { [$0] } ?? v.subviews.flatMap(find) }
            return find(host)
        }
        /// Таблица вкладки. На «Обзоре» её нет, а у инспектора может быть своя: «Откуда» или «Куда».
        var main: MenuTableView? { tables.first { !["Откуда", "Куда"].contains($0.tableColumns.first?.title) } }

        func turn(_ seconds: Double = 0) {
            let t = clock.now
            // В приложении временные объекты освобождает цикл событий, здесь его нет.
            autoreleasepool {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                CATransaction.flush()
            }
            longest = max(longest, WindowRender.ms(clock.now - t) - seconds * 1000)
        }

        func takeLongest() -> Double {
            defer { longest = 0 }
            return longest
        }

        @discardableResult func wait(_ what: String, _ done: () -> Bool) -> Bool {
            let end = clock.now + .seconds(90)
            repeat { turn(0.001) } while !done() && clock.now < end
            if !done() { FileHandle.standardError.write(Data("Не дождались: \(what)\n".utf8)) }
            return done()
        }

        /// Прочитана ли строка: у непрочитанной в первой колонке «…».
        func isRead(_ table: NSTableView, _ row: Int) -> Bool {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? LazyCell else { return false }
            return cell.text != "…"
        }

        /// Списки всех таблиц показаны и видимые строки прочитаны.
        func isSettled() -> Bool {
            tables.allSatisfy { t in
                let rows = t.rows(in: t.visibleRect)
                return (t.shown?() ?? 0) > 0 && (rows.location..<rows.location + rows.length).allSatisfy { isRead(t, $0) }
            }
        }

        func settle() {
            turn(0.05)
            wait("таблицы прочитаны", isSettled)
            turn(0.05)
        }

        /// Действие, после которого таблица вкладки покажет новый список, и сколько это заняло.
        @discardableResult func change(_ body: () -> Void) -> Double {
            let table = main, before = table?.shown?() ?? 0, t = clock.now
            _ = takeLongest()
            body()
            wait("новый список") {
                guard let now = self.main else { return false }
                return (now !== table || now.shown?() ?? 0 > before) && self.isSettled()
            }
            return WindowRender.ms(clock.now - t)
        }

        /// Выбирает сегмент с этой подписью: «Цепочки с canonical».
        func pick(_ title: String) {
            func segments(_ v: NSView) -> [NSSegmentedControl] { (v as? NSSegmentedControl).map { [$0] } ?? v.subviews.flatMap(segments) }
            for control in segments(host) {
                guard let i = (0..<control.segmentCount).first(where: { control.label(forSegment: $0) == title }) else { continue }
                control.selectedSegment = i
                control.sendAction(control.action, to: control.target)
                return settle()
            }
            FileHandle.standardError.write(Data("Нет сегмента «\(title)»\n".utf8))
        }

        /// Выбирает пункт выпадающего списка: «Product · 3» в типах микроразметки.
        func choose(_ title: String) {
            func lists(_ v: NSView) -> [NSPopUpButton] { (v as? NSPopUpButton).map { [$0] } ?? v.subviews.flatMap(lists) }
            var found: (list: NSPopUpButton, item: Int)?
            wait("пункт «\(title)»") {
                for list in lists(host) {
                    list.menu?.update()
                    if let i = list.itemTitles.firstIndex(where: { $0.hasPrefix(title) }) { found = (list, i) }
                }
                return found != nil
            }
            guard let (list, item) = found else { return }
            change { list.menu?.performActionForItem(at: item) }
        }

        /// «Сводка» инспектора длиннее его высоты.
        func scrollInspector(_ points: Double) {
            func scrolls(_ v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrolls) }
            // Не таблица и не боковая панель; последняя – самая нижняя.
            guard let scroll = scrolls(host).last(where: { !($0.documentView is NSTableView) }), let content = scroll.documentView else { return }
            content.scroll(NSPoint(x: 0, y: points))
            turn(0.1)
        }

        /// Лист вне окна: в снимок окна он не попадает.
        static func png(of view: some View) -> Data? {
            let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            for _ in 0..<20 { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)); host.layoutSubtreeIfNeeded(); host.displayIfNeeded() }
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep.representation(using: .png, properties: [:])
        }

        func png() -> Data? {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep.representation(using: .png, properties: [:])
        }

        // MARK: Замеры

        /// Все вкладки, сортировка, фильтр, прокрутка и инспектор самой популярной страницы – с памятью всего процесса.
        func measure(_ session: CrawlSession) {
            func line(_ name: String, _ time: Double) {
                print(String(format: "  %@: %.0f мс, строк %d, окно не отвечало %.0f мс, %@", name, time, main?.numberOfRows ?? 0, takeLongest(), WindowRender.memory()))
            }
            model.crawlTab = .overview
            turn(0.2)
            line("обзор", change { model.crawlTab = .pages })
            for (name, tab) in [("мета-теги", CrawlTab.meta), ("заголовки", .headings), ("ссылки", .links), ("редиректы", .redirects)] {
                line("вкладка «\(name)»", change { model.crawlTab = tab })
            }
            for (name, tab) in [("страницы", CrawlTab.pages), ("мета", .meta), ("ссылки", .links)] {
                model.crawlTab = tab
                settle()
                for column in main?.tableColumns.filter({ !$0.isHidden && $0.sortDescriptorPrototype != nil }).prefix(8) ?? [] {
                    line("\(name), сортировка «\(column.title)»", change { main?.sortDescriptors = [NSSortDescriptor(key: column.sortDescriptorPrototype!.key!, ascending: false)] })
                }
            }
            for filter in [PageFilter.indexable, .orphans, .headingIssues] {
                model.crawlTab = .overview
                turn(0.1)
                line("фильтр «\(filter.title)»", change { model.showPages(filter) })
            }
            model.crawlTab = .overview
            turn(0.1)
            let issue = IssueID.allCases.max { session.summary?.count($0) ?? 0 < session.summary?.count($1) ?? 0 }!
            line("проверка «\(issue.rawValue)»", change { model.showIssue(issue) })

            model.crawlTab = .pages
            settle()
            change { main?.sortDescriptors = [NSSortDescriptor(key: "inlinks", ascending: false)] }
            UserDefaults.standard.set(InspectorTab.inlinks.rawValue, forKey: "inspectorTab")
            main?.selectRowIndexes([1], byExtendingSelection: false)
            settle()
            _ = takeLongest()
            // Прежняя страница остаётся в инспекторе, пока читается новая: ждать надо нового списка, а не прочитанных строк.
            func shown() -> Int { tables.first { $0.tableColumns.first?.title == "Откуда" }?.shown?() ?? 0 }
            let before = shown(), t = clock.now
            main?.selectRowIndexes([0], byExtendingSelection: false)
            wait("входящие") { shown() > before && self.isSettled() }
            line("инспектор: входящие самой популярной страницы", WindowRender.ms(clock.now - t))
            var anchors: Double?
            Task {
                if let reader = session.reader, let page = try? await reader.background({ try $0.order(sort: [ColumnSort(.inlinks, descending: true)]).first }) {
                    let start = clock.now
                    let found = try? await reader.background { try $0.anchors(to: page, top: 30).distinct }
                    anchors = WindowRender.ms(clock.now - start) + (found == nil ? .infinity : 0)
                }
            }
            wait("анкоры") { anchors != nil }
            line("  её анкоры", anchors ?? 0)
            scroll()
        }

        /// Граф и подсказки на экране; `old` – раскладка, вместо которой ждём новую.
        func waitForGraph(after old: UUID? = nil) {
            wait("граф") {
                let now = LinkGraphView.onScreen
                return now.layout != nil && now.layout != old && !now.isBusy
            }
            // Картинка связей рисуется следом.
            turn(0.2)
        }

        /// Вкладка «Граф»: время до графа и до подсказок, все страницы, новые пороги, уход и возвращение, кадры при перетаскивании.
        func measureGraph(_ session: CrawlSession) {
            func line(_ name: String, _ since: ContinuousClock.Instant) {
                print(String(format: "  %@: %.0f мс, окно не отвечало %.0f мс, %@", name, WindowRender.ms(clock.now - since), takeLongest(), WindowRender.memory()))
            }
            let limit = "graphLimit", defaults = UserDefaults.standard
            waitForGraph()
            let first = LinkGraphView.onScreen.layout
            defaults.set(300, forKey: limit)
            waitForGraph(after: first)
            model.crawlTab = .overview
            turn(1)
            _ = takeLongest()
            print("  другая вкладка: \(WindowRender.memory())")
            var t = clock.now
            model.crawlTab = .graph
            wait("прежний граф") { LinkGraphView.onScreen.layout != nil }
            line("вернулись, прежний граф", t)
            // Число страниц сменили, пока граф ещё читается: так же, как при первом открытии вкладки, – страницы, разделы, снимок.
            defaults.set(500, forKey: limit)
            let old = LinkGraphView.onScreen.layout
            wait("граф") { LinkGraphView.onScreen.layout != old }
            line("граф на 500 страниц вместе с чтением страниц и разделов", t)
            waitForGraph()

            for name in ["новые пороги, ссылки читаются заново: с вкладки уходили", "новые пороги, итоги по ссылкам в памяти"] {
                var thresholds = session.config.thresholds
                thresholds.fewInlinksMax += 1
                session.updateThresholds(thresholds)
                wait("пороги") { session.summary?.thresholds == thresholds }
                _ = takeLongest()
                t = clock.now
                turn(0.001)
                wait("подсказки") { !LinkGraphView.onScreen.isBusy }
                line(name + " – подсказки без самого анализа", t)
                turn(0.5)
            }
            frames("топ-500")

            let small = LinkGraphView.onScreen.layout
            t = clock.now
            defaults.set(GraphLayout.maxNodes, forKey: limit)
            wait("все страницы") { LinkGraphView.onScreen.layout != small }
            line("граф до 20 000 страниц", t)
            waitForGraph()
            frames("до 20 000")
            defaults.set(500, forKey: limit)
            waitForGraph(after: LinkGraphView.onScreen.layout)
        }

        /// Граф тянут мышью: события уходят вью самого окна, настоящая мышь не участвует.
        private func frames(_ name: String) {
            guard let content = window.contentView?.superview else { return }
            // Угол холста: там узлов нет, тянется весь граф.
            let from = NSPoint(x: 1100, y: host.bounds.height - 180)
            guard let view = content.hitTest(from) else { return }
            func send(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                   eventNumber: 0, clickCount: 1, pressure: 1)
            }
            var frames: [Double] = []
            if let down = send(.leftMouseDown, from) { view.mouseDown(with: down) }
            turn()
            for step in 1...120 {
                let t = clock.now
                if let e = send(.leftMouseDragged, NSPoint(x: from.x - CGFloat(step) * 3, y: from.y - CGFloat(step))) { view.mouseDragged(with: e) }
                turn()
                frames.append(WindowRender.ms(clock.now - t))
            }
            if let up = send(.leftMouseUp, NSPoint(x: from.x - 360, y: from.y - 120)) { view.mouseUp(with: up) }
            turn(0.3)
            let sorted = frames.sorted()
            print(String(format: "  кадр перетаскивания, %@: медиана %.1f мс, 95 %% – %.1f, худший %.1f, дольше 33 мс – %d из %d", name, sorted[60], sorted[114], sorted[119], frames.count { $0 > 33 }, frames.count))
        }

        /// Кадр – шаг прокрутки, раскладка и рисование в невидимом окне.
        private func scroll() {
            guard let table = main, let clip = table.enclosingScrollView?.contentView, table.numberOfRows > 0 else { return }
            let last = table.numberOfRows - 1, visible = max(1, table.rows(in: table.visibleRect).length)
            for (name, rows) in [("по экрану за кадр", visible), ("по 3 строки за кадр", 3)] {
                table.scrollRowToVisible(0)
                settle()
                let steps = min(200, max(1, last / rows - 1))
                var frames: [Double] = [], blank = 0
                for step in 1...steps {
                    let t = clock.now
                    clip.scroll(to: NSPoint(x: 0, y: CGFloat(step * rows) * table.rowHeight))
                    table.enclosingScrollView?.reflectScrolledClipView(clip)
                    turn()
                    frames.append(WindowRender.ms(clock.now - t))
                    let seen = table.rows(in: table.visibleRect)
                    if !(seen.location..<seen.location + seen.length).allSatisfy({ isRead(table, $0) }) { blank += 1 }
                    // Остаток кадра при 60 Гц: в нём приходят прочитанные строки.
                    if frames.last! < 16.7 { RunLoop.main.run(until: Date(timeIntervalSinceNow: (16.7 - frames.last!) / 1000)) }
                }
                let sorted = frames.sorted()
                print(String(format: "  прокрутка %@, кадров %d: медиана %.1f мс, 95 %% – %.1f, худший %.1f, дольше 33 мс – %d, с непрочитанными строками – %d", name, steps,
                             sorted[steps / 2], sorted[steps * 95 / 100], sorted[steps - 1], frames.count { $0 > 33 }, blank))
            }
        }
    }
}
