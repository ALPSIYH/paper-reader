// swift-tools-version:5.9
import PackageDescription

// 两端共用的同步规则（条文见 _设计_20261215_G8a两端同步/数据格式与合并规则.md）。不依赖内核、数据库与界面。
// 编译的中间文件放 ~/Library/Caches/ReaderSync-build，不进 iCloud（见 README.md）
let package = Package(
    name: "ReaderSync",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "ReaderSync", targets: ["ReaderSync"])],
    targets: [
        .target(name: "ReaderSync"),
        .testTarget(name: "ReaderSyncTests", dependencies: ["ReaderSync"], resources: [.copy("Fixtures")]),
        // 不用 @testable，存储用系统的 SQLite：照两端接入时的用法走一遍公开的接口
        .testTarget(name: "ReaderSyncPublicTests", dependencies: ["ReaderSync"]),
    ]
)
