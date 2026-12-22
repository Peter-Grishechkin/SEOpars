import Foundation
import SwiftSoup

// Микроразметка schema.org (P-1065): JSON-LD и microdata. Разбирается при обходе, в файл обхода идут типы, нарушения и места ошибок JSON,
// а не сама разметка. Правила, источники и допущения – SPEC-2026-11-09.md, «Микроразметка schema.org».

// MARK: - Что хранится о странице

/// Типы schema.org страницы, без повторов: сначала самостоятельные сущности, затем вложенные.
public struct SchemaTypes: Codable, Sendable, Equatable {
    public var jsonLD: [String] = []
    public var microdata: [String] = []

    public var isEmpty: Bool { jsonLD.isEmpty && microdata.isEmpty }
    public func contains(_ type: String) -> Bool { jsonLD.contains(type) || microdata.contains(type) }

    /// «Product, Offer (JSON-LD); Organization (microdata)». `unread` – есть блоки, которые не разобраны: «нет» было бы неправдой.
    public func text(unread: Bool) -> String {
        isEmpty ? (unread ? "не прочитана" : "нет") : [(jsonLD, "JSON-LD"), (microdata, "microdata")].filter { !$0.0.isEmpty }.map { "\($0.0.joined(separator: ", ")) (\($0.1))" }.joined(separator: "; ")
    }

    /// Вид в файле обхода: «Product,Offer;Organization» – до точки с запятой JSON-LD, после неё microdata. В именах типов только латинские буквы и цифры.
    var packed: String { jsonLD.joined(separator: ",") + (microdata.isEmpty ? "" : ";" + microdata.joined(separator: ",")) }

    init(jsonLD: [String] = [], microdata: [String] = []) { (self.jsonLD, self.microdata) = (jsonLD, microdata) }
    init(packed: String) {
        let parts = packed.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).map { $0.split(separator: ",").map(String.init) }
        (jsonLD, microdata) = (parts.first ?? [], parts.count > 1 ? parts[1] : [])
    }
}

/// Нет поля, которое справка поисковика называет обязательным.
public struct SchemaFault: Codable, Sendable, Equatable {
    /// Чьё требование.
    public struct Source: OptionSet, Codable, Sendable, Hashable {
        public var rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let google = Source(rawValue: 1)
        /// Merchant listing: карточка товара, который продаёт сам сайт.
        public static let merchant = Source(rawValue: 2)
        public static let yandex = Source(rawValue: 4)

        var text: String {
            [(Self.google, "Google"), (.merchant, "Google для продавцов"), (.yandex, "Яндекс")].filter { contains($0.0) }.map(\.1).joined(separator: ", ")
        }
    }
    public var type: String
    /// Варианты – через «|»: хватило бы любого.
    public var field: String
    public var source: Source
    public var microdata: Bool
    /// У скольких сущностей страницы.
    public var count: Int

    enum CodingKeys: String, CodingKey { case type = "t", field = "f", source = "s", microdata = "m", count = "n" }

    /// «Offer: priceCurrency ×2 (Google для продавцов, Яндекс), JSON-LD».
    public var text: String {
        let names = field.split(separator: "|").map(String.init)
        let name = names.count < 2 ? field : names.dropLast().joined(separator: ", ") + " или " + names.last!
        return "\(type): \(name)\(count > 1 ? " ×\(count)" : "") (\(source.text)), \(microdata ? "microdata" : "JSON-LD")"
    }
}

