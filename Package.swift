// swift-tools-version:5.9
import PackageDescription

var targets: [Target] = [
    .target(name: "SatchelCore"),
    .testTarget(name: "SatchelCoreTests", dependencies: ["SatchelCore"]),
]
#if os(macOS)
targets.append(.executableTarget(name: "Satchel", dependencies: ["SatchelCore"]))
#endif

let package = Package(name: "Satchel", platforms: [.macOS(.v13)], targets: targets)
