import SEOparsCore
import SwiftUI

// Колонки таблиц окна для `LazyTable` (P-432): те же названия, порядок, ширины и вид ячеек, что были в таблицах SwiftUI.

extension CellText {
    /// Адрес (P-31): свой сайт – путём, чужой – целиком, длинный обрезается посередине. Полный – в подсказке.
    static func url(_ url: String, origin: String) -> CellText { CellText(URLNormalizer.pathDisplay(url, origin: origin), help: url, middle: true) }

    /// Код ответа страницы. У закрытой в robots.txt кода нет: страница не загружалась (P-730-7), здесь знак и подсказка.
    static func status(_ r: PageRow) -> CellText {
        r.state == .blockedByRobots
            ? CellText("–", color: .muted, help: "Закрыто в robots.txt: не загружалась", symbol: "lock.fill", spoken: "Закрыто в robots.txt")
            : CellText(r.statusText, color: .of(r.status, failed: r.state == .failed), help: r.statusText, digits: true)
    }

    /// Короткий статус, полный – в подсказке (P-730-7), у закрытой в robots.txt – с правилом: его колонка по умолчанию скрыта.
    static func indexability(_ r: PageRow) -> CellText {
        CellText(r.indexabilityShort, color: r.indexable ? .plain : .warning, help: r.indexability + (r.robotsRule.isEmpty ? "" : ": \(r.robotsRule)"))
    }

    /// Длина title или description: отклонение видно стрелкой, а не только цветом.
    static func length(_ n: Int, _ min: Int, _ max: Int, present: Bool, isContent: Bool) -> CellText {
        let verdict = LengthVerdict.of(length: n, present: present, min: min, max: max, isContent: isContent)
        let color: StatusColor = switch verdict {
        case .notApplicable: .muted
        case .missing: .error
        case .tooShort, .tooLong: .warning
        case .normal: .plain
        }
        return CellText(verdict.cellText(n), color: color, digits: true, spoken: verdict.spokenText(n))
    }

    static func digits(_ text: String) -> CellText { CellText(text, digits: true) }
    static func help(_ text: String) -> CellText { CellText(text, help: text) }
    /// Код конечной страницы редиректа или цепочки; 0 – не загружалась.
    static func final(_ status: Int) -> CellText { CellText(status == 0 ? "–" : String(status), color: status == 200 ? .ok : .error, digits: true) }
}

extension LazyColumn where Key == PageColumn {
    /// Колонка таблицы «Страницы», где сортируют и по своим полям.
    var forPages: LazyColumn<Row, PageSortKey> { .init(id, title, key.map(PageSortKey.column), min: min, ideal: ideal, hidden: hidden, cell: cell) }
}

extension CustomField {
    /// Колонки своих полей (P-1066). id – по номеру поля: название может совпасть с id обычной колонки.
    static func columns(_ fields: [CustomField]) -> [LazyColumn<PageRow, PageSortKey>] {
        columnTitles(fields, taken: CSVColumns.pages.map(\.title)).enumerated().map { i, title in
            let key = PageSortKey.field(i)
            return .init(key.rawValue, title, key, min: 60, ideal: 120) { row in row.customFields.flatMap { $0.indices.contains(i) ? .field($0[i]) : nil } ?? CellText("") }
        }
    }
}

extension CellText {
    /// Значение своего поля. Совпадений несколько – показано первое и сколько их.
    static func field(_ v: FieldValue) -> CellText {
        if v.isStopped { return CellText(v.shown, color: .warning, help: "Регулярка поля перебирает на этой странице слишком много вариантов") }
        guard v.matches > 1 else { return CellText(v.shown, help: v.shown, digits: true) }
        return CellText("\(v.shown)  ×\(v.matches)", help: "\(v.shown)\nСовпадений: \(v.matches), показано первое", digits: true, spoken: "\(v.shown), совпадений \(v.matches)")
    }
}

extension PageTableKind {
    typealias Column = LazyColumn<PageRow, PageColumn>

