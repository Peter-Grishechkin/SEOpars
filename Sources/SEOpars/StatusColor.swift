import SwiftUI

/// Цвет текста статусов: коды ответа, счётчики, плитки, отклонения длины, уровни заголовков (P-747-6).
/// Системные цвета рассчитаны на заливку и значки: текстом на белом они дают 2,2–4,2:1 при норме WCAG AA 4,5:1.
/// Поэтому в светлой теме они затемнены, а в тёмной осветлены (P-747-14) до 4,5:1 и выше на всех фонах, где стоят: белая
/// и чередующаяся строка, строка, выделенная без фокуса, окно, плитка, свой бейдж. На синем выделении такой цвет пропал бы,
/// там текст белый, как в остальных ячейках.
/// Замеры – scripts/measure-contrast.swift и docs/DESIGN-SYSTEM-2026-11-09.md.
struct StatusColor: ShapeStyle, Hashable {
    /// Системный цвет: им же заливаются фоны.
    let base: Color
    /// Доля чёрного в светлой теме.
    let darken: Double
    /// Доля белого в тёмной теме.
    let lighten: Double

    static let ok = StatusColor(base: .green, darken: 0.35, lighten: 0.1)
    static let warning = StatusColor(base: .orange, darken: 0.35, lighten: 0.2)
    static let error = StatusColor(base: .red, darken: 0.25, lighten: 0.4)
    static let blue = StatusColor(base: .blue, darken: 0.25, lighten: 0.35)
    static let purple = StatusColor(base: .purple, darken: 0.25, lighten: 0.4)
    /// Значки важности (P-747-15, P-747-19): графике хватает 3:1, поэтому они ближе к системным цветам, чем текст.
    static let errorIcon = StatusColor(base: .red, darken: 0.1, lighten: 0.1)
    static let warningIcon = StatusColor(base: .orange, darken: 0.22, lighten: 0)
    static let noticeIcon = StatusColor(base: .blue, darken: 0.1, lighten: 0.1)
    /// Обычный и приглушённый текст там, где цвет зависит от значения.
    static let plain = StatusColor(base: .primary, darken: 0, lighten: 0)
    static let muted = StatusColor(base: .secondary, darken: 0, lighten: 0)

    func resolve(in environment: EnvironmentValues) -> Color {
        guard darken > 0 else { return base }
        if environment.backgroundProminence == .increased { return .white }
        return environment.colorScheme == .dark ? base.mix(with: .white, by: lighten) : base.mix(with: .black, by: darken)
    }

    /// Тот же цвет для ячеек ленивой таблицы (AppKit), меняется вместе с темой. Белый на выделении ставит сама ячейка.
    var nsColor: NSColor {
        if self == .plain { return .labelColor }
        if self == .muted { return .secondaryLabelColor }
        return NSColor(name: nil) { appearance in
            var environment = EnvironmentValues()
            environment.colorScheme = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
            return NSColor(cgColor: resolve(in: environment).resolve(in: environment).cgColor) ?? .labelColor
        }
    }

    /// Компонент «Код ответа» в Penpot: 2xx – `color.status.ok`, 3xx – `redirect`, 4xx/5xx и ошибка соединения – `error`.
    /// Без ответа (не проверялся) – основной цвет текста.
    static func of(_ status: Int, failed: Bool = false) -> StatusColor {
        switch status {
        case 200..<300: .ok
        case 300..<400, 429: .warning  // 429 – не проверено, а не ошибка (P-4)
        case 400...: .error
        default: failed ? .error : .plain
        }
    }
}
