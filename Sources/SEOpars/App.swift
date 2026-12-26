import AppKit
import Combine
import SEOparsCore
import Sparkle
import SwiftUI

@main
struct SEOparsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        // Проверка вида графа без окна и без вывода на передний план (P-18):
        // SEOpars --render-graph <обход.seocrawl> <картинка.png> [страниц]
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-graph") { exit(GraphRender.run(Array(args[(i + 1)...]))) }
        // Всё окно обхода – так же (P-432): SEOpars --render-window <обход.seocrawl> <картинка.png> [вкладка] [замер]
        if let i = args.firstIndex(of: "--render-window") { exit(WindowRender.run(Array(args[(i + 1)...]))) }
    }

    var body: some Scene {
        Window("SEOpars", id: "main") {
            ContentView()
                .environment(delegate.app)
                .frame(minWidth: 1100, minHeight: 700)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                if let updater = delegate.updater?.updater {
                    CheckForUpdatesButton(updater: updater)
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Новый обход") { delegate.app.newCrawl() }
                    .keyboardShortcut("n")
                Button("Открыть файл обхода…") { delegate.app.openWithPanel() }
                    .keyboardShortcut("o")
            }
            // Системное подменю «Найти» с ⌘F и ⌘E здесь не работает: таблицы не текстовые. Вместо него – поиск по таблице.
            CommandGroup(replacing: .textEditing) {
                Button("Найти в таблице") { delegate.app.searchFocusRequest += 1 }
                    .keyboardShortcut("f")
                    .disabled(!delegate.app.crawlTabHasSearch)
            }
            CommandGroup(replacing: .importExport) {
                Button("Экспорт таблицы…") { delegate.app.exportTableRequest += 1 }
                    .keyboardShortcut("e")
                    .disabled(delegate.app.exportButtons.isEmpty || delegate.app.session?.summary == nil)
            }
            CommandGroup(before: .toolbar) {
                ForEach(Array(CrawlTab.allCases.enumerated()), id: \.element) { i, t in
                    Button(t.title) { delegate.app.crawlTab = t }
                        .keyboardShortcut(KeyEquivalent(Character(String(i + 1))))
                        .disabled(delegate.app.session == nil)
                }
                Divider()
                Button(delegate.app.showInspector ? "Скрыть инспектор" : "Показать инспектор") { delegate.app.showInspector.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .disabled(delegate.app.session == nil)
                Divider()
            }
            CommandMenu("Обход") {
                let s = delegate.app.session
                Button("Пауза") { s?.pause() }
                    .disabled(!(s?.isRunning ?? false) || s?.state == .pausing)
                Button("Продолжить") { s?.resume() }
                    .disabled(!(s?.canResume ?? false) || (s?.isRunning ?? false))
                Button("Остановить") { s?.stop() }
                    .keyboardShortcut(".")
                    .disabled(!(s?.isRunning ?? false))
            }
            CommandGroup(replacing: .help) {
                Button("Telegram-канал автора") { NSWorkspace.shared.open(URL(string: "https://t.me/seo_and_sem")!) }
            }
        }
    }
}

/// Выход из приложения ждёт, пока обход встанет на паузу и данные лягут в сам файл обхода (P-7), – и у обхода, который уже закрыли, но он ещё пишет.
/// Вызывать `terminate` из блока главной очереди нельзя: `.terminateLater` ждал бы в нём ответа, который придёт через ту же очередь. Sparkle 2.10.1 так
/// не делает: он просит выйти событием из своего процесса, как «Завершить» в Dock (проверено 2026-12-25, P-747-55).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app = AppModel()
    /// Обновления через Sparkle (P-634): лента appcast.xml из репозитория, архив подписан ключом EdDSA.
    /// Без SUFeedURL в Info.plist (запуск не из .app, например swift run) обновлений нет.
    let updater: SPUStandardUpdaterController? = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") == nil
        ? nil
        : SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let sessions = app.unfinishedSessions
        if sessions.isEmpty, app.trashing.isEmpty { return .terminateNow }
        Task {
            for s in sessions { await s.prepareForQuit() }
            // Начатое удаление доходит до конца, а если обходчик так и не встал (сервер молчит), не начинается: обход останется в списке.
            for (url, task) in app.trashing where !sessions.contains(where: { $0.fileURL == url && $0.isRunning }) { await task.value }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Последним: пока ждали обход, настройки могли ещё поменять.
    func applicationWillTerminate(_ notification: Notification) { app.drafts.saveNow() }
}