    func columns(origin: String, thresholds t: Thresholds, weightScale: WeightScale, graphPages: Int) -> [Column] {
        func number(_ id: String, _ title: String, _ key: PageColumn, min: CGFloat = 50, ideal: CGFloat = 70, _ value: @escaping (PageRow) -> Int) -> Column {
            Column(id, title, key, min: min, ideal: ideal) { .number(value($0)) }
        }
        func url(min: CGFloat, ideal: CGFloat) -> Column { Column("url", "URL", .url, min: min, ideal: ideal) { .url($0.url, origin: origin) } }
        let status = Column("status", "Код", .status, min: 44, ideal: 56) { .status($0) }
        let indexability = Column("indexability", "Индексируемость", .indexability, min: 90, ideal: 170) { .indexability($0) }

        switch self {
        case .pages:
            // Колонки под задачу вкладки (P-730-6): сначала URL, код, индексируемость, проблем, входящие, глубина;
            // «Тип», «Правило robots.txt» и «Микроразметка» почти всегда одинаковы или пусты – скрыты, включаются в меню заголовка.
            return [
                url(min: 220, ideal: 380), status, indexability,
                number("issues", "Проблем", .issuesCount, min: 44, ideal: 60) { $0.issuesCount },
                number("inlinks", "Входящие", .inlinks, ideal: 64) { $0.inlinks },
                Column("depth", "Глубина", .depth, min: 44, ideal: 56) { .digits($0.depthText) },
                number("uinlinks", "Уник. вход.", .uniqueInlinks) { $0.uniqueInlinks },
                Column("weight", "Вес", .weight, min: 50, ideal: 80) { .digits($0.weight < 0 ? "–" : weightScale.text($0.weight, pages: graphPages)) },
                Column("weightRank", "Место среди всех страниц", .weightRank, min: 50, ideal: 80) { .digits($0.weightRankText) },
                number("time", "Ответ, мс", .responseMs) { $0.responseMs },
                Column("size", "КБ", .sizeKB, min: 40, ideal: 56) { .digits(String(format: "%.1f", $0.sizeKB).decimalComma) },
                number("outint", "Исх. внутр.", .outInternal) { $0.outInternal },
                number("outext", "Исх. внеш.", .outExternal) { $0.outExternal },
                number("words", "Слов", .words, min: 40, ideal: 56) { $0.words },
                Column("sitemap", "Sitemap", .inSitemap, min: 40, ideal: 56) { CellText($0.inSitemap) },
                Column("type", "Тип", .contentType, min: 60, ideal: 90, hidden: true) { CellText($0.contentType) },
                Column("robotsRule", "Правило robots.txt", .robotsRule, min: 80, ideal: 180, hidden: true) { .help($0.robotsRule) },
                // Скрыта (P-1065): видимые колонки уже шире окна, а типы показывают фильтр и инспектор.
                Column("schema", "Микроразметка", .schemaTypes, min: 100, ideal: 240, hidden: true) { .help($0.schemaTypes) },
            ]
        case .meta:
            return [
                url(min: 200, ideal: 300), status,
                Column("title", "Title", .title, min: 160, ideal: 300) { .help($0.title) },
                Column("titleLen", "Длина", .titleLength, min: 48, ideal: 58) {
                    .length($0.titleLength, t.titleMin, t.titleMax, present: !$0.title.isEmpty, isContent: $0.hasHTML)
                },
                Column("desc", "Description", .description, min: 160, ideal: 320) { .help($0.description) },
                Column("descLen", "Длина", .descriptionLength, min: 48, ideal: 58) {
                    .length($0.descriptionLength, t.descriptionMin, t.descriptionMax, present: !$0.description.isEmpty, isContent: $0.hasHTML)
                },
                Column("canonicalState", "Canonical", .canonicalState, min: 60, ideal: 80) { CellText($0.canonicalState) },
                Column("canonical", "Canonical URL", .canonical, min: 120, ideal: 220) { .url($0.canonical, origin: origin) },
                Column("robots", "Meta robots", .metaRobots, min: 80, ideal: 120) { CellText($0.metaRobots) },
                indexability,
            ]
        case .headings:
            func count(_ level: Int, _ key: PageColumn, _ value: @escaping (PageRow) -> Int) -> Column {
                number("h\(level)", "H\(level)", key, min: 30, ideal: 40, value)
            }
            return [
                url(min: 200, ideal: 320),
                Column("h1", "H1", .h1, min: 160, ideal: 300) { CellText($0.h1.isEmpty && $0.h1Count > 0 ? "(пусто)" : $0.h1, help: $0.h1) },
                Column("h1count", "Число H1", .h1Count, min: 50, ideal: 64) { .number($0.h1Count, color: $0.h1Count == 1 || !$0.hasHTML ? .plain : .error) },
                count(2, .h2Count) { $0.h2Count }, count(3, .h3Count) { $0.h3Count }, count(4, .h4Count) { $0.h4Count },
                count(5, .h5Count) { $0.h5Count }, count(6, .h6Count) { $0.h6Count },
                Column("hissues", "Проблемы", .headingIssues, min: 100, ideal: 160) { CellText($0.headingIssues, color: .warning) },
                Column("title", "Title", .title, min: 120, ideal: 220) { .help($0.title) },
            ]
        }
    }
}

/// Строка таблицы проверки: страница и значение, на которое смотрит проверка (`CrawlReader.values`).
struct IssueRow: Identifiable, Sendable {
    let page: PageRow, value: String
    var id: Int32 { page.id }

