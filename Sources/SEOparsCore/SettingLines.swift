import Foundation

/// Настройка обхода словами: «Предел глубины» – «3». Список один для листа настроек обхода и для сравнения обходов (P-747-44), а названия – те же, что в шапке ТЗ.
public struct SettingLine: Sendable, Equatable {
    public var name: String
    public var value: String

    /// Область контента: сравнение и обходы старше 2026-12-21 смотрят на неё особо.
    static let content = "Не считалось текстом"
}

extension CrawlConfig {
    /// Всё, от чего зависит результат обхода. Новую настройку дописать сюда – она появится и в листе, и в сравнении.
    ///
    /// Нет скорости и порогов: на то, что собрано, они не влияют, а в листе их меняют. Нет и адреса со списком URL: они в заголовке окна, а сравнение сверяет их само.
    /// Пароля и значений заголовков в настройках не бывает – только логин и имена. `failures` – robots.txt, которые не загрузились.
    func settingLines(_ failures: [String: RobotsFailure] = [:], start: String? = nil) -> [SettingLine] {
        func list(_ items: [String]) -> String { items.isEmpty ? "нет" : items.joined(separator: ", ") }
        var lines: [SettingLine] = []
        func add(_ name: String, _ value: String) { lines.append(SettingLine(name: name, value: value)) }
        add("Режим", mode.title)
        // Как в обходчике: у списка подпапка не действует (P-747-34), а глубже самих адресов он не идёт.
        add("Границы", (mode == .list && scope == .subfolder ? .host : scope).title)
        if mode == .spider { add("Предел глубины", depthSummary) }
        add("User-Agent", agentSummary)
        add("Запреты robots.txt", robotsMode.report(failures, start: start))
        // robots.txt стартового сайта не загрузился – адреса sitemap в нём не узнать.
        let auto = start.flatMap { failures[$0] } == nil ? "из robots.txt или /sitemap.xml" : "/sitemap.xml"
        // Пароль внутри адреса запрещён с P-1069, но в файлах старше он мог остаться.
        let sitemap = sitemapURL.isEmpty ? auto : Self.hasCredentials(sitemapURL) ? "адрес с логином и паролем" : sitemapURL
        // По списку URL адреса из sitemap не обходятся при любой настройке.
        add("Sitemap", useSitemap ? sitemap + (crawlSitemapURLs || mode == .list ? "" : ", адреса из него не обходились") : "не читался")
        add("Только адреса по правилам", list(includePatterns))
        add("Без адресов по правилам", list(excludePatterns))
        add("Игнорируемые параметры", list(ignoredParams.sorted()))
        add("Переписывание адресов", rewriteSummary ?? "нет")
        add("Свои поля", list(customFields.map(\.summary)))
        add("Свои правила зон ссылок", list(zoneRules.filter { !$0.selector.allSatisfy(\.isWhitespace) }.map { "\($0.zone.title) ← \($0.selector)" }))
        add("Не загружались файлы", list(skipExtensions.sorted()))
        add("Предел размера страницы", "\(maxBodyBytes / 1024 / 1024) МБ")
        add("Тайм-аут", "\(timeoutSeconds) с")
        add("Вход по паролю", login.isEmpty ? "без входа" : "логин \(login.prefix { $0 != ":" })")
        add("Свои заголовки", list(customHeaders.map(\.name).sorted()))
        add("Cookie", acceptCookies ? "да" : "нет")
        add(SettingLine.content, list([contentExclusion.summary].filter { !$0.isEmpty }))
        return lines
    }

    public var depthSummary: String { maxDepth == 0 ? "нет" : "\(maxDepth)" }

    /// Название робота, а у своего User-Agent – сама строка.
    public var agentSummary: String { userAgentPreset == .custom ? userAgent : userAgentPreset.title }

    /// nil – адреса не переписываются.
    public var rewriteSummary: String? {
        let parts = rewriteRules.map(\.summary) + (lowercaseURLs ? ["нижний регистр"] : [])
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

extension CrawlSession {
    /// Настройки открытого обхода для листа – как они сработали: вместе со сбоем robots.txt и способом, которым на деле считался текст.
    public var settingLines: [SettingLine] {
        var lines = config.settingLines(reader?.context.robotsFailures ?? [:], start: reader?.context.startOrigin)
        if overview?.countsWholeText == true, let i = lines.firstIndex(where: { $0.name == SettingLine.content }) { lines[i].value = "ничего, слова – по всей странице" }
        return lines
    }
}
