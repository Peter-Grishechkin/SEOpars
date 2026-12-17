// Рисует иконку приложения и собирает Resources/AppIcon.icns: лупа над графом ссылок сайта.
// Запуск из корня репозитория:
// source scripts/sdk.sh; swiftc -sdk "${SDKROOT:-$(xcrun --show-sdk-path)}" scripts/make-icon.swift -o build/make-icon && build/make-icon
// Готовый .icns лежит в Git: build-app.sh его только копирует, перерисовывать нужно лишь после правки этого файла.

import AppKit
import SwiftUI

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

// Всё рисуется в координатах холста 1024×1024, ось y вниз. px – размер картинки в пикселях.
func drawIcon(_ ctx: CGContext, px: CGFloat) {
    let k = px / 1024
    let small = px <= 64  // на мелких размерах фон без деталей, линии толще
    ctx.translateBy(x: 0, y: px)
    ctx.scaleBy(x: k, y: -k)

    // Подложка: поля 100 и скругление сняты с системных иконок macOS 27 (Заметки, Safari), замер 2026-12-17.
    let plate = Path(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerRadius: 215, style: .continuous).cgPath
    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let fill = CGGradient(colorsSpace: space, colors: [rgb(0x4A9BFF), rgb(0x1D5FE8), rgb(0x1238B0)] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(fill, start: CGPoint(x: 300, y: 100), end: CGPoint(x: 724, y: 924), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let glow = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.22), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 330, y: 220), startRadius: 0, endCenter: CGPoint(x: 330, y: 220), endRadius: 560, options: [])

    let root = CGPoint(x: 476, y: 352), left = CGPoint(x: 370, y: 556), right = CGPoint(x: 582, y: 556)

    // Остальной сайт за лупой: бледные страницы и ссылки.
    if !small {
        let far: [(CGPoint, CGPoint)] = [
            (root, CGPoint(x: 800, y: 226)), (root, CGPoint(x: 190, y: 262)),
            (left, CGPoint(x: 196, y: 762)), (CGPoint(x: 196, y: 762), CGPoint(x: 420, y: 868)),
            (CGPoint(x: 800, y: 226), CGPoint(x: 850, y: 470)),
        ]
        ctx.setStrokeColor(rgb(0xFFFFFF, 0.26))
        ctx.setLineWidth(14)
        ctx.setLineCap(.round)
        for (a, b) in far { ctx.move(to: a); ctx.addLine(to: b) }
        ctx.strokePath()
        ctx.setFillColor(rgb(0xBFD9FF))
        for (p, r) in [(CGPoint(x: 800, y: 226), 34.0), (CGPoint(x: 190, y: 262), 28.0), (CGPoint(x: 196, y: 762), 34.0), (CGPoint(x: 420, y: 868), 26.0), (CGPoint(x: 850, y: 470), 24.0)] {
            ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
        }
    }
    // Светлая кромка сверху, как у системных иконок.
    let rim = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.5), rgb(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.addPath(plate)
    ctx.setLineWidth(10)  // половина обводки срезана клипом подложки
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(rim, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 520), options: [])
    ctx.restoreGState()

    // Лупа.
    let c = CGPoint(x: 476, y: 468), radius: CGFloat = 232
    let ring: CGFloat = small ? 76 : 56, handle: CGFloat = small ? 104 : 84
    let lens = CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)
    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()
    ctx.setFillColor(rgb(0x0A2A8C, 0.34))  // стекло затемняет фон, чтобы граф внутри читался
    ctx.fillEllipse(in: lens)
    ctx.setShadow(offset: CGSize(width: 0, height: -14 * k), blur: 30 * k, color: rgb(0x061A5C, 0.45))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setStrokeColor(rgb(0xFFFFFF))
    ctx.setLineCap(.round)
    ctx.setLineWidth(handle)
    let d = (radius + ring / 2 + handle / 2 - 12) / 2.squareRoot()
    ctx.move(to: CGPoint(x: c.x + d, y: c.y + d))
    ctx.addLine(to: CGPoint(x: 788, y: 780))
    ctx.strokePath()
    ctx.setLineWidth(ring)
    ctx.strokeEllipse(in: lens)
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // Граф в лупе: главная и две страницы, одна с проблемой.
    if !small {
        ctx.setStrokeColor(rgb(0xFFFFFF))
        ctx.setLineWidth(20)
        ctx.setLineCap(.round)
        ctx.move(to: left); ctx.addLine(to: root); ctx.addLine(to: right)
        ctx.strokePath()
    }
    let nodes: [(CGPoint, CGFloat, UInt32)] = small
        ? [(CGPoint(x: c.x, y: c.y), 84, 0xFF9F0A)]
        : [(root, 50, 0xFFFFFF), (left, 44, 0xFFFFFF), (right, 44, 0xFF9F0A)]
    for (p, r, color) in nodes {
        ctx.setFillColor(rgb(color))
        ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
    }
}

func png(_ px: Int) -> Data {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    drawIcon(ctx, px: CGFloat(px))
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: "build/AppIcon.iconset")
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
try fm.createDirectory(atPath: "Resources", withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    try png(pt).write(to: iconset.appendingPathComponent("icon_\(pt)x\(pt).png"))
    try png(pt * 2).write(to: iconset.appendingPathComponent("icon_\(pt)x\(pt)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil завершился с кодом \(iconutil.terminationStatus)") }
print("Готово: Resources/AppIcon.icns")
