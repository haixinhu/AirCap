// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "AirCap",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "CoreFoundationKit", targets: ["CoreFoundationKit"]),
        .library(name: "CaptureKitEngine", targets: ["CaptureKitEngine"]),
        .library(name: "VisionIntelKit", targets: ["VisionIntelKit"]),
        .library(name: "TranslationKit", targets: ["TranslationKit"]),
        .library(name: "IntelligenceOverlayKit", targets: ["IntelligenceOverlayKit"]),
        .library(name: "OutputAndCloudKit", targets: ["OutputAndCloudKit"]),
        .library(name: "AnnotationEditorKit", targets: ["AnnotationEditorKit"]),
        .library(name: "ImageProcessingKit", targets: ["ImageProcessingKit"]),
        .library(name: "AirCapCore", targets: ["AirCapCore"]),
        .executable(name: "AirCap", targets: ["AirCap"])
    ],
    targets: [
        .target(name: "CoreFoundationKit"),
        .target(name: "CaptureKitEngine", dependencies: ["CoreFoundationKit", "ImageProcessingKit"]),
        .target(name: "VisionIntelKit", dependencies: ["CoreFoundationKit"]),
        .target(name: "TranslationKit", dependencies: ["CoreFoundationKit"]),
        .target(
            name: "IntelligenceOverlayKit",
            dependencies: ["CoreFoundationKit", "VisionIntelKit", "TranslationKit", "ImageProcessingKit"]
        ),
        .target(name: "OutputAndCloudKit", dependencies: ["CoreFoundationKit", "ImageProcessingKit"]),
        .target(
            name: "ImageProcessingKit",
            dependencies: ["CoreFoundationKit"],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(name: "AnnotationEditorKit", dependencies: ["CoreFoundationKit", "ImageProcessingKit"]),
        .target(
            name: "AirCapCore",
            dependencies: [
                "CoreFoundationKit",
                "CaptureKitEngine",
                "VisionIntelKit",
                "TranslationKit",
                "IntelligenceOverlayKit",
                "OutputAndCloudKit",
                "AnnotationEditorKit",
                "ImageProcessingKit"
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "AirCap",
            dependencies: ["AirCapCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "AirCapVerify",
            dependencies: [
                "AirCapCore",
                "CoreFoundationKit",
                "CaptureKitEngine",
                "VisionIntelKit",
                "TranslationKit",
                "IntelligenceOverlayKit",
                "OutputAndCloudKit",
                "AnnotationEditorKit",
                "ImageProcessingKit"
            ],
            path: "Verification",
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "CoreFoundationKitTests",
            dependencies: ["CoreFoundationKit"]
        ),
        .testTarget(
            name: "CaptureKitEngineTests",
            dependencies: ["CaptureKitEngine", "CoreFoundationKit", "ImageProcessingKit"]
        ),
        .testTarget(
            name: "OutputAndCloudKitTests",
            dependencies: ["OutputAndCloudKit", "IntelligenceOverlayKit", "CoreFoundationKit", "ImageProcessingKit"]
        ),
        .testTarget(
            name: "AnnotationEditorKitTests",
            dependencies: ["AnnotationEditorKit", "ImageProcessingKit"]
        ),
        .testTarget(
            name: "TranslationKitTests",
            dependencies: ["TranslationKit"]
        ),
        .testTarget(
            name: "VisionIntelKitTests",
            dependencies: ["VisionIntelKit"]
        ),
        .testTarget(
            name: "ImageProcessingKitTests",
            dependencies: ["ImageProcessingKit"]
        ),
        .testTarget(
            name: "AirCapCoreTests",
            dependencies: [
                "AirCapCore",
                "AnnotationEditorKit",
                "CoreFoundationKit",
                "IntelligenceOverlayKit",
                "OutputAndCloudKit",
                "ImageProcessingKit",
                "VisionIntelKit",
                "TranslationKit"
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        )
    ]
)
