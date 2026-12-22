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
    /// Обход «до», если показать страницу из него (P-1064); nil – открытый.
    var other: CrawlReader?
    @Binding var pageId: Int32?
    @AppStorage("inspectorTab") private var tab: InspectorTab = .summary
    /// Выбранная страница. Пока читается следующая или та же по новым результатам, на экране прежняя.
    @State private var details: CrawlReader.PageDetails?
    /// `other`, из которого прочитана `details`: номера страниц у обходов свои.
    @State private var source: CrawlReader?
    /// С какими страницами совпали title, H1, текст (P-747-27). Приходит следом: в первый раз это проход по обходу.
    @State private var duplicates: [(name: String, text: String)] = []
    /// Почему выбранную страницу не показать.
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if pageId != nil, let details {
                let page = details.page, shown = URLNormalizer.display(page.url)
                HStack {
                    // Текстовые кнопки, а не второй ряд сегментов (P-737): главный переключатель – вкладки обхода.
                    HStack(spacing: 8) {
                        ForEach(tabs) { t in
                            InspectorTabButton(title: title(t, details), selected: t == shownTab) { tab = t }
                        }
                    }
                    .fixedSize()
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Вкладки инспектора")
                    .padding(.trailing, 12)  // иначе адрес читается как ещё одна вкладка
                    if source != nil { Text("Обход «до»").foregroundStyle(StatusColor.warning).fixedSize() }
                    Text(shown)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    Button { Export.openInBrowser(page.url) } label: { Image(systemName: "safari") }
                        .help("Открыть в браузере")
                    Button { Export.copy(shown) } label: { Image(systemName: "doc.on.doc") }
                        .help("Скопировать URL")
                }
                .padding(8)
                Group {
                    switch shownTab {
                    case .summary: SummaryPane(session: session, summary: source?.summary ?? session.summary, fields: (source?.config ?? session.config).customFields, details: details, duplicates: duplicates)
                    case .headings: HeadingsPane(page: page)
                    case .inlinks: LinksPane(session: session, other: source, page: page.id, incoming: true, pageId: $pageId).id(source.map(ObjectIdentifier.init))
                    case .outlinks: LinksPane(session: session, other: source, page: page.id, incoming: false, pageId: $pageId).id(source.map(ObjectIdentifier.init))
                    case .http: HTTPPane(page: page)
                    case .source:
                        // Своё состояние на каждую страницу: загрузка прежней отменяется, а её поздний ответ не покажется.
                        SourcePane(session: session, page: page).id(page.id)
                    case .javascript:
                        // То же: выбрана другая страница – отрисовка прежней прерывается.
                        RenderPane(session: session, page: page).id(page.id)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(pageId == nil ? "Выберите страницу в таблице" : problem ?? "")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: Reload(query: [other.map(ObjectIdentifier.init), pageId] as [AnyHashable?], revision: session.revision)) { await load() }
    }

    /// Код и отрисовка берутся с сайта сейчас, а страница «до» – прошлое.
    private var tabs: [InspectorTab] { source == nil ? InspectorTab.allCases : InspectorTab.allCases.filter { $0 != .source && $0 != .javascript } }
    private var shownTab: InspectorTab { tabs.contains(tab) ? tab : .summary }

    private func load() async {
        let other = other
        guard let id = pageId, let reader = other ?? session.reader else { return }
        do {
            let found = try await reader.background { try $0.page(id) }
            guard !Task.isCancelled else { return }
            if found?.page.id != details?.page.id || other !== source { duplicates = [] }
            (details, source, problem) = (found, other, found == nil ? "Этот адрес не обойдён" : nil)
            // Не прочитались – остальное в «Сводке» верно и без них.
            guard let found, let notes = try? await reader.background({ try $0.duplicateNotes(found) }), !Task.isCancelled else { return }
            duplicates = notes
        } catch {
            if !Task.isCancelled { (details, problem) = (nil, "Не удалось прочитать страницу: \(error)") }
        }
    }

    func title(_ t: InspectorTab, _ d: CrawlReader.PageDetails) -> String {
        switch t {
        case .inlinks: "\(t.title) · \(d.incoming)"
        case .outlinks: "\(t.title) · \(d.outgoing)"
        case .headings: "\(t.title) · \(d.page.html?.headings.count ?? 0)"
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
    /// Итог анализа того обхода, из которого страница; nil – ещё считается.
    let summary: AnalysisSummary?
    /// Свои поля того же обхода (P-1066).
    let fields: [CustomField]
    let details: CrawlReader.PageDetails
    let duplicates: [(name: String, text: String)]

    var body: some View {
        let m = details.metrics
        let t = summary?.thresholds ?? session.config.thresholds
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(Array(lines(t).enumerated()), id: \.offset) { _, line in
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
                if !m.issues.isEmpty {
                    Divider().gridCellColumns(2)
                    GridRow(alignment: .top) {
                        Text("Проблемы").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(m.issues, id: \.self) { i in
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
    func lines(_ t: Thresholds) -> [(String, String, String)] {
        let page = details.page, m = details.metrics
        /// Входящие, глубину и вес даёт анализ, а он ещё идёт.
        let waiting = summary == nil ? "считается…" : nil
        var r: [(String, String, String)] = []
        func add(_ name: String, _ value: String, _ note: String = "") { r.append((name, value, note)) }
        add("URL", URLNormalizer.display(page.url))
        add("Код ответа", page.state == .blockedByRobots ? "не загружалась: закрыто в robots.txt" : (page.error ?? "\(page.statusCode)"))
        if !details.robotsRule.isEmpty { add("Правило robots.txt", details.robotsRule) }
        if !details.redirects.isEmpty {
            add("Цепочка редиректов", details.redirects.map { "\($0.status.map(String.init) ?? "не загружался")  \(URLNormalizer.display($0.url))" }.joined(separator: "\n"))
        } else if let red = page.redirectURL {
            add("Редирект на", URLNormalizer.display(red))
        }
        add("Индексируемость", m.indexability.title)

        let h = page.html
        if let h {
            let (title, titleNote) = lengthLabel(h.title, min: t.titleMin, max: t.titleMax)
            add("Title", title, [titleNote, h.titles.count > 1 ? "title на странице: \(h.titles.count)" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
            let (desc, descNote) = lengthLabel(h.description, min: t.descriptionMin, max: t.descriptionMax)
            add("Description", desc, descNote)
            add("H1", h.h1s.isEmpty ? "нет" : h.h1s.map { $0.isEmpty ? "(пусто)" : $0 }.joined(separator: " | "))
            add("Canonical", details.canonicalURL.map { url in
                URLNormalizer.display(url) + (m.canonicalTarget == page.id ? " (на себя" : " (на другой URL") + ", код цели: \(canonicalStatus))"
            } ?? "нет")
            if h.canonicals.count > 1 || h.canonicals.contains(where: { CrawlAnalyzer.isRelativeURL($0) }) {
                add("Canonical в коде", h.canonicals.joined(separator: "\n"))
            }
            if let values = h.customFields {
                add("", "")
                for (field, value) in zip(fields, values) { add(field.title, value.shown, value.matches > 1 ? "совпадений: \(value.matches), показано первое" : "") }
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
        add("Глубина", waiting ?? m.depth.map(String.init) ?? "– (не найдена по ссылкам от стартовой)")
        add("Входящие ссылки", waiting ?? "\(m.inlinks), с уникальных страниц: \(m.uniqueInlinks)")
        if let w = m.weight, let rank = m.weightRank, let total = summary?.graph?.pages {
            add("Вес по ссылкам", "\(weightScale.text(w, pages: total)) (\(weightScale.title)), место \(rank) из \(total)")
        }
        add("Исходящие", waiting ?? "внутренних \(m.outInternal), внешних \(m.outExternal)")
        let sitemapFiles = details.sitemapFiles.map(URLNormalizer.display)
        switch sitemapFiles.count {
        case 0: add("В sitemap", details.inSitemap ? "да" : "нет")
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
        if let types = h.schemaTypesSummary { add("Микроразметка", types) }
        if let errors = h.jsonLDErrorsSummary { add("Ошибки JSON-LD", errors) }
        if let faults = h.schemaFaultsSummary { add("Нет полей", faults) }
        add("Слов", h.wordsSummary)
        if !duplicates.isEmpty { add("Повторы", duplicates.map { "\($0.name) – \($0.text)" }.joined(separator: "\n")) }
        if let near = m.nearDuplicate { add("Почти дубль", "\(near.percent) % текста – \(URLNormalizer.display(details.nearDuplicateURL ?? ""))") }
        add("Хеш текста", h.contentHash)
        add("Картинки", "\(h.imagesCount), без alt: \(h.imagesWithoutAlt), пустой alt: \(h.imagesEmptyAlt), alt длиннее \(t.altMax): \(h.longAltCount(max: t.altMax))")
        if !h.imagesWithoutAltSamples.isEmpty { add("Без alt", h.imagesWithoutAltSamples.prefix(5).joined(separator: "\n")) }
        if !h.imagesEmptyAltSamples.isEmpty { add("Пустой alt", h.imagesEmptyAltSamples.prefix(5).joined(separator: "\n")) }
        let longAlts = h.longestAlts.filter { $0.length > t.altMax }
        if !longAlts.isEmpty { add("Длинный alt", longAlts.map { "\($0.src) – \($0.length) симв." }.joined(separator: "\n")) }
        return r
    }

    /// Код ответа canonical: «200», «закрыто в robots.txt», «нет ответа» или «не загружалась».
    var canonicalStatus: String {
        switch details.canonicalState {
        case nil: "не загружалась"
        case .fetched: "\(details.canonicalStatus)"
        case .blockedByRobots: "закрыто в robots.txt"
        case .failed: "нет ответа"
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

/// Входящие или исходящие ссылки страницы. У страницы из меню большого сайта входящих сотни тысяч, поэтому в таблице – первые
/// `LinksView.displayLimit` по сортировке, а сколько их всего – на вкладке.
struct LinksPane: View {
    let session: CrawlSession
    /// Обход «до», если страница из него.
    let other: CrawlReader?
    let page: Int32
    let incoming: Bool
    @Binding var pageId: Int32?
    @State private var list = RowList<LinkRow>()
    @State private var matched = 0
    @State private var error: (any Error)?
    @State private var anchors: (distinct: Int, top: [(anchor: String, count: Int)])?
    @State private var sort: [ColumnSort<LinkColumn>] = []
    @State private var selected: LinkRow.ID?

    private var reader: CrawlReader? { other ?? session.reader }
    private var query: LinkQuery { LinkQuery(incoming ? .incoming(page) : .outgoing(page), sort: sort) }

    var body: some View {
        VStack(spacing: 0) {
            if incoming, matched > 0, let anchors { anchorSummary(anchors) }
            if matched > list.ids.count {
                Text("В таблице первые \(list.ids.count) из \(matched). Все – в выгрузке «Ссылки».")
                    .font(.caption)
                    .foregroundStyle(StatusColor.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            ReadError(error)
            LazyTable(list: list, columns: LinkRow.inspectorColumns(incoming: incoming, origin: reader?.origin ?? ""), selection: $selected, sort: $sort,
                      open: go) { l in
                Button(incoming ? "Перейти к источнику" : "Перейти к цели") { go(l) }
                    .disabled(!incoming && !l.targetIsCrawled)
                Button("Открыть в браузере") { if let reader { Export.openInBrowser(incoming ? l.sourceId : l.targetId, reader) } }
                Button("Скопировать URL") { Export.copy(incoming ? l.source : l.target) }
            }
        }
        .task(id: Reload(query: query, revision: session.revision)) { await load() }
        .task(id: Reload(query: page, revision: session.revision)) {
            guard incoming, let reader else { return }
            let page = page
            if let found = try? await reader.background({ try $0.anchors(to: page, top: 30) }), !Task.isCancelled { anchors = found }
        }
    }

    private func load() async {
        guard let reader else { return }
        let q = query
        do {
            let links = try await reader.background { try $0.links(q, limit: LinksView.displayLimit) }
            await list.show(links.rows, for: q)
            if !Task.isCancelled { (matched, error) = (links.matched, nil) }
        } catch {
            if !Task.isCancelled { self.error = error }
        }
    }

    private func go(_ l: LinkRow) {
        if incoming || l.targetIsCrawled { pageId = incoming ? l.sourceId : l.targetId }
    }

    /// Распределение анкоров: какими словами ссылаются на страницу. Только настоящие ссылки: у canonical и редиректа анкора нет, у hreflang
    /// в анкоре код языка.
    func anchorSummary(_ anchors: (distinct: Int, top: [(anchor: String, count: Int)])) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("Анкоры (\(anchors.distinct)):").foregroundStyle(.secondary)
                ForEach(anchors.top, id: \.anchor) { item in
                    Text("\(item.anchor) × \(item.count)")
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                        .help("\(item.anchor): \(item.count)")
                }
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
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
        case missing, loading
        case result(SourceLoad)
    }

    @State private var content = Content.missing
    @State private var attempt = 0

    var body: some View {
        Group {
            switch content {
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
            guard case .loading = content else { return }
            let result = await session.loadSource(page.url)
            if !Task.isCancelled { content = .result(result) }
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
