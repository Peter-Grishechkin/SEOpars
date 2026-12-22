import Foundation

/// Почти дубли текста (P-747-7). Обходчик хранит на страницу подпись в 256 байт, а не текст: по двум подписям видно,
/// какая доля текста у страниц общая.
///
/// Как считается: текст области контента режется на тройки слов подряд, повтор тройки – отдельная тройка (иначе 150 одинаковых
/// слов стали бы одной). Хеш тройки выбирает ячейку, в ячейке остаётся байт от наименьшего хеша, 0 – ячейка пустая
/// (MinHash с одной перестановкой). Доля совпавших ячеек – оценка сходства Жаккара J, а процент – доля общего текста 2J/(1+J):
/// одно изменённое предложение из 30 даёт около 95 %. Погрешность (замер 2026-12-21, случайные тексты по 120–1500 слов против точного
/// счёта троек): СКО 0,7 пункта, а у страницы, похожей сразу на тысячи, процент завышен на 3–4 пункта – из многих оценок берётся
/// наибольшая. Подписи лежат в файлах обходов: менять расчёт можно только вместе с новой колонкой.
enum TextSketch {
    static let size = 256
    /// Короче не сравниваем: на паре десятков слов 90 % – это почти любая страница контактов.
    static let minWords = 50
    /// Полосы LSH: страницы, у которых совпали 4 байта хотя бы одной полосы, – кандидаты. При сходстве 80 % пара попадает
    /// в кандидаты с вероятностью 99,9 %.
    static let bands = 32
    /// Со сколькими соседями по корзине сравнивать страницу. На шаблонных сайтах в одной корзине все страницы, и полный
    /// перебор был бы квадратичным. Корзина отсортирована по второй полосе, поэтому похожие стоят рядом.
    static let window = 4

    /// Подпись текста: слова в нижнем регистре через пробел. `nil` – текст короткий.
    static func make(_ normalized: String) -> Data? {
        var words: [UInt64] = []
        var h = fnvStart
        for b in normalized.utf8 {
            if b == UInt8(ascii: " ") {
                words.append(h)
                h = fnvStart
            } else {
                h = (h ^ UInt64(b)) &* 0x100_0000_01b3
            }
        }
        words.append(h)
        guard words.count >= minWords else { return nil }

        var least = [UInt64](repeating: .max, count: size)
        var seen: [UInt64: UInt64] = [:]
        seen.reserveCapacity(words.count)
        for i in 2..<words.count {
            var s = mix(mix(mix(words[i - 2]) &+ words[i - 1]) &+ words[i])
            let repeats = seen[s, default: 0]
            seen[s] = repeats + 1
            if repeats > 0 { s = mix(s &+ repeats) }
            let bin = Int(s >> 56)
            least[bin] = min(least[bin], s)
        }
        return Data(least.map { $0 == .max ? 0 : UInt8(mix($0) % 255) + 1 })
    }

    private static let fnvStart: UInt64 = 0xcbf2_9ce4_8422_2325

    /// Перемешивание splitmix64. `Hasher` не подходит: у него своё зерно в каждом запуске.
    private static func mix(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9e37_79b9_7f4a_7c15
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    /// Подписи подряд, по 8 ячеек в слове.
    struct Matrix {
        private static let stride = size / 8
        private var cells: [UInt64] = []
        private(set) var count = 0

        init(_ sketches: [Data]) {
            count = sketches.count
            cells.reserveCapacity(count * Self.stride)
            for s in sketches {
                s.withUnsafeBytes { b in for i in 0..<Self.stride { cells.append(b.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) } }
            }
        }

        /// Доля общего текста, 0…1.
        func similarity(_ a: Int, _ b: Int) -> Double {
            cells.withUnsafeBufferPointer { c in
                var same = 0, empty = 0
                for i in 0..<Self.stride {
                    let x = c[a * Self.stride + i], y = c[b * Self.stride + i]
                    same += Self.zeroBytes(x ^ y)
                    empty += Self.zeroBytes(x | y)
                }
                let j = Double(same - empty) / Double(max(1, size - empty))
                return 2 * j / (1 + j)
            }
        }

        private static func zeroBytes(_ x: UInt64) -> Int {
            let low: UInt64 = 0x7f7f_7f7f_7f7f_7f7f
            return (~(((x & low) &+ low) | x | low)).nonzeroBitCount
        }

        /// 4 байта полосы. 0 – все ячейки пустые.
        func band(_ i: Int, _ band: Int) -> UInt64 { (cells[i * Self.stride + band / 2] >> UInt64(band % 2 * 32)) & 0xffff_ffff }
    }

    /// Самая похожая из найденных подписей для каждой, без порога сходства. Работа на подпись ограничена: `bands` × `window`
    /// сравнений, поэтому у страницы, похожей сразу на тысячи, сосед – один из самых похожих, а не обязательно самый.
    static func nearest(_ m: Matrix) -> [(index: Int, similarity: Double)?] {
        struct Entry { var key: UInt64; var index: Int32 }
        var best = [(index: Int, similarity: Double)?](repeating: nil, count: m.count)
        var entries: [Entry] = []
        entries.reserveCapacity(m.count)
        for band in 0..<bands {
            entries.removeAll(keepingCapacity: true)
            for i in 0..<m.count {
                let key = m.band(i, band)
                if key != 0 { entries.append(Entry(key: key << 32 | m.band(i, band + bands), index: Int32(i))) }
            }
            entries.sort { ($0.key, $0.index) < ($1.key, $1.index) }
            for p in entries.indices {
                let i = Int(entries[p].index)
                for q in (p + 1)..<max(p + 1, min(p + 1 + window, entries.count)) {
                    guard entries[p].key >> 32 == entries[q].key >> 32 else { break }
                    let j = Int(entries[q].index)
                    if best[i]?.index == j || best[j]?.index == i { continue }
                    let s = m.similarity(i, j)
                    if s > best[i]?.similarity ?? 0 { best[i] = (j, s) }
                    if s > best[j]?.similarity ?? 0 { best[j] = (i, s) }
                }
            }
        }
        return best
    }
}

/// Самая похожая страница и процент общего текста.
public struct NearDuplicate: Sendable, Equatable {
    public var page: Int32
    public var percent: Int
}

extension CrawlAnalyzer {
    /// Почти дубли по страницам. Страницы с одинаковым текстом ищут соседа вместе: друг для друга они – полный дубль,
    /// для него есть своя проверка. `pages` – индексы в `data.pages`.
    static func nearDuplicates(_ data: CrawlData, pages: [Int]) -> [Int32: NearDuplicate] {
        var groups: [String: Int] = [:]
        var members: [[Int32]] = []
        var sketches: [Data] = []
        for i in pages {
            guard let h = data.pages[i].html, let sketch = h.textSketch, sketch.count == TextSketch.size else { continue }
            if let g = groups[h.contentHash] {
                members[g].append(data.pages[i].id)
            } else {
                groups[h.contentHash] = members.count
                members.append([data.pages[i].id])
                sketches.append(sketch)
            }
        }
        var found: [Int32: NearDuplicate] = [:]
        for (g, best) in TextSketch.nearest(TextSketch.Matrix(sketches)).enumerated() {
            guard let best else { continue }
            // Тексты разные, даже если подписи совпали: 100 % бывает только у полного дубля.
            let percent = min(99, Int(best.similarity * 100))
            guard percent >= data.config.thresholds.nearDuplicatePercent else { continue }
            for id in members[g] { found[id] = NearDuplicate(page: members[best.index][0], percent: percent) }
        }
        return found
    }
}
