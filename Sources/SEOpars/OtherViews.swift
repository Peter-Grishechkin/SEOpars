import AppKit
import SEOparsCore
import SwiftUI

// MARK: - Ссылки

struct LinksView: View {
    struct Query: Hashable, Sendable {
        var filter = LinkFilter.internalLinks
        var search = ""
        var sort: [ColumnSort<LinkColumn>] = []
        var links: LinkQuery { LinkQuery(filter: filter, search: search, sort: sort) }
    }

    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var selection: Int32?
    @State private var list = RowList<LinkRow>()
    @State private var matched = 0
    @State private var query = Query()
    @State private var loading = false
    @State private var error: (any Error)?
    @State private var selectedLink: LinkRow.ID?
    @FocusState private var searchFocused: Bool

    /// Больше строк в таблице не показываем: дальше первых тысяч ищут фильтром и поиском. CSV выгружается полностью.
    nonisolated static let displayLimit = 5000

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Фильтр", selection: $query.filter) {
                    ForEach(LinkFilter.allCases) { Text($0.title).tag($0) }
                }
                .frame(width: 300)
                TextField("Поиск по анкору, источнику, цели", text: $query.search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                    .focused($searchFocused)
                DelayedProgress(loading)
                Spacer()
                Text("\(matched) из \(session.reader?.linkCount ?? 0)").foregroundStyle(.secondary).monospacedDigit()
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить в CSV все ссылки под текущий фильтр, без ограничения в \(Self.displayLimit) строк (⌘E)")
                    .disabled(session.summary == nil)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            Text("Зона определяется своими правилами из настроек обхода, затем эвристикой по разметке (nav, header, footer, main и классы). Эвристика на сайтах без семантической вёрстки может ошибаться.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, matched > list.ids.count ? 2 : 6)
            if matched > list.ids.count {
                Text("В таблице первые \(list.ids.count) из \(matched). Уточните фильтр или поиск, все строки – в CSV.")
                    .font(.caption)
                    .foregroundStyle(StatusColor.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            ReadError(error)
            LazyTable(list: list, columns: LinkRow.columns(origin: session.displayOrigin), selection: $selectedLink, sort: $query.sort, saved: "columns.links",
                      open: { selection = $0.sourceId }) { l in
                Button("Перейти к источнику") { selection = l.sourceId }
                Button("Перейти к цели") { selection = l.targetId }.disabled(!l.targetIsCrawled)
                Divider()
                Button("Открыть источник в браузере") { Export.openInBrowser(l.sourceId, session) }
                Button("Открыть цель в браузере") { Export.openInBrowser(l.targetId, session) }
                Button("Скопировать строку") { Export.copy("\(l.source)\t\(l.target)\t\(l.anchor)") }
            }
        }
        .task(id: Reload(query: query, revision: session.revision)) { await load() }
        .onChange(of: app.searchFocusRequest) { searchFocused = true }
        .onChange(of: app.exportTableRequest) { export() }
    }

    private func load() async {
        guard let reader = session.reader else { return }
        let q = query
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let page = try await reader.background { try $0.links(q.links, limit: Self.displayLimit) }
            await list.show(page.rows, for: q)
            if !Task.isCancelled { (matched, error) = (page.matched, nil) }
        } catch {
            if !Task.isCancelled { self.error = error }
        }
    }

    private func export() {
        let q = query.links
        Export.save(session, name: "links.csv") { try $0.writeLinks(q, to: $1) }
    }
}

extension LinkRow {
    /// Цель загружалась в этом обходе: её можно открыть в инспекторе.
    var targetIsCrawled: Bool { !targetStatusText.isEmpty }
}

extension CrawlReader {
    /// Чтение не в главном потоке. Отмена задачи прерывает и его.
    func background<T: Sendable>(_ body: @Sendable (CrawlReader) throws -> T) async throws -> T { try body(self) }
}

// MARK: - Редиректы

