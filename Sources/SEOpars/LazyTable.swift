import AppKit
import SEOparsCore
import SwiftUI

/// Содержимое ячейки ленивой таблицы. Без вью SwiftUI: на экране около 600 ячеек, при прокрутке они заполняются заново каждый кадр.
struct CellText: Equatable {
    var text: String
    var color: StatusColor
    /// Подсказка, например полный адрес.
    var help: String?
    /// Цифры одной ширины.
    var digits: Bool
    /// Обрезать длинный текст посередине, чтобы был виден хвост адреса.
    var middle: Bool
    /// Значок перед текстом, SF Symbols.
    var symbol: String?
    /// Что прочитает VoiceOver вместо текста: стрелки, значок и цвет сами по себе смысла не несут.
    var spoken: String?

    init(_ text: String, color: StatusColor = .plain, help: String? = nil, digits: Bool = false, middle: Bool = false,
         symbol: String? = nil, spoken: String? = nil) {
        (self.text, self.color, self.help, self.digits, self.middle, self.symbol, self.spoken) = (text, color, help, digits, middle, symbol, spoken)
    }

    /// Число так же, как `Text("\(n)")`: с разделителями тысяч, принятыми в системе. Меньше нуля – ещё не посчитано (`CrawlResults.draft`).
    static func number(_ n: Int, color: StatusColor = .plain) -> CellText {
        n < 0 ? CellText("…", color: .muted, spoken: "считается") : CellText(String.localizedStringWithFormat("%lld", n), color: color, digits: true)
    }
}

/// Колонка ленивой таблицы. `Key` – по чему сортирует читатель: `PageColumn`, `LinkColumn`, `RedirectColumn`, `ChainColumn`.
struct LazyColumn<Row, Key> {
    /// Под этим именем запоминаются место, ширина и видимость.
    let id: String
    let title: String
    /// nil – по колонке не сортируют.
    let key: Key?
    let min, ideal: CGFloat
    /// Скрыта, пока её не включат в меню заголовка.
    let hidden: Bool
    let cell: (Row) -> CellText

    init(_ id: String, _ title: String, _ key: Key?, min: CGFloat, ideal: CGFloat, hidden: Bool = false, cell: @escaping (Row) -> CellText) {
        (self.id, self.title, self.key, self.min, self.ideal, self.hidden, self.cell) = (id, title, key, min, ideal, hidden, cell)
    }
}

