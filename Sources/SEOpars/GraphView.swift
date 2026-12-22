import SEOparsCore
import SwiftUI

// MARK: - Вкладка «Граф» (P-18, P-706)

/// Готовый граф с подсказками и то, что Пётр сделал с ним руками: свёрнутые разделы (по названию) и сдвинутые узлы (по id страницы или группы).
/// Живёт в экране обхода, а не во вкладке: ушли на другую вкладку и вернулись – граф на месте сразу. Состояние самой вкладки SwiftUI при этом то держит,
/// то нет.
@MainActor @Observable
final class GraphArrangement {
    /// Раскладка как посчитана и она же со свёрнутыми разделами и сдвинутыми узлами.
    fileprivate(set) var base: GraphSnapshot?
    fileprivate(set) var snapshot: GraphSnapshot?
    fileprivate(set) var insight: LinkInsight?
    /// Для чего посчитаны раскладка и подсказки.
    fileprivate var laidOut: LayoutKey?
    fileprivate var counted: InsightKey?

    struct LayoutKey: Equatable {
        var version: SiteGraph.Version?
        var limit: Int
        var root: String
    }
    struct InsightKey: Equatable {
        var version: SiteGraph.Version
        var thresholds: Thresholds
    }

    /// Раздел, который открыт вместо всего сайта: `/` – весь сайт.
    var root = "/"
    /// Раздел, чей граф сейчас на экране: пока новый считается, руками двигают ещё прежний.
    private var shown = "/"

    private struct Arranged {
        var collapsed: Set<String> = []
        var moved: [Int32: SIMD2<Double>] = [:]
        /// Раскладка, в которой сделаны сдвиги.
        var signature = 0
    }
    /// У графа сайта и у каждого открытого раздела – свои.
    private var arranged: [String: Arranged] = [:]

    var collapsed: Set<String> {
        get { arranged[shown]?.collapsed ?? [] }
        set { arranged[shown, default: Arranged()].collapsed = newValue }
    }
    var moved: [Int32: SIMD2<Double>] {
        get { arranged[shown]?.moved ?? [:] }
        set { arranged[shown, default: Arranged()].moved = newValue }
    }

    /// Раскладка другая (выбрали другое число страниц, обход продолжили) – группы построены заново, и прежние места узлов
    /// к ним не относятся. Та же самая, после смены вкладки, – сдвиги остаются.
    func adopt(_ s: GraphSnapshot) {
        base = s
        shown = s.root
        let signature = s.signature
        if arranged[shown]?.signature != signature { moved = [:] }
        arranged[shown, default: Arranged()].signature = signature
    }

    fileprivate func forget() { (base, snapshot, insight, laidOut, counted) = (nil, nil, nil, nil, nil) }

    func toggle(_ name: String, in base: GraphSnapshot) {
        guard collapsed.remove(name) != nil else {
            if let i = ([-1] + base.sections.indices).first(where: { base.sectionName($0) == name }), base.sectionPages[i, default: 0] > 1 { collapsed.insert(name) }
            return
        }
        // Группу перетащили и развернули: страницы раздела встают вокруг её нового места.
        guard let section = ([-1] + base.sections.indices).first(where: { base.sectionName($0) == name }),
              let at = moved.removeValue(forKey: GraphSnapshot.groupId(section)),
              let g = base.arranged(collapsed: [name], moved: moved).nodes.first(where: \.isGroup) else { return }
        for n in base.nodes where n.section == section { moved[n.pageId] = (moved[n.pageId] ?? SIMD2(n.x, n.y)) + at - SIMD2(g.x, g.y) }
    }
}

/// Граф перелинковки: самые весомые страницы, размер узла – вес, цвет – раздел. На графе – только страницы и ссылки,
/// под ним – разделы, выводы (подсказки и тип структуры) – в панели справа. Раздел открывается отдельным графом. Всё считается
/// в фоне, во время обхода – только когда страниц стало на четверть больше.
struct LinkGraphView: View {
    let session: CrawlSession
    let arrangement: GraphArrangement
    @Binding var selection: Int32?
    @AppStorage("graphLimit") private var limit = 500
    @AppStorage("weightScale") private var scale = WeightScale.average
    @AppStorage("graphAdvice") private var showPanel = true
    @AppStorage("graphPanelTab") private var panelTab = InsightTab.advice
    /// Замер частоты кадров в окне: в интерфейсе его нет, включается `defaults write` (README).
    @AppStorage("graphFrameMeter") private var showFrameRate = false
    /// Страницы и итоги по ссылкам: на 500 тысячах страниц – 155 МБ, поэтому только пока вкладка открыта.
    @State private var graph: SiteGraph?
    /// Считается граф, которого ещё нет на экране; считаются подсказки.
    @State private var isLayingOut = false
    @State private var isCounting = false
    @State private var problem: String?

    private var base: GraphSnapshot? { arrangement.base }
    private var snapshot: GraphSnapshot? { arrangement.snapshot }
    private var insight: LinkInsight? { arrangement.insight }

    private struct ResultsKey: Equatable {
        var isReady: Bool
        var revision: Int?
        var step: Int
        var thresholds: Thresholds?
    }