/// Блок JSON-LD, который не разобран, и место первой ошибки в нём.
public struct JSONLDError: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        case comma, control, escape, entity, separator, number, token, extra, end
        /// Это предел SEOpars, а не ошибка в разметке: проверка молчит, причина видна в инспекторе.
        case tooLarge, tooDeep

        var isLimit: Bool { self == .tooLarge || self == .tooDeep }
        var text: String {
            switch self {
            case .comma: "лишняя запятая перед закрывающей скобкой"
            case .control: "перенос строки или табуляция внутри текста в кавычках, нужны \\n и \\t"
            case .escape: "неверная запись после обратной косой черты"
            case .entity: "HTML-код вроде &quot; вместо самой кавычки"
            case .separator: "после значения нет запятой, или кавычка внутри текста не экранирована"
            case .number: "неверная запись числа"
            case .token: "здесь должно быть поле или значение в двойных кавычках"
            case .extra: "лишнее после конца JSON"
            case .end: "код обрывается: не закрыта скобка или кавычка"
            case .tooLarge: "не проверен: блок больше \(StructuredData.maxBlockBytes / 1024) КБ"
            case .tooDeep: "не проверен: вложенность больше \(JSONLDParser.maxDepth) уровней"
            }
        }
    }
    /// Номер блока JSON-LD на странице, с 1.
    public var block: Int
    /// Строка и символ, с 1: в коде страницы, а если блока там дословно не нашлось – внутри блока.
    public var line: Int
    public var column: Int
    public var inPage: Bool
    public var reason: Reason

    enum CodingKeys: String, CodingKey { case block = "b", line = "l", column = "c", inPage = "p", reason = "r" }

    /// «блок 2, строка 214 страницы, символ 17: лишняя запятая перед закрывающей скобкой».
    public var text: String {
        reason.isLimit ? "блок \(block) \(reason.text)" : "блок \(block), строка \(line) \(inPage ? "страницы" : "блока"), символ \(column): \(reason.text)"
    }
}

extension HTMLInfo {
    /// Строки для инспектора. `nil` – показывать нечего или обход старше 2026-12-22.
    public var schemaTypesSummary: String? { schemaTypes?.text(unread: !jsonLDErrors.isEmpty) }
    public var schemaFaultsSummary: String? { schemaFaults.isEmpty ? nil : schemaFaults.map(\.text).joined(separator: "\n") }
    public var jsonLDErrorsSummary: String? { jsonLDErrors.isEmpty ? nil : jsonLDErrors.map(\.text).joined(separator: "\n") }
}

// MARK: - Разбор страницы

enum StructuredData {
    /// Блок больше не разбирается. Карточка с сотней отзывов – десятки килобайт.
    static let maxBlockBytes = 1 << 20
    /// Предел списков в файле обхода: разметка чужая, в ней может быть что угодно.
    static let maxListed = 50

    /// `blocks` – содержимое `<script type="application/ld+json">`, `scopes` – элементы с `itemscope`; и те и другие – по порядку в коде.
    static func read(blocks: [String], scopes: [Element], in doc: Document, html: String, into info: inout HTMLInfo) {
        var graph = SchemaGraph()
        for (i, block) in blocks.enumerated() {
            let bytes = Array(block.utf8)
            let body = JSONLDParser.body(of: bytes)
            // Пустой блок – не ошибка: в нём нечего терять.
            if body.isEmpty { continue }
            do {
                guard body.count <= maxBlockBytes else { throw JSONLDParser.Failure(at: body.lowerBound, reason: .tooLarge) }
                var parser = JSONLDParser(bytes, body)
                graph.add(try parser.parse())
            } catch let e as JSONLDParser.Failure where info.jsonLDErrors.count < maxListed {
                info.jsonLDErrors.append(place(e, block: i + 1, bytes, html))
            } catch {}
        }
        let microdata = SchemaGraph(scopes, in: doc)
        info.schemaTypes = SchemaTypes(jsonLD: graph.types, microdata: microdata.types)
        info.schemaFaults = Array((graph.faults(microdata: false) + microdata.faults(microdata: true)).prefix(maxListed))
    }

    private static func place(_ e: JSONLDParser.Failure, block: Int, _ bytes: [UInt8], _ html: String) -> JSONLDError {
        // Ошибки редки, поэтому блок ищется в коде страницы только для них.
        let page = Array(html.utf8)
        let start = page.firstRange(of: bytes)?.lowerBound
        let before = start.map { page[..<($0 + e.at)] } ?? bytes[..<e.at]
        let line = before.lastIndex(of: UInt8(ascii: "\n")).map { before[($0 + 1)...] } ?? before
        return JSONLDError(block: block, line: before.count { $0 == UInt8(ascii: "\n") } + 1, column: line.count { $0 & 0xC0 != 0x80 } + 1, inPage: start != nil, reason: e.reason)
    }
}

// MARK: - JSON

