import Accelerate
import CoreFoundationKit
import CoreGraphics
import Foundation
import os

public struct ScrollingStitchConfig: Sendable, Equatable {
    public var scale: Double
    public var horizontalInsetPoints: Double
    public var minConfidence: Double
    public var minTextureStdDev: Double
    public var seamFeatherRows: Int
    public var spillThresholdPixels: Int
    public var maxOutputHeightPixels: Int
    public var recoveryGraceFrames: Int
    public var maxAlignedPixelMAD: Double
    public var allowBidirectional: Bool
    public var minCommitStridePixels: Int
    public var highWatermarkBytes: Int
    public var lowWatermarkBytes: Int

    public init(
        scale: Double = 2.0,
        horizontalInsetPoints: Double = 14.0,
        minConfidence: Double = 0.72,
        minTextureStdDev: Double = 4.5,
        seamFeatherRows: Int = 3,
        spillThresholdPixels: Int = 8192,
        maxOutputHeightPixels: Int? = nil,
        recoveryGraceFrames: Int = 2,
        maxAlignedPixelMAD: Double = 12.0,
        allowBidirectional: Bool = true,
        minCommitStridePixels: Int = 0,
        highWatermarkBytes: Int = 60 * 1024 * 1024,
        lowWatermarkBytes: Int = 40 * 1024 * 1024
    ) {
        self.scale = max(1.0, scale)
        self.horizontalInsetPoints = max(0.0, horizontalInsetPoints)
        self.minConfidence = min(0.99, max(0.3, minConfidence))
        self.minTextureStdDev = max(0.5, minTextureStdDev)
        self.seamFeatherRows = max(0, min(8, seamFeatherRows))
        self.spillThresholdPixels = max(512, spillThresholdPixels)
        let resolvedMaxHeight = maxOutputHeightPixels ?? (
            FeatureFlags.shared.isEnabled(.scrollingStreamingExport)
                ? ScrollingStitcher.streamingMaxOutputHeightPixels
                : ScrollingStitcher.legacyMaxOutputHeightPixels
        )
        self.maxOutputHeightPixels = max(2048, resolvedMaxHeight)
        self.recoveryGraceFrames = max(0, min(6, recoveryGraceFrames))
        self.maxAlignedPixelMAD = max(4.0, min(30.0, maxAlignedPixelMAD))
        self.allowBidirectional = allowBidirectional
        self.minCommitStridePixels = max(0, min(128, minCommitStridePixels))
        self.lowWatermarkBytes = max(1, lowWatermarkBytes)
        self.highWatermarkBytes = max(self.lowWatermarkBytes + 1, highWatermarkBytes)
    }
}

public enum ScrollingStitchStatus: Sendable, Equatable {
    case initialized
    case appended(deltaY: Int, confidence: Double, totalHeight: Int)
    case prepended(deltaY: Int, confidence: Double, totalHeight: Int)
    case inCapturedRange(viewportY: Int, confidence: Double)
    case stationary
    case recovering(confidence: Double, missCount: Int)
    case rolledBack(deltaY: Int)
    case tooFast(confidence: Double)
    case lowTexture
    case heightLimitReached(totalHeight: Int)
}

public struct ScrollingMotionTelemetry: Sendable, Equatable {
    public var predictionAttempts: Int = 0
    public var predictionHits: Int = 0
    public var predictionFallbacks: Int = 0
    public var estimatedSavedMs: Double = 0
    public var loopClosureSnaps: Int = 0
    public var provisionalPromotions: Int = 0
    public var provisionalRollbacks: Int = 0

    public var hitRate: Double { predictionAttempts > 0 ? Double(predictionHits) / Double(predictionAttempts) : 0 }
    public var fallbackRate: Double { predictionAttempts > 0 ? Double(predictionFallbacks) / Double(predictionAttempts) : 0 }
}

public struct ScrollingStitchProgress: Sendable, Equatable {
    public let status: ScrollingStitchStatus
    public let totalHeight: Int
    public let width: Int
    public let confidence: Double
    public let stripCount: Int
    public let safeBand: ClosedRange<Int>
    public let spilledToDisk: Bool
    public let isPaused: Bool
    public let isProvisional: Bool
    public let viewportY: Int

    public init(
        status: ScrollingStitchStatus,
        totalHeight: Int,
        width: Int,
        confidence: Double,
        stripCount: Int,
        safeBand: ClosedRange<Int>,
        spilledToDisk: Bool,
        isPaused: Bool,
        isProvisional: Bool = false,
        viewportY: Int = 0
    ) {
        self.status = status
        self.totalHeight = totalHeight
        self.width = width
        self.confidence = confidence
        self.stripCount = stripCount
        self.safeBand = safeBand
        self.spilledToDisk = spilledToDisk
        self.isPaused = isPaused
        self.isProvisional = isProvisional
        self.viewportY = viewportY
    }
}

public enum ScrollingStitchError: LocalizedError {
    case emptySession, dimensionMismatch, invalidImage, assemblyFailed, alreadyFinalized
    public var errorDescription: String? {
        switch self {
        case .emptySession: "尚未采集到任何长截图帧"
        case .dimensionMismatch: "帧尺寸与当前会话不一致"
        case .invalidImage: "无法读取有效图像像素"
        case .assemblyFailed: "长截图合成失败"
        case .alreadyFinalized: "长截图已完成合成"
        }
    }
}

public final class ScrollingStitcher: @unchecked Sendable {
    private struct UncheckedRawPtr: @unchecked Sendable { let raw: UnsafeRawPointer }

    private struct AnchorFrame {
        let originY: Int
        let fullResSamples: [UInt8]
        let ds2Luma: [UInt8]
        let probeGrid: [UInt8]
        let col4Energies: [[Float]]
    }

    private struct ProvisionalRollbackSnapshot {
        let viewportY, capturedMinY, capturedMaxY: Int
        let currentAnchor: AnchorFrame
        let recentAnchors: [AnchorFrame]
        let safeTop, safeBottom, persistentSafeTop, persistentSafeBottom: Int
        let pendingHeaderRGBA: Data?
        let pendingHeaderHeight: Int
        let pendingFooterRGBA: Data?
        let pendingFooterHeight: Int
    }

    private struct UndoCheckpoint {
        let prevAnchor: AnchorFrame
        let prevViewportY, prevCapturedMinY, prevCapturedMaxY: Int
        let prevSafeTop, prevSafeBottom, prevPersistentTop, prevPersistentBottom: Int
        let prevTopStreak, prevBottomStreak: Int
        let prevPendingHeaderRGBA: Data?
        let prevPendingHeaderHeight: Int
        let prevPendingFooterRGBA: Data?
        let prevPendingFooterHeight: Int
        let trimmedFooterRows: Data?
        let trimmedFooterCount: Int
        let originalTailRows: Data?
        let blendedTailCount: Int
    }

    private struct SessionState {
        var width = 0, height = 0
        var staging: StripDiskStagingBuffer?
        var viewportY = 0, capturedMinY = 0, capturedMaxY = 0
        var currentAnchor: AnchorFrame?
        var recentAnchors: [AnchorFrame] = []
        var safeTop = 0, safeBottom = 0, persistentSafeTop = 0, persistentSafeBottom = 0
        var topResidualStreak = 0, bottomResidualStreak = 0
        var opaqueTopStreak = 0, opaqueBottomStreak = 0
        var relaxTopStreak = 0, relaxBottomStreak = 0
        var pendingSubStrideDeltaY: Int? = nil, subStrideStillCount = 0
        var pendingHeaderRGBA: Data?
        var pendingHeaderHeight = 0
        var pendingFooterRGBA: Data?
        var pendingFooterHeight = 0
        var isProvisional = false, provisionalSafeTop = 0, provisionalSafeBottom = 0
        var provisionalSnapshot: ProvisionalRollbackSnapshot?
        var prevDeltaY1: Int?, prevDeltaY2: Int?
        var telemetry = ScrollingMotionTelemetry()
        var undoStack: [UndoCheckpoint] = []
        var lastConfidence = 1.0
        var isPaused = false
        var isFinalized = false
        var consecutiveMissCount = 0, rollbackStreak = 0
    }

    private final class ScratchBuffers: @unchecked Sendable {
        var curFullResSamples: [UInt8] = []
        var fullResXByteOffsets: [Int] = []
        var cachedFullResWidth = 0, cachedFullResInsetX = -1, cachedFullResActiveW = 0
        var curDS2Luma: [UInt8] = []
        var curDS4Luma: [UInt8] = []
        var ds2XByteOffsets0: [Int] = [], ds2XByteOffsets1: [Int] = []
        var cachedDS2W = 0, cachedDS2InsetX = -1, cachedDS2ActiveW = 0
        var curProbeGrid: [UInt8] = [UInt8](repeating: 0, count: 48 * 24)
        var curCol4Energies: [[Float]] = Array(repeating: [], count: 5)
        var rowSamples: [Int] = [Int](repeating: 0, count: 64)
        var sparseRowDiffs: [Int] = [Int](repeating: 0, count: 128)
        var vecA: [Float] = [], vecB: [Float] = [], centeredA: [Float] = [], centeredB: [Float] = []
        var alignedResiduals: [(curRow: Int, mad: Double)] = []

        func ensureFloatCapacity(_ count: Int) {
            if vecA.count < count { vecA = [Float](repeating: 0, count: count) }
            if vecB.count < count { vecB = [Float](repeating: 0, count: count) }
            if centeredA.count < count { centeredA = [Float](repeating: 0, count: count) }
            if centeredB.count < count { centeredB = [Float](repeating: 0, count: count) }
        }
    }

    internal struct RegistrationResult {
        let deltaY: Int
        let confidence, p25AlignedMAD, p60AlignedMAD: Double
        let isAmbiguousPeriodic, residualsReadyForDeltaY: Bool
        let coarseSearchMs: Double
        let p85AlignedMAD: Double
        let secondPeakZNCC: Double
        let peakZNCCMargin: Double
        let fullColMeanMAD: Double
        let secondPeakFullColMeanMAD: Double
        let inlierFraction: Double
        let secondPeakInlierFraction: Double
        let inlierZNCC: Double
        let inlierCount: Int
        let inlierFullColMAD: Double
        let secondPeakInlierZNCC: Double
        let secondPeakInlierFullColMAD: Double
        let outlierBandCount: Int
        let textInlierFraction: Double
        let secondPeakTextInlierFraction: Double
        let secondPeakInlierCount: Int

        init(
            deltaY: Int,
            confidence: Double,
            p25AlignedMAD: Double,
            p60AlignedMAD: Double,
            isAmbiguousPeriodic: Bool,
            residualsReadyForDeltaY: Bool,
            coarseSearchMs: Double,
            p85AlignedMAD: Double = 999,
            secondPeakZNCC: Double = -1,
            peakZNCCMargin: Double = 1,
            fullColMeanMAD: Double = 999,
            secondPeakFullColMeanMAD: Double = 999,
            inlierFraction: Double = 0,
            secondPeakInlierFraction: Double = 0,
            inlierZNCC: Double = -1,
            inlierCount: Int = 0,
            inlierFullColMAD: Double = 999,
            secondPeakInlierZNCC: Double = -1,
            secondPeakInlierFullColMAD: Double = 999,
            outlierBandCount: Int = 999,
            textInlierFraction: Double = 0,
            secondPeakTextInlierFraction: Double = 0,
            secondPeakInlierCount: Int = 0
        ) {
            self.deltaY = deltaY
            self.confidence = confidence
            self.p25AlignedMAD = p25AlignedMAD
            self.p60AlignedMAD = p60AlignedMAD
            self.isAmbiguousPeriodic = isAmbiguousPeriodic
            self.residualsReadyForDeltaY = residualsReadyForDeltaY
            self.coarseSearchMs = coarseSearchMs
            self.p85AlignedMAD = p85AlignedMAD
            self.secondPeakZNCC = secondPeakZNCC
            self.peakZNCCMargin = peakZNCCMargin
            self.fullColMeanMAD = fullColMeanMAD
            self.secondPeakFullColMeanMAD = secondPeakFullColMeanMAD
            self.inlierFraction = inlierFraction
            self.secondPeakInlierFraction = secondPeakInlierFraction
            self.inlierZNCC = inlierZNCC
            self.inlierCount = inlierCount
            self.inlierFullColMAD = inlierFullColMAD
            self.secondPeakInlierZNCC = secondPeakInlierZNCC
            self.secondPeakInlierFullColMAD = secondPeakInlierFullColMAD
            self.outlierBandCount = outlierBandCount
            self.textInlierFraction = textInlierFraction
            self.secondPeakTextInlierFraction = secondPeakTextInlierFraction
            self.secondPeakInlierCount = secondPeakInlierCount
        }
    }

    private struct FrameGeometry {
        let width, height, insetX, activeWidth: Int
        let vScale2, vScale4, vScaleTotal4, ds2W, ds2H, ds4W, ds4H: Int
    }

    public static let legacyMaxOutputHeightPixels = 32_768
    public static let streamingMaxOutputHeightPixels = 262_144

    private static let maxRecentAnchors = 6
    private static let maxUndoCheckpoints = 4
    private static let probeCols = 24
    private static let probeRows = 48
    private static let fullResCols = 60

    public let config: ScrollingStitchConfig
    private let stateLock = OSAllocatedUnfairLock(initialState: SessionState())
    private let processLock = OSAllocatedUnfairLock(initialState: ())
    private let errorHandlerLock = OSAllocatedUnfairLock<(@Sendable (Error) -> Void)?>(initialState: nil)
    private let scratch = ScratchBuffers()

    public nonisolated var onError: (@Sendable (Error) -> Void)? {
        get { errorHandlerLock.withLock { $0 } }
        set { errorHandlerLock.withLock { $0 = newValue } }
    }

    public init(config: ScrollingStitchConfig = ScrollingStitchConfig()) { self.config = config }
    deinit { cancel() }

    public nonisolated var stagingDirectoryURL: URL? { stateLock.withLock { $0.staging?.stagingDirectoryURL } }
    public nonisolated var hasSpilledToDisk: Bool { stateLock.withLock { $0.staging?.hasSpilledToDisk ?? false } }
    public nonisolated var stagingPlaintextBytes: Int { stateLock.withLock { $0.staging?.stagingPlaintextBytes ?? 0 } }
    public nonisolated var telemetry: ScrollingMotionTelemetry { stateLock.withLock { $0.telemetry } }
    public nonisolated var currentTotalHeight: Int {
        stateLock.withLock { $0.pendingHeaderHeight + ($0.staging?.totalHeight ?? 0) + $0.pendingFooterHeight }
    }
    public nonisolated var currentWidth: Int {
        stateLock.withLock { $0.width }
    }

    public nonisolated func waitForMemoryCapacity() async {
        let staging = stateLock.withLock { $0.staging }
        await staging?.waitUntilMemoryRecovers()
    }

