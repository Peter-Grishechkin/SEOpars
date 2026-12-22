import AppKit
import SEOparsCore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            if let session = app.session {
                CrawlView(session: session)
                    .id(ObjectIdentifier(session))
            } else {
                NewCrawlView()
            }
        }
        .alert("Ошибка", isPresented: Binding(get: { app.errorMessage != nil }, set: { if !$0 { app.errorMessage = nil } })) {
            Button("OK") { app.errorMessage = nil }
        } message: {
            Text(app.errorMessage ?? "")
        }
    }
}

// MARK: - Боковая панель

struct SidebarView: View {
    @Environment(AppModel.self) private var app
    @State private var pendingTrash: URL?

    var body: some View {
        @Bindable var app = app
        List(selection: Binding(get: { app.selectedFile }, set: { url in
            if let url { app.open(url) }
        })) {
            Section("Обходы") {
                ForEach(app.library, id: \.fileURL) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URLNormalizer.display(item.startURL))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        let live = app.session?.fileURL == item.fileURL ? app.session : nil
                        let pages = live?.stats.crawled ?? item.pages
                        let state = live?.state ?? (item.state.isActive ? .interrupted : item.state)
                        HStack(spacing: 6) {
                            Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                            Text("· \(pages) стр.")
                            if item.isOutdated {
                                Text("· старый формат").foregroundStyle(StatusColor.warning)
                            } else if state != .finished {
                                Text("· \(state.title)")
                            }
                        }
                        .help(item.isOutdated ? "Обход сделан в SEOpars 0.9.0 или старше, эта версия такие файлы не открывает. Сам файл не меняется." : "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .tag(item.fileURL)
                    .contextMenu {
                        Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.fileURL]) }
                        Button("Сравнить с открытым обходом") { app.compare(.file(item.fileURL)) }
                            .disabled(item.isOutdated || app.session?.fileURL == item.fileURL || !(app.session?.canCompare ?? false))
                        Divider()
                        Button("Переместить в корзину…", role: .destructive) { pendingTrash = item.fileURL }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem {
                Button { app.newCrawl() } label: { Label("Новый обход", systemImage: "plus") }
                    .help("Новый обход (⌘N)")
            }
        }
        .confirmationDialog("Переместить обход в корзину?", isPresented: Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } })) {
            Button("В корзину", role: .destructive) {
                if let url = pendingTrash { app.moveToTrash(url) }
                pendingTrash = nil
            }
        } message: {
            Text("Файл можно будет восстановить из корзины.")
        }
    }
}

// MARK: - Новый обход

struct NewCrawlView: View {
    @Environment(AppModel.self) private var app
    @State private var showSettings = false
    @State private var showList = false

    var body: some View {
        @Bindable var app = app
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $app.draft.mode) {
                    ForEach(CrawlMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                if app.draft.mode == .spider {
                    TextField("https://example.ru/", text: $app.draft.startURL)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { app.startCrawl() }
                } else {
                    Button("Список URL (\(app.draft.listURLs.count))…") { showList = true }
                    Spacer()
                }
                Button { showSettings = true } label: { Label("Настройки", systemImage: "slider.horizontal.3") }
                Button { app.startCrawl() } label: { Label("Старт", systemImage: "play.fill") }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text("Новый обход").font(.title2.bold())
                // Главные настройки строками «параметр – значение» (P-730-11), все – по кнопке «Настройки».
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(settingsLines(app.draft), id: \.0) { name, value in
                        GridRow {
                            Text(name).foregroundStyle(.secondary)
                            Text(value)
                        }
                    }
                }
                HStack(spacing: 8) {
                    Text("Обход можно поставить на паузу и продолжить даже после перезапуска приложения.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Папка обходов") { NSWorkspace.shared.open(CrawlLibrary.defaultDirectory) }
                        .help("Показать в Finder: \(CrawlLibrary.defaultDirectory.path)")
                }
            }
            .frame(minWidth: 320, idealWidth: 640, maxWidth: 640, alignment: .leading)
            .padding(32)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: $showSettings) {
            SettingsView(config: $app.draft, headerValues: $app.headerValues, editable: true)
        }
        .sheet(isPresented: $showList) {
            URLListSheet(urls: $app.draft.listURLs)
        }
    }

    func settingsLines(_ c: CrawlConfig) -> [(String, String)] {
        [
            ("Границы", c.scope.title),
            ("Глубина", c.maxDepth > 0 ? "до \(c.maxDepth)" : "без ограничения"),
            ("Потоков / пауза", "\(c.concurrency) / \(c.delayMs) мс"),
            ("Робот", c.userAgentPreset.title),
            ("robots.txt", c.respectRobots ? "учитывается" : "игнорируется"),
        ] + (c.accessSummary.map { [("Доступ", $0)] } ?? []) + (c.rewriteSummary.map { [("Переписывание", $0)] } ?? [])
            + (c.customFields.isEmpty ? [] : [("Свои поля", c.customFields.map(\.title).joined(separator: ", "))])
    }
}