    static func columns(_ issue: IssueID, origin: String) -> [LazyColumn<IssueRow, PageColumn>] {
        [
            // Значение – сразу после URL и шире адреса (P-730-6): смысл проверки в нём.
            .init("url", "URL", .url, min: 160, ideal: 260) { .url($0.page.url, origin: origin) },
            .init("value", issue.valueTitle, nil, min: 160, ideal: 400) { .help($0.value) },
            .init("status", "Код", .status, min: 40, ideal: 50) { .status($0.page) },
            .init("uinlinks", "Уник. вход.", .uniqueInlinks, min: 50, ideal: 70) { .number($0.page.uniqueInlinks) },
            .init("depth", "Глубина", .depth, min: 40, ideal: 56) { .digits($0.page.depthText) },
        ]
    }
}

extension LinkRow {
    typealias Column = LazyColumn<LinkRow, LinkColumn>

    private static var anchorColumn: Column { .init("anchor", "Анкор", .anchor, min: 100, ideal: 200) { .help($0.anchor) } }
    private static var kindColumn: Column { .init("kind", "Тип", .kind, min: 60, ideal: 90) { CellText($0.kind) } }
    private static var zoneColumn: Column { .init("zone", "Зона", .zone, min: 60, ideal: 90) { CellText($0.zone) } }
    private static var placeColumn: Column { .init("place", "Где", .place, min: 60, ideal: 80) { CellText($0.place) } }
    private static var statusColumn: Column {
        .init("status", "Код цели", .targetStatus, min: 50, ideal: 64) { CellText($0.targetStatusText, color: .of($0.targetStatus, failed: $0.isBroken), digits: true) }
    }

    /// Вкладка «Ссылки».
    static func columns(origin: String) -> [Column] {
        [
            .init("source", "Источник", .source, min: 160, ideal: 280) { .url($0.source, origin: origin) },
            .init("target", "Цель", .target, min: 160, ideal: 280) { .url($0.target, origin: origin) },
            anchorColumn, statusColumn, kindColumn,
            .init("rel", "rel", .rel, min: 50, ideal: 80) { CellText($0.rel) },
            zoneColumn, placeColumn,
        ]
    }

    /// Вкладки инспектора «Входящие» и «Исходящие».
    static func inspectorColumns(incoming: Bool, origin: String) -> [Column] {
        [
            .init("url", incoming ? "Откуда" : "Куда", incoming ? .source : .target, min: 200, ideal: 360) { .url(incoming ? $0.source : $0.target, origin: origin) },
            anchorColumn, kindColumn,
            .init("rel", "rel", .rel, min: 40, ideal: 70) { CellText($0.rel) },
            zoneColumn, statusColumn, placeColumn,
        ]
    }
}

extension RedirectRow {
    static func columns(origin: String) -> [LazyColumn<RedirectRow, RedirectColumn>] {
        [
            .init("url", "URL", .url, min: 180, ideal: 300) { .url($0.url, origin: origin) },
            .init("status", "Код", .status, min: 40, ideal: 50) { .number($0.status, color: .warning) },
            .init("target", "Куда", .target, min: 160, ideal: 260) { .url($0.target, origin: origin) },
            .init("final", "Конечный URL", .finalURL, min: 160, ideal: 260) { .url($0.finalURL, origin: origin) },
            .init("finalStatus", "Код конечного", .finalStatus, min: 50, ideal: 70) { .final($0.finalStatus) },
            .init("hops", "Шагов", .hops, min: 40, ideal: 50) { .number($0.hops, color: $0.hops > 1 ? .warning : .plain) },
            .init("loop", "Петля", .loop, min: 40, ideal: 50) { CellText($0.loop, color: .error) },
            .init("inlinks", "Входящие", .inlinks, min: 50, ideal: 64) { .number($0.inlinks) },
        ]
    }
}

extension ChainRow {
    static func columns(origin: String) -> [LazyColumn<ChainRow, ChainColumn>] {
        [
            .init("url", "URL", .url, min: 160, ideal: 240) { .url($0.url, origin: origin) },
            .init("path", "Цепочка", .path, min: 260, ideal: 560) { .help($0.path) },
            .init("redirects", "Редиректов", .redirects, min: 50, ideal: 74) { .number($0.redirects, color: $0.redirects > 1 ? .warning : .plain) },
            .init("canonicals", "Canonical", .canonicals, min: 50, ideal: 64) { .number($0.canonicals, color: $0.canonicals > 1 ? .warning : .plain) },
            .init("finalStatus", "Код конечного", .finalStatus, min: 50, ideal: 70) { .final($0.finalStatus) },
            .init("loop", "Петля", .loop, min: 40, ideal: 50) { CellText($0.loop, color: .error) },
            .init("inlinks", "Входящие", .inlinks, min: 50, ideal: 64) { .number($0.inlinks) },
        ]
    }
}
