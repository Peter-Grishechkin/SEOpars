import Foundation
import Testing
@testable import SEOparsCore

/// Источник строк ленивой таблицы окна (P-432): что и когда читается, что остаётся на экране при смене списка.
@MainActor @Suite struct RowListTests {
    struct Row: Identifiable, Sendable, Equatable { var id: Int32, text: String }

    /// Читатель, который запоминает запросы. С `hold()` ответы ждут `release()`.
    final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [[Int32]] = [], held = false, failing = false, mainThread = false
        var requests: [[Int32]] { lock.withLock { asked } }
        var onMain: Bool { lock.withLock { mainThread } }
        func hold() { lock.withLock { held = true } }
        func release() { lock.withLock { held = false } }
        func fail(_ on: Bool) { lock.withLock { failing = on } }

        private func ask(_ ids: [Int32]) throws {
            try lock.withLock {
                asked.append(ids)
                if pthread_main_np() != 0 { mainThread = true }
                if failing { throw StoreError(description: "нет файла") }
            }
        }

        func load(_ text: String, missing: Set<Int32> = []) -> RowList<Row>.Load {
            { ids in
                try self.ask(ids)
                while self.lock.withLock({ self.held }) { await Task.yield() }
                return ids.filter { !missing.contains($0) }.map { Row(id: $0, text: "\(text) \($0)") }
            }
        }
    }

    /// Вместо таблицы.
    final class Table: RowListTable {
        var replaced: (Int, Int) -> Void = { _, _ in }, loaded: () -> Void = {}
        func listReplaced(from: Int, to: Int) { replaced(from, to) }
        func rowsLoaded() { loaded() }
    }

    func wait(_ what: String, _ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !done() {
            try #require(ContinuousClock.now < end, "не дождались: \(what)")
            await Task.yield()
        }
    }

    func list(_ count: Int32, _ reader: Reader, block: Int = 100, limit: Int = 2000) async -> RowList<Row> {
        let list = RowList<Row>(block: block, limit: limit)
        await list.show(for: "все", order: { Array(0..<count) }, load: reader.load("а"))
        return list
    }

    @Test func readsVisibleFirstThenNeighbours() async throws {
        let reader = Reader(), list = await list(1000, reader)
        #expect(reader.requests == [Array(0..<100)])
        #expect(list.row(at: 99)?.text == "а 99" && list.row(at: 100) == nil)
        list.visible = 250..<285
        try await wait("соседи") { list.cachedCount == 100 + 235 }
        #expect(Array(reader.requests.dropFirst()) == [Array(250..<285), Array(285..<385), Array(150..<250)])
        // Всё вокруг уже прочитано – читается только новое с краю.
        list.visible = 260..<295
        try await wait("край") { list.row(at: 394) != nil }
        #expect(reader.requests.last == Array(385..<395))
        #expect(!reader.onMain)
    }

    @Test func edgesOfTheList() async throws {
        let reader = Reader(), list = await list(205, reader)
        list.visible = 190..<205
        try await wait("конец") { list.cachedCount == 205 }
        #expect(reader.requests.map(\.count) == [100, 15, 90])
        #expect(list.row(at: 204)?.id == 204 && list.row(at: 205) == nil && list.row(at: -1) == nil)

        let empty = Reader(), none = await self.list(0, empty)
        #expect(none.ids.isEmpty && none.row(at: 0) == nil && empty.requests.isEmpty && !none.isUpdating)
        let single = Reader(), one = await self.list(1, single)
        one.visible = 0..<1
        #expect(one.row(at: 0)?.text == "а 0" && single.requests == [[0]])
        await one.show(for: "другое", order: { [] }, load: single.load("б"))
        #expect(one.ids.isEmpty && one.visible == 0..<0 && one.row(at: 0) == nil)
    }

    /// Прокрутили далеко, пока шло чтение: пролистанные места не читаются.
    @Test func skipsRowsScrolledPast() async throws {
        let reader = Reader(), list = await list(10_000, reader)
        reader.hold()
        for start in stride(from: 500, to: 9000, by: 500) { list.visible = start..<start + 30 }
        try await wait("первое чтение") { reader.requests.count == 2 }
        reader.release()
        try await wait("видимые") { list.row(at: 8500) != nil && list.row(at: 8400) != nil && list.row(at: 8629) != nil }
        #expect(reader.requests.map { $0[0] } == [0, 500, 8500, 8530, 8400])
    }

    /// Ответ на вопрос прежнего списка пришёл после смены: свежие строки он не затирает, а в новом списке строки стоят на своих местах.
    @Test func lateAnswerDoesNotReplaceFresh() async throws {
        let old = Reader(), list = await list(1000, old)
        old.hold()
        list.visible = 100..<130
        try await wait("чтение") { old.requests.count == 2 }
        let new = Reader()
        await list.show(for: "без первых десяти", order: { Array(10..<1000) }, load: new.load("б"))
        #expect(list.row(at: 95)?.text == "б 105")
        list.visible = 85..<125  // id 95…134: последние 25 спросил только прежний список
        var seen: Set<String?> = []
        let table = Table()
        table.loaded = { seen.insert(list.row(at: 95)?.text) }
        list.table = table
        old.release()
        try await wait("свежие") { list.row(at: 100)?.text == "б 110" }
        #expect(seen == ["б 105"])
        #expect((85..<125).allSatisfy { list.row(at: $0)?.text == "б \($0 + 10)" })
        #expect(old.requests.count == 2)
    }

    /// Пока новый список не готов, на экране прежний; строка прошлого показа видна, пока не прочитана свежая.
    @Test func keepsOldRowsUntilNewAreRead() async throws {
        let reader = Reader(), list = await list(300, reader)
        list.visible = 0..<150
        try await wait("видимые и соседи") { list.cachedCount == 250 }
        var replaced: [String?] = []
        let table = Table()
        table.replaced = { _, _ in replaced = [list.row(at: 0)?.text, list.row(at: 149)?.text] }
        list.table = table
        reader.hold()
        let count = reader.requests.count
        let update = Task { await list.show(for: "все", order: { Array(0..<310) }, load: reader.load("б")) }
        try await wait("чтение") { reader.requests.count == count + 1 }
        #expect(list.ids.count == 300 && list.row(at: 0)?.text == "а 0" && list.isUpdating)
        reader.release()
        await update.value
        #expect(replaced == ["б 0", "а 149"] && list.ids.count == 310 && !list.isUpdating)
        try await wait("свежие") { list.row(at: 149)?.text == "б 149" }
    }

    @Test func lastShowWins() async throws {
        let reader = Reader(), list = await list(10, reader)
        let gate = Reader()
        gate.hold()
        let slow = Task { await list.show(for: "медленный", order: { _ = try await gate.load("")([]); return [1] }, load: reader.load("м")) }
        try await wait("порядок") { gate.requests.count == 1 }
        await list.show(for: "быстрый", order: { [2, 3] }, load: reader.load("б"))
        gate.release()
        await slow.value
        #expect(list.ids == [2, 3] && list.row(at: 0)?.text == "б 2" && !list.isUpdating)

        let cancelled = Task { await list.show(for: "отменён", order: { while !Task.isCancelled { await Task.yield() }; return [5] }, load: reader.load("о")) }
        cancelled.cancel()
        await cancelled.value
        #expect(list.ids == [2, 3] && list.error == nil && !list.isUpdating)
    }

    /// Обновились данные – на экране та же страница; другой запрос – начало списка; в начале – начало.
    @Test func keepsPlace() async throws {
        let reader = Reader(), list = await list(1000, reader)
        var moves: [[Int]] = []
        let table = Table()
        table.replaced = { moves.append([$0, $1]) }
        list.table = table
        list.visible = 0..<30
        await list.show(for: "все", order: { [5000] + Array(0..<1000) }, load: reader.load("б"))
        list.visible = 501..<531
        #expect(list.ids[501] == 500)
        await list.show(for: "все", order: { Array(4000..<4100) + Array(0..<1000) }, load: reader.load("в"))
        #expect(list.visible == 600..<630 && list.row(at: 600)?.text == "в 500")
        await list.show(for: "сортировка", order: { (0..<1000).reversed() }, load: reader.load("г"))
        #expect(list.visible == 0..<30 && list.row(at: 0)?.text == "г 999")
        // Данные обновились, и страниц стало меньше, чем было до экрана.
        list.visible = 600..<630
        await list.show(for: "сортировка", order: { [7, 8] }, load: reader.load("д"))
        #expect(moves == [[0, 0], [501, 600], [600, 0], [600, 1]])
        #expect(list.visible == 1..<2 && list.row(at: 1)?.text == "д 8")
    }

    @Test func forgetsFarRows() async throws {
        let reader = Reader(), list = await list(5000, reader, block: 50, limit: 300)
        for start in stride(from: 0, to: 4900, by: 70) {
            list.visible = start..<start + 30
            try await wait("видимые") { (start..<start + 30).allSatisfy { list.row(at: $0) != nil } }
            #expect(list.cachedCount <= 300)
        }
        #expect(list.row(at: 0) == nil)
    }

    /// Страницы нет в файле – её спрашивают один раз. Ошибка чтения не идёт по кругу, а после прокрутки чтение повторяется.
    @Test func missingRowsAndErrors() async throws {
        let reader = Reader(), list = RowList<Row>()
        await list.show(for: "все", order: { Array(0..<20) }, load: reader.load("а", missing: [3]))
        list.visible = 0..<20
        try await wait("пропуск") { reader.requests.count == 2 }
        for _ in 0..<100 { await Task.yield() }
        #expect(reader.requests == [Array(0..<20), [3]] && list.row(at: 3) == nil && list.row(at: 4) != nil)

        reader.fail(true)
        await list.show(for: "все", order: { Array(0..<30) }, load: reader.load("б"))
        #expect(list.error != nil && list.ids.count == 20 && list.row(at: 4)?.text == "а 4")
        reader.fail(false)
        await list.show(for: "все", order: { Array(0..<500) }, load: reader.load("в"))
        #expect(list.error == nil)
        reader.fail(true)
        list.visible = 300..<320
        try await wait("ошибка") { list.error != nil }
        let count = reader.requests.count
        for _ in 0..<100 { await Task.yield() }
        #expect(reader.requests.count == count)
        reader.fail(false)
        list.visible = 301..<321
        try await wait("повтор") { list.row(at: 301) != nil }
    }

    // MARK: Только первые строки: «Ссылки» и вкладки инспектора (P-747-48)

    /// Строки `range` из `matched`. Ждёт, пока читателя держат, как чтение из файла; `failsLate` – ошибка в самом конце.
    func first(_ text: String, _ range: Range<Int32>, of matched: Int, _ reader: Reader, failsLate: Bool = false) -> @Sendable () async throws -> (rows: [Row], matched: Int) {
        let load = reader.load(text)
        return {
            let rows = try await load(Array(range))
            if failsLate { throw StoreError(description: "\(text): не прочиталось") }
            return (rows, matched)
        }
    }

    @Test func firstRowsOfMany() async throws {
        let reader = Reader(), list = RowList<Row>()
        await list.show(for: "ссылки", first: first("готова", 0..<5000, of: 70_000, reader))
        list.visible = 4980..<5000
        try await wait("конец") { list.row(at: 4999) != nil }
        #expect(list.ids.count == 5000 && list.matched == 70_000 && list.row(at: 4999)?.text == "готова 4999")
        // Дальше строки уже в памяти, файл больше не читается.
        #expect(reader.requests.count == 1 && !reader.onMain)
        // У обычного списка под запросом столько же, сколько в нём.
        await list.show(for: "все", order: { [1, 2] }, load: reader.load("а"))
        #expect(list.matched == 2)
    }

    /// Фильтр быстро переключили: ни строки, ни число, ни ошибка прошлого запроса на экран не попадают, даже если он ответил последним.
    @Test(arguments: [false, true]) func lateFirstRowsAreDropped(_ fails: Bool) async throws {
        let list = RowList<Row>(), slow = Reader(), quick = Reader()
        slow.hold()
        let late = first("прошлый", 0..<10, of: 10_000, slow, failsLate: fails)
        let old = Task { await list.show(for: "прошлый", first: late) }
        try await wait("прошлый запрос") { slow.requests.count == 1 }
        #expect(list.isUpdating)
        await list.show(for: "новый", first: first("новый", 5..<8, of: 300, quick))
        var replaced = 0
        let table = Table()
        table.replaced = { _, _ in replaced += 1 }
        list.table = table
        slow.release()
        await old.value
        #expect(list.ids == [5, 6, 7] && list.matched == 300 && list.row(at: 0)?.text == "новый 5" && list.error == nil && !list.isUpdating && replaced == 0)
    }

    /// Ушли с вкладки, пока ссылки читались: на месте прежние строки и их число, а ошибки нет. Ошибка без отмены видна, но прежние строки не убирает.
    @Test func cancelledAndFailedFirstRowsKeepOld() async throws {
        let list = RowList<Row>(), reader = Reader()
        await list.show(for: "а", first: first("а", 0..<3, of: 9, reader))
        for fails in [false, true] {
            reader.hold()
            let (next, count) = (first("б", 5..<6, of: 1, reader, failsLate: fails), reader.requests.count)
            let left = Task { await list.show(for: "б", first: next) }
            try await wait("чтение") { reader.requests.count == count + 1 }
            left.cancel()
            reader.release()
            await left.value
            #expect(list.ids == [0, 1, 2] && list.matched == 9 && list.error == nil && !list.isUpdating)
        }
        await list.show(for: "б", first: first("б", 5..<6, of: 1, reader, failsLate: true))
        #expect(list.ids == [0, 1, 2] && list.matched == 9 && list.error != nil && !list.isUpdating)
        await list.show(for: "б", first: first("б", 5..<6, of: 1, reader))
        #expect(list.ids == [5] && list.matched == 1 && list.error == nil)
    }
}
