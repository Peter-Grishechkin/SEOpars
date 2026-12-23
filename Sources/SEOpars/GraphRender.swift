import SEOparsCore
import SwiftUI

// Граф без вкладки: счётчик кадров в окне, снимок и время кадра из командной строки.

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

struct FrameRateLabel: View {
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
            FileHandle.standardError.write(Data("Ошибка: \(error.localizedDescription)\n".utf8))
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
                times.append(WindowRender.ms(clock.now - t0))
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
                times.append(WindowRender.ms(clock.now - t0))
                if i == 0, bytes == 0 { print("  пиксели не получены") }
            }
            times.sort()
            let median = times[times.count / 2], worst = times.last ?? 0
            print(String(format: "  %@: медиана %.1f мс (%.0f кадров/с), худший %.1f мс", name, median, 1000 / median, worst))
        }
        measure("то же без выбранной страницы", raster: s.isDense ? nil : raster, selected: nil)
        let t0 = clock.now
        for _ in 0..<5 { _ = base.arranged(collapsed: base.sections.last.map { [$0] } ?? [], moved: [base.nodes[0].pageId: SIMD2(0.5, 0.5)]) }
        print(String(format: "  новый вид после сдвига узла или сворачивания раздела: %.1f мс", WindowRender.ms(clock.now - t0) / 5))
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
