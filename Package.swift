// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChengjingVoice",
    defaultLocalization: "zh-Hant",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "ChengjingCore",
            targets: ["ChengjingCore"]
        ),
        .executable(
            name: "ChengjingVoiceApp",
            targets: ["ChengjingVoiceApp"]
        )
    ],
    targets: [
        .target(
            name: "ChengjingCore",
            path: "Sources/ChengjingCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
                .unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "Speech"]),
                .unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "FoundationModels"])
            ]
        ),
        .executableTarget(
            name: "ChengjingVoiceApp",
            dependencies: ["ChengjingCore"],
            path: "Sources/ChengjingVoiceApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
                .unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "Speech"]),
                .unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "FoundationModels"])
            ]
        ),
        .testTarget(
            name: "ChengjingCoreTests",
            dependencies: ["ChengjingCore"],
            path: "Tests/ChengjingCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