/// Таблица, которая держит список id, а строки берёт из `RowList` по мере прокрутки (P-432). На NSTableView, а не на SwiftUI `Table`: та заводит
/// объект на каждую строку и при смене списка сравнивает его с прежним – на 20 тысячах строк сортировка шла 18 с и занимала 1,1 ГБ
/// (замер – SCALE-PLAN, «Таблица окна»). Вид, ширины колонок и клавиши – как у `Table`: внутри у неё тот же NSTableView.
struct LazyTable<Row: Identifiable & Sendable, Key: RawRepresentable<String> & Hashable & Sendable, RowMenu: View>: NSViewRepresentable where Row.ID: Sendable {
    let list: RowList<Row>
    let columns: [LazyColumn<Row, Key>]
    /// id выбранной строки. Её нет в списке – выделение пропадает, а значение остаётся: сняли фильтр – строка снова выделена.
    @Binding var selection: Row.ID?
    /// Первая колонка главная, следующие решают при равенстве.
    @Binding var sort: [ColumnSort<Key>]
    /// Имя, под которым настройка колонок лежит в UserDefaults; nil – колонки не скрываются и не переставляются.
    var saved: String?
    /// Двойной щелчок.
    var open: (Row) -> Void
    /// Контекстное меню строки.
    @ViewBuilder var menu: (Row) -> RowMenu

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.makeView() }
    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(self) }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, @preconcurrency NSTableViewDelegate, RowListTable {
        private var view: LazyTable
        private var list: RowList<Row>?
        private var cells: [NSUserInterfaceItemIdentifier: (Row) -> CellText] = [:]
        private let table = MenuTableView(), scroll = NSScrollView()
        /// Выделение или сортировку меняет код, а не пользователь: в SwiftUI это не передаётся.
        private var syncing = false

        init(_ view: LazyTable) { self.view = view }

        func makeView() -> NSScrollView {
            table.style = .inset
            table.rowHeight = 24
            table.usesAlternatingRowBackgroundColors = true
            table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            table.allowsColumnReordering = view.saved != nil
            // Поиск набором перебирал бы все строки, в том числе непрочитанные.
            table.allowsTypeSelect = false
            for c in view.columns {
                let column = NSTableColumn(identifier: .init(c.id))
                (column.title, column.minWidth, column.width, column.isHidden) = (c.title, c.min, c.ideal, c.hidden)
                column.sortDescriptorPrototype = Self.sort(c)
                table.addTableColumn(column)
            }
            if let saved = view.saved {
                table.autosaveName = saved
                table.autosaveTableColumns = true
            }
            table.menuForRow = { [weak self] in self?.menu($0) }
            table.shown = { [weak self] in self?.list.flatMap { $0.isUpdating ? nil : $0.version } }
            (table.target, table.doubleAction) = (self, #selector(doubleClick))
            (table.dataSource, table.delegate) = (self, self)

            scroll.documentView = table
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            for name in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: name, object: scroll.contentView)
            }
            scroll.contentView.postsBoundsChangedNotifications = true
            scroll.contentView.postsFrameChangedNotifications = true
            return scroll
        }

        private static func sort(_ c: LazyColumn<Row, Key>) -> NSSortDescriptor? { c.key.map { NSSortDescriptor(key: $0.rawValue, ascending: true) } }

        func update(_ view: LazyTable) {
            self.view = view
            cells = Dictionary(uniqueKeysWithValues: view.columns.map { (.init($0.id), $0.cell) })
            // Набор колонок у таблицы постоянный, а заголовок и сортировка – нет: значение проверки, «Откуда» и «Куда» в инспекторе.
            for c in view.columns {
                guard let column = table.tableColumn(withIdentifier: .init(c.id)) else { continue }
                if column.title != c.title { column.title = c.title }
                if column.sortDescriptorPrototype?.key != c.key?.rawValue { column.sortDescriptorPrototype = Self.sort(c) }
            }
            if list !== view.list {
                list = view.list
                view.list.table = self
                countRows()
                scrolled()
            }
            let sort = view.sort.map { NSSortDescriptor(key: $0.column.rawValue, ascending: !$0.descending) }
            if table.sortDescriptors != sort { sync { table.sortDescriptors = sort } }
            select()
            // Содержимое ячеек зависит и от настроек: шкалы веса, порогов.
            refresh()
        }

        private func sync(_ body: () -> Void) {
            syncing = true
            body()
            syncing = false
        }

        /// Число строк могло смениться. Без нулевой длительности новые строки проявлялись бы полсекунды. Выделение, которое не помещается в короткий
        /// список, таблица снимает сама – это не выбор пользователя.
        private func countRows() {
            NSAnimationContext.runAnimationGroup {
                $0.duration = 0
                sync { table.noteNumberOfRowsChanged() }
            }
        }

        /// Список сменился. `reloadData` не нужен: строки одинаковой высоты, достаточно числа строк и видимых ячеек.
        func listReplaced(from: Int, to: Int) {
            let clip = scroll.contentView
            var place = clip.bounds
            // В начало – до самого верха, вместе с полем над первой строкой; иначе сдвиг оставил бы верхнюю строку обрезанной, как прежнюю.
            if to == 0 { place.origin.y = -place.height } else { place.origin.y += CGFloat(to - from) * (table.rowHeight + table.intercellSpacing.height) }
            countRows()
            if from != to {
                table.layoutSubtreeIfNeeded()  // высота таблицы под новое число строк
                clip.scroll(to: clip.constrainBoundsRect(place).origin)
                scroll.reflectScrolledClipView(clip)
            }
            select()
            refresh()
            scrolled()
        }

        func rowsLoaded() { refresh() }

        @objc private func scrolled() {
            let rows = table.rows(in: table.visibleRect)
            list?.visible = rows.location..<rows.location + rows.length
        }

        /// Все построенные строки, а не только видимые: таблица готовит их и за краем экрана.
        private func refresh() {
            table.enumerateAvailableRowViews { row, index in
                for (i, column) in self.table.tableColumns.enumerated() where !column.isHidden {
                    (row.view(atColumn: i) as? LazyCell)?.show(self.text(column, index))
                }
            }
        }

        private func text(_ column: NSTableColumn, _ index: Int) -> CellText {
            if let row = list?.row(at: index) { return cells[column.identifier]?(row) ?? CellText("") }
            return column === table.tableColumns.first { !$0.isHidden } ? CellText("…", color: .muted, spoken: "Загружается") : CellText("")
        }

        // MARK: Выделение и сортировка

        private func select() {
            guard let list else { return }
            let current = table.selectedRow
            if let id = view.selection, list.ids.indices.contains(current), list.ids[current] == id { return }
            let index = view.selection.flatMap { list.ids.firstIndex(of: $0) }
            sync { table.selectRowIndexes(index.map { [$0] } ?? [], byExtendingSelection: false) }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing, let list else { return }
            view.selection = list.ids.indices.contains(table.selectedRow) ? list.ids[table.selectedRow] : nil
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !syncing else { return }
            view.sort = tableView.sortDescriptors.compactMap { d in d.key.flatMap(Key.init).map { ColumnSort($0, descending: !d.ascending) } }
        }

        // MARK: Строки

        func numberOfRows(in tableView: NSTableView) -> Int { list?.ids.count ?? 0 }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column else { return nil }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? LazyCell ?? LazyCell(column.identifier)
            cell.show(text(column, row))
            return cell
        }

        func tableView(_ tableView: NSTableView, userCanChangeVisibilityOf column: NSTableColumn) -> Bool { view.saved != nil }

        @objc private func doubleClick() {
            if table.clickedRow >= 0, let row = list?.row(at: table.clickedRow) { view.open(row) }
        }

        /// У таблиц без действий (редиректы) меню пустое – его нет.
        private func menu(_ index: Int) -> NSMenu? {
            RowMenu.self == EmptyView.self ? nil : list?.row(at: index).map { NSHostingMenu(rootView: view.menu($0)) }
        }
    }
}

