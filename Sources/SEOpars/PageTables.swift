import AppKit
import SEOparsCore
import SwiftUI

enum PageTableKind: String {
    case pages, meta, headings

    var filters: [PageFilter] {
        switch self {
        case .pages: [.all, .ok, .content, .indexable, .nonIndexable, .redirects, .errors, .clientError, .serverError, .noResponse,
                      .blocked, .notChecked, .inSitemap, .html, .deep, .orphans]
        case .meta: [.all, .indexable, .noTitle, .titleLength, .noDescription, .descriptionLength, .noCanonical, .canonicalOther]
        case .headings: [.all, .indexable, .noH1, .multipleH1, .headingIssues]
        }
    }
}

/// Когда перечитать таблицу: сменился запрос пользователя или пришли новые результаты. В сам запрос номер результатов не входит: по нему `RowList`
/// понимает, что на экране должно остаться то же место.
struct Reload<Query: Hashable>: Equatable {
    var query: Query
    var revision: Int
}

/// Кружок ожидания. Появляется, только если ждать дольше трети секунды: на обычном обходе он бы лишь мигал.
struct DelayedProgress: View {
    let active: Bool
    @State private var visible = false

    init(_ active: Bool) { self.active = active }

    var body: some View {
        ZStack { if visible { ProgressView().controlSize(.small) } }
            .task(id: active) {
                if active { try? await Task.sleep(for: .milliseconds(300)) }
                if !Task.isCancelled { visible = active }
            }
    }
}

/// Почему таблица не прочиталась: прежние строки при этом остаются на месте.
struct ReadError: View {
    let error: (any Error)?

    init(_ error: (any Error)?) { self.error = error }

    var body: some View {
        if let error {
            Text("Не удалось прочитать файл обхода: \(String(describing: error))")
                .font(.caption)
                .foregroundStyle(StatusColor.error)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
        }
    }
}

/// Таблица страниц: вкладки «Страницы», «Мета-теги», «Заголовки».
struct PagesTableView: View {
    struct Query: Hashable, Sendable {
        var filter = PageFilter.all
        var search = ""
        var sort: [ColumnSort<PageColumn>] = []
    }

    @Environment(AppModel.self) private var app
    let session: CrawlSession
    let kind: PageTableKind
    @Binding var selection: Int32?
    @State private var list = RowList<PageRow>()
    @State private var query: Query
    @FocusState private var searchFocused: Bool
    @AppStorage("weightScale") private var weightScale = WeightScale.average

    /// `filter` – от плитки «Обзора»: до первого показа, иначе на миг показались бы все страницы.
    init(session: CrawlSession, kind: PageTableKind, selection: Binding<Int32?>, filter: PageFilter? = nil) {
        (self.session, self.kind) = (session, kind)
        _selection = selection
        _query = State(initialValue: Query(filter: filter ?? .all))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Фильтр", selection: $query.filter) {
                    ForEach(kind.filters) { Text($0.title).tag($0) }
                }
                .frame(width: 300)
                TextField("Поиск по URL, title, H1", text: $query.search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                    .focused($searchFocused)
                DelayedProgress(list.isUpdating)
                Spacer()
                Text("\(list.ids.count) из \(session.reader?.pageCount ?? 0)").foregroundStyle(.secondary).monospacedDigit()
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить эту таблицу в CSV с текущим фильтром и сортировкой (⌘E)")
                    .disabled(session.summary == nil)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            ReadError(list.error)
            LazyTable(list: list, columns: columns, selection: $selection, sort: $query.sort, saved: "columns.\(kind.rawValue)",
                      open: { Export.openInBrowser($0.rawURL) }) { PageContextMenu(row: $0) }
        }
        .onAppear {
            // Вкладку уже открывали: её состояние живёт, пока открыт обход, и начальный фильтр на него не действует.
            if kind == .pages, let f = app.pagesFilterToShow {
                query.filter = f
                app.pagesFilterToShow = nil
            }
        }
        .task(id: Reload(query: query, revision: session.revision)) {
            guard let reader = session.reader else { return }
            let q = query
            await list.show(for: q, order: { try reader.order(filter: q.filter, search: q.search, sort: q.sort) }) { try reader.rows($0) }
        }
        .onChange(of: app.searchFocusRequest) { searchFocused = true }
        .onChange(of: app.exportTableRequest) { export() }
    }

    private var columns: [PageTableKind.Column] {
        let summary = session.reader?.summary
        return kind.columns(origin: session.displayOrigin, thresholds: summary?.thresholds ?? session.config.thresholds, weightScale: weightScale,
                            graphPages: summary?.graph?.pages ?? 0)
    }

    private func export() {
        let (kind, q) = (kind, query)
        Export.save(session, name: "\(kind.rawValue).csv") { export, url in
            let columns = switch kind {
            case .pages: export.pageColumns
            case .meta: CSVColumns.meta
            case .headings: CSVColumns.headings
            }
            // Порядок – заново, а не показанный: таблица могла ещё не успеть за последним фильтром.
            try export.writePages(columns, ids: q == Query() ? nil : export.reader.order(filter: q.filter, search: q.search, sort: q.sort), to: url)
        }
    }
}

struct PageContextMenu: View {
    let row: PageRow

    var body: some View {
        Button("Открыть в браузере") { Export.openInBrowser(row.rawURL) }
        Button("Скопировать URL") { Export.copy(row.url) }
        Button("Скопировать URL (закодированный)") { Export.copy(row.rawURL) }
    }
}
