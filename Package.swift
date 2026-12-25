// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LocalType",
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(name: "LocalType", path: "Sources/LocalType"),
        .testTarget(name: "LocalTypeTests", dependencies: ["LocalType"]),
    ]
)
