import Foundation
import SwiftSoup

// Свои поля со страниц (P-1066): цена, артикул, наличие. Правила – docs/SPEC-2026-11-09.md, «Свои поля со страниц».

/// Что собрать с каждой страницы: название, где искать и что взять.
public struct CustomField: Codable, Sendable, Hashable, Identifiable {
    public enum Source: String, Codable, Sendable, CaseIterable {
        case css, regex
        public var title: String { self == .css ? "CSS-селектор" : "Регулярка" }
    }
    public enum Take: String, Codable, Sendable, CaseIterable {
        case text, attribute, count
        public var title: String {
            switch self {
            case .text: "Текст"
            case .attribute: "HTML-атрибут"
            case .count: "Число совпадений"
            }
        }
    }

    public var id = UUID()
    public var name: String
    public var source: Source
    /// Селектор – по всей странице, а не по области контента; регулярка – по исходному HTML, вместе со скриптами и JSON-LD.
    public var pattern: String
    /// У регулярки «текст» – первая группа, а без групп – всё совпадение.
    public var take: Take
    public var attribute: String

    public init(name: String = "", source: Source = .css, pattern: String = "", take: Take = .text, attribute: String = "") {
        (self.name, self.source, self.pattern, self.take, self.attribute) = (name, source, pattern, take, attribute)
    }

    /// Больше полей – уже не таблица страниц, а выгрузка каталога.
    public static let maxCount = 20