struct RedirectsView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var selection: Int32?
    @State private var showChains = false
    @State private var redirects = RowList<RedirectRow>()
    @State private var redirectSort: [ColumnSort<RedirectColumn>] = []
    @State private var chains = RowList<ChainRow>()
    @State private var chainSort: [ColumnSort<ChainColumn>] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Таблица", selection: $showChains) {
                    Text("Редиректы").tag(false)
                    Text("Цепочки с canonical").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Text(showChains ? "Весь путь от адреса до конечной страницы: редиректы и canonical на другой адрес."
                    : "Внутренние адреса с ответом 3xx и куда они в итоге ведут.").foregroundStyle(.secondary)
                DelayedProgress(showChains ? chains.isUpdating : redirects.isUpdating)
                Spacer()
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить эту таблицу в CSV (⌘E)")
                    .disabled(session.summary == nil)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            ReadError(showChains ? chains.error : redirects.error)
            if showChains { chainTable } else { redirectTable }
        }
        .onChange(of: app.exportTableRequest) { export() }
    }

    private func export() {
        if showChains {
            let sort = chainSort
            Export.save(session, name: "chains.csv") { try $0.writeChains(ids: $0.reader.chainOrder(sort), to: $1) }
        } else {
            let sort = redirectSort
            Export.save(session, name: "redirects.csv") { try $0.writeRedirects(ids: $0.reader.redirectOrder(sort), to: $1) }
        }
    }

    private var chainTable: some View {
        LazyTable(list: chains, columns: ChainRow.columns(origin: session.displayOrigin), selection: $selection, sort: $chainSort, open: { _ in }) { _ in EmptyView() }
            .task(id: Reload(query: chainSort, revision: session.revision)) {
                guard let reader = session.reader else { return }
                let sort = chainSort
                await chains.show(for: sort, order: { try reader.chainOrder(sort) }) { try reader.chainRows($0) }
            }
    }

    private var redirectTable: some View {
        LazyTable(list: redirects, columns: RedirectRow.columns(origin: session.displayOrigin), selection: $selection, sort: $redirectSort, open: { _ in }) { _ in EmptyView() }
            .task(id: Reload(query: redirectSort, revision: session.revision)) {
                guard let reader = session.reader else { return }
                let sort = redirectSort
                await redirects.show(for: sort, order: { try reader.redirectOrder(sort) }) { try reader.redirectRows($0) }
            }
    }
}

// MARK: - Проблемы