    @discardableResult
    public nonisolated func append(image: CGImage) throws -> ScrollingStitchProgress {
        let w = image.width, h = image.height
        guard w >= 16, h >= 16 else { throw ScrollingStitchError.invalidImage }
        let rgba = try extractRGBA(from: image)
        return try rgba.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw ScrollingStitchError.invalidImage }
            return try processRawFrame(base, width: w, height: h, bytesPerRow: w * 4, isBGRA: false, hadBackpressureDrop: false)
        }
    }

    @discardableResult
    public nonisolated func appendBGRA(_ bgraPointer: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, hadBackpressureDrop: Bool = false) throws -> ScrollingStitchProgress {
        guard width >= 16, height >= 16, bytesPerRow >= width * 4 else { throw ScrollingStitchError.invalidImage }
        return try processRawFrame(bgraPointer, width: width, height: height, bytesPerRow: bytesPerRow, isBGRA: true, hadBackpressureDrop: hadBackpressureDrop)
    }

    public nonisolated func undoLastSegment() -> ScrollingStitchProgress? {
        processLock.withLock {
            stateLock.withLock { state in
                guard let staging = state.staging, let checkpoint = state.undoStack.popLast(), staging.undoLastStrip() else { return nil }
                if checkpoint.blendedTailCount > 0, let orig = checkpoint.originalTailRows {
                    try? staging.restoreTailRows(orig, rowCount: checkpoint.blendedTailCount)
                }
                if checkpoint.trimmedFooterCount > 0, let footer = checkpoint.trimmedFooterRows {
                    try? staging.appendTailRows(footer, rowCount: checkpoint.trimmedFooterCount)
                }
                state.currentAnchor = checkpoint.prevAnchor
                if state.recentAnchors.isEmpty { state.recentAnchors.append(checkpoint.prevAnchor) }
                else { state.recentAnchors[state.recentAnchors.count - 1] = checkpoint.prevAnchor }
                state.viewportY = checkpoint.prevViewportY
                state.capturedMinY = checkpoint.prevCapturedMinY
                state.capturedMaxY = checkpoint.prevCapturedMaxY
                state.safeTop = checkpoint.prevSafeTop
                state.safeBottom = checkpoint.prevSafeBottom
                state.persistentSafeTop = checkpoint.prevPersistentTop
                state.persistentSafeBottom = checkpoint.prevPersistentBottom
                state.topResidualStreak = checkpoint.prevTopStreak
                state.bottomResidualStreak = checkpoint.prevBottomStreak
                state.opaqueTopStreak = 0
                state.opaqueBottomStreak = 0
                state.relaxTopStreak = 0
                state.relaxBottomStreak = 0
                state.pendingSubStrideDeltaY = nil
                state.subStrideStillCount = 0
                state.pendingHeaderRGBA = checkpoint.prevPendingHeaderRGBA
                state.pendingHeaderHeight = checkpoint.prevPendingHeaderHeight
                state.pendingFooterRGBA = checkpoint.prevPendingFooterRGBA
                state.pendingFooterHeight = checkpoint.prevPendingFooterHeight
                state.isPaused = false
                state.consecutiveMissCount = 0
                state.rollbackStreak = 0
                return makeProgress(state: state, status: .stationary, confidence: state.lastConfidence)
            }
        }
    }

    public nonisolated func previewThumbnail() -> CGImage? {
        let (staging, hData, hH, fData, fH) = stateLock.withLock {
            ($0.staging, $0.pendingHeaderRGBA, $0.pendingHeaderHeight, $0.pendingFooterRGBA, $0.pendingFooterHeight)
        }
        return staging?.makeThumbnailImage(prependingHeader: hData, headerHeight: hH, appendingFooter: fData, footerHeight: fH)
    }

    public nonisolated func previewTailImage(
        maxWidth: Int = 380,
        maxHeight: Int = 640,
        focusEdge: PreviewFocusEdge = .bottom
    ) -> (image: CGImage, isCroppedTop: Bool, isCroppedBottom: Bool)? {
        let (staging, hData, hH, fData, fH) = stateLock.withLock {
            ($0.staging, $0.pendingHeaderRGBA, $0.pendingHeaderHeight, $0.pendingFooterRGBA, $0.pendingFooterHeight)
        }
        return staging?.makeTailPreviewImage(
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            focusEdge: focusEdge,
            prependingHeader: hData,
            headerHeight: hH,
            appendingFooter: fData,
            footerHeight: fH
        )
    }

    public nonisolated func finalize() throws -> CGImage {
        let (staging, hData, hH, fData, fH) = try stateLock.withLock { state in
            guard let staging = state.staging else { throw ScrollingStitchError.emptySession }
            guard !state.isFinalized else { throw ScrollingStitchError.alreadyFinalized }
            state.isFinalized = true
            return (staging, state.pendingHeaderRGBA, state.pendingHeaderHeight, state.pendingFooterRGBA, state.pendingFooterHeight)
        }
        defer { cancel() }
        try staging.seal()
        return try staging.assembleImage(
            prependingHeader: hData,
            headerHeight: hH,
            appendingFooter: fData,
            footerHeight: fH
        )
    }

    public nonisolated func finalizeTiles(tileHeight: Int = 4096) throws -> [CGImage] {
        let (staging, hData, hH, fData, fH) = try stateLock.withLock { state in
            guard let staging = state.staging else { throw ScrollingStitchError.emptySession }
            guard !state.isFinalized else { throw ScrollingStitchError.alreadyFinalized }
            state.isFinalized = true
            return (staging, state.pendingHeaderRGBA, state.pendingHeaderHeight, state.pendingFooterRGBA, state.pendingFooterHeight)
        }
        defer { cancel() }
        try staging.seal()
        return try staging.assembleTiles(
            tileHeight: tileHeight,
            prependingHeader: hData,
            headerHeight: hH,
            appendingFooter: fData,
            footerHeight: fH
        )
    }

    public nonisolated func finalizeStreamingPNG(
        to url: URL,
        scale: Double? = nil,
        bandHeight: Int = 256
    ) throws -> (width: Int, height: Int, byteCount: Int) {
        let (staging, width, hData, hH, fData, fH) = try stateLock.withLock { state in
            guard let staging = state.staging else { throw ScrollingStitchError.emptySession }
            guard !state.isFinalized else { throw ScrollingStitchError.alreadyFinalized }
            state.isFinalized = true
            return (staging, state.width, state.pendingHeaderRGBA, state.pendingHeaderHeight, state.pendingFooterRGBA, state.pendingFooterHeight)
        }
        defer { cancel() }
        try staging.seal()
        let finalHeight = hH + staging.committedHeight + fH
        let byteCount = try StreamingPNGEncoder.writePNG(
            to: url,
            width: width,
            height: finalHeight,
            scale: scale ?? config.scale,
            bandHeight: bandHeight
        ) { bandH, consumer in
            try staging.streamRowBands(
                bandHeight: bandH,
                prependingHeader: hData,
                headerHeight: hH,
                appendingFooter: fData,
                footerHeight: fH,
                consumer: consumer
            )
        }
        return (width, finalHeight, byteCount)
    }

    public nonisolated func finalizeStreamingPNGData(
        scale: Double? = nil,
        bandHeight: Int = 256
    ) throws -> (data: Data, width: Int, height: Int) {
        let (staging, width, hData, hH, fData, fH) = try stateLock.withLock { state in
            guard let staging = state.staging else { throw ScrollingStitchError.emptySession }
            guard !state.isFinalized else { throw ScrollingStitchError.alreadyFinalized }
            state.isFinalized = true
            return (staging, state.width, state.pendingHeaderRGBA, state.pendingHeaderHeight, state.pendingFooterRGBA, state.pendingFooterHeight)
        }
        defer { cancel() }
        try staging.seal()
        let finalHeight = hH + staging.committedHeight + fH
        let data = try StreamingPNGEncoder.encodePNGData(
            width: width,
            height: finalHeight,
            scale: scale ?? config.scale,
            bandHeight: bandHeight
        ) { bandH, consumer in
            try staging.streamRowBands(
                bandHeight: bandH,
                prependingHeader: hData,
                headerHeight: hH,
                appendingFooter: fData,
                footerHeight: fH,
                consumer: consumer
            )
        }
        return (data, width, finalHeight)
    }

    public nonisolated func cancel() {
        let staging: StripDiskStagingBuffer? = processLock.withLock {
            stateLock.withLock { state in
                let s = state.staging
                state.staging = nil
                state.currentAnchor = nil
                state.recentAnchors.removeAll()
                state.pendingHeaderRGBA = nil
                state.pendingHeaderHeight = 0
                state.pendingFooterRGBA = nil
                state.pendingFooterHeight = 0
                state.isProvisional = false
                state.provisionalSnapshot = nil
                state.undoStack.removeAll()
                state.width = 0
                state.height = 0
                state.viewportY = 0
                state.capturedMinY = 0
                state.capturedMaxY = 0
                state.prevDeltaY1 = nil
                state.prevDeltaY2 = nil
                state.isPaused = false
                state.consecutiveMissCount = 0
                state.rollbackStreak = 0
                state.opaqueTopStreak = 0
                state.opaqueBottomStreak = 0
                state.relaxTopStreak = 0
                state.relaxBottomStreak = 0
                state.pendingSubStrideDeltaY = nil
                state.subStrideStillCount = 0
                return s
            }
        }
        staging?.purge()
    }

    private nonisolated func reportError(_ error: Error) {
        let handler = errorHandlerLock.withLock { $0 }
        handler?(error)
    }

    // MARK: - Core Frame Processing

    private nonisolated func makeGeometry(width: Int, height: Int) -> FrameGeometry {
        let insetX = min(Int((config.horizontalInsetPoints * config.scale).rounded()), width / 10)
        let activeWidth = max(8, width - insetX * 2)
        let vScale2 = height >= 400 ? 2 : 1
        let ds2H = max(32, height / vScale2)
        let vScale4 = ds2H >= 160 ? 2 : 1
        let ds2W = min(240, max(40, activeWidth / 4))
        let ds4W = max(20, ds2W / 2)
        return FrameGeometry(
            width: width, height: height, insetX: insetX, activeWidth: activeWidth,
            vScale2: vScale2, vScale4: vScale4, vScaleTotal4: vScale2 * vScale4,
            ds2W: ds2W, ds2H: ds2H, ds4W: ds4W, ds4H: max(16, ds2H / vScale4)
        )
    }

    internal nonisolated static func passesBackpressureDropGate(
        _ result: RegistrationResult,
        safeHeight: Int
    ) -> Bool {
        guard safeHeight > 0, !result.isAmbiguousPeriodic else { return false }
        let overlap = safeHeight - abs(result.deltaY)
        guard overlap >= max(32, safeHeight / 6) else { return false }
        guard result.confidence >= 0.92,
              result.p60AlignedMAD <= 5.0,
              result.p85AlignedMAD <= 8.0 else { return false }
        return result.secondPeakZNCC < 0.90 || result.peakZNCCMargin >= 0.04
    }

    private nonisolated func processRawFrame(_ ptr: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, isBGRA: Bool, hadBackpressureDrop: Bool) throws -> ScrollingStitchProgress {
        let ptrBox = UncheckedRawPtr(raw: ptr)
        return try processLock.withLock {
            let ptr = ptrBox.raw
            let geom = makeGeometry(width: width, height: height)

            let snapshot = try stateLock.withLock { state -> (isFirst: Bool, anchor: AnchorFrame, recent: [AnchorFrame], minY: Int, maxY: Int, pTop: Int, pBot: Int, tStreak: Int, bStreak: Int, oTopStreak: Int, oBotStreak: Int, isProv: Bool, provTop: Int, provBot: Int, staging: StripDiskStagingBuffer, hH: Int, fH: Int, d1: Int?, d2: Int?) in
                if state.staging == nil {
                    let initialRGBA = try extractRGBASlice(from: ptrBox.raw, isBGRA: isBGRA, width: width, startRow: 0, rowCount: height, bytesPerRow: bytesPerRow)
                    let buf = StripDiskStagingBuffer(
                        width: width,
                        spillThresholdPixels: config.spillThresholdPixels,
                        highWatermarkBytes: config.highWatermarkBytes,
                        lowWatermarkBytes: config.lowWatermarkBytes
                    )
                    buf.onFailure = { [weak self] error in
                        self?.reportError(error)
                    }
                    try buf.appendStrip(rgbaPixels: initialRGBA, height: height)
                    fillProbeGrid(ptr: ptrBox.raw, bytesPerRow: bytesPerRow, geom: geom, dst: &scratch.curProbeGrid)
                    extractFeatures(ptr: ptrBox.raw, bytesPerRow: bytesPerRow, isBGRA: isBGRA, geom: geom)
                    let first = AnchorFrame(originY: 0, fullResSamples: scratch.curFullResSamples, ds2Luma: scratch.curDS2Luma, probeGrid: scratch.curProbeGrid, col4Energies: scratch.curCol4Energies)
                    state.width = width
                    state.height = height
                    state.staging = buf
                    state.viewportY = 0
                    state.capturedMinY = 0
                    state.capturedMaxY = height
                    state.currentAnchor = first
                    state.recentAnchors = [first]
                    state.safeTop = 0
                    state.safeBottom = height
                    state.persistentSafeTop = 0
                    state.persistentSafeBottom = height
                    state.opaqueTopStreak = 0
                    state.opaqueBottomStreak = 0
                    state.relaxTopStreak = 0
                    state.relaxBottomStreak = 0
                    state.pendingSubStrideDeltaY = nil
                    state.subStrideStillCount = 0
                    state.lastConfidence = 1.0
                    state.isPaused = false
                    state.consecutiveMissCount = 0
                    state.rollbackStreak = 0
                    return (true, first, [first], 0, height, 0, height, 0, 0, 0, 0, false, 0, height, buf, 0, 0, nil, nil)
                }
                guard state.width == width, state.height == height, let curAnchor = state.currentAnchor, let buf = state.staging else {
                    throw ScrollingStitchError.dimensionMismatch
                }
                return (false, curAnchor, state.recentAnchors, state.capturedMinY, state.capturedMaxY, state.persistentSafeTop, state.persistentSafeBottom, state.topResidualStreak, state.bottomResidualStreak, state.opaqueTopStreak, state.opaqueBottomStreak, state.isProvisional, state.provisionalSafeTop, state.provisionalSafeBottom, buf, state.pendingHeaderHeight, state.pendingFooterHeight, state.prevDeltaY1, state.prevDeltaY2)
            }

            if snapshot.isFirst { return stateLock.withLock { makeProgress(state: $0, status: .initialized, confidence: 1.0) } }

            let totalWithPending = snapshot.hH + snapshot.staging.totalHeight + snapshot.fH
            if totalWithPending >= config.maxOutputHeightPixels {
                return stateLock.withLock { makeProgress(state: $0, status: .heightLimitReached(totalHeight: totalWithPending), confidence: $0.lastConfidence) }
            }

            // 1. Sub-millisecond stationary probe
            fillProbeGrid(ptr: ptr, bytesPerRow: bytesPerRow, geom: geom, dst: &scratch.curProbeGrid)
            if isProbeGridStationary(prev: snapshot.anchor.probeGrid, cur: scratch.curProbeGrid) {
                return stateLock.withLock {
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
                }
            }

            // 2. Extract 60-col full-res strip + anti-aliased 2D ds2/ds4 pyramid + 5-col 1D gradient energies
            extractFeatures(ptr: ptr, bytesPerRow: bytesPerRow, isBGRA: isBGRA, geom: geom)

            // 3. Sparse 128-row motion confirmation
            if isSparseRowsStationary(prevSamples: snapshot.anchor.fullResSamples, curSamples: scratch.curFullResSamples, height: height) {
                return stateLock.withLock {
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
                }
            }

            // 4. Provisional safe-band validation / delayed-commit promotion or rollback
            var effectivePersistentTop = snapshot.pTop, effectivePersistentBottom = snapshot.pBot
            var activeAnchor = snapshot.anchor, activeMinY = snapshot.minY, activeMaxY = snapshot.maxY

            if snapshot.isProv {
                let provRes = registerAgainstAnchor(anchor: snapshot.anchor, geom: geom, safeTop: snapshot.provTop, safeBottom: snapshot.provBot)
                let provBackpressureGate = !hadBackpressureDrop
                    || Self.passesBackpressureDropGate(provRes, safeHeight: snapshot.provBot - snapshot.provTop)
                let provValid = !provRes.isAmbiguousPeriodic && provRes.confidence >= 0.84 && (provRes.p60AlignedMAD <= 6.0 || (provRes.confidence >= 0.97 && provRes.p25AlignedMAD <= 4.0)) && provBackpressureGate
                if provValid {
                    try snapshot.staging.commitProvisionalQueue()
                    effectivePersistentTop = snapshot.provTop
                    effectivePersistentBottom = snapshot.provBot
                    let pt = effectivePersistentTop, pb = effectivePersistentBottom
                    stateLock.withLock {
                        $0.persistentSafeTop = pt
                        $0.persistentSafeBottom = pb
                        $0.safeTop = pt
                        $0.safeBottom = pb
                        $0.isProvisional = false
                        $0.provisionalSnapshot = nil
                        $0.telemetry.provisionalPromotions += 1
                    }
                } else {
                    snapshot.staging.discardProvisionalQueue()
                    if let restored = stateLock.withLock({ state -> AnchorFrame? in
                        defer {
                            state.isProvisional = false
                            state.provisionalSnapshot = nil
                            state.telemetry.provisionalRollbacks += 1
                        }
                        guard let snap = state.provisionalSnapshot else { return nil }
                        state.viewportY = snap.viewportY
                        state.capturedMinY = snap.capturedMinY
                        state.capturedMaxY = snap.capturedMaxY
                        state.currentAnchor = snap.currentAnchor
                        state.recentAnchors = snap.recentAnchors
                        state.safeTop = snap.safeTop
                        state.safeBottom = snap.safeBottom
                        state.persistentSafeTop = snap.persistentSafeTop
                        state.persistentSafeBottom = snap.persistentSafeBottom
                        state.pendingHeaderRGBA = snap.pendingHeaderRGBA
                        state.pendingHeaderHeight = snap.pendingHeaderHeight
                        state.pendingFooterRGBA = snap.pendingFooterRGBA
                        state.pendingFooterHeight = snap.pendingFooterHeight
                        return snap.currentAnchor
                    }) {
                        activeAnchor = restored
                        (activeMinY, activeMaxY, effectivePersistentTop, effectivePersistentBottom) = stateLock.withLock { ($0.capturedMinY, $0.capturedMaxY, $0.persistentSafeTop, $0.persistentSafeBottom) }
                    }
                }
            }

            let (opaqueTop, opaqueBottom) = detectOpaqueSafeBand(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, height: height)
            let minSafeBandH = max(48, Int(Double(height) * 0.50))
            var candidateTop = max(effectivePersistentTop, opaqueTop)
            var candidateBottom = min(effectivePersistentBottom, opaqueBottom)
            if candidateBottom - candidateTop < minSafeBandH {
                candidateTop = effectivePersistentTop
                candidateBottom = effectivePersistentBottom
            }
            let safeHeight = candidateBottom - candidateTop
            guard safeHeight >= 32 else {
                return try handleRegistrationMiss(
                    primaryRes: RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: 0),
                    activeAnchor: activeAnchor, recentAnchors: snapshot.recent, curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA,
                    geom: geom, safeTop: effectivePersistentTop, safeBottom: effectivePersistentBottom, staging: snapshot.staging, hadBackpressureDrop: hadBackpressureDrop
                )
            }

            if isSparseRowsStationary(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, height: height) {
                return stateLock.withLock {
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
                }
            }

            // 5. Resilient low-texture energy gate
            if !hasSufficientTexture(samples: scratch.curFullResSamples, height: height, yStart: candidateTop, yEnd: candidateBottom) {
                return stateLock.withLock { makeProgress(state: $0, status: .lowTexture, confidence: $0.lastConfidence) }
            }

            // 6. Shadow Mode 2nd-order velocity prediction (telemetry only)
            let maxAllowedStep = Int(Double(safeHeight) * 0.86)
            let normalMaxStep = Int(Double(safeHeight) * 0.78)
            var predictedDeltaY: Int?
            if let d1 = snapshot.d1, let d2 = snapshot.d2 {
                predictedDeltaY = max(-maxAllowedStep, min(maxAllowedStep, d1 + (d1 - d2) / 2))
            }

            // 7. Coarse-to-fine registration + pixel verification
            let primaryRes = registerAgainstAnchor(anchor: activeAnchor, geom: geom, safeTop: candidateTop, safeBottom: candidateBottom, hintDeltaY: snapshot.d1)

            if (primaryRes.confidence < config.minConfidence || primaryRes.p60AlignedMAD > config.maxAlignedPixelMAD || primaryRes.isAmbiguousPeriodic),
               (candidateTop > effectivePersistentTop || candidateBottom < effectivePersistentBottom) {
                let zeroCheck = verifyZeroShiftDirect(anchor: activeAnchor, safeTop: effectivePersistentTop, safeBottom: effectivePersistentBottom)
                if zeroCheck.confidence >= config.minConfidence && zeroCheck.p60MAD <= config.maxAlignedPixelMAD {
                    return stateLock.withLock {
                        $0.lastConfidence = zeroCheck.confidence
                        $0.consecutiveMissCount = 0
                        $0.rollbackStreak = 0
                        $0.isPaused = false
                        return makeProgress(state: $0, status: .stationary, confidence: zeroCheck.confidence)
                    }
                }
            }

            let useV2 = FeatureFlags.shared.isEnabled(.scrollingSlabPieceTable)
            let legacyPassedPixelGate = (primaryRes.p60AlignedMAD <= config.maxAlignedPixelMAD && (primaryRes.confidence >= 0.76 || primaryRes.p60AlignedMAD <= 4.0))
                || (primaryRes.confidence >= 0.97 && primaryRes.p25AlignedMAD <= 4.0)
            let passedLazySwapGate = useV2
                && !hadBackpressureDrop
                && !primaryRes.isAmbiguousPeriodic
                && primaryRes.inlierFraction >= 0.40
                && primaryRes.inlierCount >= 64
                && primaryRes.inlierZNCC >= 0.96
                && primaryRes.inlierFullColMAD <= 1.2
                && primaryRes.p25AlignedMAD <= 2.5
                && primaryRes.outlierBandCount <= 2
                && primaryRes.textInlierFraction >= 0.45
                && (primaryRes.secondPeakInlierFullColMAD - primaryRes.inlierFullColMAD >= 0.25
                    || primaryRes.inlierZNCC - primaryRes.secondPeakInlierZNCC >= 0.01
                    || primaryRes.textInlierFraction - primaryRes.secondPeakTextInlierFraction >= 0.15
                    || primaryRes.inlierFraction - primaryRes.secondPeakInlierFraction >= 0.12
                    || (primaryRes.inlierFullColMAD <= 0.05
                        && primaryRes.inlierCount >= max(240, Int(Double(primaryRes.secondPeakInlierCount) * 1.5))))
            let effectiveConfidence = passedLazySwapGate ? max(primaryRes.confidence, primaryRes.inlierZNCC) : primaryRes.confidence
            let passedPixelGate = legacyPassedPixelGate || passedLazySwapGate
            let wideStepAllowed = abs(primaryRes.deltaY) <= normalMaxStep
                || (abs(primaryRes.deltaY) <= maxAllowedStep && effectiveConfidence >= 0.88 && (primaryRes.p60AlignedMAD <= 5.0 || passedLazySwapGate))
            let passedBackpressureGate = !hadBackpressureDrop
                || Self.passesBackpressureDropGate(primaryRes, safeHeight: safeHeight)
            if !primaryRes.isAmbiguousPeriodic, effectiveConfidence >= config.minConfidence, passedPixelGate, wideStepAllowed, passedBackpressureGate {
                if let pred = predictedDeltaY, abs(primaryRes.deltaY) > 2 {
                    stateLock.withLock {
                        $0.telemetry.predictionAttempts += 1
                        if abs(pred - primaryRes.deltaY) <= 24 {
                            $0.telemetry.predictionHits += 1
                            $0.telemetry.estimatedSavedMs += primaryRes.coarseSearchMs
                        }
                        else { $0.telemetry.predictionFallbacks += 1 }
                    }
                }
                if !config.allowBidirectional && primaryRes.deltaY < -2 {
                    return stateLock.withLock {
                        $0.lastConfidence = effectiveConfidence
                        $0.consecutiveMissCount = 0
                        if abs(primaryRes.deltaY) < 12 && $0.rollbackStreak == 0 {
                            $0.rollbackStreak = 1
                            $0.isPaused = false
                            return makeProgress(state: $0, status: .recovering(confidence: effectiveConfidence, missCount: 1), confidence: effectiveConfidence)
                        }
                        $0.rollbackStreak += 1
                        $0.isPaused = true
                        return makeProgress(state: $0, status: .rolledBack(deltaY: primaryRes.deltaY), confidence: effectiveConfidence)
                    }
                }
                if abs(primaryRes.deltaY) <= 2 {
                    return stateLock.withLock {
                        $0.lastConfidence = effectiveConfidence
                        $0.consecutiveMissCount = 0
                        $0.rollbackStreak = 0
                        $0.isPaused = false
                        return makeProgress(state: $0, status: .stationary, confidence: effectiveConfidence)
                    }
                }
                if config.minCommitStridePixels > 0, !snapshot.isProv, abs(primaryRes.deltaY) < config.minCommitStridePixels {
                    let shouldHoldSubStride: Bool = stateLock.withLock { state in
                        if let prevSub = state.pendingSubStrideDeltaY, abs(primaryRes.deltaY - prevSub) <= 1 {
                            state.subStrideStillCount += 1
                        } else {
                            state.pendingSubStrideDeltaY = primaryRes.deltaY
                            state.subStrideStillCount = 0
                        }
                        if state.subStrideStillCount < 3 {
                            state.consecutiveMissCount = 0
                            state.rollbackStreak = 0
                            state.isPaused = false
                            return true
                        }
                        state.pendingSubStrideDeltaY = nil
                        state.subStrideStillCount = 0
                        return false
                    }
                    if shouldHoldSubStride {
                        return stateLock.withLock { makeProgress(state: $0, status: .stationary, confidence: effectiveConfidence) }
                    }
                } else if config.minCommitStridePixels > 0 {
                    stateLock.withLock {
                        $0.pendingSubStrideDeltaY = nil
                        $0.subStrideStillCount = 0
                    }
                }

                return try applyMatchedDisplacement(
                    deltaY: primaryRes.deltaY, confidence: effectiveConfidence, reuseAlignedResiduals: primaryRes.residualsReadyForDeltaY,
                    activeAnchor: activeAnchor, recentAnchors: snapshot.recent, capturedMinY: activeMinY, capturedMaxY: activeMaxY,
                    curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA, geom: geom,
                    candidateTop: candidateTop, candidateBottom: candidateBottom, opaqueTop: opaqueTop, opaqueBottom: opaqueBottom,
                    snapshot: (effectivePersistentTop, effectivePersistentBottom, snapshot.tStreak, snapshot.bStreak, snapshot.oTopStreak, snapshot.oBotStreak),
                    staging: snapshot.staging, provisionalMode: false, hadBackpressureDrop: hadBackpressureDrop
                )
            }

            // 8. Provisional Safe Band (first-frame large scroll with fixed bar) -> RAM delayed commit
            if snapshot.staging.stripCount == 1, !snapshot.isProv {
                let insetTop = max(candidateTop, Int(Double(height) * 0.15)), insetBottom = min(candidateBottom, Int(Double(height) * 0.85))
                if insetBottom - insetTop >= 48 {
                    let provRes = registerAgainstAnchor(anchor: activeAnchor, geom: geom, safeTop: insetTop, safeBottom: insetBottom)
                    let provMaxStep = Int(Double(insetBottom - insetTop) * 0.78)
                    let provBackpressureGate = !hadBackpressureDrop
                        || Self.passesBackpressureDropGate(provRes, safeHeight: insetBottom - insetTop)
                    if !provRes.isAmbiguousPeriodic, provRes.confidence >= 0.86, provRes.p60AlignedMAD <= 5.0,
                       abs(provRes.deltaY) > 2, abs(provRes.deltaY) <= provMaxStep, (config.allowBidirectional || provRes.deltaY > 0), provBackpressureGate {
                        computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: 0, safeBottom: height, deltaY: provRes.deltaY, out: &scratch.alignedResiduals)
                        let (inferredTop, inferredBottom) = inferProvisionalSafeBand(alignedResiduals: scratch.alignedResiduals, height: height, fallbackTop: insetTop, fallbackBottom: insetBottom)
                        let snapAnchor = activeAnchor
                        stateLock.withLock {
                            $0.provisionalSnapshot = ProvisionalRollbackSnapshot(
                                viewportY: $0.viewportY, capturedMinY: $0.capturedMinY, capturedMaxY: $0.capturedMaxY,
                                currentAnchor: snapAnchor, recentAnchors: $0.recentAnchors, safeTop: $0.safeTop, safeBottom: $0.safeBottom,
                                persistentSafeTop: $0.persistentSafeTop, persistentSafeBottom: $0.persistentSafeBottom,
                                pendingHeaderRGBA: $0.pendingHeaderRGBA, pendingHeaderHeight: $0.pendingHeaderHeight,
                                pendingFooterRGBA: $0.pendingFooterRGBA, pendingFooterHeight: $0.pendingFooterHeight
                            )
                            $0.isProvisional = true
                            $0.provisionalSafeTop = inferredTop
                            $0.provisionalSafeBottom = inferredBottom
                        }
                        return try applyMatchedDisplacement(
                            deltaY: provRes.deltaY, confidence: provRes.confidence, reuseAlignedResiduals: false,
                            activeAnchor: activeAnchor, recentAnchors: snapshot.recent, capturedMinY: activeMinY, capturedMaxY: activeMaxY,
                            curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA, geom: geom, candidateTop: inferredTop, candidateBottom: inferredBottom,
                            opaqueTop: inferredTop, opaqueBottom: inferredBottom,
                            snapshot: (inferredTop, inferredBottom, 0, 0, 0, 0), staging: snapshot.staging, provisionalMode: true, hadBackpressureDrop: hadBackpressureDrop
                        )
                    }
                }
            }

            // 9. Multi-anchor recovery + grace window
            return try handleRegistrationMiss(
                primaryRes: primaryRes, activeAnchor: activeAnchor, recentAnchors: snapshot.recent,
                curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA, geom: geom,
                safeTop: candidateTop, safeBottom: candidateBottom, staging: snapshot.staging, hadBackpressureDrop: hadBackpressureDrop
            )
        }
    }

    private nonisolated func applyMatchedDisplacement(
        deltaY rawDeltaY: Int, confidence: Double, reuseAlignedResiduals: Bool,
        activeAnchor: AnchorFrame, recentAnchors: [AnchorFrame], capturedMinY: Int, capturedMaxY: Int,
        curPtr: UnsafeRawPointer, curBPR: Int, curIsBGRA: Bool, geom: FrameGeometry,
        candidateTop: Int, candidateBottom: Int, opaqueTop: Int, opaqueBottom: Int,
        snapshot: (persistentTop: Int, persistentBottom: Int, topStreak: Int, bottomStreak: Int, opaqueTopStreak: Int, opaqueBottomStreak: Int),
        staging: StripDiskStagingBuffer, provisionalMode: Bool, hadBackpressureDrop: Bool
    ) throws -> ScrollingStitchProgress {
        // Verify newly proposed opaque edge trims don't actually scroll WITH rawDeltaY (e.g. uniform scrolling banner)
        var verifiedTop = candidateTop
        var verifiedBottom = candidateBottom
        var verifiedOpaqueTop = opaqueTop
        var verifiedOpaqueBottom = opaqueBottom
        if !provisionalMode, opaqueTop > snapshot.persistentTop, opaqueTop - abs(rawDeltaY) >= 8 {
            computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: 0, safeBottom: opaqueTop, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
            if !scratch.alignedResiduals.isEmpty && percentileMADs(scratch.alignedResiduals).p60 <= 2.5 {
                verifiedOpaqueTop = snapshot.persistentTop
                verifiedTop = snapshot.persistentTop
            }
        }
        if !provisionalMode, opaqueBottom < snapshot.persistentBottom, (geom.height - opaqueBottom) - abs(rawDeltaY) >= 8 {
            computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: opaqueBottom, safeBottom: geom.height, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
            if !scratch.alignedResiduals.isEmpty && percentileMADs(scratch.alignedResiduals).p60 <= 2.5 {
                verifiedOpaqueBottom = snapshot.persistentBottom
                verifiedBottom = snapshot.persistentBottom
            }
        }

        if !reuseAlignedResiduals || verifiedTop != candidateTop || verifiedBottom != candidateBottom {
            computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: verifiedTop, safeBottom: verifiedBottom, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
        }
        let (refinedTop, refinedBottom, nextTopStreak, nextBottomStreak) = provisionalMode
            ? (verifiedTop, verifiedBottom, 0, 0)
            : updateTranslucentPersistenceGate(alignedResiduals: scratch.alignedResiduals, safeTop: verifiedTop, safeBottom: verifiedBottom, height: geom.height, prevPersistentTop: snapshot.persistentTop, prevPersistentBottom: snapshot.persistentBottom, topStreak: snapshot.topStreak, bottomStreak: snapshot.bottomStreak)
        let nextOpaqueTopStreak = (verifiedOpaqueTop > snapshot.persistentTop || (verifiedOpaqueTop >= 6 && verifiedOpaqueTop == snapshot.persistentTop)) ? snapshot.opaqueTopStreak + 1 : 0
        let nextOpaqueBottomStreak = (verifiedOpaqueBottom < snapshot.persistentBottom || (geom.height - verifiedOpaqueBottom >= 6 && verifiedOpaqueBottom == snapshot.persistentBottom)) ? snapshot.opaqueBottomStreak + 1 : 0

        // Active safe-band relaxation if a previously locked edge band is now scrolling with rawDeltaY
        var relaxTop = false
        var relaxBottom = false
        if !provisionalMode && abs(rawDeltaY) > 4 {
            if snapshot.persistentTop > 0 {
                var changed = 0, total = 0
                let step = max(1, snapshot.persistentTop / 16)
                var y = 0
                while y < snapshot.persistentTop {
                    if rowP85Diff(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, y: y) > 4 { changed += 1 }
                    total += 1
                    y += step
                }
                if total > 0 && Double(changed) / Double(total) >= 0.6 {
                    computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: 0, safeBottom: snapshot.persistentTop, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
                    if !scratch.alignedResiduals.isEmpty && percentileMADs(scratch.alignedResiduals).p60 <= 2.5 { relaxTop = true }
                }
            }
            if snapshot.persistentBottom < geom.height {
                var changed = 0, total = 0
                let span = geom.height - snapshot.persistentBottom
                let step = max(1, span / 16)
                var y = snapshot.persistentBottom
                while y < geom.height {
                    if rowP85Diff(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, y: y) > 4 { changed += 1 }
                    total += 1
                    y += step
                }
                if total > 0 && Double(changed) / Double(total) >= 0.6 {
                    computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: snapshot.persistentBottom, safeBottom: geom.height, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
                    if !scratch.alignedResiduals.isEmpty && percentileMADs(scratch.alignedResiduals).p60 <= 2.5 { relaxBottom = true }
                }
            }
        }
        let finalRelaxTop = relaxTop
        let finalRelaxBottom = relaxBottom

        // Odometry + Loop Closure snap against recentAnchors when revisiting captured territory
        var viewportY = activeAnchor.originY + rawDeltaY
        let safeH = refinedBottom - refinedTop
        if viewportY + refinedBottom <= capturedMaxY, viewportY + refinedTop >= capturedMinY, recentAnchors.count > 1, safeH >= 32 {
            let searchRadius = Int(Double(safeH) * 0.65)
            for hist in recentAnchors.reversed() where hist.originY != activeAnchor.originY && abs(viewportY - hist.originY) <= searchRadius {
                let loopRes = registerAgainstAnchor(anchor: hist, geom: geom, safeTop: refinedTop, safeBottom: refinedBottom)
                let candidateY = hist.originY + loopRes.deltaY
                let loopBackpressureGate = !hadBackpressureDrop
                    || Self.passesBackpressureDropGate(loopRes, safeHeight: safeH)
                if !loopRes.isAmbiguousPeriodic, loopRes.confidence >= 0.94, loopRes.p60AlignedMAD <= 2.5, abs(candidateY - viewportY) <= 16, loopBackpressureGate {
                    viewportY = candidateY
                    stateLock.withLock { $0.telemetry.loopClosureSnaps += 1 }
                    break
                }
            }
        }

        let resolvedViewportY = viewportY
        let width = geom.width, height = geom.height
        let (prevHeaderH, prevFooterH) = stateLock.withLock { ($0.pendingHeaderHeight, $0.pendingFooterHeight) }
        let newHeaderHeight = max(0, refinedTop), newFooterHeight = max(0, height - refinedBottom)
        let plannedFooterTrim = (!provisionalMode && newFooterHeight > prevFooterH && (newFooterHeight - prevFooterH) < (staging.lastStripHeight ?? 0)) ? (newFooterHeight - prevFooterH) : 0
        let plannedHeaderTrim = (!provisionalMode && newHeaderHeight > prevHeaderH && (newHeaderHeight - prevHeaderH) < (staging.firstStripHeight ?? 0)) ? (newHeaderHeight - prevHeaderH) : 0

        let tailExtension = min(safeH, max(0, (resolvedViewportY + refinedBottom) - (capturedMaxY - plannedFooterTrim)))
        let headExtension = config.allowBidirectional ? min(safeH, max(0, (capturedMinY + plannedHeaderTrim) - (resolvedViewportY + refinedTop))) : 0
        let newAnchor = AnchorFrame(originY: resolvedViewportY, fullResSamples: scratch.curFullResSamples, ds2Luma: scratch.curDS2Luma, probeGrid: scratch.curProbeGrid, col4Energies: scratch.curCol4Energies)

        // Case A / Case B: Extension at Tail (down) or Head (up)
        if tailExtension > 2 || headExtension > 2 {
            let isHead = tailExtension <= 2
            let extensionRows = isHead ? headExtension : tailExtension
            let edgeBandH = isHead ? newHeaderHeight : newFooterHeight
            let edgeBandData: Data? = edgeBandH > 0 ? try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: isHead ? 0 : refinedBottom, rowCount: edgeBandH, bytesPerRow: curBPR) : nil
            let featherRows = min(config.seamFeatherRows, max(0, extensionRows / 2))
            let overlapStart = isHead ? (refinedTop + extensionRows) : (refinedBottom - extensionRows - featherRows)
            let overlapValid = featherRows > 0 && (isHead ? overlapStart + featherRows <= refinedBottom : overlapStart >= refinedTop)
            let overlapSlice: Data? = overlapValid ? try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: overlapStart, rowCount: featherRows, bytesPerRow: curBPR) : nil

            let otherEdgeH = isHead ? prevFooterH : prevHeaderH
            let plannedTrim = isHead ? plannedHeaderTrim : plannedFooterTrim
            let clampedRows = min(extensionRows, max(0, config.maxOutputHeightPixels - otherEdgeH - (staging.totalHeight - plannedTrim) - edgeBandH))
            guard clampedRows > 0 else {
                return stateLock.withLock { makeProgress(state: $0, status: .heightLimitReached(totalHeight: $0.pendingHeaderHeight + staging.totalHeight + $0.pendingFooterHeight), confidence: confidence) }
            }
            let sliceStart = isHead ? (refinedTop + extensionRows - clampedRows) : (refinedBottom - extensionRows)
            let finalStripData = try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: sliceStart, rowCount: clampedRows, bytesPerRow: curBPR)

            if provisionalMode {
                try staging.stageProvisionalStrip(isHead: isHead, rgbaPixels: finalStripData, height: clampedRows, overlapRows: overlapSlice, featherRows: featherRows)
                return stateLock.withLock { state in
                    if isHead {
                        state.capturedMinY -= clampedRows
                        if edgeBandH > 0 {
                            state.pendingHeaderRGBA = edgeBandData
                            state.pendingHeaderHeight = edgeBandH
                        }
                    } else {
                        state.capturedMaxY += clampedRows
                        state.pendingFooterRGBA = edgeBandData
                        state.pendingFooterHeight = edgeBandH
                    }
                    finalizeStateUpdate(&state, viewportY: resolvedViewportY, newAnchor: newAnchor, refinedTop: refinedTop, refinedBottom: refinedBottom, topStreak: nextTopStreak, bottomStreak: nextBottomStreak, opaqueTopStreak: nextOpaqueTopStreak, opaqueBottomStreak: nextOpaqueBottomStreak, relaxTop: finalRelaxTop, relaxBottom: finalRelaxBottom, frameHeight: height, rawDeltaY: rawDeltaY, confidence: confidence, commitBand: false)
                    let totalH = state.pendingHeaderHeight + staging.totalHeight + state.pendingFooterHeight
                    return makeProgress(state: state, status: isHead ? .prepended(deltaY: clampedRows, confidence: confidence, totalHeight: totalH) : .appended(deltaY: clampedRows, confidence: confidence, totalHeight: totalH), confidence: confidence)
                }
            }

            return try stateLock.withLock { state in
                if isHead {
                    if plannedTrim > 0 {
                        _ = try staging.trimTopRows(plannedTrim)
                        state.capturedMinY += plannedTrim
                    }
                    if let overlapSlice { _ = try staging.blendHeadRows(with: overlapSlice, rowCount: featherRows) }
                    try staging.prependStrip(rgbaPixels: finalStripData, height: clampedRows)
                    state.capturedMinY -= clampedRows
                    if edgeBandH > 0 {
                        state.pendingHeaderRGBA = edgeBandData
                        state.pendingHeaderHeight = edgeBandH
                    }
                } else {
                    let prevPendingData = state.pendingFooterRGBA
                    var trimmedData: Data?, trimmedCount = 0
                    if plannedTrim > 0 {
                        trimmedData = try staging.trimBottomRows(plannedTrim)
                        trimmedCount = plannedTrim
                        state.capturedMaxY -= plannedTrim
                    }
                    var originalTail: Data?, blendedCount = 0
                    if let overlapSlice {
                        originalTail = try staging.blendTailRows(with: overlapSlice, rowCount: featherRows)
                        if originalTail != nil {
                            blendedCount = featherRows
                        }
                    }
                    let checkpoint = UndoCheckpoint(
                        prevAnchor: activeAnchor, prevViewportY: state.viewportY, prevCapturedMinY: state.capturedMinY, prevCapturedMaxY: state.capturedMaxY,
                        prevSafeTop: state.safeTop, prevSafeBottom: state.safeBottom, prevPersistentTop: state.persistentSafeTop, prevPersistentBottom: state.persistentSafeBottom,
                        prevTopStreak: state.topResidualStreak, prevBottomStreak: state.bottomResidualStreak,
                        prevPendingHeaderRGBA: state.pendingHeaderRGBA, prevPendingHeaderHeight: state.pendingHeaderHeight,
                        prevPendingFooterRGBA: prevPendingData, prevPendingFooterHeight: prevFooterH,
                        trimmedFooterRows: trimmedData, trimmedFooterCount: trimmedCount, originalTailRows: originalTail, blendedTailCount: blendedCount
                    )
                    try staging.appendStrip(rgbaPixels: finalStripData, height: clampedRows)
                    state.undoStack.append(checkpoint)
                    if state.undoStack.count > Self.maxUndoCheckpoints { state.undoStack.removeFirst(state.undoStack.count - Self.maxUndoCheckpoints) }
                    state.capturedMaxY += clampedRows
                    state.pendingFooterRGBA = edgeBandData
                    state.pendingFooterHeight = edgeBandH
                }
                finalizeStateUpdate(&state, viewportY: resolvedViewportY, newAnchor: newAnchor, refinedTop: refinedTop, refinedBottom: refinedBottom, topStreak: nextTopStreak, bottomStreak: nextBottomStreak, opaqueTopStreak: nextOpaqueTopStreak, opaqueBottomStreak: nextOpaqueBottomStreak, relaxTop: finalRelaxTop, relaxBottom: finalRelaxBottom, frameHeight: height, rawDeltaY: rawDeltaY, confidence: confidence, commitBand: true)
                let reportedH = state.pendingHeaderHeight + staging.totalHeight + state.pendingFooterHeight
                return makeProgress(state: state, status: isHead ? .prepended(deltaY: clampedRows, confidence: confidence, totalHeight: reportedH) : .appended(deltaY: clampedRows, confidence: confidence, totalHeight: reportedH), confidence: confidence)
            }
        }

        // Case C: Inside already-captured [capturedMinY, capturedMaxY)
        return stateLock.withLock { state in
            finalizeStateUpdate(&state, viewportY: resolvedViewportY, newAnchor: newAnchor, refinedTop: refinedTop, refinedBottom: refinedBottom, topStreak: nextTopStreak, bottomStreak: nextBottomStreak, opaqueTopStreak: nextOpaqueTopStreak, opaqueBottomStreak: nextOpaqueBottomStreak, relaxTop: finalRelaxTop, relaxBottom: finalRelaxBottom, frameHeight: height, rawDeltaY: rawDeltaY, confidence: confidence, commitBand: false)
            return makeProgress(state: state, status: .inCapturedRange(viewportY: resolvedViewportY, confidence: confidence), confidence: confidence)
        }
    }

    private nonisolated func finalizeStateUpdate(
        _ state: inout SessionState, viewportY: Int, newAnchor: AnchorFrame,
        refinedTop: Int, refinedBottom: Int, topStreak: Int, bottomStreak: Int,
        opaqueTopStreak: Int, opaqueBottomStreak: Int, relaxTop: Bool, relaxBottom: Bool, frameHeight: Int,
        rawDeltaY: Int, confidence: Double, commitBand: Bool
    ) {
        state.viewportY = viewportY
        state.currentAnchor = newAnchor
        appendRecentAnchor(&state.recentAnchors, anchor: newAnchor)
        if commitBand {
            state.safeTop = refinedTop
            state.safeBottom = refinedBottom
            state.topResidualStreak = topStreak
            state.bottomResidualStreak = bottomStreak
            state.opaqueTopStreak = opaqueTopStreak
            state.opaqueBottomStreak = opaqueBottomStreak
            if opaqueTopStreak >= 2 || topStreak >= 2 { state.persistentSafeTop = refinedTop }
            if opaqueBottomStreak >= 2 || bottomStreak >= 2 { state.persistentSafeBottom = refinedBottom }
            if relaxTop {
                state.relaxTopStreak += 1
                if state.relaxTopStreak >= 2 {
                    state.persistentSafeTop = 0
                    state.safeTop = 0
                    state.relaxTopStreak = 0
                }
            } else {
                state.relaxTopStreak = 0
            }
            if relaxBottom {
                state.relaxBottomStreak += 1
                if state.relaxBottomStreak >= 2 {
                    state.persistentSafeBottom = frameHeight
                    state.safeBottom = frameHeight
                    state.relaxBottomStreak = 0
                }
            } else {
                state.relaxBottomStreak = 0
            }
        }
        state.lastConfidence = confidence
        state.isPaused = false
        state.consecutiveMissCount = 0
        state.rollbackStreak = 0
        state.prevDeltaY2 = state.prevDeltaY1
        state.prevDeltaY1 = rawDeltaY
    }

    private nonisolated func appendRecentAnchor(_ list: inout [AnchorFrame], anchor: AnchorFrame) {
        if let idx = list.firstIndex(where: { abs($0.originY - anchor.originY) < 40 }) { list[idx] = anchor }
        else { list.append(anchor) }
        if list.count > Self.maxRecentAnchors {
            let minIdx = list.enumerated().min(by: { $0.element.originY < $1.element.originY })?.offset ?? 0
            let maxIdx = list.enumerated().max(by: { $0.element.originY < $1.element.originY })?.offset ?? 0
            let removeIdx = (0..<list.count).first { $0 != minIdx && $0 != maxIdx } ?? 0
            list.remove(at: removeIdx)
        }
    }

    private nonisolated func inferProvisionalSafeBand(alignedResiduals: [(curRow: Int, mad: Double)], height: Int, fallbackTop: Int, fallbackBottom: Int) -> (top: Int, bottom: Int) {
        guard !alignedResiduals.isEmpty else { return (fallbackTop, fallbackBottom) }
        let maxMargin = Int(Double(height) * 0.35)
        var topBand = 0
        for (idx, entry) in alignedResiduals.prefix(maxMargin).enumerated() { if entry.mad > 3.0 { topBand = idx + 1 } else if topBand > 0 { break } }
        var bottomBand = 0
        for (idx, entry) in alignedResiduals.suffix(maxMargin).reversed().enumerated() { if entry.mad > 3.0 { bottomBand = idx + 1 } else if bottomBand > 0 { break } }
        let outTop = topBand >= 6 ? topBand : 0
        let outBottom = bottomBand >= 6 ? (height - bottomBand) : height
        return (outBottom - outTop >= 48) ? (outTop, outBottom) : (fallbackTop, fallbackBottom)
    }

    private nonisolated func handleRegistrationMiss(
        primaryRes: RegistrationResult, activeAnchor: AnchorFrame, recentAnchors: [AnchorFrame],
        curPtr: UnsafeRawPointer, curBPR: Int, curIsBGRA: Bool, geom: FrameGeometry,
        safeTop: Int, safeBottom: Int, staging: StripDiskStagingBuffer, hadBackpressureDrop: Bool
    ) throws -> ScrollingStitchProgress {
        let safeHeight = safeBottom - safeTop, maxAllowedStep = Int(Double(safeHeight) * 0.86)
        let recoveryThreshold = max(config.minConfidence + 0.04, 0.80)
        let (minY, maxY, snap) = stateLock.withLock { ($0.capturedMinY, $0.capturedMaxY, ($0.persistentSafeTop, $0.persistentSafeBottom, $0.topResidualStreak, $0.bottomResidualStreak, $0.opaqueTopStreak, $0.opaqueBottomStreak)) }

        for oldAnchor in recentAnchors.reversed() where oldAnchor.originY != activeAnchor.originY {
            guard abs(oldAnchor.originY - activeAnchor.originY) <= maxAllowedStep * 2 else { continue }
            let res = registerAgainstAnchor(anchor: oldAnchor, geom: geom, safeTop: safeTop, safeBottom: safeBottom)
            guard !res.isAmbiguousPeriodic, res.confidence >= recoveryThreshold, res.p60AlignedMAD <= config.maxAlignedPixelMAD else { continue }
            if hadBackpressureDrop, !Self.passesBackpressureDropGate(res, safeHeight: safeHeight) { continue }
            let effectiveDelta = (oldAnchor.originY + res.deltaY) - activeAnchor.originY
            if abs(effectiveDelta) <= 2 {
                return stateLock.withLock {
                    $0.lastConfidence = res.confidence
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: res.confidence)
                }
            }
            if !config.allowBidirectional && effectiveDelta < -2 {
                return stateLock.withLock {
                    $0.lastConfidence = res.confidence
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak += 1
                    $0.isPaused = true
                    return makeProgress(state: $0, status: .rolledBack(deltaY: effectiveDelta), confidence: res.confidence)
                }
            }
            if abs(effectiveDelta) <= maxAllowedStep {
                if safeHeight - abs(effectiveDelta) >= 16 {
                    computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeBottom: safeBottom, deltaY: effectiveDelta, out: &scratch.alignedResiduals)
                    guard percentileMADs(scratch.alignedResiduals).p60 <= config.maxAlignedPixelMAD + 4.0 else { continue }
                }
                return try applyMatchedDisplacement(
                    deltaY: effectiveDelta, confidence: res.confidence, reuseAlignedResiduals: false,
                    activeAnchor: activeAnchor, recentAnchors: recentAnchors, capturedMinY: minY, capturedMaxY: maxY,
                    curPtr: curPtr, curBPR: curBPR, curIsBGRA: curIsBGRA, geom: geom, candidateTop: safeTop, candidateBottom: safeBottom,
                    opaqueTop: safeTop, opaqueBottom: safeBottom,
                    snapshot: snap, staging: staging, provisionalMode: false, hadBackpressureDrop: hadBackpressureDrop
                )
            }
        }

        return stateLock.withLock { state in
            state.consecutiveMissCount += 1
            if state.consecutiveMissCount <= config.recoveryGraceFrames {
                return makeProgress(state: state, status: .recovering(confidence: primaryRes.confidence, missCount: state.consecutiveMissCount), confidence: state.lastConfidence)
            }
            state.lastConfidence = primaryRes.confidence
            state.isPaused = true
            return makeProgress(state: state, status: .tooFast(confidence: primaryRes.confidence), confidence: primaryRes.confidence)
        }
    }

    private nonisolated func makeProgress(state: SessionState, status: ScrollingStitchStatus, confidence: Double) -> ScrollingStitchProgress {
        let total = state.pendingHeaderHeight + (state.staging?.totalHeight ?? 0) + state.pendingFooterHeight
        return ScrollingStitchProgress(
            status: status, totalHeight: total, width: state.width, confidence: confidence,
            stripCount: state.staging?.stripCount ?? 0, safeBand: state.safeTop...max(state.safeTop, state.safeBottom - 1),
            spilledToDisk: state.staging?.hasSpilledToDisk ?? false, isPaused: state.isPaused,
            isProvisional: state.isProvisional, viewportY: state.viewportY
        )
    }

    // MARK: - Single-Pass Feature Extraction & Probe

    private nonisolated func extractRGBA(from image: CGImage) throws -> Data {
        let w = image.width, h = image.height, bpr = w * 4
        var rgba = Data(count: bpr * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = rgba.withUnsafeMutableBytes { outRaw -> Bool in
            guard let ctx = CGContext(data: outRaw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw ScrollingStitchError.invalidImage }
        return rgba
    }

    private nonisolated func extractRGBASlice(from ptr: UnsafeRawPointer, isBGRA: Bool, width: Int, startRow: Int, rowCount: Int, bytesPerRow: Int) throws -> Data {
        guard rowCount > 0 else { return Data() }
        ScrollingBaselineProbe.record(.rgbaExtraction, isStart: true)
        defer { ScrollingBaselineProbe.record(.rgbaExtraction, isStart: false) }
        let tightBPR = width * 4, srcStart = ptr.advanced(by: startRow * bytesPerRow)
        if !isBGRA {
            if bytesPerRow == tightBPR { return Data(bytes: srcStart, count: rowCount * tightBPR) }
            var out = Data(count: rowCount * tightBPR)
            out.withUnsafeMutableBytes { outRaw in
                if let dst = outRaw.baseAddress {
                    for r in 0..<rowCount { memcpy(dst.advanced(by: r * tightBPR), srcStart.advanced(by: r * bytesPerRow), tightBPR) }
                }
            }
            return out
        }
        var out = Data(count: rowCount * tightBPR)
        let ok = out.withUnsafeMutableBytes { outRaw -> Bool in
            guard let dst = outRaw.baseAddress else { return false }
            var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcStart), height: vImagePixelCount(rowCount), width: vImagePixelCount(width), rowBytes: bytesPerRow)
            var dstBuf = vImage_Buffer(data: dst, height: vImagePixelCount(rowCount), width: vImagePixelCount(width), rowBytes: tightBPR)
            let map: [UInt8] = [2, 1, 0, 3]
            return vImagePermuteChannels_ARGB8888(&srcBuf, &dstBuf, map, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        guard ok else { throw ScrollingStitchError.invalidImage }
        return out
    }

    @inline(__always)
    private nonisolated func rawLuma(_ bytes: UnsafePointer<UInt8>, offset: Int, isBGRA: Bool) -> Int {
        let b0 = Int(bytes[offset]), b1 = Int(bytes[offset + 1]), b2 = Int(bytes[offset + 2])
        return isBGRA ? ((54 * b2 + 183 * b1 + 18 * b0) >> 8) : ((54 * b0 + 183 * b1 + 18 * b2) >> 8)
    }

    private nonisolated func fillProbeGrid(ptr: UnsafeRawPointer, bytesPerRow: Int, geom: FrameGeometry, dst: inout [UInt8]) {
        let rows = Self.probeRows, cols = Self.probeCols
        if dst.count != rows * cols { dst = [UInt8](repeating: 0, count: rows * cols) }
        let stepY = max(1, geom.height / rows), stepX = max(1, geom.activeWidth / cols)
        let bytes = ptr.assumingMemoryBound(to: UInt8.self)
        for r in 0..<rows {
            let rowBase = min(geom.height - 1, r * stepY + stepY / 2) * bytesPerRow + geom.insetX * 4
            let dstBase = r * cols
            for c in 0..<cols { dst[dstBase + c] = bytes[rowBase + min(geom.activeWidth - 1, c * stepX + stepX / 2) * 4 + 1] }
        }
    }

    private nonisolated func isProbeGridStationary(prev: [UInt8], cur: [UInt8]) -> Bool {
        let rows = Self.probeRows, cols = Self.probeCols
        guard prev.count == rows * cols, cur.count == rows * cols else { return false }
        var changedRows = 0, rowP85s = [Int](repeating: 0, count: rows)
        let p85Idx = min(cols - 1, Int(Double(cols - 1) * 0.85))
        for r in 0..<rows {
            let base = r * cols
            for c in 0..<cols { scratch.rowSamples[c] = abs(Int(prev[base + c]) - Int(cur[base + c])) }
            scratch.rowSamples[0..<cols].sort()
            let p85 = scratch.rowSamples[p85Idx]
            rowP85s[r] = p85
            if p85 > 3 { changedRows += 1 }
        }
        rowP85s.sort()
        return changedRows < 2 && rowP85s[min(rows - 1, Int(Double(rows) * 0.90))] <= 2
    }

    private nonisolated func extractFeatures(ptr: UnsafeRawPointer, bytesPerRow: Int, isBGRA: Bool, geom: FrameGeometry) {
        let cols = Self.fullResCols
        if scratch.cachedFullResWidth != geom.width || scratch.cachedFullResInsetX != geom.insetX || scratch.cachedFullResActiveW != geom.activeWidth {
            scratch.fullResXByteOffsets = [Int](repeating: 0, count: cols)
            let colBandW = Double(geom.activeWidth) / 5.0
            for col in 0..<5 {
                let bandStart = Double(geom.insetX) + Double(col) * colBandW
                for s in 0..<12 {
                    let x = min(geom.width - 1, max(0, Int(bandStart + (Double(s) + 0.5) * colBandW / 12.0)))
                    scratch.fullResXByteOffsets[col * 12 + s] = x * 4
                }
            }
            scratch.cachedFullResWidth = geom.width
            scratch.cachedFullResInsetX = geom.insetX
            scratch.cachedFullResActiveW = geom.activeWidth
        }

        if scratch.cachedDS2W != geom.ds2W || scratch.cachedDS2InsetX != geom.insetX || scratch.cachedDS2ActiveW != geom.activeWidth {
            scratch.ds2XByteOffsets0 = [Int](repeating: 0, count: geom.ds2W)
            scratch.ds2XByteOffsets1 = [Int](repeating: 0, count: geom.ds2W)
            let scaleX = Double(geom.activeWidth) / Double(geom.ds2W)
            let maxX = geom.insetX + geom.activeWidth - 1
            for dx in 0..<geom.ds2W {
                let x0 = min(maxX, geom.insetX + Int(Double(dx) * scaleX))
                let x1 = min(maxX, geom.insetX + Int((Double(dx) + 0.5) * scaleX))
                scratch.ds2XByteOffsets0[dx] = x0 * 4
                scratch.ds2XByteOffsets1[dx] = x1 * 4
            }
            scratch.cachedDS2W = geom.ds2W
            scratch.cachedDS2InsetX = geom.insetX
            scratch.cachedDS2ActiveW = geom.activeWidth
        }

        let fullCount = geom.height * cols
        let ds2Count = geom.ds2W * geom.ds2H
        let ds4Count = geom.ds4W * geom.ds4H
        if scratch.curFullResSamples.count != fullCount { scratch.curFullResSamples = [UInt8](repeating: 0, count: fullCount) }
        if scratch.curDS2Luma.count != ds2Count { scratch.curDS2Luma = [UInt8](repeating: 0, count: ds2Count) }
        if scratch.curDS4Luma.count != ds4Count { scratch.curDS4Luma = [UInt8](repeating: 0, count: ds4Count) }

        let bytes = ptr.assumingMemoryBound(to: UInt8.self)
        scratch.fullResXByteOffsets.withUnsafeBufferPointer { xOffPtr in
            scratch.curFullResSamples.withUnsafeMutableBufferPointer { dstPtr in
                guard let xOffs = xOffPtr.baseAddress, let dst = dstPtr.baseAddress else { return }
                for y in 0..<geom.height {
                    let rowBase = y * bytesPerRow, dstRow = dst.advanced(by: y * cols)
                    for i in 0..<cols { dstRow[i] = UInt8(rawLuma(bytes, offset: rowBase + xOffs[i], isBGRA: isBGRA)) }
                }
            }
        }

        // Anti-aliased 2D ds2 luma (2x2 tap average per pixel)
        scratch.ds2XByteOffsets0.withUnsafeBufferPointer { off0Ptr in
            scratch.ds2XByteOffsets1.withUnsafeBufferPointer { off1Ptr in
                scratch.curDS2Luma.withUnsafeMutableBufferPointer { ds2Ptr in
                    guard let off0 = off0Ptr.baseAddress, let off1 = off1Ptr.baseAddress, let ds2 = ds2Ptr.baseAddress else { return }
                    for dy in 0..<geom.ds2H {
                        let y0 = min(geom.height - 1, dy * geom.vScale2)
                        let y1 = min(geom.height - 1, y0 + geom.vScale2 - 1)
                        let rowBase0 = y0 * bytesPerRow, rowBase1 = y1 * bytesPerRow
                        let dstRow = ds2.advanced(by: dy * geom.ds2W)
                        for dx in 0..<geom.ds2W {
                            let l0 = rawLuma(bytes, offset: rowBase0 + off0[dx], isBGRA: isBGRA)
                            let l1 = rawLuma(bytes, offset: rowBase1 + off1[dx], isBGRA: isBGRA)
                            dstRow[dx] = UInt8((l0 + l1) >> 1)
                        }
                    }
                }
            }
        }

        // True 2x2 box-averaged ds4 luma + 5-col 1D gradient energies (no row-skipping aliasing)
        scratch.curDS2Luma.withUnsafeBufferPointer { ds2Buf in
            scratch.curDS4Luma.withUnsafeMutableBufferPointer { ds4Buf in
                guard let ds2 = ds2Buf.baseAddress, let ds4 = ds4Buf.baseAddress else { return }
                let ds2W = geom.ds2W, ds2H = geom.ds2H, ds4W = geom.ds4W, ds4H = geom.ds4H
                for y4 in 0..<ds4H {
                    let y2a = min(ds2H - 1, y4 * geom.vScale4)
                    let y2b = min(ds2H - 1, y2a + geom.vScale4 - 1)
                    let rowA = ds2.advanced(by: y2a * ds2W), rowB = ds2.advanced(by: y2b * ds2W)
                    let outRow = ds4.advanced(by: y4 * ds4W)
                    for x4 in 0..<ds4W {
                        let x2a = min(ds2W - 1, x4 * 2), x2b = min(ds2W - 1, x2a + 1)
                        outRow[x4] = UInt8((Int(rowA[x2a]) + Int(rowA[x2b]) + Int(rowB[x2a]) + Int(rowB[x2b])) >> 2)
                    }
                }

                let colW = max(3, ds4W / 5)
                for col in 0..<5 {
                    if scratch.curCol4Energies[col].count != ds4H {
                        scratch.curCol4Energies[col] = [Float](repeating: 0, count: ds4H)
                    } else {
                        scratch.curCol4Energies[col][0] = 0
                        if ds4H > 1 { scratch.curCol4Energies[col][ds4H - 1] = 0 }
                    }
                    let xBegin = max(1, col * colW)
                    let xEnd = col == 4 ? (ds4W - 1) : min(ds4W - 1, (col + 1) * colW)
                    guard xEnd > xBegin else { continue }
                    let invW = 1.0 / Float(xEnd - xBegin)
                    scratch.curCol4Energies[col].withUnsafeMutableBufferPointer { outBuf in
                        guard let out = outBuf.baseAddress else { return }
                        for y in 1..<(ds4H - 1) {
                            let row = y * ds4W, prevRow = (y - 1) * ds4W, nextRow = (y + 1) * ds4W
                            var sum = 0
                            for x in xBegin..<xEnd {
                                sum += abs(Int(ds4[row + x + 1]) - Int(ds4[row + x - 1])) + abs(Int(ds4[nextRow + x]) - Int(ds4[prevRow + x]))
                            }
                            out[y] = Float(sum) * invW
                        }
                    }
                }
            }
        }
    }

    @inline(__always)
    private nonisolated func rowP85Diff(prevSamples: [UInt8], curSamples: [UInt8], y: Int) -> Int {
        let base = y * Self.fullResCols
        var count = 0, c = 0
        while c < Self.fullResCols {
            scratch.rowSamples[count] = abs(Int(prevSamples[base + c]) - Int(curSamples[base + c]))
            count += 1
            c += 2
        }
        scratch.rowSamples[0..<count].sort()
        return scratch.rowSamples[min(count - 1, Int(Double(count - 1) * 0.85))]
    }

    private nonisolated func isSparseRowsStationary(prevSamples: [UInt8], curSamples: [UInt8], height: Int) -> Bool {
        let stepY = max(1, height / min(height, 128))
        var sampleCount = 0, changedRows = 0, y = 0
        while y < height && sampleCount < 128 {
            let p85 = rowP85Diff(prevSamples: prevSamples, curSamples: curSamples, y: y)
            scratch.sparseRowDiffs[sampleCount] = p85
            if p85 > 4 { changedRows += 1 }
            sampleCount += 1
            y += stepY
        }
        guard sampleCount > 0 else { return false }
        scratch.sparseRowDiffs[0..<sampleCount].sort()
        return changedRows < max(3, sampleCount / 35) && scratch.sparseRowDiffs[min(sampleCount - 1, Int(Double(sampleCount) * 0.90))] <= 2
    }

    @inline(__always)
    private nonisolated func rowEdgeStaticDiff(prevSamples: [UInt8], curSamples: [UInt8], y: Int) -> Int {
        let base = y * Self.fullResCols
        var count = 0, c = 0
        while c < Self.fullResCols {
            scratch.rowSamples[count] = abs(Int(prevSamples[base + c]) - Int(curSamples[base + c]))
            count += 1
            c += 2
        }
        scratch.rowSamples[0..<count].sort()
        return scratch.rowSamples[max(0, count - 2)]
    }

    private nonisolated func detectOpaqueSafeBand(prevSamples: [UInt8], curSamples: [UInt8], height: Int) -> (top: Int, bottom: Int) {
        let maxTrim = Int(Double(height) * 0.25)
        var top = 0
        while top < maxTrim, rowEdgeStaticDiff(prevSamples: prevSamples, curSamples: curSamples, y: top) <= 2 { top += 1 }
        if top < 12 || computeLumaStdDev(samples: curSamples, height: height, yStart: 0, yEnd: top) < 4.5 { top = 0 }
        var bottom = height
        while bottom > height - maxTrim, rowEdgeStaticDiff(prevSamples: prevSamples, curSamples: curSamples, y: bottom - 1) <= 2 { bottom -= 1 }
        if height - bottom < 12 || computeLumaStdDev(samples: curSamples, height: height, yStart: bottom, yEnd: height) < 4.5 { bottom = height }
        return (top, bottom)
    }

    private nonisolated func hasSufficientTexture(samples: [UInt8], height: Int, yStart: Int, yEnd: Int) -> Bool {
        if computeLumaStdDev(samples: samples, height: height, yStart: yStart, yEnd: yEnd) >= config.minTextureStdDev {
            return true
        }
        let cs = max(0, yStart), ce = min(height, yEnd)
        guard ce > cs else { return false }
        let stepY = max(1, (ce - cs) / 48), maxCount = 50 * 4
        scratch.ensureFloatCapacity(maxCount)
        let threshold = config.minTextureStdDev * 1.15
        for col in 0..<5 {
            let colOffset = col * 12
            var count = 0, y = cs
            while y < ce && count < maxCount {
                let base = y * Self.fullResCols + colOffset
                scratch.vecA[count] = Float(samples[base])
                scratch.vecA[count + 1] = Float(samples[base + 4])
                scratch.vecA[count + 2] = Float(samples[base + 8])
                count += 3
                y += stepY
            }
            guard count >= 6 else { continue }
            let n = vDSP_Length(count)
            var mean: Float = 0, sumSq: Float = 0
            vDSP_meanv(scratch.vecA, 1, &mean, n)
            var neg = -mean
            vDSP_vsadd(scratch.vecA, 1, &neg, &scratch.centeredA, 1, n)
            vDSP_svesq(scratch.centeredA, 1, &sumSq, n)
            if sqrt(Double(sumSq) / Double(count)) >= threshold { return true }
        }
        return false
    }

    private nonisolated func computeLumaStdDev(samples: [UInt8], height: Int, yStart: Int, yEnd: Int) -> Double {
        let cs = max(0, yStart), ce = min(height, yEnd)
        guard ce > cs else { return 0 }
        let stepY = max(1, (ce - cs) / 48), maxCount = 50 * 32
        scratch.ensureFloatCapacity(maxCount)
        var count = 0, y = cs
        while y < ce && count < maxCount {
            let base = y * Self.fullResCols
            var c = 0
            while c < Self.fullResCols && count < maxCount {
                scratch.vecA[count] = Float(samples[base + c])
                count += 1
                c += 2
            }
            y += stepY
        }
        guard count > 0 else { return 0 }
        let n = vDSP_Length(count)
        var mean: Float = 0, sumSq: Float = 0
        vDSP_meanv(scratch.vecA, 1, &mean, n)
        var neg = -mean
        vDSP_vsadd(scratch.vecA, 1, &neg, &scratch.centeredA, 1, n)
        vDSP_svesq(scratch.centeredA, 1, &sumSq, n)
        return sqrt(Double(sumSq) / Double(count))
    }

    // MARK: - Coarse-to-Fine Registration + Pixel Verification

    private nonisolated func registerAgainstAnchor(anchor: AnchorFrame, geom: FrameGeometry, safeTop: Int, safeBottom: Int, hintDeltaY: Int? = nil) -> RegistrationResult {
        ScrollingBaselineProbe.record(.registration, isStart: true)
        defer { ScrollingBaselineProbe.record(.registration, isStart: false) }
        let coarseStart = ContinuousClock.now
        let safeH = safeBottom - safeTop
        let safeTop4 = safeTop / geom.vScaleTotal4
        let safeBottom4 = min(geom.ds4H, (safeBottom + geom.vScaleTotal4 - 1) / geom.vScaleTotal4)
        let safeH4 = safeBottom4 - safeTop4
        guard safeH4 >= 12 else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: 0)
        }

        let maxDown4 = max(4, Int(Double(safeH4) * 0.86))
        let maxUp4 = config.allowBidirectional ? max(4, Int(Double(safeH4) * 0.86)) : max(4, Int(Double(safeH4) * 0.30))
        let minOverlap4 = max(6, safeH4 / 8)
        scratch.ensureFloatCapacity(safeH4)

        var coarseScores: [(shift4: Int, score: Double)] = []
        coarseScores.reserveCapacity(maxDown4 + maxUp4 + 1)
        var colVotes: [Double] = []
        colVotes.reserveCapacity(5)

        for shift in (-maxUp4)...maxDown4 {
            let overlapLen = safeH4 - abs(shift)
            guard overlapLen >= minOverlap4 else { continue }
            let pStart = safeTop4 + (shift >= 0 ? shift : 0)
            let cStart = safeTop4 + (shift >= 0 ? 0 : -shift)
            colVotes.removeAll(keepingCapacity: true)
            for col in 0..<5 {
                if let ncc = normalizedCorrelation1D(anchor.col4Energies[col], startA: pStart, scratch.curCol4Energies[col], startB: cStart, length: overlapLen) {
                    colVotes.append(ncc)
                }
            }
            if !colVotes.isEmpty {
                colVotes.sort(by: >)
                let keep = max(1, Int(ceil(Double(colVotes.count) * 0.6)))
                let rawScore = colVotes.prefix(keep).reduce(0, +) / Double(keep)
                let overlapWeight = 0.85 + 0.15 * min(1.0, Double(overlapLen) / Double(max(1, safeH4 / 4)))
                coarseScores.append((shift, rawScore * overlapWeight))
            }
        }

        let useV2 = FeatureFlags.shared.isEnabled(.scrollingSlabPieceTable)
        let sortedCoarse = coarseScores.sorted(by: { $0.score > $1.score })
        let bestCoarseScore = sortedCoarse.first?.score ?? 0
        var distinctPeaks4: [Int] = []
        for candidate in sortedCoarse {
            if distinctPeaks4.count >= 8 {
                guard useV2,
                      distinctPeaks4.count < 16,
                      candidate.score >= 0.80,
                      candidate.score >= bestCoarseScore - 0.12 else { break }
            }
            if !distinctPeaks4.contains(where: { abs($0 - candidate.shift4) <= 2 }) {
                distinctPeaks4.append(candidate.shift4)
                if distinctPeaks4.count == (useV2 ? 16 : 8) { break }
            }
        }
        if useV2, let hint = hintDeltaY, abs(hint) > 2 {
            let hint4 = Int((Double(hint) / Double(geom.vScaleTotal4)).rounded())
            if hint4 >= -maxUp4 && hint4 <= maxDown4 && (safeH4 - abs(hint4)) >= minOverlap4,
               !distinctPeaks4.contains(where: { abs($0 - hint4) <= 2 }) {
                distinctPeaks4.append(hint4)
            }
        }

        let safeTop2 = safeTop / geom.vScale2
        let safeBottom2 = min(geom.ds2H, (safeBottom + geom.vScale2 - 1) / geom.vScale2)
        let safeH2 = safeBottom2 - safeTop2
        let col2Width = max(4, geom.ds2W / 5)
        let minSep2 = useV2 ? max(8, 24 / geom.vScale2) : max(4, 10 / geom.vScale2)

        var ds2Candidates: [(shiftDS: Int, score: Double)] = []
        ds2Candidates.reserveCapacity(distinctPeaks4.count * 3)
        for shift4 in distinctPeaks4 {
            let center2 = shift4 * geom.vScale4
            for shift2 in (center2 - 1)...(center2 + 1) {
                guard safeH2 - abs(shift2) >= max(8, safeH2 / 8) else { continue }
                let znccScore = multiColumnZNCC2D(
                    prevDS: anchor.ds2Luma, curDS: scratch.curDS2Luma,
                    width: geom.ds2W, safeTop2: safeTop2, safeH2: safeH2,
                    shiftY: shift2, columnCount: 5, colWidth: col2Width
                )
                ds2Candidates.append((shift2, znccScore))
            }
        }

        let maxPeaks2 = useV2 ? 4 : 3
        var topPeaks2: [(shiftDS: Int, score: Double)] = []
        for cand in ds2Candidates.sorted(by: { $0.score > $1.score }) {
            if !topPeaks2.contains(where: { abs($0.shiftDS - cand.shiftDS) < minSep2 }) {
                topPeaks2.append(cand)
                if topPeaks2.count == maxPeaks2 { break }
            }
        }

        let coarseElapsed = coarseStart.duration(to: .now)
        let coarseMs = Double(coarseElapsed.components.seconds) * 1000.0 + Double(coarseElapsed.components.attoseconds) / 1e15
        guard !topPeaks2.isEmpty else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: coarseMs)
        }

        let topPeakIsExtremeJump = useV2 && abs(topPeaks2[0].shiftDS * geom.vScale2) > Int(Double(safeH) * 0.75)
        let isAmbiguousAtDS2 = topPeakIsExtremeJump || (topPeaks2.count >= 2 && (topPeaks2[0].score < 0.90 || topPeaks2[0].score - topPeaks2[1].score <= 0.08))
        var peaksToRefine = isAmbiguousAtDS2 ? Array(topPeaks2.prefix(useV2 ? 4 : 2)) : Array(topPeaks2.prefix(1))
        if useV2, let hint = hintDeltaY, abs(hint) > 2 {
            let hint2 = Int((Double(hint) / Double(geom.vScale2)).rounded())
            if (safeH2 - abs(hint2)) >= max(8, safeH2 / 8),
               !peaksToRefine.contains(where: { abs($0.shiftDS - hint2) < minSep2 }) {
                peaksToRefine.append((hint2, -1.0))
            }
        }

        struct RefinedPeak {
            let deltaY: Int
            let zncc, p25MAD, p60MAD, p85MAD: Double
            let fullColMeanMAD, inlierFraction, inlierZNCC: Double
            let inlierCount: Int
            let inlierFullColMAD: Double
            let outlierBandCount: Int
            let textInlierFraction: Double
        }
        var refinedPeaks: [RefinedPeak] = []
        refinedPeaks.reserveCapacity(peaksToRefine.count)
        var lastComputedResidualsDelta: Int?

        for peak2 in peaksToRefine {
            let centerFull = peak2.shiftDS * geom.vScale2
            var bestDelta = centerFull, bestScore = -1.0
            for delta in (centerFull - 2)...(centerFull + 2) {
                guard safeH - abs(delta) >= max(16, safeH / 8) else { continue }
                let score = multiColumnZNCCFullRes(prevSamples: anchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeHeight: safeH, deltaY: delta, activeWidth: geom.activeWidth)
                if score > bestScore {
                    bestScore = score
                    bestDelta = delta
                }
            }
            if bestScore > -0.5 {
                computeAlignedRowMADs(prevSamples: anchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeBottom: safeBottom, deltaY: bestDelta, out: &scratch.alignedResiduals)
                lastComputedResidualsDelta = bestDelta
                let (p25, p60, p85) = percentileMADs(scratch.alignedResiduals)
                let stats: (fullColMeanMAD: Double, inlierCount: Int, inlierFraction: Double, inlierZNCC: Double, inlierFullColMAD: Double, outlierBandCount: Int, textInlierFraction: Double)
                if useV2 {
                    stats = computeFullColMeanMADAndInliers(
                        prevSamples: anchor.fullResSamples,
                        curSamples: scratch.curFullResSamples,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        deltaY: bestDelta,
                        p60MAD: p60,
                        fullResZNCC: max(0, min(1, bestScore))
                    )
                } else {
                    stats = (999, 0, 0, -1, 999, 999, 0)
                }
                refinedPeaks.append(RefinedPeak(
                    deltaY: bestDelta,
                    zncc: max(0, min(1, bestScore)),
                    p25MAD: p25,
                    p60MAD: p60,
                    p85MAD: p85,
                    fullColMeanMAD: stats.fullColMeanMAD,
                    inlierFraction: stats.inlierFraction,
                    inlierZNCC: stats.inlierZNCC,
                    inlierCount: stats.inlierCount,
                    inlierFullColMAD: stats.inlierFullColMAD,
                    outlierBandCount: stats.outlierBandCount,
                    textInlierFraction: stats.textInlierFraction
                ))
            }
        }

        guard !refinedPeaks.isEmpty else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: coarseMs)
        }

        let sortedRefined: [RefinedPeak]
        if useV2 {
            let normalMaxStep = Int(Double(safeH) * 0.78)
            func peakTier(_ p: RefinedPeak) -> Int {
                let isClean = p.p60MAD <= config.maxAlignedPixelMAD || (p.zncc >= 0.97 && p.p25MAD <= 4.0)
                if isClean && ((abs(p.deltaY) <= normalMaxStep && p.fullColMeanMAD <= 0.25 && p.zncc >= 0.99) || (p.fullColMeanMAD <= 0.10 && p.zncc >= 0.995)) {
                    return 4
                }
                if p.inlierFraction >= 0.40 && p.inlierCount >= 64 && p.inlierZNCC >= 0.99 && p.inlierFullColMAD <= 0.20 && p.p25MAD <= 2.5 && p.outlierBandCount <= 2 && p.textInlierFraction >= 0.50 {
                    return 3
                }
                if isClean {
                    return 2
                }
                if p.inlierFraction >= 0.40 && p.inlierCount >= 64 && p.inlierZNCC >= 0.96 && p.inlierFullColMAD <= 1.2 && p.p25MAD <= 2.5 && p.outlierBandCount <= 2 && p.textInlierFraction >= 0.45 {
                    return 1
                }
                return 0
            }
            sortedRefined = refinedPeaks.sorted { lhs, rhs in
                let lTier = peakTier(lhs)
                let rTier = peakTier(rhs)
                if lTier != rTier { return lTier > rTier }
                if lTier == 3 || lTier == 1 {
                    if abs(lhs.inlierFullColMAD - rhs.inlierFullColMAD) > 0.15 { return lhs.inlierFullColMAD < rhs.inlierFullColMAD }
                    if abs(lhs.inlierZNCC - rhs.inlierZNCC) > 0.005 { return lhs.inlierZNCC > rhs.inlierZNCC }
                    if lhs.inlierCount != rhs.inlierCount { return lhs.inlierCount > rhs.inlierCount }
                    return lhs.zncc > rhs.zncc
                }
                if abs(lhs.zncc - rhs.zncc) > 0.015 { return lhs.zncc > rhs.zncc }
                if abs(lhs.p85MAD - rhs.p85MAD) > 1.5 { return lhs.p85MAD < rhs.p85MAD }
                if abs(lhs.fullColMeanMAD - rhs.fullColMeanMAD) > 0.35 { return lhs.fullColMeanMAD < rhs.fullColMeanMAD }
                return lhs.p60MAD < rhs.p60MAD
            }
        } else {
            sortedRefined = refinedPeaks.sorted { lhs, rhs in
                let lhsValid = lhs.p60MAD <= config.maxAlignedPixelMAD || (lhs.zncc >= 0.97 && lhs.p25MAD <= 4.0)
                let rhsValid = rhs.p60MAD <= config.maxAlignedPixelMAD || (rhs.zncc >= 0.97 && rhs.p25MAD <= 4.0)
                if lhsValid != rhsValid { return lhsValid }
                if abs(lhs.zncc - rhs.zncc) > 0.015 { return lhs.zncc > rhs.zncc }
                if abs(lhs.p85MAD - rhs.p85MAD) > 1.5 { return lhs.p85MAD < rhs.p85MAD }
                return lhs.p60MAD < rhs.p60MAD
            }
        }

        let best = sortedRefined[0]
        let second = sortedRefined.dropFirst().first

        func makeResult(_ peak: RefinedPeak, isAmbiguous: Bool = false) -> RegistrationResult {
            let alternative = peak.deltaY == best.deltaY ? second : best
            let secondZNCC = alternative?.zncc ?? -1
            let margin = alternative.map { max(0, peak.zncc - $0.zncc) } ?? 1
            return RegistrationResult(
                deltaY: peak.deltaY,
                confidence: peak.zncc,
                p25AlignedMAD: peak.p25MAD,
                p60AlignedMAD: peak.p60MAD,
                isAmbiguousPeriodic: isAmbiguous,
                residualsReadyForDeltaY: lastComputedResidualsDelta == peak.deltaY,
                coarseSearchMs: coarseMs,
                p85AlignedMAD: peak.p85MAD,
                secondPeakZNCC: secondZNCC,
                peakZNCCMargin: margin,
                fullColMeanMAD: peak.fullColMeanMAD,
                secondPeakFullColMeanMAD: alternative?.fullColMeanMAD ?? 999,
                inlierFraction: peak.inlierFraction,
                secondPeakInlierFraction: alternative?.inlierFraction ?? 0,
                inlierZNCC: peak.inlierZNCC,
                inlierCount: peak.inlierCount,
                inlierFullColMAD: peak.inlierFullColMAD,
                secondPeakInlierZNCC: alternative?.inlierZNCC ?? -1,
                secondPeakInlierFullColMAD: alternative?.inlierFullColMAD ?? 999,
                outlierBandCount: peak.outlierBandCount,
                textInlierFraction: peak.textInlierFraction,
                secondPeakTextInlierFraction: alternative?.textInlierFraction ?? 0,
                secondPeakInlierCount: alternative?.inlierCount ?? 0
            )
        }

        if let second,
           abs(best.deltaY - second.deltaY) >= 10,
           best.zncc >= 0.96, second.zncc >= 0.96, best.p85MAD <= 2.5, second.p85MAD <= 2.5,
           abs(best.zncc - second.zncc) < 0.008, abs(best.p85MAD - second.p85MAD) < 0.6,
           (!useV2 || abs(best.fullColMeanMAD - second.fullColMeanMAD) < 0.35) {
            if abs(best.deltaY) <= 2 { return makeResult(best) }
            if abs(second.deltaY) <= 2 { return makeResult(second) }
            return makeResult(best, isAmbiguous: true)
        }
        return makeResult(best)
    }

    private nonisolated func verifyZeroShiftDirect(anchor: AnchorFrame, safeTop: Int, safeBottom: Int) -> (confidence: Double, p60MAD: Double) {
        let safeH = safeBottom - safeTop
        guard safeH >= 16 else { return (0, 999) }
        let zncc = multiColumnZNCCFullRes(prevSamples: anchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeHeight: safeH, deltaY: 0, activeWidth: 400)
        computeAlignedRowMADs(prevSamples: anchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeBottom: safeBottom, deltaY: 0, out: &scratch.alignedResiduals)
        return (max(0, min(1, zncc)), percentileMADs(scratch.alignedResiduals).p60)
    }

    private nonisolated func normalizedCorrelation1D(_ a: [Float], startA: Int, _ b: [Float], startB: Int, length: Int) -> Double? {
        guard length > 4, startA + length <= a.count, startB + length <= b.count else { return nil }
        scratch.ensureFloatCapacity(length)
        return a.withUnsafeBufferPointer { ptrA in
            b.withUnsafeBufferPointer { ptrB in
                guard let baseA = ptrA.baseAddress?.advanced(by: startA), let baseB = ptrB.baseAddress?.advanced(by: startB) else { return nil }
                let len = vDSP_Length(length)
                var meanA: Float = 0, meanB: Float = 0, sqA: Float = 0, sqB: Float = 0, dot: Float = 0
                vDSP_meanv(baseA, 1, &meanA, len)
                vDSP_meanv(baseB, 1, &meanB, len)
                var negA = -meanA, negB = -meanB
                vDSP_vsadd(baseA, 1, &negA, &scratch.centeredA, 1, len)
                vDSP_vsadd(baseB, 1, &negB, &scratch.centeredB, 1, len)
                vDSP_svesq(scratch.centeredA, 1, &sqA, len)
                vDSP_svesq(scratch.centeredB, 1, &sqB, len)
                let denom = sqrt(Double(sqA) * Double(sqB))
                guard denom > 1e-3 else { return nil }
                vDSP_dotpr(scratch.centeredA, 1, scratch.centeredB, 1, &dot, len)
                return Double(dot) / denom
            }
        }
    }

    private nonisolated func multiColumnZNCC2D(
        prevDS: [UInt8], curDS: [UInt8], width: Int,
        safeTop2: Int, safeH2: Int, shiftY: Int, columnCount: Int, colWidth: Int
    ) -> Double {
        let overlapH = safeH2 - abs(shiftY)
        guard overlapH >= 8 else { return -1 }
        let pRowStart = safeTop2 + (shiftY >= 0 ? shiftY : 0)
        let cRowStart = safeTop2 + (shiftY >= 0 ? 0 : -shiftY)

        var colScores: [Double] = []
        colScores.reserveCapacity(columnCount)
        let strideX = max(2, colWidth / 10)
        let strideY = overlapH > 260 ? 2 : 1
        let sampledCols = (colWidth + strideX - 1) / strideX
        let sampledRows = (overlapH + strideY - 1) / strideY
        let n = sampledRows * sampledCols
        scratch.ensureFloatCapacity(n)

        prevDS.withUnsafeBufferPointer { prevBuf in
            curDS.withUnsafeBufferPointer { curBuf in
                guard let prevBase = prevBuf.baseAddress, let curBase = curBuf.baseAddress else { return }
                for col in 0..<columnCount {
                    let x0 = col * colWidth
                    let cw = min(colWidth, width - x0)
                    guard cw >= 2 else { continue }
                    var idx = 0
                    scratch.vecA.withUnsafeMutableBufferPointer { vecABuf in
                        scratch.vecB.withUnsafeMutableBufferPointer { vecBBuf in
                            guard let vA = vecABuf.baseAddress, let vB = vecBBuf.baseAddress else { return }
                            var y = 0
                            while y < overlapH {
                                let pBase = (pRowStart + y) * width + x0
                                let cBase = (cRowStart + y) * width + x0
                                var x = 0
                                while x < cw && idx < n {
                                    vA[idx] = Float(prevBase[pBase + x])
                                    vB[idx] = Float(curBase[cBase + x])
                                    idx += 1
                                    x += strideX
                                }
                                y += strideY
                            }
                        }
                    }
                    if idx >= 8, let zncc = vectorZNCCScratch(count: idx, minStdDev: 2.5) { colScores.append(zncc) }
                }
            }
        }
        guard !colScores.isEmpty else { return -1 }
        colScores.sort(by: >)
        let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
        return 0.85 * (colScores.prefix(keep).reduce(0, +) / Double(keep)) + 0.15 * (colScores.reduce(0, +) / Double(colScores.count))
    }

    private nonisolated func multiColumnZNCCFullRes(prevSamples: [UInt8], curSamples: [UInt8], safeTop: Int, safeHeight: Int, deltaY: Int, activeWidth: Int) -> Double {
        let overlapH = safeHeight - abs(deltaY)
        guard overlapH >= 8 else { return -1 }
        let pRowStart = safeTop + (deltaY >= 0 ? deltaY : 0)
        let cRowStart = safeTop + (deltaY >= 0 ? 0 : -deltaY)
        scratch.ensureFloatCapacity(overlapH * 6)

        var colScores: [Double] = []
        colScores.reserveCapacity(5)

        prevSamples.withUnsafeBufferPointer { prevPtr in
            curSamples.withUnsafeBufferPointer { curPtr in
                guard let prevBasePtr = prevPtr.baseAddress, let curBasePtr = curPtr.baseAddress else { return }
                for col in 0..<5 {
                    let colOffset = col * 12
                    var idx = 0
                    scratch.vecA.withUnsafeMutableBufferPointer { vABuf in
                        scratch.vecB.withUnsafeMutableBufferPointer { vBBuf in
                            guard let vA = vABuf.baseAddress, let vB = vBBuf.baseAddress else { return }
                            for y in 0..<overlapH {
                                let pRow = prevBasePtr.advanced(by: (pRowStart + y) * Self.fullResCols + colOffset)
                                let cRow = curBasePtr.advanced(by: (cRowStart + y) * Self.fullResCols + colOffset)
                                vA[idx] = Float(pRow[0])
                                vB[idx] = Float(cRow[0])
                                vA[idx + 1] = Float(pRow[2])
                                vB[idx + 1] = Float(cRow[2])
                                vA[idx + 2] = Float(pRow[4])
                                vB[idx + 2] = Float(cRow[4])
                                vA[idx + 3] = Float(pRow[6])
                                vB[idx + 3] = Float(cRow[6])
                                vA[idx + 4] = Float(pRow[8])
                                vB[idx + 4] = Float(cRow[8])
                                vA[idx + 5] = Float(pRow[10])
                                vB[idx + 5] = Float(cRow[10])
                                idx += 6
                            }
                        }
                    }
                    if idx >= 8, let zncc = vectorZNCCScratch(count: idx, minStdDev: 2.5) { colScores.append(zncc) }
                }
            }
        }
        guard !colScores.isEmpty else { return -1 }
        if colScores.count == 1 && activeWidth >= 200 {
            return colScores[0] >= 0.88 ? colScores[0] : -1
        }
        colScores.sort(by: >)
        let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
        return 0.85 * (colScores.prefix(keep).reduce(0, +) / Double(keep)) + 0.15 * (colScores.reduce(0, +) / Double(colScores.count))
    }

    private nonisolated func vectorZNCCScratch(count: Int, minStdDev: Double) -> Double? {
        let n = vDSP_Length(count)
        guard n >= 8 else { return nil }
        var meanA: Float = 0, meanB: Float = 0, sqA: Float = 0, sqB: Float = 0, dot: Float = 0
        vDSP_meanv(scratch.vecA, 1, &meanA, n)
        vDSP_meanv(scratch.vecB, 1, &meanB, n)
        var negA = -meanA, negB = -meanB
        vDSP_vsadd(scratch.vecA, 1, &negA, &scratch.centeredA, 1, n)
        vDSP_vsadd(scratch.vecB, 1, &negB, &scratch.centeredB, 1, n)
        vDSP_svesq(scratch.centeredA, 1, &sqA, n)
        vDSP_svesq(scratch.centeredB, 1, &sqB, n)
        guard sqrt(Double(sqA) / Double(count)) >= minStdDev, sqrt(Double(sqB) / Double(count)) >= minStdDev else { return nil }
        vDSP_dotpr(scratch.centeredA, 1, scratch.centeredB, 1, &dot, n)
        return Double(dot) / sqrt(Double(sqA) * Double(sqB))
    }

    // MARK: - Translucent Liquid Glass Header/Footer Gate & Pixel MAD

    private nonisolated func computeFullColMeanMADAndInliers(
        prevSamples: [UInt8],
        curSamples: [UInt8],
        safeTop: Int,
        safeBottom: Int,
        deltaY: Int,
        p60MAD: Double,
        fullResZNCC: Double
    ) -> (fullColMeanMAD: Double, inlierCount: Int, inlierFraction: Double, inlierZNCC: Double, inlierFullColMAD: Double, outlierBandCount: Int, textInlierFraction: Double) {
        let overlap = (safeBottom - safeTop) - abs(deltaY)
        guard overlap > 0, scratch.alignedResiduals.count == overlap else {
            return (999, 0, 0, -1, 999, 999, 0)
        }
        let pRowStart = safeTop + (deltaY >= 0 ? deltaY : 0)
        let cRowStart = safeTop + (deltaY >= 0 ? 0 : -deltaY)

        var totalDiff = 0
        var inlierTotalDiff = 0
        var inlierOffsets: [Int] = []
        inlierOffsets.reserveCapacity(overlap)
        var outlierBandCount = 0
        var inOutlierBand = false
        var inlierGap = 0
        var textInlierRows = 0
        var textOutlierRows = 0
        prevSamples.withUnsafeBufferPointer { prevPtr in
            curSamples.withUnsafeBufferPointer { curPtr in
                guard let pBasePtr = prevPtr.baseAddress, let cBasePtr = curPtr.baseAddress else { return }
                for rowOffset in 0..<overlap {
                    let pRow = pBasePtr.advanced(by: (pRowStart + rowOffset) * Self.fullResCols)
                    let cRow = cBasePtr.advanced(by: (cRowStart + rowOffset) * Self.fullResCols)
                    var rowDiff = 0
                    var transitions = 0
                    for c in 0..<Self.fullResCols {
                        rowDiff += abs(Int(pRow[c]) - Int(cRow[c]))
                        if c > 0 && abs(Int(pRow[c]) - Int(pRow[c - 1])) >= 25 {
                            transitions += 1
                        }
                    }
                    totalDiff += rowDiff
                    let isExactRow = Double(rowDiff) / Double(Self.fullResCols) <= 1.5
                    if isExactRow {
                        inlierOffsets.append(rowOffset)
                        inlierTotalDiff += rowDiff
                        if inOutlierBand {
                            inlierGap += 1
                            if inlierGap > 16 {
                                inOutlierBand = false
                                inlierGap = 0
                            }
                        }
                        if transitions >= 4 { textInlierRows += 1 }
                    } else {
                        if !inOutlierBand {
                            outlierBandCount += 1
                            inOutlierBand = true
                        }
                        inlierGap = 0
                        if transitions >= 4 { textOutlierRows += 1 }
                    }
                }
            }
        }
        let fullColMeanMAD = Double(totalDiff) / Double(max(1, overlap * Self.fullResCols))
        let inlierCount = inlierOffsets.count
        let inlierFraction = Double(inlierCount) / Double(max(1, overlap))
        let inlierFullColMAD = inlierCount == 0 ? 999.0 : Double(inlierTotalDiff) / Double(inlierCount * Self.fullResCols)
        let textTotal = textInlierRows + textOutlierRows
        let textInlierFraction = textTotal >= 8 ? Double(textInlierRows) / Double(textTotal) : 1.0

        var inlierZNCC = -1.0
        if p60MAD <= config.maxAlignedPixelMAD && fullColMeanMAD <= 0.25 && fullResZNCC >= 0.99 {
            inlierZNCC = fullResZNCC
        } else if inlierFraction >= 0.38 && inlierCount >= 32 {
            scratch.ensureFloatCapacity(inlierCount * 6)
            var colScores: [Double] = []
            colScores.reserveCapacity(5)
            prevSamples.withUnsafeBufferPointer { prevPtr in
                curSamples.withUnsafeBufferPointer { curPtr in
                    guard let pBasePtr = prevPtr.baseAddress, let cBasePtr = curPtr.baseAddress else { return }
                    for col in 0..<5 {
                        let colOffset = col * 12
                        var idx = 0
                        scratch.vecA.withUnsafeMutableBufferPointer { vABuf in
                            scratch.vecB.withUnsafeMutableBufferPointer { vBBuf in
                                guard let vA = vABuf.baseAddress, let vB = vBBuf.baseAddress else { return }
                                for rowOffset in inlierOffsets {
                                    let pRow = pBasePtr.advanced(by: (pRowStart + rowOffset) * Self.fullResCols + colOffset)
                                    let cRow = cBasePtr.advanced(by: (cRowStart + rowOffset) * Self.fullResCols + colOffset)
                                    vA[idx] = Float(pRow[0]); vB[idx] = Float(cRow[0])
                                    vA[idx + 1] = Float(pRow[2]); vB[idx + 1] = Float(cRow[2])
                                    vA[idx + 2] = Float(pRow[4]); vB[idx + 2] = Float(cRow[4])
                                    vA[idx + 3] = Float(pRow[6]); vB[idx + 3] = Float(cRow[6])
                                    vA[idx + 4] = Float(pRow[8]); vB[idx + 4] = Float(cRow[8])
                                    vA[idx + 5] = Float(pRow[10]); vB[idx + 5] = Float(cRow[10])
                                    idx += 6
                                }
                            }
                        }
                        if idx >= 8, let zncc = vectorZNCCScratch(count: idx, minStdDev: 5.0) {
                            colScores.append(zncc)
                        }
                    }
                }
            }
            if colScores.count >= 2 {
                colScores.sort(by: >)
                let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
                inlierZNCC = 0.85 * (colScores.prefix(keep).reduce(0, +) / Double(keep))
                    + 0.15 * (colScores.reduce(0, +) / Double(colScores.count))
            }
        }
        return (fullColMeanMAD, inlierCount, inlierFraction, inlierZNCC, inlierFullColMAD, outlierBandCount, textInlierFraction)
    }

    private nonisolated func computeAlignedRowMADs(prevSamples: [UInt8], curSamples: [UInt8], safeTop: Int, safeBottom: Int, deltaY: Int, out: inout [(curRow: Int, mad: Double)]) {
        out.removeAll(keepingCapacity: true)
        let overlap = (safeBottom - safeTop) - abs(deltaY)
        guard overlap > 0 else { return }
        let pRowStart = safeTop + (deltaY >= 0 ? deltaY : 0), cRowStart = safeTop + (deltaY >= 0 ? 0 : -deltaY)

        prevSamples.withUnsafeBufferPointer { prevPtr in
            curSamples.withUnsafeBufferPointer { curPtr in
                guard let pBasePtr = prevPtr.baseAddress, let cBasePtr = curPtr.baseAddress else { return }
                for rowOffset in 0..<overlap {
                    let pRow = pBasePtr.advanced(by: (pRowStart + rowOffset) * Self.fullResCols)
                    let cRow = cBasePtr.advanced(by: (cRowStart + rowOffset) * Self.fullResCols)
                    var count = 0, c = 0
                    while c < Self.fullResCols {
                        scratch.rowSamples[count] = abs(Int(pRow[c]) - Int(cRow[c]))
                        count += 1
                        c += 2
                    }
                    scratch.rowSamples[0..<count].sort()
                    out.append((cRowStart + rowOffset, Double(scratch.rowSamples[count / 2])))
                }
            }
        }
    }

    private nonisolated func percentileMADs(_ residuals: [(curRow: Int, mad: Double)]) -> (p25: Double, p60: Double, p85: Double) {
        guard !residuals.isEmpty else { return (999, 999, 999) }
        let sorted = residuals.map(\.mad).sorted()
        return (sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.25))],
                sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.60))],
                sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.85))])
    }

    private nonisolated func updateTranslucentPersistenceGate(
        alignedResiduals: [(curRow: Int, mad: Double)], safeTop: Int, safeBottom: Int, height: Int,
        prevPersistentTop: Int, prevPersistentBottom: Int, topStreak: Int, bottomStreak: Int
    ) -> (top: Int, bottom: Int, nextTopStreak: Int, nextBottomStreak: Int) {
        guard !alignedResiduals.isEmpty else { return (max(safeTop, prevPersistentTop), min(safeBottom, prevPersistentBottom), 0, 0) }
        let maxGlassMargin = Int(Double(height) * 0.25)
        var topElevated = 0, topGap = 0
        for (idx, entry) in alignedResiduals.prefix(maxGlassMargin).enumerated() {
            if entry.mad > 3.0 {
                topElevated = idx + 1
                topGap = 0
            }
            else {
                topGap += 1
                if topElevated == 0 && topGap >= 20 { break }
                if topElevated > 0 && topGap > 24 { break }
            }
        }
        var bottomElevated = 0, bottomGap = 0
        for (idx, entry) in alignedResiduals.suffix(maxGlassMargin).reversed().enumerated() {
            if entry.mad > 3.0 {
                bottomElevated = idx + 1
                bottomGap = 0
            }
            else {
                bottomGap += 1
                if bottomElevated == 0 && bottomGap >= 20 { break }
                if bottomElevated > 0 && bottomGap > 24 { break }
            }
        }
        let nextTopStreak = topElevated >= 12 ? topStreak + 1 : 0
        let nextBottomStreak = bottomElevated >= 12 ? bottomStreak + 1 : 0
        var outTop = max(safeTop, prevPersistentTop), outBottom = min(safeBottom, prevPersistentBottom)
        if nextTopStreak >= 2 { outTop = min(maxGlassMargin, max(outTop, safeTop + topElevated)) }
        if nextBottomStreak >= 2 { outBottom = max(height - maxGlassMargin, min(outBottom, safeBottom - bottomElevated)) }
        let minSafeH = max(48, Int(Double(height) * 0.50))
        if outBottom - outTop < minSafeH {
            outTop = max(safeTop, prevPersistentTop)
            outBottom = min(safeBottom, prevPersistentBottom)
        }
        return (outTop, outBottom, nextTopStreak, nextBottomStreak)
    }
}
