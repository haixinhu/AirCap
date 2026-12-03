// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "PrismShot",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "CoreFoundationKit", targets: ["CoreFoundationKit"]),
        .library(name: "CaptureKitEngine", targets: ["CaptureKitEngine"]),
        .library(name: "VisionIntelKit", targets: ["VisionIntelKit"]),
        .library(name: "TranslationKit", targets: ["TranslationKit"]),
        .library(name: "OutputAndCloudKit", targets: ["OutputAndCloudKit"]),
        .library(name: "AnnotationEditorKit", targets: ["AnnotationEditorKit"]),
        .library(name: "ImageProcessingKit", targets: ["ImageProcessingKit"]),
        .executable(name: "PrismShot", targets: ["PrismShot"])
    ],
    targets: [
        .target(name: "CoreFoundationKit"),
        .target(name: "CaptureKitEngine", dependencies: ["CoreFoundationKit"]),
        .target(name: "VisionIntelKit", dependencies: ["CoreFoundationKit"]),
        .target(name: "TranslationKit", dependencies: ["CoreFoundationKit"]),
        .target(name: "OutputAndCloudKit", dependencies: ["CoreFoundationKit"]),
        .target(name: "ImageProcessingKit", dependencies: ["CoreFoundationKit"]),
        .target(name: "AnnotationEditorKit", dependencies: ["CoreFoundationKit", "ImageProcessingKit"]),
        .executableTarget(
            name: "PrismShot",
            dependencies: [
                "CoreFoundationKit",
                "CaptureKitEngine",
                "VisionIntelKit",
                "TranslationKit",
                "OutputAndCloudKit",
                "AnnotationEditorKit",
                "ImageProcessingKit"
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(
            name: "CoreFoundationKitTests",
            dependencies: ["CoreFoundationKit"]
        ),
        .testTarget(
            name: "OutputAndCloudKitTests",
            dependencies: ["OutputAndCloudKit"]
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
        )
    ]
)
