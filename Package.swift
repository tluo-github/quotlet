// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Quotlet",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "Quotlet", path: "Sources/Quotlet", resources: [.process("ProviderAssets")]),
        .testTarget(name: "QuotletTests", dependencies: ["Quotlet"]),
        // agyx：可选的多 Google 账号中间层（独立命令行程序，不与 App 共享代码）
        .executableTarget(name: "agyx", path: "Sources/agyx"),
        .testTarget(name: "agyxTests", dependencies: ["agyx"])
    ]
)
