import SEOparsCore
import SwiftUI

// MARK: - Вкладка «Граф» (P-18, P-706)

/// Что Пётр сделал с графом руками: свёрнутые разделы (по названию) и сдвинутые узлы (по id страницы или группы).
/// Живёт в экране обхода, а не во вкладке: при уходе на другую вкладку вид графа не теряется.
@MainActor @Observable
final class GraphArrangement {
    var collapsed: Set<String> = []
    var moved: [Int32: SIMD2<Double>] = [:]
    /// Разделы легенды, для которых сделаны сдвиги: id группы – по месту раздела в легенде.
    @ObservationIgnored private var sections: [String] = []

    /// Разделы пересчитались в другом порядке – сдвиг группы больше ни к чему не относится.
    func adopt(_ s: GraphSnapshot) {
        if sections != s.sections { moved = moved.filter { $0.key >= 0 } }
        sections = s.sections
    }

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

/// Граф перелинковки: самые весомые страницы, размер узла – вес, цвет – раздел, сироты – отдельной полосой,
/// справа – тип структуры и подсказки. Всё считается в фоне, во время обхода – только когда страниц стало
/// на четверть больше.
struct LinkGraphView: View {
    let session: CrawlSession
    let arrangement: GraphArrangement
    @Binding var selection: Int32?
    @AppStorage("graphLimit") private var limit = 300
    @AppStorage("weightScale") private var scale = WeightScale.average
    @AppStorage("graphAdvice") private var showAdvice = true
    @AppStorage("graphFrameRate") private var showFrameRate = false
    /// Раскладка как посчитана и она же со свёрнутыми разделами и сдвинутыми узлами.
    @State private var base: GraphSnapshot?
    @State private var snapshot: GraphSnapshot?
    @State private var insight: LinkInsight?
    @State private var computing = false

