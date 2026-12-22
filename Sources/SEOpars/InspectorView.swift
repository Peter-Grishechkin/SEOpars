import AppKit
import SEOparsCore
import SwiftUI

enum InspectorTab: String, CaseIterable, Identifiable {
    case summary, headings, inlinks, outlinks, http, source, javascript
    var id: String { rawValue }
    var title: String {
        switch self {
        case .summary: "Сводка"
        case .headings: "Заголовки"
        case .inlinks: "Входящие"
        case .outlinks: "Исходящие"
        case .http: "HTTP"
        case .source: "Код"
        case .javascript: "JavaScript"
        }
    }
}

struct InspectorView: View {
    let session: CrawlSession
    @Binding var pageId: Int32?
    @SceneStorage("inspectorTab") private var tab: InspectorTab = .summary

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if let id = pageId, let page = session.page(id) {
                HStack {
                    // Текстовые кнопки, а не второй ряд сегментов (P-737): главный переключатель – вкладки обхода.
                    HStack(spacing: 8) {
                        ForEach(InspectorTab.allCases) { t in
                            InspectorTabButton(title: title(t, id), selected: t == tab) { tab = t }
                        }
                    }
                    .fixedSize()
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Вкладки инспектора")
                    .padding(.trailing, 12)  // иначе адрес читается как ещё одна вкладка
                    Text(session.displayURL(id))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    Button { Export.openInBrowser(page.url) } label: { Image(systemName: "safari") }
                        .help("Открыть в браузере")
                    Button { Export.copy(session.displayURL(id)) } label: { Image(systemName: "doc.on.doc") }
                        .help("Скопировать URL")
                }
                .padding(8)
                Group {
                    switch tab {
                    case .summary: SummaryPane(session: session, page: page)
                    case .headings: HeadingsPane(page: page)
                    case .inlinks: LinksPane(session: session, indices: session.analysis.inlinks[id] ?? [], incoming: true, pageId: $pageId)
                    case .outlinks: LinksPane(session: session, indices: session.analysis.outlinks[id] ?? [], incoming: false, pageId: $pageId)
                    case .http: HTTPPane(page: page)
                    case .source:
                        // Своё состояние на каждую страницу: загрузка прежней отменяется, а её поздний ответ не покажется.
                        SourcePane(session: session, page: page).id(id)
                    case .javascript:
                        // То же: выбрана другая страница – отрисовка прежней прерывается.
                        RenderPane(session: session, page: page).id(id)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("Выберите страницу в таблице")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    func title(_ t: InspectorTab, _ id: Int32) -> String {
        switch t {
        case .inlinks: "\(t.title) · \(session.analysis.inlinks[id]?.count ?? 0)"
        case .outlinks: "\(t.title) · \(session.analysis.outlinks[id]?.count ?? 0)"
        case .headings: "\(t.title) · \(session.page(id)?.html?.headings.count ?? 0)"
        default: t.title
        }
    }
}

/// Вкладка инспектора: выбранную отличают черта под названием и цвет текста, для VoiceOver – признак «выбрано».
struct InspectorTabButton: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(selected ? .primary : .secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
                .overlay(alignment: .bottom) {
                    if selected { Rectangle().fill(.tint).frame(height: 2) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SummaryPane: View {
    @AppStorage("weightScale") private var weightScale = WeightScale.average
    let session: CrawlSession
    let page: PageRecord

    var body: some View {
        let m = session.analysis.metrics[page.id]
        let t = session.data.config.thresholds
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(Array(lines(m, t).enumerated()), id: \.offset) { _, line in
                    if line.0.isEmpty {
                        Divider().gridCellColumns(2)
                    } else {
                        GridRow(alignment: .top) {
                            Text(line.0).foregroundStyle(.secondary)
                            (Text(line.1.isEmpty ? "–" : line.1) + Text(line.2.isEmpty ? "" : "  " + line.2).foregroundStyle(.secondary))
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if let issues = m?.issues, !issues.isEmpty {
                    Divider().gridCellColumns(2)
                    GridRow(alignment: .top) {
                        Text("Проблемы").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(issues, id: \.self) { i in
                                HStack(spacing: 6) {
                                    SeverityIcon(severity: i.severity)
                                    Text(i.title(t))
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Строки «название – значение – приглушённое примечание»; пустое название – разделитель.
    /// Порядок (P-730-10): адрес, код, индексируемость, затем Title, Description, H1, canonical, технические поля ниже.
    func lines(_ m: PageMetrics?, _ t: Thresholds) -> [(String, String, String)] {
        var r: [(String, String, String)] = []
        func add(_ name: String, _ value: String, _ note: String = "") { r.append((name, value, note)) }
        add("URL", session.displayURL(page.id))
        add("Код ответа", page.state == .blockedByRobots ? "не загружалась: закрыто в robots.txt" : (page.error ?? "\(page.statusCode)"))
        let robotsRule = session.data.robotsRule(for: page)
        if !robotsRule.isEmpty { add("Правило robots.txt", robotsRule) }
        let chain = CrawlAnalyzer.redirectChain(from: page.id, in: session.data)
        if !chain.isEmpty {
            add("Цепочка редиректов", chain.map { "\($0.status.map(String.init) ?? "не загружался")  \(URLNormalizer.display($0.url))" }.joined(separator: "\n"))
        } else if let red = page.redirectURL {
            add("Редирект на", URLNormalizer.display(red))
        }
        add("Индексируемость", m?.indexability.title ?? "–")

        let h = page.html
        if let h {
            let (title, titleNote) = lengthLabel(h.title, min: t.titleMin, max: t.titleMax)
            add("Title", title, [titleNote, h.titles.count > 1 ? "title на странице: \(h.titles.count)" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
            let (desc, descNote) = lengthLabel(h.description, min: t.descriptionMin, max: t.descriptionMax)
            add("Description", desc, descNote)
            add("H1", h.h1s.isEmpty ? "нет" : h.h1s.map { $0.isEmpty ? "(пусто)" : $0 }.joined(separator: " | "))
            add("Canonical", m?.canonicalTarget.map { ct in
                session.displayURL(ct) + (ct == page.id ? " (на себя" : " (на другой URL") + ", код цели: \(statusText(session.page(ct))))"
            } ?? "нет")
            if h.canonicals.count > 1 || h.canonicals.contains(where: { CrawlAnalyzer.isRelativeURL($0) }) {
                add("Canonical в коде", h.canonicals.joined(separator: "\n"))
            }
        }

        add("", "")
        var type = [page.contentType, page.charset].filter { !$0.isEmpty }.joined(separator: " · ")
        if page.sniffedHTML == true {
            type += page.headers["content-type"] == nil ? "\nзаголовка Content-Type нет, внутри HTML" : "\nвнутри HTML, а Content-Type не text/html"
        }
        add("Тип / кодировка", type)
        add("Время ответа", "\(page.responseTimeMs) мс")
        add("Размер", String(format: "%.1f КБ", Double(page.sizeBytes) / 1024).decimalComma + (page.truncated ? " (обрезано)" : ""))
        add("Глубина", m?.depth.map(String.init) ?? "– (не найдена по ссылкам от стартовой)")
        add("Входящие ссылки", "\(m?.inlinks ?? 0), с уникальных страниц: \(m?.uniqueInlinks ?? 0)")
        if let w = m?.weight, let rank = m?.weightRank, let total = session.analysis.pageRank?.graph.nodeCount {
            add("Вес по ссылкам", "\(weightScale.text(w, pages: total)) (\(weightScale.title)), место \(rank) из \(total)")
        }
        add("Исходящие", "внутренних \(m?.outInternal ?? 0), внешних \(m?.outExternal ?? 0)")
        let sitemapFiles = (session.data.sitemapFiles[page.id] ?? []).map(URLNormalizer.display)
        switch sitemapFiles.count {
        case 0: add("В sitemap", session.data.sitemapIds.contains(page.id) ? "да" : "нет")
        case 1: add("В sitemap", "да: \(sitemapFiles[0])")
        default: add("В sitemap", "да, в \(sitemapFiles.count) файлах:\n" + sitemapFiles.joined(separator: "\n"))
        }
        guard let h else { return r }
        add("", "")
        add("Заголовков", (1...6).map { level in "H\(level): \(h.headings.filter { $0.level == level }.count)" }.joined(separator: " · "))
        var robots: [String] = []
        if !h.metaRobots.isEmpty { robots.append(h.metaRobots.joined(separator: "; ")) }
        if !h.metaYandex.isEmpty { robots.append("yandex: " + h.metaYandex.joined(separator: "; ")) }
        if !h.metaGooglebot.isEmpty { robots.append("googlebot: " + h.metaGooglebot.joined(separator: "; ")) }
        add("Meta robots", robots.joined(separator: " · "))
        if !page.xRobotsTag.isEmpty { add("X-Robots-Tag", page.xRobotsTag) }
        if let k = h.keywords, !k.isEmpty { add("Meta keywords", k) }
        if !h.hreflang.isEmpty { add("hreflang", h.hreflang.map { "\($0.lang): \($0.href)" }.joined(separator: "\n")) }
        add("lang / viewport", [h.lang ?? "–", h.viewport ?? "нет viewport"].joined(separator: " · "))
        let og = [h.ogTitle.map { "title: \($0)" }, h.ogDescription.map { "description: \($0)" }, h.ogImage.map { "image: \($0)" }].compactMap { $0 }
        if !og.isEmpty { add("Open Graph", og.joined(separator: "\n")) }
        if let tw = h.twitterCard { add("Twitter Card", tw) }
        if let refresh = h.metaRefresh, let summary = h.metaRefreshSummary { add("Meta refresh", "\(summary)\nв коде: \(refresh)") }
        if let markup = h.headMarkupSummary { add("Разметка head", markup) }
        add("Слов", h.wordsSummary)
        if let near = m?.nearDuplicate { add("Почти дубль", "\(near.percent) % текста – \(session.displayURL(near.page))") }
        add("Хеш текста", h.contentHash)
        add("Картинки", "\(h.imagesCount), без alt: \(h.imagesWithoutAlt), пустой alt: \(h.imagesEmptyAlt), alt длиннее \(t.altMax): \(h.longAltCount(max: t.altMax))")
        if !h.imagesWithoutAltSamples.isEmpty { add("Без alt", h.imagesWithoutAltSamples.prefix(5).joined(separator: "\n")) }
        if !h.imagesEmptyAltSamples.isEmpty { add("Пустой alt", h.imagesEmptyAltSamples.prefix(5).joined(separator: "\n")) }
        let longAlts = h.longestAlts.filter { $0.length > t.altMax }
        if !longAlts.isEmpty { add("Длинный alt", longAlts.map { "\($0.src) – \($0.length) симв." }.joined(separator: "\n")) }
        return r
    }

    /// Код ответа страницы для подписи: «200», «robots.txt», «ошибка» или «не загружалась».
    func statusText(_ p: PageRecord?) -> String {
        guard let p else { return "не загружалась" }
        switch p.state {
        case .fetched: return "\(p.statusCode)"
        case .blockedByRobots: return "закрыто в robots.txt"
        case .failed: return "нет ответа"
        }
    }

    /// Текст и примечание о длине («54 симв.», «72 симв. – длиннее 60»): примечание выводится приглушённым.
    func lengthLabel(_ s: String?, min: Int, max: Int) -> (String, String) {
        guard let s, !s.isEmpty else { return ("нет", "") }
        let mark = s.count < min ? " – короче \(min)" : (s.count > max ? " – длиннее \(max)" : "")
        return (s, "\(s.count) симв.\(mark)")
    }
}

struct HeadingsPane: View {
    let page: PageRecord

    var body: some View {
        let headings = page.html?.headings ?? []
        if headings.isEmpty {
            Text(page.html == nil ? "Страница не HTML или не загружена" : "Заголовков нет")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // «Дерево заголовков» из Penpot: столбец с промежутком 6 и отступом 12.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(headings.enumerated()), id: \.offset) { i, h in
                        let prev = i > 0 ? headings[i - 1].level : 0
                        HStack(spacing: 8) {
                            Text("H\(h.level)")
                                .font(.caption.monospaced().bold())
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(color(h.level).base.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(color(h.level))
                            Text(h.text.isEmpty ? "(пустой заголовок)" : h.text)
                                .foregroundStyle(h.text.isEmpty ? StatusColor.error : .plain)
                                .textSelection(.enabled)
                            if prev > 0, h.level > prev + 1 {
                                Text("пропуск уровня: H\(prev) → H\(h.level)").font(.caption).foregroundStyle(StatusColor.warning)
                            }
                            // Почему у страницы с H2 в подвале «Нет H2» (P-5).
                            if h.excluded == true { Text("вне области контента").font(.caption).foregroundStyle(.secondary) }
                        }
                        .padding(.leading, CGFloat(max(0, h.level - 1)) * 18)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    func color(_ level: Int) -> StatusColor {
        switch level {
        case 1: .error
        case 2: .warning
        case 3: .ok
        case 4: .blue
        default: .purple
        }
    }
}

struct LinksPane: View {
    let session: CrawlSession
    let indices: [Int]
    let incoming: Bool
    @Binding var pageId: Int32?
    @State private var sortOrder: [KeyPathComparator<LinkRow>] = []
    @State private var selected: LinkRow.ID?

    var sortedRows: [LinkRow] {
        var rows = session.linkRows(indices)
        if !sortOrder.isEmpty { rows.sort(using: sortOrder) }
        return rows
    }

    var body: some View {
        let rows = sortedRows
        VStack(spacing: 0) {
            if incoming, !rows.isEmpty { anchorSummary(rows) }
            table(rows)
        }
    }

    /// Распределение анкоров: какими словами ссылаются на страницу.
    func anchorSummary(_ rows: [LinkRow]) -> some View {
        var counts: [String: Int] = [:]
        // Только настоящие ссылки: у canonical и редиректа анкора нет, у hreflang в анкоре код языка.
        for l in rows where l.kind == LinkKind.anchor.title || l.kind == LinkKind.image.title {
            counts[l.anchor.isEmpty ? "(пустой анкор)" : l.anchor, default: 0] += 1
        }
        let top = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("Анкоры (\(counts.count)):").foregroundStyle(.secondary)
                ForEach(top.prefix(30), id: \.key) { item in
                    Text("\(item.key) × \(item.value)")
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                        .help("\(item.key): \(item.value)")
                }
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }
    }

    func table(_ rows: [LinkRow]) -> some View {
        Table(rows, selection: $selected, sortOrder: $sortOrder) {
            TableColumn(incoming ? "Откуда" : "Куда", value: incoming ? \LinkRow.source : \LinkRow.target) { l in
                URLCell(url: incoming ? l.source : l.target, origin: session.displayOrigin)
            }.width(min: 200, ideal: 360)
            TableColumn("Анкор", value: \LinkRow.anchor) { Text($0.anchor).help($0.anchor) }.width(min: 100, ideal: 200)
            TableColumn("Тип", value: \LinkRow.kind) { Text($0.kind) }.width(min: 60, ideal: 90)
            TableColumn("rel", value: \LinkRow.rel) { Text($0.rel) }.width(min: 40, ideal: 70)
            TableColumn("Зона", value: \LinkRow.zone) { Text($0.zone) }.width(min: 60, ideal: 90)
            TableColumn("Код цели", value: \LinkRow.targetStatus) { l in
                Text(l.targetStatusText).monospacedDigit()
                    .foregroundStyle(StatusColor.of(l.targetStatus, failed: l.isBroken))
            }.width(min: 50, ideal: 64)
            TableColumn("Где", value: \LinkRow.place) { Text($0.place) }.width(min: 60, ideal: 80)
        }
        .contextMenu(forSelectionType: LinkRow.ID.self) { ids in
            if let l = rows.first(where: { ids.contains($0.id) }) {
                let other = incoming ? l.sourceId : l.targetId
                Button(incoming ? "Перейти к источнику" : "Перейти к цели") { if session.page(other) != nil { pageId = other } }
                Button("Открыть в браузере") { Export.openInBrowser(session.url(other)) }
                Button("Скопировать URL") { Export.copy(incoming ? l.source : l.target) }
            }
        } primaryAction: { ids in
            if let l = rows.first(where: { ids.contains($0.id) }) {
                let other = incoming ? l.sourceId : l.targetId
                if session.page(other) != nil { pageId = other }
            }
        }
    }
}

struct HTTPPane: View {
    let page: PageRecord
    var body: some View {
        let headers = page.headers.sorted { $0.key < $1.key }
        if headers.isEmpty {
            Text("Заголовков ответа нет").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    ForEach(headers, id: \.key) { item in
                        GridRow(alignment: .top) {
                            Text(item.key).font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                            Text(item.value).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct SourcePane: View {
    let session: CrawlSession
    let page: PageRecord

    private enum Content {
        case checking, missing, loading
        case saved(String)
        case result(SourceLoad)
    }

    @State private var content = Content.checking
    @State private var attempt = 0

    var body: some View {
        Group {
            switch content {
            case .checking:
                ProgressView()
            case .saved(let text):
                SourceTextView(text: text)
            case .missing where page.state == .blockedByRobots:
                Text("Страница закрыта в robots.txt, обходчик её не загружал").foregroundStyle(.secondary)
            case .missing:
                InspectorPrompt("Исходный код в файле обхода не хранится. Его можно загрузить с сайта: он может отличаться от того, что получил обходчик.",
                                button: "Загрузить исходный код", action: load)
            case .loading:
                ProgressView("Загрузка исходного кода…")
            case .result(.failed(let message)):
                InspectorPrompt("Не удалось загрузить исходный код. \(message)", button: "Повторить", action: load)
            case .result(.loaded(let text, let date, let truncatedAt)):
                VStack(spacing: 0) {
                    Text(note(date, truncatedAt))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                    Divider()
                    SourceTextView(text: text)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: attempt) {
            switch content {
            case .checking:
                content = session.html(for: page.id).map(Content.saved) ?? .missing
            case .loading:
                let result = await session.loadSource(for: page.id)
                if !Task.isCancelled { content = .result(result) }
            default:
                break
            }
        }
    }

    func load() {
        content = .loading
        attempt += 1
    }

    func note(_ date: Date, _ truncatedAt: Int?) -> String {
        var s = "Загружено сейчас, \(date.formatted(date: .numeric, time: .standard)), а не во время обхода."
        if let truncatedAt { s += " Показаны первые \(truncatedAt / 1_048_576) МБ: больше обходчик не читает." }
        return s
    }
}

/// Пояснение с кнопкой посреди вкладки инспектора: «Код» и «JavaScript» обращаются к сайту только по ней.
struct InspectorPrompt: View {
    let text: String
    let button: String
    let action: () -> Void

    init(_ text: String, button: String, action: @escaping () -> Void) {
        (self.text, self.button, self.action) = (text, button, action)
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 480)
            Button(button, action: action)
        }
        .padding(12)
    }
}

/// NSTextView: SwiftUI Text тормозит на больших HTML.
struct SourceTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.isSelectable = true
            tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            tv.textContainerInset = NSSize(width: 6, height: 6)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView, tv.string != text else { return }
        tv.string = text
        tv.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.textColor = .textColor
    }
}
