import Accelerate
import CoreFoundationKit
import CoreGraphics
import Foundation
import os

public final class ScrollingStitcher: @unchecked Sendable {
    struct UncheckedRawPtr: @unchecked Sendable { let raw: UnsafeRawPointer }

    struct AnchorFrame {
        let originY: Int
        let fullResSamples: [UInt8]
        let ds2Luma: [UInt8]
        let probeGrid: [UInt8]
        let col4Energies: [[Float]]
    }

    struct ProvisionalRollbackSnapshot {
        let viewportY, capturedMinY, capturedMaxY: Int
        let currentAnchor: AnchorFrame
        let recentAnchors: [AnchorFrame]
        let safeTop, safeBottom, persistentSafeTop, persistentSafeBottom: Int
        let pendingHeaderRGBA: Data?
        let pendingHeaderHeight: Int
        let pendingFooterRGBA: Data?
        let pendingFooterHeight: Int
    }

    struct UndoCheckpoint {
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

    struct SessionState {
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

    final class ScratchBuffers: @unchecked Sendable {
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
        var alignedResiduals: [(curRow: Int, mad: Double, p75: Double)] = []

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

    struct FrameGeometry {
        let width, height, insetX, activeWidth: Int
        let vScale2, vScale4, vScaleTotal4, ds2W, ds2H, ds4W, ds4H: Int
    }

    public static let legacyMaxOutputHeightPixels = 32_768
    public static let streamingMaxOutputHeightPixels = 262_144

    static let maxRecentAnchors = 6
    static let maxUndoCheckpoints = 4
    static let probeCols = 24
    static let probeRows = 48
    static let fullResCols = 60

    public let config: ScrollingStitchConfig
    let stateLock = OSAllocatedUnfairLock(initialState: SessionState())
    let processLock = OSAllocatedUnfairLock(initialState: ())
    let errorHandlerLock = OSAllocatedUnfairLock<(@Sendable (Error) -> Void)?>(initialState: nil)
    let scratch = ScratchBuffers()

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
    public nonisolated var currentStripCount: Int {
        stateLock.withLock { $0.staging?.stripCount ?? 0 }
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

    nonisolated func reportError(_ error: Error) {
        let handler = errorHandlerLock.withLock { $0 }
        handler?(error)
    }

    nonisolated func makeGeometry(width: Int, height: Int) -> FrameGeometry {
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

    nonisolated func makeProgress(state: SessionState, status: ScrollingStitchStatus, confidence: Double) -> ScrollingStitchProgress {
        let total = state.pendingHeaderHeight + (state.staging?.totalHeight ?? 0) + state.pendingFooterHeight
        return ScrollingStitchProgress(
            status: status, totalHeight: total, width: state.width, confidence: confidence,
            stripCount: state.staging?.stripCount ?? 0, safeBand: state.safeTop...max(state.safeTop, state.safeBottom - 1),
            spilledToDisk: state.staging?.hasSpilledToDisk ?? false, isPaused: state.isPaused,
            isProvisional: state.isProvisional, viewportY: state.viewportY
        )
    }
}
