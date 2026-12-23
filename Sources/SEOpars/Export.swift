import AppKit
import SEOparsCore
import SwiftUI
import Synchronization

// Выгрузка обхода в файлы: меню, вопросы «куда», запись в фоне и её ход. Содержимое файлов собирает ядро, `CrawlExport`.

struct ExportMenu: View {
    let session: CrawlSession
    @Binding var showBrief: Bool
    @Binding var showSitemap: Bool
    @AppStorage("csvDelimiter") private var delimiter = CSVDelimiter.semicolon.rawValue

    var body: some View {
        Menu {
            Button("Подготовить ТЗ…") { showBrief = true }
                .help("Задание программисту и контент-менеджеру по найденным проблемам")
            Button("Создать sitemap.xml…") { showSitemap = true }
                .help("sitemap.xml из индексируемых страниц обхода")
            Button("Всё в папку (CSV)…") { Export.exportAll(session) }
            Divider()
            table("Страницы", .pages)
            table("Мета-теги", .meta)
            table("Заголовки (сводка)", .headings)
            table("Заголовки (все по порядку)", .headingOutline)
            table("Ссылки", .links)
            table("Редиректы", .redirects)
            table("Цепочки редиректов и canonical", .chains)
            table("Проблемы", .issues)
            Button("Вес для списка URL…") { Export.weightReport(session) }
                .disabled(session.summary?.graph == nil)
                .help("Файл с адресами по одному в строке → CSV: вес, место, входящие, доноры и анкоры каждого адреса")
            Divider()
            Picker("Разделитель", selection: $delimiter) {
                ForEach(CSVDelimiter.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            WeightScalePicker()
        } label: {
            Label("Экспорт обхода", systemImage: "square.and.arrow.up")
        }
        .fixedSize()
        // Без результатов анализа в файлах не было бы ни входящих, ни проблем.
        .disabled(session.summary == nil)
        .help("Экспорт обхода: ТЗ по проблемам, sitemap.xml, таблицы и отчёты в CSV. Только текущая таблица – «Экспорт таблицы» во вкладке (⌘E)")
    }

    private func table(_ title: String, _ table: CrawlExport.Table) -> some View {
        Button(title) { Export.save(session, name: table.fileName) { try $0.write(table, to: $1) } }
    }
}

@MainActor
enum Export {
    static var delimiter: CSVDelimiter {
        CSVDelimiter(rawValue: UserDefaults.standard.string(forKey: "csvDelimiter") ?? ";") ?? .semicolon
    }

    /// Шкала веса (P-706-8): одна на граф, таблицу, инспектор и CSV.
    static var weightScale: WeightScale {
        WeightScale(rawValue: UserDefaults.standard.string(forKey: "weightScale") ?? "") ?? .average
    }

    /// Спрашивает, куда сохранить, и пишет файл из файла обхода в фоне: большая выгрузка не подвешивает окно (P-426).
    static func save(_ session: CrawlSession, name: String, _ write: @escaping @Sendable (CrawlExport, URL) throws -> Void) {
        guard session.summary != nil else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = datedName(name)
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Результаты – после диалога: пока он открыт, анализ мог закончиться.
        start(session, to: url, write)
    }

    static func start(_ session: CrawlSession, to url: URL, _ write: @escaping @Sendable (CrawlExport, URL) throws -> Void, done: (() -> Void)? = nil) {
        guard let reader = session.reader, session.summary != nil else { return }
        let export = CrawlExport(reader, delimiter: delimiter, scale: weightScale)
        ExportJobs.shared.run(url, done: done) { try write(export, $0) }
    }

    static func datedName(_ name: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        // У папки расширения нет: «.ru» в имени – часть адреса.
        guard name.hasSuffix(".csv") else { return "\(name)-\(f.string(from: Date()))" }
        return "\(name.dropLast(4))-\(f.string(from: Date())).csv"
    }

    static func host(_ session: CrawlSession) -> String { CrawlScope.host(of: session.reader?.startURL ?? "").map { Punycode.decodeHost($0) } ?? "crawl" }

    static func chooseFolder(_ prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func exportAll(_ session: CrawlSession) {
        guard session.summary != nil, let dir = chooseFolder("Выгрузить сюда") else { return }
        let folder = dir.appendingPathComponent(datedName(host(session)), isDirectory: true)
        start(session, to: folder) { try $0.writeAll(to: $1) } done: {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    /// Спрашивает файл с адресами и читает его. nil – передумали или читать нечего: причина уже показана.
    static func chooseAddressList() -> [String]? {
        let open = NSOpenPanel()
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowedContentTypes = [.plainText, .commaSeparatedText]
        open.message = "Файл с адресами, по одному в строке"
        open.prompt = "Выбрать"
        guard open.runModal() == .OK, let file = open.url else { return nil }
        let alert = NSAlert()
        do {
            let list = try WeightReport.readList(contentsOf: file)
            if !list.isEmpty { return list }
            alert.messageText = "В файле нет адресов"
            alert.informativeText = "Нужны адреса по одному в строке. Строки с «#» в начале пропускаются."
        } catch {
            alert.messageText = "Не удалось прочитать список адресов"
            alert.informativeText = error.localizedDescription
        }
        alert.runModal()
        return nil
    }

    /// Отчёт по весам (P-18): выбрать файл со списком адресов, затем куда сохранить CSV.
    static func weightReport(_ session: CrawlSession) {
        guard let list = chooseAddressList() else { return }
        save(session, name: "weights.csv") { try $0.writeWeights(list, to: $1) }
    }

    static func openInBrowser(_ url: String) {
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    /// Адрес по id: у цели ссылки страницы в обходе может и не быть.
    static func openInBrowser(_ id: Int32, _ session: CrawlSession) {
        guard let reader = session.reader else { return }
        Task { if let url = try? await reader.background({ try $0.url(id) }) { openInBrowser(url) } }
    }

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

extension Export {
    /// Спрашивает, куда положить ТЗ, и показывает его в Finder, когда готово. `false` – передумали.
    @discardableResult
    static func brief(_ session: CrawlSession, _ issues: [IssueID]) -> Bool {
        guard session.summary != nil, let dir = chooseFolder("Сохранить сюда") else { return false }
        writeBrief(session, issues, in: dir) { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        return true
    }

    /// Пишет docx и полные списки страниц в папку «ТЗ-example.ru-2026-12-22». Папка у ТЗ этого сайта за день одна: следующее ложится рядом,
    /// под своим именем, – готовое правят руками, и второе не должно его стереть.
    static func writeBrief(_ session: CrawlSession, _ issues: [IssueID], in dir: URL, done: @escaping (URL) -> Void) {
        let folderName = datedName("ТЗ-\(host(session))"), name = datedName((["ТЗ", host(session)] + (issues.count == 1 ? [issues[0].rawValue] : [])).joined(separator: "-"))
        // Выбрали саму папку с ТЗ – ещё одна внутри неё не нужна.
        let folder = dir.lastPathComponent == folderName ? dir : dir.appendingPathComponent(folderName, isDirectory: true)
        let written = Mutex("")
        start(session, to: URL(fileURLWithPath: folder.path, isDirectory: true)) {
            let file = CrawlExport.freeName(name, "docx", in: [folder])
            try $0.writeBrief(issues, to: $1.appendingPathComponent(file), joining: folder)
            written.withLock { $0 = file }
        } done: {
            done(folder.appendingPathComponent(written.withLock { $0 }))
        }
    }

    /// Свободное имя папки: «sitemap-example.ru-2026-12-22», потом «… 2», «… 3». Занято и то, что ещё пишется (`ExportJobs`).
    static func newFolder(_ name: String, in dir: URL) -> URL {
        let names = (1...).lazy.map { $0 == 1 ? name : "\(name) \($0)" }
        let free = names.first { n in ![n, n + ".part"].contains { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) } }!
        return dir.appendingPathComponent(free, isDirectory: true)
    }
}

/// Выгрузки, которые сейчас пишутся.
@MainActor @Observable
final class ExportJobs {
    static let shared = ExportJobs()

    struct Job: Identifiable {
        let id = UUID()
        let url: URL
        /// Куда пишется, пока не готово: под своим именем файл или папка появляются только целыми, а прежние до тех пор на месте.
        let part: URL
        let task: Task<Void, any Error>
    }
    private(set) var jobs: [Job] = []

    func run(_ url: URL, done: (() -> Void)? = nil, _ write: @escaping @Sendable (URL) throws -> Void) {
        let part = URL(fileURLWithPath: url.path + ".part", isDirectory: url.hasDirectoryPath)
        // Второе ТЗ в ту же папку, пока пишется первое, – после него: место у них одно.
        let before = jobs.last { $0.url == url }?.task
        let job = Job(url: url, part: part, task: Task {
            _ = await before?.result
            try Task.checkCancellation()
            try await Self.write(to: part, then: url, write)
        })
        jobs.append(job)
        Task {
            do {
                try await job.task.value
                done?()
            } catch {
                try? FileManager.default.removeItem(at: part)
                if !(error is CancellationError) {
                    let alert = NSAlert()
                    alert.messageText = "Не удалось выгрузить \(url.lastPathComponent)"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
            jobs.removeAll { $0.id == job.id }
        }
    }

    private nonisolated static func write(to part: URL, then url: URL, _ body: @Sendable (URL) throws -> Void) async throws {
        let manager = FileManager.default
        try body(part)
        guard url.hasDirectoryPath, manager.fileExists(atPath: url.path) else {
            if manager.fileExists(atPath: url.path) { _ = try manager.replaceItemAt(url, withItemAt: part) } else { try manager.moveItem(at: part, to: url) }
            return
        }
        // Папка этого дня уже есть: в ней могут быть и чужие файлы, поэтому меняются только свои.
        for file in try manager.contentsOfDirectory(at: part, includingPropertiesForKeys: nil) {
            let to = url.appendingPathComponent(file.lastPathComponent)
            if manager.fileExists(atPath: to.path) { _ = try manager.replaceItemAt(to, withItemAt: file) } else { try manager.moveItem(at: file, to: to) }
        }
        try manager.removeItem(at: part)
    }
}

/// Строка под таблицей: что выгружается и сколько уже записано. Появляется, если выгрузка идёт дольше полусекунды.
struct ExportProgress: View {
    var body: some View { ForEach(ExportJobs.shared.jobs) { Row(job: $0) } }

    private struct Row: View {
        let job: ExportJobs.Job
        @State private var visible = false

        var body: some View {
            VStack(spacing: 0) {
                if visible {
                    Divider()
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Выгружаю \(job.url.lastPathComponent)").lineLimit(1).truncationMode(.middle)
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(written, format: .byteCount(style: .file)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Отменить") { job.task.cancel() }
                    }
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
            }
            .task {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { visible = true }
            }
        }

        /// Размер файла или всех файлов папки.
        private var written: Int64 {
            let files = job.part.hasDirectoryPath ? (try? FileManager.default.contentsOfDirectory(at: job.part, includingPropertiesForKeys: nil)) ?? [] : [job.part]
            return files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int64) ?? 0) }
        }
    }
}
