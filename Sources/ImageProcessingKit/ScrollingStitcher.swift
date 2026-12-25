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

    // MARK: - Core Frame Processing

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

    nonisolated func processRawFrame(_ ptr: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int, isBGRA: Bool, hadBackpressureDrop: Bool) throws -> ScrollingStitchProgress {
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

            let standardPassedPixelGate = (primaryRes.p60AlignedMAD <= config.maxAlignedPixelMAD && (primaryRes.confidence >= 0.76 || primaryRes.p60AlignedMAD <= 4.0))
                || (primaryRes.confidence >= 0.97 && primaryRes.p25AlignedMAD <= 4.0)
            let passedLazySwapGate = !hadBackpressureDrop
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
            let passedPixelGate = standardPassedPixelGate || passedLazySwapGate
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

                if snapshot.staging.stripCount == 1, !snapshot.isProv {
                    if !primaryRes.residualsReadyForDeltaY {
                        computeAlignedRowMADs(
                            prevSamples: activeAnchor.fullResSamples,
                            curSamples: scratch.curFullResSamples,
                            safeTop: candidateTop,
                            safeBottom: candidateBottom,
                            deltaY: primaryRes.deltaY,
                            out: &scratch.alignedResiduals
                        )
                    }
                    let (candTop, candBot) = detectCandidateTranslucentEdgeBands(
                        alignedResiduals: scratch.alignedResiduals,
                        safeTop: candidateTop,
                        safeBottom: candidateBottom,
                        height: height
                    )
                    if candTop > candidateTop || candBot < candidateBottom {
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
                            $0.provisionalSafeTop = candTop
                            $0.provisionalSafeBottom = candBot
                        }
                        return try applyMatchedDisplacement(
                            deltaY: primaryRes.deltaY, confidence: effectiveConfidence, reuseAlignedResiduals: false,
                            activeAnchor: activeAnchor, recentAnchors: snapshot.recent, capturedMinY: activeMinY, capturedMaxY: activeMaxY,
                            curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA, geom: geom,
                            candidateTop: candTop, candidateBottom: candBot, opaqueTop: candTop, opaqueBottom: candBot,
                            snapshot: (candTop, candBot, 0, 0, 0, 0), staging: snapshot.staging, provisionalMode: true, hadBackpressureDrop: hadBackpressureDrop
                        )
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

    nonisolated func applyMatchedDisplacement(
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
        let plannedFooterTrim = (newFooterHeight > prevFooterH && (newFooterHeight - prevFooterH) < (staging.lastStripHeight ?? 0)) ? (newFooterHeight - prevFooterH) : 0
        let plannedHeaderTrim = (newHeaderHeight > prevHeaderH && (newHeaderHeight - prevHeaderH) < (staging.firstStripHeight ?? 0)) ? (newHeaderHeight - prevHeaderH) : 0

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
                try staging.stageProvisionalStrip(
                    isHead: isHead,
                    rgbaPixels: finalStripData,
                    height: clampedRows,
                    overlapRows: overlapSlice,
                    featherRows: featherRows,
                    pendingTrimCount: plannedTrim
                )
                return stateLock.withLock { state in
                    if isHead {
                        state.capturedMinY += plannedTrim - clampedRows
                        if edgeBandH > 0 {
                            state.pendingHeaderRGBA = edgeBandData
                            state.pendingHeaderHeight = edgeBandH
                        }
                    } else {
                        state.capturedMaxY += clampedRows - plannedTrim
                        if edgeBandH > 0 {
                            state.pendingFooterRGBA = edgeBandData
                            state.pendingFooterHeight = edgeBandH
                        }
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
                    let origCapturedMaxY = state.capturedMaxY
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
                        prevAnchor: activeAnchor, prevViewportY: state.viewportY, prevCapturedMinY: state.capturedMinY, prevCapturedMaxY: origCapturedMaxY,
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

    nonisolated func finalizeStateUpdate(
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

    nonisolated func appendRecentAnchor(_ list: inout [AnchorFrame], anchor: AnchorFrame) {
        if let idx = list.firstIndex(where: { abs($0.originY - anchor.originY) < 40 }) { list[idx] = anchor }
        else { list.append(anchor) }
        if list.count > Self.maxRecentAnchors {
            let minIdx = list.enumerated().min(by: { $0.element.originY < $1.element.originY })?.offset ?? 0
            let maxIdx = list.enumerated().max(by: { $0.element.originY < $1.element.originY })?.offset ?? 0
            let removeIdx = (0..<list.count).first { $0 != minIdx && $0 != maxIdx } ?? 0
            list.remove(at: removeIdx)
        }
    }

    nonisolated func inferProvisionalSafeBand(alignedResiduals: [(curRow: Int, mad: Double, p75: Double)], height: Int, fallbackTop: Int, fallbackBottom: Int) -> (top: Int, bottom: Int) {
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

    nonisolated func handleRegistrationMiss(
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