/// Пункт «Проверить обновления…» в меню SEOpars; неактивен, пока Sparkle занят проверкой или установкой.
private struct CheckForUpdatesButton: View {
    let updater: SPUUpdater
    @StateObject private var state: UpdaterState

    init(updater: SPUUpdater) {
        self.updater = updater
        _state = StateObject(wrappedValue: UpdaterState(updater: updater))
    }

    var body: some View {
        Button("Проверить обновления…") { updater.checkForUpdates() }
            .disabled(!state.canCheckForUpdates)
    }
}

@MainActor
private final class UpdaterState: ObservableObject {
    @Published var canCheckForUpdates = false

    init(updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
    }
}

/// Состояние приложения: список обходов, текущий обход, черновик настроек нового обхода.
@MainActor
@Observable
final class AppModel {
    private(set) var library: [CrawlStore.Summary] = []
    /// Закрытые обходы, которые ещё встают на паузу или дописывают результаты проверок.
    private var closed: [CrawlSession] = []
    var unfinishedSessions: [CrawlSession] { closed + (session.map { [$0] } ?? []) }
    var session: CrawlSession?
    var selectedFile: URL?
    /// Файл, который сейчас открывается. Выбрали другой – этот уже не нужен.
    private var opening: Task<Void, Never>?
    private var starting: Task<Void, Never>?
    private var libraryTask: Task<Void, Never>?
    /// Обходы, которые удаляются: ждут обходчика и записи. До конца они в списке, но не открываются.
    private(set) var trashing: [URL: Task<Void, Never>] = [:]
    let drafts = DraftStore()
    var draft: CrawlConfig {
        didSet { drafts.save(draft) }
    }
    /// Значения заголовков и пароль, введённые в настройках нового обхода: id заголовка или `passwordField` → значение. Только в памяти и только до «Старта»,
    /// тогда они ложатся в Связку ключей (P-23). В `draft`, который пишется в настройки приложения, – одни имена.
    var headerValues: [UUID: String] = [:]
    var errorMessage: String?

