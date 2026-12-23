import AppKit
import SEOparsCore
import SwiftUI

enum PageTableKind: String {
    case pages, meta, headings

    var filters: [PageFilter] {
        switch self {
        case .pages: [.all, .ok, .content, .indexable, .nonIndexable, .redirects, .errors, .clientError, .serverError, .noResponse,
                      .blocked, .notChecked, .inSitemap, .html, .deep, .orphans, .withSchema, .noSchema]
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
            Text("Не удалось прочитать файл обхода: \(error.localizedDescription)")
                .font(.caption)
                .foregroundStyle(StatusColor.error)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
        }
    }
}

/// Строки над таблицей, где показаны только первые: сколько их, где остальные (`rest`) и почему она не прочиталась.
struct FirstRowsNote<Row: Identifiable & Sendable>: View where Row.ID: Sendable {
    let list: RowList<Row>
    let rest: String

    var body: some View {
        if list.matched > list.ids.count {
            Text("В таблице первые \(list.ids.count) из \(list.matched). \(rest)")
                .font(.caption)
                .foregroundStyle(StatusColor.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
        }
        ReadError(list.error)
    }
}

/// Кнопка «Экспорт таблицы». Она же выполняет пункт меню и ⌘E, а он активен, только пока такая кнопка на экране (P-747-48). Отмечается в `AppModel`,
/// а не через `focusedSceneValue`: от фокуса – в таблице, поиске или инспекторе – ничего не зависит.
struct TableExportButton: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    let help: String
    let action: () -> Void
    @State private var id = UUID()

    var body: some View {
        Button(action: action) { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
            .help("\(help) (⌘E)")
            .disabled(session.summary == nil)
            // По id, а не счётчиком: при смене вкладки новая кнопка появляется раньше, чем исчезает прежняя.
            .onAppear { app.exportButtons.insert(id) }
            .onDisappear { app.exportButtons.remove(id) }
            .onChange(of: app.exportTableRequest) { action() }
    }
}

/// Таблица страниц: вкладки «Страницы», «Мета-теги», «Заголовки».
struct PagesTableView: View {
    struct Query: Hashable, Sendable {
        var filter = PageFilter.all
        /// Тип schema.org при фильтре «Есть микроразметка»; nil – любой.
        var schemaType: String?
        /// Номер своего поля при фильтрах «Своё поле пустое» и «Своё поле заполнено»; nil – любое.
        var field: Int?
        var search = ""
        var sort: [ColumnSort<PageSortKey>] = []

        /// Одно и для таблицы, и для её выгрузки.
        func order(_ reader: CrawlReader) throws -> [Int32] {
            try reader.order(filter: filter, search: search, schemaType: filter == .withSchema ? schemaType : nil, field: field, sortedBy: sort)
        }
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
                    ForEach(kind.filters + (fields.isEmpty ? [] : [.fieldEmpty, .fieldFilled])) { Text($0.title).tag($0) }
                }
                .frame(width: 300)
                if query.filter == .withSchema { SchemaTypePicker(session: session, selection: $query.schemaType) }
                if [.fieldEmpty, .fieldFilled].contains(query.filter) {
                    Picker("Поле", selection: $query.field) {
                        Text("Любое").tag(Int?.none)
                        ForEach(Array(fields.enumerated()), id: \.offset) { Text($1.title).tag(Int?.some($0)) }
                    }
                    .frame(maxWidth: 240)
                }
                TextField("Поиск по URL, title, H1", text: $query.search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                    .focused($searchFocused)
                DelayedProgress(list.isUpdating)
                Spacer()
                Text("\(list.ids.count) из \(session.reader?.pageCount ?? 0)").foregroundStyle(.secondary).monospacedDigit()
                TableExportButton(session: session, help: "Выгрузить эту таблицу в CSV с текущим фильтром и сортировкой", action: export)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            ReadError(list.error)
            LazyTable(list: list, columns: columns, selection: $selection, sort: $query.sort, saved: savedColumns,
                      open: { Export.openInBrowser($0.rawURL) }) { PageContextMenu(row: $0) }
                .overlay {
                    // Иначе «0 страниц» в старом обходе читалось бы как «разметки нет нигде» или «есть везде».
                    if [.withSchema, .noSchema].contains(query.filter), list.ids.isEmpty, !list.isUpdating {
                        Text("Таких страниц нет. В обходах до 22.12.2026 микроразметка не записывалась").foregroundStyle(.secondary)
                    }
                }
        }
        .onAppear {
            // Вкладку уже открывали: её состояние живёт, пока открыт обход, и начальный фильтр на него не действует.
            if kind == .pages, let f = app.pagesFilterToShow {
                (query.filter, query.schemaType, query.field) = (f, nil, nil)
                app.pagesFilterToShow = nil
            }
        }
        .task(id: Reload(query: query, revision: session.revision)) {
            guard let reader = session.reader else { return }
            let q = query
            await list.show(for: q, order: { try q.order(reader) }) { try reader.rows($0) }
        }
        .onChange(of: app.searchFocusRequest) { searchFocused = true }
    }

    /// Свои поля обхода – только на «Страницах». Из настроек, а не из файла: колонки таблица создаёт один раз, когда файл ещё может читаться.
    private var fields: [CustomField] { kind == .pages ? session.config.customFields : [] }

    /// У обхода со своими полями место и ширина колонок запоминаются отдельно: набор колонок другой, и общая запись портилась бы.
    private var savedColumns: String { (["columns.\(kind.rawValue)"] + fields.map(\.title)).joined(separator: "|") }

    private var columns: [LazyColumn<PageRow, PageSortKey>] {
        let summary = session.reader?.summary
        var columns = kind.columns(origin: session.displayOrigin, thresholds: session.thresholds, weightScale: weightScale,
                                   graphPages: summary?.graph?.pages ?? 0).map(\.forPages)
        // После URL, кода и индексируемости: дальше таблица шире окна.
        if !fields.isEmpty { columns.insert(contentsOf: CustomField.columns(fields), at: 3) }
        return columns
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
            try export.writePages(columns, ids: q == Query() ? nil : q.order(export.reader), to: url)
        }
    }
}

/// Какой тип schema.org показать (P-1065): типы этого обхода, сначала самые частые.
struct SchemaTypePicker: View {
    let session: CrawlSession
    @Binding var selection: String?
    @State private var types: [(name: String, pages: Int)] = []

    var body: some View {
        Picker("Тип", selection: $selection) {
            Text("Любой").tag(String?.none)
            // Выбранный – и пока список читается, и если в новых результатах его уже нет.
            if let selection, !types.contains(where: { $0.name == selection }) { Text(selection).tag(String?.some(selection)) }
            ForEach(types, id: \.name) { Text("\($0.name) · \($0.pages)").tag(String?.some($0.name)) }
        }
        .frame(maxWidth: 240)
        .task(id: session.revision) {
            if let reader = session.reader, let found = try? await reader.background({ try $0.schemaTypes() }) { types = found }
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
