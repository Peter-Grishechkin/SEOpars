import AppKit
import SEOparsCore
import SwiftUI

/// «Создать sitemap.xml» (P-1068): что войдёт в файл, чего в нём не будет и куда его положить. Сам файл пишет ядро, `SitemapExport.swift`.
struct SitemapSheet: View {
    @Environment(\.dismiss) private var dismiss
    let session: CrawlSession
    @State private var plan: SitemapPlan?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Создать sitemap.xml").font(.headline)
            Text("Индексируемые HTML-страницы с кодом 200: без noindex, редиректов, ошибок, страниц с canonical на другой адрес и документов.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Group {
                if let plan {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Адресов: \(plan.pages)" + (plan.pages > 0 ? " – \(URLNormalizer.display(plan.origin))" : "")).monospacedDigit()
                            ForEach(plan.warnings, id: \.self) { text in
                                Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusColor.warningIcon).accessibilityLabel("Внимание") }
                            }
                            ForEach(plan.notes, id: \.self) { Text($0).foregroundStyle(.secondary) }
                            if plan.pages > 0 { Text(plan.placement) }
                        }
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if let problem {
                    Text(problem).font(.callout).foregroundStyle(StatusColor.error).textSelection(.enabled)
                } else {
                    ProgressView("Считаю адреса").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить в папку…") { if save() { dismiss() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(plan?.pages ?? 0 == 0)
            }
        }
        .padding(20)
        .frame(width: 560, height: 380)
        .task(id: session.revision) {
            guard let reader = session.reader else { return }
            do { (plan, problem) = (try await reader.background { try CrawlExport($0).sitemapPlan() }, nil) } catch {
                if !Task.isCancelled { problem = (error as? StoreError)?.description ?? error.localizedDescription }
            }
        }
    }

    /// Папка всегда новая: в выбранной может лежать sitemap самого сайта, а от прошлой выгрузки остались бы лишние части.
    private func save() -> Bool {
        guard session.summary != nil, let dir = Export.chooseFolder("Сохранить сюда") else { return false }
        let folder = Export.newFolder(Export.datedName("sitemap-\(Export.host(session))"), in: dir)
        Export.start(session, to: folder) { try $0.writeSitemap(to: $1) } done: {
            NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent("sitemap.xml")])
        }
        return true
    }
}
