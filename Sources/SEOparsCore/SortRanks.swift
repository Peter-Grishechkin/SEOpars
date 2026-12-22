import CoreServices
import Foundation

/// Направление сортировки по колонке. Список таких – как `sortOrder` у таблицы: первая колонка главная, следующие решают при равенстве.
public struct ColumnSort<Column: Hashable & Sendable>: Hashable, Sendable {
    public var column: Column
    public var descending: Bool
    public init(_ column: Column, descending: Bool = false) { (self.column, self.descending) = (column, descending) }
}

/// Значение колонки для сортировки.
enum SortKey {
    case text(String), number(Double)
    static func number(_ n: Int) -> SortKey { .number(Double(n)) }
}

/// Места значений колонки по возрастанию, 0 – самое маленькое, у равных место одно. По местам сортировка в обе стороны, по нескольким
/// колонкам и под фильтр идёт без сравнения строк.
///
/// Порядок – как у `KeyPathComparator`, которым сортировала таблица SwiftUI: строки – `localizedStandard` («Стр. 2» раньше «Стр. 10»,
/// в русской локали кириллица раньше латиницы), при равенстве строки остаются по порядку id, в том числе при сортировке по убыванию.
enum SortRanks {
    static func of(_ keys: [SortKey]) -> [Int32] {
        if case .number = keys.first { return of(keys.map { if case .number(let n) = $0 { n } else { 0 } }) }
        return of(keys.map { if case .text(let s) = $0 { s } else { "" } })
    }

    static func of(_ values: [Double]) -> [Int32] {
        let order = values.indices.sorted { values[$0] < values[$1] }
        var ranks = [Int32](repeating: 0, count: values.count), rank: Int32 = 0
        for (i, v) in order.enumerated() {
            if i > 0, values[order[i - 1]] != values[v] { rank += 1 }
            ranks[v] = rank
        }
        return ranks
    }

    static func of(_ values: [String]) -> [Int32] {
        var number: [Bytes: Int32] = [:]
        var unique: [String] = []
        let slots = values.map { v -> Int32 in
            let new = Int32(unique.count)
            let slot = number[Bytes(text: v), default: new]
            if slot == new {
                number[Bytes(text: v)] = new
                unique.append(v)
            }
            return slot
        }
        number = [:]
        let ranks = ranks(unique: unique)
        return slots.map { ranks[Int($0)] }
    }

    /// Номера 0..<`count` по порядку сортировки: подсчётом, от последней колонки к первой.
    static func order(_ count: Int, by keys: [(ranks: [Int32], descending: Bool)]) -> [Int32] {
        var order = (0..<Int32(count)).map { $0 }
        for key in keys.reversed() {
            let last = key.ranks.max() ?? 0
            var next = [Int32](repeating: 0, count: Int(last) + 2)
            func place(_ i: Int32) -> Int { Int(key.descending ? last - key.ranks[Int(i)] : key.ranks[Int(i)]) }
            for i in order { next[place(i) + 1] += 1 }
            for r in 1..<next.count { next[r] += next[r - 1] }
            var sorted = order
            for i in order {
                sorted[Int(next[place(i)])] = i
                next[place(i)] += 1
            }
            order = sorted
        }
        return order
    }

    /// Строка, равная только такой же до байта: `String` считает равными «й» одним знаком и двумя, а компаратор таблицы – нет.
    private struct Bytes: Hashable {
        var text: String
        static func == (a: Bytes, b: Bytes) -> Bool {
            var (a, b) = (a.text, b.text)
            return a.withUTF8 { x in b.withUTF8 { y in x.count == y.count && memcmp(x.baseAddress ?? y.baseAddress, y.baseAddress ?? x.baseAddress, x.count) == 0 } }
        }
        func hash(into hasher: inout Hasher) {
            var text = text
            text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    /// Места разных строк. Компаратор таблицы стоит 0,5 мкс и на потоки не делится, 500 тысяч адресов он один сортировал бы 4 с. Поэтому сначала
    /// порядок по ключам сопоставления Unicode, а компаратор только проверяет соседей и ставит на место тех, с кем ключи ошиблись
    /// (на 500 тысячах адресов и заголовков кириллицей – ни разу). Ответ верен при любых ключах.
    private static func ranks(unique: [String]) -> [Int32] {
        guard unique.count > 1 else { return [Int32](repeating: 0, count: unique.count) }
        let keys = CollationKeys(unique)
        var order = Array(unique.indices)
        if let keys { order.sort { keys.isLess($0, $1) } }

        func text(_ i: Int) -> NSString { NSString(string: unique[order[i]]) }
        func compare(_ a: NSString, _ b: NSString) -> ComparisonResult { a.localizedStandardCompare(b as String) }
        // Больше перестановок – дешевле отсортировать заново.
        var movesLeft = keys == nil ? 0 : 1000
        var hasEqual = false
        var previous = text(0)
        for i in 1..<order.count {
            let current = text(i)
            switch compare(previous, current) {
            case .orderedAscending: previous = current
            case .orderedSame:
                hasEqual = true
                previous = current
            case .orderedDescending:
                movesLeft -= 1
                guard movesLeft >= 0 else { break }
                var low = 0, high = i - 1
                while low < high {
                    let mid = (low + high) / 2
                    if compare(text(mid), current) == .orderedDescending { high = mid } else { low = mid + 1 }
                }
                order.insert(order.remove(at: i), at: low)
                // У нового места сосед мог оказаться равным: места ниже сверяются заново.
                hasEqual = true
            }
            if movesLeft < 0 { break }
        }
        if movesLeft < 0 {
            let texts = unique.map { NSString(string: $0) }
            order.sort { compare(texts[$0], texts[$1]) == .orderedAscending }
            hasEqual = true
        }
        var ranks = [Int32](repeating: 0, count: unique.count), rank: Int32 = 0
        for i in order.indices {
            if i > 0, !hasEqual || compare(text(i - 1), text(i)) != .orderedSame { rank += 1 }
            ranks[order[i]] = rank
        }
        return ranks
    }
}

/// Ключи сопоставления строк: сравниваются байтами, в отличие от самих строк – быстро и на всех ядрах.
private struct CollationKeys {
    private static let chunk = 4096
    /// По куску строк: ключи подряд и конец каждого.
    private let chunks: [(values: [UInt32], ends: [Int32])]