/// Строгий разбор JSON (RFC 8259) с местом и причиной ошибки. `JSONSerialization` не подходит: она принимает запятую перед закрывающей скобкой –
/// такой блок считался бы верным, – теряет порядок полей и причину называет одной общей фразой (проверено 2026-12-22, macOS 27.2).
struct JSONLDParser {
    indirect enum Value {
        case object([(key: String, value: Value)]), array([Value]), text(String), null

        subscript(_ key: String) -> Value? {
            guard case .object(let fields) = self else { return nil }
            return fields.first { $0.key == key }?.value
        }
    }
    struct Failure: Error { var at: Int; var reason: JSONLDError.Reason }
    static let maxDepth = 100

    private let b: [UInt8]
    private var i: Int
    private let end: Int

    init(_ bytes: [UInt8], _ body: Range<Int>) { (b, i, end) = (bytes, body.lowerBound, body.upperBound) }

    /// JSON внутри блока – без пробелов, BOM и обёрток, которыми код прятали от старых браузеров: `<!-- … -->`, `//<![CDATA[ … //]]>`.
    static func body(of b: [UInt8]) -> Range<Int> {
        var r = 0..<b.count
        let brackets = Array("{}[]".utf8)
        func starts(_ s: String) -> Bool { b[r].starts(with: s.utf8) }
        func ends(_ s: String) -> Bool { b[r].reversed().starts(with: s.utf8.reversed()) }
        while true {
            let before = r
            while let c = b[r].first, isSpace(c) { r = r.dropFirst() }
            while let c = b[r].last, isSpace(c) { r = r.dropLast() }
            if starts("<!--") {
                // Комментарий целиком до JSON пропускается, открытый вокруг JSON – снимается.
                let close = b[r].firstRange(of: Array("-->".utf8)), json = b[r].firstIndex { brackets.contains($0) }
                r = (close.flatMap { c in json.map { c.upperBound <= $0 } ?? true ? c.upperBound : nil } ?? r.lowerBound + 4)..<r.upperBound
            }
            if ends("-->") {
                let open = b[r].lastIndex(of: UInt8(ascii: "<")).flatMap { b[$0..<r.upperBound].starts(with: "<!--".utf8) ? $0 : nil }
                let json = b[r].lastIndex { brackets.contains($0) }
                r = r.lowerBound..<(open.flatMap { o in json.map { $0 < o } ?? true ? o : nil } ?? r.upperBound - 3)
            }
            for s in ["\u{FEFF}", "<![CDATA[", "//", "/*", "*/"] where starts(s) { r = r.dropFirst(s.utf8.count) }
            for s in ["]]>", "//", "/*", "*/"] where ends(s) { r = r.dropLast(s.utf8.count) }
            if r == before { return r }
        }
    }

    mutating func parse() throws -> Value {
        let v = try value(0)
        skipSpace()
        guard i == end else { throw Failure(at: i, reason: .extra) }
        return v
    }

