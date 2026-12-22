import AppKit
import SEOparsCore
import SwiftUI

// MARK: - Ссылки

struct LinksView: View {
    struct Query: Hashable, Sendable {
        var filter = LinkFilter.internalLinks
        var search = ""
        var sort: [ColumnSort<LinkColumn>] = []
        var links: LinkQuery { LinkQuery(filter: filter, search: search, sort: sort) }
    }

    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var selection: Int32?
    @State private var list = RowList<LinkRow>()
    @State private var matched = 0
    @State private var query = Query()
    @State private var loading = false
    @State private var error: (any Error)?
    @State private var selectedLink: LinkRow.ID?
    @FocusState private var searchFocused: Bool

    /// Больше строк в таблице не показываем: дальше первых тысяч ищут фильтром и поиском. CSV выгружается полностью.
    nonisolated static let displayLimit = 5000

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Фильтр", selection: $query.filter) {
                    ForEach(LinkFilter.allCases) { Text($0.title).tag($0) }
                }
                .frame(width: 300)
                TextField("Поиск по анкору, источнику, цели", text: $query.search)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                    .focused($searchFocused)
                DelayedProgress(loading)
                Spacer()
                Text("\(matched) из \(session.reader?.linkCount ?? 0)").foregroundStyle(.secondary).monospacedDigit()
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить в CSV все ссылки под текущий фильтр, без ограничения в \(Self.displayLimit) строк (⌘E)")
                    .disabled(session.summary == nil)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            Text("Зона определяется своими правилами из настроек обхода, затем эвристикой по разметке (nav, header, footer, main и классы). Эвристика на сайтах без семантической вёрстки может ошибаться.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, matched > list.ids.count ? 2 : 6)
            if matched > list.ids.count {
                Text("В таблице первые \(list.ids.count) из \(matched). Уточните фильтр или поиск, все строки – в CSV.")
                    .font(.caption)
                    .foregroundStyle(StatusColor.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            ReadError(error)
            LazyTable(list: list, columns: LinkRow.columns(origin: session.displayOrigin), selection: $selectedLink, sort: $query.sort, saved: "columns.links",
                      open: { selection = $0.sourceId }) { l in
                Button("Перейти к источнику") { selection = l.sourceId }
                Button("Перейти к цели") { selection = l.targetId }.disabled(!l.targetIsCrawled)
                Divider()
                Button("Открыть источник в браузере") { Export.openInBrowser(l.sourceId, session) }
                Button("Открыть цель в браузере") { Export.openInBrowser(l.targetId, session) }
                Button("Скопировать строку") { Export.copy("\(l.source)\t\(l.target)\t\(l.anchor)") }
            }
        }
        .task(id: Reload(query: query, revision: session.revision)) { await load() }
        .onChange(of: app.searchFocusRequest) { searchFocused = true }
        .onChange(of: app.exportTableRequest) { export() }
    }

    private func load() async {
        guard let reader = session.reader else { return }
        let q = query
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let page = try await reader.background { try $0.links(q.links, limit: Self.displayLimit) }
            await list.show(page.rows, for: q)
            if !Task.isCancelled { (matched, error) = (page.matched, nil) }
        } catch {
            if !Task.isCancelled { self.error = error }
        }
    }

    private func export() {
        let q = query.links
        Export.save(session, name: "links.csv") { try $0.writeLinks(q, to: $1) }
    }
}

extension LinkRow {
    /// Цель загружалась в этом обходе: её можно открыть в инспекторе.
    var targetIsCrawled: Bool { !targetStatusText.isEmpty }
}

extension CrawlReader {
    /// Чтение не в главном потоке. Отмена задачи прерывает и его.
    func background<T: Sendable>(_ body: @Sendable (CrawlReader) throws -> T) async throws -> T { try body(self) }
}

// MARK: - Редиректы