struct IssuesView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var selection: Int32?
    @State private var selectedIssue: IssueID?
    /// Одна на все проверки и держится, как в других таблицах, когда уходят на другую вкладку: у `IssueDetail` своё состояние для каждой проверки.
    @State private var sort: [ColumnSort<PageColumn>] = []

    var body: some View {
        let summary = session.summary
        let t = summary?.thresholds ?? session.config.thresholds
        let counts = IssueCounts { summary?.count($0) ?? 0 }
        let isEmpty = counts == IssueCounts { _ in 0 }
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                // Разбивка по уровням (P-730-8): на вкладке – только ошибки.
                if !isEmpty {
                    ViewThatFits(in: .horizontal) {
                        severityCounts(counts, titles: true)
                        // Список у́же подписей: они остаются в подсказке и для VoiceOver (P-747-25).
                        severityCounts(counts, titles: false)
                    }
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .help("Ошибки: \(counts.errors), предупреждения: \(counts.warnings), замечания: \(counts.notices). Находки – пары «проверка – страница»: на вкладке «Проблемы» число ошибок")
                }
                List(selection: $selectedIssue) {
                    ForEach(IssueGroup.allCases, id: \.self) { group in
                        let items = IssueID.allCases.filter { $0.group == group && summary?.count($0) ?? 0 > 0 }
                        if !items.isEmpty {
                            Section(group.title) {
                                ForEach(items, id: \.self) { id in
                                    HStack(spacing: 8) {
                                        SeverityIcon(severity: id.severity)
                                        Text(id.title(t)).lineLimit(2)
                                        Spacer()
                                        if id.needsFullCrawl, !session.analysisIsFinal {
                                            Image(systemName: "hourglass").foregroundStyle(.secondary).help("Обход не завершён – число промежуточное")
                                        }
                                        Text("\(summary?.count(id) ?? 0)").monospacedDigit().foregroundStyle(.secondary)
                                    }
                                    .tag(id)
                                }
                            }
                        }
                    }
                }
                .overlay {
                    if isEmpty { Text(session.emptyIssuesText).foregroundStyle(.secondary) }
                }
            }
            // Названия проверок короткие, место нужнее таблице страниц (P-730-6).
            .frame(minWidth: 280, idealWidth: 360, maxWidth: 480)

            Group {
                if let selectedIssue {
                    // У каждой проверки свой список: строки прежней под новым заголовком не покажутся.
                    IssueDetail(session: session, issue: selectedIssue, selection: $selection, sort: $sort).id(selectedIssue)
                } else {
                    Text("Выберите проблему слева").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 400, maxWidth: .infinity)
            .layoutPriority(1)
        }
        .onAppear {
            if let id = app.issueToShow {
                selectedIssue = id
                app.issueToShow = nil
            }
        }
    }

    private func severityCounts(_ counts: IssueCounts, titles: Bool) -> some View {
        HStack(spacing: 12) {
            severityCount(.error, counts.errors, "ошибки", titles)
            severityCount(.warning, counts.warnings, "предупреждения", titles)
            severityCount(.notice, counts.notices, "замечания", titles)
        }
        .fixedSize()
    }

    private func severityCount(_ severity: IssueSeverity, _ n: Int, _ title: String, _ showsTitle: Bool) -> some View {
        HStack(spacing: 4) {
            SeverityIcon(severity: severity)
            Text("\(n)").monospacedDigit()
            if showsTitle { Text(title).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(n)")
    }
}

extension CrawlSession {
    /// Что написать вместо пустого списка проблем.
    var emptyIssuesText: String {
        if let summary { return summary.pages == 0 ? "Пока нет данных" : "Проблем не найдено" }
        return isRunning || analysisIsFinal ? "Пока нет данных" : "Проверки считаются…"
    }
}

struct IssueDetail: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    let issue: IssueID
    @Binding var selection: Int32?
    @Binding var sort: [ColumnSort<PageColumn>]
    @State private var list = RowList<IssueRow>()

    var body: some View {
        let t = session.summary?.thresholds ?? session.config.thresholds
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SeverityIcon(severity: issue.severity)
                Text(issue.title(t)).font(.headline)
                DelayedProgress(list.isUpdating)
                Spacer()
                IssueBriefMenu(session: session, issue: issue)
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить страницы этой проверки в CSV (⌘E)")
                    .disabled(session.summary == nil)
            }
            Text(issue.help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            (Text("Как исправить: ").bold() + Text(issue.howToFix(t)))
                .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            ReadError(list.error)
            LazyTable(list: list, columns: IssueRow.columns(issue, origin: session.displayOrigin), selection: $selection, sort: $sort,
                      open: { Export.openInBrowser($0.page.rawURL) }) { PageContextMenu(row: $0.page) }
        }
        .padding(12)
        .task(id: Reload(query: sort, revision: session.revision)) {
            guard let reader = session.reader else { return }
            let (issue, sort) = (issue, sort)
            await list.show(for: sort, order: { try reader.order(issue: issue, sort: sort) }) { ids in
                let rows = try reader.rows(ids)
                return zip(rows, try reader.values(of: issue, rows)).map(IssueRow.init)
            }
        }
        .onChange(of: app.exportTableRequest) { export() }
    }

    private func export() {
        let (issue, sort) = (issue, sort)
        Export.save(session, name: "issue-\(issue.rawValue).csv") { try $0.writeIssue(issue, ids: $0.reader.order(issue: issue, sort: sort), to: $1) }
    }
}

struct SeverityIcon: View {
    let severity: IssueSeverity
    var body: some View {
        switch severity {
        case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(StatusColor.errorIcon)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusColor.warningIcon)
        case .notice: Image(systemName: "info.circle.fill").foregroundStyle(StatusColor.noticeIcon)
        }
    }
}

// MARK: - Обзор