struct URLListSheet: View {
    @Binding var urls: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Список URL").font(.headline)
            Text("По одному адресу в строке. Ссылки со страниц не обходятся, редиректы — да.")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 560, minHeight: 320)
                .border(Color.secondary.opacity(0.3))
            HStack {
                Button("Загрузить из .txt…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.plainText]
                    if panel.runModal() == .OK, let url = panel.url, let s = try? String(contentsOf: url, encoding: .utf8) {
                        text = s
                    }
                }
                Spacer()
                Text("\(parsed.count) URL").foregroundStyle(.secondary)
                Button("Отмена") { dismiss() }
                Button("Готово") {
                    urls = parsed
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .onAppear { text = urls.joined(separator: "\n") }
    }

    var parsed: [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

// MARK: - Экран обхода

enum CrawlTab: String, CaseIterable, Identifiable {
    case overview, pages, meta, headings, links, graph, redirects, issues, compare
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: "Обзор"
        case .pages: "Страницы"
        case .meta: "Мета-теги"
        case .headings: "Заголовки"
        case .links: "Ссылки"
        case .graph: "Граф"
        case .redirects: "Редиректы"
        case .issues: "Проблемы"
        case .compare: "Сравнение"
        }
    }
}

struct CrawlView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @State private var selectedPage: Int32?
    @State private var showSettings = false
    @State private var showBrief = false
    @State private var showSitemap = false
    @State private var graphArrangement = GraphArrangement()
    @State private var comparison = CompareModel()

    var body: some View {
        @Bindable var app = app
        VStack(spacing: 0) {
            // Сайт не пускает робота (P-23-4, P-765): над всеми вкладками, потому что без этого таблицы читаются как «сайт сломан».
            if let notice = session.accessNotice { Banner(text: notice, symbol: "hand.raised.fill") }
            if let notice = session.fileNotice { Banner(text: notice, symbol: "lock.fill") }
            // На «Обзоре» плитки повторяют счётчики (P-730-9), строка там не нужна.
            if app.crawlTab != .overview {
                StatsBar(session: session)
                Divider()
            }
            // Узкое окно: когда счётчики не помещаются, остаются одни названия – все девять вкладок видны целиком.
            CrawlTabBar(selection: $app.crawlTab, titles: CrawlTab.allCases.map(tabTitle), short: CrawlTab.allCases.map(\.title))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            VSplitView {
                // Приоритет отдаёт таблице всю свободную высоту (P-707): инспектор открывается минимальным,
                // а высоту, выставленную делителем, NSSplitView держит сам, пока открыт этот обход.
                // В ZStack и другой контейнер не заворачивать: отсортированную вкладку, с которой ушли, SwiftUI помнит, только пока она сама – половина
                // VSplitView. Фильтр и поиск без сортировки он забывает и так, как в 0.14.0.
                tabContent
                    .frame(minHeight: 200, maxHeight: .infinity)
                    .layoutPriority(1)
                if app.showInspector {
                    // Пропавшая страница есть только в обходе «до»: у него свои номера страниц и свой файл.
                    let before = app.crawlTab == .compare ? comparison.beforePage : nil
                    InspectorView(session: session, other: before == nil ? nil : comparison.result?.before, pageId: before == nil ? $selectedPage : $comparison.beforePage)
                        .frame(minHeight: 160, maxHeight: .infinity)
                }
            }
            ExportProgress()
        }
        // Адрес и состояние – в заголовке окна, кнопки – в системной панели инструментов (P-730-2).
        .navigationTitle(windowTitle)
        .navigationSubtitle("\(session.state.title) · \(session.stats.crawled) стр.")
        .toolbar { CrawlToolbar(session: session, showSettings: $showSettings, showBrief: $showBrief, showSitemap: $showSitemap) }
        .sheet(isPresented: $showSettings) {
            ThresholdsSheet(session: session)
        }
        .sheet(isPresented: $showBrief) { BriefSheet(session: session) }
        .sheet(isPresented: $showSitemap) { SitemapSheet(session: session) }
        .modifier(CompareRequests(session: session, model: comparison))
        .onChange(of: session.state) { _, new in
            if !new.isActive { app.refreshLibrary() }
        }
        .onChange(of: session.lastError) { _, error in
            if let error { app.errorMessage = error }
        }
    }

    var windowTitle: String {
        let c = session.config
        return c.mode == .spider ? URLNormalizer.display(c.startURL) : "Список: \(c.listURLs.count) URL"
    }

    func tabTitle(_ t: CrawlTab) -> String {
        switch t {
        case .pages:
            return "\(t.title) · \(session.reader?.pageCount ?? 0)"
        case .issues:
            // Только ошибки (P-730-8): разбивка по трём уровням – над списком проверок.
            let n = session.summary.map { s in IssueCounts { s.count($0) }.errors } ?? 0
            return n > 0 ? "\(t.title) · \(n)" : t.title
        case .redirects:
            let n = session.summary?.count(.redirect3xx) ?? 0
            return n > 0 ? "\(t.title) · \(n)" : t.title
        default:
            return t.title
        }
    }

    @ViewBuilder var tabContent: some View {
        switch app.crawlTab {
        case .overview: OverviewView(session: session)
        case .pages: PagesTableView(session: session, kind: .pages, selection: $selectedPage, filter: app.pagesFilterToShow)
        case .meta: PagesTableView(session: session, kind: .meta, selection: $selectedPage)
        case .headings: PagesTableView(session: session, kind: .headings, selection: $selectedPage)
        case .links: LinksView(session: session, selection: $selectedPage)
        case .graph: LinkGraphView(session: session, arrangement: graphArrangement, selection: $selectedPage)
        case .redirects: RedirectsView(session: session, selection: $selectedPage)
        case .issues: IssuesView(session: session, selection: $selectedPage)
        case .compare: CompareView(session: session, model: comparison, selection: $selectedPage)
        }
    }
}