struct RedirectsView: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    @Binding var selection: Int32?
    @State private var showChains = false
    @State private var redirects = RowList<RedirectRow>()
    @State private var redirectSort: [ColumnSort<RedirectColumn>] = []
    @State private var chains = RowList<ChainRow>()
    @State private var chainSort: [ColumnSort<ChainColumn>] = []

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
                DelayedProgress(showChains ? chains.isUpdating : redirects.isUpdating)
                Spacer()
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить эту таблицу в CSV (⌘E)")
                    .disabled(session.summary == nil)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            ReadError(showChains ? chains.error : redirects.error)
            if showChains { chainTable } else { redirectTable }
        }
        .onChange(of: app.exportTableRequest) { export() }
    }

    private func export() {
        if showChains {
            let sort = chainSort
            Export.save(session, name: "chains.csv") { try $0.writeChains(ids: $0.reader.chainOrder(sort), to: $1) }
        } else {
            let sort = redirectSort
            Export.save(session, name: "redirects.csv") { try $0.writeRedirects(ids: $0.reader.redirectOrder(sort), to: $1) }
        }
    }

    private var chainTable: some View {
        LazyTable(list: chains, columns: ChainRow.columns(origin: session.displayOrigin), selection: $selection, sort: $chainSort, open: { _ in }) { _ in EmptyView() }
            .task(id: Reload(query: chainSort, revision: session.revision)) {
                guard let reader = session.reader else { return }
                let sort = chainSort
                await chains.show(for: sort, order: { try reader.chainOrder(sort) }) { try reader.chainRows($0) }
            }
    }

    private var redirectTable: some View {
        LazyTable(list: redirects, columns: RedirectRow.columns(origin: session.displayOrigin), selection: $selection, sort: $redirectSort, open: { _ in }) { _ in EmptyView() }
            .task(id: Reload(query: redirectSort, revision: session.revision)) {
                guard let reader = session.reader else { return }
                let sort = redirectSort
                await redirects.show(for: sort, order: { try reader.redirectOrder(sort) }) { try reader.redirectRows($0) }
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
        let summary = session.summary
        let t = summary?.thresholds ?? session.config.thresholds
        let counts = IssueCounts { summary?.count($0) ?? 0 }
        let isEmpty = counts == IssueCounts { _ in 0 }
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                // Разбивка по уровням (P-730-8): на вкладке – только ошибки.
                if !isEmpty {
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
                        let items = IssueID.allCases.filter { $0.group == group && summary?.count($0) ?? 0 > 0 }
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
                                        Text("\(summary?.count(id) ?? 0)").monospacedDigit().foregroundStyle(.secondary)
                                    }
                                    .tag(id)
                                }
                            }
                        }
                    }
                }
                .overlay {
                    if isEmpty { Text(session.emptyIssuesText).foregroundStyle(.secondary) }
                }
            }
            // Названия проверок короткие, место нужнее таблице страниц (P-730-6).
            .frame(minWidth: 280, idealWidth: 360, maxWidth: 480)

            Group {
                if let selectedIssue {
                    // У каждой проверки свой список: строки прежней под новым заголовком не покажутся.
                    IssueDetail(session: session, issue: selectedIssue, selection: $selection).id(selectedIssue)
                } else {
                    Text("Выберите проблему слева").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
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

extension CrawlSession {
    /// Что написать вместо пустого списка проблем.
    var emptyIssuesText: String {
        if let summary { return summary.pages == 0 ? "Пока нет данных" : "Проблем не найдено" }
        return isRunning || analysisIsFinal ? "Пока нет данных" : "Проверки считаются…"
    }
}

struct IssueDetail: View {
    @Environment(AppModel.self) private var app
    let session: CrawlSession
    let issue: IssueID
    @Binding var selection: Int32?
    @State private var list = RowList<IssueRow>()
    @State private var sort: [ColumnSort<PageColumn>] = []

    var body: some View {
        let t = session.summary?.thresholds ?? session.config.thresholds
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SeverityIcon(severity: issue.severity)
                Text(issue.title(t)).font(.headline)
                DelayedProgress(list.isUpdating)
                Spacer()
                Button { export() } label: { Label("Экспорт таблицы", systemImage: "square.and.arrow.down") }
                    .help("Выгрузить страницы этой проверки в CSV (⌘E)")
                    .disabled(session.summary == nil)
            }
            let help = IssueHelp.text(issue)
            if !help.isEmpty {
                Text(help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            (Text("Как исправить: ").bold() + Text(issue.howToFix(t)))
                .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            ReadError(list.error)
            LazyTable(list: list, columns: IssueRow.columns(issue, origin: session.displayOrigin), selection: $selection, sort: $sort,
                      open: { Export.openInBrowser($0.page.rawURL) }) { PageContextMenu(row: $0.page) }
        }
        .padding(12)
        .task(id: Reload(query: sort, revision: session.revision)) {
            guard let reader = session.reader else { return }
            let (issue, sort) = (issue, sort)
            await list.show(for: sort, order: { try reader.order(issue: issue, sort: sort) }) { ids in
                let rows = try reader.rows(ids)
                return zip(rows, try reader.values(of: issue, rows)).map(IssueRow.init)
            }
        }
        .onChange(of: app.exportTableRequest) { export() }
    }

    private func export() {
        let (issue, sort) = (issue, sort)
        Export.save(session, name: "issue-\(issue.rawValue).csv") { try $0.writeIssue(issue, ids: $0.reader.order(issue: issue, sort: sort), to: $1) }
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
            "Признаки по HTML ответа сервера: в скриптах страницы не меньше 20 адресов этого сайта, которых нет среди ссылок <a>, и их больше, чем самих ссылок; или в HTML меньше 10 слов при подключённых скриптах. При обходе SEOpars JavaScript не выполняет, поэтому это подсказка, а не замер: точный ответ для одной страницы даёт вкладка «JavaScript» инспектора. Пустую страницу со скриптами отдаёт и защита от роботов. Содержимое, которое скрипт догружает запросом к серверу, по этим признакам не видно."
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
            "Проверяются цели hreflang, загруженные в этом обходе."
        case .hreflangInvalidCode:
            "Язык — ISO 639-1, регион — ISO 3166-1 alpha-2 через дефис: en-GB, а не en-UK; ru, а не ru-RUS."
        case .metaRefresh:
            "Учитывается <meta http-equiv=\"refresh\"> на HTML-странице с кодом 200. Адрес перехода — в колонке и в инспекторе. По meta refresh обходчик не переходит: страница, на которую ведёт только он, в обход не попадёт."
        case .nonHTMLContentType:
            "Ответ начинается как HTML-документ, а заголовок Content-Type — text/plain или его нет. Страницу с text/plain SEOpars не разбирает, как не разбирает её браузер; без заголовка — разбирает."
        case .notInSitemap:
            "Индексируемые HTML-страницы с кодом 200, которых нет ни в одном загруженном файле sitemap. Если sitemap не загрузился или выключен в настройках, проверка молчит."
        case .inMultipleSitemaps:
            "Адрес записан в двух и более файлах sitemap, файлы – в колонке и в инспекторе."
        case .headInvalidElement:
            "Читается исходный HTML до исправления разметки. Голова страницы — от начала до </head> или <body>. По Google Search Central, на первом недопустимом элементе Google считает <head> законченным и дальше его не читает (проверено 2026-11-12). Содержимое <noscript> не проверяется: при включённом JavaScript браузер читает его как текст."
        case .headBodyMultiple, .headBodyMissing:
            "Теги считаются в исходном HTML без комментариев и содержимого script, style, template, noscript."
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
        let o = session.overview, summary = session.summary
        let grid = [GridItem(.adaptive(minimum: 170), spacing: 12)]
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Строки счётчиков на «Обзоре» нет (P-730-9): плитки её повторяют. Пометка о промежуточных данных – здесь.
                if let note = session.provisionalText {
                    Label(note, systemImage: "hourglass").font(.callout).foregroundStyle(.secondary)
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
                        Tile(title: "HTML с кодом 200", value: o?.content) { app.showPages(.content) }
                        Tile(title: "Индексируются", value: summary?.indexable) { app.showPages(.indexable) }
                        Tile(title: "Редиректы 3xx", value: s.status3xx, color: .warning) { app.showPages(.redirects) }
                        // Без перехода: «Ссылки» считают все виды ссылок и показывают до 5000 строк, число не совпадёт.
                        Tile(title: "Внутренних ссылок", value: summary == nil ? nil : o?.internalLinks)
                        Tile(title: "URL в sitemap", value: o?.sitemapURLs) { app.showPages(.inSitemap) }
                        Tile(title: "Среднее время ответа", text: o.map { "\($0.responseMs) мс" } ?? "…")
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Главные проблемы").font(.headline)
                        Spacer()
                        Button("Все проблемы") { app.crawlTab = .issues }
                    }
                    let top = summary.map { summary in
                        IssueID.allCases.map { ($0, summary.count($0)) }.filter { $0.1 > 0 }
                            .sorted { ($0.0.severity, -$0.1) < ($1.0.severity, -$1.1) }.prefix(12)
                    } ?? []
                    if top.isEmpty { Text(session.emptyIssuesText).foregroundStyle(.secondary) }
                    ForEach(Array(top), id: \.0) { id, n in
                        // Строка – кнопка (P-730-1): «Проблемы» с этой проверкой. Число рядом с названием (P-730-9).
                        Button { app.showIssue(id) } label: {
                            HStack(spacing: 8) {
                                SeverityIcon(severity: id.severity)
                                Text(id.title(summary?.thresholds ?? session.config.thresholds))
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

                if let robots = o?.robotsText {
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

    /// `value` nil – ещё считается.
    init(title: String, value: Int?, color: StatusColor = .plain, action: (() -> Void)? = nil) {
        self.title = title
        self.text = value.map { "\($0)" } ?? "…"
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