    static let limits = [100, 300, 500, 1000]

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            content
        }
        .task(id: layoutKey) { await rebuild() }
    }

    /// Во время обхода – ступенями по 25 % страниц, после – при любом изменении.
    private var layoutKey: String {
        let a = session.analysis
        if session.analysisIsFinal { return "\(limit) final \(a.pageCount) \(a.linkCount)" }
        let step = Int(log(Double(max(a.pageCount, 1))) / log(1.25))
        return "\(limit) live \(step)"
    }

    private func rebuild() async {
        let (data, analysis, limit) = (session.data, session.analysis, limit)
        guard analysis.pageRank != nil else {
            (base, snapshot, insight) = (nil, nil, nil)
            return
        }
        computing = true
        async let graph = Task.detached(priority: .userInitiated) { GraphLayout.snapshot(data, analysis, limit: limit) }.value
        async let found = Task.detached(priority: .userInitiated) { LinkInsight(data, analysis) }.value
        let (g, i) = await (graph, found)
        guard !Task.isCancelled else { return }
        (base, insight) = (g, i)
        if let g { arrangement.adopt(g) }
        arrange { _ in }
        computing = false
    }

    /// Меняет вид и сразу собирает его: через onChange отпущенный узел на кадр вернулся бы на старое место.
    private func arrange(_ change: (GraphSnapshot) -> Void) {
        guard let base else { return }
        change(base)
        snapshot = base.arranged(collapsed: arrangement.collapsed, moved: arrangement.moved)
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Страниц на графе", selection: $limit) {
                ForEach(Self.limits, id: \.self) { Text("\($0)").tag($0) }
            }
            .fixedSize()
            .help("Самые весомые страницы по внутреннему PageRank. Больше 1000 на графе не различить")
            if let s = base {
                Text("\(s.nodes.count) из \(s.total), связей \(s.edges.count)")
                    .foregroundStyle(.secondary).lineLimit(1)
                    .help("Показаны \(s.nodes.count) самых весомых страниц из \(s.total) и \(s.edges.count) связей между ними")
            }
            if computing { ProgressView().controlSize(.small) }
            if !session.analysisIsFinal, snapshot != nil {
                Image(systemName: "hourglass").foregroundStyle(.secondary)
                    .help("Предварительно: обход не завершён")
                    .accessibilityLabel("Предварительно: обход не завершён")
            }
            Spacer(minLength: 0)
            WeightScalePicker().fixedSize()
            Menu("Вид") {
                Button("Свернуть все разделы") {
                    arrange { b in arrangement.collapsed = Set(b.nodes.map { b.sectionName($0.section) }) }
                }
                Button("Развернуть все разделы") {
                    arrange { b in for name in arrangement.collapsed { arrangement.toggle(name, in: b) } }
                }
                .disabled(arrangement.collapsed.isEmpty)
                Button("Вернуть узлы на место") { arrange { _ in arrangement.moved = [:] } }
                    .disabled(arrangement.moved.isEmpty)
                Divider()
                Toggle("Показывать кадры в секунду", isOn: $showFrameRate)
            }
            .fixedSize()
            .disabled(base == nil)
            Toggle(isOn: $showAdvice) { Label("Подсказки", systemImage: "lightbulb") }
                .toggleStyle(.button)
                .help(showAdvice ? "Скрыть тип структуры и подсказки" : "Показать тип структуры и подсказки по перелинковке")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var content: some View {
        if session.config.mode == .list {
            placeholder("Граф строится только при обходе сайта по ссылкам: в режиме списка URL ссылки неполные.")
        } else if let s = snapshot {
            HStack(spacing: 0) {
                GraphPicture(snapshot: s, origin: session.displayOrigin, sitemapLoaded: !session.data.sitemapIds.isEmpty, weightScale: scale,
                             collapsed: arrangement.collapsed, selection: $selection,
                             onToggleSection: { name in arrange { arrangement.toggle(name, in: $0) } },
                             onMove: { id, at in arrange { _ in arrangement.moved[id] = at } })
                    .overlay(alignment: .topTrailing) { if showFrameRate { FrameRateLabel().padding(8) } }
                if showAdvice, let insight {
                    Divider()
                    ScrollView {
                        InsightContent(insight: insight, weightScale: scale, graphPages: s.total, origin: session.displayOrigin, selection: $selection)
                    }
                    .frame(width: InsightContent.width)
                    .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        } else if computing || session.isRunning {
            placeholder("Строю граф…")
        } else {
            placeholder("Граф появится, когда обойдутся первые страницы.")
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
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
}

/// Сам граф: холст, легенда и полоса сирот. Отдельно от вкладки, чтобы снимать его в PNG без окна (`--render-graph`).
struct GraphPicture: View {
    let snapshot: GraphSnapshot
    let origin: String
    let sitemapLoaded: Bool
    let weightScale: WeightScale
    let collapsed: Set<String>
    @Binding var selection: Int32?
    var onToggleSection: (String) -> Void = { _ in }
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
    static let moveLimit = 2.0

    static let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .yellow, .brown]
    static func color(_ section: Int) -> Color { section >= 0 && section < palette.count ? palette[section] : .gray }

    private var linksOf: Int32? { drag?.node ?? hoverLinks ?? selection }

    var body: some View {
        VStack(spacing: 0) {
            canvas
                .overlay(alignment: .topLeading) { hoverCard.padding(8).allowsHitTesting(false) }
                .overlay(alignment: .bottomTrailing) { zoomButtons.padding(8) }
            Divider()
            GraphLegend(snapshot: snapshot, weightScale: weightScale, focus: focusSection, collapsed: collapsed, linksOf: linksOf,
                        direction: direction, origin: origin,
                        onFocus: { i in focusSection = focusSection == i ? nil : i }, onToggle: onToggleSection,
                        onDirection: { d in direction = direction == d ? .all : d })
                .equatable()
            Divider()
            OrphanStrip(snapshot: snapshot, sitemapLoaded: sitemapLoaded, origin: origin, selection: selection) { selection = $0 }
                .equatable()
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Масштаб без текущего жеста: по нему рисуется картинка связей.
    private func baseScale(_ size: CGSize) -> CGFloat { min(size.width, size.height) / 2 * 0.9 * zoom }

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
            let key = EdgeRaster.Key(snapshot: snapshot, scale: EdgeRaster.quantize(baseScale(geo.size)), dark: colorScheme == .dark)
            GraphDrawing(snapshot: snapshot, raster: raster ?? initialRaster, selection: selection, linksOf: linksOf, direction: direction,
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
                .task(id: key) { await rasterize(key) }
                // Узел потащили: картинка связей – без его связей, их рисует сам кадр.
                .onChange(of: drag?.node) { _, node in
                    if let node { raster = EdgeRaster.render(snapshot, key: key.skipping(node), pixelsPerPoint: displayScale) }
                }
                .task(id: hovered) {
                    // Пауза: пока мышь летит через плотный граф, связи не мелькают.
                    if hovered != nil { try? await Task.sleep(for: .milliseconds(150)) }
                    if !Task.isCancelled { hoverLinks = hovered }
                }
                .onTapGesture(coordinateSpace: .local) { loc in
                    guard let id = nearest(loc, g), let n = snapshot.nodes.first(where: { $0.pageId == id }) else { return }
                    // Отдельный жест на два щелчка задержал бы одиночный.
                    if NSApp.currentEvent?.clickCount == 2 { onToggleSection(snapshot.sectionName(n.section)) } else if !n.isGroup { selection = id }
                }
                .onContinuousHover { phase in
                    if case .active(let loc) = phase {
                        hovered = nearest(loc, g)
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
                .accessibilityLabel("Граф перелинковки: узлов \(snapshot.nodes.count), связей \(snapshot.edges.count)")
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
        if raster?.key.snapshot == key.snapshot { try? await Task.sleep(for: .milliseconds(100)) }
        guard !Task.isCancelled else { return }
        raster = EdgeRaster.render(snapshot, key: key, pixelsPerPoint: displayScale)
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

    @ViewBuilder private var hoverCard: some View {
        if let id = hovered, let n = snapshot.nodes.first(where: { $0.pageId == id }) {
            let weight = weightScale.format(n.weight, pages: snapshot.total)
            VStack(alignment: .leading, spacing: 2) {
                Text(n.isGroup ? "Раздел \(n.url)" : URLNormalizer.pathDisplay(n.url, origin: origin)).font(.callout).lineLimit(1).truncationMode(.middle)
                Text(n.isGroup ? "страниц на графе: \(n.members) · вес вместе \(weight) · двойной щелчок – развернуть"
                    : "вес \(weight) · место \(n.rank) из \(snapshot.total) · глубина \(n.depth.map(String.init) ?? "–")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: 420, alignment: .leading)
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

/// Легенда: разделы, ссылки выбранной страницы и доли утечки веса. Отдельное вью со сравнением: при движении мыши
/// и перетаскивании не пересобирается. Без ScrollView и Button: так легенда видна и в снимке `--render-graph`
/// (ImageRenderer не рисует элементы AppKit).
private struct GraphLegend: View, Equatable {
    let snapshot: GraphSnapshot
    let weightScale: WeightScale
    let focus: Int?
    let collapsed: Set<String>
    let linksOf: Int32?
    let direction: LinkDirection
    let origin: String
    let onFocus: (Int) -> Void
    let onToggle: (String) -> Void
    let onDirection: (LinkDirection) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.snapshot.id == b.snapshot.id && a.weightScale == b.weightScale && a.focus == b.focus && a.collapsed == b.collapsed
            && a.linksOf == b.linksOf && a.direction == b.direction && a.origin == b.origin
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 12) {
                Text("Разделы:").foregroundStyle(.secondary)
                ForEach(Array(snapshot.sections.enumerated()), id: \.offset) { i, name in
                    item(i, name)
                }
                if snapshot.nodes.contains(where: { $0.section < 0 }) { item(-1, GraphSnapshot.otherSections) }
                Spacer(minLength: 0)
            }
            links
            Text("Размер узла и число в нём – вес: \(weightScale.title). \(leaksText)")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("Доли веса всех страниц, которые за один шаг уходят не на страницы сайта")
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private func item(_ i: Int, _ name: String) -> some View {
        let isCollapsed = collapsed.contains(name)
        return HStack(spacing: 4) {
            HStack(spacing: 4) {
                Circle().fill(GraphPicture.color(i)).frame(width: 9, height: 9)
                Text(name).fontWeight(focus == i ? .semibold : .regular)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160, alignment: .leading).fixedSize(horizontal: name.count < 24, vertical: false)
            }
            .contentShape(Rectangle())
            .onTapGesture { onFocus(i) }
            .help(focus == i ? "Показать все разделы" : "Выделить раздел \(name)")
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onFocus(i) }
            if snapshot.sectionPages[i, default: 0] > 1 {
                Image(systemName: isCollapsed ? "plus.square" : "minus.square")
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { onToggle(name) }
                    .help(isCollapsed ? "Развернуть раздел \(name)" : "Свернуть раздел \(name) в один узел (или двойной щелчок по его узлу)")
                    .accessibilityLabel(isCollapsed ? "Развернуть раздел \(name)" : "Свернуть раздел \(name)")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { onToggle(name) }
            }
        }
    }

    @ViewBuilder private var links: some View {
        if let i = snapshot.nodes.firstIndex(where: { $0.pageId == linksOf }) {
            let n = snapshot.nodes[i], c = snapshot.linkCounts(of: i)
            HStack(spacing: 12) {
                Text("Ссылки \(n.isGroup ? n.url : URLNormalizer.pathDisplay(n.url, origin: origin)):")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: 320, alignment: .leading).fixedSize(horizontal: n.url.count < 40, vertical: false)
                link("входящие", c.incoming, LinkColor.incoming, "arrow.down.left", .incoming)
                link("исходящие", c.outgoing, LinkColor.outgoing, "arrow.up.right", .outgoing)
                link("взаимные", c.mutual, LinkColor.mutual, "arrow.left.arrow.right", nil)
                Text("среди показанных страниц").foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
            }
        } else {
            Text("Наведите на узел или щёлкните по нему – появятся входящие и исходящие ссылки. Узлы можно перетаскивать.")
                .foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder private func link(_ name: String, _ count: Int, _ color: Color, _ symbol: String, _ d: LinkDirection?) -> some View {
        let label = HStack(spacing: 3) {
            Image(systemName: symbol).foregroundStyle(color)
            Text("\(name) \(count)").fontWeight(d != nil && d == direction ? .semibold : .regular).lineLimit(1)
        }
        .fixedSize()
        if let d {
            label.contentShape(Rectangle())
                .onTapGesture { onDirection(d) }
                .help(direction == d ? "Показать все ссылки страницы" : "Оставить только \(name) и взаимные")
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onDirection(d) }
        } else {
            label.help("Страницы ссылаются друг на друга")
        }
    }

    private var leaksText: String {
        let l = snapshot.leaks
        func p(_ v: Double) -> String { String(format: "%.1f %%", v * 100) }
        return "Вес за шаг уходит: наружу \(p(l.external)), в nofollow \(p(l.nofollow)), на адреса вне обхода \(p(l.notCrawled)), в страницы без ссылок \(p(l.deadEnds)), на редиректах \(p(l.redirects))."
    }
}

/// Полоса сирот: на холсте у них нет связей. Отдельное вью со сравнением – до 300 кнопок не пересобираются
/// на каждое движение мыши.
private struct OrphanStrip: View, Equatable {
    let snapshot: GraphSnapshot
    let sitemapLoaded: Bool
    let origin: String
    let selection: Int32?
    let onSelect: (Int32) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.snapshot.layoutId == b.snapshot.layoutId && a.sitemapLoaded == b.sitemapLoaded && a.origin == b.origin && a.selection == b.selection
    }

    var body: some View {
        HStack(spacing: 8) {
            if !sitemapLoaded {
                Text("Сироты не ищутся: sitemap не загружен").foregroundStyle(.secondary)
            } else if snapshot.orphans.isEmpty {
                Text("Сирот нет: у всех страниц из sitemap есть входящие ссылки").foregroundStyle(.secondary)
            } else {
                Label("Сироты (\(snapshot.orphans.count))", systemImage: "circle.dashed")
                    .foregroundStyle(.red)
                    .help("Есть в sitemap, входящих ссылок нет: на графе им не к чему крепиться")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(snapshot.orphans.prefix(300)) { n in
                            Button(URLNormalizer.pathDisplay(n.url, origin: origin)) { onSelect(n.pageId) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(n.pageId == selection ? .accentColor : .red)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }
}

// MARK: - Тип структуры и подсказки (P-706-3, P-706-7)

/// Содержимое правой панели. Без ScrollView: его добавляет вкладка, а снимок `--render-graph` обходится без него.
struct InsightContent: View {
    let insight: LinkInsight
    let weightScale: WeightScale
    let graphPages: Int
    let origin: String
    @Binding var selection: Int32?
    @State private var expanded: Set<String> = []

    static let width: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            structure
            ForEach(LinkAdvice.Group.allCases, id: \.self) { group in
                let items = insight.advice.filter { $0.group == group }
                if !items.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(group.title).font(.headline)
                        ForEach(items) { advice($0) }
                    }
                }
            }
            if insight.advice.isEmpty { Text("Заметных проблем в перелинковке нет.").font(.callout).foregroundStyle(.secondary) }
            Text("Тип структуры и пороги подсказок – рабочие ориентиры, а не правила поисковиков.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(width: Self.width, alignment: .topLeading)
    }

    private var structure: some View {
        let s = insight.structure
        return VStack(alignment: .leading, spacing: 4) {
            Text("Структура сайта").font(.caption).foregroundStyle(.secondary)
            Text(s.title).font(.headline)
            Text(s.kind?.explanation ?? s.reason).font(.callout)
            ForEach(s.facts, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            if !s.key.isEmpty { pages("key", s.keyTitle, s.key, total: s.key.count) }
            if s.oddCount > 0 { pages("odd", "\(s.oddTitle): \(s.oddCount)", s.odd, total: s.oddCount) }
        }
    }

    private func advice(_ a: LinkAdvice) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(a.title).font(.callout).fontWeight(.medium)
            Text(a.fix).font(.caption).foregroundStyle(.secondary)
            pages(a.id, "Страницы: \(a.total)", a.pages, total: a.total)
        }
    }

    @ViewBuilder private func pages(_ id: String, _ title: String, _ list: [PageNote], total: Int) -> some View {
        let isOpen = expanded.contains(id)
        Button {
            if isOpen { expanded.remove(id) } else { expanded.insert(id) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right").imageScale(.small)
                Text(title)
            }
            .font(.caption)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(isOpen ? "Скрыть список страниц" : "Показать список страниц")
        if isOpen {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(list) { p in row(p) }
                if total > list.count { Text("и ещё \(total - list.count)").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.leading, 12)
        }
    }

    private func row(_ p: PageNote) -> some View {
        Button { selection = p.pageId } label: {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(URLNormalizer.pathDisplay(p.url, origin: origin)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(p.pageId == selection ? Color.accentColor : .primary)
                    Spacer(minLength: 0)
                    if let w = p.weight { Text(weightScale.format(w, pages: graphPages)).monospacedDigit().foregroundStyle(.secondary).fixedSize() }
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

/// Связи графа, нарисованные заранее в картинку (P-18: от 30 кадров в секунду, цель – 60). Обводка 77 тысяч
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
        let canvas = Canvas { ctx, _ in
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
    static let maxWeights = 150
    static let minFont: CGFloat = 7

    /// При увеличении узлы растут медленнее расстояний: расходятся, и вес помещается в более мелкие.
    static func radius(_ n: GraphSnapshot.Node, scale: CGFloat) -> CGFloat {
        n.radius * min(3, max(0.6, (scale / GraphLayout.referenceScale).squareRoot()))
    }

    static func point(_ n: GraphSnapshot.Node, center: CGPoint, scale: CGFloat) -> CGPoint {
        CGPoint(x: center.x + CGFloat(n.x) * scale, y: center.y + CGFloat(n.y) * scale)
    }

    private func dimmed(_ n: GraphSnapshot.Node) -> Bool { focusSection.map { $0 != n.section } ?? false }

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
            if let r = raster, r.key.layout == snapshot.layoutId {
                let side = r.extent * scale
                ctx.draw(Image(decorative: r.image, scale: 1), in: CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side))
                // Связей этого узла на картинке нет: его тащат или только что отпустили.
                if let id = r.key.skipped, let i = nodes.firstIndex(where: { $0.pageId == id }) {
                    var own = Path()
                    for e in snapshot.edges where Int(e.a) == i || Int(e.b) == i {
                        own.move(to: points[Int(e.a)])
                        own.addLine(to: points[Int(e.b)])
                    }
                    ctx.stroke(own, with: .color(EdgeRaster.color(dark: r.key.dark)), lineWidth: 0.5)
                }
            }
            if let id = linksOf, let i = nodes.firstIndex(where: { $0.pageId == id }) { drawLinks(of: i, &ctx, points, radii) }

            // Узлы – одной заливкой на раздел: разделы по убыванию веса, мелкие разделы поверх крупных.
            var fills: [Int: Path] = [:], faded: [Int: Path] = [:]
            for (i, n) in nodes.enumerated() {
                if dimmed(n) { faded[n.section, default: Path()].addEllipse(in: circle(i)) } else { fills[n.section, default: Path()].addEllipse(in: circle(i)) }
            }
            for (section, path) in faded.sorted(by: { $0.key < $1.key }) {
                ctx.fill(path, with: .color(GraphPicture.color(section).opacity(0.15)))
            }
            for (section, path) in fills.sorted(by: { ($0.key < 0 ? Int.max : $0.key) < ($1.key < 0 ? Int.max : $1.key) }) {
                ctx.fill(path, with: .color(GraphPicture.color(section).opacity(0.85)))
            }
            // Свёрнутый раздел – двойной круг.
            for (i, n) in nodes.enumerated() where n.isGroup {
                ctx.stroke(Path(ellipseIn: circle(i, 3)), with: .color(GraphPicture.color(n.section).opacity(dimmed(n) ? 0.15 : 0.85)), lineWidth: 1.5)
            }
            if let sel = selection, let i = nodes.firstIndex(where: { $0.pageId == sel }) {
                ctx.stroke(Path(ellipseIn: circle(i, 3)), with: .color(.primary), lineWidth: 2)
            }
            let visible = nodes.indices.filter { !dimmed(nodes[$0]) && circle($0).intersects(CGRect(origin: .zero, size: size)) }
            drawWeights(visible, &ctx, nodes, points, radii)
            drawLabels(visible, &ctx, nodes, points, radii)
        }
    }

    /// Ссылки одной страницы: цвет – направление, стрелка – у соседа: к нему – исходящая, от него – входящая.
    /// У взаимной обе стрелки.
    private func drawLinks(of i: Int, _ ctx: inout GraphicsContext, _ points: [CGPoint], _ radii: [CGFloat]) {
        var lines = [Path(), Path(), Path()], arrows = lines
        let size: CGFloat = 5
        for e in snapshot.edges where Int(e.a) == i || Int(e.b) == i {
            let j = Int(e.a) == i ? Int(e.b) : Int(e.a)
            let out = Int(e.a) == i ? e.forward : e.backward, into = Int(e.a) == i ? e.backward : e.forward
            if direction == .incoming && !into || direction == .outgoing && !out { continue }
            let kind = out && into ? 2 : into ? 0 : 1
            let from = points[i], to = points[j], len = hypot(to.x - from.x, to.y - from.y)
            lines[kind].move(to: from)
            lines[kind].addLine(to: to)
            guard len > radii[i] + radii[j] + 3 * size else { continue }
            let u = CGPoint(x: (to.x - from.x) / len, y: (to.y - from.y) / len)
            func at(_ d: CGFloat, _ side: CGFloat) -> CGPoint { CGPoint(x: to.x - u.x * d - u.y * side, y: to.y - u.y * d + u.x * side) }
            var d = radii[j] + 1
            if out {
                arrows[kind].addLines([at(d, 0), at(d + 1.6 * size, size * 0.6), at(d + 1.6 * size, -size * 0.6)])
                arrows[kind].closeSubpath()
                d += 1.6 * size
            }
            if into {
                arrows[kind].addLines([at(d + 1.6 * size, 0), at(d, size * 0.6), at(d, -size * 0.6)])
                arrows[kind].closeSubpath()
            }
        }
        for (k, color) in [LinkColor.incoming, LinkColor.outgoing, LinkColor.mutual].enumerated() {
            ctx.stroke(lines[k], with: .color(color.opacity(0.55)), lineWidth: 1)
            ctx.fill(arrows[k], with: .color(color))
        }
    }

    /// Вес внутри узла (P-706-4) – где число помещается; у остальных он в подсказке под мышью. Чёрный на всех цветах
    /// разделов контрастнее белого.
    private func drawWeights(_ visible: [Int], _ ctx: inout GraphicsContext, _ nodes: [GraphSnapshot.Node], _ points: [CGPoint], _ radii: [CGFloat]) {
        var drawn = 0
        for i in visible where drawn < Self.maxWeights {
            let text = weightScale.short(nodes[i].weight, pages: snapshot.total)
            let font = min(12, 2 * radii[i] * 0.86 / (0.6 * CGFloat(text.count)))
            if font < Self.minFont { continue }
            ctx.draw(Text(text).font(.system(size: font.rounded(.down), weight: .semibold)).foregroundStyle(.black), at: points[i])
            drawn += 1
        }
    }

    /// Подписи свёрнутых разделов и самых весомых из видимых страниц, если не налезают на уже подписанные
    /// и на крупные узлы: там числа. Без подписи адрес виден под мышью.
    private func drawLabels(_ visible: [Int], _ ctx: inout GraphicsContext, _ nodes: [GraphSnapshot.Node], _ points: [CGPoint], _ radii: [CGFloat]) {
        var placed: [CGPoint] = []
        let large = visible.filter { radii[$0] >= Self.minFont }
        for i in visible.filter({ nodes[$0].isGroup }) + visible.filter({ !nodes[$0].isGroup }).prefix(20) where placed.count < 12 {
            let n = nodes[i]
            let at = CGPoint(x: points[i].x, y: points[i].y + radii[i] + (n.isGroup ? 11 : 7))
            guard !placed.contains(where: { abs($0.x - at.x) < 90 && abs($0.y - at.y) < 14 }) else { continue }
            let text = n.isGroup ? "\(n.url) · \(n.members) стр." : URLNormalizer.pathDisplay(n.url, origin: origin)
            let half = min(90, CGFloat(text.count) * 3)
            if !n.isGroup, large.contains(where: { $0 != i && abs(points[$0].x - at.x) < radii[$0] + half && abs(points[$0].y - at.y) < radii[$0] + 5 }) { continue }
            placed.append(at)
            ctx.draw(Text(text).font(.caption2).fontWeight(n.isGroup ? .semibold : .regular).foregroundStyle(.primary), at: at)
        }
    }
}

// MARK: - Замеры

/// Кадры в секунду в настоящем окне (меню «Вид»): условие P-18 и P-706 – не меньше 30, цель – 60. Считает, как часто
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
            FileHandle.standardError.write(Data("SEOpars --render-graph <обход.seocrawl> <картинка.png> [страниц] [разделы] [тёмная]\n".utf8))
            return 1
        }
        do {
            let data = CrawlData(stored: try CrawlStore.open(at: URL(fileURLWithPath: args[0]), readOnly: true).load())
            let analysis = CrawlAnalyzer.analyze(data)
            let dark = args.contains("тёмная")
            let t0 = ContinuousClock.now
            guard let base = GraphLayout.snapshot(data, analysis, limit: args.count > 2 ? Int(args[2]) ?? 300 : 300),
                  case let t1 = ContinuousClock.now, let insight = LinkInsight(data, analysis) else {
                FileHandle.standardError.write(Data("Веса нет: обход в режиме списка URL или без страниц с кодом 200\n".utf8))
                return 1
            }
            print("Раскладка: \(t1 - t0), тип структуры и подсказки: \(ContinuousClock.now - t1)")
            let collapsed = args.contains("разделы") ? Set(base.nodes.map { base.sectionName($0.section) }) : []
            let s = base.arranged(collapsed: collapsed, moved: [:])
            let origin = data.startId.flatMap { CrawlScope.origin(of: data.url($0)) }.map(URLNormalizer.display) ?? ""
            let selected = s.nodes.first?.pageId
            // Холст в снимке – около 1200×710 (под ним легенда и сироты): картинка связей под этот масштаб.
            let key = EdgeRaster.Key(snapshot: s, scale: EdgeRaster.quantize(710 / 2 * 0.9), dark: dark)
            let view = HStack(alignment: .top, spacing: 0) {
                GraphPicture(snapshot: s, origin: origin, sitemapLoaded: !data.sitemapIds.isEmpty, weightScale: .average, collapsed: collapsed,
                             selection: .constant(selected), initialRaster: EdgeRaster.render(s, key: key, pixelsPerPoint: 2))
                    .frame(width: 1200, height: 800)
                InsightContent(insight: insight, weightScale: .average, graphPages: s.total, origin: origin, selection: .constant(selected))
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
            print("Граф: \(s.nodes.count) из \(s.total) страниц, \(s.edges.count) связей, сирот \(s.orphans.count) → \(args[1])")
            printInsight(insight)
            frameTiming(s, origin: origin, selected: selected)
            return 0
        } catch {
            FileHandle.standardError.write(Data("Ошибка: \(error)\n".utf8))
            return 1
        }
    }

    static func printInsight(_ i: LinkInsight) {
        let s = i.structure
        print("Структура: \(s.title). \(s.kind == nil ? s.reason : "")")
        print("  оценки: " + SiteStructure.Kind.allCases.map { "\($0.title) \(String(format: "%.2f", s.scores[$0] ?? 0))" }.joined(separator: ", "))
        for f in s.facts { print("  \(f)") }
        if !s.key.isEmpty { print("  \(s.keyTitle): \(s.key.prefix(5).map { "\($0.url) (\($0.note))" }.joined(separator: ", "))") }
        if s.oddCount > 0 { print("  \(s.oddTitle): \(s.oddCount)") }
        print("Подсказок: \(i.advice.count)")
        for a in i.advice { print("  [\(a.group.title)] \(a.title) – \(a.pages.first.map { "\($0.url): \($0.note)" } ?? "")") }
    }

    /// Время кадра холста 1200×800 в Retina: 20 кадров со сдвигом и масштабом, как при перетаскивании и жесте.
    /// ImageRenderer с чтением пикселей – с запасом: в окне кадр не копируется в память. Бюджет: 33 мс – 30 кадров,
    /// 16,7 мс – 60. Отдельно – картинка связей (раз на вид графа и масштаб).
    static func frameTiming(_ s: GraphSnapshot, origin: String, selected: Int32?) {
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        func rasterTime(_ scale: CGFloat, skipping: Int32? = nil) -> (EdgeRaster?, Double) {
            var times: [Double] = []
            var raster: EdgeRaster?
            for _ in 0..<5 {
                var key = EdgeRaster.Key(snapshot: s, scale: EdgeRaster.quantize(scale), dark: false)
                key.skipped = skipping
                let t0 = clock.now
                raster = EdgeRaster.render(s, key: key, pixelsPerPoint: 2)
                _ = raster?.image.dataProvider?.data.map(CFDataGetLength)  // растеризация, если картинка ленивая
                times.append(ms(clock.now - t0))
            }
            return (raster, times.sorted()[2])
        }
        let (raster, rasterDefault) = rasterTime(360)
        let (_, rasterZoomed) = rasterTime(360 * 8)
        let (skipped, rasterSkipped) = rasterTime(360, skipping: selected)
        func measure(_ name: String, raster: EdgeRaster?, focus: Int? = nil, zoom: CGFloat = 1, dragging: Bool = false) {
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
        let t0 = clock.now
        for _ in 0..<5 { _ = s.arranged(collapsed: s.sections.last.map { [$0] } ?? [], moved: [s.nodes[0].pageId: SIMD2(0.5, 0.5)]) }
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
