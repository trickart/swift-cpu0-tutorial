// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "cpu0sim",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "cpu0sim", targets: ["cpu0sim"]),
        .library(name: "Cpu0Core", targets: ["Cpu0Core"]),
    ],
    targets: [
        // CPU 本体・メモリ・ELF ローダ・逆アセンブラ (UI を持たないライブラリ)
        .target(name: "Cpu0Core"),
        // コマンドラインツール (トレース表示、対話デバッガ)
        .executableTarget(name: "cpu0sim", dependencies: ["Cpu0Core"]),
        .testTarget(name: "Cpu0CoreTests", dependencies: ["Cpu0Core"]),
    ]
)
