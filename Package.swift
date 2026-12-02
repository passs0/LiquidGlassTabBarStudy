// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LiquidGlassTabBarStudy",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LiquidGlassTabBar", targets: ["LiquidGlassTabBar"]),
        .executable(name: "LiquidGlassDemo", targets: ["LiquidGlassDemo"])
    ],
    targets: [
        .target(
            name: "LiquidGlassTabBar",
            path: "Sources/LiquidGlassTabBar"
        ),
        .executableTarget(
            name: "LiquidGlassDemo",
            dependencies: ["LiquidGlassTabBar"],
            path: "Sources/LiquidGlassDemo"
        )
    ]
)