/// Предупреждение над вкладками обхода.
struct Banner: View {
    let text: String
    let symbol: String

    var body: some View {
        Label {
            Text(text).textSelection(.enabled)
        } icon: {
            Image(systemName: symbol).foregroundStyle(StatusColor.warningIcon).accessibilityHidden(true)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // Не `fixedSize`: с ним наименьшая высота окна считалась бы по тексту в столбик шириной в слово, и содержимое уезжало бы за верхний край.
        // Приоритет отдаёт тексту все его строки раньше таблицы.
        .layoutPriority(1)
        Divider()
    }
}

extension CrawlSession {
    /// Файл обхода нельзя менять или результаты проверок в него не записались.
    var fileNotice: String? {
        if let readOnlyReason { return "Обход открыт только для просмотра: продолжить его нельзя, новые пороги и результаты проверок не сохранятся. \(readOnlyReason)" }
        return notSaved.map { "Результаты проверок не записались в файл обхода, при следующем открытии они посчитаются заново. \($0)" }
    }

    /// Почему числа ещё не окончательные; nil – окончательные.
    var provisionalText: String? {
        if analysisIsFinal { return nil }
        if isRunning { return "Обход не завершён: дубли, сироты и глубина – промежуточные" }
        if lastError != nil { return "Проверки не посчитались: причина – в журнале на «Обзоре»" }
        return reader == nil ? "Открываю файл обхода…" : "Проверки считаются: проблемы, входящие, глубина и вес появятся через несколько секунд"
    }
}

/// Вкладки обхода сегментами по ширине своего текста (P-737). Picker(.segmented) и с .fixedSize() делает все сегменты
/// равными самому длинному: со счётчиком «Страницы · 12345» это 1007 точек против 640 здесь.
///
/// Какие подписи помещаются, решает сам элемент, а не `ViewThatFits`: тот на каждый переход и каждую смену счётчиков строил бы оба варианта заново.
struct CrawlTabBar: NSViewRepresentable {
    @Binding var selection: CrawlTab
    let titles: [String]
    /// Подписи для узкого окна.
    let short: [String]

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> Segments {
        let control = Segments(labels: short, trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.select))
        control.segmentDistribution = .fit
        control.cell?.setAccessibilityLabel("Вкладки обхода")
        (control.short, control.titles) = (short, titles)
        return control
    }