    /// Название без пробелов по краям и переводов строк – заголовок колонки.
    public var title: String { HTMLAnalyzer.clean(name) }
    private var query: String { pattern.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var attributeName: String { attribute.trimmingCharacters(in: .whitespaces) }

    /// Почему поле не собрать; nil – всё в порядке. Проверяется до начала обхода.
    public var problem: String? {
        if title.isEmpty { return "У поля нет названия" }
        if query.isEmpty { return "Поле «\(title)»: не указано, что искать" }
        switch source {
        case .css:
            // Регулярку внутри селектора выполняет сам SwiftSoup, без предела на перебор. Для него регулярка – и значение в [атрибут~=…]: слово можно, выражение нет.
            if query.lowercased().contains(":matches") || query.range(of: #"~=\s*["']?[^\]"']*[^\]"'\p{L}\p{N}_\s-]"#, options: .regularExpression) != nil {
                return "Поле «\(title)»: в селекторе нельзя регулярку (:matches, [атрибут~=…]), для неё есть поле с регулярным выражением"
            }
            if let error = HTMLAnalyzer.selectorError(query) { return "Поле «\(title)»: \(error.prefix(1).lowercased() + error.dropFirst())" }
            if take == .attribute, attributeName.isEmpty || attributeName.contains(where: { $0.isWhitespace || "\"'<>/=@".contains($0) }) {
                return "Поле «\(title)»: нужно имя HTML-атрибута, например content"
            }
        case .regex:
            if BoundedRegex(query) == nil { return "Поле «\(title)»: ошибка в регулярном выражении: \(query)" }
            if take == .attribute { return "Поле «\(title)»: HTML-атрибут берётся только по селектору, в регулярке для этого есть группа" }
        }
        return nil
    }

    /// Первая ошибка в наборе полей.
    public static func problem(in fields: [CustomField]) -> String? {
        if fields.count > maxCount { return "Своих полей \(fields.count), а можно не больше \(maxCount)" }
        var names: Set<String> = []
        for f in fields {
            if let problem = f.problem { return problem }
            if !names.insert(f.title.lowercased()).inserted { return "Поле «\(f.title)» задано дважды" }
        }
        return nil
    }

    // MARK: Запись одной строкой: ключ `--field` и настройки обхода

    /// «Цена=>.price», «Артикул=>[itemprop=sku]=>@content», «Отзывов=>.review=>count», «Цена=>/"price":"([\d.]+)"/». nil – нет названия или «=>».
    public init?(argument: String) {
        guard let arrow = argument.range(of: "=>") else { return nil }
        var rest = argument[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
        self.init(name: argument[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces))
        if let last = rest.range(of: "=>", options: .backwards) {
            let what = rest[last.upperBound...].trimmingCharacters(in: .whitespaces)
            if what == "count" { take = .count } else if what.hasPrefix("@") { (take, attribute) = (.attribute, String(what.dropFirst())) }
            // Другой хвост – часть регулярки: «=>» в ней возможно.
            if take != .text { rest = rest[..<last.lowerBound].trimmingCharacters(in: .whitespaces) }
        }
        if rest.count > 1, rest.hasPrefix("/"), rest.hasSuffix("/") { (source, pattern) = (.regex, String(rest.dropFirst().dropLast())) } else { pattern = rest }
    }

    public var summary: String {
        "\(title)=>" + (source == .css ? query : "/\(query)/") + (take == .count ? "=>count" : take == .attribute ? "=>@\(attributeName)" : "")
    }

    /// Собирают ли два набора одно и то же: по `id` одинаковые поля были бы разными.
    static func isSame(_ a: [CustomField], _ b: [CustomField]) -> Bool { a.map(\.summary) == b.map(\.summary) }

    /// Заголовки колонок: название, занятое колонкой таблицы, – с пометкой, «Код (поле)».
    public static func columnTitles(_ fields: [CustomField], taken: [String]) -> [String] {
        var used = Set(taken.map { $0.lowercased() })
        return fields.map { f in
            var title = f.title
            while !used.insert(title.lowercased()).inserted { title += " (поле)" }
            return title
        }
    }

    fileprivate func value(in doc: Document) -> FieldValue {
        guard let found = try? doc.select(query).array() else { return FieldValue() }
        switch take {
        case .count: return .count(found.count)
        case .attribute:
            let name = attributeName, with = found.filter { $0.hasAttr(name) }
            return FieldValue(with.first.flatMap { try? $0.attr(name) }, matches: with.count)
        case .text:
            return FieldValue(found.first.map { ["script", "style"].contains($0.tagName()) ? $0.data() : HTMLAnalyzer.text($0) }, matches: found.count)
        }
    }

    fileprivate func value(_ regex: BoundedRegex, in html: NSString) -> FieldValue {
        guard let found = try? regex.first(in: html) else { return .stopped }
        // В коде страницы неразрывный пробел и кавычки бывают записаны как &nbsp; и &quot;.
        return take == .count ? .count(found.count) : FieldValue(found.text.map { (try? Entities.unescape($0)) ?? $0 }, matches: found.count)
    }
}

/// Значение своего поля на странице.
public struct FieldValue: Codable, Sendable, Hashable {
    /// nil – ничего не нашлось.
    public var text: String?
    /// Сколько совпадений; `text` – первое из них. Меньше нуля – поиск остановлен (`stopped`).
    public var matches: Int

    /// Длинное значение обрезается: поле – не место для целой статьи. Рабочий ориентир.
    static let maxLength = 500
    /// Регулярка перебирала слишком много вариантов: есть ли значение, неизвестно.
    static let stopped = FieldValue(matches: -1)

    init(_ text: String? = nil, matches: Int = 0) {
        self.text = text.map { text in
            let clean = HTMLAnalyzer.clean(text)
            return clean.count > Self.maxLength ? clean.prefix(Self.maxLength) + "…" : clean
        }
        self.matches = matches
    }

    static func count(_ n: Int) -> FieldValue {
        var v = FieldValue(matches: 1)
        v.text = String(n)
        return v
    }

    public var isStopped: Bool { matches < 0 }
    public var isEmpty: Bool { !isStopped && (text ?? "").isEmpty }
    /// Для таблицы, инспектора и CSV.
    public var shown: String { isStopped ? "не посчитано" : text ?? "" }

    /// Изменилось ли значение. Не посчитанное сравнить не с чем, а число совпадений – не само значение.
    func differs(from other: FieldValue) -> Bool { !isStopped && !other.isStopped && (text ?? "") != (other.text ?? "") }

    // Короткие ключи и без обычного «одно совпадение»: полей до двадцати на каждой странице обхода.
    private enum CodingKeys: String, CodingKey { case text = "v", matches = "n" }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        matches = try c.decodeIfPresent(Int.self, forKey: .matches) ?? 1
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(text, forKey: .text)
        if matches != 1 { try c.encode(matches, forKey: .matches) }
    }

    // MARK: Числа

    private static let numberPattern = try! NSRegularExpression(
        pattern: #"^(?:(?:от|from)\s+|[$€£¥₽₸≈~]\s*)?([-−]?)(\d{1,3}(?:[\s'’]\d{3})+(?!\d)|\d++)((?:[.,]\d+)*+)(?![:/\d])"#, options: .caseInsensitive)

    /// Число в начале значения: «1 290 ₽» – 1290, «от 1 290,50 руб.» – 1290,5, «$1,290.50» – 1290,5. Дата, версия и текст – nil.
    static func number(in text: String) -> Double? {
        let ns = text as NSString
        guard let m = numberPattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let whole = ns.substring(with: m.range(at: 2)).filter(\.isASCII).filter(\.isNumber), tail = ns.substring(with: m.range(at: 3))
        var parts = tail.split { $0 == "." || $0 == "," }.map(String.init), marks = tail.filter { $0 == "." || $0 == "," }
        var fraction = ""
        // Последняя часть – дробная, если её разделитель другой или он один и это не разряд: «1.290» – тысяча двести девяносто, «0,250» – четверть.
        if let last = parts.last, let mark = marks.last {
            let isAlone = parts.count == 1, isGroup = last.count == 3 && whole.count <= 3 && whole != "0"
            if isAlone ? !isGroup : marks.dropLast().allSatisfy({ $0 != mark }) {
                fraction = last
                parts.removeLast()
                marks.removeLast()
            }
        }
        guard parts.allSatisfy({ $0.count == 3 }), Set(marks).count <= 1 else { return nil }
        return Double("\(m.range(at: 1).length > 0 ? "-" : "")\(whole)\(parts.joined())" + (fraction.isEmpty ? "" : ".\(fraction)"))
    }

    /// Места значений колонки. Числовая – та, где число у большинства непустых значений: по возрастанию сначала пустые, потом числа, потом остальное
    /// («по запросу»). Иначе – как текст.
    static func ranks(_ values: [String]) -> [Int32] {
        let numbers = values.map { $0.isEmpty ? -Double.infinity : number(in: $0) ?? .infinity }
        let filled = values.count { !$0.isEmpty }
        return numbers.count(where: \.isFinite) * 2 > filled ? SortRanks.of(numbers) : SortRanks.of(values)
    }
}

/// Поля обхода, готовые к сбору: выражения разобраны один раз.
struct FieldExtractor: Sendable {
    private let fields: [(field: CustomField, regex: BoundedRegex?)]
    /// Поля, которые больше не считаются: их регулярка слишком часто не укладывается во время.
    var disabled: Set<Int> = []

    /// nil – полей нет, и разбор страницы идёт как без них.
    init?(_ fields: [CustomField]) {
        if fields.isEmpty { return nil }
        self.fields = fields.map { ($0, $0.source == .regex ? BoundedRegex($0.pattern.trimmingCharacters(in: .whitespacesAndNewlines)) : nil) }
    }

    /// По значению на поле. `doc` – до удаления скриптов, `html` – исходный код.
    func values(in doc: Document, html: String) -> [FieldValue] {
        // Одна строка UTF-16 на все выражения: без неё каждая регулярка переводила бы страницу заново.
        lazy var source = NSString(string: html)
        return fields.enumerated().map { i, f in
            if disabled.contains(i) { return .stopped }
            return f.field.source == .css ? f.field.value(in: doc) : f.regex.map { f.field.value($0, in: source) } ?? FieldValue()
        }
    }
}

extension CustomField {
    /// Значения полей на вставленном HTML – для проверки в настройках.
    public static func preview(_ fields: [CustomField], html: String) -> [FieldValue] {
        HTMLAnalyzer.parse(html, fields: FieldExtractor(fields)).info.customFields ?? []
    }
}

extension ZoneRule {
    /// Ссылка вставленного HTML: зона по правилам и по одной эвристике.
    public struct Preview: Sendable, Equatable {
        public var link: String
        public var zone: LinkZone
        public var heuristic: LinkZone
    }

    /// Первые 50 ссылок вставленного HTML – для проверки правил в настройках.
    public static func preview(_ rules: [ZoneRule], html: String) -> [Preview] {
        zip(HTMLAnalyzer.parse(html, zoneRules: rules).links, HTMLAnalyzer.parse(html).links).prefix(50).map { r, h in
            Preview(link: r.anchor.isEmpty ? r.href : "\(r.anchor) – \(r.href)", zone: r.zone, heuristic: h.zone)
        }
    }
}
