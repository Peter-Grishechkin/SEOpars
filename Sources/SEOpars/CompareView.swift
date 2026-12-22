import AppKit
import SEOparsCore
import SwiftUI

// Сравнение открытого обхода («после») с другим («до»), P-1064. Считает и читает ядро, `CrawlComparison.swift`.

extension CrawlSession {
    /// Обход стоит, проверки посчитаны.
    var canCompare: Bool { summary != nil && analysisIsFinal && !isRunning }
}

/// Сравнение живёт, пока открыт экран обхода: ушли с вкладки – результат и расчёт на месте.
@MainActor @Observable
final class CompareModel {
    private(set) var result: CrawlComparison?
    /// Обход «до» из `result`.
    private(set) var before: CrawlStore.Summary?
    /// Что сейчас считается; nil – ничего.
    private(set) var stage: String?
    private(set) var problem: String?
    /// Растёт с каждым результатом: таблица понимает, что пора перечитать строки.
    private(set) var revision = 0
    var isChoosing = false
    /// Прошлый выбор: с ним же сравнение пересчитывается после новых порогов.
    private(set) var file: URL?
    private(set) var options = CrawlComparison.Options()
    /// Список, проверка, поиск и сортировка на вкладке. Здесь, а не в `CompareView`: SwiftUI забывает состояние вкладки, когда с неё уходят.
    var query = CompareQuery()
    /// Страница обхода «до» в инспекторе и строка таблицы, которая её показала.
    var beforePage: Int32? { didSet { if beforePage == nil { beforeRow = nil } } }
    private(set) var beforeRow: Int32?
    @ObservationIgnored private var task: Task<Void, Never>?

    func showBefore(_ page: Int32, row: Int32) { (beforePage, beforeRow) = (page, row) }

    func start(_ session: CrawlSession, with file: URL, _ options: CrawlComparison.Options) {
        guard session.canCompare, let after = session.reader else { return }
        cancel()
        (self.file, self.options, problem, stage) = (file, options, nil, "Читаю обход «до»")
        task = Task {
            do {
                let made = try await Self.make(file, after, options) { text in Task { @MainActor in if self.stage != nil { self.stage = text } } }
                guard !Task.isCancelled else { return }
                (result, before, stage, beforePage) = (made.0, made.1, nil, nil)
                revision += 1
            } catch {
                guard !Task.isCancelled else { return }
                stage = nil
                if !(error is CancellationError) { problem = (error as? StoreError)?.description ?? error.localizedDescription }
            }
        }
    }

    /// Прежний результат остаётся на экране.
    func cancel() {
        task?.cancel()
        (task, stage) = (nil, nil)
    }

    /// Проверки открытого обхода посчитаны заново: прежние результаты в его файле заменены, и читать их сравнению уже нельзя.
    func refresh(_ session: CrawlSession) {
        if let file, result != nil || stage != nil { start(session, with: file, options) }
    }

    private nonisolated static func make(_ file: URL, _ after: CrawlReader, _ options: CrawlComparison.Options, _ onStage: @escaping @Sendable (String) -> Void) async throws
        -> (CrawlComparison, CrawlStore.Summary?) {
        (try CrawlComparison.make(before: file, after: after, options: options, onStage: onStage), CrawlStore.summary(at: file))
    }
}

/// Запросы «Сравнить с обходом…» из меню и боковой панели, выбор обхода и пересчёт – на экране обхода, а не на вкладке: её может и не быть.
struct CompareRequests: ViewModifier {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Bindable var model: CompareModel

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $model.isChoosing) { CompareSheet(session: session, model: model) }
            .onChange(of: Ready(request: app.compareRequest, canCompare: session.canCompare), initial: true) { _, now in
                guard now.canCompare, let request = now.request else { return }
                app.compareRequest = nil
                switch request {
                case .choose: model.isChoosing = true
                case .file(let url): model.start(session, with: url, .init())
                }
            }
            .onChange(of: session.revision) { if session.canCompare { model.refresh(session) } }
            .onDisappear { model.cancel() }
    }

    private struct Ready: Equatable { var request: AppModel.CompareRequest?, canCompare: Bool }
}

// MARK: - Вкладка

