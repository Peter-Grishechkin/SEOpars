import Foundation

// sitemap.xml из индексируемых страниц обхода (P-1068). Правила – docs/SPEC-2026-11-09.md, «Создание sitemap.xml»: sitemaps.org/protocol.html, справки Google
// и Яндекса, проверены 2026-12-22.

/// Что попадёт в sitemap. Считается до записи: предупреждения нужны раньше файла.
public struct SitemapPlan: Sendable {
    /// Схема, хост и порт, как в запросе: у всех адресов одного sitemap они одни.
    public var origin = ""
    /// Адресов в файле.
    public var pages = 0
    /// Почему список может быть неполным.
    public var warnings: [String] = []
    /// Что не вошло и откуда взяты даты.
    public var notes: [String] = []
    /// lastmod пишется, если даты сервера похожи на настоящие.
    var writesDates = false

    /// Куда положить готовые файлы.
    public var placement: String {
        let site = URLNormalizer.display(origin)
        return "Положите файлы в корень сайта: главный должен открываться по адресу \(site)/sitemap.xml. Строка в robots.txt – «Sitemap: \(origin)/sitemap.xml»; "
            + "этот же адрес добавьте в Яндекс Вебмастер и Google Search Console."
    }
}

/// Дата из заголовка HTTP: «Sun, 20 Dec 2026 10:00:00 GMT». Другие виды в HTTP устарели, с ними дата не берётся.
struct HTTPDate {
    /// Секунды от 1970 года.
    let seconds: Int
    private let parts: tm

    init?(_ text: String) {
        let words = text.split(separator: " ").map(String.init), months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard words.count == 6, words[5] == "GMT", let day = Int32(words[1]), let month = months.firstIndex(of: words[2]), let year = Int32(words[3]) else { return nil }
        let time = words[4].split(separator: ":").compactMap { Int32($0) }
        guard time.count == 3, (1...31).contains(day), (1970...9999).contains(year), (0...23).contains(time[0]), (0...59).contains(time[1]), (0...60).contains(time[2]) else { return nil }
        var t = tm()
        (t.tm_mday, t.tm_mon, t.tm_year, t.tm_hour, t.tm_min, t.tm_sec) = (day, Int32(month), year - 1900, time[0], time[1], time[2])
        seconds = timegm(&t)  // «31 Feb» станет мартом
        parts = t
    }

    /// Формат W3C Datetime, как требует sitemaps.org.
    var w3c: String {
        String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", parts.tm_year + 1900, parts.tm_mon + 1, parts.tm_mday, parts.tm_hour, parts.tm_min, parts.tm_sec)
    }
}

extension CrawlExport {
    struct SitemapLimits {
        var urls = 50_000
        /// 50 МБ без сжатия.
        var bytes = 52_428_800
    }
    /// Адрес должен быть короче.
    private static let maxAddress = 2048

    public func sitemapPlan() throws -> SitemapPlan {
        var plan = SitemapPlan()
        try snapshot { plan = try Self.plan($0) }
        return plan
    }

    /// Пишет `sitemap.xml` в папку `directory`, а если адресов больше, чем помещается в один файл, – `sitemap-1.xml`, `sitemap-2.xml` … и их индекс `sitemap.xml`.
    /// Готовый sitemap не перезаписывает: в папке он может быть от самого сайта. При ошибке своих файлов не оставляет.
    @discardableResult
    public func writeSitemap(to directory: URL) throws -> (plan: SitemapPlan, files: [String]) { try writeSitemap(to: directory, SitemapLimits()) }

