import SwiftUI

/// Цвет текста статусов: коды ответа, счётчики, плитки, отклонения длины, уровни заголовков (P-747-6).
/// Системные цвета рассчитаны на заливку и значки: текстом на белом они дают 2,2–4,2:1 при норме WCAG AA 4,5:1.
/// Поэтому в светлой теме они затемнены до 4,5:1 и выше на всех фонах, где стоят: белая и чередующаяся строка, строка,
/// выделенная без фокуса, окно, плитка, свой бейдж. В тёмной теме – как есть. На синем выделении тёмный цвет пропал бы,
/// там текст белый, как в остальных ячейках. Замеры – scripts/measure-contrast.swift и DESIGN-SYSTEM-2026-11-09.md.
struct StatusColor: ShapeStyle {
    /// Системный цвет: им же заливаются фоны.
    let base: Color
    /// Доля чёрного в светлой теме.
    let darken: Double

    static let ok = StatusColor(base: .green, darken: 0.35)
    static let warning = StatusColor(base: .orange, darken: 0.35)
    static let error = StatusColor(base: .red, darken: 0.25)
    static let blue = StatusColor(base: .blue, darken: 0.25)
    static let purple = StatusColor(base: .purple, darken: 0.25)
    /// Обычный и приглушённый текст там, где цвет зависит от значения.
    static let plain = StatusColor(base: .primary, darken: 0)
    static let muted = StatusColor(base: .secondary, darken: 0)

    func resolve(in environment: EnvironmentValues) -> Color {
        guard darken > 0 else { return base }
        if environment.backgroundProminence == .increased { return .white }
        return environment.colorScheme == .dark ? base : base.mix(with: .black, by: darken)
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
