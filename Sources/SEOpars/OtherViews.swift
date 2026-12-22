import AppKit
import SEOparsCore
import SwiftUI

// MARK: - Ссылки

enum LinkFilter: String, CaseIterable, Identifiable {
    case internalLinks, all, external, broken, toRedirect, nofollow, nav, footer, content
    var id: String { rawValue }
    var title: String {
        switch self {
        case .internalLinks: "Внутренние"
        case .all: "Все"
        case .external: "Внешние"
        case .broken: "Битые (4xx, 5xx, нет ответа)"
        case .toRedirect: "На редирект"
        case .nofollow: "nofollow"
        case .nav: "Зона: меню и шапка"
        case .footer: "Зона: подвал"
        case .content: "Зона: контент"
        }
    }

    func matches(_ l: LinkRow) -> Bool {
        switch self {
        case .all: true
        case .internalLinks: !l.external
        case .external: l.external
        case .broken: !l.external && l.isBroken
        case .toRedirect: !l.external && l.isToRedirect
        case .nofollow: l.rel.contains("nofollow")
        case .nav: l.zone == LinkZone.nav.title || l.zone == LinkZone.header.title
        case .footer: l.zone == LinkZone.footer.title
        case .content: l.zone == LinkZone.content.title
        }
    }
}

struct LinksView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var selection: Int32?
    @State private var all: [LinkRow] = []
    @State private var builtRevision = -1
    @State private var building = false
    @State private var visible = false
    @State private var filter: LinkFilter = .internalLinks
    @State private var search = ""
    @State private var sortOrder: [KeyPathComparator<LinkRow>] = []
    @State private var selectedLink: LinkRow.ID?
    @FocusState private var searchFocused: Bool
    @SceneStorage("columns.links") private var columns: TableColumnCustomization<LinkRow>

    @State private var shown: [LinkRow] = []
    @State private var matched = 0

    /// В таблице показываем не больше стольких строк: SwiftUI Table держит объект на каждую строку
    /// (~1 КБ), и 400 тысяч ссылок съедают гигабайт. CSV выгружается полностью.
    nonisolated static let displayLimit = 5000

    nonisolated static func filtered(_ all: [LinkRow], filter: LinkFilter, search: String, sort: [KeyPathComparator<LinkRow>]) -> [LinkRow] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        var rows = all.filter { l in
            filter.matches(l) && (q.isEmpty || l.anchor.lowercased().contains(q) || l.source.lowercased().contains(q) || l.target.lowercased().contains(q))
        }
        if !sort.isEmpty { rows.sort(using: sort) }
        return rows
    }

    func refilter() async {
        let (all, filter, search, sort) = (self.all, self.filter, self.search, self.sortOrder)
        let (rows, count) = await Task.detached(priority: .userInitiated) {
            let r = Self.filtered(all, filter: filter, search: search, sort: sort)
            return (Array(r.prefix(Self.displayLimit)), r.count)
        }.value
        shown = rows
        matched = count
    }

    var body: some View {
        let rows = shown
        VStack(spacing: 0) {
            HStack {
                Picker("Фильтр", selection: $filter) {
                    ForEach(LinkFilter.allCases) { Text($0.title).tag($0) }
                }
                .frame(width: 300)
                TextField("Поиск по анкору, источнику, цели", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                    .focused($searchFocused)
                if building { ProgressView().controlSize(.small) }
                Spacer()
                Text("\(matched) из \(all.count)").foregroundStyle(.secondary).monospacedDigit()
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить в CSV все ссылки под текущий фильтр, без ограничения в \(Self.displayLimit) строк (⌘E)")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            Text("Зона определяется своими правилами из настроек обхода, затем эвристикой по разметке (nav, header, footer, main и классы). Эвристика на сайтах без семантической вёрстки может ошибаться.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, matched > rows.count ? 2 : 6)
            if matched > rows.count {
                Text("В таблице первые \(rows.count) из \(matched). Уточните фильтр или поиск, все строки — в CSV.")
                    .font(.caption)
                    .foregroundStyle(StatusColor.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            Table(rows, selection: $selectedLink, sortOrder: $sortOrder, columnCustomization: $columns) {
                TableColumn("Источник", value: \LinkRow.source) { URLCell(url: $0.source, origin: session.displayOrigin) }
                    .width(min: 160, ideal: 280).customizationID("source")
                TableColumn("Цель", value: \LinkRow.target) { URLCell(url: $0.target, origin: session.displayOrigin) }
                    .width(min: 160, ideal: 280).customizationID("target")
                TableColumn("Анкор", value: \LinkRow.anchor) { Text($0.anchor).help($0.anchor) }
                    .width(min: 100, ideal: 200).customizationID("anchor")
                TableColumn("Код цели", value: \LinkRow.targetStatus) { l in
                    Text(l.targetStatusText).monospacedDigit()
                        .foregroundStyle(StatusColor.of(l.targetStatus, failed: l.isBroken))
                }.width(min: 50, ideal: 64).customizationID("status")
                TableColumn("Тип", value: \LinkRow.kind) { Text($0.kind) }.width(min: 60, ideal: 90).customizationID("kind")
                TableColumn("rel", value: \LinkRow.rel) { Text($0.rel) }.width(min: 50, ideal: 80).customizationID("rel")
                TableColumn("Зона", value: \LinkRow.zone) { Text($0.zone) }.width(min: 60, ideal: 90).customizationID("zone")
                TableColumn("Где", value: \LinkRow.place) { Text($0.place) }.width(min: 60, ideal: 80).customizationID("place")
            }
            .contextMenu(forSelectionType: LinkRow.ID.self) { ids in
                let links = all.filter { ids.contains($0.id) }
                Button("Перейти к источнику") { if let l = links.first { selection = l.sourceId } }
                Button("Перейти к цели") { if let l = links.first, session.page(l.targetId) != nil { selection = l.targetId } }
                Divider()
                Button("Открыть источник в браузере") { links.prefix(5).forEach { Export.openInBrowser(session.url($0.sourceId)) } }
                Button("Открыть цель в браузере") { links.prefix(5).forEach { Export.openInBrowser(session.url($0.targetId)) } }
                Button("Скопировать строку") {
                    Export.copy(links.map { "\($0.source)\t\($0.target)\t\($0.anchor)" }.joined(separator: "\n"))
                }
            } primaryAction: { ids in
                if let l = all.first(where: { ids.contains($0.id) }) { selection = l.sourceId }
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .onChange(of: app.searchFocusRequest) { searchFocused = true }
        .onChange(of: app.exportTableRequest) { export() }
        .task(id: session.revision) { await rebuild() }
        .task(id: FilterKey(filter: filter, search: search, sort: sortOrder.map { "\($0.keyPath)\($0.order == .forward)" })) {
            await refilter()
        }
    }

    func export() {
        let full = Self.filtered(all, filter: filter, search: search, sort: sortOrder)
        Export.save(full, columns: CSVColumns.links, name: "links.csv")
    }

    struct FilterKey: Equatable {
        var filter: LinkFilter
        var search: String
        var sort: [String]
    }

    /// Одна пересборка за раз; во время обхода — не чаще раза в 2 с: ссылок в сотни раз больше, чем страниц.
    func rebuild() async {
        guard !building else { return }
        building = true
        defer { building = false }
        while visible || builtRevision < 0, builtRevision != session.revision {
            if session.isRunning, builtRevision >= 0 {
                // Отдельная задача: .task отменяется при каждом новом revision, а пауза должна выдержаться.
                await Task { try? await Task.sleep(for: .seconds(2)) }.value
            }
            let rev = session.revision
            all = await session.allLinkRows()
            builtRevision = rev
            await refilter()
        }
    }
}

// MARK: - Редиректы

struct RedirectsView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var selection: Int32?
    @State private var sortOrder: [KeyPathComparator<RedirectRow>] = []
    @State private var showChains = false
    @State private var chains: [ChainRow] = []
    @State private var chainSort: [KeyPathComparator<ChainRow>] = []

    private var redirectRows: [RedirectRow] { sortOrder.isEmpty ? session.redirectRows : session.redirectRows.sorted(using: sortOrder) }
    private var chainRows: [ChainRow] { chainSort.isEmpty ? chains : chains.sorted(using: chainSort) }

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
                Spacer()
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить эту таблицу в CSV (⌘E)")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            if showChains { chainTable } else { redirectTable }
        }
        .onChange(of: app.exportTableRequest) { export() }
        .task(id: "\(showChains) \(session.revision)") {
            guard showChains else { return }
            let (data, analysis) = (session.data, session.analysis)
            chains = await Task.detached(priority: .userInitiated) { ChainRow.build(data, analysis) }.value
        }
    }

    private func export() {
        if showChains { Export.save(chainRows, columns: CSVColumns.chains, name: "chains.csv") }
        else { Export.save(redirectRows, columns: CSVColumns.redirects, name: "redirects.csv") }
    }

    private var chainTable: some View {
        Table(chainRows, selection: $selection, sortOrder: $chainSort) {
            TableColumn("URL", value: \ChainRow.url) { URLCell(url: $0.url, origin: session.displayOrigin) }.width(min: 160, ideal: 240)
            TableColumn("Цепочка", value: \ChainRow.path) { Text($0.path).help($0.path) }.width(min: 260, ideal: 560)
            TableColumn("Редиректов", value: \ChainRow.redirects) { r in
                Text("\(r.redirects)").monospacedDigit().foregroundStyle(r.redirects > 1 ? StatusColor.warning : .plain)
            }.width(min: 50, ideal: 74)
            TableColumn("Canonical", value: \ChainRow.canonicals) { r in
                Text("\(r.canonicals)").monospacedDigit().foregroundStyle(r.canonicals > 1 ? StatusColor.warning : .plain)
            }.width(min: 50, ideal: 64)
            TableColumn("Код конечного", value: \ChainRow.finalStatus) { r in
                Text(r.finalStatus == 0 ? "–" : "\(r.finalStatus)").monospacedDigit()
                    .foregroundStyle(r.finalStatus == 200 ? StatusColor.ok : .error)
            }.width(min: 50, ideal: 70)
            TableColumn("Петля", value: \ChainRow.loop) { Text($0.loop).foregroundStyle(StatusColor.error) }.width(min: 40, ideal: 50)
            TableColumn("Входящие", value: \ChainRow.inlinks) { Text("\($0.inlinks)").monospacedDigit() }.width(min: 50, ideal: 64)
        }
    }

    private var redirectTable: some View {
        Table(redirectRows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("URL", value: \RedirectRow.url) { URLCell(url: $0.url, origin: session.displayOrigin) }.width(min: 180, ideal: 300)
            TableColumn("Код", value: \RedirectRow.status) { Text("\($0.status)").monospacedDigit().foregroundStyle(StatusColor.warning) }.width(min: 40, ideal: 50)
            TableColumn("Куда", value: \RedirectRow.target) { URLCell(url: $0.target, origin: session.displayOrigin) }.width(min: 160, ideal: 260)
            TableColumn("Конечный URL", value: \RedirectRow.finalURL) { URLCell(url: $0.finalURL, origin: session.displayOrigin) }.width(min: 160, ideal: 260)
            TableColumn("Код конечного", value: \RedirectRow.finalStatus) { r in
                Text(r.finalStatus == 0 ? "—" : "\(r.finalStatus)").monospacedDigit()
                    .foregroundStyle(r.finalStatus == 200 ? StatusColor.ok : .error)
            }.width(min: 50, ideal: 70)
            TableColumn("Шагов", value: \RedirectRow.hops) { r in
                Text("\(r.hops)").monospacedDigit().foregroundStyle(r.hops > 1 ? StatusColor.warning : .plain)
            }.width(min: 40, ideal: 50)
            TableColumn("Петля", value: \RedirectRow.loop) { Text($0.loop).foregroundStyle(StatusColor.error) }.width(min: 40, ideal: 50)
            TableColumn("Входящие", value: \RedirectRow.inlinks) { Text("\($0.inlinks)").monospacedDigit() }.width(min: 50, ideal: 64)
        }
    }
}

// MARK: - Проблемы

struct IssuesView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var selection: Int32?
    @State private var selectedIssue: IssueID?

    var body: some View {
        let t = session.data.config.thresholds
        let issues = session.analysis.issues
        let counts = IssueCounts(issues)
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                // Разбивка по уровням (P-730-8): на вкладке – только ошибки.
                if !issues.isEmpty {
                    HStack(spacing: 12) {
                        severityCount(.error, counts.errors, "ошибки")
                        severityCount(.warning, counts.warnings, "предупреждения")
                        severityCount(.notice, counts.notices, "замечания")
                    }
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .help("Находки – пары «проверка – страница»: на вкладке «Проблемы» число ошибок")
                }
                List(selection: $selectedIssue) {
                    ForEach(IssueGroup.allCases, id: \.self) { group in
                        let items = IssueID.allCases.filter { $0.group == group && !(issues[$0]?.isEmpty ?? true) }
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
                                        Text("\(issues[id]?.count ?? 0)").monospacedDigit().foregroundStyle(.secondary)
                                    }
                                    .tag(id)
                                }
                            }
                        }
                    }
                }
                .overlay {
                    if issues.isEmpty {
                        Text(session.rows.isEmpty ? "Пока нет данных" : "Проблем не найдено").foregroundStyle(.secondary)
                    }
                }
            }
            // Названия проверок короткие, место нужнее таблице страниц (P-730-6).
            .frame(minWidth: 280, idealWidth: 360, maxWidth: 480)

            IssueDetail(session: session, issue: selectedIssue, selection: $selection)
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

    func severityCount(_ severity: IssueSeverity, _ n: Int, _ title: String) -> some View {
        HStack(spacing: 4) {
            SeverityIcon(severity: severity)
            Text("\(n)").monospacedDigit()
            Text(title).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(n)")
    }
}

