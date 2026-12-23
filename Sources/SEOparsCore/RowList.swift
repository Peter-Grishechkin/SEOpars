import Foundation
import Observation

/// Таблица, которая показывает `RowList`.
@MainActor public protocol RowListTable: AnyObject {
    /// Список сменился: первая видимая строка была на месте `from`, теперь на месте `to`.
    func listReplaced(from: Int, to: Int)
    /// Прочитаны новые строки.
    func rowsLoaded()
}

/// Строки ленивой таблицы окна (P-432). Целиком здесь только список id, сами строки читаются порциями вокруг видимых, а ушедшие далеко
/// забываются: на 500 тысяч страниц это 2 МБ и не больше `limit` строк.
///
/// Строки лежат по id, а не по месту в списке: ответ, который пришёл уже после смены списка, в чужую строку не попадёт. У каждой –
/// номер показа (`version`): строка из прошлого показа видна, пока не прочитана свежая, поэтому таблица при обновлении не мигает пустой.
@MainActor @Observable
public final class RowList<Row: Identifiable & Sendable> where Row.ID: Sendable {
    /// Читает строки по id, в любом порядке. Вызывается не в главном потоке.
    public typealias Load = @Sendable ([Row.ID]) async throws -> [Row]

    public private(set) var ids: [Row.ID] = []
    /// Сколько строк под запросом всего. Больше, чем в списке, – в нём только первые.
    public private(set) var matched = 0
    /// Идёт смена списка: сортировка и фильтр на сотнях тысяч страниц занимают до секунды, прежний список всё это время на месте.
    public private(set) var isUpdating = false
    /// Почему не прочитались список или строки. Следующая удача сбрасывает.
    public private(set) var error: (any Error)?

    /// Таблица одна: новая – например, вкладку открыли снова – занимает место прежней.
    @ObservationIgnored public weak var table: (any RowListTable)?
    /// Видимые строки, их сообщает таблица. Читаются сначала они, потом по порции ниже и выше.
    @ObservationIgnored public var visible = 0..<0 { didSet { if visible != oldValue { loadNext() } } }

    /// `row` – nil, если читатель такой страницы не вернул: второй раз её не спрашивают.
    private struct Entry { var row: Row?, version: Int }
    @ObservationIgnored private var cache: [Row.ID: Entry] = [:]
    @ObservationIgnored private var load: Load?
    @ObservationIgnored private var query: AnyHashable?
    /// Номер последнего показа.
    @ObservationIgnored public private(set) var version = 0
    @ObservationIgnored private var lastShow = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    private let block: Int, limit: Int

    /// `block` – строк за одно чтение, `limit` – сколько держать в памяти.
    public init(block: Int = 100, limit: Int = 2000) { (self.block, self.limit) = (block, limit) }

    /// Строка на месте `index`; nil – ещё не прочитана. `_ids` – мимо наблюдения SwiftUI: таблица спрашивает строку для каждой ячейки.
    public func row(at index: Int) -> Row? { _ids.indices.contains(index) ? cache[_ids[index]]?.row : nil }

    /// Показать новый список: порядок даёт `order`, строки – `load`, обе уходят с главного потока. Прежний остаётся на месте, пока не прочитаны
    /// строки, которые окажутся на экране. Если за это время начался следующий показ или задачу отменили, этот ничего не меняет.
    ///
    /// `query` – фильтр, поиск и сортировка. Тот же запрос – обновились данные (идёт обход), и на экране остаётся та же страница, сколько бы строк
    /// ни добавилось над ней. Другой запрос – таблица переходит в начало.
    public func show(for query: some Hashable & Sendable, order: @Sendable () async throws -> [Row.ID], load: @escaping Load) async {
        await replace(for: query) {
            let ids = try await order()
            return (ids, ids.count, load)
        }
    }

