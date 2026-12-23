import Foundation
import Testing
@testable import SEOparsCore

/// Общий проход кусками id на нескольких потоках (P-747-50): на нём анализ, таблицы, граф и сравнение.
@Suite struct ParallelTests {
    /// Каждый id – ровно один раз и по порядку, какой бы поток ни взял кусок; -1 – страниц нет.
    @Test(arguments: [-1, 0, 499, 500, 501, 127_999, 128_000, 300_001]) func idsAreCoveredInOrder(_ last: Int) throws {
        for threads in [1, 7] {
            let ids: [Int] = try Parallel.collect(ids: last, threads: threads, {}) { _, range, out in
                if range.lowerBound % 1500 == 0 { usleep(200) }
                out += range.prefix { $0 <= last }
            }
            #expect(ids == Array(0..<(last + 1)))
        }
        let ranges = try Parallel.collect(ids: last, {}) { _, range, out in out.append(range) }
        #expect(ranges.count <= 256 && ranges.allSatisfy { $0.count >= 500 && $0.count == ranges[0].count })
    }

    /// Ошибка куска доходит до вызывающего, отменённая задача останавливается на границе куска.
    @Test func errorAndCancellationStop() async {
        #expect(throws: StoreError.self) {
            _ = try Parallel.run(ids: 10_000, {}) { _, range in if range.contains(3000) { throw StoreError(description: "сбой") } }
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let ids: [Int] = try Parallel.collect(ids: 10_000, {}) { _, range, out in out += range }
            return ids.count
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