    func updateNSView(_ control: Segments, context: Context) {
        context.coordinator.selection = $selection
        if control.titles != titles { control.titles = titles }
        let selected = CrawlTab.allCases.firstIndex(of: selection) ?? 0
        if control.selectedSegment != selected { control.selectedSegment = selected }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Segments, context: Context) -> CGSize? { nsView.size(in: proposal.width ?? .infinity) }

    final class Segments: NSSegmentedControl {
        var short: [String] = [] { didSet { shortSize = measure(short) } }
        /// Счётчики растут во время обхода: меняются только подписи, сам элемент остаётся.
        var titles: [String] = [] {
            didSet {
                fullSize = measure(titles)
                fit()
            }
        }
        /// Измерены один раз на набор подписей: SwiftUI спрашивает размер по нескольку раз на каждый переход.
        private var shortSize = CGSize.zero, fullSize = CGSize.zero

        func size(in width: CGFloat) -> CGSize { fullSize.width <= width ? fullSize : shortSize }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            fit()
        }

        /// Точка – на округление ширины до пикселя.
        private func fit() { show(frame.width < fullSize.width - 1 ? short : titles) }

        private func measure(_ labels: [String]) -> CGSize {
            show(labels)
            return intrinsicContentSize
        }

        private func show(_ labels: [String]) {
            for (i, title) in labels.enumerated() where label(forSegment: i) != title { setLabel(title, forSegment: i) }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<CrawlTab>

        init(selection: Binding<CrawlTab>) { self.selection = selection }

        @objc func select(_ control: NSSegmentedControl) {
            selection.wrappedValue = CrawlTab.allCases[control.selectedSegment]
        }
    }
}

struct CrawlToolbar: ToolbarContent {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var showSettings: Bool
    @Binding var showBrief: Bool
    @Binding var showSitemap: Bool

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if session.isRunning {
                Button { session.pause() } label: { Label("Пауза", systemImage: "pause.fill") }
                    .help("Поставить обход на паузу")
                    .disabled(session.state == .pausing)
                Button { session.stop() } label: { Label("Остановить", systemImage: "stop.fill") }
                    .help("Остановить обход (⌘.)")
                    .disabled(session.state == .pausing)
            } else if session.canResume {
                Button { session.resume() } label: { Label("Продолжить", systemImage: "play.fill") }
                    .help("Продолжить обход")
            }
            Button { showSettings = true } label: { Label("Пороги и настройки", systemImage: "slider.horizontal.3") }
                .help("Пороги и настройки: пороги проверок и настройки этого обхода")
            ExportMenu(session: session, showBrief: $showBrief, showSitemap: $showSitemap)
            // Значок, а не залитая кнопка: переключатель панели не должен быть самым ярким пятном окна.
            Button { app.showInspector.toggle() } label: {
                Label("Инспектор", systemImage: app.showInspector ? "rectangle.bottomthird.inset.filled" : "rectangle")
            }
            .help(app.showInspector ? "Скрыть инспектор (⌥⌘I)" : "Показать инспектор (⌥⌘I)")
        }
    }
}

struct StatsBar: View {
    let session: CrawlSession

    var body: some View {
        let s = session.stats
        HStack(spacing: 16) {
            // Состояние обхода – в подзаголовке окна, здесь только индикатор.
            if session.isRunning { ProgressView().controlSize(.small) }
            stat("Обойдено", s.crawled)
            stat("В очереди", s.queued)
            stat("2xx", s.status2xx, .ok)
            stat("3xx", s.status3xx, .warning)
            stat("4xx", s.status4xx, .error)
            if s.rateLimited > 0 { stat("429", s.rateLimited, .warning) }
            stat("5xx", s.status5xx, .error)
            stat("Нет ответа", s.errors, .error)
            stat("robots.txt", s.blocked)
            if session.isRunning {
                Text(String(format: "%.1f URL/с", s.urlsPerSecond).decimalComma).monospacedDigit().foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 8)
            if let note = session.provisionalText {
                // Узкое окно: вместо текста остаётся значок, текст — в подсказке и для VoiceOver (HANDOFF §10, вопрос 3).
                ViewThatFits(in: .horizontal) {
                    Label(note, systemImage: "hourglass").lineLimit(1)
                    Image(systemName: "hourglass")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(note)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(note)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    func stat(_ title: String, _ value: Int, _ color: StatusColor = .plain) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Text("\(value)").monospacedDigit().foregroundStyle(value > 0 ? color : .muted)
        }
        .fixedSize()
    }
}
