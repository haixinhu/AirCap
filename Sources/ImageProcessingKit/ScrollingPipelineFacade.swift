import CoreFoundationKit
import CoreGraphics
import Foundation
import os

public enum ScrollingPipelineMode: String, Sendable, Equatable {
    case v3Facade
    case legacyStitcher
}

public struct ScrollingPipelineMetrics: Sendable, Equatable {
    public let mode: ScrollingPipelineMode
    public let framesIngested: Int
    public let totalHeight: Int
    public let width: Int
    public let stripCount: Int
    public let spilledToDisk: Bool
    public let stagingPlaintextBytes: Int
    public let motionTelemetry: ScrollingMotionTelemetry
}

/// Unified V3 facade over the decomposed scrolling pipeline:
/// `ScrollingFeatureExtractor` -> `ScrollingRegistrationEngine` ->
/// `ScrollingResidualAnalyzer` -> `ScrollingStitcherCommitEngine` ->
/// `StripDiskStagingBuffer` (`Mutations` / `SpillCoordinator` / `DiskWriter` / `Thumbnails` / `Export`).
///
/// Controlled by `ArchitectureFlags.scrollingV3FacadeEnabled` (default `true`;
/// set `AIRCAP_ARCH_SCROLLING_V3_FACADE=0` for instant rollback to `.legacyStitcher`).
public final class ScrollingPipelineFacade: @unchecked Sendable {
    public let config: ScrollingStitchConfig
    public let activeMode: ScrollingPipelineMode

    private let stitcher: ScrollingStitcher
    private let metricsLock = OSAllocatedUnfairLock(initialState: 0)

    public init(
        config: ScrollingStitchConfig = ScrollingStitchConfig(),
        useV3Facade: Bool = ArchitectureFlags.scrollingV3FacadeEnabled
    ) {
        self.config = config
        self.activeMode = useV3Facade ? .v3Facade : .legacyStitcher
        self.stitcher = ScrollingStitcher(config: config)
    }

    deinit {
        cancel()
    }

    public nonisolated var onError: (@Sendable (Error) -> Void)? {
        get { stitcher.onError }
        set { stitcher.onError = newValue }
    }

    public nonisolated var stagingDirectoryURL: URL? { stitcher.stagingDirectoryURL }
    public nonisolated var hasSpilledToDisk: Bool { stitcher.hasSpilledToDisk }
    public nonisolated var stagingPlaintextBytes: Int { stitcher.stagingPlaintextBytes }
    public nonisolated var telemetry: ScrollingMotionTelemetry { stitcher.telemetry }
    public nonisolated var currentTotalHeight: Int { stitcher.currentTotalHeight }
    public nonisolated var currentWidth: Int { stitcher.currentWidth }
    public nonisolated var currentStripCount: Int { stitcher.currentStripCount }
    public nonisolated var requiresStreamingExport: Bool {
        stitcher.currentTotalHeight > ScrollingStitcher.legacyMaxOutputHeightPixels
    }

    public nonisolated var metrics: ScrollingPipelineMetrics {
        ScrollingPipelineMetrics(
            mode: activeMode,
            framesIngested: metricsLock.withLock { $0 },
            totalHeight: stitcher.currentTotalHeight,
            width: stitcher.currentWidth,
            stripCount: stitcher.currentStripCount,
            spilledToDisk: stitcher.hasSpilledToDisk,
            stagingPlaintextBytes: stitcher.stagingPlaintextBytes,
            motionTelemetry: stitcher.telemetry
        )
    }

    public nonisolated func waitForMemoryCapacity() async {
        await stitcher.waitForMemoryCapacity()
    }

    @discardableResult
    public nonisolated func ingest(image: CGImage) throws -> ScrollingStitchProgress {
        switch activeMode {
        case .v3Facade:
            let progress = try ingestV3Image(image)
            metricsLock.withLock { $0 += 1 }
            return progress
        case .legacyStitcher:
            let progress = try stitcher.append(image: image)
            metricsLock.withLock { $0 += 1 }
            return progress
        }
    }

    @discardableResult
    public nonisolated func ingestBGRA(
        _ bgraPointer: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        hadBackpressureDrop: Bool = false
    ) throws -> ScrollingStitchProgress {
        switch activeMode {
        case .v3Facade:
            let progress = try ingestV3BGRA(
                bgraPointer,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                hadBackpressureDrop: hadBackpressureDrop
            )
            metricsLock.withLock { $0 += 1 }
            return progress
        case .legacyStitcher:
            let progress = try stitcher.appendBGRA(
                bgraPointer,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                hadBackpressureDrop: hadBackpressureDrop
            )
            metricsLock.withLock { $0 += 1 }
            return progress
        }
    }

    public nonisolated func undoLastSegment() -> ScrollingStitchProgress? {
        stitcher.undoLastSegment()
    }

    public nonisolated func previewThumbnail() -> CGImage? {
        stitcher.previewThumbnail()
    }

    public nonisolated func previewTailImage(
        maxWidth: Int = 380,
        maxHeight: Int = 640,
        focusEdge: PreviewFocusEdge = .bottom
    ) -> (image: CGImage, isCroppedTop: Bool, isCroppedBottom: Bool)? {
        stitcher.previewTailImage(maxWidth: maxWidth, maxHeight: maxHeight, focusEdge: focusEdge)
    }

    public nonisolated func finalize() throws -> CGImage {
        try stitcher.finalize()
    }

    public nonisolated func finalizeTiles(tileHeight: Int = 4096) throws -> [CGImage] {
        try stitcher.finalizeTiles(tileHeight: tileHeight)
    }

    public nonisolated func finalizeStreamingPNG(
        to url: URL,
        scale: Double? = nil,
        bandHeight: Int = 256
    ) throws -> (width: Int, height: Int, byteCount: Int) {
        try stitcher.finalizeStreamingPNG(to: url, scale: scale, bandHeight: bandHeight)
    }

    public nonisolated func finalizeStreamingPNGData(
        scale: Double? = nil,
        bandHeight: Int = 256
    ) throws -> (data: Data, width: Int, height: Int) {
        try stitcher.finalizeStreamingPNGData(scale: scale, bandHeight: bandHeight)
    }

    public nonisolated func cancel() {
        stitcher.cancel()
        metricsLock.withLock { $0 = 0 }
    }

    // MARK: - V3 Stage Pipeline Entry Points

    private nonisolated func ingestV3Image(_ image: CGImage) throws -> ScrollingStitchProgress {
        let w = image.width, h = image.height
        guard w >= 16, h >= 16 else { throw ScrollingStitchError.invalidImage }
        let rgba = try stitcher.extractRGBA(from: image)
        return try rgba.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw ScrollingStitchError.invalidImage }
            return try stitcher.processRawFrame(
                base,
                width: w,
                height: h,
                bytesPerRow: w * 4,
                isBGRA: false,
                hadBackpressureDrop: false
            )
        }
    }

    private nonisolated func ingestV3BGRA(
        _ bgraPointer: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        hadBackpressureDrop: Bool
    ) throws -> ScrollingStitchProgress {
        guard width >= 16, height >= 16, bytesPerRow >= width * 4 else {
            throw ScrollingStitchError.invalidImage
        }
        return try stitcher.processRawFrame(
            bgraPointer,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            isBGRA: true,
            hadBackpressureDrop: hadBackpressureDrop
        )
    }
}