    private static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 }
    private mutating func skipSpace() { while i < end, Self.isSpace(b[i]) { i += 1 } }

    private func unexpected(_ reason: JSONLDError.Reason) -> Failure {
        i >= end ? Failure(at: end, reason: .end) : Failure(at: i, reason: b[i] == UInt8(ascii: "&") ? .entity : reason)
    }

    private mutating func value(_ depth: Int) throws -> Value {
        skipSpace()
        guard i < end else { throw unexpected(.end) }
        switch b[i] {
        case UInt8(ascii: "{"):
            guard depth < Self.maxDepth else { throw Failure(at: i, reason: .tooDeep) }
            var fields: [(key: String, value: Value)] = []
            if opens(UInt8(ascii: "}")) { return .object([]) }
            repeat {
                skipSpace()
                guard i < end, b[i] == UInt8(ascii: "\"") else { throw unexpected(.token) }
                let key = try string()
                skipSpace()
                guard i < end, b[i] == UInt8(ascii: ":") else { throw unexpected(.token) }
                i += 1
                fields.append((key, try value(depth + 1)))
            } while try !closes(UInt8(ascii: "}"))
            return .object(fields)
        case UInt8(ascii: "["):
            guard depth < Self.maxDepth else { throw Failure(at: i, reason: .tooDeep) }
            var items: [Value] = []
            if opens(UInt8(ascii: "]")) { return .array([]) }
            repeat { items.append(try value(depth + 1)) } while try !closes(UInt8(ascii: "]"))
            return .array(items)
        case UInt8(ascii: "\""):
            return .text(try string())
        default:
            let start = i, isNumber = b[i] == UInt8(ascii: "-") || Self.isDigit(b[i])
            // Дробь и порядок – только после целой части без ведущих нулей.
            var valid = isNumber && integer()
            if valid, i < end, b[i] == UInt8(ascii: ".") { i += 1; valid = digits() > 0 }
            if valid, i < end, b[i] | 0x20 == UInt8(ascii: "e") {
                i += 1
                if i < end, b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-") { i += 1 }
                valid = digits() > 0
            }
            let rest = i
            while i < end, UInt8(ascii: "a")...UInt8(ascii: "z") ~= b[i] | 0x20 || Self.isDigit(b[i]) { i += 1 }
            let word = String(decoding: b[start..<i], as: UTF8.self)
            if valid && i == rest || word == "true" || word == "false" { return .text(word) }
            if word == "null" { return .null }
            i = start
            throw unexpected(isNumber ? .number : .token)
        }
    }

    private static func isDigit(_ c: UInt8) -> Bool { UInt8(ascii: "0")...UInt8(ascii: "9") ~= c }
    private mutating func digits() -> Int {
        let start = i
        while i < end, Self.isDigit(b[i]) { i += 1 }
        return i - start
    }
    private mutating func integer() -> Bool {
        if b[i] == UInt8(ascii: "-") { i += 1 }
        let start = i, count = digits()
        return count == 1 || count > 1 && b[start] != UInt8(ascii: "0")
    }

    /// Проходит открывающую скобку. `true` – сразу за ней закрывающая.
    private mutating func opens(_ bracket: UInt8) -> Bool {
        i += 1
        skipSpace()
        guard i < end, b[i] == bracket else { return false }
        i += 1
        return true
    }

    /// После значения: `true` – закрывающая скобка, `false` – запятая, и дальше следующее значение.
    private mutating func closes(_ bracket: UInt8) throws -> Bool {
        skipSpace()
        guard i < end, b[i] == bracket || b[i] == UInt8(ascii: ",") else { throw unexpected(.separator) }
        let at = i
        i += 1
        if b[at] == bracket { return true }
        skipSpace()
        if i < end, b[i] == UInt8(ascii: "}") || b[i] == UInt8(ascii: "]") { throw Failure(at: at, reason: .comma) }
        return false
    }

    private mutating func string() throws -> String {
        let quote = i
        var out: [UInt8] = []
        i += 1
        while i < end {
            switch b[i] {
            case UInt8(ascii: "\""):
                i += 1
                return String(decoding: out, as: UTF8.self)
            case UInt8(ascii: "\\"):
                try escape(&out)
            case 0..<0x20:
                throw Failure(at: i, reason: .control)
            default:
                out.append(b[i])
                i += 1
            }
        }
        throw Failure(at: quote, reason: .end)
    }

    private mutating func escape(_ out: inout [UInt8]) throws {
        let simple: UInt8? = switch i + 1 < end ? b[i + 1] : 0 {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): b[i + 1]
        case UInt8(ascii: "b"): 0x08
        case UInt8(ascii: "f"): 0x0C
        case UInt8(ascii: "n"): 0x0A
        case UInt8(ascii: "r"): 0x0D
        case UInt8(ascii: "t"): 0x09
        default: nil
        }
        if let simple {
            out.append(simple)
            i += 2
            return
        }
        /// Код после `\u` в позиции `at`.
        func unit(_ at: Int) -> UInt32? {
            guard at + 5 < end, b[at] == UInt8(ascii: "\\"), b[at + 1] == UInt8(ascii: "u") else { return nil }
            let digits = b[(at + 2)..<(at + 6)]
            return digits.allSatisfy { Character(Unicode.Scalar($0)).isHexDigit } ? UInt32(String(decoding: digits, as: UTF8.self), radix: 16) : nil
        }
        guard var code = unit(i) else { throw Failure(at: i, reason: .escape) }
        i += 6
        if 0xD800..<0xDC00 ~= code, let low = unit(i), 0xDC00..<0xE000 ~= low {
            code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00)
            i += 6
        }
        out += Array(String(Character(Unicode.Scalar(code) ?? "\u{FFFD}")).utf8)
    }
}

