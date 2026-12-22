import Foundation

/// Что проверка нашла на странице, по штукам: ссылки, картинки, ресурсы, заголовки. Из него – и текст колонки, и поиск повторов из шаблона.
struct IssueItems {
    struct Item {
        /// Как в колонке подробностей: адрес, «анкор» → адрес, заголовок.
        var name: String
        var count = 1
        /// Зоны ссылок, биты по `LinkZone`. У картинок и заголовков зоны в обходе нет – 0.
        var zones: UInt8 = 0
    }

    /// Находок на странице вместе с повторами.
    var total: Int
    /// Разные, в порядке на странице. Картинок и ресурсов обход хранит до двадцати, поэтому здесь может быть не всё.
    var items: [Item]
    /// Ссылки: повторы – «×2», а «ещё N» – про разные цели. nil – остальные: там «ещё N» – про сами находки.
    var distinct: Int?

    /// Сколько перечислять в колонке.
    static let maxShown = 10

    /// «3: e.ru/a | e.ru/b ×2 | ещё 4».
    var text: String {
        let shown = items.prefix(Self.maxShown)
        let more = distinct.map { $0 - shown.count } ?? total - shown.reduce(0) { $0 + $1.count }
        return "\(total): " + (shown.map { $0.name + (distinct != nil && $0.count > 1 ? " ×\($0.count)" : "") } + (more > 0 ? ["ещё \(more)"] : [])).joined(separator: " | ")
    }

    /// Без повторов из шаблона; nil – своего на странице ничего нет.
    func own(without template: Set<String>) -> IssueItems? {
        let own = items.filter { !template.contains($0.name) }
        // Перечислено может быть не всё (картинки): остаток из шаблона он или свой, неизвестно, поэтому страница остаётся в списке.
        let left = total - items.reduce(0) { $0 + (template.contains($1.name) ? $1.count : 0) }
        return left > 0 ? IssueItems(total: left, items: own, distinct: distinct.map { $0 - (items.count - own.count) }) : nil
    }

    /// Проверки, у которых находки перечисляются.
    static func has(_ issue: IssueID) -> Bool {
        switch issue {
        case .brokenInternalLinks, .linksToRedirects, .internalNofollow, .brokenAnchors, .mixedContent, .imagesWithoutAlt, .imagesEmptyAlt, .imagesLongAlt,
             .headingSkippedLevel, .headingEmpty, .headingBeforeH1: true
        default: LinkChecks.ids.contains(issue)
        }
    }
}

/// Одно и то же на многих страницах проверки – скорее всего, шаблон: меню, подвал, общий блок (P-747-28). Исправлять это надо один раз.
struct IssueTemplate {
    struct Item {
        var name: String
        /// Сколько страниц проверки и самая заметная из них.
        var pages = 0, example: Int32 = -1
        var zones: UInt8 = 0

        var zoneTitles: [String] { LinkZone.allCases.filter { zones & (1 << $0.rawValue) != 0 && $0 != .other }.map(\.title) }
    }
    /// От самых частых.
    var items: [Item]
    /// Страницы, где есть и своё, в прежнем порядке.
    var own: [Int32]

    // Рабочие ориентиры. Ссылка в меню, шапке или подвале – шаблон почти по определению, ей хватает малой доли: меню бывает своё у раздела. Для остального
    // нужна доля больше: страниц одного вида (карточек, статей) на сайте обычно не меньше.
    static let minPages = 10, menuShare = 0.05, share = 0.2
    /// Шаблон ищется по стольким страницам, взятым через равные промежутки: разных картинок на большом сайте миллионы, все в памяти не удержать.
    static let sample = 1000
    private static let menu: UInt8 = [LinkZone.nav, .header, .footer].reduce(0) { $0 | 1 << $1.rawValue }

    static func isTemplate(pages n: Int, inMenu: Int, of all: Int) -> Bool {
        n >= minPages && Double(n) >= (inMenu * 2 >= n ? menuShare : share) * Double(all)
    }

    fileprivate final class Tally {
        var items: [String: (pages: Int, inMenu: Int, zones: UInt8, first: Int)] = [:]
        var own: [(Int, [Int32])] = []

        func add(_ found: [IssueItems.Item], _ index: Int) {
            for (name, same) in Dictionary(grouping: found, by: \.name) {
                let zones = same.reduce(0) { $0 | $1.zones }
                var t = items[name] ?? (0, 0, 0, index)
                t = (t.pages + 1, t.inMenu + (zones & IssueTemplate.menu != 0 ? 1 : 0), t.zones | zones, min(t.first, index))
                items[name] = t
            }
        }
    }
}

extension CrawlReader {
    /// `ids` – страницы проверки по убыванию входящих. nil – повторов из шаблона нет.
    func template(of issue: IssueID, _ ids: [Int32]) throws -> IssueTemplate? {
        guard IssueItems.has(issue), ids.count >= IssueTemplate.minPages else { return nil }
        /// Находки страниц `places` списка `ids`. Потоков не больше четырёх: у каждого свой кэш файла и адресов.
        func scan(_ places: [Int], _ body: @Sendable (IssueTemplate.Tally, Int, IssueItems) -> Void) throws -> [IssueTemplate.Tally] {
            let size = 100
            return try parallel((places.count + size - 1) / size, threads: min(4, ProcessInfo.processInfo.activeProcessorCount), { c in
                // Одним снимком на поток: вне транзакции SQLite после каждого запроса отдаёт свой кэш системе, а запросов здесь тысячи.
                try c.results.db.exec("BEGIN")
                return (IssueTemplate.Tally(), c.issueDetails())
            }) { w, c, chunk in
                w.0.own.append((chunk, []))
                for place in places[chunk * size..<min(places.count, (chunk + 1) * size)] {
                    if let found = try c.items(issue, ids[place], w.1, limit: .max) { body(w.0, place, found) }
                }
            }.map(\.0)
        }

        let step = max(1, ids.count / IssueTemplate.sample), sample = Array(stride(from: 0, to: ids.count, by: step))
        var seen: [String: (pages: Int, inMenu: Int)] = [:]
        for w in try scan(sample, { $0.add($2.items, $1) }) {
            for (name, t) in w.items { seen[name] = ((seen[name]?.pages ?? 0) + t.pages, (seen[name]?.inMenu ?? 0) + t.inMenu) }
        }
        let names = Set(seen.filter { IssueTemplate.isTemplate(pages: $0.value.pages, inMenu: $0.value.inMenu, of: sample.count) }.keys)
        guard !names.isEmpty else { return nil }

        // Сколько страниц на самом деле и где есть своё.
        var items: [String: IssueTemplate.Item] = [:], first: [String: Int] = [:], own: [(Int, [Int32])] = []
        for w in try scan(Array(ids.indices), { w, place, found in
            w.add(found.items.filter { names.contains($0.name) }, place)
            if found.own(without: names) != nil { w.own[w.own.count - 1].1.append(ids[place]) }
        }) {
            own += w.own
            for (name, t) in w.items {
                var item = items[name] ?? .init(name: name)
                (item.pages, item.zones) = (item.pages + t.pages, item.zones | t.zones)
                items[name] = item
                first[name] = min(first[name] ?? .max, t.first)
            }
        }
        for (name, place) in first { items[name]!.example = ids[place] }
        return IssueTemplate(items: items.values.sorted { ($1.pages, $0.name) < ($0.pages, $1.name) }, own: own.sorted { $0.0 < $1.0 }.flatMap(\.1))
    }
}
