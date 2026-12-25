// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SkluzCore",
    platforms: [.macOS("26.5")],
    products: [
        .library(name: "SkluzCore", targets: ["SkluzCore"]),
        // Linked by the app only: no network code in the root daemon.
        .library(name: "SkluzMCP", targets: ["SkluzMCP"])
    ],
    targets: [
        .target(name: "SkluzCore"),
        .target(name: "SkluzMCP", dependencies: ["SkluzCore"]),
        .testTarget(name: "SkluzCoreTests", dependencies: ["SkluzCore"]),
        .testTarget(name: "SkluzMCPTests", dependencies: ["SkluzMCP"])
    ]
)