    func writeSitemap(to directory: URL, _ limits: SitemapLimits) throws -> (plan: SitemapPlan, files: [String]) {
        let manager = FileManager.default
        let main = directory.appendingPathComponent("sitemap.xml")
        func part(_ n: Int) -> URL { directory.appendingPathComponent("sitemap-\(n).xml") }
        // Любая часть, а не только первая: оставшиеся от прошлой выгрузки легли бы рядом с новым индексом.
        let old = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
        if let taken = old.first(where: { $0.range(of: #"^sitemap(-\d+)?\.xml$"#, options: [.regularExpression, .caseInsensitive]) != nil }) {
            throw StoreError(description: "Файл уже есть: \(directory.appendingPathComponent(taken).path). Для sitemap выберите новую папку")
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var plan = SitemapPlan(), parts: [URL] = []
        do {
            try snapshot { c in
                plan = try Self.plan(c)
                guard plan.pages > 0 else { throw StoreError(description: "Индексируемых страниц нет, sitemap не создан") }
                var file: SitemapFile?
                try Self.sitemapPages(c) { url, date, crawled in
                    guard Self.fits(url, plan.origin) else { return }
                    var entry = "<url><loc>\(Self.xml(url))</loc>"
                    if plan.writesDates, let date, Self.isPlausible(date, crawled) { entry += "<lastmod>\(date.w3c)</lastmod>" }
                    entry += "</url>\n"
                    if let open = file, open.count == limits.urls || open.size + entry.utf8.count > limits.bytes {
                        try open.close()
                        file = nil
                    }
                    if file == nil {
                        parts.append(part(parts.count + 1))
                        file = try SitemapFile(parts.last!, root: "urlset")
                    }
                    try file?.add(entry)
                }
                try file?.close()
            }
            if parts.count == 1 {
                try manager.moveItem(at: parts[0], to: main)
                return (plan, [main.lastPathComponent])
            }
            parts.append(main)
            let index = try SitemapFile(main, root: "sitemapindex")
            for file in parts.dropLast() { try index.add("<sitemap><loc>\(Self.xml("\(plan.origin)/\(file.lastPathComponent)"))</loc></sitemap>\n") }
            try index.close()
        } catch {
            for file in parts { try? manager.removeItem(at: file) }
            throw error
        }
        return (plan, [main.lastPathComponent] + parts.dropLast().map(\.lastPathComponent))
    }

    /// Индексируемые HTML-страницы с кодом 200 по порядку обхода: адрес, как в запросе, Last-Modified и время загрузки. Документы (PDF и другие) – нет: их поисковики
    /// находят по ссылкам, а в списке страниц сайта они лишние.
    private static func sitemapPages(_ c: CrawlConnection, _ body: (String, HTTPDate?, Int) throws -> Void) throws {
        try c.query("""
            SELECT url, json_extract(headers, '$."last-modified"'), crawled_at FROM metrics JOIN pages USING(id) JOIN urls USING(id)
            WHERE indexability = ? AND status = 200 AND word_count IS NOT NULL ORDER BY id
            """, [Indexability.indexable.code]) { r in
            var n = 0
            while try r.st.step() {
                n += 1
                if n % 1000 == 0 { try Task.checkCancellation() }
                try body(r.st.string(0) ?? "", r.st.string(1).flatMap(HTTPDate.init), Int(r.st.double(2) + Date.timeIntervalBetween1970AndReferenceDate))
            }
        }
    }

    private static func fits(_ url: String, _ origin: String) -> Bool { CrawlScope.origin(of: url) == origin && url.utf8.count < maxAddress }

    /// Дата правки страницы, а не ответа: сервер, который собирает страницу на лету, ставит текущее время. 1995 – раньше сайтов не было.
    private static func isPlausible(_ date: HTTPDate, _ crawled: Int) -> Bool { date.seconds > 788_918_400 && date.seconds < crawled - 60 }

    private static func plan(_ c: CrawlConnection) throws -> SitemapPlan {
        var origins: [String: Int] = [:], tooLong: [String: Int] = [:]
        // Даты: сколько их, сколько – за сутки до обхода, сколько попало в каждый час.
        var dated = 0, fresh = 0, hours: [Int: Int] = [:], plausible = 0
        try sitemapPages(c) { url, date, crawled in
            let origin = CrawlScope.origin(of: url) ?? ""
            if url.utf8.count < maxAddress { origins[origin, default: 0] += 1 } else { tooLong[origin, default: 0] += 1 }
            guard let date else { return }
            dated += 1
            hours[date.seconds / 3600, default: 0] += 1
            if date.seconds > crawled - 86_400 { fresh += 1 }
            if isPlausible(date, crawled) { plausible += 1 }
        }
        var plan = SitemapPlan()
        // Адрес, на который привёл стартовый: http://сайт.рф часто уходит на https://www.сайт.рф. В списке URL страниц этого сайта может и не быть.
        let final = try c.first("SELECT final_url FROM redirects WHERE id = ?", [c.context.startId]) { $0.string("final_url") } ?? c.context.startURL
        let start = CrawlScope.origin(of: final) ?? ""
        plan.origin = origins[start] != nil ? start : origins.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? start
        plan.pages = origins[plan.origin] ?? 0

        let others = origins.filter { $0.key != plan.origin }.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
        if !others.isEmpty {
            plan.notes.append("Не вошли страницы других адресов: " + others.prefix(5).map { "\(URLNormalizer.display($0.key)) – \($0.value)" }.joined(separator: ", ")
                + (others.count > 5 ? ", ещё \(others.count - 5)" : "") + ". В sitemap – адреса только своего хоста и протокола; поддомену нужен свой файл, из отдельного обхода.")
        }
        if let n = tooLong[plan.origin] { plan.notes.append("Не вошли адреса длиннее \(maxAddress - 1) символов: \(n). Предел – sitemaps.org.") }
        plan.writesDates = plausible > 0 && fresh * 2 <= dated && (dated == 1 || (hours.values.max() ?? 0) * 2 <= dated)
        if plan.writesDates {
            plan.notes.append("lastmod – из заголовка Last-Modified: он есть у \(plausible) страниц, у остальных даты нет.")
        } else if dated == 0 {
            plan.notes.append("lastmod нет: сервер не отдаёт заголовок Last-Modified.")
        } else {
            plan.notes.append("lastmod нет: Last-Modified у большинства страниц – "
                + (fresh * 2 > dated ? "время обхода или последние сутки" : "один и тот же час") + ", на дату правки это не похоже. Google неверным датам перестаёт доверять.")
        }
        plan.warnings = try warnings(c, plan.origin)
        return plan
    }

    private static func warnings(_ c: CrawlConnection, _ origin: String) throws -> [String] {
        let config = c.context.config, store = try CrawlStore.open(at: c.results.file, readOnly: true)
        var out: [String] = []
        if let queued = try store.unfinishedQueue() {
            out.append(queued == 0 ? "Обход не начат: страниц нет." : "Обход не закончен, в очереди \(queued): в файле будут не все страницы сайта.")
        }
        let limits = (config.mode == .list ? ["обходился список URL"] : []) + (config.maxDepth > 0 ? ["предел глубины \(config.maxDepth)"] : [])
            + (config.mode == .spider && config.scope == .subfolder ? ["только подпапка"] : [])
            + (config.includePatterns.isEmpty ? [] : ["только адреса по правилам"]) + (config.excludePatterns.isEmpty ? [] : ["часть адресов исключена правилами"])
        if !limits.isEmpty { out.append("Обход был ограничен (\(limits.joined(separator: ", "))): страниц за этими пределами в файле не будет.") }
        let unanswered = try c.count("SELECT COUNT(*) FROM metrics JOIN pages USING(id) WHERE state = ? OR status = 429 OR status >= 500", [PageState.failed.rawValue])
        if unanswered > 0 { out.append("Не загрузились (нет ответа, 429 или 5xx): \(unanswered). Если это временно, повторите обход: сейчас этих страниц в файле нет.") }
        // В режиме «Игнорировать, но предупреждать» закрытые страницы помечены и в файл не попадают.
        if config.robotsMode == .ignore { out.append("Обход шёл без учёта robots.txt: в файл могли попасть закрытые в нём адреса.") }
        // В файле – адреса одного хоста, сбой другого его не касается.
        else if let note = c.context.robotsNote(of: origin) { out.append("\(note): в файл могли попасть закрытые в нём адреса.") }
        return out
    }

    /// Адрес внутри XML: пять знаков, которые требует экранировать sitemaps.org.
    private static func xml(_ url: String) -> String {
        guard url.utf8.contains(where: { "&'\"<>".utf8.contains($0) }) else { return url }
        return [("&", "&amp;"), ("'", "&apos;"), ("\"", "&quot;"), ("<", "&lt;"), (">", "&gt;")].reduce(url) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}

/// Один файл sitemap, пишется порциями.
private final class SitemapFile {
    private let handle: FileHandle
    private let end: String
    private var buffer = Data()
    private(set) var count = 0
    /// Размер готового файла, вместе с закрывающим тегом.
    private(set) var size: Int

    init(_ url: URL, root: String) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        handle = try FileHandle(forWritingTo: url)
        end = "</\(root)>\n"
        buffer = Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<\(root) xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n".utf8)
        size = buffer.count + end.utf8.count
    }

    func add(_ entry: String) throws {
        buffer.append(contentsOf: entry.utf8)
        size += entry.utf8.count
        count += 1
        if buffer.count >= 1 << 20 { try flush() }
    }

    private func flush() throws {
        try handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func close() throws {
        buffer.append(contentsOf: end.utf8)
        try flush()
        try handle.close()
    }
}
