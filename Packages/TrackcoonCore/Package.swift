// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "TrackcoonCore",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "TrackcoonCore",
            targets: ["TrackcoonCore"]
        )
    ],
    targets: [
        // Keep per-sample processing fast when running the UI from Xcode.
        .target(
            name: "TrackcoonAudioDSP",
            path: "Sources/TrackcoonCore/Audio",
            exclude: ["AudioMap.swift", "AudioRender.swift"],
            sources: ["StereoAnalyzer.swift", "WAVReader.swift", "Conversion.swift"],
            swiftSettings: [.unsafeFlags(["-O"], .when(configuration: .debug))]
        ),
        .target(
            name: "TrackcoonCore",
            dependencies: ["TrackcoonAudioDSP"],
            exclude: ["Audio/StereoAnalyzer.swift", "Audio/WAVReader.swift", "Audio/Conversion.swift"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency")
            ],
        ),
        .testTarget(
            name: "TrackcoonCoreTests",
            dependencies: ["TrackcoonCore"],
            swiftSettings: [
                .enableUpcomingFeature("ApproachableConcurrency")
            ],
        ),
    ]
)
