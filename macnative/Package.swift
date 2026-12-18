// swift-tools-version:6.0
// 文献阅读器 · 原生 Mac 版（SwiftUI + 进程内 ReaderCore）。
import PackageDescription

let package = Package(
    name: "PaperReaderMac",
    platforms: [.macOS("26.0")],
    dependencies: [.package(path: "../swiftcore/ReaderCore")],
    targets: [
        .executableTarget(
            name: "PaperReaderMac",
            dependencies: [.product(name: "ReaderCore", package: "ReaderCore")],
            path: "Sources",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LibraryFilterTests",
            dependencies: ["PaperReaderMac"],
            path: "Tests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