    // Навигация по окну обхода (P-730): её меняют «Обзор», меню и горячие клавиши.
    var crawlTab: CrawlTab = CrawlTab(rawValue: UserDefaults.standard.string(forKey: "crawlTab") ?? "") ?? .pages {
        didSet { UserDefaults.standard.set(crawlTab.rawValue, forKey: "crawlTab") }
    }
    var showInspector = UserDefaults.standard.object(forKey: "showInspector") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showInspector, forKey: "showInspector") }
    }
    /// Проверка, которую «Проблемы» выберут при открытии; вкладка сбрасывает запрос, когда его выполнит.
    var issueToShow: IssueID?
    /// Фильтр, который «Страницы» поставят при открытии.
    var pagesFilterToShow: PageFilter?
    /// Счётчики запросов из меню: видимая таблица ловит изменение и ставит фокус в поиск или выгружает себя.
    var searchFocusRequest = 0
    var exportTableRequest = 0
    /// Кнопки «Экспорт таблицы» на экране: пока их нет, выгружать нечего и пункт меню неактивен.
    var exportButtons: Set<UUID> = []

    /// Вкладки, где есть поле поиска.
    var crawlTabHasSearch: Bool { session != nil && [.pages, .meta, .headings, .links].contains(crawlTab) }

    func showIssue(_ id: IssueID) {
        issueToShow = id
        crawlTab = .issues
    }

    func showPages(_ filter: PageFilter) {
        pagesFilterToShow = filter
        crawlTab = .pages
    }

    init() {
        draft = drafts.load()
        refreshLibrary()
        Task.detached(priority: .background) { CrawlResults.removeLeftovers() }
        // open -a SEOpars --args --start https://example.ru/  — сразу начать обход.
        let args = CommandLine.arguments
        // Настройки берутся из черновика, но сам черновик не меняется.
        if let i = args.firstIndex(of: "--start"), i + 1 < args.count {
            var cfg = draft
            cfg.mode = .spider
            cfg.startURL = args[i + 1]
            if let d = args.firstIndex(of: "--delay"), d + 1 < args.count, let ms = Int(args[d + 1]) { cfg.delayMs = ms }
            Task { @MainActor in self.startCrawl(cfg) }
        }
    }

    /// Список читается в фоне: файлов много, и в каждом – запрос (P-747-23).
    func refreshLibrary() {
        libraryTask?.cancel()
        libraryTask = Task {
            let list = await Self.readLibrary()
            if !Task.isCancelled { library = list }
        }
    }

    private nonisolated static func readLibrary() async -> [CrawlStore.Summary] { CrawlLibrary.list() }

    /// Пустой экран нового обхода. Если идёт обход — ставим на паузу (его можно продолжить).
    func newCrawl() {
        opening?.cancel()
        if let s = session { draft = s.config }
        close()
        selectedFile = nil
    }

    /// Закрывает обход: идущий ставится на паузу (его можно продолжить), начатая запись доходит до конца уже без окна.
    private func close() {
        guard let s = session else { return }
        session = nil
        finish(s)
    }

    private func finish(_ s: CrawlSession) {
        if s.isRunning { s.pause() }
        closed.append(s)
        Task {
            await s.waitUntilIdle()
            closed.removeAll { $0 === s }
        }
    }

    func startCrawl(_ config: CrawlConfig? = nil) {
        var cfg = config ?? draft
        cfg.startURL = cfg.startURL.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.login = cfg.login.trimmingCharacters(in: .whitespacesAndNewlines)
        if cfg.mode == .spider, cfg.startURL.isEmpty {
            errorMessage = "Укажите адрес сайта"
            return
        }
        if cfg.mode == .list, cfg.listURLs.isEmpty {
            errorMessage = "Список URL пуст"
            return
        }
        // Второе нажатие «Старта», пока создаётся файл.
        guard starting == nil else { return }
        opening?.cancel()
        let s = CrawlSession(config: cfg)
        starting = Task {
            defer { starting = nil }
            do {
                try cfg.saveHeaderValues(headerValues, to: s.headerVault)
                try await s.start(in: CrawlLibrary.defaultDirectory)
                headerValues = [:]
                session = s
                selectedFile = s.fileURL
                refreshLibrary()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func open(_ url: URL) {
        guard trashing[url] == nil else { return }
        opening?.cancel()
        if session?.fileURL == url {
            selectedFile = url
            return
        }
        selectedFile = url
        // Этот обход закрыли, но он ещё дописывает своё: два обходчика на одном файле мешали бы друг другу.
        if let s = closed.first(where: { $0.fileURL == url }) {
            close()
            closed.removeAll { $0 === s }
            session = s
            return
        }
        if let s = session, s.isRunning { s.pause() }
        opening = Task {
            do {
                let s = try await CrawlSession.open(url)
                // Уже не нужен, но считать проверки начал: выход и удаление должны его дождаться.
                guard !Task.isCancelled else { return finish(s) }
                close()
                session = s
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = "Не удалось открыть обход: \(error.localizedDescription)"
                close()
                selectedFile = nil
            }
        }
    }

    func openWithPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: CrawlStore.fileExtension) ?? .data]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    /// Открытый обход сначала закрывается, как при «Новом обходе», и дописывает своё (P-747-30). Не получилось – он остаётся в списке, и его можно открыть заново.
    func moveToTrash(_ url: URL) {
        guard trashing[url] == nil else { return }
        let opening = selectedFile == url ? opening : nil
        opening?.cancel()
        if session?.fileURL == url { close() }
        if selectedFile == url { selectedFile = session?.fileURL }
        trashing[url] = Task {
            await opening?.value
            do {
                try await CrawlLibrary.moveToTrash(url, closing: closed.filter { $0.fileURL == url })
                library.removeAll { $0.fileURL == url }
            } catch { errorMessage = error.localizedDescription }
            closed.removeAll { $0.fileURL == url }
            trashing[url] = nil
            refreshLibrary()
        }
    }
}
