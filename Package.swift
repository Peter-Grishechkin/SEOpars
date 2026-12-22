// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SEOpars",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "SEOpars", targets: ["SEOpars"]),
        .executable(name: "seopars-cli", targets: ["seopars-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/scinfu/SwiftSoup.git", from: "2.7.0"),
        // Обновление приложения (P-634): та же версия, что в Limitwick. CLI и тесты её не линкуют.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(
            name: "SEOparsCore",
            dependencies: ["SwiftSoup"],
            linkerSettings: [.linkedLibrary("sqlite3"), .linkedLibrary("z")]
        ),
        // Отрисовка страницы через WKWebView (P-30) – отдельно от ядра, чтобы CLI не линковал WebKit.
        .target(name: "SEOparsRender", dependencies: ["SEOparsCore"]),
        .executableTarget(
            name: "SEOpars",
            dependencies: ["SEOparsCore", "SEOparsRender", .product(name: "Sparkle", package: "Sparkle")],
            // Sparkle.framework лежит в Contents/Frameworks собранного приложения (scripts/build-app.sh).
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(name: "seopars-cli", dependencies: ["SEOparsCore"]),
        // Стенд замеров памяти и скорости (P-1), не входит в приложение и релиз.
        .executableTarget(name: "seopars-bench", dependencies: ["SEOparsCore"]),
        .testTarget(name: "SEOparsCoreTests", dependencies: ["SEOparsCore", "SEOparsRender"]),
    ]
)