    /// То же, когда строки читаются сразу, а показываются только первые: «Ссылки» и вкладки инспектора. `matched` – сколько их всего.
    public func show(for query: some Hashable & Sendable, first: @Sendable () async throws -> (rows: [Row], matched: Int)) async {
        await replace(for: query) {
            let (rows, matched) = try await first(), byId = Dictionary(rows.map { ($0.id, $0) }) { a, _ in a }
            return (rows.map(\.id), matched, { ids in ids.compactMap { byId[$0] } })
        }
    }

    private func replace(for query: some Hashable & Sendable, with read: @Sendable () async throws -> (ids: [Row.ID], matched: Int, load: Load)) async {
        lastShow += 1
        let show = lastShow
        isUpdating = true
        defer { if show == lastShow { isUpdating = false } }
        do {
            let (new, matched, load) = try await read()
            try stop(unless: show)
            let first = place(in: new, query)
            let rows = new.isEmpty ? [] : try await load(Array(new[first..<min(new.count, first + block)]))
            try stop(unless: show)
            // Пока строки читались, таблицу могли прокрутить.
            let from = visible.lowerBound, to = place(in: new, query)
            (ids, self.matched, self.load, self.query, version, error) = (new, matched, load, AnyHashable(query), show, nil)
            store(rows, asked: rows.map(\.id), show)
            visible = min(to, new.count)..<min(to + visible.count, new.count)
            table?.listReplaced(from: from, to: to)
            loadNext()
        } catch is CancellationError {
        } catch {
            if show == lastShow, !Task.isCancelled { self.error = error }
        }
    }

    private func stop(unless show: Int) throws {
        if show != lastShow || Task.isCancelled { throw CancellationError() }
    }

    private func place(in new: [Row.ID], _ query: some Hashable & Sendable) -> Int {
        let first = visible.lowerBound
        guard first > 0, self.query == AnyHashable(query) else { return 0 }
        if ids.indices.contains(first), let same = new.firstIndex(of: ids[first]) { return same }
        return max(0, min(first, new.count - 1))
    }

    /// Видимые строки и по порции вокруг.
    private var window: Range<Int> { max(0, visible.lowerBound - block)..<min(ids.count, visible.upperBound + block) }

    /// Чтение всегда одно. Что читать дальше, решается, когда оно закончилось: места, которые таблица пролистала, не читаются.
    private func loadNext() {
        guard loading == nil, let load else { return }
        let window = window, seen = visible.clamped(to: window)
        var ids: [Row.ID] = []
        for part in [seen, seen.upperBound..<window.upperBound, window.lowerBound..<seen.lowerBound] where ids.isEmpty {
            ids = part.lazy.map { self.ids[$0] }.filter { self.cache[$0]?.version != self.version }
        }
        guard !ids.isEmpty else { return }
        let asked = Array(ids.prefix(block)), version = version
        loading = Task { [weak self] in
            let answer: Result<[Row], any Error>
            do { answer = .success(try await load(asked)) } catch { answer = .failure(error) }
            self?.loaded(answer, asked, version)
        }
    }

    private func loaded(_ answer: Result<[Row], any Error>, _ asked: [Row.ID], _ version: Int) {
        loading = nil
        switch answer {
        case .success(let rows):
            store(rows, asked: asked, version)
            table?.rowsLoaded()
            loadNext()
        // Дальше – когда таблицу прокрутят или обновят, иначе та же ошибка пошла бы по кругу. Ошибка прежнего читателя новому не мешает.
        case .failure(let error):
            if version == self.version { self.error = error } else { loadNext() }
        }
    }

    private func store(_ rows: [Row], asked: [Row.ID], _ version: Int) {
        // Прошлый показ мог ответить позже нового.
        for id in asked where cache[id].map({ $0.version < version }) ?? true { cache[id] = Entry(row: nil, version: version) }
        for row in rows where cache[row.id].map({ $0.version <= version }) ?? true { cache[row.id] = Entry(row: row, version: version) }
        guard cache.count > limit else { return }
        let near = Set(ids[window])
        cache = cache.filter { near.contains($0.key) }
    }

    /// Сколько строк в памяти – для тестов и замера.
    public var cachedCount: Int { cache.count }
}
