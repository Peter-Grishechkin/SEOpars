import AppKit
import SEOparsCore
import SwiftUI

/// Настройки нового обхода.
struct SettingsView: View {
    @Binding var config: CrawlConfig
    @Binding var headerValues: [UUID: String]
    let editable: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Область") {
                    Picker("Границы", selection: $config.scope) {
                        ForEach(CrawlScopeKind.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Stepper(config.maxDepth == 0 ? "Глубина: без ограничения" : "Глубина: до \(config.maxDepth)", value: $config.maxDepth, in: 0...50)
                }
                Section("Скорость") {
                    SpeedSteppers(config: $config)
                    Stepper("Тайм-аут: \(config.timeoutSeconds) с", value: $config.timeoutSeconds, in: 5...120, step: 5)
                    Text("Пауза общая для всех потоков. Если в robots.txt задан Crawl-delay больше паузы, используется он.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Робот") {
                    Picker("User-Agent", selection: $config.userAgentPreset) {
                        ForEach(UserAgentPreset.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if config.userAgentPreset == .custom {
                        TextField("Строка User-Agent", text: $config.customUserAgent)
                    }
                    Toggle("Учитывать robots.txt", isOn: $config.respectRobots)
                    Text("Для YandexBot применяется Clean-param из robots.txt. Группа правил выбирается по роботу: YandexBot → Yandex → *, Googlebot → *.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LoginSection(config: $config, values: $headerValues)
                AccessSection(config: $config, values: $headerValues)
                Section("Sitemap") {
                    Toggle("Загружать sitemap.xml", isOn: $config.useSitemap)
                    TextField("Адрес sitemap (пусто — из robots.txt или /sitemap.xml)", text: $config.sitemapURL)
                        .disabled(!config.useSitemap)
                    Toggle("Обходить адреса из sitemap", isOn: $config.crawlSitemapURLs)
                        .disabled(!config.useSitemap)
                    Text("Нужно для поиска страниц-сирот: есть в sitemap, но на них никто не ссылается.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Фильтры URL (регулярные выражения, по одному в строке)") {
                    LinesEditor(title: "Исключить", lines: $config.excludePatterns, placeholder: "/wp-admin/\n\\?add-to-cart=")
                    LinesEditor(title: "Обходить только", lines: $config.includePatterns, placeholder: "/blog/")
                    LinesEditor(title: "Игнорировать параметры (* в конце — по префиксу)", lines: $config.ignoredParams, placeholder: "utm_*", isRegex: false)
                }
                RewriteSection(config: $config)
                ContentAreaSection(exclusion: $config.contentExclusion)
                CustomFieldsSection(fields: $config.customFields)
                ZoneRulesSection(rules: $config.zoneRules)
                ThresholdsSection(thresholds: $config.thresholds)
            }
            .formStyle(.grouped)
            .disabled(!editable)
            HStack {
                Button("Сбросить настройки") {
                    config = CrawlConfig(startURL: config.startURL, mode: config.mode, listURLs: config.listURLs)
                    headerValues = [:]
                }
                    .disabled(!editable)
                Spacer()
                Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 620, height: 680)
    }
}

/// Потоки и пауза: в настройках нового обхода и у обхода на паузе (P-661). Число вне пределов (обход из CLI)
/// показывается как есть и меняется только по нажатию.
struct SpeedSteppers: View {
    @Binding var config: CrawlConfig

    var body: some View {
        Stepper("Потоков: \(config.concurrency)", value: $config.concurrency, in: 1...10)
        Stepper("Пауза между запросами: \(config.delayMs) мс", value: $config.delayMs, in: 0...10_000, step: 100)
    }
}

extension CrawlConfig {
    init(startURL: String, mode: CrawlMode, listURLs: [String]) {
        self.init()
        self.startURL = startURL
        self.mode = mode
        self.listURLs = listURLs
    }
}

extension CrawlConfig {
    /// «вход: demo; заголовки: X-Token; cookie принимаются» – для строк настроек. nil – доступ обычный.
    var accessSummary: String? {
        let parts = (login.isEmpty ? [] : ["вход: \(login)" + (passwordWarning == nil ? "" : " (по http пароль уйдёт открытым текстом)")])
            + (customHeaders.isEmpty ? [] : ["заголовки: \(customHeaders.map(\.name).joined(separator: ", "))"])
            + (acceptCookies ? ["cookie принимаются"] : [])
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }

    var rewriteSummary: String? {
        let parts = rewriteRules.map(\.summary) + (lowercaseURLs ? ["нижний регистр"] : [])
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }
}

extension Binding {
    /// Привязка к элементу списка по id, а не по индексу, как у `ForEach($rules)`. Поле ввода удалённой строки,
    /// если в нём был фокус, ещё раз читает свою привязку, а индекс уже за концом массива: приложение
    /// падало на `Array._checkSubscript` (2026-11-12). Здесь такое поле читает прежнюю строку, запись теряется.
    @MainActor func element<E: Identifiable & Sendable>(_ element: E) -> Binding<E> where Value == [E], E.ID: Sendable {
        Binding<E>(
            get: { wrappedValue.first { $0.id == element.id } ?? element },
            set: { new in
                guard let i = wrappedValue.firstIndex(where: { $0.id == element.id }) else { return }
                wrappedValue[i] = new
            }
        )
    }
}

/// Вход на стенд, закрытый паролем на уровне сервера (P-1069).
struct LoginSection: View {
    @Binding var config: CrawlConfig
    @Binding var values: [UUID: String]

    var body: some View {
        Section("Вход по логину и паролю") {
            TextField("Логин", text: $config.login, prompt: Text("пусто – сайт открыт"))
            if let problem = config.loginProblem { Text(problem).font(.caption).foregroundStyle(StatusColor.error) }
            PasswordField(login: config.login, values: $values)
            if let warning = config.passwordWarning {
                Label { Text(warning) } icon: { Image(systemName: "lock.open.fill").foregroundStyle(StatusColor.warningIcon).accessibilityHidden(true) }
                    .font(.caption)
            }
            Text("Для стендов, где браузер спрашивает логин и пароль в отдельном окне (HTTP Basic). Форма входа на самой странице так не работает. Пароль хранится в Связке ключей отдельно для каждого сайта, в файле обхода – один логин. Пустой пароль – взять сохранённый для этого сайта. Стенды обычно закрыты и от роботов: если robots.txt запрещает весь сайт, отключите «Учитывать robots.txt».")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct PasswordField: View {
    let login: String
    @Binding var values: [UUID: String]

    var body: some View {
        SecureField("Пароль", text: Binding(get: { values[CrawlConfig.passwordField] ?? "" }, set: { values[CrawlConfig.passwordField] = $0 }), prompt: Text("сохранённый"))
            .disabled(login.isEmpty)
    }
}

/// Доступ по белому списку владельца сайта (P-23): свои заголовки и cookie.
struct AccessSection: View {
    @Binding var config: CrawlConfig
    @Binding var values: [UUID: String]

    var body: some View {
        Section("Доступ по белому списку владельца сайта") {
            ForEach(config.customHeaders) { header in
                HStack {
                    TextField("Имя заголовка", text: $config.customHeaders.element(header).name, prompt: Text("X-Access-Token"))
                        .labelsHidden()
                        .font(.system(.callout, design: .monospaced))
                    HeaderValueField(header: header, values: $values).labelsHidden()
                    Button {
                        config.customHeaders.removeAll { $0.id == header.id }
                        values[header.id] = nil
                    } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Удалить заголовок")
                        .accessibilityLabel("Удалить заголовок")
                }
                if !header.name.isEmpty, let problem = CustomHeader.nameProblem(header.name) {
                    Text(problem).font(.caption).foregroundStyle(StatusColor.error)
                }
            }
            Button("Добавить заголовок") { config.customHeaders.append(CustomHeader(name: "")) }
            Text("Заголовки уходят только на сайт обхода, а если он начат по https – только по https. Значение хранится в Связке ключей отдельно для каждого сайта, в файле обхода – одно имя. Пустое значение – взять сохранённое для этого сайта.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Принимать cookie", isOn: $config.acceptCookies)
            Text("Нужно, если сайт пускает только с cookie. Они живут в памяти, пока открыт обход, и в файл не пишутся.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Поле значения заголовка: скрыто точками, как пароль.
struct HeaderValueField: View {
    let header: CustomHeader
    @Binding var values: [UUID: String]

    var body: some View {
        SecureField("Значение \(header.name)", text: Binding(get: { values[header.id] ?? "" }, set: { values[header.id] = $0 }), prompt: Text("значение"))
        if let value = values[header.id], !value.isEmpty, let problem = CustomHeader.valueProblem(value, name: header.name) {
            Text(problem).font(.caption).foregroundStyle(StatusColor.error)
        }
    }
}

/// Переписывание адресов до обхода (P-6) и проверка «адрес до / после».
struct RewriteSection: View {
    @Binding var config: CrawlConfig
    @State private var sample = ""

    var body: some View {
        Section("Переписывание адресов до обхода") {
            ForEach(config.rewriteRules) { rule in
                let bound = $config.rewriteRules.element(rule)
                HStack {
                    TextField("Регулярное выражение", text: bound.pattern, prompt: Text("[?&]PAGEN_1=1$"))
                    Text("→").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Замена", text: bound.replacement, prompt: Text("пусто – удалить"))
                    Button { config.rewriteRules.removeAll { $0.id == rule.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Удалить правило")
                        .accessibilityLabel("Удалить правило")
                }
                .labelsHidden()
                .font(.system(.callout, design: .monospaced))
                if rule.isInvalid { Text("Ошибка в выражении: \(rule.pattern)").font(.caption).foregroundStyle(StatusColor.error) }
            }
            Button("Добавить правило") { config.rewriteRules.append(URLRewriteRule(pattern: "", replacement: "")) }
            Toggle("Приводить адреса к нижнему регистру", isOn: $config.lowercaseURLs)
            Text("Правила применяются по порядку к ссылкам, стартовому адресу, списку URL, sitemap и canonical – только к адресам своего сайта. $1 в замене – группа из выражения. Цель редиректа не переписывается: на неё ведёт сам сервер. Адреса с большими буквами – разные страницы, если сервер их различает: в нижнем регистре такие дубли в отчёт не попадут.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Адрес для проверки", text: $sample, prompt: Text("https://example.ru/catalog/?PAGEN_1=1"))
            if let result = URLRewriter.preview(sample, config: config) {
                LabeledContent("До", value: result.before)
                LabeledContent("После", value: result.after)
                if let problem = result.problem { Text(problem).font(.caption).foregroundStyle(StatusColor.error) }
            } else if !sample.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Это не адрес страницы").font(.caption).foregroundStyle(StatusColor.error)
            }
        }
    }
}

/// Область контента (P-5): что не считать текстом страницы, и проверка на вставленном HTML.
struct ContentAreaSection: View {
    @Binding var exclusion: ContentExclusion
    @State private var sample = ""
    @State private var showPreview = false

    var body: some View {
        Section("Область контента: что не считать текстом страницы") {
            LinesEditor(title: "Теги, по одному в строке", lines: $exclusion.tags, placeholder: "nav\nheader\nfooter", isRegex: false)
            LinesEditor(title: "Классы", lines: $exclusion.classes, placeholder: "elementor-location-footer", isRegex: false)
            LinesEditor(title: "id", lines: $exclusion.ids, placeholder: "cookie-banner", isRegex: false)
            if let bad = exclusion.invalidName {
                Text("Нужно имя, а не селектор: \(bad)").font(.caption).foregroundStyle(StatusColor.error)
            }
            Text("По тексту без этих блоков считаются слова, полные и почти дубли, «Нет H2» и «Первый H2 повторяется». <header> и <footer> внутри <main> и <article> остаются в тексте, названные классом или id исключаются везде. Если вне блоков текста нет, страница считается целиком. Настройка действует только на новый обход: в готовом числа не пересчитываются.")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup(isExpanded: $showPreview) {
                TextEditor(text: $sample)
                    .font(.system(.callout, design: .monospaced))
                    .frame(height: 90)
                    .accessibilityLabel("HTML для проверки области контента")
                if sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Вставьте HTML страницы – появятся число слов и первый H2.").font(.caption).foregroundStyle(.secondary)
                } else {
                    let info = HTMLAnalyzer.parse(sample, exclusion: exclusion).info
                    LabeledContent("Слов", value: info.wordsSummary)
                    LabeledContent("Первый H2", value: info.firstH2.map { $0.isEmpty ? "(пусто)" : $0 } ?? "нет")
                }
            } label: {
                // Действие на подписи – как у «Зон ссылок» ниже: без него блок не раскрыть «Универсальным доступом».
                Text("Проверить на вставленном HTML")
                    .accessibilityAction { showPreview.toggle() }
            }
        }
    }
}

/// Свои поля со страниц (P-1066) и проверка на вставленном HTML.
struct CustomFieldsSection: View {
    private struct Sample: Equatable { var fields: [CustomField], html: String }

    @Binding var fields: [CustomField]
    @State private var html = ""
    @State private var values: [UUID: FieldValue] = [:]
    @State private var showPreview = false

    var body: some View {
        Section("Свои поля со страниц: цена, артикул, наличие") {
            ForEach(fields) { field in
                let bound = $fields.element(field)
                VStack(spacing: 6) {
                    HStack {
                        TextField("Название", text: bound.name, prompt: Text("Цена"))
                        Picker("Как искать", selection: bound.source) { ForEach(CustomField.Source.allCases, id: \.self) { Text($0.title).tag($0) } }.fixedSize()
                        Picker("Что взять", selection: bound.take) {
                            ForEach(CustomField.Take.allCases.filter { field.source == .css || $0 != .attribute }, id: \.self) { Text($0.title).tag($0) }
                        }
                        .fixedSize()
                        Button { fields.removeAll { $0.id == field.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help("Удалить поле")
                            .accessibilityLabel("Удалить поле")
                    }
                    HStack {
                        TextField(field.source.title, text: bound.pattern, prompt: Text(field.source == .css ? ".product .price" : #""price":\s*"?([\d.]+)"#))
                        if field.take == .attribute { TextField("HTML-атрибут", text: bound.attribute, prompt: Text("content")).frame(width: 130) }
                    }
                    .font(.system(.callout, design: .monospaced))
                }
                .labelsHidden()
                // У регулярки атрибута нет: вместо него – группа.
                .onChange(of: field.source) { _, new in if new == .regex, field.take == .attribute { bound.wrappedValue.take = .text } }
                if !(field.name + field.pattern).isEmpty, let problem = field.problem { Text(problem).font(.caption).foregroundStyle(StatusColor.error) }
            }
            Button("Добавить поле") { fields.append(CustomField()) }.disabled(fields.count >= CustomField.maxCount)
            if fields.allSatisfy({ $0.problem == nil }), let problem = CustomField.problem(in: fields) { Text(problem).font(.caption).foregroundStyle(StatusColor.error) }
            Text("Каждое поле – колонка на вкладке «Страницы» и в pages.csv. Селектор ищет по всей странице, а не по области контента, регулярка – по исходному HTML вместе со скриптами и JSON-LD; из неё берётся первая группа в скобках, а без групп – всё совпадение. Если совпадений несколько, показано первое и их число. Настройка действует только на новый обход: HTML страниц в файле не хранится.")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup(isExpanded: $showPreview) {
                TextEditor(text: $html)
                    .font(.system(.callout, design: .monospaced))
                    .frame(height: 90)
                    .accessibilityLabel("HTML для проверки своих полей")
                if html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || fields.isEmpty {
                    Text("Добавьте поле и вставьте HTML страницы – появятся значения.").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(fields) { field in
                        if field.problem == nil, let v = values[field.id] {
                            LabeledContent(field.title, value: (v.isEmpty ? "пусто" : v.shown) + (v.matches > 1 ? " (совпадений: \(v.matches), показано первое)" : ""))
                        }
                    }
                }
            } label: {
                Text("Проверить на вставленном HTML")
                    .accessibilityAction { showPreview.toggle() }
            }
            // В фоне: регулярка с большим перебором занимает до секунды.
            .task(id: Sample(fields: fields, html: html)) {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                let found = await Self.preview(fields.filter { $0.problem == nil }, html)
                if !Task.isCancelled { values = found }
            }
        }
    }

    private nonisolated static func preview(_ fields: [CustomField], _ html: String) async -> [UUID: FieldValue] {
        Dictionary(zip(fields.map(\.id), CustomField.preview(fields, html: html))) { a, _ in a }
    }
}

/// Свои правила зон ссылок (№ 115) и проверка на вставленном HTML.
struct ZoneRulesSection: View {
    @Binding var rules: [ZoneRule]
    @State private var sample = ""
    @State private var showPreview = false

    var body: some View {
        Section("Зоны ссылок: свои правила раньше эвристики") {
            ForEach(rules) { rule in
                let bound = $rules.element(rule)
                HStack {
                    Picker("Зона", selection: bound.zone) {
                        ForEach(ZoneRule.assignableZones, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    Text("←").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("CSS-селектор предка", text: bound.selector, prompt: Text(".elementor-location-header"))
                        .font(.system(.callout, design: .monospaced))
                        .accessibilityLabel("CSS-селектор для зоны «\(rule.zone.title)»")
                    Button { rules.removeAll { $0.id == rule.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Удалить правило")
                        .accessibilityLabel("Удалить правило")
                }
                if !rule.selector.isEmpty, let error = HTMLAnalyzer.selectorError(rule.selector) {
                    Text(error).font(.caption).foregroundStyle(StatusColor.error)
                }
            }
            Button("Добавить правило") { rules.append(ZoneRule(zone: .header, selector: "")) }
            Text("Ссылка внутри элемента, подходящего под селектор, получает зону правила. Срабатывает ближайший подходящий предок, при равенстве — правило выше. Правила применяются во время обхода: в готовом обходе зоны не пересчитываются.")
                .font(.caption).foregroundStyle(.secondary)
            // В Form у треугольника DisclosureGroup нет действий «Универсального доступа»: блок не раскрывали
            // ни VoiceOver, ни AXPress (2026-11-12). Действие на подписи добавляет треугольнику AXPress.
            DisclosureGroup(isExpanded: $showPreview) {
                TextEditor(text: $sample)
                    .font(.system(.callout, design: .monospaced))
                    .frame(height: 90)
                    .accessibilityLabel("HTML для проверки правил")
                let results = preview
                if results.isEmpty {
                    Text("Вставьте HTML со ссылками — появятся их зоны.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(results.indices, id: \.self) { i in
                    let r = results[i]
                    HStack(alignment: .firstTextBaseline) {
                        Text(r.link).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(r.zone.title)
                        if r.zone != r.heuristic {
                            Text("(эвристика: \(r.heuristic.title))").foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    .accessibilityElement(children: .combine)
                }
            } label: {
                Text("Проверить на вставленном HTML")
                    .accessibilityAction { showPreview.toggle() }
            }
        }
    }

    /// Ссылки из вставленного HTML: зона по правилам и зона по одной эвристике.
    var preview: [(link: String, zone: LinkZone, heuristic: LinkZone)] {
        guard !sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let byRules = HTMLAnalyzer.parse(sample, zoneRules: rules).links
        let byHeuristic = HTMLAnalyzer.parse(sample).links
        return zip(byRules, byHeuristic).prefix(50).map { r, h in
            (link: r.anchor.isEmpty ? r.href : "\(r.anchor) — \(r.href)", zone: r.zone, heuristic: h.zone)
        }
    }
}

struct ThresholdsSection: View {
    @Binding var thresholds: Thresholds

    var body: some View {
        Section("Пороги проверок (ориентиры, не нормы поисковиков)") {
            Stepper("Title: от \(thresholds.titleMin)", value: $thresholds.titleMin, in: 1...200)
            Stepper("Title: до \(thresholds.titleMax)", value: $thresholds.titleMax, in: 10...300)
            Stepper("Description: от \(thresholds.descriptionMin)", value: $thresholds.descriptionMin, in: 1...300, step: 5)
            Stepper("Description: до \(thresholds.descriptionMax)", value: $thresholds.descriptionMax, in: 10...500, step: 5)
            Stepper("Глубокие страницы: глубже \(thresholds.maxClickDepth) кликов", value: $thresholds.maxClickDepth, in: 1...20)
            Stepper("Мало текста: меньше \(thresholds.minWords) слов", value: $thresholds.minWords, in: 0...2000, step: 10)
            Stepper("Медленный ответ: дольше \(thresholds.slowResponseMs) мс", value: $thresholds.slowResponseMs, in: 100...20_000, step: 100)
            Stepper("Мало входящих: 1–\(thresholds.fewInlinksMax)", value: $thresholds.fewInlinksMax, in: 1...20)
            Stepper("H1: до \(thresholds.h1Max) символов", value: $thresholds.h1Max, in: 10...300, step: 5)
            Stepper("H2: до \(thresholds.h2Max) символов", value: $thresholds.h2Max, in: 10...300, step: 5)
            Stepper("Alt картинки: до \(thresholds.altMax) символов", value: $thresholds.altMax, in: 10...500, step: 10)
            Stepper("Внутренних исходящих ссылок: до \(thresholds.outInternalMax)", value: $thresholds.outInternalMax, in: 50...10_000, step: 50)
            Stepper("Внешних исходящих ссылок: до \(thresholds.outExternalMax)", value: $thresholds.outExternalMax, in: 1...500)
            Stepper("Адрес: до \(thresholds.urlMax) символов", value: $thresholds.urlMax, in: 20...2000, step: 5)
            Stepper("Почти дубли текста: сходство от \(thresholds.nearDuplicatePercent) %", value: $thresholds.nearDuplicatePercent, in: 80...99)
            Toggle("Почти дубли – только среди индексируемых страниц", isOn: $thresholds.nearDuplicateIndexableOnly)
            LinesEditor(title: "Неинформативные анкоры, по одной фразе в строке", lines: $thresholds.nonDescriptiveAnchors, placeholder: "подробнее\nread more", isRegex: false)
        }
    }
}

struct LinesEditor: View {
    let title: String
    @Binding var lines: [String]
    let placeholder: String
    var isRegex = true
    @State private var text = ""

    private static func parse(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout)
            TextEditor(text: $text)
                .font(.system(.callout, design: .monospaced))
                .frame(height: 54)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(placeholder).font(.system(.callout, design: .monospaced)).foregroundStyle(.tertiary)
                            .padding(.leading, 5).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel(title)
                .onChange(of: text) { _, new in lines = Self.parse(new) }
                // Список сменился снаружи: «Сбросить настройки».
                .onChange(of: lines) { _, new in if Self.parse(text) != new { text = new.joined(separator: "\n") } }
            if isRegex, let bad = lines.first(where: { (try? NSRegularExpression(pattern: $0)) == nil }) {
                Text("Ошибка в выражении: \(bad)").font(.caption).foregroundStyle(StatusColor.error)
            }
        }
        .onAppear { text = lines.joined(separator: "\n") }
    }
}

/// Пороги уже сделанного обхода меняются без повторного обхода, скорость – пока он стоит и есть что продолжать (P-661).
struct ThresholdsSheet: View {
    let session: CrawlSession
    @State private var thresholds: Thresholds
    @State private var config: CrawlConfig
    @State private var headerValues: [UUID: String] = [:]
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    /// Значения – до первого показа: `LinesEditor` берёт текст при появлении и вписал бы список по умолчанию вместо сохранённого.
    init(session: CrawlSession) {
        self.session = session
        _config = State(initialValue: session.config)
        _thresholds = State(initialValue: session.config.thresholds)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                ThresholdsSection(thresholds: $thresholds)
                Section("Настройки этого обхода") {
                    LabeledContent("Границы", value: config.scope.title)
                    LabeledContent("Глубина", value: config.maxDepth == 0 ? "без ограничения" : "\(config.maxDepth)")
                    if session.canResume {
                        SpeedSteppers(config: $config)
                        Text("Новая скорость действует после «Продолжить». Если в robots.txt задан Crawl-delay больше паузы, используется он.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        let c = session.config
                        LabeledContent("Потоков / пауза", value: "\(c.concurrency) / \(c.delayMs) мс")
                        if session.isRunning {
                            Text("Чтобы сменить скорость, поставьте обход на паузу.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("Робот", value: config.userAgentPreset.title)
                    if let access = config.accessSummary { LabeledContent("Доступ", value: access) }
                    if !config.login.isEmpty, !session.isRunning {
                        PasswordField(login: config.login, values: $headerValues)
                        Text("Пароль – в Связке ключей. Введите новый, если его сменили или на этом Mac его ещё нет.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !config.customHeaders.isEmpty, !session.isRunning {
                        ForEach(config.customHeaders) { HeaderValueField(header: $0, values: $headerValues) }
                        Text("Значения заголовков – в Связке ключей. Введите новое, если владелец сайта его сменил или на этом Mac его ещё нет.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent("robots.txt", value: config.respectRobots ? "учитывается" : "игнорируется")
                    LabeledContent("Sitemap", value: config.useSitemap ? (config.sitemapURL.isEmpty ? "авто" : config.sitemapURL) : "не загружается")
                    if let whole = session.overview?.countsWholeText {
                        LabeledContent("Не считается текстом", value: whole ? "ничего: слова – по всей странице" : config.contentExclusion.summary)
                    }
                    if let rewrite = config.rewriteSummary { LabeledContent("Переписывание адресов", value: rewrite) }
                    if !config.customFields.isEmpty { LabeledContent("Свои поля", value: config.customFields.map(\.summary).joined(separator: "\n")) }
                    if !config.excludePatterns.isEmpty { LabeledContent("Исключить", value: config.excludePatterns.joined(separator: ", ")) }
                    if !config.includePatterns.isEmpty { LabeledContent("Только", value: config.includePatterns.joined(separator: ", ")) }
                    Text("Чтобы обойти сайт с другими границами, роботом или фильтрами, начните новый обход (⌘N): настройки этого подставятся.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                if let error { Text(error).font(.caption).foregroundStyle(StatusColor.error) }
                Spacer()
                Button("Отмена") { dismiss() }
                Button("Применить") {
                    do { try config.saveHeaderValues(headerValues, to: session.headerVault) } catch {
                        self.error = "\(error)"
                        return
                    }
                    session.updateSpeed(concurrency: config.concurrency, delayMs: config.delayMs)
                    session.updateThresholds(thresholds)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 560, height: 620)
    }
}

// MARK: - Экспорт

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
        start(session, to: folder) {
            try FileManager.default.createDirectory(at: $1, withIntermediateDirectories: true)
            try $0.writeAll(to: $1)
        } done: {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    /// Отчёт по весам (P-18): выбрать файл со списком адресов, затем куда сохранить CSV.
    static func weightReport(_ session: CrawlSession) {
        let open = NSOpenPanel()
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowedContentTypes = [.plainText, .commaSeparatedText]
        open.message = "Файл с адресами, по одному в строке"
        open.prompt = "Выбрать"
        guard open.runModal() == .OK, let listURL = open.url else { return }
        let list: [String]
        do { list = WeightReport.readList(try String(contentsOf: listURL, encoding: .utf8)) } catch {
            NSAlert(error: error).runModal()
            return
        }
        guard !list.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "В файле нет адресов"
            alert.informativeText = "Нужны адреса по одному в строке. Строки с «#» в начале пропускаются."
            alert.runModal()
            return
        }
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
                    alert.informativeText = (error as? StoreError)?.description ?? error.localizedDescription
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
