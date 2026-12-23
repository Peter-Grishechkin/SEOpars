import SEOparsCore
import SwiftUI

// «Подготовить ТЗ» (P-1063). Сам текст собирает ядро, `Brief.swift`.

/// Копирует ТЗ в буфер обмена: собирается в фоне, на большом обходе это секунды.
@MainActor @Observable
final class BriefCopy {
    private(set) var task: Task<Void, Never>?
    private(set) var isDone = false
    private(set) var problem: String?

    func start(_ session: CrawlSession, _ issues: [IssueID]) {
        guard let reader = session.reader, task == nil else { return }
        (isDone, problem) = (false, nil)
        task = Task {
            defer { task = nil }
            do {
                let text = try await reader.background { try CrawlExport($0).brief(issues) }
                guard !Task.isCancelled else { return }
                Export.copy(text)
                isDone = true
                try? await Task.sleep(for: .seconds(2))
                isDone = false
            } catch is CancellationError {
            } catch { problem = error.localizedDescription }
        }
    }
}

/// ТЗ по одной проблеме – в шапке её таблицы.
struct IssueBriefMenu: View {
    let session: CrawlSession
    let issue: IssueID
    @State private var copy = BriefCopy()

    var body: some View {
        DelayedProgress(copy.task != nil && !copy.isDone)
        Menu {
            Button("Скопировать") { copy.start(session, [issue]) }
            Button("Сохранить в папку…") { Export.brief(session, [issue]) }
        } label: {
            Label(copy.isDone ? "Скопировано" : "Подготовить ТЗ", systemImage: copy.isDone ? "checkmark" : "doc.text")
        }
        .fixedSize()
        .help("Задание по этой проблеме: что не так, как исправить, адреса и критерий приёмки. Сохраняется в Word (docx), копируется текстом с разметкой Markdown – для трекера или мессенджера")
        .disabled(session.summary == nil)
        .onDisappear { copy.task?.cancel() }
        .alert("ТЗ не скопировано", isPresented: .constant(copy.problem != nil)) { Button("OK") { copy = BriefCopy() } } message: { Text(copy.problem ?? "") }
    }
}

/// ТЗ по всем найденным проблемам: какие взять и кому.
struct BriefSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: CrawlSession
    @State private var audience = BriefAudience.all
    @State private var chosen = Set(IssueID.allCases.filter(\.isInBriefByDefault))
    @State private var copy = BriefCopy()

    var body: some View {
        let summary = session.summary
        let t = session.thresholds
        let shown = (summary?.found ?? []).filter(audience.includes)
        let issues = shown.filter(chosen.contains)
        VStack(alignment: .leading, spacing: 12) {
            Text("Подготовить ТЗ").font(.headline)
            Text("Задание в Word (docx): что не так, как исправить, адреса и критерий приёмки. В тексте – до 50 адресов на проблему, полные списки – в CSV рядом.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if summary != nil, let queued = session.unfinishedQueue {
                Label(queued == 0 && !session.isRunning ? "Обход не начат: страниц нет" : "Обход не закончен, в очереди \(queued): в ТЗ будет предупреждение", systemImage: "hourglass")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Picker("Кому", selection: $audience) { ForEach(BriefAudience.allCases) { Text($0.title).tag($0) } }
                .pickerStyle(.segmented)
                .fixedSize()
            // Весь уровень разом: замечаний бывает три десятка.
            HStack(spacing: 16) {
                ForEach([(IssueSeverity.error, "Ошибки"), (.warning, "Предупреждения"), (.notice, "Замечания")], id: \.1) { severity, title in
                    let level = shown.filter { $0.severity == severity }
                    Toggle(sources: level.map(isChosen), isOn: \.self) { Text("\(title) · \(level.count)") }.disabled(level.isEmpty)
                }
            }
            List {
                ForEach([BriefAudience.developer, .content]) { who in
                    let items = shown.filter(who.includes)
                    if !items.isEmpty {
                        Section(who.title) {
                            ForEach(items, id: \.self) { id in
                                Toggle(isOn: isChosen(id)) {
                                    HStack(spacing: 8) {
                                        SeverityIcon(severity: id.severity).accessibilityLabel(id.severity.title)
                                        Text(id.title(t)).lineLimit(1).help(id.title(t))
                                        Spacer()
                                        Text("\(summary?.count(id) ?? 0)").monospacedDigit().foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .overlay { if shown.isEmpty { Text("Проблем не найдено").foregroundStyle(.secondary) } }
            if let problem = copy.problem { Text(problem).font(.caption).foregroundStyle(StatusColor.error).textSelection(.enabled) }
            HStack {
                Text("Проблем в ТЗ: \(issues.count)").foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                DelayedProgress(copy.task != nil && !copy.isDone)
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(copy.isDone ? "Скопировано" : "Скопировать") { copy.start(session, issues) }
                    .disabled(issues.isEmpty || copy.task != nil)
                    .help("Весь текст – в буфер обмена, без CSV")
                Button("Сохранить в папку…") { if Export.brief(session, issues) { dismiss() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(issues.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620, height: 640)
        .onDisappear { copy.task?.cancel() }
    }

    private func isChosen(_ id: IssueID) -> Binding<Bool> {
        Binding { chosen.contains(id) } set: { if $0 { chosen.insert(id) } else { chosen.remove(id) } }
    }
}
