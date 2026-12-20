import Foundation
import Metal

/// Силовая раскладка на графических ядрах процессора: те же силы, что в `GraphLayout.layout`, но все пары узлов
/// считаются параллельно. 5 000 узлов и 300 шагов – 0,15 с против 8 с на одном ядре (замер 2026-12-20, M3).
/// Нет Metal или расчёт не удался – nil, и `GraphLayout` считает сам.
enum GPULayout {
    /// Меньше узлов – процессор справляется за миллисекунды, а запуск Metal дороже.
    static let minNodes = 400

    private struct Engine: @unchecked Sendable {
        let queue: MTLCommandQueue
        let step: MTLComputePipelineState
    }

    private static let engine: Engine? = {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: source, options: nil), let function = library.makeFunction(name: "layoutStep"),
              let step = try? device.makeComputePipelineState(function: function) else { return nil }
        return Engine(queue: queue, step: step)
    }()

    private struct Parameters {
        var count: UInt32
        /// Расстояние, на котором силы уравновешены.
        var k: Float
        var attraction: Float
        var gravity: Float
        /// Наибольший сдвиг за шаг.
        var temperature: Float
    }

    /// Исходник собирается при первом расчёте: так пакету не нужны ни Xcode, ни файл .metallib.
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Parameters { uint count; float k; float attraction; float gravity; float temperature; };
    kernel void layoutStep(device float2 *next [[buffer(0)]], const device float2 *at [[buffer(1)]], constant Parameters &s [[buffer(2)]],
                           const device uint *start [[buffer(3)]], const device uint *other [[buffer(4)]], uint i [[thread_position_in_grid]]) {
        float2 p = at[i], f = -s.gravity * p;
        float k2 = s.k * s.k;
        for (uint j = 0; j < s.count; j++) {
            float2 d = p - at[j];
            float d2 = dot(d, d);
            if (d2 < 1e-12) {
                // Узлы в одной точке расходятся в разные стороны.
                if (i == j) continue;
                d = (i < j ? 1e-3 : -1e-3) * float2(float((min(i, j) * 7 + max(i, j)) % 13) - 6, 1);
                d2 = dot(d, d);
            }
            f += d * (k2 / d2);
        }
        for (uint e = start[i]; e < start[i + 1]; e++) {
            float2 d = p - at[other[e]];
            f -= d * (s.attraction * length(d) / s.k);
        }
        float size = length(f);
        next[i] = size > 0 ? clamp(p + f / size * min(size, s.temperature), -1.0, 1.0) : p;
    }
    """

    static func run(x: [Double], y: [Double], edges: [GraphSnapshot.Edge], k: Double, attraction: Double, gravity: Double,
                    temperature: (Int) -> Double, iterations: Int) -> (x: [Double], y: [Double])? {
        let n = x.count
        guard n > 0, let engine else { return nil }
        // Соседи узла подряд: start[i] ..< start[i + 1].
        var start = [UInt32](repeating: 0, count: n + 1)
        for e in edges { start[Int(e.a) + 1] += 1; start[Int(e.b) + 1] += 1 }
        for i in 0..<n { start[i + 1] += start[i] }
        var fill = start, other = [UInt32](repeating: 0, count: max(1, 2 * edges.count))
        for e in edges {
            other[Int(fill[Int(e.a)])] = UInt32(e.b)
            fill[Int(e.a)] += 1
            other[Int(fill[Int(e.b)])] = UInt32(e.a)
            fill[Int(e.b)] += 1
        }
        let points = zip(x, y).map { SIMD2(Float($0), Float($1)) }, device = engine.queue.device, bytes = n * MemoryLayout<SIMD2<Float>>.stride
        guard var now = device.makeBuffer(bytes: points, length: bytes, options: .storageModeShared),
              var next = device.makeBuffer(length: bytes, options: .storageModeShared),
              let starts = device.makeBuffer(bytes: start, length: start.count * 4, options: .storageModeShared),
              let others = device.makeBuffer(bytes: other, length: other.count * 4, options: .storageModeShared) else { return nil }
        // Порциями по несколько миллисекунд: окна рисуются на тех же ядрах и не должны ждать.
        let portion = max(1, min(20, 200_000_000 / (n * n)))
        var step = 0
        while step < iterations {
            guard let commands = engine.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
            encoder.setComputePipelineState(engine.step)
            encoder.setBuffer(starts, offset: 0, index: 3)
            encoder.setBuffer(others, offset: 0, index: 4)
            for s in step..<min(step + portion, iterations) {
                var p = Parameters(count: UInt32(n), k: Float(k), attraction: Float(attraction), gravity: Float(gravity), temperature: Float(temperature(s)))
                encoder.setBuffer(next, offset: 0, index: 0)
                encoder.setBuffer(now, offset: 0, index: 1)
                encoder.setBytes(&p, length: MemoryLayout<Parameters>.stride, index: 2)
                encoder.dispatchThreads(MTLSize(width: n, height: 1, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: engine.step.threadExecutionWidth, height: 1, depth: 1))
                swap(&now, &next)
            }
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            if commands.status != .completed { return nil }
            step += portion
        }
        let result = UnsafeBufferPointer(start: now.contents().bindMemory(to: SIMD2<Float>.self, capacity: n), count: n)
        guard result.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        return (result.map { Double($0.x) }, result.map { Double($0.y) })
    }
}
