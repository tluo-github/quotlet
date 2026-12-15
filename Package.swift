// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Zhiliang",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "Zhiliang", path: "Sources/Zhiliang", resources: [.process("ProviderAssets")]),
        .testTarget(name: "ZhiliangTests", dependencies: ["Zhiliang"])
    ]
)
