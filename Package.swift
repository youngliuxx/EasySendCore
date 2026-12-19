// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "EasySendCore",
    platforms: [
        .macOS(.v12),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "EasySendCore",
            targets: ["EasySendCore"]
        )
    ],
    dependencies: [],
    targets: [
        .target(
            name: "EasySendCore",
            dependencies: [],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .testTarget(
            name: "EasySendCoreTests",
            dependencies: ["EasySendCore"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        )
    ],
    swiftLanguageVersions: [.v5]
)