struct IssueDetail: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    let issue: IssueID?
    @Binding var selection: Int32?
    @State private var sortOrder: [KeyPathComparator<PageRow>] = []

    var body: some View {
        if let issue {
            let rows = rows(for: issue)
            let details = IssueDetails(session.data, session.analysis)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SeverityIcon(severity: issue.severity)
                    Text(issue.title(session.data.config.thresholds)).font(.headline)
                    Spacer()
                    Button { export(issue, rows) } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                        .help("Выгрузить страницы этой проверки в CSV (⌘E)")
                }
                let help = IssueHelp.text(issue)
                if !help.isEmpty {
                    Text(help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                (Text("Как исправить: ").bold() + Text(issue.howToFix(session.data.config.thresholds)))
                    .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Table(rows, selection: $selection, sortOrder: $sortOrder) {
                    // Значение – сразу после URL и шире адреса (P-730-6): смысл проверки в нём.
                    TableColumn("URL", value: \PageRow.url) { URLCell(url: $0.url, origin: session.displayOrigin) }.width(min: 160, ideal: 260)
                    TableColumn(detailTitle(issue)) { r in
                        let value = detailValue(issue, r, details)
                        Text(value).help(value)
                    }.width(min: 160, ideal: 400)
                    TableColumn("Код", value: \PageRow.status) { r in StatusText(row: r) }.width(min: 40, ideal: 50)
                    TableColumn("Уник. вход.", value: \PageRow.uniqueInlinks) { Text("\($0.uniqueInlinks)").monospacedDigit() }.width(min: 50, ideal: 70)
                    TableColumn("Глубина", value: \PageRow.depth) { Text($0.depthText).monospacedDigit() }.width(min: 40, ideal: 56)
                }
                .contextMenu(forSelectionType: PageRow.ID.self) { ids in
                    PageContextMenu(session: session, ids: ids)
                } primaryAction: { ids in
                    if let id = ids.first, let p = session.page(id) { Export.openInBrowser(p.url) }
                }
            }
            .padding(12)
            .onChange(of: app.exportTableRequest) { export(issue, rows) }
        } else {
            Text("Выберите проблему слева").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    func export(_ issue: IssueID, _ rows: [PageRow]) {
        let found = IssueDetails(session.data, session.analysis)
        let details = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, detailValue(issue, $0, found)) })
        let fix = issue.howToFix(session.data.config.thresholds)
        let cols: [CSVColumn<PageRow>] = [
            .init("URL") { $0.url },
            .init("Код") { $0.statusText },
            .init(detailTitle(issue)) { details[$0.id] ?? "" },
            .init("Уникальные входящие") { String($0.uniqueInlinks) },
            .init("Глубина") { $0.depthText },
            .init("Как исправить") { _ in fix },
        ]
        Export.save(rows, columns: cols, name: "issue-\(issue.rawValue).csv")
    }

    func detailTitle(_ i: IssueID) -> String {
        switch i {
        case .metaRefresh: return "Meta refresh"
        case .nonHTMLContentType: return "Content-Type"
        case .inMultipleSitemaps: return "Файлы sitemap"
        case .jsRenderedContent: return "Признаки"
        case .mixedContent: return "Ресурсы"
        case .nearDuplicateContent: return "Самая похожая страница"
        case .lowWordCount: return "Слова"
        case .urlTooLong: return "Длина"
        case .urlRepeatedSegment: return "Повтор"
        default: break
        }
        return switch i.group {
        case .title: "Title"
        case .description: "Description"
        case .h1, .headings: [.h2Missing, .h2TooLong, .h2Duplicate].contains(i) ? "H2" : "H1"
        case .responses: "Ответ"
        case .indexing: "Индексируемость"
        case .markup: "Разметка"
        case .hreflang: "hreflang"
        case .links: "Ссылки"
        case .urls: "Индексируемость"
        case .content: "Title"
        }
    }

    func detailValue(_ i: IssueID, _ r: PageRow, _ details: IssueDetails) -> String {
        if let text = details.text(i, page: r.id) { return text }
        switch i.group {
        case .title: return r.title.isEmpty ? "—" : "\(r.title) (\(r.titleLength))"
        case .description: return r.description.isEmpty ? "—" : "\(r.description) (\(r.descriptionLength))"
        case .h1, .headings:
            switch i {
            case .h1TooLong: return "\(r.h1) (\(r.h1.count))"
            case .h2TooLong, .h2Duplicate: return "\(r.h2) (\(r.h2.count))"
            case .h2Missing: return r.h2Count == 0 ? "H2: 0" : "только в исключённых блоках: \(r.h2Count)"
            default: return r.headingIssues.isEmpty ? r.h1 : "\(r.h1) · \(r.headingIssues)"
            }
        case .responses:
            switch i {
            case .metaRefresh: return session.page(r.id)?.html?.metaRefreshSummary ?? ""
            case .nonHTMLContentType: return session.page(r.id)?.headers["content-type"] ?? "заголовка нет"
            default: return r.redirectTarget.isEmpty ? "\(r.statusText), \(r.responseMs) мс" : "→ \(r.redirectTarget)"
            }
        case .markup: return session.page(r.id)?.html?.headMarkupSummary ?? ""
        case .indexing:
            switch i {
            case .inMultipleSitemaps: return (session.data.sitemapFiles[r.id] ?? []).map(URLNormalizer.display).joined(separator: " | ")
            case .canonicalMultipleSame, .canonicalMultipleDifferent:
                let targets = session.analysis.metrics[r.id]?.canonicalTargets ?? []
                return targets.map { session.displayURL($0) }.joined(separator: " | ")
            case .canonicalRelative: return (session.page(r.id)?.html?.canonicals ?? []).joined(separator: " | ")
            default: return r.canonical.isEmpty ? r.indexability : "\(r.indexability) → \(r.canonical)"
            }
        case .hreflang:
            return (session.page(r.id)?.html?.hreflang ?? []).map(\.lang).joined(separator: ", ")
        case .links:
            let m = session.analysis.metrics[r.id]
            switch i {
            case .brokenInternalLinks: return "битых: \(m?.brokenOutlinks ?? 0)"
            case .linksToRedirects: return "на редирект: \(m?.redirectOutlinks ?? 0)"
            case .internalNofollow: return "nofollow: \(m?.nofollowOutlinks ?? 0)"
            // У тупика все внутренние исходящие — ссылки на себя.
            case .noInternalOutlinks: return "на себя: \(m?.outInternal ?? 0), внешних: \(m?.outExternal ?? 0)"
            default: return "входящих: \(r.inlinks), уникальных: \(r.uniqueInlinks)"
            }
        case .urls: return r.indexability
        case .content:
            switch i {
            case .imagesWithoutAlt: return "без alt: \(r.imagesWithoutAlt)"
            case .imagesEmptyAlt: return "пустой alt: \(r.imagesEmptyAlt)"
            case .imagesLongAlt: return "длинный alt: \(r.imagesLongAlt)"
            case .jsRenderedContent: return session.page(r.id)?.html?.jsRenderingSummary ?? ""
            default: return r.title
            }
        }
    }

    func rows(for issue: IssueID) -> [PageRow] {
        let ids = Set(session.analysis.issues[issue] ?? [])
        var rows = session.rows.filter { ids.contains($0.id) }
        if !sortOrder.isEmpty { rows.sort(using: sortOrder) }
        return rows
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

enum IssueHelp {
    static func text(_ i: IssueID) -> String {
        switch i {
        case .titleTooShort, .titleTooLong, .descriptionTooShort, .descriptionTooLong, .h1TooLong, .h2TooLong, .imagesLongAlt:
            "Пороги длины – рабочие ориентиры, а не нормы Яндекса или Google. Меняются в «Порогах и настройках»."
        case .titleDuplicate, .descriptionDuplicate, .h1Duplicate:
            "Сравниваются только индексируемые страницы с кодом 200. Во время обхода число растёт."
        case .duplicateContent:
            "Сравниваются только индексируемые страницы с кодом 200, текст – без меню, шапки и подвала: список блоков меняется в настройках нового обхода, «Область контента». В обходах до 2026-12-21 сравнивается весь текст, поэтому копии с разным меню там не найдены. Во время обхода число растёт."
        case .h2Duplicate:
            "Сравниваются только индексируемые страницы с кодом 200. Во время обхода число растёт. Берётся первый H2 вне меню, шапки и подвала – список блоков меняется в настройках нового обхода, «Область контента». В обходах до 2026-12-21 – первый H2 на странице, и часто это заголовок блока в подвале. Если в браузере первый H2 другой, H2 текста вставляет JavaScript: SEOpars читает HTML ответа сервера, как робот без отрисовки. Проверьте страницу на вкладке «JavaScript» инспектора и посмотрите проблему «Похоже, часть содержимого рисует JavaScript»."
        case .h1Missing:
            "Если в браузере H1 есть, а здесь нет – его вставляет JavaScript: SEOpars читает HTML ответа сервера, как робот без отрисовки. Проверьте страницу на вкладке «JavaScript» инспектора и посмотрите проблему «Похоже, часть содержимого рисует JavaScript»."
        case .brokenInternalLinks:
            "Страницы, на которых есть ссылки на адреса с кодом 4xx/5xx или ошибкой. Сами ссылки — во вкладке «Исходящие» инспектора или в «Ссылках» с фильтром «Битые»."
        case .linksToRedirects:
            "Ссылку лучше заменить на конечный адрес редиректа. Список — «Ссылки» → «На редирект»."
        case .orphanPages:
            "Адрес есть в sitemap, но ни одна обойдённая страница на него не ссылается. Если в браузере ссылки на страницу есть, а здесь их нет, их вставляет JavaScript: SEOpars читает HTML ответа сервера, как робот без отрисовки. Проверьте страницу на вкладке «JavaScript» инспектора и посмотрите проблему «Похоже, часть содержимого рисует JavaScript»."
        case .jsRenderedContent:
            "Признаки по HTML ответа сервера: в скриптах страницы не меньше 20 адресов этого сайта, которых нет среди ссылок <a>, и их больше, чем самих ссылок; или в HTML меньше 10 слов при подключённых скриптах. При обходе SEOpars JavaScript не выполняет, поэтому это подсказка, а не замер: точный ответ для одной страницы даёт вкладка «JavaScript» инспектора. Пустую страницу со скриптами отдаёт и защита от роботов. Содержимое, которое скрипт догружает запросом к серверу, по этим признакам не видно. В обходах до 2026-12-02 признаки не записывались – нужен повторный обход."
        case .deepPages:
            "Глубина — кратчайший путь в кликах от стартовой страницы по ссылкам и редиректам."
        case .nofollowInlinksOnly:
            "Индексируемая страница, на которую все внутренние ссылки с других страниц стоят с rel=\"nofollow\". Считаются ссылки с обойдённых страниц, только в режиме «паук». Источники — вкладка «Входящие» инспектора."
        case .nonIndexableInlinksOnly:
            "Индексируемая страница, на которую ссылаются только неиндексируемые страницы: с noindex или с canonical на другой адрес. Считаются ссылки с обойдённых страниц, только в режиме «паук». Источники — вкладка «Входящие» инспектора."
        case .noInternalOutlinks:
            "На странице нет ссылок на другие внутренние страницы. Ссылка на саму себя и внешние ссылки не в счёт. Ссылки, которые строит JavaScript, без отрисовки не видны."
        case .tooManyInternalOutlinks, .tooManyExternalOutlinks:
            "Считаются все ссылки <a> на странице, с повторами, как в колонках «Исходящие» таблицы «Страницы». Порог – рабочий ориентир (значение Screaming Frog), а не норма Яндекса или Google. Меняется в «Порогах и настройках»."
        case .localhostLinks:
            "Внешние ссылки на localhost и 127.0.0.1. Если сам сайт обходится по локальному адресу, его внутренние ссылки не в счёт."
        case .protocolRelativeLinks:
            "Адрес в коде начинается с «//», внутренний или внешний. В таблице – цель с протоколом этой страницы. Признак записывается с 2026-12-21, в более старых обходах проверка молчит."
        case .blankWithoutNoopener:
            "Только внешние ссылки: своя страница в новой вкладке не опасна. Хватает любого из значений noopener и noreferrer. Современные браузеры сами считают такую ссылку noopener (MDN, проверено 2026-12-21), поэтому это замечание, а не ошибка. Признак записывается с 2026-12-21, в более старых обходах проверка молчит."
        case .emptyAnchors:
            "Внутренние ссылки без текста: пустой <a>, картинка без alt, одни знаки или стрелки. Если текста нет, анкором считается alt картинки, затем aria-label и title ссылки. Ссылка страницы на саму себя не в счёт. В обходах до 2026-12-21 подписи aria-label и title у картинок-ссылок и alt у <area> не записывались, поэтому там возможны лишние срабатывания."
        case .nonDescriptiveAnchors:
            "Внутренние ссылки, у которых весь анкор – фраза из списка: «подробнее», «здесь», «read more». Регистр, «ё» и знаки по краям не важны. Список – предположение, меняется в «Порогах и настройках». Ссылка страницы на саму себя не в счёт."
        case .insecureLinks:
            "Страница открыта по https, а ссылка ведёт на этот же сайт по http://. Внешние ссылки на http:// не в счёт."
        case .mixedContent:
            "Картинки, скрипты, стили, iframe, видео и звук с адресом http:// на https-странице, адреса без повторов. Скрипты, стили, iframe и картинки из srcset браузер блокирует, картинки из src, видео и звук пробует загрузить по https (MDN, проверено 2026-12-21). Картинки из CSS и то, что загружает JavaScript, не видны. Данные записываются с 2026-12-21, в более старых обходах проверка молчит."
        case .urlUnderscore, .urlDoubleSlash, .urlSpace, .urlRepeatedSegment:
            "HTML-страницы с кодом 200. Подчёркивание, двойной слэш и повтор ищутся в пути, без параметров; пробел (%20) – во всём адресе. Повтор – одна и та же часть пути два раза подряд, числа не в счёт: /2025/12/12/ – это дата. Кириллица и заглавные буквы проблемой не считаются."
        case .urlTooLong:
            "Длина всего адреса в том виде, в каком он показан в таблице: кириллическая буква – один символ, а не шесть (%D0%BA). Порог – рабочий ориентир (значение Screaming Frog), а не норма Яндекса или Google. Меняется в «Порогах и настройках»."
        case .urlParameters:
            "HTML-страницы с кодом 200, у которых в адресе остались параметры после «Игнорировать параметры» (utm_*, yclid и другие) и Clean-param. В колонке – индексируемость: если страница уже закрыта или canonical ведёт на адрес без параметров, исправлять нечего."
        case .urlInternalSearch:
            "HTML-страницы с кодом 200, у которых в пути есть сегмент search (/search, /search.php) или в адресе параметр s. В колонке – индексируемость: если страница уже закрыта от индексации, исправлять нечего."
        case .urlVariantDuplicate:
            "Адреса отличаются только слэшем на конце или регистром и оба отдают 200. Нужен редирект или canonical."
        case .headingSkippedLevel:
            "Уровень заголовка вырос больше чем на один шаг (H2 → H4). Скрытые стилями заголовки без отрисовки CSS не определяются."
        case .noindex:
            "Учитываются meta robots, meta для выбранного робота и X-Robots-Tag."
        case .lowWordCount:
            "Считается видимый текст без script, style, noscript, svg и без меню, шапки и подвала: список блоков меняется в настройках нового обхода, «Область контента». <header> и <footer> внутри <main> и <article> – часть текста. Если вне этих блоков текста нет, страница считается целиком, это видно в колонке. В обходах до 2026-12-21 в счёт идут и меню, и подвал."
        case .h2Missing:
            "H2 нет в тексте страницы. Заголовки из меню, шапки и подвала не в счёт – список блоков меняется в настройках нового обхода, «Область контента». В обходах до 2026-12-21 считаются все H2 страницы."
        case .nearDuplicateContent:
            "Доля общего текста: текст без меню, шапки и подвала режется на тройки слов подряд, и сравнивается, сколько троек общих. Одно другое предложение из 30 – это около 95 %. Процент – оценка: обычно точна до 1–2 пунктов, а у страницы, похожей сразу на тысячи, завышена на 3–4. В колонке – самая похожая из найденных страниц: у страницы, похожей сразу на сотни, она может быть не единственной и не самой близкой, а если сходство у самого порога, часть таких страниц не отмечается. Полные дубли – в своей проверке, тексты короче 50 слов не сравниваются. Порог и «только индексируемые» меняются в «Порогах и настройках» без повторного обхода. Данные записываются с 2026-12-21, в более старых обходах проверка молчит."
        case .brokenAnchors:
            "Ссылки #id внутри страницы и на другие страницы этого сайта, когда на целевой странице нет ни такого id, ни <a name>. Проверяются цели, HTML которых разобран в этом обходе. Не в счёт: #, #top, указатели на текст (#:~:text=) и команды скриптам (#!…, #/…, #popup:…, #tab=…), а также страницы, которые похоже рисует JavaScript. Якорь, который добавляет скрипт, в HTML ответа сервера не виден. Данные записываются с 2026-12-21, в более старых обходах проверка молчит."
        case .blockedByRobots:
            "Адрес закрыт правилами robots.txt для выбранного робота и не загружался. Какое правило сработало — колонка «Правило robots.txt» в «Страницах»."
        case .imagesEmptyAlt:
            "Пустой alt допустим для декоративных картинок: программы чтения с экрана их пропускают. Проверьте, что среди них нет содержательных."
        case .canonicalMissing:
            "Canonical нет ни в HTML, ни в заголовке Link."
        case .canonicalMultipleSame, .canonicalMultipleDifferent:
            "Учитываются canonical из HTML и заголовка Link. Адреса сравниваются после нормализации: относительный и полный адрес одной страницы — одинаковые."
        case .canonicalRelative:
            "Google поддерживает относительный адрес в canonical, но советует указывать полный."
        case .hreflangNoReturn, .hreflangTargetNon200, .hreflangNoSelf:
            "Проверяются цели hreflang, загруженные в этом обходе. Обходы до 2026-11-11 связей hreflang не хранят — нужен повторный обход."
        case .hreflangInvalidCode:
            "Язык — ISO 639-1, регион — ISO 3166-1 alpha-2 через дефис: en-GB, а не en-UK; ru, а не ru-RUS."
        case .metaRefresh:
            "Учитывается <meta http-equiv=\"refresh\"> на HTML-странице с кодом 200. Адрес перехода — в колонке и в инспекторе. По meta refresh обходчик не переходит: страница, на которую ведёт только он, в обход не попадёт."
        case .nonHTMLContentType:
            "Ответ начинается как HTML-документ, а заголовок Content-Type — text/plain или его нет. Страницу с text/plain SEOpars не разбирает, как не разбирает её браузер; без заголовка — разбирает."
        case .notInSitemap:
            "Индексируемые HTML-страницы с кодом 200, которых нет ни в одном загруженном файле sitemap. Если sitemap не загрузился или выключен в настройках, проверка молчит."
        case .inMultipleSitemaps:
            "Адрес записан в двух и более файлах sitemap, файлы — в колонке и в инспекторе. Файлы по адресам записываются с 2026-11-12, в более старых обходах проверка молчит."
        case .headInvalidElement:
            "Читается исходный HTML до исправления разметки. Голова страницы — от начала до </head> или <body>. По Google Search Central, на первом недопустимом элементе Google считает <head> законченным и дальше его не читает (проверено 2026-11-12). Содержимое <noscript> не проверяется: при включённом JavaScript браузер читает его как текст."
        case .headBodyMultiple, .headBodyMissing:
            "Теги считаются в исходном HTML без комментариев и содержимого script, style, template, noscript. Обходы старше 2026-11-12 этих данных не хранят — нужен повторный обход."
        default:
            ""
        }
    }
}

// MARK: - Обзор

struct OverviewView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession

    var body: some View {
        let s = session.stats
        let a = session.analysis
        let indexable = a.metrics.values.filter { $0.indexability.isIndexable }.count
        let content = session.data.pages.filter(\.isContentPage).count
        let internalLinks = session.data.links.filter { !$0.external && ($0.kind == .anchor || $0.kind == .image) }.count
        let avgTime = session.data.pages.isEmpty ? 0 : session.data.pages.map(\.responseTimeMs).reduce(0, +) / session.data.pages.count
        let t = session.data.config.thresholds
        let grid = [GridItem(.adaptive(minimum: 170), spacing: 12)]
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Строки счётчиков на «Обзоре» нет (P-730-9): плитки её повторяют. Пометка о промежуточных данных – здесь.
                if !session.analysisIsFinal {
                    Label(StatsBar.provisionalText, systemImage: "hourglass").font(.callout).foregroundStyle(.secondary)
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
                        Tile(title: "HTML с кодом 200", value: content) { app.showPages(.content) }
                        Tile(title: "Индексируются", value: indexable) { app.showPages(.indexable) }
                        Tile(title: "Редиректы 3xx", value: s.status3xx, color: .warning) { app.showPages(.redirects) }
                        // Без перехода: «Ссылки» считают все виды ссылок и показывают до 5000 строк, число не совпадёт.
                        Tile(title: "Внутренних ссылок", value: internalLinks)
                        Tile(title: "URL в sitemap", value: session.data.sitemapIds.count) { app.showPages(.inSitemap) }
                        Tile(title: "Среднее время ответа", text: "\(avgTime) мс")
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Главные проблемы").font(.headline)
                        Spacer()
                        Button("Все проблемы") { app.crawlTab = .issues }
                    }
                    let top = IssueID.allCases
                        .compactMap { id -> (IssueID, Int)? in
                            let n = a.issues[id]?.count ?? 0
                            return n > 0 ? (id, n) : nil
                        }
                        .sorted { ($0.0.severity, -$0.1) < ($1.0.severity, -$1.1) }
                        .prefix(12)
                    if top.isEmpty {
                        Text(session.rows.isEmpty ? "Данных пока нет" : "Проблем не найдено").foregroundStyle(.secondary)
                    }
                    ForEach(Array(top), id: \.0) { id, n in
                        // Строка – кнопка (P-730-1): «Проблемы» с этой проверкой. Число рядом с названием (P-730-9).
                        Button { app.showIssue(id) } label: {
                            HStack(spacing: 8) {
                                SeverityIcon(severity: id.severity)
                                Text(id.title(t))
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

                if let robots = session.data.robotsText {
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

    init(title: String, value: Int, color: StatusColor = .plain, action: (() -> Void)? = nil) {
        self.title = title
        self.text = "\(value)"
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