/// Контекстное меню из вью SwiftUI. Меню ставится до `super`: по нему NSTableView обводит строку, по которой щёлкнули.
final class MenuTableView: NSTableView {
    var menuForRow: ((Int) -> NSMenu?)?
    /// Номер последнего показанного списка, nil – следующий ещё готовится. Для `--render-window`.
    var shown: (() -> Int?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        menu = menuForRow?(row(at: convert(event.locationInWindow, from: nil)))
        return super.menu(for: event)
    }
}

final class LazyCell: NSTableCellView {
    private final class LabelCell: NSTextFieldCell {
        var spoken: String?
        override func accessibilityValue() -> Any? { spoken ?? stringValue }
    }
    private final class Label: NSTextField {
        override class var cellClass: AnyClass? { get { LabelCell.self } set {} }
    }

    private static let font = NSFont.preferredFont(forTextStyle: .body)
    private static let digits = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular)
    /// Высота строки текста одна на все ячейки: спрашивать `intrinsicContentSize` у каждой – четыре пятых времени прокрутки.
    private static let height = (font.ascender - font.descender + font.leading).rounded(.up)

    private let label = Label(labelWithString: "")
    private var icon: NSImageView?
    private var shown = CellText("")

    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        label.font = Self.font
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        addSubview(label)
        textField = label
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ new: CellText) {
        guard new != shown else { return }
        let old = shown
        shown = new
        if new.text != old.text { label.stringValue = new.text }
        if new.digits != old.digits { label.font = new.digits ? Self.digits : Self.font }
        if new.middle != old.middle { label.lineBreakMode = new.middle ? .byTruncatingMiddle : .byTruncatingTail }
        if new.help != old.help { toolTip = new.help }
        if new.symbol != old.symbol {
            icon?.removeFromSuperview()
            icon = new.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }.map {
                let view = NSImageView(image: $0)
                view.symbolConfiguration = .init(textStyle: .body, scale: .small)
                view.cell?.setAccessibilityElement(false)
                addSubview(view)
                return view
            }
            needsLayout = true
        }
        (label.cell as? LabelCell)?.spoken = new.spoken
        if new.color != old.color || new.symbol != old.symbol { paint() }
    }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { paint() } }

    /// Обычный и приглушённый текст на синем выделении система сама делает белым, цветной – нет.
    private func paint() {
        let color = backgroundStyle == .emphasized && shown.color != .plain && shown.color != .muted ? .alternateSelectedControlTextColor : shown.color.nsColor
        label.textColor = color
        icon?.contentTintColor = color
    }

    override func layout() {
        super.layout()
        let y = ((bounds.height - Self.height) / 2).rounded()
        var x: CGFloat = 0
        if let icon {
            let size = icon.fittingSize
            icon.frame = NSRect(x: 0, y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
            x = size.width + 3
        }
        // Поля самого NSTextField – 2 точки с каждой стороны: без сдвига текст стоял бы правее, чем в таблицах SwiftUI.
        label.frame = NSRect(x: x - 2, y: y, width: bounds.width - x + 4, height: Self.height)
    }
}
