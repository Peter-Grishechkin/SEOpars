import SEOparsCore
import SEOparsRender
import SwiftUI

/// Вкладка «JavaScript» инспектора (P-30): по кнопке страница загружается сейчас, и рядом с ответом сервера видно,
/// что появилось на ней только после выполнения скриптов. В файл обхода ничего не пишется.
struct RenderPane: View {
    let session: CrawlSession
    let page: PageRecord

    private enum Content {
        case idle
        case loading(String)
        case failed(String)
        case ready(RenderComparison, note: String)
    }

    @State private var content = Content.idle
    @State private var attempt = 0

    var body: some View {
        Group {
            switch content {
            case .idle where page.state == .blockedByRobots:
                Text("Страница закрыта в robots.txt, обходчик её не загружал").foregroundStyle(.secondary)
            case .idle:
                InspectorPrompt("SEOpars загрузит страницу ещё раз, выполнит её скрипты в движке Safari и покажет, чего нет в ответе сервера: H1, первый H2, слова, внутренние ссылки. Счётчики на странице сработают как при обычном посещении.",
                                button: "Сравнить с отрисованной страницей", action: start)
            case .loading(let stage):
                VStack(spacing: 12) {
                    ProgressView(stage)
                    Button("Отмена") {
                        content = .idle
                        attempt = 0
                    }
                }
            case .failed(let message):
                InspectorPrompt(message, button: "Повторить", action: start)
            case .ready(let comparison, let note):
                ScrollView { result(comparison, note) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: attempt) {
            guard attempt > 0 else { return }
            let result = await compare()
            if !Task.isCancelled { content = result }
        }
    }

    func start() {
        content = .loading("Загрузка ответа сервера…")
        attempt += 1
    }

    private func compare() async -> Content {
        var note = "Обе версии загружены сейчас, \(Date().formatted(date: .numeric, time: .standard)), а не во время обхода."
        let server: String
        switch await session.loadSource(for: page.id) {
        case .failed(let message):
            return .failed("Не удалось загрузить ответ сервера. \(message)")
        case .loaded(let text, _, let truncatedAt):
            server = text
            if let truncatedAt { note += " Ответ сервера прочитан не до конца, первые \(truncatedAt / 1_048_576) МБ: остальное тоже выглядит появившимся после JavaScript." }
        }
        guard !Task.isCancelled else { return .idle }
        content = .loading("Отрисовка страницы…")
        switch await PageRenderer.render(page.url, userAgent: session.data.config.userAgent, fetcher: session.fetcher) {
        case .failed(let message):
            return .failed("Не удалось отрисовать страницу. \(message)")
        case .rendered(let html, let settled, let stoppedAt):
            if !settled { note += " За \(PageRenderer.limit.components.seconds) с страница не успокоилась: менялась или ждала ответа на запрос. Показан её вид на этот момент." }
            if let stoppedAt { note += " Страница пыталась перейти на \(URLNormalizer.display(stoppedAt)), переход остановлен." }
            guard let comparison = await session.compareRendered(for: page.id, server: server, rendered: html) else { return .idle }
            return .ready(comparison, note: note)
        }
    }

    private func result(_ c: RenderComparison, _ note: String) -> some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(note).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer(minLength: 12)
                Button("Повторить", action: start)
            }
            .padding(.bottom, 6)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("")
                    Text("Ответ сервера")
                    Text("После JavaScript")
                    Text("Разница")
                }
                .foregroundStyle(.secondary)
                ForEach(c.rows, id: \.name) { row in
                    GridRow(alignment: .top) {
                        Text(row.name).foregroundStyle(.secondary)
                        Text(row.server)
                        Text(row.rendered)
                        Text(row.note)
                            .fontWeight(row.change == .same ? .regular : .semibold)
                            .foregroundStyle(row.change == .same ? .secondary : .primary)
                    }
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            links("Ссылки только после JavaScript", c.addedLinks)
            links("Ссылки, которых после JavaScript нет", c.removedLinks)
        }
        .padding(12)
    }

    @ViewBuilder private func links(_ title: String, _ urls: [String]) -> some View {
        if !urls.isEmpty {
            Divider().padding(.top, 6)
            HStack {
                Text("\(title): \(urls.count)").font(.headline)
                Button("Скопировать") { Export.copy(urls.map(URLNormalizer.display).joined(separator: "\n")) }
            }
            ForEach(urls, id: \.self) { url in
                Text(URLNormalizer.pathDisplay(URLNormalizer.display(url), origin: session.displayOrigin))
                    .textSelection(.enabled)
                    .help(URLNormalizer.display(url))
            }
        }
    }
}
