// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "TrackcoonCore",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "TrackcoonCore",
            targets: ["TrackcoonCore"]
        ),
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        // Keep per-sample processing fast when running the UI from Xcode.
        .target(
            name: "TrackcoonAudioDSP",
            path: "Sources/TrackcoonCore/Audio",
            exclude: ["AudioMap.swift", "AudioRender.swift"],
            sources: ["StereoAnalyzer.swift", "WAVReader.swift"],
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),
        .target(
            name: "TrackcoonCore",
            dependencies: ["TrackcoonAudioDSP"],
            exclude: ["Audio/StereoAnalyzer.swift", "Audio/WAVReader.swift"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
        .testTarget(
            name: "TrackcoonCoreTests",
            dependencies: ["TrackcoonCore"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency"),
            ],
        ),
    ]
)