// MARK: - Сущности и правила

/// Сущности страницы из одного источника. Блоки JSON-LD с одним `@id` описывают одно и то же и складываются: рейтинг товара часто выводит отдельный плагин.
struct SchemaGraph {
    enum Field { case text(String), entity(Int) }
    struct Entity {
        /// Только типы schema.org.
        var types: [String] = []
        var hasId = false
        /// Пустых значений здесь нет.
        var fields: [String: [Field]] = [:]
        /// Самостоятельная: на верхнем уровне блока или в `@graph`, в microdata – не свойство другой сущности.
        var isRoot = false
        /// Стоит значением поля у другой сущности.
        var isUsed = false

        /// Ссылка `{"@id": …}` на то, чего на странице нет: о полях ничего не известно.
        var isUnknown: Bool { hasId && fields.isEmpty }
        func has(_ name: String) -> Bool { fields[name] != nil }
    }
    private(set) var entities: [Entity] = []
    private var ids: [String: Int] = [:]

    init() {}

    // MARK: JSON-LD

    mutating func add(_ block: JSONLDParser.Value) { for v in Self.flat(block) { _ = add(v, isSchema: true, isRoot: true) } }

    private mutating func add(_ v: JSONLDParser.Value, isSchema: Bool, isRoot: Bool) -> Field? {
        switch v {
        case .null, .array: return nil
        case .text(let s): return s.contains { !$0.isWhitespace } ? .text(s) : nil
        case .object(let fields):
            // Без @context словарь неизвестен, но почти всегда это schema.org.
            let isSchema = v["@context"].map(Self.isSchemaOrg) ?? isSchema
            if let value = v["@value"] { return add(value, isSchema: isSchema, isRoot: false) }
            if let graph = v["@graph"] { for item in Self.flat(graph) { _ = add(item, isSchema: isSchema, isRoot: true) } }
            guard isSchema, fields.contains(where: { $0.key != "@context" && $0.key != "@graph" }) else { return nil }
            var id: String?
            if case .text(let s)? = v["@id"], !s.isEmpty { id = s }
            let index = id.flatMap { ids[$0] } ?? entities.count
            if index == entities.count { entities.append(Entity()) }
            if let id { ids[id] = index }
            entities[index].hasId = id != nil
            entities[index].isRoot = entities[index].isRoot || isRoot
            for case .text(let s) in v["@type"].map(Self.flat) ?? [] {
                if let t = Self.typeName(s, needsAddress: false), !entities[index].types.contains(t) { entities[index].types.append(t) }
            }
            for (key, value) in fields where !key.hasPrefix("@") {
                for item in Self.flat(value) {
                    if let f = add(item, isSchema: isSchema, isRoot: false) { set(Self.withoutPrefix(key), f, of: index) }
                }
            }
            return .entity(index)
        }
    }

    private mutating func set(_ name: String, _ f: Field, of index: Int) {
        if case .entity(let used) = f { entities[used].isUsed = true }
        entities[index].fields[name, default: []].append(f)
    }

    /// Значения без массивов, `@list` и `@set`.
    private static func flat(_ v: JSONLDParser.Value) -> [JSONLDParser.Value] {
        if case .array(let items) = v { return items.flatMap(flat) }
        if let list = v["@list"] ?? v["@set"] { return flat(list) }
        return [v]
    }

    private static func isSchemaOrg(_ context: JSONLDParser.Value) -> Bool {
        switch context {
        case .text(let s): s.contains("schema.org")
        case .array(let a): a.contains(where: isSchemaOrg)
        case .object(let o): o.contains { isSchemaOrg($0.value) }
        case .null: false
        }
    }

    private static func withoutPrefix(_ name: String) -> String {
        for p in ["https://schema.org/", "http://schema.org/", "schema:", "https://www.schema.org/", "http://www.schema.org/"] where name.hasPrefix(p) { return String(name.dropFirst(p.count)) }
        return name
    }