    static let limits = [100, 300, 500, 1000]

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if arrangement.root != "/" {
                GraphPath(root: arrangement.root) { arrangement.root = $0 }
                Divider()
            }
            content
                .overlay { if isLayingOut, session.analysisIsFinal || snapshot == nil { loader.afterDelay() } }
        }
        .task(id: resultsKey) { await load() }
        .task(id: layoutKey) { await layOut() }
        .onChange(of: OnScreen(layout: snapshot?.layoutId, isBusy: isLayingOut || isCounting), initial: true) { Self.onScreen = $1 }
        .onDisappear { (graph, Self.onScreen) = (nil, OnScreen()) }
    }

    /// Что на вкладке сейчас: для замеров в `--render-window`.
    struct OnScreen: Equatable {
        var layout: UUID?
        var isBusy = false
    }
    static var onScreen = OnScreen()

    /// Во время обхода – ступенями по 25 % страниц и с новыми порогами, после – с каждыми новыми результатами.
    private var resultsKey: ResultsKey {
        let summary = session.summary, step = Int(log(Double(max(summary?.pages ?? 0, 1))) / log(1.25))
        return ResultsKey(isReady: summary != nil, revision: session.analysisIsFinal ? session.revision : nil, step: step, thresholds: summary?.thresholds)
    }
    private var layoutKey: GraphArrangement.LayoutKey { .init(version: graph?.version, limit: limit, root: arrangement.root) }

    /// Страницы и подсказки. Сменились только пороги – ссылки заново не читаются, и граф на экране тот же. Прежние граф и подсказки стоят, пока не
    /// готовы новые.
    private func load() async {
        guard let reader = session.reader, let summary = session.summary, summary.graph != nil else {
            (graph, isLayingOut, isCounting, problem) = (nil, false, false, nil)
            arrangement.forget()
            return
        }
        let key = GraphArrangement.InsightKey(version: SiteGraph.Version(reader.results), thresholds: summary.thresholds), old = graph
        if key.version != arrangement.laidOut?.version { isLayingOut = true }
        (isCounting, problem) = (key != arrangement.counted, nil)
        do {
            let new = try await reader.background { try old?.updated(for: $0.results) ?? SiteGraph($0.results) }
            try Task.checkCancellation()
            // С этого места `layOut` строит снимок, не дожидаясь подсказок.
            graph = new
            guard isCounting else { return }
            let found = try await new?.background { try LinkInsight($0) }
            try Task.checkCancellation()
            (arrangement.insight, arrangement.counted, isCounting) = (found, key, false)
        } catch {
            fail(error)
        }
    }

    /// Снимок графа: другое число страниц, другой раздел или новые страницы. Подсказок не касается.
    private func layOut() async {
        let key = layoutKey
        guard let graph else { return }
        isLayingOut = key != arrangement.laidOut
        guard isLayingOut else { return }
        problem = nil
        do {
            let new = try await graph.background { try GraphLayout.snapshot($0, limit: key.limit, root: key.root) }
            try Task.checkCancellation()
            if new.nodes.isEmpty, key.root != "/" {
                // Раздела больше нет: обход продолжили или открыли заново.
                arrangement.root = "/"
                return
            }
            arrangement.laidOut = key
            arrangement.adopt(new)
            arrange { _ in }
            isLayingOut = false
        } catch {
            fail(error)
        }
    }

    /// Отменённый расчёт – не ошибка: вместо него уже идёт новый или вкладку закрыли.
    private func fail(_ error: any Error) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        (problem, isLayingOut, isCounting) = ("Не удалось прочитать файл обхода: \(error)", false, false)
    }

    /// Меняет вид и сразу собирает его: через onChange отпущенный узел на кадр вернулся бы на старое место.
    private func arrange(_ change: (GraphSnapshot) -> Void) {
        guard let base else { return }
        change(base)
        arrangement.snapshot = base.arranged(collapsed: arrangement.collapsed, moved: arrangement.moved)
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Страниц", selection: $limit) {
                ForEach(Self.limits, id: \.self) { Text(verbatim: "Топ-\($0)").tag($0) }
                Divider()
                Text("Все (до 20 000)").tag(GraphLayout.maxNodes)
            }
            .fixedSize()
            .help("Сколько самых весомых страниц показать на графе")
            if let s = base {
                Text(verbatim: s.nodes.count == s.available ? "показаны все \(s.nodes.count)" : "показаны \(s.nodes.count) из \(s.available)")
                    .foregroundStyle(.secondary).lineLimit(1)
                    .help("Связей между показанными страницами: \(s.edges.count). Сирот на графе нет: они в подсказках")
            }
            if isLayingOut || isCounting { ProgressView().controlSize(.small) }
            if !session.analysisIsFinal, snapshot != nil {
                Image(systemName: "hourglass").foregroundStyle(.secondary)
                    .help("Предварительно: обход не завершён")
                    .accessibilityLabel("Предварительно: обход не завершён")
            }
            Spacer(minLength: 0)
            WeightScalePicker().fixedSize()
            viewMenu
            Toggle(isOn: $showPanel) { Label("Панель", systemImage: "sidebar.right") }
                .toggleStyle(.button)
                .help(showPanel ? "Скрыть подсказки и структуру сайта" : "Показать подсказки и структуру сайта")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var loader: some View {
        let pages = min(limit, session.summary?.graph?.pages ?? limit)
        return VStack(spacing: 8) {
            ProgressView()
            Text("Строим граф…").font(.headline)
            Text(verbatim: arrangement.root == "/" ? "\(pages) стр." : arrangement.root).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(20)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor)))
        .accessibilityElement(children: .combine)
    }

    private var viewMenu: some View {
        Menu("Вид") {
            if let b = base {
                Menu("Свернуть раздел") {
                    ForEach(b.legend.filter { b.sectionPages[$0, default: 0] > 1 }, id: \.self) { i in
                        let name = b.sectionName(i)
                        Toggle("\(name) · \(b.sectionPages[i, default: 0]) стр.", isOn: Binding(
                            get: { arrangement.collapsed.contains(name) }, set: { _ in arrange { arrangement.toggle(name, in: $0) } }))
                    }
                }
            }
            Button("Свернуть все разделы") {
                arrange { b in arrangement.collapsed = Set(b.nodes.map { b.sectionName($0.section) }) }
            }
            Button("Развернуть все разделы") {
                arrange { b in for name in arrangement.collapsed { arrangement.toggle(name, in: b) } }
            }
            .disabled(arrangement.collapsed.isEmpty)
            Divider()
            Button("Сбросить расположение") { arrange { _ in arrangement.moved = [:] } }
                .disabled(arrangement.moved.isEmpty)
        }
        .fixedSize()
        .disabled(base == nil)
    }

    @ViewBuilder private var content: some View {
        if session.config.mode == .list {
            placeholder("Для списка URL графа нет: нужен обход сайта по ссылкам.")
        } else if let problem {
            placeholder(problem)
        } else if let s = snapshot {
            HStack(spacing: 0) {
                GraphPicture(snapshot: s, origin: session.displayOrigin, weightScale: scale,
                             collapsed: arrangement.collapsed, selection: $selection,
                             onToggleSection: { name in arrange { arrangement.toggle(name, in: $0) } },
                             onOpenSection: { arrangement.root = $0 },
                             onMove: { id, at in arrange { _ in arrangement.moved[id] = at } })
                    // У другого раздела и другого числа страниц свои группы: масштаб, сдвиг и выделение – с начала.
                    .id("\(s.root) \(s.limit)")
                    .overlay(alignment: .topTrailing) { if showFrameRate { FrameRateLabel().padding(8) } }
                // Место панели занято сразу: на больших обходах подсказки готовы на секунды позже графа, и он не должен сдвигаться.
                if showPanel, insight != nil || isCounting {
                    Divider()
                    VStack(spacing: 0) {
                        Picker("Панель", selection: $panelTab) {
                            Text(insight.map { $0.advice.isEmpty ? "Подсказки" : "Подсказки · \($0.advice.count)" } ?? "Подсказки").tag(InsightTab.advice)
                            Text("Структура").tag(InsightTab.structure)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        if let insight {
                            ScrollView {
                                InsightContent(tab: panelTab, insight: insight, sitemapLoaded: arrangement.counted?.version.hasSitemap ?? false, weightScale: scale,
                                               graphPages: s.total, origin: session.displayOrigin, selection: $selection)
                            }
                        } else {
                            ProgressView("Считаем подсказки…").controlSize(.small).font(.callout).afterDelay()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(width: InsightContent.width)
                    .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        } else if session.reader != nil, session.summary == nil {
            // Страницы уже видны, а проверки, по которым строится граф, ещё считаются.
            if session.lastError == nil {
                ProgressView("Считаем проверки, после них появится граф…").afterDelay().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                placeholder("Проверки не посчитались, поэтому графа нет.")
            }
        } else if isLayingOut || session.isRunning || !session.analysisIsFinal {
            placeholder("")
        } else {
            placeholder("Граф появится после обхода первых страниц.")
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension View {
    /// Появляется, только если ждать дольше 0,3 с: на быстрых расчётах плашка бы мигала.
    func afterDelay() -> some View { modifier(AfterDelay()) }
}

private struct AfterDelay: ViewModifier {
    @State private var isShown = false

    func body(content: Content) -> some View {
        content.opacity(isShown ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(300))
                isShown = !Task.isCancelled
            }
            .onDisappear { isShown = false }
    }
}

private extension SiteGraph {
    /// Расчёт не в главном потоке. Отмена задачи прерывает и его.
    func background<T: Sendable>(_ body: @Sendable (SiteGraph) throws -> T) async throws -> T { try body(self) }
}

/// Путь к открытому разделу: «Весь сайт › /catalog/ › /catalog/phones/».
private struct GraphPath: View {
    let root: String
    let onOpen: (String) -> Void

    var body: some View {
        let steps = sequence(first: root) { $0 == "/" ? nil : GraphLayout.parent(of: $0) }.reversed()
        HStack(spacing: 6) {
            ForEach(Array(steps), id: \.self) { step in
                let name = step == "/" ? "Весь сайт" : step
                if step == root {
                    Text(name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                } else {
                    Button(name) { onOpen(step) }.buttonStyle(.plain).foregroundStyle(Color.accentColor).lineLimit(1)
                        .help(step == "/" ? "Вернуться к графу всего сайта" : "Открыть раздел \(step)")
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }
}

/// Шкала веса – одна на приложение: граф, таблица страниц, инспектор и CSV (P-706-8).
struct WeightScalePicker: View {
    @AppStorage("weightScale") private var scale = WeightScale.average

    var body: some View {
        Picker("Вес", selection: $scale) {
            ForEach(WeightScale.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .help("Шкала веса на графе, в таблице страниц, инспекторе и CSV. Порядок страниц от неё не зависит")
    }
}

/// Какие ссылки выбранной страницы показывать; взаимные видны всегда.
enum LinkDirection { case all, incoming, outgoing }

enum LinkColor {
    static let incoming = Color.blue
    static let outgoing = Color.orange
    static let mutual = Color.purple
    static let all = [incoming, outgoing, mutual]
}

/// Сам граф: холст с карточкой страницы и строка разделов. Отдельно от вкладки, чтобы снимать его в PNG без окна (`--render-graph`).
struct GraphPicture: View {
    let snapshot: GraphSnapshot
    let origin: String
    let weightScale: WeightScale
    let collapsed: Set<String>
    @Binding var selection: Int32?
    var onToggleSection: (String) -> Void = { _ in }
    var onOpenSection: (String) -> Void = { _ in }
    var onMove: (Int32, SIMD2<Double>) -> Void = { _, _ in }
    /// Картинка связей для снимка `--render-graph`: там фоновые задачи не запускаются.
    var initialRaster: EdgeRaster?
    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var drag: Drag?
    @GestureState private var pinch: CGFloat = 1
    @State private var hovered: Int32?
    /// Узел под мышью, на котором она задержалась: его ссылки показываются вместо ссылок выбранной страницы.
    @State private var hoverLinks: Int32?
    @State private var direction = LinkDirection.all
    /// Свёрнутый раздел, выбранный щелчком. Отдельно от `selection`: там id страницы, его читает инспектор.
    @State private var group: Int32?
    /// Размер карточки выбранной страницы: узлы под ней на мышь не отзываются.
    @State private var cardSize = CGSize.zero
    /// Раздел, выделенный в легенде: остальные бледнеют.
    @State private var focusSection: Int?
    @State private var raster: EdgeRaster?
    @State private var scroll = ScrollPan()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    /// Перетаскивание: узла, если он был под мышью в начале, иначе всего графа.
    private struct Drag {
        var node: Int32?
        var translation: CGSize = .zero
    }

    static let zoomRange: ClosedRange<CGFloat> = 0.3...8
    /// Дальше от центра узел не утащить: картинка связей покрывает весь граф и растянулась бы.
    static let moveLimit = 2.5

    static let cardInset: CGFloat = 8

    /// Цвета разделов. Синий, оранжевый и фиолетовый заняты направлением ссылок (`LinkColor`). Расчёт 2026-12-20
    /// (OKLab, модель Мачадо): любые два цвета, и со ссылками тоже, различаются на 15 и больше, при дальтонизме – от 6;
    /// чёрный текст на каждом – от 4,5:1.
    static let palette: [Color] = [0x0FBD59, 0xF470C9, 0xB7D34E, 0x65D0C4, 0xDC4264, 0xF4B6ED, 0x7A8201].map { (c: Int) in
        Color(red: Double(c >> 16 & 255) / 255, green: Double(c >> 8 & 255) / 255, blue: Double(c & 255) / 255)
    }
    static func color(_ section: Int) -> Color { section >= 0 && section < palette.count ? palette[section] : .gray }

    /// Выбранная страница или свёрнутый раздел. Раздел развернули – его узла больше нет.
    private var picked: Int32? { group.flatMap { id in snapshot.nodes.contains { $0.pageId == id } ? id : nil } ?? selection }
    private var linksOf: Int32? { drag?.node ?? hoverLinks ?? picked }

    private func pick(_ id: Int32?) {
        group = nil
        selection = id
    }


    /// Раздел, в круг которого попала точка.
    private func island(_ loc: CGPoint, _ g: (center: CGPoint, scale: CGFloat)) -> Int? {
        snapshot.clusters.first { c in
            !c.isSub && hypot(g.center.x + c.x * g.scale - loc.x, g.center.y + c.y * g.scale - loc.y) <= c.radius * g.scale
        }?.section
    }

    var body: some View {
        VStack(spacing: 0) {
            canvas
                .overlay(alignment: .topLeading) { card.padding(Self.cardInset) }
                .overlay(alignment: .bottomTrailing) { zoomButtons.padding(8) }
            Divider()
            GraphLegend(snapshot: snapshot, focus: focusSection, collapsed: collapsed,
                        onFocus: { i in focusSection = focusSection == i ? nil : i }, onToggle: onToggleSection)
                .equatable()
        }
        .onChange(of: selection) { _, new in if new != nil { group = nil } }
        // Выделенный раздел и свёрнутая группа помнятся по месту в легенде: порядок изменился – они уже не те.
        .onChange(of: snapshot.sections) { (focusSection, group) = (nil, nil) }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Масштаб без текущего жеста: по нему рисуется картинка связей.
    private func baseScale(_ size: CGSize) -> CGFloat { Self.fit(size, snapshot) * zoom }

    /// Точек на единицу раскладки, при которых граф целиком помещается в окно.
    static func fit(_ size: CGSize, _ s: GraphSnapshot) -> CGFloat { min(size.width / s.halfWidth, size.height) / 2 * 0.95 }

    /// Центр раскладки и точек на единицу. Масштаб – вокруг центра окна: сдвиг растёт вместе с ним.
    private func geometry(_ size: CGSize) -> (center: CGPoint, scale: CGFloat) {
        let pan = drag.map { $0.node == nil ? $0.translation : .zero } ?? .zero
        return (CGPoint(x: size.width / 2 + offset.width * pinch + pan.width, y: size.height / 2 + offset.height * pinch + pan.height),
                baseScale(size) * pinch)
    }

    /// То же без перетаскивания: по нему ищется узел, с которого оно началось.
    private func restGeometry(_ size: CGSize) -> (center: CGPoint, scale: CGFloat) {
        (CGPoint(x: size.width / 2 + offset.width, y: size.height / 2 + offset.height), baseScale(size))
    }

    private func setZoom(_ z: CGFloat) {
        let new = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, z))
        offset.width *= new / zoom
        offset.height *= new / zoom
        zoom = new
    }

    private func position(_ node: Int32, _ translation: CGSize, _ scale: CGFloat) -> SIMD2<Double>? {
        guard let n = snapshot.nodes.first(where: { $0.pageId == node }) else { return nil }
        let p = SIMD2(n.x + translation.width / scale, n.y + translation.height / scale)
        return p.clamped(lowerBound: SIMD2(repeating: -Self.moveLimit), upperBound: SIMD2(repeating: Self.moveLimit))
    }

    private var canvas: some View {
        GeometryReader { geo in
            let g = geometry(geo.size), rest = restGeometry(geo.size)
            let key = rasterKey(EdgeRaster.Key(snapshot: snapshot, scale: EdgeRaster.quantize(baseScale(geo.size)), dark: colorScheme == .dark))
            GraphDrawing(snapshot: snapshot, raster: raster ?? initialRaster, selection: picked, linksOf: linksOf, direction: direction,
                         focusSection: focusSection, center: g.center, scale: g.scale, origin: origin, weightScale: weightScale,
                         moving: drag.flatMap { d in d.node.flatMap { id in position(id, d.translation, rest.scale).map { .init(node: id, at: $0) } } })
                .equatable()
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 3).updating($drag) { v, s, _ in
                    if s == nil { s = Drag(node: nearest(v.startLocation, rest)) }
                    s?.translation = v.translation
                }.onEnded { v in
                    if let id = nearest(v.startLocation, rest) {
                        if let at = position(id, v.translation, rest.scale) { onMove(id, at) }
                    } else {
                        offset.width += v.translation.width
                        offset.height += v.translation.height
                    }
                })
                .simultaneousGesture(MagnifyGesture().updating($pinch) { v, s, _ in
                    s = min(Self.zoomRange.upperBound / zoom, max(Self.zoomRange.lowerBound / zoom, v.magnification))
                }.onEnded { v in setZoom(zoom * v.magnification) })
                .task(id: key) { if let key { await rasterize(key) } }
                // Узел потащили: картинка связей – без его связей, их рисует сам кадр.
                .onChange(of: drag?.node) { _, node in
                    if let node, let key, !snapshot.isDense { raster = EdgeRaster.render(snapshot, key: key.skipping(node), pixelsPerPoint: displayScale) }
                }
                .task(id: hovered) {
                    // Пауза: пока мышь летит через плотный граф, связи не мелькают.
                    if hovered != nil { try? await Task.sleep(for: .milliseconds(150)) }
                    if !Task.isCancelled { hoverLinks = hovered }
                }
                .onTapGesture(coordinateSpace: .local) { loc in
                    // Отдельный жест на два щелчка задержал бы одиночный.
                    let twice = NSApp.currentEvent?.clickCount == 2
                    guard let id = nearest(loc, g), let n = snapshot.nodes.first(where: { $0.pageId == id }) else {
                        if twice, let i = island(loc, g), let name = snapshot.opened(i) { onOpenSection(name) } else { pick(nil) }
                        return
                    }
                    if twice { if let name = snapshot.section(toOpen: n) { onOpenSection(name) } } else if n.isGroup { group = id } else { pick(id) }
                }
                .onContinuousHover { phase in
                    if case .active(let loc) = phase {
                        let covered = picked != nil && CGRect(origin: CGPoint(x: Self.cardInset, y: Self.cardInset), size: cardSize).contains(loc)
                        hovered = covered ? nil : nearest(loc, g)
                        scroll.start { d in
                            offset.width += d.width
                            offset.height += d.height
                            hovered = nil
                        }
                    } else {
                        hovered = nil
                        scroll.stop()
                    }
                }
                .onDisappear { scroll.stop() }
                .accessibilityElement()
                .accessibilityLabel("Граф перелинковки: страниц \(snapshot.nodes.count), связей \(snapshot.edges.count)")
                .accessibilityHint("Те же страницы – в таблице «Страницы», колонка «Вес»")
        }
        .frame(minWidth: 320, minHeight: 200)
        .background(Color(nsColor: .textBackgroundColor))
        .clipped()
    }

    /// Картинка связей под новый вид графа или масштаб. При смене масштаба – пауза 0,1 с: пока тянут край окна
    /// или жмут «+», масштаб меняется много раз подряд, рисуем один раз по последнему, а до того кадр
    /// растягивает прежнюю картинку. Новый вид рисуется сразу: старая картинка к нему не подходит.
    private func rasterize(_ key: EdgeRaster.Key) async {
        if raster?.key == key { return }
        if let old = raster?.key, old.snapshot == key.snapshot, old.only == key.only, old.direction == key.direction { try? await Task.sleep(for: .milliseconds(100)) }
        guard !Task.isCancelled else { return }
        raster = EdgeRaster.render(snapshot, key: key, pixelsPerPoint: displayScale)
    }

    /// Что готовить заранее: все связи, а на плотном графе – ссылки одной страницы, если их тысячи.
    private func rasterKey(_ all: EdgeRaster.Key) -> EdgeRaster.Key? {
        guard snapshot.isDense else { return all }
        guard let id = linksOf, let i = snapshot.nodes.firstIndex(where: { $0.pageId == id }), snapshot.links(of: i).count > GraphDrawing.directLinks else { return nil }
        var key = all
        (key.only, key.direction) = (id, direction)
        return key
    }

    private func nearest(_ loc: CGPoint, _ g: (center: CGPoint, scale: CGFloat)) -> Int32? {
        var best: (Int32, CGFloat)?
        for n in snapshot.nodes {
            let c = GraphDrawing.point(n, center: g.center, scale: g.scale)
            let d = hypot(c.x - loc.x, c.y - loc.y)
            if d <= GraphDrawing.radius(n, scale: g.scale) + 4, d < (best?.1 ?? .infinity) { best = (n.pageId, d) }
        }
        return best?.0
    }

    @ViewBuilder private var card: some View {
        if let id = hovered ?? drag?.node ?? picked, snapshot.nodes.contains(where: { $0.pageId == id }) {
            let isPicked = id == picked
            GraphCard(snapshot: snapshot, node: id, weightScale: weightScale, origin: origin, direction: direction, isPicked: isPicked,
                      onDirection: { d in direction = direction == d ? .all : d }, onToggle: onToggleSection, onOpen: onOpenSection, onClose: { pick(nil) })
                .equatable()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { if isPicked { cardSize = $0 } }
                .id(isPicked)
                // Карточка страницы под мышью щелчков не берёт: иначе она закрыла бы узел, который показывает.
                .allowsHitTesting(isPicked)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                if picked != nil { Text("Выбранной страницы нет на графе.").foregroundStyle(.primary) }
                Text("Размер круга – вес страницы.")
                Text("Щелчок по странице – её ссылки, двойной – её раздел.")
                if snapshot.isDense { Text("Линии – ссылки между разделами: толще – больше.") }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .cardStyle()
            .allowsHitTesting(false)
        }
    }

    private var zoomButtons: some View {
        HStack(spacing: 4) {
            Button { setZoom(zoom / 1.4) } label: { Image(systemName: "minus.magnifyingglass") }
                .help("Уменьшить (или свести пальцы на трекпаде)")
            Button { zoom = 1; offset = .zero } label: { Image(systemName: "arrow.up.left.and.down.right.magnifyingglass") }
                .help("Вписать граф в окно")
            Button { setZoom(zoom * 1.4) } label: { Image(systemName: "plus.magnifyingglass") }
                .help("Увеличить (или развести пальцы на трекпаде)")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

/// Сдвиг двумя пальцами по трекпаду (P-706-5). Жеста прокрутки в SwiftUI нет, а NSView поверх холста забрал бы
/// щелчки и наведение, поэтому события прокрутки берутся монитором, пока мышь над холстом.
/// Колесо обычной мыши не трогаем: у него нет точного сдвига.
@MainActor
final class ScrollPan {
    private var monitor: Any?

    func start(_ pan: @escaping @MainActor (CGSize) -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard event.hasPreciseScrollingDeltas else { return event }
            let d = CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY)
            MainActor.assumeIsolated { pan(d) }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// Карточка страницы или свёрнутого раздела на графе: вес, место и ссылки. Отдельное вью со сравнением: число ссылок
/// считается по всем связям, и при перетаскивании узла оно не пересчитывается каждый кадр.
private struct GraphCard: View, Equatable {
    let snapshot: GraphSnapshot
    let node: Int32
    let weightScale: WeightScale
    let origin: String
    let direction: LinkDirection
    /// Выбрана щелчком: есть кнопка закрытия и выбор направления ссылок. Иначе узел просто под мышью.
    let isPicked: Bool
    let onDirection: (LinkDirection) -> Void
    let onToggle: (String) -> Void
    let onOpen: (String) -> Void
    let onClose: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.snapshot.id == b.snapshot.id && a.node == b.node && a.weightScale == b.weightScale && a.origin == b.origin
            && a.direction == b.direction && a.isPicked == b.isPicked
    }

    var body: some View {
        if let i = snapshot.nodes.firstIndex(where: { $0.pageId == node }) {
            let n = snapshot.nodes[i], c = snapshot.linkCounts(of: i)
            let weight = "Вес \(weightScale.text(n.weight, pages: snapshot.total))"
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(n.isGroup ? (n.section < 0 ? "Прочие страницы" : "Раздел \(n.url)") : URLNormalizer.pathDisplay(n.url, origin: origin))
                        .font(.callout).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(n.url)
                    if isPicked {
                        Button(action: onClose) { Image(systemName: "xmark").imageScale(.small).frame(width: 16, height: 16).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help("Снять выделение")
                            .accessibilityLabel("Снять выделение")
                    }
                }
                // verbatim: иначе число страниц делится на разряды по языку системы – «5.035».
                Text(verbatim: n.isGroup ? "\(weight) · \(n.members) стр. на графе"
                    : "\(weight) · место \(n.rank) из \(snapshot.total) · глубина \(n.depth.map(String.init) ?? "–")")
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    link("Входящие", c.incoming, LinkColor.incoming, "arrow.down.left", .incoming)
                    link("Исходящие", c.outgoing, LinkColor.outgoing, "arrow.up.right", .outgoing)
                    link("Взаимные", c.mutual, LinkColor.mutual, "arrow.left.arrow.right", nil)
                }
                if isPicked {
                    HStack(spacing: 12) {
                        if n.isGroup { Button("Развернуть") { onToggle(n.url) } }
                        if let name = snapshot.section(toOpen: n) { Button("Открыть \(name)") { onOpen(name) }.lineLimit(1).truncationMode(.middle) }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
            }
            .font(.caption)
            .cardStyle()
            .frame(maxWidth: 420, alignment: .leading)
        }
    }

    @ViewBuilder private func link(_ name: String, _ count: Int, _ color: Color, _ symbol: String, _ d: LinkDirection?) -> some View {
        let label = HStack(spacing: 3) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(verbatim: "\(name) \(count)").fontWeight(d != nil && d == direction ? .semibold : .regular).monospacedDigit()
        }
        .fixedSize()
        if let d {
            Button { onDirection(d) } label: { label.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help(direction == d ? "Показать все ссылки" : "Показать только \(name.lowercased()) и взаимные. Считаются ссылки между страницами на графе")
        } else {
            label.help("Страницы ссылаются друг на друга")
        }
    }
}

private extension View {
    /// Подложка карточки на графе. Непрозрачная: под ней узлы и связи.
    func cardStyle() -> some View {
        padding(.horizontal, 10).padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

private extension GraphSnapshot {
    /// Разделы в порядке легенды, «прочие» (-1) – последними.
    var legend: [Int] { Array(sections.indices) + (sectionPages[-1] == nil ? [] : [-1]) }

    /// Остров, который можно открыть отдельным графом. «Прочие» – не раздел.
    func opened(_ section: Int) -> String? { section < 0 || sectionName(section) == root ? nil : sectionName(section) }
}

/// Строка разделов под графом: цвет, название, страниц на графе. Не поместились – в меню «Ещё». Отдельное вью
/// со сравнением: при движении мыши и перетаскивании не пересобирается. Без ScrollView: ImageRenderer его не рисует.
private struct GraphLegend: View, Equatable {
    let snapshot: GraphSnapshot
    let focus: Int?
    let collapsed: Set<String>
    let onFocus: (Int) -> Void
    let onToggle: (String) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.snapshot.id == b.snapshot.id && a.focus == b.focus && a.collapsed == b.collapsed
    }

    var body: some View {
        let all = snapshot.legend
        ViewThatFits(in: .horizontal) {
            ForEach(Array((0...all.count).reversed()), id: \.self) { n in
                HStack(spacing: 14) {
                    ForEach(all.prefix(n), id: \.self) { item($0) }
                    if n < all.count { more(Array(all.dropFirst(n))) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private func item(_ i: Int) -> some View {
        let name = snapshot.sectionName(i), pages = snapshot.sectionPages[i, default: 0], isCollapsed = collapsed.contains(name)
        return HStack(spacing: 2) {
            Button { onFocus(i) } label: {
                HStack(spacing: 4) {
                    Circle().fill(GraphPicture.color(i)).frame(width: 9, height: 9)
                    Text(name.count > 24 ? "\(name.prefix(12))…\(name.suffix(11))" : name).fontWeight(focus == i ? .semibold : .regular)
                    Text(verbatim: "\(pages)").foregroundStyle(.secondary).monospacedDigit()
                }
                .fixedSize()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(focus == i ? "Показать все разделы" : "Выделить раздел \(name), страниц на графе: \(pages)")
            .accessibilityLabel("Раздел \(name), страниц: \(pages)")
            .accessibilityAddTraits(focus == i ? .isSelected : [])
            if pages > 1 {
                Button { onToggle(name) } label: {
                    Image(systemName: isCollapsed ? "plus.square" : "minus.square").foregroundStyle(.secondary)
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isCollapsed ? "Развернуть раздел \(name)" : "Свернуть раздел \(name) в один круг")
                .accessibilityLabel(isCollapsed ? "Развернуть раздел \(name)" : "Свернуть раздел \(name)")
            }
        }
    }

    private func more(_ rest: [Int]) -> some View {
        Menu("Ещё \(rest.count)") {
            ForEach(rest, id: \.self) { i in
                Toggle("\(snapshot.sectionName(i)) · \(snapshot.sectionPages[i, default: 0]) стр.",
                       isOn: Binding(get: { focus == i }, set: { _ in onFocus(i) }))
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Остальные разделы")
    }
}

// MARK: - Панель: подсказки и тип структуры (P-706-3, P-706-7)

enum InsightTab: String { case advice, structure }

/// Содержимое правой панели. Без ScrollView: его добавляет вкладка, а снимок `--render-graph` обходится без него.
struct InsightContent: View {
    let tab: InsightTab
    let insight: LinkInsight
    let sitemapLoaded: Bool
    let weightScale: WeightScale
    let graphPages: Int
    let origin: String
    @Binding var selection: Int32?
    @State private var expanded: Set<String> = []

    static let width: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch tab {
            case .advice: advice
            case .structure: structure
            }
            Text("Тип и пороги – рабочие ориентиры, а не правила поисковиков.").font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(width: Self.width, alignment: .topLeading)
    }

    @ViewBuilder private var advice: some View {
        ForEach(LinkAdvice.Group.allCases, id: \.self) { group in
            let items = insight.advice.filter { $0.group == group }
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(group.title).font(.caption).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                    ForEach(items) { item($0) }
                }
            }
        }
        if insight.advice.isEmpty { Text("Проблем не найдено.").font(.callout) }
        if !sitemapLoaded { Text("Сироты: нет данных, sitemap не загружен.").font(.caption).foregroundStyle(.secondary) }
    }

    private var structure: some View {
        let s = insight.structure
        return VStack(alignment: .leading, spacing: 8) {
            Text(s.title).font(.headline)
            Text(s.kind?.explanation ?? s.reason).font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) { ForEach(s.facts, id: \.self) { Text($0).font(.callout) } }
            if !s.key.isEmpty { pages("key", s.key, total: s.key.count) { Text(s.keyTitle).font(.callout) } }
            if s.oddCount > 0 { pages("odd", s.odd, total: s.oddCount) { Text("\(s.oddTitle): \(s.oddCount)").font(.callout) } }
        }
    }

    private func item(_ a: LinkAdvice) -> some View {
        pages(a.id, a.pages, total: a.total) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(a.title).fontWeight(.medium)
                    Image(systemName: "info.circle").imageScale(.small).foregroundStyle(.secondary).help(a.detail).accessibilityHidden(true)
                    Spacer(minLength: 4)
                    Text(a.value).monospacedDigit().fixedSize()
                }
                .font(.callout)
                Text(a.fix).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(a.detail)
        }
    }

    /// Строка, которая раскрывает список страниц.
    @ViewBuilder private func pages(_ id: String, _ list: [PageNote], total: Int, @ViewBuilder label: () -> some View) -> some View {
        let isOpen = expanded.contains(id), label = label()
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if isOpen { expanded.remove(id) } else { expanded.insert(id) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right").font(.caption).foregroundStyle(.secondary).frame(width: 12)
                    label.multilineTextAlignment(.leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOpen ? "Скрыть список страниц" : "Показать список страниц")
            if isOpen {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(list) { p in row(p) }
                    if total > list.count { Text(verbatim: "и ещё \(total - list.count)").font(.caption).foregroundStyle(.secondary) }
                }
                .padding(.leading, 16)
            }
        }
    }

    private func row(_ p: PageNote) -> some View {
        Button { selection = p.pageId } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(URLNormalizer.pathDisplay(p.url, origin: origin)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(p.pageId == selection ? Color.accentColor : .primary)
                    Spacer(minLength: 0)
                    if let w = p.weight { Text(weightScale.text(w, pages: graphPages)).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
                }
                Text(p.note).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
            .font(.caption)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(p.url)\nОткрыть в инспекторе")
    }
}

// MARK: - Холст

/// Связи графа или тысячи ссылок одной страницы (`only`), нарисованные заранее в картинку (P-18: от 30 кадров в секунду, цель – 60). Обводка 77 тысяч
/// отрезков на 1000 узлах `/gen/` занимает 16–19 мс – целый кадр, поэтому в кадре картинка только сдвигается
/// и растягивается, а заново рисуется после смены вида графа, масштаба или темы. Рисует SwiftUI (ImageRenderer):
/// CoreGraphics в фоне обводит тот же путь за 250 мс (замер 2026-12-17).
struct EdgeRaster {
    let image: CGImage
    let key: Key
    /// Сторона квадрата раскладки на картинке: с узлами, которые утащили за [-1, 1].
    let extent: CGFloat

    struct Key: Hashable, Sendable {
        var snapshot: UUID
        var layout: UUID
        /// Точек экрана на единицу раскладки, ступенями по 5 %: на мелком изменении окна картинка не перерисовывается.
        var scale: CGFloat
        var dark: Bool
        /// Узел, чьих связей на картинке нет: его тащат, и связи рисует кадр.
        var skipped: Int32?
        /// Плотный граф: на картинке ссылки только этой страницы, в нужном направлении.
        var only: Int32?
        var direction = LinkDirection.all

        init(snapshot: GraphSnapshot, scale: CGFloat, dark: Bool) {
            (self.snapshot, layout, self.scale, self.dark) = (snapshot.id, snapshot.layoutId, scale, dark)
        }

        func skipping(_ node: Int32) -> Key {
            var k = self
            k.skipped = node
            return k
        }
    }

    /// Предел стороны картинки в пикселях (16 МБ): так картинка рисуется не дольше кадра на 30 кадров в секунду.
    /// При увеличении больше примерно ×1,4 связи (кроме связей выбранной страницы) мягче, узлы и подписи – чёткие.
    static let maxSide: CGFloat = 2048

    static func quantize(_ scale: CGFloat) -> CGFloat { pow(1.05, (log(max(scale, 1)) / log(1.05)).rounded()) }

    static func color(dark: Bool) -> Color { dark ? .white.opacity(0.08) : .black.opacity(0.07) }

    /// Связь между разделами склеена из многих: толщина и яркость – по их числу.
    static func groupWidth(_ count: Int32) -> CGFloat { 1 + CGFloat(log2(Double(count)).rounded()) * 0.5 }

    @MainActor static func render(_ s: GraphSnapshot, key: Key, pixelsPerPoint: CGFloat) -> EdgeRaster? {
        let far = s.nodes.reduce(1) { max($0, abs($1.x), abs($1.y)) }
        let extent = 2 * (far + 0.05), side = extent * key.scale
        let skipped = key.skipped.flatMap { id in s.nodes.firstIndex { $0.pageId == id } }
        let only = key.only.flatMap { id in s.nodes.firstIndex { $0.pageId == id } }
        let canvas = Canvas { ctx, _ in
            if let only {
                let center = CGPoint(x: side / 2, y: side / 2)
                let lines = GraphDrawing.lines(of: only, s, key.direction) { GraphDrawing.point(s.nodes[$0], center: center, scale: key.scale) }
                GraphDrawing.stroke(lines, &ctx)
                return
            }
            var path = Path(), groups: [CGFloat: Path] = [:]
            for e in s.edges {
                let i = Int(e.a), j = Int(e.b)
                if i == skipped || j == skipped { continue }
                let a = s.nodes[i], b = s.nodes[j]
                let from = CGPoint(x: side / 2 + a.x * key.scale, y: side / 2 + a.y * key.scale)
                let to = CGPoint(x: side / 2 + b.x * key.scale, y: side / 2 + b.y * key.scale)
                if e.count > 1 {
                    groups[groupWidth(e.count), default: Path()].move(to: from)
                    groups[groupWidth(e.count), default: Path()].addLine(to: to)
                } else {
                    path.move(to: from)
                    path.addLine(to: to)
                }
            }
            ctx.stroke(path, with: .color(color(dark: key.dark)), lineWidth: 0.5)
            for (width, p) in groups { ctx.stroke(p, with: .color(.gray.opacity(0.3)), lineWidth: width) }
        }
        .frame(width: side, height: side)
        let r = ImageRenderer(content: canvas)
        r.scale = min(pixelsPerPoint, maxSide / side)
        return r.cgImage.map { EdgeRaster(image: $0, key: key, extent: extent) }
    }
}

/// Холст графа. Отдельное вью со сравнением: при движении мыши меняется только подсказка, холст
/// не перерисовывается. Кадр: готовая картинка связей, ссылки одной страницы, узлы – одной заливкой на цвет,
/// вес в тех узлах, где он помещается.
struct GraphDrawing: View, Equatable {
    struct Moving: Equatable {
        var node: Int32
        var at: SIMD2<Double>
    }

    let snapshot: GraphSnapshot
    let raster: EdgeRaster?
    let selection: Int32?
    let linksOf: Int32?
    let direction: LinkDirection
    let focusSection: Int?
    let center: CGPoint
    let scale: CGFloat
    let origin: String
    let weightScale: WeightScale
    let moving: Moving?

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.snapshot.id == b.snapshot.id && a.raster?.key == b.raster?.key && a.selection == b.selection && a.linksOf == b.linksOf
            && a.direction == b.direction && a.focusSection == b.focusSection && a.center == b.center && a.scale == b.scale
            && a.origin == b.origin && a.weightScale == b.weightScale && a.moving == b.moving
    }

    /// Чисел в узлах за кадр: при увеличении они нужны у видимых, а не у всей тысячи.
    static let maxWeights = 400
    static let minFont: CGFloat = 7
    /// Ссылок у страницы больше – на плотном графе их линии берутся с картинки (`EdgeRaster`), а не рисуются каждый кадр.
    static let directLinks = 1500
    /// Кругов в одной заливке. Замер 2026-12-20 на 20 000 узлов: 200 – 29 мс, 2 000 – 33 мс, все сразу – 42 мс.
    static let portion = 200

    /// При увеличении узлы растут медленнее расстояний: расходятся, и вес помещается в более мелкие. При уменьшении –
    /// вместе с расстояниями, иначе они налезли бы друг на друга.
    static func radius(_ n: GraphSnapshot.Node, scale: CGFloat) -> CGFloat {
        let k = scale / GraphLayout.referenceScale
        return max(1.5, n.radius * min(3, k < 1 ? k : k.squareRoot()))
    }

    static func point(_ n: GraphSnapshot.Node, center: CGPoint, scale: CGFloat) -> CGPoint {
        CGPoint(x: center.x + CGFloat(n.x) * scale, y: center.y + CGFloat(n.y) * scale)
    }

    private func isDimmed(_ section: Int) -> Bool { focusSection.map { $0 != section } ?? false }
    private func dimmed(_ n: GraphSnapshot.Node) -> Bool { isDimmed(n.section) }

    var body: some View {
        Canvas { ctx, size in
            var nodes = snapshot.nodes
            if let moving, let i = nodes.firstIndex(where: { $0.pageId == moving.node }) { (nodes[i].x, nodes[i].y) = (moving.at.x, moving.at.y) }
            let points = nodes.map { Self.point($0, center: center, scale: scale) }
            let radii = nodes.map { Self.radius($0, scale: scale) }
            func circle(_ i: Int, _ extra: CGFloat = 0) -> CGRect {
                let r = radii[i] + extra
                return CGRect(x: points[i].x - r, y: points[i].y - r, width: 2 * r, height: 2 * r)
            }
            if snapshot.isDense { drawBundles(&ctx, nodes, points, radii) }
            drawClusters(&ctx)
            if let r = raster, r.key.layout == snapshot.layoutId, (r.key.only != nil) == snapshot.isDense, r.key.only == nil || isReady(r.key) {
                let side = r.extent * scale
                ctx.draw(Image(decorative: r.image, scale: 1), in: CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side))
                // Связей этого узла на картинке нет: его тащат или только что отпустили.
                if let id = r.key.skipped, let i = nodes.firstIndex(where: { $0.pageId == id }) {
                    var own = Path()
                    for e in snapshot.links(of: i) {
                        own.move(to: points[Int(e.a)])
                        own.addLine(to: points[Int(e.b)])
                    }
                    ctx.stroke(own, with: .color(EdgeRaster.color(dark: r.key.dark)), lineWidth: 0.5)
                }
            }
            if let id = linksOf, let i = nodes.firstIndex(where: { $0.pageId == id }) {
                // Тысячи линий – с картинки; пока она готовится, их нет. Утащенная страница тянет свои ссылки за собой.
                if !snapshot.isDense || moving?.node == id || snapshot.links(of: i).count <= Self.directLinks {
                    Self.stroke(Self.lines(of: i, snapshot, direction) { points[$0] }, &ctx)
                }
                drawArrows(of: i, &ctx, points, radii, CGRect(origin: .zero, size: size))
            }
            // Что за краем окна, в заливку не идёт: при увеличении это почти все узлы.
            let bounds = CGRect(origin: .zero, size: size), inside = nodes.indices.map { circle($0).intersects(bounds) }

            // Узлы – порциями по разделам: разделы по убыванию веса, мелкие разделы поверх крупных. Порция, а не вся заливка
            // раздела: цена фигуры растёт быстрее числа кругов в ней.
            var bySection: [Int: [Int]] = [:]
            for (i, n) in nodes.enumerated() where inside[i] { bySection[n.section, default: []].append(i) }
            let order = bySection.keys.sorted { ($0 < 0 ? Int.max : $0) < ($1 < 0 ? Int.max : $1) }
            for section in order.filter({ isDimmed($0) }) + order.filter({ !isDimmed($0) }) {
                let color = GraphPicture.color(section).opacity(isDimmed(section) ? 0.15 : 0.85), members = bySection[section]!
                for start in stride(from: 0, to: members.count, by: Self.portion) {
                    var path = Path()
                    for i in members[start..<min(start + Self.portion, members.count)] { path.addEllipse(in: circle(i)) }
                    ctx.fill(path, with: .color(color))
                }
            }
            // Свёрнутый раздел – двойной круг.
            for (i, n) in nodes.enumerated() where n.isGroup {
                ctx.stroke(Path(ellipseIn: circle(i, 3)), with: .color(GraphPicture.color(n.section).opacity(dimmed(n) ? 0.15 : 0.85)), lineWidth: 1.5)
            }
            if let sel = selection, let i = nodes.firstIndex(where: { $0.pageId == sel }) {
                // У свёрнутого раздела своё кольцо – выделение снаружи него.
                ctx.stroke(Path(ellipseIn: circle(i, nodes[i].isGroup ? 6 : 3)), with: .color(.primary), lineWidth: 2)
            }
            let visible = nodes.indices.filter { inside[$0] && !dimmed(nodes[$0]) }
            drawWeights(visible, &ctx, nodes, points, radii)
            drawLabels(visible, &ctx, nodes, points, radii)
            drawBundleCounts(&ctx, nodes, points)
        }
    }

    private func circle(_ c: GraphSnapshot.Cluster) -> CGRect {
        let r = c.radius * scale
        return CGRect(x: center.x + c.x * scale - r, y: center.y + c.y * scale - r, width: 2 * r, height: 2 * r)
    }

    /// Общие линии между разделами вместо сотен тысяч связей: толщина – по числу ссылок. У раздела, выделенного в легенде, –
    /// ещё и само число.
    private func drawBundles(_ ctx: inout GraphicsContext, _ nodes: [GraphSnapshot.Node], _ points: [CGPoint], _ radii: [CGFloat]) {
        guard let most = snapshot.bundles.map(\.count).max() else { return }
        var ends: [Int: CGPoint] = [:]
        for c in snapshot.clusters where !c.isSub { ends[c.section] = CGPoint(x: center.x + c.x * scale, y: center.y + c.y * scale) }
        for (i, n) in nodes.enumerated() where n.isGroup { ends[n.section] = points[i] }
        for b in snapshot.bundles {
            guard let from = ends[b.a], let to = ends[b.b] else { continue }
            let own = focusSection.map { $0 == b.a || $0 == b.b } ?? (linksOf == nil)
            var line = Path()
            line.move(to: from)
            line.addLine(to: to)
            ctx.stroke(line, with: .color(.gray.opacity(own ? 0.35 : 0.1)), style: StrokeStyle(lineWidth: max(1, 18 * (Double(b.count) / Double(most)).squareRoot()), lineCap: .round))
        }
    }

    /// Числа ссылок на общих линиях раздела, выделенного в легенде, – поверх узлов.
    private func drawBundleCounts(_ ctx: inout GraphicsContext, _ nodes: [GraphSnapshot.Node], _ points: [CGPoint]) {
        guard snapshot.isDense, let focusSection else { return }
        var ends: [Int: CGPoint] = [:]
        for c in snapshot.clusters where !c.isSub { ends[c.section] = CGPoint(x: center.x + c.x * scale, y: center.y + c.y * scale) }
        for (i, n) in nodes.enumerated() where n.isGroup { ends[n.section] = points[i] }
        for b in snapshot.bundles where b.a == focusSection || b.b == focusSection {
            // Ближе к другому разделу: у самого выделенного числа сошлись бы в одной точке.
            guard let own = ends[focusSection], let other = ends[b.a == focusSection ? b.b : b.a] else { continue }
            let at = CGPoint(x: own.x + (other.x - own.x) * 0.7, y: own.y + (other.y - own.y) * 0.7)
            caption(Text(verbatim: "\(b.count) ссыл.").font(.caption).fontWeight(.semibold), at: at, &ctx)
        }
    }

    /// Подпись на подложке цвета холста.
    private func caption(_ text: Text, at: CGPoint, _ ctx: inout GraphicsContext) {
        let label = ctx.resolve(text.foregroundStyle(.primary)), size = label.measure(in: CGSize(width: 400, height: 40))
        let box = CGRect(x: at.x - size.width / 2 - 4, y: at.y - size.height / 2, width: size.width + 8, height: size.height)
        ctx.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(Color(nsColor: .textBackgroundColor).opacity(0.85)))
        ctx.draw(label, at: at)
    }

    /// Острова: раздел – подложка его цвета, подраздел – тонкий круг внутри.
    private func drawClusters(_ ctx: inout GraphicsContext) {
        for c in snapshot.clusters {
            let path = Path(ellipseIn: circle(c)), color = GraphPicture.color(c.section), k = focusSection.map { $0 != c.section } ?? false ? 0.3 : 1
            if !c.isSub { ctx.fill(path, with: .color(color.opacity(0.1 * k))) }
            ctx.stroke(path, with: .color(color.opacity((c.isSub ? 0.45 : 0.7) * k)), lineWidth: c.isSub ? 0.75 : 1)
        }
    }

    /// Картинка ссылок – именно этой страницы и этого вида графа.
    private func isReady(_ key: EdgeRaster.Key) -> Bool {
        key.snapshot == snapshot.id && key.only == linksOf && key.direction == direction && moving?.node != linksOf
    }

    /// Линии ссылок одной страницы по цветам: входящие, исходящие, взаимные.
    static func lines(of i: Int, _ s: GraphSnapshot, _ direction: LinkDirection, at: (Int) -> CGPoint) -> (paths: [Path], count: Int) {
        var paths = [Path(), Path(), Path()], count = 0
        let from = at(i)
        for e in s.links(of: i) {
            guard let (j, kind) = end(of: e, from: i, direction) else { continue }
            paths[kind].move(to: from)
            paths[kind].addLine(to: at(j))
            count += 1
        }
        return (paths, count)
    }

    /// Второй конец связи и её вид: 0 – входящая, 1 – исходящая, 2 – взаимная. nil – такое направление скрыто.
    private static func end(of e: GraphSnapshot.Edge, from i: Int, _ direction: LinkDirection) -> (node: Int, kind: Int)? {
        let isA = Int(e.a) == i, out = isA ? e.forward : e.backward, into = isA ? e.backward : e.forward
        if direction == .incoming && !into || direction == .outgoing && !out { return nil }
        return (Int(isA ? e.b : e.a), out && into ? 2 : into ? 0 : 1)
    }

    /// Ссылок сотни – каждая бледнее: иначе они сливаются в пятно и закрывают острова.
    static func stroke(_ lines: (paths: [Path], count: Int), _ ctx: inout GraphicsContext) {
        for (k, color) in LinkColor.all.enumerated() {
            ctx.stroke(lines.paths[k], with: .color(color.opacity(min(0.55, max(0.12, 50 / Double(max(lines.count, 1)))))), lineWidth: 1)
        }
    }

    /// Стрелки ссылок одной страницы – у соседа: к нему – исходящая, от него – входящая, у взаимной обе. У мелкого узла
    /// стрелка закрыла бы его самого: там направление видно по цвету линии.
    private func drawArrows(of i: Int, _ ctx: inout GraphicsContext, _ points: [CGPoint], _ radii: [CGFloat], _ bounds: CGRect) {
        var arrows = [Path(), Path(), Path()]
        let size: CGFloat = 5, from = points[i]
        for e in snapshot.links(of: i) {
            guard let (j, kind) = Self.end(of: e, from: i, direction), radii[j] >= 3, bounds.contains(points[j]) else { continue }
            let to = points[j], len = hypot(to.x - from.x, to.y - from.y)
            guard len > radii[i] + radii[j] + 3 * size else { continue }
            let u = CGPoint(x: (to.x - from.x) / len, y: (to.y - from.y) / len)
            func at(_ d: CGFloat, _ side: CGFloat) -> CGPoint { CGPoint(x: to.x - u.x * d - u.y * side, y: to.y - u.y * d + u.x * side) }
            var d = radii[j] + 1
            if kind > 0 {
                arrows[kind].addLines([at(d, 0), at(d + 1.6 * size, size * 0.6), at(d + 1.6 * size, -size * 0.6)])
                arrows[kind].closeSubpath()
                d += 1.6 * size
            }
            if kind != 1 {
                arrows[kind].addLines([at(d + 1.6 * size, 0), at(d, size * 0.6), at(d, -size * 0.6)])
                arrows[kind].closeSubpath()
            }
        }
        for (k, color) in LinkColor.all.enumerated() { ctx.fill(arrows[k], with: .color(color)) }
    }

    /// Вес внутри узла (P-706-4) – где число помещается; у остальных он в подсказке под мышью. Чёрный на всех цветах
    /// разделов контрастнее белого.
    private func drawWeights(_ visible: [Int], _ ctx: inout GraphicsContext, _ nodes: [GraphSnapshot.Node], _ points: [CGPoint], _ radii: [CGFloat]) {
        // Одинаковых чисел много (всё меню весит одинаково): текст готовится один раз на число и размер.
        var drawn = 0, ready: [String: GraphicsContext.ResolvedText] = [:]
        // Меньше 2,5 точки не поместится и одна цифра: не готовить текст для тысяч мелких узлов.
        for i in visible where drawn < Self.maxWeights && radii[i] >= 2.5 {
            let text = weightScale.short(nodes[i].weight, pages: snapshot.total)
            let font = min(12, 2 * radii[i] * 0.86 / (0.6 * CGFloat(text.count)))
            if font < Self.minFont { continue }
            let size = font.rounded(.down), key = "\(text) \(size)"
            let label = ready[key] ?? ctx.resolve(Text(text).font(.system(size: size, weight: .semibold)).foregroundStyle(.black))
            ready[key] = label
            ctx.draw(label, at: points[i])
            drawn += 1
        }
    }

    /// Подписи свёрнутых разделов и самых весомых из видимых страниц, если не налезают на уже подписанные
    /// и на крупные узлы: там числа. Без подписи адрес виден под мышью.
    private func drawLabels(_ visible: [Int], _ ctx: inout GraphicsContext, _ nodes: [GraphSnapshot.Node], _ points: [CGPoint], _ radii: [CGFloat]) {
        var placed: [CGPoint] = [], captioned: Set<String> = []
        // Острова подписаны над кругом; подраздел – только если подпись не шире его самого.
        for c in snapshot.clusters where focusSection.map({ $0 == c.section }) ?? true {
            // У подраздела – без раздела: «/catalog/losony/» внутри /catalog/ – это «losony».
            let r = circle(c), name = c.isSub ? String(c.name.split(separator: "/").last ?? "") : c.name, text = "\(name) · \(c.pages)"
            guard !c.isSub || r.width > CGFloat(text.count) * 5 else { continue }
            let at = CGPoint(x: r.midX, y: r.minY - 1)
            guard !placed.contains(where: { abs($0.x - at.x) < 80 && abs($0.y - at.y) < 13 }) else { continue }
            placed.append(at)
            captioned.insert(c.name)
            caption(Text(text).font(c.isSub ? .caption2 : .caption).fontWeight(c.isSub ? .regular : .semibold), at: at, &ctx)
        }
        let captions = placed.count
        let large = visible.filter { radii[$0] >= Self.minFont }
        for i in visible.filter({ nodes[$0].isGroup }) + visible.filter({ !nodes[$0].isGroup }).prefix(20) where placed.count < captions + 12 {
            let n = nodes[i]
            let at = CGPoint(x: points[i].x, y: points[i].y + radii[i] + (n.isGroup ? 11 : 7))
            guard !placed.contains(where: { abs($0.x - at.x) < 90 && abs($0.y - at.y) < 14 }) else { continue }
            let text = n.isGroup ? "\(n.url) · \(n.members) стр." : URLNormalizer.pathDisplay(n.url, origin: origin)
            // Главная страница острова: его подпись уже рядом.
            if !n.isGroup, captioned.contains(text) { continue }
            let half = min(90, CGFloat(text.count) * 3)
            if !n.isGroup, large.contains(where: { $0 != i && abs(points[$0].x - at.x) < radii[$0] + half && abs(points[$0].y - at.y) < radii[$0] + 5 }) { continue }
            placed.append(at)
            ctx.draw(Text(text).font(.caption2).fontWeight(n.isGroup ? .semibold : .regular).foregroundStyle(.primary), at: at)
        }
    }
}

// MARK: - Замеры

/// Кадры в секунду в настоящем окне (`defaults write <bundle id> graphFrameMeter -bool true`): условие P-18 и P-706 – не меньше 30, цель – 60. Считает, как часто
/// главный поток успевает ответить экрану; пока граф двигают, долгий кадр виден как «худший».
@MainActor @Observable
final class FrameMeter: NSObject {
    private(set) var text = "…"
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var last = 0.0
    @ObservationIgnored private var frames: [Double] = []

    func start() {
        guard link == nil else { return }
        last = CACurrentMediaTime()
        link = NSScreen.main?.displayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        frames.append(now - last)
        last = now
        let total = frames.reduce(0, +)
        guard total >= 1 else { return }
        text = String(format: "%.0f кадров/с, худший %.0f мс", Double(frames.count) / total, (frames.max() ?? 0) * 1000)
        frames.removeAll(keepingCapacity: true)
    }
}

private struct FrameRateLabel: View {
    @State private var meter = FrameMeter()

    var body: some View {
        Text(meter.text).font(.caption).monospacedDigit()
            .padding(6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            .allowsHitTesting(false)
            .onAppear { meter.start() }
            .onDisappear { meter.stop() }
    }
}

/// `--render-graph`: снимок вкладки «Граф» в PNG через ImageRenderer, без окна, тип структуры, подсказки и время кадра.
@MainActor
enum GraphRender {
    static func run(_ args: [String]) -> Int32 {
        guard args.count >= 2 else {
            FileHandle.standardError.write(Data("SEOpars --render-graph <обход.seocrawl> <картинка.png> [страниц] [/раздел/] [разделы] [структура] [тёмная] [узкий]\n".utf8))
            return 1
        }
        do {
            let file = URL(fileURLWithPath: args[0])
            // Сам файл не меняется: нет в нём результатов – они во временной базе.
            let results = try CrawlResults.saved(in: file) ?? StoreAnalyzer.analyze(file, preliminary: true)
            let dark = args.contains("тёмная")
            let t0 = ContinuousClock.now
            let graph = try SiteGraph(results), limit = args.count > 2 ? Int(args[2]) ?? 500 : 500, root = args.dropFirst(2).first { $0.hasPrefix("/") } ?? "/"
            let base = try graph.map { try GraphLayout.snapshot($0, limit: limit, root: root) }, t1 = ContinuousClock.now
            guard let graph, let base, let insight = try LinkInsight(graph) else {
                FileHandle.standardError.write(Data("Веса нет: обход в режиме списка URL или без страниц с кодом 200\n".utf8))
                return 1
            }
            print("Раскладка: \(t1 - t0), тип структуры и подсказки: \(ContinuousClock.now - t1)")
            let collapsed = args.contains("разделы") ? Set(base.nodes.map { base.sectionName($0.section) }) : []
            let s = base.arranged(collapsed: collapsed, moved: [:])
            let origin = try CrawlReader(results).origin
            let selected = s.nodes.first?.pageId
            // «узкий» – граф в окне наименьшей ширины (1100) с боковой панелью. Под холстом – строка разделов, около 25 точек.
            let width: CGFloat = args.contains("узкий") ? 540 : 1200
            var key = EdgeRaster.Key(snapshot: s, scale: EdgeRaster.quantize(GraphPicture.fit(CGSize(width: width, height: 775), s)), dark: dark)
            if s.isDense { key.only = selected }
            let view = HStack(alignment: .top, spacing: 0) {
                VStack(spacing: 0) {
                if s.root != "/" { GraphPath(root: s.root) { _ in } }
                GraphPicture(snapshot: s, origin: origin, weightScale: .average, collapsed: collapsed,
                             selection: .constant(selected), initialRaster: EdgeRaster.render(s, key: key, pixelsPerPoint: 2))
                }
                .frame(width: width, height: 800)
                InsightContent(tab: args.contains("структура") ? .structure : .advice, insight: insight, sitemapLoaded: graph.version.hasSitemap, weightScale: .average, graphPages: s.total, origin: origin, selection: .constant(selected))
                    .frame(height: 800, alignment: .top)
                    .clipped()
            }
            .background(dark ? Color.black : .white)
            .environment(\.colorScheme, dark ? .dark : .light)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            var image: CGImage?
            NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { image = renderer.cgImage }
            guard let cg = image,
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return 1 }
            try png.write(to: URL(fileURLWithPath: args[1]))
            print("Граф: \(s.nodes.count) из \(s.available) страниц, \(s.edges.count) связей\(s.isDense ? ", общих линий \(s.bundles.count)" : "") → \(args[1])")
            for c in base.clusters where !c.isSub {
                let inner = base.clusters.filter { $0.section == c.section && $0.isSub }
                print("  группа \(c.name): \(c.pages) стр., внутри групп \(inner.count), уровней \((inner.map(\.level).max() ?? 0) + 1)")
            }
            printInsight(insight)
            frameTiming(s, base: base, origin: origin, selected: selected)
            return 0
        } catch {
            FileHandle.standardError.write(Data("Ошибка: \(error)\n".utf8))
            return 1
        }
    }

    static func printInsight(_ i: LinkInsight) {
        let s = i.structure
        print("\(s.title). \(s.kind == nil ? s.reason : "")")
        print("  оценки: " + SiteStructure.Kind.allCases.map { "\($0.title) \(String(format: "%.2f", s.scores[$0] ?? 0))" }.joined(separator: ", "))
        for f in s.facts { print("  \(f)") }
        if !s.key.isEmpty { print("  \(s.keyTitle): \(s.key.prefix(5).map { "\($0.url) (\($0.note))" }.joined(separator: ", "))") }
        if s.oddCount > 0 { print("  \(s.oddTitle): \(s.oddCount)") }
        print("Подсказок: \(i.advice.count)")
        for a in i.advice { print("  [\(a.group.title)] \(a.title): \(a.value) – \(a.pages.first.map { "\($0.url): \($0.note)" } ?? "")") }
    }

    /// Время кадра холста 1200×800 в Retina: 20 кадров со сдвигом и масштабом, как при перетаскивании и жесте.
    /// ImageRenderer с чтением пикселей – с запасом: в окне кадр не копируется в память. Бюджет: 33 мс – 30 кадров,
    /// 16,7 мс – 60. Отдельно – картинка связей (раз на вид графа и масштаб).
    /// `base` – граф до сворачивания: вид собирается только из него, как в окне.
    static func frameTiming(_ s: GraphSnapshot, base: GraphSnapshot, origin: String, selected: Int32?) {
        guard !s.nodes.isEmpty else { return print("  на графе нет страниц") }
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        func rasterTime(_ scale: CGFloat, skipping: Int32? = nil) -> (EdgeRaster?, Double) {
            var times: [Double] = []
            var raster: EdgeRaster?
            for _ in 0..<5 {
                var key = EdgeRaster.Key(snapshot: s, scale: EdgeRaster.quantize(scale), dark: false)
                key.skipped = skipping
                if s.isDense { key.only = selected }
                let t0 = clock.now
                raster = EdgeRaster.render(s, key: key, pixelsPerPoint: 2)
                _ = raster?.image.dataProvider?.data.map(CFDataGetLength)  // растеризация, если картинка ленивая
                times.append(ms(clock.now - t0))
            }
            return (raster, times.sorted()[2])
        }
        // На плотном графе заранее рисуются ссылки одной страницы, и только если их тысячи.
        let (raster, rasterDefault) = rasterTime(360)
        let (_, rasterZoomed) = rasterTime(360 * 8)
        let (skipped, rasterSkipped) = s.isDense ? (raster, 0) : rasterTime(360, skipping: selected)
        func measure(_ name: String, raster: EdgeRaster?, focus: Int? = nil, zoom: CGFloat = 1, dragging: Bool = false, selected: Int32? = selected) {
            var times: [Double] = []
            for i in 0..<21 {
                let step = Double(i)
                // Первый кадр тоже в счёт: в нём картинка связей выводится впервые. Узел тащат при неподвижном графе.
                let center = dragging ? CGPoint(x: 600, y: 400) : CGPoint(x: 600 + step * 7, y: 400 - step * 5)
                let canvas = GraphDrawing(snapshot: s, raster: raster, selection: selected, linksOf: selected, direction: .all, focusSection: focus,
                                          center: center, scale: 360 * zoom * (dragging ? 1 : 1 + step / 40), origin: origin, weightScale: .average,
                                          moving: dragging ? selected.map { .init(node: $0, at: SIMD2(step / 20, -step / 25)) } : nil)
                    .frame(width: 1200, height: 800)
                let r = ImageRenderer(content: canvas)
                r.scale = 2
                let t0 = clock.now
                // Чтение пикселей: без него картинка может остаться нерастеризованной.
                let bytes = r.cgImage?.dataProvider?.data.map(CFDataGetLength) ?? 0
                times.append(ms(clock.now - t0))
                if i == 0, bytes == 0 { print("  пиксели не получены") }
            }
            times.sort()
            let median = times[times.count / 2], worst = times.last ?? 0
            print(String(format: "  %@: медиана %.1f мс (%.0f кадров/с), худший %.1f мс", name, median, 1000 / median, worst))
        }
        measure("то же без выбранной страницы", raster: s.isDense ? nil : raster, selected: nil)
        let t0 = clock.now
        for _ in 0..<5 { _ = base.arranged(collapsed: base.sections.last.map { [$0] } ?? [], moved: [base.nodes[0].pageId: SIMD2(0.5, 0.5)]) }
        print(String(format: "  новый вид после сдвига узла или сворачивания раздела: %.1f мс", ms(clock.now - t0) / 5))
        if let i = s.nodes.firstIndex(where: { $0.pageId == selected }) {
            let c = s.linkCounts(of: i)
            print("  выбран \(s.nodes[i].url): входящих \(c.incoming), исходящих \(c.outgoing), взаимных \(c.mutual)")
        }
        measure("кадр со сдвигом и масштабом, ссылки выбранного и вес в узлах", raster: raster)
        measure("то же при увеличении ×4", raster: raster, zoom: 4)
        measure("то же с выделенным разделом", raster: raster, focus: 0)
        measure("перетаскивание самого весомого узла", raster: skipped, dragging: true)
        print(String(format: "  картинка связей (раз на вид и масштаб): %.1f мс, при наибольшем увеличении %.1f мс, в начале перетаскивания %.1f мс",
                     rasterDefault, rasterZoomed, rasterSkipped))
    }
}
