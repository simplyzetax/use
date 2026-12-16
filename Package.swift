// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Use",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "Use", targets: ["UseApp"]),
        .executable(name: "use-cli", targets: ["UseCLI"]),
        .library(name: "ActionDSL", targets: ["ActionDSL"]),
        .library(name: "CaptureCore", targets: ["CaptureCore"]),
        .library(name: "InputCore", targets: ["InputCore"]),
        .library(name: "AccessibilityCore", targets: ["AccessibilityCore"]),
        .library(name: "MemoryStore", targets: ["MemoryStore"]),
        .library(name: "CerebrasEngine", targets: ["CerebrasEngine"]),
        .library(name: "VoiceCore", targets: ["VoiceCore"]),
        .library(name: "OverlayUI", targets: ["OverlayUI"]),
    ],
    targets: [
        .target(
            name: "ActionDSL",
            path: "Sources/ActionDSL"
        ),
        .target(
            name: "CaptureCore",
            dependencies: ["ActionDSL"],
            path: "Sources/CaptureCore"
        ),
        .target(
            name: "InputCore",
            dependencies: ["ActionDSL"],
            path: "Sources/InputCore",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("IOKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        .target(
            name: "AccessibilityCore",
            dependencies: ["ActionDSL"],
            path: "Sources/AccessibilityCore",
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
            ]
        ),
        .target(
            name: "MemoryStore",
            dependencies: ["ActionDSL"],
            path: "Sources/MemoryStore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(
            name: "CerebrasEngine",
            dependencies: ["ActionDSL", "CaptureCore", "MemoryStore"],
            path: "Sources/CerebrasEngine"
        ),
        .target(
            name: "VoiceCore",
            path: "Sources/VoiceCore",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("AudioToolbox"),
            ]
        ),
        .target(
            name: "OverlayUI",
            dependencies: ["ActionDSL", "CerebrasEngine", "VoiceCore", "MemoryStore"],
            path: "Sources/OverlayUI",
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("QuartzCore"),
            ]
        ),
        .executableTarget(
            name: "UseApp",
            dependencies: [
                "ActionDSL",
                "CaptureCore",
                "InputCore",
                "AccessibilityCore",
                "MemoryStore",
                "CerebrasEngine",
                "VoiceCore",
                "OverlayUI",
            ],
            path: "Sources/UseApp"
        ),
        .executableTarget(
            name: "UseCLI",
            dependencies: [
                "ActionDSL",
                "CaptureCore",
                "InputCore",
                "AccessibilityCore",
                "MemoryStore",
                "CerebrasEngine",
            ],
            path: "Sources/UseCLI"
        ),
        .testTarget(
            name: "UseTests",
            dependencies: [
                "CaptureCore",
                "ActionDSL",
                "InputCore",
                "AccessibilityCore",
                "MemoryStore",
                "CerebrasEngine",
                "VoiceCore",
                "OverlayUI",
            ],
            path: "Tests/UseTests"
        ),
    ]
)