    /// Имя типа без адреса словаря. В microdata тип без адреса ничего не значит, поэтому там адрес обязателен.
    private static func typeName(_ s: String, needsAddress: Bool) -> String? {
        let full = s.trimmingCharacters(in: .whitespacesAndNewlines), name = withoutPrefix(full)
        guard !needsAddress || name != full, 1...64 ~= name.utf8.count, name.utf8.allSatisfy({ $0 < 0x80 && ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x7A || $0 >= 0x30 && $0 <= 0x39) })
        else { return nil }
        return name
    }

    // MARK: Microdata

    init(_ scopes: [Element], in doc: Document) {
        guard !scopes.isEmpty else { return }
        func names(_ el: Element, _ attribute: String) -> [String] { ((try? el.attr(attribute)) ?? "").split(whereSeparator: \.isWhitespace).map(String.init) }
        let index = Dictionary(uniqueKeysWithValues: scopes.enumerated().map { (ObjectIdentifier($1), $0) })
        entities = scopes.map { el in
            Entity(types: names(el, "itemtype").compactMap { Self.typeName($0, needsAddress: true) }, hasId: !names(el, "itemid").isEmpty)
        }
        for (i, scope) in scopes.enumerated() {
            // itemref – свойства, которые стоят в коде вне сущности.
            var stack = names(scope, "itemref").compactMap { try? doc.getElementById($0) }.reversed() + scope.children().array().reversed()
            while let el = stack.popLast() {
                let nested = index[ObjectIdentifier(el)]
                for name in names(el, "itemprop") {
                    if let nested { set(Self.withoutPrefix(name), .entity(nested), of: i) } else if let s = Self.value(el) { set(Self.withoutPrefix(name), .text(s), of: i) }
                }
                if nested == nil { stack += el.children().array().reversed() }
            }
        }
        for i in entities.indices { entities[i].isRoot = !entities[i].isUsed }
    }

    /// Значение свойства, `nil` – пустое. Откуда его брать, задаёт стандарт HTML; `content` Google и Яндекс читают у любого элемента.
    private static func value(_ el: Element) -> String? {
        let attribute: String? = switch el.tagNameNormal() {
        case "audio", "embed", "iframe", "img", "source", "track", "video": "src"
        case "a", "area", "link": "href"
        case "object": "data"
        case "data", "meter": "value"
        case "meta": "content"
        default: nil
        }
        var s = (try? el.attr("content")) ?? ""
        if s.isEmpty, let attribute { s = (try? el.attr(attribute)) ?? "" }
        if s.isEmpty, el.tagNameNormal() == "time" { s = (try? el.attr("datetime")) ?? "" }
        if s.isEmpty, attribute == nil { s = (try? el.text()) ?? "" }
        return s.contains { !$0.isWhitespace } ? s : nil
    }

    // MARK: Типы

    var types: [String] {
        var seen: Set<String> = []
        return Array((entities.filter(\.isRoot) + entities.filter { !$0.isRoot }).flatMap(\.types).filter { seen.insert($0).inserted }.prefix(StructuredData.maxListed))
    }

    // MARK: Обязательные поля

    /// Чего не хватает. Обязательные поля – только из справок Google и Яндекса, таблица со ссылками и датами – в SPEC.
    func faults(microdata: Bool) -> [SchemaFault] {
        var found: [SchemaFault] = []
        func missing(_ type: String, _ field: String, _ source: SchemaFault.Source) {
            guard !source.isEmpty else { return }
            if let i = found.firstIndex(where: { $0.type == type && $0.field == field && $0.source == source }) { found[i].count += 1 }
            else { found.append(SchemaFault(type: type, field: field, source: source, microdata: microdata, count: 1)) }
        }
        /// Вложенные сущности поля; текст и ссылка на неизвестное не проверяются.
        func nested(_ e: Entity, _ name: String) -> [Entity] {
            (e.fields[name] ?? []).compactMap { if case .entity(let i) = $0, !entities[i].isUnknown { entities[i] } else { nil } }
        }
        /// Поле есть у самой сущности или у вложенной в `inner`, в том числе у неизвестной.
        func has(_ e: Entity, _ name: String, in inner: String) -> Bool {
            e.has(name) || (e.fields[inner] ?? []).contains { if case .entity(let i) = $0 { entities[i].has(name) || entities[i].isUnknown } else { false } }
        }

        func product(_ p: Entity) {
            let offers = nested(p, "offers")
            let aggregate = offers.map { $0.types.contains("AggregateOffer") || !$0.types.contains("Offer") && $0.has("lowPrice") }
            if !p.has("name") { missing("Product", "name", [.google, .yandex]) }
            if !p.has("image") { missing("Product", "image", aggregate.contains(false) ? [.merchant, .yandex] : .yandex) }
            if !p.has("brand") { missing("Product", "brand", .yandex) }
            if !p.has("offers") {
                if !p.has("review"), !p.has("aggregateRating") { missing("Product", "offers|review|aggregateRating", .google) }
                missing("Product", "offers", .yandex)
            }
            for (o, aggregate) in zip(offers, aggregate) {
                let type = aggregate ? "AggregateOffer" : "Offer"
                var price: SchemaFault.Source = [], currency: SchemaFault.Source = []
                if !o.has("price"), !o.has("lowPrice") { price.insert(.yandex) }
                if !(aggregate ? o.has("lowPrice") : has(o, "price", in: "priceSpecification")) { price.insert(.google) }
                if !(aggregate ? has(o, "priceCurrency", in: "offers") : o.has("priceCurrency")) { currency.insert(.yandex) }
                if !(aggregate ? o.has("priceCurrency") : has(o, "priceCurrency", in: "priceSpecification")) { currency.insert(aggregate ? .google : .merchant) }
                missing(type, aggregate ? "lowPrice" : "price", price)
                missing(type, "priceCurrency", currency)
                if !has(o, "availability", in: "offers") { missing(type, "availability", .yandex) }
            }
        }

        func breadcrumbs(_ e: Entity) {
            guard e.has("itemListElement") else { return missing("BreadcrumbList", "itemListElement", .google) }
            let items = nested(e, "itemListElement")
            let positions = items.map { item -> Double? in if case .text(let s)? = item.fields["position"]?.first { Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) } else { nil } }
            // Последняя крошка – текущая страница, адрес ей не нужен. Порядок задаёт position, а не место в коде.
            let last = positions.contains(nil) ? items.count - 1 : positions.indices.max { positions[$0]! < positions[$1]! }
            for (i, item) in items.enumerated() {
                if !item.has("position") { missing("ListItem", "position", .google) }
                if !has(item, "name", in: "item") { missing("ListItem", "name", .google) }
                if i != last, !item.has("item") { missing("ListItem", "item", .google) }
            }
        }

        func rating(_ r: Entity) {
            if !r.has("ratingValue") { missing("AggregateRating", "ratingValue", .google) }
            if !r.has("ratingCount"), !r.has("reviewCount") { missing("AggregateRating", "ratingCount|reviewCount", .google) }
        }

        func review(_ r: Entity) {
            if !r.has("author") { missing("Review", "author", .google) }
            // Отзыв без оценки допустим, если есть автор и дата.
            if r.has("author"), r.has("datePublished") { return }
            if !r.has("reviewRating") { missing("Review", "reviewRating", .google) }
            for v in nested(r, "reviewRating") where !v.has("ratingValue") { missing("Review", "reviewRating.ratingValue", .google) }
        }

        // Google и Яндекс показывают товар только со страницы одного товара, а поля варианта могут стоять у его группы.
        var products = Set(entities.indices.filter { entities[$0].isRoot })
        for e in entities { for case .entity(let i) in e.fields["mainEntity"] ?? [] { products.insert(i) } }
        products = products.filter { entities[$0].types.contains("Product") && !entities[$0].isUnknown }
        if products.count == 1, !entities.contains(where: { $0.types.contains("ProductGroup") }) { product(entities[products.first!]) }

        for e in entities where !e.isUnknown {
            if e.types.contains("BreadcrumbList") { breadcrumbs(e) }
            nested(e, "aggregateRating").forEach(rating)
            nested(e, "review").forEach(review)
            guard e.isRoot else { continue }
            if let type = e.types.first(where: Self.localBusinesses.contains) {
                for field in ["name", "address"] where !e.has(field) { missing(type, field, [.google, .yandex]) }
                for field in ["url", "telephone"] where !e.has(field) { missing(type, field, .yandex) }
            }
            if e.isUsed { continue }
            // Без адреса и телефона это издатель или владелец сайта, а не карточка организации.
            if e.has("address") || e.has("telephone"), let type = e.types.first(where: Self.organizations.contains), !e.types.contains(where: Self.localBusinesses.contains) {
                for field in ["name", "url", "address", "telephone"] where !e.has(field) { missing(type, field, .yandex) }
            }
            if e.types.contains("AggregateRating") {
                rating(e)
                if !e.has("itemReviewed") { missing("AggregateRating", "itemReviewed", .google) }
            }
            if e.types.contains("Review") {
                review(e)
                if !e.has("itemReviewed") { missing("Review", "itemReviewed", .google) }
            }
        }
        return found
    }

    private static func names(_ s: String) -> Set<String> { Set(s.split(whereSeparator: \.isWhitespace).map(String.init)) }

    /// LocalBusiness и всё под ним в schema.org 30.1 (https://schema.org/docs/full.html, 2026-12-22), кроме VacationRental: у него в Google свои правила.
    private static let localBusinesses = names("""
        LocalBusiness AnimalShelter ArchiveOrganization ChildCare Dentist DryCleaningOrLaundry EmploymentAgency InternetCafe Library ProfessionalService RadioStation
        RealEstateAgent RecyclingCenter SelfStorage ShoppingCenter TelevisionStation TouristInformationCenter TravelAgency
        AutomotiveBusiness AutoBodyShop AutoDealer AutoPartsStore AutoRental AutoRepair AutoWash GasStation MotorcycleDealer MotorcycleRepair
        EmergencyService FireStation Hospital PoliceStation
        EntertainmentBusiness AdultEntertainment AmusementPark ArtGallery Casino ComedyClub MovieTheater NightClub
        FinancialService AccountingService AutomatedTeller BankOrCreditUnion InsuranceAgency
        FoodEstablishment Bakery BarOrPub Brewery CafeOrCoffeeShop Distillery FastFoodRestaurant IceCreamShop Restaurant Winery
        GovernmentOffice PostOffice HealthAndBeautyBusiness BeautySalon DaySpa HairSalon HealthClub NailSalon TattooParlor
        HomeAndConstructionBusiness Electrician GeneralContractor HVACBusiness HousePainter Locksmith MovingCompany Plumber RoofingContractor
        LegalService Attorney Notary LodgingBusiness BedAndBreakfast Campground Hostel Hotel Motel Resort SkiResort
        MedicalBusiness Audiology CommunityHealth Dermatology DietNutrition Emergency Geriatric Gynecologic MedicalClinic CovidTestingFacility Midwifery Nursing Obstetric
        Oncologic Ophthalmology Optician Optometric Otolaryngologic Pediatric Pharmacy Physician IndividualPhysician PhysiciansOffice Physiotherapy PlasticSurgery Podiatric
        PrimaryCare Psychiatric PublicHealth
        SportsActivityLocation BowlingAlley ExerciseGym GolfCourse PublicSwimmingPool SportsClub StadiumOrArena TennisComplex
        Store BikeStore BookStore ClothingStore ComputerStore ConvenienceStore DepartmentStore ElectronicsStore Florist FurnitureStore GardenStore GroceryStore HardwareStore
        HobbyShop HomeGoodsStore JewelryStore LiquorStore MensClothingStore MobilePhoneStore MovieRentalStore MusicStore OfficeEquipmentStore OutletStore PawnShop PetStore
        ShoeStore SportingGoodsStore TireShop ToyStore WholesaleStore
        """)

    /// Остальные организации оттуда же.
    private static let organizations = names("""
        Organization Airline Consortium Cooperative Corporation FundingScheme GovernmentOrganization LibrarySystem NGO NewsMediaOrganization PoliticalParty ResearchOrganization
        SearchRescueOrganization WorkersUnion EducationalOrganization CollegeOrUniversity ElementarySchool HighSchool MiddleSchool Preschool School
        MedicalOrganization DiagnosticLab VeterinaryCare OnlineBusiness OnlineStore OnlineMarketplace PerformingGroup DanceGroup MusicGroup TheaterGroup
        Project FundingAgency ResearchProject SportsOrganization SportsTeam
        """)
}