    init?(_ texts: [String]) {
        // Общее начало – обычно адрес сайта – порядка не меняет, а ключ занимал бы 4 байта на знак. Начало кончается разделителем:
        // иначе разрезало бы число.
        var common = Array(texts[0].utf16)
        for t in texts {
            var n = 0
            for (a, b) in zip(common, t.utf16) {
                guard a == b else { break }
                n += 1
            }
            if n < common.count { common.removeSubrange(n...) }
            if common.isEmpty { break }
        }
        while let last = common.last, last != UInt16(ascii: "/"), last != UInt16(ascii: " ") { common.removeLast() }
        let skip = common.count
        let options = UCCollateOptions(kUCCollateComposeInsensitiveMask | kUCCollateWidthInsensitiveMask | kUCCollateCaseInsensitiveMask
            | kUCCollateDigitsOverrideMask | kUCCollateDigitsAsNumberMask | kUCCollatePunctuationSignificantMask)
        let made = Parallel.map((texts.count - 1) / Self.chunk + 1, threads: ProcessInfo.processInfo.activeProcessorCount) { c -> (values: [UInt32], ends: [Int32])? in
            var collator: CollatorRef?
            guard UCCreateCollator(nil, 0, options, &collator) == noErr, let collator else { return nil }
            defer {
                var collator: CollatorRef? = collator
                UCDisposeCollator(&collator)
            }
            var out: (values: [UInt32], ends: [Int32]) = ([], [])
            var key = [UInt32](repeating: 0, count: 4096)
            for t in texts[(c * Self.chunk)..<min(texts.count, (c + 1) * Self.chunk)] {
                let units = Array(t.utf16.dropFirst(skip))
                var length = 0
                // У пустой строки ключа нет: она раньше всех. Строка длиннее 400 знаков – по началу: порядок уточнит компаратор.
                if units.isEmpty || UCGetCollationKey(collator, units, min(units.count, 400), key.count, &length, &key) != noErr { length = 0 }
                // Первые четыре слова – заголовок ключа, в нём длина: по ней порядок был бы неверным.
                if length > 4 { out.values += key[4..<length] }
                out.ends.append(Int32(out.values.count))
            }
            return out
        }
        guard !made.contains(where: { $0 == nil }) else { return nil }
        chunks = made.compactMap { $0 }
    }

    func isLess(_ a: Int, _ b: Int) -> Bool {
        withKey(a) { x in
            withKey(b) { y in
                let r = memcmp(x.baseAddress!, y.baseAddress!, min(x.count, y.count))
                return r != 0 ? r < 0 : x.count < y.count
            }
        }
    }

    private func withKey<T>(_ i: Int, _ body: (UnsafeRawBufferPointer) -> T) -> T {
        let c = i / Self.chunk, k = i % Self.chunk
        let start = k == 0 ? 0 : Int(chunks[c].ends[k - 1]), end = Int(chunks[c].ends[k])
        // Указатель нужен и у пустого ключа.
        return chunks[c].values.withUnsafeBytes { body(UnsafeRawBufferPointer(start: $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1), count: end * 4).suffixBytes(from: start * 4)) }
    }
}

private extension UnsafeRawBufferPointer {
    func suffixBytes(from start: Int) -> UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: baseAddress! + start, count: count - start) }
}

private extension UInt16 {
    init(ascii c: Unicode.Scalar) { self = UInt16(c.value) }
}
