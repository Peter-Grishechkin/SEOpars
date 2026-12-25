// Контраст текста статусов по формуле WCAG: как было (системный цвет) и как стало (Sources/SEOpars/StatusColor.swift).
// Числа – в docs/DESIGN-SYSTEM-2026-11-09.md, раздел «Наблюдения». Код 1, если текст где-то ниже 4,5:1 или значок важности
// ниже 3:1.
// Собирать с версией SDK 15.0, как её записывает в приложение SwiftPM (vtool -show-build): по ней macOS выбирает
// палитру, и у программы со свежим SDK фон окна белый, а у SEOpars – #ECECEC (проверено 2026-12-21, macOS 27).
// Запуск: source scripts/sdk.sh; swiftc -parse-as-library -sdk "${SDKROOT:-$(xcrun --show-sdk-path)}" -target arm64-apple-macosx15.0 -Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker 15.0 scripts/measure-contrast.swift Sources/SEOpars/StatusColor.swift -o build/contrast && build/contrast

import AppKit
import SwiftUI

typealias RGB = [Double]

@main struct MeasureContrast {
    static func luminance(_ c: RGB) -> Double {
        let l = c.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
    }

    static func contrast(_ a: RGB, _ b: RGB) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    static func over(_ top: RGB, _ alpha: Double, _ bottom: RGB) -> RGB { zip(top, bottom).map { $0 * alpha + $1 * (1 - alpha) } }

    static func system(_ c: NSColor, on bottom: RGB, _ name: NSAppearance.Name) -> RGB {
        var r: RGB = []
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
            let s = c.usingColorSpace(.sRGB)!
            r = over([s.redComponent, s.greenComponent, s.blueComponent], s.alphaComponent, bottom)
        }
        return r
    }

    static func resolved(_ c: Color, _ env: EnvironmentValues) -> RGB {
        let r = c.resolve(in: env)
        // Осветлённый красный чуть выходит за sRGB: считаем, как на обычном экране, где он обрежется.
        return [r.red, r.green, r.blue].map { min(1, max(0, Double($0))) }
    }

    static func hex(_ c: RGB) -> String { "#" + c.map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined() }

    static func main() {
        var failed = false
        for (title, scheme, name) in [("Светлая тема", ColorScheme.light, NSAppearance.Name.aqua), ("Тёмная тема", .dark, .darkAqua)] {
            let ink: RGB = scheme == .light ? [0, 0, 0] : [1, 1, 1]
            let window = system(.windowBackgroundColor, on: ink, name)
            let row = system(.controlBackgroundColor, on: ink, name)
            let backgrounds: [(String, RGB)] = [
                ("строка", row),
                ("чередующаяся", system(NSColor.alternatingContentBackgroundColors[1], on: row, name)),
                ("выделена без фокуса", system(.unemphasizedSelectedContentBackgroundColor, on: row, name)),
                ("окно", window),
                ("плитка", over(ink, 0.049, window)),  // .quaternary.opacity(0.5)
            ]
            let selection = system(.selectedContentBackgroundColor, on: row, name)
            var env = EnvironmentValues()
            env.colorScheme = scheme
            var selected = env
            selected.backgroundProminence = .increased
            print("== \(title): " + backgrounds.map { "\($0.0) \(hex($0.1))" }.joined(separator: ", ") + ", выделение \(hex(selection))")
            // Норма WCAG: 4,5:1 для текста, 3:1 для значка.
            let colors: [(String, StatusColor, Double)] = [
                ("зелёный", .ok, 4.5), ("оранжевый", .warning, 4.5), ("красный", .error, 4.5), ("синий", .blue, 4.5), ("фиолетовый", .purple, 4.5),
                ("значок ошибки", .errorIcon, 3), ("значок предупреждения", .warningIcon, 3), ("значок замечания", .noticeIcon, 3),
            ]
            for (label, status, norm) in colors {
                let (old, new) = (resolved(status.base, env), resolved(status.resolve(in: env), env))
                let badge = over(old, 0.2, window)
                print("\(label) \(hex(old)) → \(hex(new))")
                func line(_ place: String, _ before: Double, _ after: Double) {
                    if after < norm { failed = true }
                    print("  \(place): " + String(format: "%.2f → %.2f", before, after))
                }
                for (place, b) in backgrounds { line(place, contrast(old, b), contrast(new, b)) }
                if norm != 3 { line("бейдж H1–H6", contrast(old, badge), contrast(new, badge)) }
                line("выделенная строка", contrast(old, selection), contrast(resolved(status.resolve(in: selected), selected), selection))
            }
        }
        exit(failed ? 1 : 0)
    }
}
