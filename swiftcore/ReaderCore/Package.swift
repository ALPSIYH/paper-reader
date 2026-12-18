// swift-tools-version:5.9
import PackageDescription

// 共用内核：电脑版和手机版都用的那一半（不依赖界面）。编译的中间文件放 ~/Library/Caches，不进 iCloud（见 build.sh）
// ReaderSync：两端共用的同步规则，内核里的 Sync*.swift 把它接到数据库上
let package = Package(
    name: "ReaderCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "ReaderCore", targets: ["ReaderCore"])],
    dependencies: [.package(path: "../ReaderSync")],
    targets: [
        .target(name: "ReaderCore", dependencies: ["ReaderSync"], exclude: ["Shared/manifest.json"], swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
        .testTarget(name: "ReaderCoreTests", dependencies: ["ReaderCore"]),
    ]
)