struct CompareView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Bindable var model: CompareModel
    @Binding var selection: Int32?
    @State private var list = RowList<CompareRow>()
    @State private var showNotes = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        Group {
            if let c = model.result { content(c) } else { start }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: app.searchFocusRequest) { searchFocused = true }
        .onChange(of: app.exportTableRequest) { exportTable() }
    }

    private var start: some View {
        VStack(spacing: 12) {
            if let stage = model.stage {
                ProgressView(stage)
                Button("Отменить") { model.cancel() }
            } else {
                Text("Что изменилось после релиза или переезда: новые, пропавшие и изменившиеся страницы, исправленные и новые проблемы. Открытый обход – «после», выберите обход «до».")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
                Button("Сравнить с обходом…") { model.isChoosing = true }.disabled(!session.canCompare)
                if !session.canCompare { Text("Сравнить можно, когда обход стоит и проверки посчитаны").font(.callout).foregroundStyle(.secondary) }
                if let problem = model.problem { Text(problem).foregroundStyle(StatusColor.error).textSelection(.enabled).frame(maxWidth: 640) }
            }
        }
        .padding(12)
    }

    private func content(_ c: CrawlComparison) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            header(c)
            notes(c.summary)
            // Готовые списки (SPEC): с чего начинать смотреть.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 6) {
                ForEach(CompareList.ready) { list in
                    ReadyList(list: list, count: c.summary.count(list), selected: model.query.list == list && model.query.issue == nil) { (model.query.list, model.query.issue) = (list, nil) }
                }
            }
            filters(c.summary)
            ReadError(list.error)
            LazyTable(list: list, columns: CompareRow.columns(field: model.query.issue == nil ? model.query.list.field : nil, origin: session.displayOrigin, before: c.before.origin),
                      selection: selectedRow, sort: $model.query.sort, saved: "columns.compare", open: { Export.copyURL($0) }) { row in
                Button("Скопировать URL") { Export.copyURL(row) }
                if let page = row.before, row.after != nil { Button("Показать в инспекторе страницу «до»") { model.showBefore(page.id, row: row.id) } }
            }
            .overlay { if list.ids.isEmpty, !list.isUpdating, list.version > 0 { Text(emptyText(c.summary)).foregroundStyle(.secondary) } }
        }
        .padding(.horizontal, 12)
        .task(id: Reload(query: model.query, revision: model.revision)) {
            guard let c = model.result else { return }
            let q = model.query
            await list.show(for: q, order: { try await Self.order(c, q) }) { try c.rows($0) }
        }
    }

    private nonisolated static func order(_ c: CrawlComparison, _ q: CompareQuery) async throws -> [Int32] { try c.order(q) }

    /// Строка страницы «после» открывает её в инспекторе, пропавшей – страницу обхода «до».
    private var selectedRow: Binding<Int32?> {
        Binding { model.beforeRow ?? selection } set: { row in
            if let row, let page = CrawlComparison.beforeId(row) { model.showBefore(page, row: row) } else {
                model.beforePage = nil
                selection = row
            }
        }
    }

    private func header(_ c: CrawlComparison) -> some View {
        HStack(spacing: 8) {
            Text("До:").foregroundStyle(.secondary)
            Text([model.before.map { URLNormalizer.display($0.startURL) }, model.before?.createdAt.formatted(date: .abbreviated, time: .shortened), "\(c.before.pageCount) стр."]
                .compactMap { $0 }.joined(separator: " · "))
                .lineLimit(1).truncationMode(.middle).help(c.before.results.file.path)
            if let rules = rulesText(c.options) { Text("правила: \(rules)").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(rules) }
            if let stage = model.stage {
                ProgressView().controlSize(.small)
                Text(stage).foregroundStyle(.secondary)
                Button("Отменить") { model.cancel() }
            }
            Spacer()
            if let problem = model.problem { Text(problem).lineLimit(1).foregroundStyle(StatusColor.error).help(problem) }
            Button("Другой обход…") { model.isChoosing = true }.disabled(!session.canCompare)
            Button("Всё в папку (CSV)…") { exportAll(c) }.help("compare-pages.csv – страницы с отличиями, «было → стало»; compare-issues.csv – проверка, статус, адрес")
        }
    }

    private func rulesText(_ o: CrawlComparison.Options) -> String? {
        let parts = o.rules.map(\.summary) + (o.lowercase ? ["нижний регистр"] : [])
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    /// Предупреждения одной строкой, целиком – по кнопке: в паре со старым обходом их бывает пять.
    @ViewBuilder private func notes(_ s: CrawlComparison.Summary) -> some View {
        let settings = s.settings.isEmpty ? [] : ["Настройки обходов отличаются, разница может быть из-за них: \(s.settings.map(\.name).joined(separator: ", "))."]
        let all = settings + s.notes
        if !all.isEmpty {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusColor.warningIcon).accessibilityHidden(true)
                if showNotes {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(s.settings, id: \.name) { d in
                                (Text("\(d.name): ").foregroundStyle(.secondary) + Text("\(d.before) → \(d.after)")).textSelection(.enabled)
                            }
                            ForEach(s.notes, id: \.self) { Text($0).textSelection(.enabled) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 140)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(all.joined(separator: " ")).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button(showNotes ? "Свернуть" : "Подробнее") { showNotes.toggle() }.buttonStyle(.link).fixedSize()
            }
            .font(.callout)
        }
    }

    private func filters(_ s: CrawlComparison.Summary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Показать", selection: $model.query.list) {
                    ForEach([CompareList.different, .added, .missing, .changed, .merged, .all]) { Text("\($0.title) · \(s.count($0))").tag($0) }
                    Divider()
                    ForEach(CompareList.ready) { Text("\($0.title) · \(s.count($0))").tag($0) }
                }
                .frame(maxWidth: 330)
                Picker("Проверка", selection: $model.query.issue) {
                    Text("Любая").tag(IssueID?.none)
                    ForEach(s.changedIssues, id: \.self) { Text("\($0.title(thresholds)) · \(Self.counts(s.diff($0)))").tag(IssueID?.some($0)) }
                }
                .frame(maxWidth: 380)
                .help("Проверки, где список страниц изменился: появилась, новая, ушла, пропала")
                .onChange(of: model.query.issue) { old, issue in
                    // Страницы проверки – все, а не только те, где изменилось что-то ещё.
                    if old == nil, issue != nil { model.query.list = .all } else if issue == nil, model.query.list == .all { model.query.list = .different }
                    if let issue, s.diff(issue).count(model.query.issueStatus) == 0 { model.query.issueStatus = CompareIssueStatus.allCases.first { s.diff(issue).count($0) > 0 } ?? .appeared }
                }
                TextField("Поиск по URL", text: $model.query.search).textFieldStyle(.roundedBorder).frame(minWidth: 120, maxWidth: 260).focused($searchFocused)
                DelayedProgress(list.isUpdating)
                Spacer(minLength: 8)
                Text("\(list.ids.count) из \(s.count(.all))").foregroundStyle(.secondary).monospacedDigit().fixedSize()
                Button { exportTable() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .fixedSize()
                    .help("Выгрузить эту таблицу в CSV с текущим фильтром и сортировкой (⌘E)")
            }
            if let issue = model.query.issue {
                let diff = s.diff(issue)
                HStack(spacing: 8) {
                    SeverityIcon(severity: issue.severity).accessibilityLabel(issue.severity.title)
                    Picker("Статус в проверке", selection: $model.query.issueStatus) {
                        ForEach(CompareIssueStatus.allCases) { Text("\($0.shortTitle) · \(diff.count($0))").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Text(diff.isChanged ? diff.unknownText.map { "Часть страниц не сравнивается: \($0)" } ?? model.query.issueStatus.help : "").foregroundStyle(.secondary).lineLimit(1).help(model.query.issueStatus.help)
                    if s.isUnfinished, issue.needsFullCrawl || model.query.issueStatus == .missing || model.query.issueStatus == .added { Label("предварительно", systemImage: "hourglass").foregroundStyle(.secondary) }
                }
                .font(.callout)
            } else {
                Text(model.query.list.help + (s.isUnfinished && [.added, .missing, .missingIndexable, .different].contains(model.query.list) ? ". Предварительно: обход не закончен" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var thresholds: Thresholds { session.summary?.thresholds ?? session.config.thresholds }

    /// «появилась 3, ушла 2»; без отличий – почему.
    private static func counts(_ d: CrawlComparison.IssueDiff) -> String {
        let parts = CompareIssueStatus.allCases.filter { d.count($0) > 0 }.map { "\($0.shortTitle.lowercased()) \(d.count($0))" }
        return parts.isEmpty ? d.unknownText ?? "" : parts.joined(separator: ", ")
    }

    private func emptyText(_ s: CrawlComparison.Summary) -> String {
        if let issue = model.query.issue, let text = s.diff(issue).unknownText, !s.diff(issue).isChanged { return "Не сравнивается: \(text)" }
        return s.count(.different) == 0 && model.query.search.isEmpty ? "Отличий нет" : "Таких страниц нет"
    }

    // MARK: Выгрузка

    private func exportTable() {
        guard let c = model.result else { return }
        let (q, delimiter) = (model.query, Export.delimiter)
        Export.save(session, name: CrawlComparison.pagesFile) { try c.writePages(q, to: $1, delimiter: delimiter) }
    }

    private func exportAll(_ c: CrawlComparison) {
        guard let dir = Export.chooseFolder("Выгрузить сюда") else { return }
        let folder = dir.appendingPathComponent(Export.datedName("Сравнение-\(Export.host(session))"), isDirectory: true), delimiter = Export.delimiter
        Export.start(session, to: folder) {
            try FileManager.default.createDirectory(at: $1, withIntermediateDirectories: true)
            try c.writeAll(to: $1, delimiter: delimiter)
        } done: {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }
}

extension Export {
    static func copyURL(_ row: CompareRow) { copy(row.url) }

    static func openInBrowser(_ id: Int32, _ reader: CrawlReader) {
        Task { if let url = try? await reader.background({ try $0.url(id) }) { openInBrowser(url) } }
    }
}

/// Кнопка готового списка: название и число страниц.
private struct ReadyList: View {
    let list: CompareList
    let count: Int
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(list.title).lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(count > 0 ? .primary : .secondary)
                Spacer(minLength: 4)
                Text("\(count)").monospacedDigit().foregroundStyle(count == 0 ? .muted : list == .newErrors ? StatusColor.error : .plain)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .overlay { if selected { RoundedRectangle(cornerRadius: 6).strokeBorder(.tint, lineWidth: 1.5) } }
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(list.help)
        .accessibilityLabel("\(list.title): \(count)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension CompareRow {
    /// Значение «до» и «после»: одно, если не изменилось.
    private func both(_ value: (ComparePage) -> String) -> String {
        let (was, now) = (before.map(value), after.map(value))
        guard let was, let now, was != now else { return now ?? was ?? "" }
        return "\(was) → \(now)"
    }

    private static func spoken(_ text: String) -> String? { text.contains("→") ? text.replacingOccurrences(of: "→", with: "стало") : nil }

    /// `field` – список одного поля: в «Что изменилось» тогда только оно.
    static func columns(field: CompareField?, origin: String, before: String) -> [LazyColumn<CompareRow, CompareColumn>] {
        func pair(_ value: @escaping (ComparePage) -> String) -> (CompareRow) -> CellText {
            { let text = $0.both(value); return CellText(text, digits: true, spoken: spoken(text)) }
        }
        return [
            .init("url", "URL", .url, min: 200, ideal: 300) { r in
                var cell = CellText.url(r.url, origin: r.after == nil ? before : origin)
                if !r.urlBefore.isEmpty { cell.help = "\(r.url)\nДо: \(r.urlBefore)" }
                return cell
            },
            .init("page", "Страница", .page, min: 80, ideal: 100) { CellText($0.status.title, color: $0.status == .missing ? .warning : $0.status == .both ? .muted : .plain) },
            .init("status", "Код", .status, min: 60, ideal: 90) { r in
                let text = r.both(\.statusText)
                return CellText(text, color: .of(r.page.status, failed: r.page.state == .failed), help: r.after == nil ? "Код «до»" : nil, digits: true, spoken: spoken(text))
            },
            .init("changes", field?.title ?? "Что изменилось", nil, min: 200, ideal: 430) { r in
                let text = r.changesText(only: field)
                return CellText(text, help: text, spoken: spoken(text))
            },
            .init("uinlinks", "Уник. вход.", .inlinks, min: 60, ideal: 90, cell: pair { String($0.uniqueInlinks) }),
            .init("depth", "Глубина", .depth, min: 50, ideal: 70, cell: pair(\.depthText)),
            // Вес и место – справочно: при другом числе страниц они сдвигаются сами.
            .init("weight", "Вес", .weight, min: 60, ideal: 110, hidden: true, cell: pair { $0.weight.map { WeightScale.average.text($0, pages: 0) } ?? "–" }),
            .init("rank", "Место", nil, min: 60, ideal: 110, hidden: true, cell: pair { $0.weightRank.map(String.init) ?? "–" }),
        ]
    }
}

// MARK: - Выбор обхода «до»

struct CompareSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let session: CrawlSession
    let model: CompareModel
    @State private var file: URL?
    /// Файл не из папки обходов.
    @State private var chosen: CrawlStore.Summary?
    @State private var options = CrawlComparison.Options()
    @State private var sample = ""

    /// Тот же сайт – первым: сравнивают почти всегда его.
    private var crawls: [CrawlStore.Summary] {
        let others = app.library.filter { $0.fileURL != session.fileURL && !$0.isOutdated && $0.fileURL != chosen?.fileURL }
        return (chosen.map { [$0] } ?? []) + others.filter(isSameSite) + others.filter { !isSameSite($0) }
    }
    private func isSameSite(_ s: CrawlStore.Summary) -> Bool { CrawlComparison.isSameSite(s.startURL, session.reader?.startURL ?? "") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Сравнить с обходом").font(.headline)
            Text("Выберите обход «до». Открытый обход – «после»: пороги проверок берутся из него. Файлы обходов не меняются.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(selection: $file) {
                ForEach(crawls, id: \.fileURL) { s in
                    HStack {
                        Text(URLNormalizer.display(s.startURL)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(s.createdAt.formatted(date: .abbreviated, time: .shortened) + " · \(s.pages) стр." + (s.state == .finished ? "" : " · не закончен"))
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    .tag(s.fileURL)
                }
            }
            .frame(minHeight: 160)
            .overlay { if crawls.isEmpty { Text("Других обходов нет").foregroundStyle(.secondary) } }
            Button("Выбрать файл…") { chooseFile() }
            Divider()
            rules
            Divider()
            Stepper(value: $options.percent, in: 0...100, step: 5) { Text("Число слов и ссылок – изменения больше \(options.percent) %") }
                .help("Рабочий ориентир. Глубина показывается при любом изменении")
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сравнить") {
                    if let file { model.start(session, with: file, options) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(file == nil || options.rules.contains { $0.isInvalid || $0.pattern.isEmpty } || !session.canCompare)
            }
        }
        .padding(20)
        .frame(width: 620, height: 600)
        .onAppear {
            options = model.options
            if let old = model.file {
                if !app.library.contains(where: { $0.fileURL == old }) { chosen = model.before }
                file = old
            } else {
                // Прошлый обход этого сайта, а если открыт самый старый – ближайший к нему.
                let same = crawls.filter(isSameSite), opened = app.library.first { $0.fileURL == session.fileURL }?.createdAt ?? .distantFuture
                file = (same.first { $0.createdAt < opened } ?? same.last)?.fileURL
            }
        }
    }

    @ViewBuilder private var rules: some View {
        Text("Адреса «до»: правила, если сайт переехал или сменил структуру").font(.subheadline.bold())
        ForEach(options.rules) { rule in
            let bound = $options.rules.element(rule)
            HStack {
                TextField("Регулярное выражение", text: bound.pattern, prompt: Text("^http://(.+)$"))
                Text("→").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Замена", text: bound.replacement, prompt: Text("https://$1"))
                Button { options.rules.removeAll { $0.id == rule.id } } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Удалить правило")
                    .accessibilityLabel("Удалить правило")
            }
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.system(.callout, design: .monospaced))
            if rule.isInvalid { Text("Ошибка в выражении: \(rule.pattern)").font(.caption).foregroundStyle(StatusColor.error) }
        }
        HStack {
            Button("Добавить правило") { options.rules.append(URLRewriteRule(pattern: "", replacement: "")) }
            if let rule = suggested { Button("Добавить \(rule.summary)") { options.rules.append(rule) }.help("Начало адресов у обходов разное") }
            Spacer()
            Toggle("Нижний регистр", isOn: $options.lowercase).help("Приводить адреса «до» к нижнему регистру")
        }
        if !options.rules.isEmpty || options.lowercase {
            TextField("Адрес для проверки", text: $sample, prompt: Text("Адрес для проверки: https://example.ru/catalog/")).textFieldStyle(.roundedBorder)
            if let result = options.preview(sample) {
                Text("До: \(URLNormalizer.display(result.before))\nПосле: \(URLNormalizer.display(result.after))").font(.callout).textSelection(.enabled).lineLimit(2)
                if let problem = result.problem { Text(problem).font(.caption).foregroundStyle(StatusColor.error).lineLimit(2) }
            }
        }
    }

    /// Правило для другого начала адресов, пока правил нет.
    private var suggested: URLRewriteRule? {
        guard options.rules.isEmpty, let before = crawls.first(where: { $0.fileURL == file }), let after = session.reader?.startURL else { return nil }
        return CrawlComparison.suggestedRule(from: before.startURL, to: after)
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: CrawlStore.fileExtension) ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chosen = CrawlStore.summary(at: url)
        // Не прочитался – скажет сравнение: там и причина.
        file = url
    }
}