struct OverviewView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession

    var body: some View {
        let s = session.stats
        let o = session.overview, summary = session.summary
        let grid = [GridItem(.adaptive(minimum: 170), spacing: 12)]
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Строки счётчиков на «Обзоре» нет (P-730-9): плитки её повторяют. Пометка о промежуточных данных – здесь.
                if let note = session.provisionalText {
                    Label(note, systemImage: "hourglass").font(.callout).foregroundStyle(.secondary)
                }
                // Два ряда (P-730-9): что сломано – и сколько всего. Клик по плитке открывает список (P-730-1).
                TileSection(title: "Ошибки") {
                    LazyVGrid(columns: grid, spacing: 12) {
                        Tile(title: "Ошибки 4xx", value: s.status4xx, color: .error) { app.showPages(.clientError) }
                        Tile(title: "Ошибки 5xx", value: s.status5xx, color: .error) { app.showPages(.serverError) }
                        Tile(title: "Нет ответа", value: s.errors, color: .error) { app.showPages(.noResponse) }
                        Tile(title: "Закрыто в robots.txt", value: s.blocked) { app.showPages(.blocked) }
                        if s.rateLimited > 0 { Tile(title: "Не проверено (429)", value: s.rateLimited, color: .warning) { app.showPages(.notChecked) } }
                    }
                }
                TileSection(title: "Объём") {
                    LazyVGrid(columns: grid, spacing: 12) {
                        Tile(title: "Обойдено URL", value: s.crawled) { app.showPages(.all) }
                        Tile(title: "HTML с кодом 200", value: o?.content) { app.showPages(.content) }
                        Tile(title: "Индексируются", value: summary?.indexable) { app.showPages(.indexable) }
                        Tile(title: "Редиректы 3xx", value: s.status3xx, color: .warning) { app.showPages(.redirects) }
                        // Без перехода: «Ссылки» считают все виды ссылок и показывают до 5000 строк, число не совпадёт.
                        Tile(title: "Внутренних ссылок", value: summary == nil ? nil : o?.internalLinks)
                        Tile(title: "URL в sitemap", value: o?.sitemapURLs) { app.showPages(.inSitemap) }
                        Tile(title: "Среднее время ответа", text: o.map { "\($0.responseMs) мс" } ?? "…")
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Главные проблемы").font(.headline)
                        Spacer()
                        Button("Все проблемы") { app.crawlTab = .issues }
                    }
                    let top = summary.map { summary in
                        IssueID.allCases.map { ($0, summary.count($0)) }.filter { $0.1 > 0 }
                            .sorted { ($0.0.severity, -$0.1) < ($1.0.severity, -$1.1) }.prefix(12)
                    } ?? []
                    if top.isEmpty { Text(session.emptyIssuesText).foregroundStyle(.secondary) }
                    ForEach(Array(top), id: \.0) { id, n in
                        // Строка – кнопка (P-730-1): «Проблемы» с этой проверкой. Число рядом с названием (P-730-9).
                        Button { app.showIssue(id) } label: {
                            HStack(spacing: 8) {
                                SeverityIcon(severity: id.severity)
                                Text(id.title(summary?.thresholds ?? session.config.thresholds))
                                Spacer(minLength: 12)
                                Text("\(n)").monospacedDigit().foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Открыть в «Проблемах»")
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)

                if !session.messages.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Журнал").font(.headline)
                        ForEach(Array(session.messages.enumerated()), id: \.offset) { _, m in
                            Text("· " + m).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }

                if let robots = o?.robotsText {
                    DisclosureGroup("robots.txt") {
                        Text(robots.isEmpty ? "(пусто или не найден)" : robots)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(16)
        }
    }
}

struct TileSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content
        }
    }
}

/// Плитка обзора. С действием – кнопка, открывает список за числом (P-730-1).
struct Tile: View {
    let title: String
    let text: String
    let isZero: Bool
    var color: StatusColor = .plain
    var action: (() -> Void)?

    /// `value` nil – ещё считается.
    init(title: String, value: Int?, color: StatusColor = .plain, action: (() -> Void)? = nil) {
        self.title = title
        self.text = value.map { "\($0)" } ?? "…"
        self.isZero = value == 0
        self.color = color
        self.action = action
    }

    init(title: String, text: String) {
        self.title = title
        self.text = text
        self.isZero = false
    }

    var body: some View {
        if let action {
            Button(action: action) { card }
                .buttonStyle(.plain)
                .help("Открыть список")
        } else {
            card
        }
    }

    var card: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.title2.bold()).monospacedDigit().foregroundStyle(isZero ? .muted : color)
            // Подпись в одну строку и крупнее (P-730-9): плитки одной высоты и читаются.
            Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}
