import SEOparsCore
import SwiftUI

// MARK: - Вкладка «Граф» (P-18)

/// Граф перелинковки: самые весомые страницы, размер узла – вес, цвет – раздел, сироты – отдельной полосой.
/// Раскладка считается в фоне (`GraphLayout`), во время обхода – только когда страниц стало на четверть больше.
struct LinkGraphView: View {
    let session: CrawlSession
    @Binding var selection: Int32?
    @AppStorage("graphLimit") private var limit = 300
    @State private var snapshot: GraphSnapshot?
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
            snapshot = nil
            return
        }
        computing = true
        let s = await Task.detached(priority: .userInitiated) { GraphLayout.snapshot(data, analysis, limit: limit) }.value
        guard !Task.isCancelled else { return }
        snapshot = s
        computing = false
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Страниц на графе", selection: $limit) {
                ForEach(Self.limits, id: \.self) { Text("\($0)").tag($0) }
            }
            .fixedSize()
            .help("Самые весомые страницы по внутреннему PageRank. Больше 1000 на графе не различить")
            if let s = snapshot {
                Text("показаны \(s.nodes.count) из \(s.total), связей между ними \(s.edges.count)")
                    .foregroundStyle(.secondary)
            }
            if computing { ProgressView().controlSize(.small) }
            Spacer()
            if !session.analysisIsFinal, snapshot != nil {
                Label("Предварительно: обход не завершён", systemImage: "hourglass")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var content: some View {
        if session.config.mode == .list {
            placeholder("Граф строится только при обходе сайта по ссылкам: в режиме списка URL ссылки неполные.")
        } else if let s = snapshot {
            GraphPicture(snapshot: s, origin: session.displayOrigin, sitemapLoaded: !session.data.sitemapIds.isEmpty, selection: $selection)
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

/// Сам граф: холст, легенда и полоса сирот. Отдельно от вкладки, чтобы снимать его в PNG без окна (`--render-graph`).
struct GraphPicture: View {
    let snapshot: GraphSnapshot
    let origin: String
    let sitemapLoaded: Bool
    @Binding var selection: Int32?
    /// Картинка связей для снимка `--render-graph`: там фоновые задачи не запускаются.
    var initialRaster: EdgeRaster?
    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var drag: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    @State private var hovered: Int?
    /// Раздел, выделенный в легенде: остальные бледнеют.
    @State private var focusSection: Int?
    @State private var raster: EdgeRaster?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    static let zoomRange: ClosedRange<CGFloat> = 0.3...8

    static let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .yellow, .brown]
    static func color(_ section: Int) -> Color { section >= 0 && section < palette.count ? palette[section] : .gray }

    var body: some View {
        VStack(spacing: 0) {
            canvas
                .overlay(alignment: .topLeading) { hoverCard.padding(8) }
                .overlay(alignment: .bottomTrailing) { zoomButtons.padding(8) }
            Divider()
            GraphLegend(snapshot: snapshot, focus: focusSection) { i in focusSection = focusSection == i ? nil : i }
                .equatable()
            Divider()
            OrphanStrip(snapshot: snapshot, sitemapLoaded: sitemapLoaded, origin: origin, selection: selection) { selection = $0 }
                .equatable()
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func radius(_ n: GraphSnapshot.Node) -> CGFloat { GraphDrawing.radius(n, max: snapshot.nodes.first?.weight ?? 1) }

    /// Масштаб без текущего жеста: по нему рисуется картинка связей.
    private func baseScale(_ size: CGSize) -> CGFloat { min(size.width, size.height) / 2 * 0.9 * zoom }

    /// Центр раскладки и точек на единицу. Масштаб – вокруг центра окна: сдвиг растёт вместе с ним.
    private func geometry(_ size: CGSize) -> (center: CGPoint, scale: CGFloat) {
        (CGPoint(x: size.width / 2 + offset.width * pinch + drag.width, y: size.height / 2 + offset.height * pinch + drag.height),
         baseScale(size) * pinch)
    }

    private func setZoom(_ z: CGFloat) {
        let new = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, z))
        offset.width *= new / zoom
        offset.height *= new / zoom
        zoom = new
    }

    private var canvas: some View {
        GeometryReader { geo in
            let g = geometry(geo.size)
            let key = EdgeRaster.Key(snapshot: snapshot.id, scale: EdgeRaster.quantize(baseScale(geo.size)), dark: colorScheme == .dark)
            GraphDrawing(snapshot: snapshot, raster: raster ?? initialRaster, selection: selection, focusSection: focusSection,
                         center: g.center, scale: g.scale, origin: origin)
                .equatable()
                .contentShape(Rectangle())
                .gesture(DragGesture().updating($drag) { v, s, _ in s = v.translation }.onEnded { v in
                    offset.width += v.translation.width
                    offset.height += v.translation.height
                })
                .simultaneousGesture(MagnifyGesture().updating($pinch) { v, s, _ in
                    s = min(Self.zoomRange.upperBound / zoom, max(Self.zoomRange.lowerBound / zoom, v.magnification))
                }.onEnded { v in setZoom(zoom * v.magnification) })
                .task(id: key) { await rasterize(key) }
                .onTapGesture(coordinateSpace: .local) { loc in
                    if let i = nearest(loc, g) { selection = snapshot.nodes[i].pageId }
                }
                .onContinuousHover { phase in
                    if case .active(let loc) = phase { hovered = nearest(loc, g) } else { hovered = nil }
                }
                .accessibilityElement()
                .accessibilityLabel("Граф перелинковки: \(snapshot.nodes.count) страниц, \(snapshot.edges.count) связей")
        }
        .frame(minHeight: 200)
        .background(Color(nsColor: .textBackgroundColor))
    }

    /// Картинка связей под новый граф или масштаб. При смене масштаба – пауза 0,1 с: пока тянут край окна
    /// или жмут «+», масштаб меняется много раз подряд, рисуем один раз по последнему, а до того кадр
    /// растягивает прежнюю картинку. Новый граф рисуется сразу: старая картинка к нему не подходит.
    private func rasterize(_ key: EdgeRaster.Key) async {
        if raster?.key == key { return }
        if raster?.key.snapshot == key.snapshot { try? await Task.sleep(for: .milliseconds(100)) }
        guard !Task.isCancelled else { return }
        raster = EdgeRaster.render(snapshot, key: key, pixelsPerPoint: displayScale)
    }

    private func nearest(_ loc: CGPoint, _ g: (center: CGPoint, scale: CGFloat)) -> Int? {
        var best: (Int, CGFloat)?
        for (i, n) in snapshot.nodes.enumerated() {
            let c = GraphDrawing.point(n, center: g.center, scale: g.scale)
            let d = hypot(c.x - loc.x, c.y - loc.y)
            if d <= radius(n) + 4, d < (best?.1 ?? .infinity) { best = (i, d) }
        }
        return best?.0
    }

    private func label(_ url: String) -> String { URLNormalizer.pathDisplay(url, origin: origin) }

    @ViewBuilder private var hoverCard: some View {
        if let i = hovered, i < snapshot.nodes.count {
            let n = snapshot.nodes[i]
            VStack(alignment: .leading, spacing: 2) {
                Text(label(n.url)).font(.callout).lineLimit(1).truncationMode(.middle)
                Text("вес \(PageRow.formatWeight(n.weight)) · место \(n.rank) из \(snapshot.total) · глубина \(n.depth.map(String.init) ?? "–")")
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

/// Легенда разделов и доли утечки веса. Отдельное вью со сравнением: при наведении мыши и перетаскивании
/// не пересобирается. Без ScrollView и Button: так легенда видна и в снимке `--render-graph`
/// (ImageRenderer не рисует элементы AppKit).
private struct GraphLegend: View, Equatable {
    let snapshot: GraphSnapshot
    let focus: Int?
    let onFocus: (Int) -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool { a.snapshot.id == b.snapshot.id && a.focus == b.focus }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 12) {
                Text("Разделы:").foregroundStyle(.secondary)
                ForEach(Array(snapshot.sections.enumerated()), id: \.offset) { i, name in
                    item(i, name)
                }
                if snapshot.nodes.contains(where: { $0.section < 0 }) { item(-1, "прочие") }
                Spacer(minLength: 0)
            }
            Text("Размер узла – вес, 1 – средняя страница. \(leaksText)")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("Доли веса всех страниц, которые за один шаг уходят не на страницы сайта")
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private func item(_ i: Int, _ name: String) -> some View {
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
        a.snapshot.id == b.snapshot.id && a.sitemapLoaded == b.sitemapLoaded && a.origin == b.origin && a.selection == b.selection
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

/// Связи графа, нарисованные заранее в картинку (P-18: от 30 кадров в секунду, цель – 60). Обводка 77 тысяч
/// отрезков на 1000 узлах `/gen/` занимает 16–19 мс – целый кадр, поэтому в кадре картинка только сдвигается
/// и растягивается, а заново рисуется после смены графа, масштаба или темы. Рисует SwiftUI (ImageRenderer):
/// CoreGraphics в фоне обводит тот же путь за 250 мс (замер 2026-12-17).
struct EdgeRaster {
    let image: CGImage
    let key: Key

    struct Key: Hashable, Sendable {
        var snapshot: UUID
        /// Точек экрана на единицу раскладки, ступенями по 5 %: на мелком изменении окна картинка не перерисовывается.
        var scale: CGFloat
        var dark: Bool
    }

    /// Квадрат раскладки с полями: узлы лежат в [-1, 1].
    static let extent: CGFloat = 2.1
    /// Предел стороны картинки в пикселях (16 МБ): так картинка рисуется не дольше кадра на 30 кадров в секунду.
    /// При увеличении больше примерно ×1,4 связи (кроме связей выбранной страницы) мягче, узлы и подписи – чёткие.
    static let maxSide: CGFloat = 2048

    static func quantize(_ scale: CGFloat) -> CGFloat { pow(1.05, (log(max(scale, 1)) / log(1.05)).rounded()) }

    @MainActor static func render(_ s: GraphSnapshot, key: Key, pixelsPerPoint: CGFloat) -> EdgeRaster? {
        let side = extent * key.scale
        let color: Color = key.dark ? .white.opacity(0.08) : .black.opacity(0.07)
        let canvas = Canvas { ctx, _ in
            var path = Path()
            for e in s.edges {
                let a = s.nodes[Int(e.a)], b = s.nodes[Int(e.b)]
                path.move(to: CGPoint(x: side / 2 + a.x * key.scale, y: side / 2 + a.y * key.scale))
                path.addLine(to: CGPoint(x: side / 2 + b.x * key.scale, y: side / 2 + b.y * key.scale))
            }
            ctx.stroke(path, with: .color(color), lineWidth: 0.5)
        }
        .frame(width: side, height: side)
        let r = ImageRenderer(content: canvas)
        r.scale = min(pixelsPerPoint, maxSide / side)
        return r.cgImage.map { EdgeRaster(image: $0, key: key) }
    }
}

/// Холст графа. Отдельное вью со сравнением: при наведении мыши меняется только подсказка, холст
/// не перерисовывается. Кадр: готовая картинка связей, связи выбранной страницы, узлы – одной заливкой на цвет.
struct GraphDrawing: View, Equatable {
    let snapshot: GraphSnapshot
    let raster: EdgeRaster?
    let selection: Int32?
    let focusSection: Int?
    let center: CGPoint
    let scale: CGFloat
    let origin: String

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.snapshot.id == b.snapshot.id && a.raster?.key == b.raster?.key && a.selection == b.selection
            && a.focusSection == b.focusSection && a.center == b.center && a.scale == b.scale && a.origin == b.origin
    }

    static func radius(_ n: GraphSnapshot.Node, max: Double) -> CGFloat { 3 + 15 * CGFloat((n.weight / Swift.max(max, 1e-9)).squareRoot()) }

    static func point(_ n: GraphSnapshot.Node, center: CGPoint, scale: CGFloat) -> CGPoint {
        CGPoint(x: center.x + CGFloat(n.x) * scale, y: center.y + CGFloat(n.y) * scale)
    }

    private func dimmed(_ n: GraphSnapshot.Node) -> Bool { focusSection.map { $0 != n.section } ?? false }

    var body: some View {
        Canvas { ctx, _ in
            let nodes = snapshot.nodes
            let maxWeight = nodes.first?.weight ?? 1
            func p(_ n: GraphSnapshot.Node) -> CGPoint { Self.point(n, center: center, scale: scale) }
            if let r = raster, r.key.snapshot == snapshot.id {
                let side = EdgeRaster.extent * scale
                ctx.draw(Image(decorative: r.image, scale: 1), in: CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side))
            }
            // Связи выбранной страницы – ярче.
            if let sel = selection, let si = nodes.firstIndex(where: { $0.pageId == sel }) {
                var own = Path()
                for e in snapshot.edges where Int(e.a) == si || Int(e.b) == si {
                    own.move(to: p(nodes[Int(e.a)]))
                    own.addLine(to: p(nodes[Int(e.b)]))
                }
                ctx.stroke(own, with: .color(.accentColor.opacity(0.7)), lineWidth: 1)
            }
            // Узлы – одной заливкой на раздел: разделы по убыванию веса, мелкие разделы поверх крупных.
            var fills: [Int: Path] = [:], faded: [Int: Path] = [:]
            for n in nodes {
                let r = Self.radius(n, max: maxWeight), c = p(n)
                let rect = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
                if dimmed(n) { faded[n.section, default: Path()].addEllipse(in: rect) } else { fills[n.section, default: Path()].addEllipse(in: rect) }
            }
            for (section, path) in faded.sorted(by: { $0.key < $1.key }) {
                ctx.fill(path, with: .color(GraphPicture.color(section).opacity(0.15)))
            }
            for (section, path) in fills.sorted(by: { ($0.key < 0 ? Int.max : $0.key) < ($1.key < 0 ? Int.max : $1.key) }) {
                ctx.fill(path, with: .color(GraphPicture.color(section).opacity(0.85)))
            }
            if let sel = selection, let n = nodes.first(where: { $0.pageId == sel }) {
                let r = Self.radius(n, max: maxWeight) + 3, c = p(n)
                ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(.primary), lineWidth: 2)
            }
            // Подписи у самых весомых, если не налезают на уже подписанные.
            var placed: [CGPoint] = []
            for n in nodes.prefix(20) where !dimmed(n) && placed.count < 10 {
                let c = p(n)
                let at = CGPoint(x: c.x, y: c.y + Self.radius(n, max: maxWeight) + 7)
                guard !placed.contains(where: { abs($0.x - at.x) < 90 && abs($0.y - at.y) < 14 }) else { continue }
                placed.append(at)
                ctx.draw(Text(URLNormalizer.pathDisplay(n.url, origin: origin)).font(.caption2).foregroundStyle(.primary), at: at)
            }
        }
    }
}

/// `--render-graph`: снимок графа обхода в PNG через ImageRenderer, без окна.
@MainActor
enum GraphRender {
    static func run(_ args: [String]) -> Int32 {
        guard args.count >= 2 else {
            FileHandle.standardError.write(Data("SEOpars --render-graph <обход.seocrawl> <картинка.png> [страниц]\n".utf8))
            return 1
        }
        do {
            let data = CrawlData(stored: try CrawlStore.open(at: URL(fileURLWithPath: args[0]), readOnly: true).load())
            let analysis = CrawlAnalyzer.analyze(data)
            guard let s = GraphLayout.snapshot(data, analysis, limit: args.count > 2 ? Int(args[2]) ?? 300 : 300) else {
                FileHandle.standardError.write(Data("Веса нет: обход в режиме списка URL\n".utf8))
                return 1
            }
            let origin = data.startId.flatMap { CrawlScope.origin(of: data.url($0)) }.map(URLNormalizer.display) ?? ""
            let selected = s.nodes.first?.pageId
            // Холст в снимке – около 1200×730 (под ним легенда и сироты): картинка связей под этот масштаб.
            let key = EdgeRaster.Key(snapshot: s.id, scale: EdgeRaster.quantize(730 / 2 * 0.9), dark: false)
            let view = GraphPicture(snapshot: s, origin: origin, sitemapLoaded: !data.sitemapIds.isEmpty, selection: .constant(selected),
                                    initialRaster: EdgeRaster.render(s, key: key, pixelsPerPoint: 2))
                .frame(width: 1200, height: 800)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let cg = renderer.cgImage,
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return 1 }
            try png.write(to: URL(fileURLWithPath: args[1]))
            print("Граф: \(s.nodes.count) из \(s.total) страниц, \(s.edges.count) связей, сирот \(s.orphans.count) → \(args[1])")
            frameTiming(s, origin: origin, selected: selected)
            return 0
        } catch {
            FileHandle.standardError.write(Data("Ошибка: \(error)\n".utf8))
            return 1
        }
    }

    /// Время кадра холста 1200×800 в Retina: 20 кадров со сдвигом и масштабом, как при перетаскивании и жесте.
    /// ImageRenderer с чтением пикселей – с запасом: в окне кадр не копируется в память. Бюджет: 33 мс – 30 кадров,
    /// 16,7 мс – 60. Отдельно – растеризация связей в фоне (раз на граф и масштаб).
    static func frameTiming(_ s: GraphSnapshot, origin: String, selected: Int32?) {
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        func rasterTime(_ scale: CGFloat) -> (EdgeRaster?, Double) {
            var times: [Double] = []
            var raster: EdgeRaster?
            for _ in 0..<5 {
                let t0 = clock.now
                raster = EdgeRaster.render(s, key: EdgeRaster.Key(snapshot: s.id, scale: EdgeRaster.quantize(scale), dark: false), pixelsPerPoint: 2)
                _ = raster?.image.dataProvider?.data.map(CFDataGetLength)  // растеризация, если картинка ленивая
                times.append(ms(clock.now - t0))
            }
            return (raster, times.sorted()[2])
        }
        let (raster, rasterDefault) = rasterTime(360)
        let (_, rasterZoomed) = rasterTime(360 * 8)
        func measure(_ name: String, focus: Int?) {
            var times: [Double] = []
            for i in 0..<21 {
                // Первый кадр тоже в счёт: в нём картинка связей выводится впервые.
                let center = CGPoint(x: 600 + Double(i * 7), y: 400 - Double(i * 5))
                let canvas = GraphDrawing(snapshot: s, raster: raster, selection: selected, focusSection: focus, center: center,
                                          scale: 360 * (1 + Double(i) / 40), origin: origin)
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
        measure("кадр со сдвигом и масштабом", focus: nil)
        measure("то же с выделенным разделом", focus: 0)
        print(String(format: "  картинка связей (раз на граф и масштаб): %.1f мс, при наибольшем увеличении %.1f мс", rasterDefault, rasterZoomed))
    }
}
