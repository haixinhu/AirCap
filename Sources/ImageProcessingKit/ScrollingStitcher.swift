import Accelerate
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

    public init(
        scale: Double = 2.0,
        horizontalInsetPoints: Double = 14.0,
        minConfidence: Double = 0.72,
        minTextureStdDev: Double = 4.5,
        seamFeatherRows: Int = 3,
        spillThresholdPixels: Int = 8192,
        maxOutputHeightPixels: Int = 32768,
        recoveryGraceFrames: Int = 2,
        maxAlignedPixelMAD: Double = 12.0,
        allowBidirectional: Bool = true
    ) {
        self.scale = max(1.0, scale)
        self.horizontalInsetPoints = max(0.0, horizontalInsetPoints)
        self.minConfidence = min(0.99, max(0.3, minConfidence))
        self.minTextureStdDev = max(0.5, minTextureStdDev)
        self.seamFeatherRows = max(0, min(8, seamFeatherRows))
        self.spillThresholdPixels = max(512, spillThresholdPixels)
        self.maxOutputHeightPixels = max(2048, maxOutputHeightPixels)
        self.recoveryGraceFrames = max(0, min(6, recoveryGraceFrames))
        self.maxAlignedPixelMAD = max(4.0, min(30.0, maxAlignedPixelMAD))
        self.allowBidirectional = allowBidirectional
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

    public var hitRate: Double {
        predictionAttempts > 0 ? Double(predictionHits) / Double(predictionAttempts) : 0
    }

    public var fallbackRate: Double {
        predictionAttempts > 0 ? Double(predictionFallbacks) / Double(predictionAttempts) : 0
    }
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
    case emptySession
    case dimensionMismatch
    case invalidImage
    case assemblyFailed

    public var errorDescription: String? {
        switch self {
        case .emptySession: "尚未采集到任何长截图帧"
        case .dimensionMismatch: "帧尺寸与当前会话不一致"
        case .invalidImage: "无法读取有效图像像素"
        case .assemblyFailed: "长截图合成失败"
        }
    }
}

public final class ScrollingStitcher: @unchecked Sendable {
    private struct UncheckedRawPtr: @unchecked Sendable {
        let raw: UnsafeRawPointer
    }

    private struct AnchorFrame {
        let originY: Int
        let fullResSamples: [UInt8]
        let ds2Luma: [UInt8]
        let ds4Luma: [UInt8]
        let probeGrid: [UInt8]
        let col4Energies: [[Float]]
    }

    private struct ProvisionalRollbackSnapshot {
        let viewportY: Int
        let capturedMinY: Int
        let capturedMaxY: Int
        let currentAnchor: AnchorFrame
        let recentAnchors: [AnchorFrame]
        let safeTop: Int
        let safeBottom: Int
        let persistentSafeTop: Int
        let persistentSafeBottom: Int
        let pendingHeaderRGBA: Data?
        let pendingHeaderHeight: Int
        let pendingFooterRGBA: Data?
        let pendingFooterHeight: Int
    }

    private struct UndoCheckpoint {
        let prevAnchor: AnchorFrame
        let prevViewportY: Int
        let prevCapturedMinY: Int
        let prevCapturedMaxY: Int
        let prevSafeTop: Int
        let prevSafeBottom: Int
        let prevPersistentTop: Int
        let prevPersistentBottom: Int
        let prevTopStreak: Int
        let prevBottomStreak: Int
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
        var width: Int = 0
        var height: Int = 0
        var staging: StripDiskStagingBuffer?
        var viewportY: Int = 0
        var capturedMinY: Int = 0
        var capturedMaxY: Int = 0
        var currentAnchor: AnchorFrame?
        var recentAnchors: [AnchorFrame] = []
        var safeTop: Int = 0
        var safeBottom: Int = 0
        var persistentSafeTop: Int = 0
        var persistentSafeBottom: Int = 0
        var topResidualStreak: Int = 0
        var bottomResidualStreak: Int = 0
        var pendingHeaderRGBA: Data?
        var pendingHeaderHeight: Int = 0
        var pendingFooterRGBA: Data?
        var pendingFooterHeight: Int = 0
        var isProvisional: Bool = false
        var provisionalSafeTop: Int = 0
        var provisionalSafeBottom: Int = 0
        var provisionalSnapshot: ProvisionalRollbackSnapshot?
        var prevDeltaY1: Int?
        var prevDeltaY2: Int?
        var telemetry = ScrollingMotionTelemetry()
        var undoStack: [UndoCheckpoint] = []
        var lastConfidence: Double = 1.0
        var isPaused: Bool = false
        var consecutiveMissCount: Int = 0
        var rollbackStreak: Int = 0
    }

    private final class ScratchBuffers: @unchecked Sendable {
        var curFullResSamples: [UInt8] = []
        var fullResXByteOffsets: [Int] = []
        var cachedFullResWidth: Int = 0
        var cachedFullResInsetX: Int = -1
        var cachedFullResActiveW: Int = 0

        var ds2XByteOffsets0: [Int] = []
        var ds2XByteOffsets1: [Int] = []
        var cachedDS2W: Int = 0
        var cachedDS2InsetX: Int = -1
        var cachedDS2ActiveW: Int = 0

        var curDS2Luma: [UInt8] = []
        var curDS4Luma: [UInt8] = []
        var curProbeGrid: [UInt8] = [UInt8](repeating: 0, count: 48 * 24)
        var curCol4Energies: [[Float]] = Array(repeating: [], count: 5)
        var rowSamples: [Int] = [Int](repeating: 0, count: 64)
        var sparseRowDiffs: [Int] = [Int](repeating: 0, count: 128)
        var vecA: [Float] = []
        var vecB: [Float] = []
        var centeredA: [Float] = []
        var centeredB: [Float] = []
        var alignedResiduals: [(curRow: Int, mad: Double)] = []

        func ensureFloatCapacity(_ count: Int) {
            if vecA.count < count { vecA = [Float](repeating: 0, count: count) }
            if vecB.count < count { vecB = [Float](repeating: 0, count: count) }
            if centeredA.count < count { centeredA = [Float](repeating: 0, count: count) }
            if centeredB.count < count { centeredB = [Float](repeating: 0, count: count) }
        }
    }

    private struct RegistrationResult {
        let deltaY: Int
        let confidence: Double
        let p25AlignedMAD: Double
        let p60AlignedMAD: Double
        let isAmbiguousPeriodic: Bool
        let residualsReadyForDeltaY: Bool
        let coarseSearchMs: Double
    }

    private struct FrameGeometry {
        let width: Int
        let height: Int
        let insetX: Int
        let activeWidth: Int
        let vScale2: Int
        let vScale4: Int
        let vScaleTotal4: Int
        let ds2W: Int
        let ds2H: Int
        let ds4W: Int
        let ds4H: Int
    }

    private static let maxRecentAnchors = 6
    private static let maxUndoCheckpoints = 4
    private static let probeCols = 24
    private static let probeRows = 48
    private static let fullResCols = 60 // 5 columns * 12 samples/col

    public let config: ScrollingStitchConfig
    private let stateLock = OSAllocatedUnfairLock(initialState: SessionState())
    private let processLock = OSAllocatedUnfairLock(initialState: ())
    private let scratch = ScratchBuffers()

    public init(config: ScrollingStitchConfig = ScrollingStitchConfig()) {
        self.config = config
    }

    deinit {
        cancel()
    }

    public nonisolated var stagingDirectoryURL: URL? {
        stateLock.withLock { $0.staging?.stagingDirectoryURL }
    }

    public nonisolated var hasSpilledToDisk: Bool {
        stateLock.withLock { $0.staging?.hasSpilledToDisk ?? false }
    }

    public nonisolated var telemetry: ScrollingMotionTelemetry {
        stateLock.withLock { $0.telemetry }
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
    public nonisolated func appendBGRA(
        _ bgraPointer: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        hadBackpressureDrop: Bool = false
    ) throws -> ScrollingStitchProgress {
        guard width >= 16, height >= 16, bytesPerRow >= width * 4 else {
            throw ScrollingStitchError.invalidImage
        }
        return try processRawFrame(
            bgraPointer,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            isBGRA: true,
            hadBackpressureDrop: hadBackpressureDrop
        )
    }

    public nonisolated func undoLastSegment() -> ScrollingStitchProgress? {
        processLock.withLock {
            stateLock.withLock { state in
                guard let staging = state.staging,
                      let checkpoint = state.undoStack.popLast(),
                      staging.undoLastStrip() else {
                    return nil
                }
                if checkpoint.blendedTailCount > 0, let originalTail = checkpoint.originalTailRows {
                    try? staging.restoreTailRows(originalTail, rowCount: checkpoint.blendedTailCount)
                }
                if checkpoint.trimmedFooterCount > 0, let restoredFooter = checkpoint.trimmedFooterRows {
                    try? staging.appendTailRows(restoredFooter, rowCount: checkpoint.trimmedFooterCount)
                }
                state.currentAnchor = checkpoint.prevAnchor
                if state.recentAnchors.isEmpty {
                    state.recentAnchors.append(checkpoint.prevAnchor)
                } else {
                    state.recentAnchors[state.recentAnchors.count - 1] = checkpoint.prevAnchor
                }
                state.viewportY = checkpoint.prevViewportY
                state.capturedMinY = checkpoint.prevCapturedMinY
                state.capturedMaxY = checkpoint.prevCapturedMaxY
                state.safeTop = checkpoint.prevSafeTop
                state.safeBottom = checkpoint.prevSafeBottom
                state.persistentSafeTop = checkpoint.prevPersistentTop
                state.persistentSafeBottom = checkpoint.prevPersistentBottom
                state.topResidualStreak = checkpoint.prevTopStreak
                state.bottomResidualStreak = checkpoint.prevBottomStreak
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
        let staging = stateLock.withLock { $0.staging }
        return staging?.makeThumbnailImage()
    }

    public nonisolated func finalize() throws -> CGImage {
        let (staging, headerRGBA, headerH, footerRGBA, footerH) = stateLock.withLock { state in
            (state.staging, state.pendingHeaderRGBA, state.pendingHeaderHeight, state.pendingFooterRGBA, state.pendingFooterHeight)
        }
        guard let staging else { throw ScrollingStitchError.emptySession }
        defer { cancel() }
        return try staging.assembleImage(
            prependingHeader: headerRGBA,
            headerHeight: headerH,
            appendingFooter: footerRGBA,
            footerHeight: footerH
        )
    }

    public nonisolated func finalizeTiles(tileHeight: Int = 4096) throws -> [CGImage] {
        let (staging, headerRGBA, headerH, footerRGBA, footerH) = stateLock.withLock { state in
            (state.staging, state.pendingHeaderRGBA, state.pendingHeaderHeight, state.pendingFooterRGBA, state.pendingFooterHeight)
        }
        guard let staging else { throw ScrollingStitchError.emptySession }
        defer { cancel() }
        return try staging.assembleTiles(
            tileHeight: tileHeight,
            prependingHeader: headerRGBA,
            headerHeight: headerH,
            appendingFooter: footerRGBA,
            footerHeight: footerH
        )
    }

    public nonisolated func cancel() {
        let staging: StripDiskStagingBuffer? = stateLock.withLock { state in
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
            return s
        }
        staging?.purge()
    }

    // MARK: - Core Frame Processing

    private nonisolated func makeGeometry(width: Int, height: Int) -> FrameGeometry {
        let insetX = min(Int((config.horizontalInsetPoints * config.scale).rounded()), width / 10)
        let activeWidth = max(8, width - insetX * 2)
        let vScale2 = height >= 400 ? 2 : 1
        let ds2W = min(320, min(activeWidth, max(64, activeWidth / 2)))
        let ds2H = max(32, height / vScale2)
        let vScale4 = ds2H >= 160 ? 2 : 1
        let ds4W = max(16, ds2W / 2)
        let ds4H = max(16, ds2H / vScale4)
        return FrameGeometry(
            width: width,
            height: height,
            insetX: insetX,
            activeWidth: activeWidth,
            vScale2: vScale2,
            vScale4: vScale4,
            vScaleTotal4: vScale2 * vScale4,
            ds2W: ds2W,
            ds2H: ds2H,
            ds4W: ds4W,
            ds4H: ds4H
        )
    }

    private nonisolated func processRawFrame(
        _ ptr: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        isBGRA: Bool,
        hadBackpressureDrop: Bool
    ) throws -> ScrollingStitchProgress {
        let ptrBox = UncheckedRawPtr(raw: ptr)
        return try processLock.withLock {
            let ptr = ptrBox.raw
            let geom = makeGeometry(width: width, height: height)

            let snapshot: (
                isFirst: Bool,
                currentAnchor: AnchorFrame?,
                recentAnchors: [AnchorFrame],
                viewportY: Int,
                capturedMinY: Int,
                capturedMaxY: Int,
                persistentTop: Int,
                persistentBottom: Int,
                topStreak: Int,
                bottomStreak: Int,
                isProvisional: Bool,
                provisionalSafeTop: Int,
                provisionalSafeBottom: Int,
                staging: StripDiskStagingBuffer?,
                pendingHeaderHeight: Int,
                pendingFooterHeight: Int,
                prevDeltaY1: Int?,
                prevDeltaY2: Int?
            ) = try stateLock.withLock { state in
                let ptr = ptrBox.raw
                if state.staging == nil {
                    let initialRGBA = try extractRGBASlice(from: ptr, isBGRA: isBGRA, width: width, startRow: 0, rowCount: height, bytesPerRow: bytesPerRow)
                    let buf = StripDiskStagingBuffer(
                        width: width,
                        spillThresholdPixels: config.spillThresholdPixels
                    )
                    try buf.appendStrip(rgbaPixels: initialRGBA, height: height)

                    fillProbeGrid(ptr: ptr, bytesPerRow: bytesPerRow, geom: geom, dst: &scratch.curProbeGrid)
                    extractFullResSamples(ptr: ptr, bytesPerRow: bytesPerRow, isBGRA: isBGRA, geom: geom)
                    try buildLumaPyramid(ptr: ptr, bytesPerRow: bytesPerRow, isBGRA: isBGRA, geom: geom)
                    computeAllColumn4Energies(geom: geom)

                    let firstAnchor = AnchorFrame(
                        originY: 0,
                        fullResSamples: scratch.curFullResSamples,
                        ds2Luma: scratch.curDS2Luma,
                        ds4Luma: scratch.curDS4Luma,
                        probeGrid: scratch.curProbeGrid,
                        col4Energies: scratch.curCol4Energies
                    )
                    state.width = width
                    state.height = height
                    state.staging = buf
                    state.viewportY = 0
                    state.capturedMinY = 0
                    state.capturedMaxY = height
                    state.currentAnchor = firstAnchor
                    state.recentAnchors = [firstAnchor]
                    state.safeTop = 0
                    state.safeBottom = height
                    state.persistentSafeTop = 0
                    state.persistentSafeBottom = height
                    state.lastConfidence = 1.0
                    state.isPaused = false
                    state.consecutiveMissCount = 0
                    state.rollbackStreak = 0
                    return (true, firstAnchor, [firstAnchor], 0, 0, height, 0, height, 0, 0, false, 0, height, buf, 0, 0, nil, nil)
                }

                guard state.width == width, state.height == height, let curAnchor = state.currentAnchor else {
                    throw ScrollingStitchError.dimensionMismatch
                }
                return (
                    false,
                    curAnchor,
                    state.recentAnchors,
                    state.viewportY,
                    state.capturedMinY,
                    state.capturedMaxY,
                    state.persistentSafeTop,
                    state.persistentSafeBottom,
                    state.topResidualStreak,
                    state.bottomResidualStreak,
                    state.isProvisional,
                    state.provisionalSafeTop,
                    state.provisionalSafeBottom,
                    state.staging,
                    state.pendingHeaderHeight,
                    state.pendingFooterHeight,
                    state.prevDeltaY1,
                    state.prevDeltaY2
                )
            }

            if snapshot.isFirst {
                return stateLock.withLock { makeProgress(state: $0, status: .initialized, confidence: 1.0) }
            }

            guard let currentAnchor = snapshot.currentAnchor, let staging = snapshot.staging else {
                throw ScrollingStitchError.emptySession
            }

            let totalWithPending = snapshot.pendingHeaderHeight + staging.totalHeight + snapshot.pendingFooterHeight
            if totalWithPending >= config.maxOutputHeightPixels {
                return stateLock.withLock {
                    makeProgress(state: $0, status: .heightLimitReached(totalHeight: totalWithPending), confidence: $0.lastConfidence)
                }
            }

            // 1. Sub-millisecond stationary probe on 48x24 green-channel grid
            fillProbeGrid(ptr: ptr, bytesPerRow: bytesPerRow, geom: geom, dst: &scratch.curProbeGrid)
            if isProbeGridStationary(prev: currentAnchor.probeGrid, cur: scratch.curProbeGrid) {
                return stateLock.withLock {
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
                }
            }

            // 2. Extract compact 1:1 60-col luma strip + direct 2-tap ds2/ds4 pyramid + 5-col 1D gradients
            extractFullResSamples(ptr: ptr, bytesPerRow: bytesPerRow, isBGRA: isBGRA, geom: geom)
            try buildLumaPyramid(ptr: ptr, bytesPerRow: bytesPerRow, isBGRA: isBGRA, geom: geom)
            computeAllColumn4Energies(geom: geom)

            // 3. Sparse 128-row motion confirmation
            if isSparseRowsStationary(prevSamples: currentAnchor.fullResSamples, curSamples: scratch.curFullResSamples, height: height) {
                return stateLock.withLock {
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
                }
            }

            // 4. If currently in provisional state, validate provisional safe band first
            var effectivePersistentTop = snapshot.persistentTop
            var effectivePersistentBottom = snapshot.persistentBottom
            var activeAnchor = currentAnchor
            var activeCapturedMinY = snapshot.capturedMinY
            var activeCapturedMaxY = snapshot.capturedMaxY

            if snapshot.isProvisional {
                let provRes = registerAgainstAnchor(
                    anchor: currentAnchor,
                    geom: geom,
                    safeTop: snapshot.provisionalSafeTop,
                    safeBottom: snapshot.provisionalSafeBottom
                )
                let provValid = !provRes.isAmbiguousPeriodic
                    && provRes.confidence >= 0.84
                    && (provRes.p60AlignedMAD <= 6.0 || (provRes.confidence >= 0.97 && provRes.p25AlignedMAD <= 4.0))
                if provValid {
                    // Promote provisional safe band & flush RAM delayed-commit queue to staging
                    try staging.commitProvisionalQueue()
                    effectivePersistentTop = snapshot.provisionalSafeTop
                    effectivePersistentBottom = snapshot.provisionalSafeBottom
                    let promotedTop = effectivePersistentTop
                    let promotedBottom = effectivePersistentBottom
                    stateLock.withLock { state in
                        state.persistentSafeTop = promotedTop
                        state.persistentSafeBottom = promotedBottom
                        state.safeTop = promotedTop
                        state.safeBottom = promotedBottom
                        state.isProvisional = false
                        state.provisionalSnapshot = nil
                        state.telemetry.provisionalPromotions += 1
                    }
                } else {
                    // Discard provisional RAM queue and restore pre-provisional map cleanly
                    staging.discardProvisionalQueue()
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
                        activeCapturedMinY = stateLock.withLock { $0.capturedMinY }
                        activeCapturedMaxY = stateLock.withLock { $0.capturedMaxY }
                        effectivePersistentTop = stateLock.withLock { $0.persistentSafeTop }
                        effectivePersistentBottom = stateLock.withLock { $0.persistentSafeBottom }
                    }
                }
            }

            let (opaqueTop, opaqueBottom) = detectOpaqueSafeBand(
                prevSamples: activeAnchor.fullResSamples,
                curSamples: scratch.curFullResSamples,
                height: height
            )
            let candidateTop = max(effectivePersistentTop, opaqueTop)
            let candidateBottom = min(effectivePersistentBottom, opaqueBottom)
            let safeHeight = candidateBottom - candidateTop
            guard safeHeight >= 32 else {
                return try handleRegistrationMiss(
                    primaryRes: RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: 0),
                    activeAnchor: activeAnchor,
                    recentAnchors: snapshot.recentAnchors,
                    curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA,
                    geom: geom,
                    safeTop: effectivePersistentTop,
                    safeBottom: effectivePersistentBottom,
                    staging: staging,
                    hadBackpressureDrop: hadBackpressureDrop
                )
            }

            // 5. Low-texture energy gate
            let safeStdDev = computeLumaStdDev(samples: scratch.curFullResSamples, height: height, yStart: candidateTop, yEnd: candidateBottom)
            if safeStdDev < config.minTextureStdDev {
                return stateLock.withLock {
                    makeProgress(state: $0, status: .lowTexture, confidence: $0.lastConfidence)
                }
            }

            // 6. Shadow Mode 2nd-order velocity prediction (telemetry only, non-blocking)
            let maxAllowedStep = Int(Double(safeHeight) * 0.78)
            var predictedDeltaY: Int?
            if let d1 = snapshot.prevDeltaY1, let d2 = snapshot.prevDeltaY2 {
                let rawPred = d1 + (d1 - d2) / 2
                predictedDeltaY = max(-maxAllowedStep, min(maxAllowedStep, rawPred))
            }

            // 7. Coarse-to-fine multi-column registration + 1:1 pixel verification against currentAnchor
            let primaryRes = registerAgainstAnchor(
                anchor: activeAnchor,
                geom: geom,
                safeTop: candidateTop,
                safeBottom: candidateBottom
            )

            // GIF-on-stationary rescue
            if (primaryRes.confidence < config.minConfidence || primaryRes.p60AlignedMAD > config.maxAlignedPixelMAD || primaryRes.isAmbiguousPeriodic),
               (candidateTop > effectivePersistentTop || candidateBottom < effectivePersistentBottom) {
                let zeroCheck = verifyZeroShiftDirect(
                    anchor: activeAnchor,
                    safeTop: effectivePersistentTop,
                    safeBottom: effectivePersistentBottom
                )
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

            let passedPixelGate = (primaryRes.p60AlignedMAD <= config.maxAlignedPixelMAD
                && (primaryRes.confidence >= 0.80 || primaryRes.p60AlignedMAD <= 2.0))
                || (primaryRes.confidence >= 0.97 && primaryRes.p25AlignedMAD <= 4.0)
            if !primaryRes.isAmbiguousPeriodic,
               primaryRes.confidence >= config.minConfidence,
               passedPixelGate {

                // Record Shadow Mode prediction accuracy
                if let pred = predictedDeltaY, abs(primaryRes.deltaY) > 2 {
                    stateLock.withLock { state in
                        state.telemetry.predictionAttempts += 1
                        if abs(pred - primaryRes.deltaY) <= 24 {
                            state.telemetry.predictionHits += 1
                            state.telemetry.estimatedSavedMs += primaryRes.coarseSearchMs
                        } else {
                            state.telemetry.predictionFallbacks += 1
                        }
                    }
                }

                if !config.allowBidirectional && primaryRes.deltaY < -2 {
                    return stateLock.withLock { state in
                        state.lastConfidence = primaryRes.confidence
                        state.consecutiveMissCount = 0
                        if abs(primaryRes.deltaY) < 12 && state.rollbackStreak == 0 {
                            state.rollbackStreak = 1
                            state.isPaused = false
                            return makeProgress(state: state, status: .recovering(confidence: primaryRes.confidence, missCount: 1), confidence: primaryRes.confidence)
                        }
                        state.rollbackStreak += 1
                        state.isPaused = true
                        return makeProgress(state: state, status: .rolledBack(deltaY: primaryRes.deltaY), confidence: primaryRes.confidence)
                    }
                }

                if abs(primaryRes.deltaY) <= 2 {
                    return stateLock.withLock { state in
                        state.lastConfidence = primaryRes.confidence
                        state.consecutiveMissCount = 0
                        state.rollbackStreak = 0
                        state.isPaused = false
                        return makeProgress(state: state, status: .stationary, confidence: primaryRes.confidence)
                    }
                }

                if abs(primaryRes.deltaY) <= maxAllowedStep {
                    return try applyMatchedDisplacement(
                        deltaY: primaryRes.deltaY,
                        confidence: primaryRes.confidence,
                        reuseAlignedResiduals: primaryRes.residualsReadyForDeltaY,
                        activeAnchor: activeAnchor,
                        recentAnchors: snapshot.recentAnchors,
                        capturedMinY: activeCapturedMinY,
                        capturedMaxY: activeCapturedMaxY,
                        curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA,
                        geom: geom,
                        candidateTop: candidateTop,
                        candidateBottom: candidateBottom,
                        snapshot: (effectivePersistentTop, effectivePersistentBottom, snapshot.topStreak, snapshot.bottomStreak),
                        staging: staging,
                        provisionalMode: false
                    )
                }
            }

            // 8. Provisional Safe Band (first-frame large scroll with fixed/Liquid Glass bar) -> RAM delayed commit
            if staging.stripCount == 1, !snapshot.isProvisional {
                let insetTop = max(candidateTop, Int(Double(height) * 0.15))
                let insetBottom = min(candidateBottom, Int(Double(height) * 0.85))
                if insetBottom - insetTop >= 48 {
                    let provRes = registerAgainstAnchor(
                        anchor: activeAnchor,
                        geom: geom,
                        safeTop: insetTop,
                        safeBottom: insetBottom
                    )
                    let provMaxStep = Int(Double(insetBottom - insetTop) * 0.78)
                    if !provRes.isAmbiguousPeriodic,
                       provRes.confidence >= 0.86,
                       provRes.p60AlignedMAD <= 5.0,
                       abs(provRes.deltaY) > 2,
                       abs(provRes.deltaY) <= provMaxStep,
                       (config.allowBidirectional || provRes.deltaY > 0) {
                        computeAlignedRowMADs(
                            prevSamples: activeAnchor.fullResSamples,
                            curSamples: scratch.curFullResSamples,
                            safeTop: 0,
                            safeBottom: height,
                            deltaY: provRes.deltaY,
                            out: &scratch.alignedResiduals
                        )
                        let (inferredTop, inferredBottom) = inferProvisionalSafeBand(
                            alignedResiduals: scratch.alignedResiduals,
                            height: height,
                            fallbackTop: insetTop,
                            fallbackBottom: insetBottom
                        )
                        let anchorForSnapshot = activeAnchor
                        stateLock.withLock { state in
                            state.provisionalSnapshot = ProvisionalRollbackSnapshot(
                                viewportY: state.viewportY,
                                capturedMinY: state.capturedMinY,
                                capturedMaxY: state.capturedMaxY,
                                currentAnchor: anchorForSnapshot,
                                recentAnchors: state.recentAnchors,
                                safeTop: state.safeTop,
                                safeBottom: state.safeBottom,
                                persistentSafeTop: state.persistentSafeTop,
                                persistentSafeBottom: state.persistentSafeBottom,
                                pendingHeaderRGBA: state.pendingHeaderRGBA,
                                pendingHeaderHeight: state.pendingHeaderHeight,
                                pendingFooterRGBA: state.pendingFooterRGBA,
                                pendingFooterHeight: state.pendingFooterHeight
                            )
                            state.isProvisional = true
                            state.provisionalSafeTop = inferredTop
                            state.provisionalSafeBottom = inferredBottom
                        }
                        return try applyMatchedDisplacement(
                            deltaY: provRes.deltaY,
                            confidence: provRes.confidence,
                            reuseAlignedResiduals: false,
                            activeAnchor: activeAnchor,
                            recentAnchors: snapshot.recentAnchors,
                            capturedMinY: activeCapturedMinY,
                            capturedMaxY: activeCapturedMaxY,
                            curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA,
                            geom: geom,
                            candidateTop: inferredTop,
                            candidateBottom: inferredBottom,
                            snapshot: (inferredTop, inferredBottom, 0, 0),
                            staging: staging,
                            provisionalMode: true
                        )
                    }
                }
            }

            // 9. Primary anchor missed -> try multi-anchor recovery + recovering grace window
            return try handleRegistrationMiss(
                primaryRes: primaryRes,
                activeAnchor: activeAnchor,
                recentAnchors: snapshot.recentAnchors,
                curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA,
                geom: geom,
                safeTop: candidateTop,
                safeBottom: candidateBottom,
                staging: staging,
                hadBackpressureDrop: hadBackpressureDrop
            )
        }
    }

    private nonisolated func applyMatchedDisplacement(
        deltaY rawDeltaY: Int,
        confidence: Double,
        reuseAlignedResiduals: Bool,
        activeAnchor: AnchorFrame,
        recentAnchors: [AnchorFrame],
        capturedMinY: Int,
        capturedMaxY: Int,
        curPtr: UnsafeRawPointer,
        curBPR: Int,
        curIsBGRA: Bool,
        geom: FrameGeometry,
        candidateTop: Int,
        candidateBottom: Int,
        snapshot: (persistentTop: Int, persistentBottom: Int, topStreak: Int, bottomStreak: Int),
        staging: StripDiskStagingBuffer,
        provisionalMode: Bool
    ) throws -> ScrollingStitchProgress {
        if !reuseAlignedResiduals {
            computeAlignedRowMADs(
                prevSamples: activeAnchor.fullResSamples,
                curSamples: scratch.curFullResSamples,
                safeTop: candidateTop,
                safeBottom: candidateBottom,
                deltaY: rawDeltaY,
                out: &scratch.alignedResiduals
            )
        }

        let refinedTop: Int
        let refinedBottom: Int
        let nextTopStreak: Int
        let nextBottomStreak: Int
        if provisionalMode {
            refinedTop = candidateTop
            refinedBottom = candidateBottom
            nextTopStreak = 0
            nextBottomStreak = 0
        } else {
            (refinedTop, refinedBottom, nextTopStreak, nextBottomStreak) = updateTranslucentPersistenceGate(
                alignedResiduals: scratch.alignedResiduals,
                safeTop: candidateTop,
                safeBottom: candidateBottom,
                height: geom.height,
                prevPersistentTop: snapshot.persistentTop,
                prevPersistentBottom: snapshot.persistentBottom,
                topStreak: snapshot.topStreak,
                bottomStreak: snapshot.bottomStreak
            )
        }

        // Odometry estimate + Loop Closure snap against recentAnchors when revisiting captured territory
        var viewportY = activeAnchor.originY + rawDeltaY
        let safeH = refinedBottom - refinedTop
        let isRevisitingCaptured = (viewportY + refinedBottom <= capturedMaxY) && (viewportY + refinedTop >= capturedMinY)
        if isRevisitingCaptured && recentAnchors.count > 1 && safeH >= 32 {
            let searchRadius = Int(Double(safeH) * 0.65)
            for hist in recentAnchors.reversed() {
                if hist.originY == activeAnchor.originY { continue }
                if abs(viewportY - hist.originY) <= searchRadius {
                    let loopRes = registerAgainstAnchor(
                        anchor: hist,
                        geom: geom,
                        safeTop: refinedTop,
                        safeBottom: refinedBottom
                    )
                    let candidateY = hist.originY + loopRes.deltaY
                    if !loopRes.isAmbiguousPeriodic,
                       loopRes.confidence >= 0.94,
                       loopRes.p60AlignedMAD <= 2.5,
                       abs(candidateY - viewportY) <= 16 {
                        viewportY = candidateY
                        stateLock.withLock { $0.telemetry.loopClosureSnaps += 1 }
                        break
                    }
                }
            }
        }

        let resolvedViewportY = viewportY
        let curDynTop = resolvedViewportY + refinedTop
        let curDynBottom = resolvedViewportY + refinedBottom
        let width = geom.width
        let height = geom.height

        let (prevPendingHeaderH, prevPendingFooterH) = stateLock.withLock {
            ($0.pendingHeaderHeight, $0.pendingFooterHeight)
        }
        let firstStripH = staging.firstStripHeight ?? 0
        let lastStripH = staging.lastStripHeight ?? 0

        let newFooterHeight = max(0, height - refinedBottom)
        let plannedFooterTrim: Int = if !provisionalMode, newFooterHeight > prevPendingFooterH {
            (newFooterHeight - prevPendingFooterH) < lastStripH ? (newFooterHeight - prevPendingFooterH) : 0
        } else {
            0
        }

        let newHeaderHeight = max(0, refinedTop)
        let plannedHeaderTrim: Int = if !provisionalMode, newHeaderHeight > prevPendingHeaderH {
            (newHeaderHeight - prevPendingHeaderH) < firstStripH ? (newHeaderHeight - prevPendingHeaderH) : 0
        } else {
            0
        }

        let effectiveCapturedMaxY = capturedMaxY - plannedFooterTrim
        let effectiveCapturedMinY = capturedMinY + plannedHeaderTrim

        let tailExtension = min(safeH, max(0, curDynBottom - effectiveCapturedMaxY))
        let headExtension = config.allowBidirectional ? min(safeH, max(0, effectiveCapturedMinY - curDynTop)) : 0

        let newAnchor = AnchorFrame(
            originY: resolvedViewportY,
            fullResSamples: scratch.curFullResSamples,
            ds2Luma: scratch.curDS2Luma,
            ds4Luma: scratch.curDS4Luma,
            probeGrid: scratch.curProbeGrid,
            col4Energies: scratch.curCol4Energies
        )

        // Case A: Downward tail extension
        if tailExtension > 2 {
            let newFooterData: Data? = newFooterHeight > 0
                ? try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: refinedBottom, rowCount: newFooterHeight, bytesPerRow: curBPR)
                : nil

            let featherRows = min(config.seamFeatherRows, max(0, tailExtension / 2))
            let overlapStartRowInCur = refinedBottom - tailExtension - featherRows
            let overlapSlice: Data? = (featherRows > 0 && overlapStartRowInCur >= refinedTop)
                ? try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: overlapStartRowInCur, rowCount: featherRows, bytesPerRow: curBPR)
                : nil

            let appendStartRow = refinedBottom - tailExtension
            let clampedAppendRows = min(tailExtension, max(0, config.maxOutputHeightPixels - prevPendingHeaderH - (staging.totalHeight - plannedFooterTrim) - newFooterHeight))
            guard clampedAppendRows > 0 else {
                return stateLock.withLock { state in
                    makeProgress(state: state, status: .heightLimitReached(totalHeight: prevPendingHeaderH + staging.totalHeight + state.pendingFooterHeight), confidence: confidence)
                }
            }
            let finalStripData = try extractRGBASlice(
                from: curPtr,
                isBGRA: curIsBGRA,
                width: width,
                startRow: appendStartRow,
                rowCount: clampedAppendRows,
                bytesPerRow: curBPR
            )

            if provisionalMode {
                try staging.stageProvisionalStrip(
                    isHead: false,
                    rgbaPixels: finalStripData,
                    height: clampedAppendRows,
                    overlapRows: overlapSlice,
                    featherRows: featherRows
                )
                return stateLock.withLock { state in
                    state.viewportY = resolvedViewportY
                    state.capturedMaxY += clampedAppendRows
                    state.currentAnchor = newAnchor
                    appendRecentAnchor(&state.recentAnchors, anchor: newAnchor)
                    state.pendingFooterRGBA = newFooterData
                    state.pendingFooterHeight = newFooterHeight
                    state.lastConfidence = confidence
                    state.isPaused = false
                    state.consecutiveMissCount = 0
                    state.rollbackStreak = 0
                    state.prevDeltaY2 = state.prevDeltaY1
                    state.prevDeltaY1 = rawDeltaY
                    let totalH = state.pendingHeaderHeight + staging.totalHeight + newFooterHeight
                    return makeProgress(state: state, status: .appended(deltaY: clampedAppendRows, confidence: confidence, totalHeight: totalH), confidence: confidence)
                }
            }

            return try stateLock.withLock { state in
                let prevPendingH = state.pendingFooterHeight
                let prevPendingData = state.pendingFooterRGBA
                var trimmedFooterData: Data?
                var trimmedFooterCount = 0
                if plannedFooterTrim > 0 {
                    trimmedFooterData = try staging.trimBottomRows(plannedFooterTrim)
                    trimmedFooterCount = plannedFooterTrim
                    state.capturedMaxY -= plannedFooterTrim
                }

                var originalTailRows: Data?
                var blendedTailCount = 0
                if let overlapSlice {
                    originalTailRows = try staging.blendTailRows(with: overlapSlice, rowCount: featherRows)
                    if originalTailRows != nil {
                        blendedTailCount = featherRows
                    }
                }

                let checkpoint = UndoCheckpoint(
                    prevAnchor: activeAnchor,
                    prevViewportY: state.viewportY,
                    prevCapturedMinY: state.capturedMinY,
                    prevCapturedMaxY: state.capturedMaxY,
                    prevSafeTop: state.safeTop,
                    prevSafeBottom: state.safeBottom,
                    prevPersistentTop: state.persistentSafeTop,
                    prevPersistentBottom: state.persistentSafeBottom,
                    prevTopStreak: state.topResidualStreak,
                    prevBottomStreak: state.bottomResidualStreak,
                    prevPendingHeaderRGBA: state.pendingHeaderRGBA,
                    prevPendingHeaderHeight: state.pendingHeaderHeight,
                    prevPendingFooterRGBA: prevPendingData,
                    prevPendingFooterHeight: prevPendingH,
                    trimmedFooterRows: trimmedFooterData,
                    trimmedFooterCount: trimmedFooterCount,
                    originalTailRows: originalTailRows,
                    blendedTailCount: blendedTailCount
                )

                try staging.appendStrip(rgbaPixels: finalStripData, height: clampedAppendRows)

                state.undoStack.append(checkpoint)
                if state.undoStack.count > Self.maxUndoCheckpoints {
                    state.undoStack.removeFirst(state.undoStack.count - Self.maxUndoCheckpoints)
                }
                state.viewportY = resolvedViewportY
                state.capturedMaxY += clampedAppendRows
                state.currentAnchor = newAnchor
                appendRecentAnchor(&state.recentAnchors, anchor: newAnchor)
                state.safeTop = refinedTop
                state.safeBottom = refinedBottom
                state.persistentSafeTop = refinedTop
                state.persistentSafeBottom = refinedBottom
                state.topResidualStreak = nextTopStreak
                state.bottomResidualStreak = nextBottomStreak
                state.pendingFooterRGBA = newFooterData
                state.pendingFooterHeight = newFooterHeight
                state.lastConfidence = confidence
                state.isPaused = false
                state.consecutiveMissCount = 0
                state.rollbackStreak = 0
                state.prevDeltaY2 = state.prevDeltaY1
                state.prevDeltaY1 = rawDeltaY

                let reportedHeight = state.pendingHeaderHeight + staging.totalHeight + newFooterHeight
                return makeProgress(
                    state: state,
                    status: .appended(deltaY: clampedAppendRows, confidence: confidence, totalHeight: reportedHeight),
                    confidence: confidence
                )
            }
        }

        // Case B: Upward head extension (Bi-directional prepend)
        if headExtension > 2 {
            let newHeaderData: Data? = newHeaderHeight > 0
                ? try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: 0, rowCount: newHeaderHeight, bytesPerRow: curBPR)
                : nil

            let featherRows = min(config.seamFeatherRows, max(0, headExtension / 2))
            let overlapStartRowInCur = refinedTop + headExtension
            let overlapSlice: Data? = (featherRows > 0 && overlapStartRowInCur + featherRows <= refinedBottom)
                ? try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: overlapStartRowInCur, rowCount: featherRows, bytesPerRow: curBPR)
                : nil

            let clampedPrependRows = min(headExtension, max(0, config.maxOutputHeightPixels - newHeaderHeight - (staging.totalHeight - plannedHeaderTrim) - prevPendingFooterH))
            guard clampedPrependRows > 0 else {
                return stateLock.withLock { state in
                    makeProgress(state: state, status: .heightLimitReached(totalHeight: state.pendingHeaderHeight + staging.totalHeight + prevPendingFooterH), confidence: confidence)
                }
            }
            let prependStartRow = refinedTop + (headExtension - clampedPrependRows)
            let finalStripData = try extractRGBASlice(
                from: curPtr,
                isBGRA: curIsBGRA,
                width: width,
                startRow: prependStartRow,
                rowCount: clampedPrependRows,
                bytesPerRow: curBPR
            )

            if provisionalMode {
                try staging.stageProvisionalStrip(
                    isHead: true,
                    rgbaPixels: finalStripData,
                    height: clampedPrependRows,
                    overlapRows: overlapSlice,
                    featherRows: featherRows
                )
                return stateLock.withLock { state in
                    state.viewportY = resolvedViewportY
                    state.capturedMinY -= clampedPrependRows
                    state.currentAnchor = newAnchor
                    appendRecentAnchor(&state.recentAnchors, anchor: newAnchor)
                    if newHeaderHeight > 0 {
                        state.pendingHeaderRGBA = newHeaderData
                        state.pendingHeaderHeight = newHeaderHeight
                    }
                    state.lastConfidence = confidence
                    state.isPaused = false
                    state.consecutiveMissCount = 0
                    state.rollbackStreak = 0
                    state.prevDeltaY2 = state.prevDeltaY1
                    state.prevDeltaY1 = rawDeltaY
                    let totalH = state.pendingHeaderHeight + staging.totalHeight + state.pendingFooterHeight
                    return makeProgress(state: state, status: .prepended(deltaY: clampedPrependRows, confidence: confidence, totalHeight: totalH), confidence: confidence)
                }
            }

            return try stateLock.withLock { state in
                if plannedHeaderTrim > 0 {
                    _ = try staging.trimTopRows(plannedHeaderTrim)
                    state.capturedMinY += plannedHeaderTrim
                }
                if let overlapSlice {
                    _ = try staging.blendHeadRows(with: overlapSlice, rowCount: featherRows)
                }
                try staging.prependStrip(rgbaPixels: finalStripData, height: clampedPrependRows)

                state.viewportY = resolvedViewportY
                state.capturedMinY -= clampedPrependRows
                state.currentAnchor = newAnchor
                appendRecentAnchor(&state.recentAnchors, anchor: newAnchor)
                state.safeTop = refinedTop
                state.safeBottom = refinedBottom
                state.persistentSafeTop = refinedTop
                state.persistentSafeBottom = refinedBottom
                state.topResidualStreak = nextTopStreak
                state.bottomResidualStreak = nextBottomStreak
                if newHeaderHeight > 0 {
                    state.pendingHeaderRGBA = newHeaderData
                    state.pendingHeaderHeight = newHeaderHeight
                }
                state.lastConfidence = confidence
                state.isPaused = false
                state.consecutiveMissCount = 0
                state.rollbackStreak = 0
                state.prevDeltaY2 = state.prevDeltaY1
                state.prevDeltaY1 = rawDeltaY

                let reportedHeight = state.pendingHeaderHeight + staging.totalHeight + state.pendingFooterHeight
                return makeProgress(
                    state: state,
                    status: .prepended(deltaY: clampedPrependRows, confidence: confidence, totalHeight: reportedHeight),
                    confidence: confidence
                )
            }
        }

        // Case C: Inside already-captured [capturedMinY, capturedMaxY) -> silent coordinate update, 0 duplicate rows
        return stateLock.withLock { state in
            state.viewportY = resolvedViewportY
            state.currentAnchor = newAnchor
            appendRecentAnchor(&state.recentAnchors, anchor: newAnchor)
            state.lastConfidence = confidence
            state.isPaused = false
            state.consecutiveMissCount = 0
            state.rollbackStreak = 0
            state.prevDeltaY2 = state.prevDeltaY1
            state.prevDeltaY1 = rawDeltaY
            return makeProgress(state: state, status: .inCapturedRange(viewportY: resolvedViewportY, confidence: confidence), confidence: confidence)
        }
    }

    private nonisolated func appendRecentAnchor(_ list: inout [AnchorFrame], anchor: AnchorFrame) {
        if let existingIdx = list.firstIndex(where: { abs($0.originY - anchor.originY) < 40 }) {
            list[existingIdx] = anchor
        } else {
            list.append(anchor)
        }
        if list.count > Self.maxRecentAnchors {
            // Keep boundary anchors (min originY and max originY) + newest
            let minIdx = list.enumerated().min(by: { $0.element.originY < $1.element.originY })?.offset ?? 0
            let maxIdx = list.enumerated().max(by: { $0.element.originY < $1.element.originY })?.offset ?? 0
            let removeIdx = (0..<list.count).first { $0 != minIdx && $0 != maxIdx } ?? 0
            list.remove(at: removeIdx)
        }
    }

    private nonisolated func inferProvisionalSafeBand(
        alignedResiduals: [(curRow: Int, mad: Double)],
        height: Int,
        fallbackTop: Int,
        fallbackBottom: Int
    ) -> (top: Int, bottom: Int) {
        guard !alignedResiduals.isEmpty else { return (fallbackTop, fallbackBottom) }
        let maxMargin = Int(Double(height) * 0.35)
        var topBand = 0
        for (idx, entry) in alignedResiduals.prefix(maxMargin).enumerated() {
            if entry.mad > 3.0 { topBand = idx + 1 } else if topBand > 0 { break }
        }
        var bottomBand = 0
        for (idx, entry) in alignedResiduals.suffix(maxMargin).reversed().enumerated() {
            if entry.mad > 3.0 { bottomBand = idx + 1 } else if bottomBand > 0 { break }
        }
        let outTop = topBand >= 6 ? topBand : 0
        let outBottom = bottomBand >= 6 ? (height - bottomBand) : height
        if outBottom - outTop >= 48 {
            return (outTop, outBottom)
        }
        return (fallbackTop, fallbackBottom)
    }

    private nonisolated func handleRegistrationMiss(
        primaryRes: RegistrationResult,
        activeAnchor: AnchorFrame,
        recentAnchors: [AnchorFrame],
        curPtr: UnsafeRawPointer,
        curBPR: Int,
        curIsBGRA: Bool,
        geom: FrameGeometry,
        safeTop: Int,
        safeBottom: Int,
        staging: StripDiskStagingBuffer,
        hadBackpressureDrop: Bool
    ) throws -> ScrollingStitchProgress {
        let safeHeight = safeBottom - safeTop
        let maxAllowedStep = Int(Double(safeHeight) * 0.78)
        let recoveryThreshold = max(config.minConfidence + 0.04, 0.80)

        let (minY, maxY, snap) = stateLock.withLock { state in
            (
                state.capturedMinY,
                state.capturedMaxY,
                (state.persistentSafeTop, state.persistentSafeBottom, state.topResidualStreak, state.bottomResidualStreak)
            )
        }

        // Attempt multi-anchor recovery against recentAnchors (excluding activeAnchor already tried)
        for oldAnchor in recentAnchors.reversed() {
            if oldAnchor.originY == activeAnchor.originY { continue }
            let res = registerAgainstAnchor(
                anchor: oldAnchor,
                geom: geom,
                safeTop: safeTop,
                safeBottom: safeBottom
            )
            guard !res.isAmbiguousPeriodic,
                  res.confidence >= recoveryThreshold,
                  res.p60AlignedMAD <= config.maxAlignedPixelMAD else {
                continue
            }
            let effectiveDeltaFromActive = (oldAnchor.originY + res.deltaY) - activeAnchor.originY
            if abs(effectiveDeltaFromActive) <= 2 {
                return stateLock.withLock { state in
                    state.lastConfidence = res.confidence
                    state.consecutiveMissCount = 0
                    state.rollbackStreak = 0
                    state.isPaused = false
                    return makeProgress(state: state, status: .stationary, confidence: res.confidence)
                }
            }
            if !config.allowBidirectional && effectiveDeltaFromActive < -2 {
                return stateLock.withLock { state in
                    state.lastConfidence = res.confidence
                    state.consecutiveMissCount = 0
                    state.rollbackStreak += 1
                    state.isPaused = true
                    return makeProgress(state: state, status: .rolledBack(deltaY: effectiveDeltaFromActive), confidence: res.confidence)
                }
            }
            if abs(effectiveDeltaFromActive) <= maxAllowedStep {
                let overlapWithPrimary = safeHeight - abs(effectiveDeltaFromActive)
                if overlapWithPrimary >= 16 {
                    computeAlignedRowMADs(
                        prevSamples: activeAnchor.fullResSamples,
                        curSamples: scratch.curFullResSamples,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        deltaY: effectiveDeltaFromActive,
                        out: &scratch.alignedResiduals
                    )
                    let crossMAD = percentileMADs(scratch.alignedResiduals).p60
                    guard crossMAD <= config.maxAlignedPixelMAD + 4.0 else { continue }
                }
                return try applyMatchedDisplacement(
                    deltaY: effectiveDeltaFromActive,
                    confidence: res.confidence,
                    reuseAlignedResiduals: false,
                    activeAnchor: activeAnchor,
                    recentAnchors: recentAnchors,
                    capturedMinY: minY,
                    capturedMaxY: maxY,
                    curPtr: curPtr, curBPR: curBPR, curIsBGRA: curIsBGRA,
                    geom: geom,
                    candidateTop: safeTop,
                    candidateBottom: safeBottom,
                    snapshot: snap,
                    staging: staging,
                    provisionalMode: false
                )
            }
        }

        // No anchor recovered -> apply recovering grace window before escalating to .tooFast
        return stateLock.withLock { state in
            state.consecutiveMissCount += 1
            let effectiveGrace = config.recoveryGraceFrames + (hadBackpressureDrop ? 1 : 0)
            if state.consecutiveMissCount <= effectiveGrace {
                return makeProgress(
                    state: state,
                    status: .recovering(confidence: primaryRes.confidence, missCount: state.consecutiveMissCount),
                    confidence: state.lastConfidence
                )
            }
            state.lastConfidence = primaryRes.confidence
            state.isPaused = true
            return makeProgress(
                state: state,
                status: .tooFast(confidence: primaryRes.confidence),
                confidence: primaryRes.confidence
            )
        }
    }

    private nonisolated func makeProgress(state: SessionState, status: ScrollingStitchStatus, confidence: Double) -> ScrollingStitchProgress {
        let total = state.pendingHeaderHeight + (state.staging?.totalHeight ?? 0) + state.pendingFooterHeight
        let upper = max(state.safeTop, state.safeBottom - 1)
        return ScrollingStitchProgress(
            status: status,
            totalHeight: total,
            width: state.width,
            confidence: confidence,
            stripCount: state.staging?.stripCount ?? 0,
            safeBand: state.safeTop...upper,
            spilledToDisk: state.staging?.hasSpilledToDisk ?? false,
            isPaused: state.isPaused,
            isProvisional: state.isProvisional,
            viewportY: state.viewportY
        )
    }

    // MARK: - Direct BGRA/RGBA Pixel Extraction & Probe Helpers

    private nonisolated func extractRGBA(from image: CGImage) throws -> Data {
        let w = image.width, h = image.height
        let bytesPerRow = w * 4
        var rgba = Data(count: bytesPerRow * h)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = rgba.withUnsafeMutableBytes { outRaw -> Bool in
            guard let ctx = CGContext(
                data: outRaw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw ScrollingStitchError.invalidImage }
        return rgba
    }

    private nonisolated func extractRGBASlice(
        from ptr: UnsafeRawPointer,
        isBGRA: Bool,
        width: Int,
        startRow: Int,
        rowCount: Int,
        bytesPerRow: Int
    ) throws -> Data {
        guard rowCount > 0 else { return Data() }
        let tightBPR = width * 4
        let srcStart = ptr.advanced(by: startRow * bytesPerRow)
        if !isBGRA {
            if bytesPerRow == tightBPR {
                return Data(bytes: srcStart, count: rowCount * tightBPR)
            }
            var out = Data(count: rowCount * tightBPR)
            out.withUnsafeMutableBytes { outRaw in
                guard let dst = outRaw.baseAddress else { return }
                for r in 0..<rowCount {
                    memcpy(dst.advanced(by: r * tightBPR), srcStart.advanced(by: r * bytesPerRow), tightBPR)
                }
            }
            return out
        }
        var out = Data(count: rowCount * tightBPR)
        let ok = out.withUnsafeMutableBytes { outRaw -> Bool in
            guard let dst = outRaw.baseAddress else { return false }
            var srcBuf = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: srcStart),
                height: vImagePixelCount(rowCount),
                width: vImagePixelCount(width),
                rowBytes: bytesPerRow
            )
            var dstBuf = vImage_Buffer(
                data: dst,
                height: vImagePixelCount(rowCount),
                width: vImagePixelCount(width),
                rowBytes: tightBPR
            )
            let map: [UInt8] = [2, 1, 0, 3]
            return vImagePermuteChannels_ARGB8888(&srcBuf, &dstBuf, map, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        guard ok else { throw ScrollingStitchError.invalidImage }
        return out
    }

    @inline(__always)
    private nonisolated func rawLuma(_ bytes: UnsafePointer<UInt8>, offset: Int, isBGRA: Bool) -> Int {
        let b0 = Int(bytes[offset])
        let b1 = Int(bytes[offset + 1])
        let b2 = Int(bytes[offset + 2])
        if isBGRA {
            return (54 * b2 + 183 * b1 + 18 * b0) >> 8
        }
        return (54 * b0 + 183 * b1 + 18 * b2) >> 8
    }

    private nonisolated func fillProbeGrid(
        ptr: UnsafeRawPointer,
        bytesPerRow: Int,
        geom: FrameGeometry,
        dst: inout [UInt8]
    ) {
        let rows = Self.probeRows
        let cols = Self.probeCols
        if dst.count != rows * cols {
            dst = [UInt8](repeating: 0, count: rows * cols)
        }
        let stepY = max(1, geom.height / rows)
        let stepX = max(1, geom.activeWidth / cols)
        let bytes = ptr.assumingMemoryBound(to: UInt8.self)
        for r in 0..<rows {
            let y = min(geom.height - 1, r * stepY + stepY / 2)
            let rowBase = y * bytesPerRow + geom.insetX * 4
            let dstBase = r * cols
            for c in 0..<cols {
                let x = min(geom.activeWidth - 1, c * stepX + stepX / 2)
                dst[dstBase + c] = bytes[rowBase + x * 4 + 1]
            }
        }
    }

    private nonisolated func isProbeGridStationary(prev: [UInt8], cur: [UInt8]) -> Bool {
        let rows = Self.probeRows
        let cols = Self.probeCols
        guard prev.count == rows * cols, cur.count == rows * cols else { return false }
        var changedRows = 0
        var rowP85s = [Int](repeating: 0, count: rows)
        let p85Idx = min(cols - 1, Int(Double(cols - 1) * 0.85))
        for r in 0..<rows {
            let base = r * cols
            for c in 0..<cols {
                scratch.rowSamples[c] = abs(Int(prev[base + c]) - Int(cur[base + c]))
            }
            scratch.rowSamples[0..<cols].sort()
            let p85 = scratch.rowSamples[p85Idx]
            rowP85s[r] = p85
            if p85 > 3 { changedRows += 1 }
        }
        rowP85s.sort()
        let p90 = rowP85s[min(rows - 1, Int(Double(rows) * 0.90))]
        return changedRows < 2 && p90 <= 2
    }

    private nonisolated func extractFullResSamples(
        ptr: UnsafeRawPointer,
        bytesPerRow: Int,
        isBGRA: Bool,
        geom: FrameGeometry
    ) {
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

        let totalCount = geom.height * cols
        if scratch.curFullResSamples.count != totalCount {
            scratch.curFullResSamples = [UInt8](repeating: 0, count: totalCount)
        }

        let bytes = ptr.assumingMemoryBound(to: UInt8.self)
        scratch.fullResXByteOffsets.withUnsafeBufferPointer { xOffPtr in
            guard let xOffs = xOffPtr.baseAddress else { return }
            scratch.curFullResSamples.withUnsafeMutableBufferPointer { dstPtr in
                guard let dst = dstPtr.baseAddress else { return }
                for y in 0..<geom.height {
                    let rowBase = y * bytesPerRow
                    let dstRow = dst.advanced(by: y * cols)
                    for i in 0..<cols {
                        dstRow[i] = UInt8(rawLuma(bytes, offset: rowBase + xOffs[i], isBGRA: isBGRA))
                    }
                }
            }
        }
    }

    private nonisolated func buildLumaPyramid(
        ptr: UnsafeRawPointer,
        bytesPerRow: Int,
        isBGRA: Bool,
        geom: FrameGeometry
    ) throws {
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

        let ds2Count = geom.ds2W * geom.ds2H
        if scratch.curDS2Luma.count != ds2Count {
            scratch.curDS2Luma = [UInt8](repeating: 0, count: ds2Count)
        }
        let ds4Count = geom.ds4W * geom.ds4H
        if scratch.curDS4Luma.count != ds4Count {
            scratch.curDS4Luma = [UInt8](repeating: 0, count: ds4Count)
        }

        let bytes = ptr.assumingMemoryBound(to: UInt8.self)
        scratch.ds2XByteOffsets0.withUnsafeBufferPointer { off0Ptr in
            scratch.ds2XByteOffsets1.withUnsafeBufferPointer { off1Ptr in
                scratch.curDS2Luma.withUnsafeMutableBufferPointer { ds2Ptr in
                    guard let off0 = off0Ptr.baseAddress, let off1 = off1Ptr.baseAddress, let dst = ds2Ptr.baseAddress else { return }
                    for dy in 0..<geom.ds2H {
                        let y0 = min(geom.height - 1, dy * geom.vScale2)
                        let y1 = min(geom.height - 1, y0 + geom.vScale2 - 1)
                        let rowBase0 = y0 * bytesPerRow
                        let rowBase1 = y1 * bytesPerRow
                        let dstRow = dst.advanced(by: dy * geom.ds2W)
                        for dx in 0..<geom.ds2W {
                            let l0 = rawLuma(bytes, offset: rowBase0 + off0[dx], isBGRA: isBGRA)
                            let l1 = rawLuma(bytes, offset: rowBase1 + off1[dx], isBGRA: isBGRA)
                            dstRow[dx] = UInt8((l0 + l1) >> 1)
                        }
                    }
                }
            }
        }

        let ds4Err: vImage_Error = scratch.curDS2Luma.withUnsafeBytes { ds2Ptr in
            scratch.curDS4Luma.withUnsafeMutableBytes { ds4Ptr in
                guard let srcBase = ds2Ptr.baseAddress, let dstBase = ds4Ptr.baseAddress else {
                    return kvImageMemoryAllocationError
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: vImagePixelCount(geom.ds2H),
                    width: vImagePixelCount(geom.ds2W),
                    rowBytes: geom.ds2W
                )
                var dstBuf = vImage_Buffer(
                    data: dstBase,
                    height: vImagePixelCount(geom.ds4H),
                    width: vImagePixelCount(geom.ds4W),
                    rowBytes: geom.ds4W
                )
                return vImageScale_Planar8(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        guard ds4Err == kvImageNoError else { throw ScrollingStitchError.invalidImage }
    }

    private nonisolated func computeAllColumn4Energies(geom: FrameGeometry) {
        let columnCount = 5
        let colW = max(3, geom.ds4W / columnCount)
        let ds4W = geom.ds4W
        let ds4H = geom.ds4H
        scratch.curDS4Luma.withUnsafeBufferPointer { lumaBuf in
            guard let luma = lumaBuf.baseAddress else { return }
            for col in 0..<columnCount {
                if scratch.curCol4Energies[col].count != ds4H {
                    scratch.curCol4Energies[col] = [Float](repeating: 0, count: ds4H)
                } else {
                    scratch.curCol4Energies[col][0] = 0
                    if ds4H > 1 { scratch.curCol4Energies[col][ds4H - 1] = 0 }
                }
                let xBegin = max(1, col * colW)
                let xEnd = min(ds4W - 1, col * colW + min(colW, ds4W - col * colW))
                guard xEnd > xBegin else { continue }
                let invW = 1.0 / Float(xEnd - xBegin)
                scratch.curCol4Energies[col].withUnsafeMutableBufferPointer { outBuf in
                    guard let out = outBuf.baseAddress else { return }
                    for y in 1..<(ds4H - 1) {
                        let row = y * ds4W
                        let prevRow = (y - 1) * ds4W
                        let nextRow = (y + 1) * ds4W
                        var sum = 0
                        for x in xBegin..<xEnd {
                            let gx = abs(Int(luma[row + x + 1]) - Int(luma[row + x - 1]))
                            let gy = abs(Int(luma[nextRow + x]) - Int(luma[prevRow + x]))
                            sum += gx + gy
                        }
                        out[y] = Float(sum) * invW
                    }
                }
            }
        }
    }

    @inline(__always)
    private nonisolated func rowP85Diff(prevSamples: [UInt8], curSamples: [UInt8], y: Int) -> Int {
        let base = y * Self.fullResCols
        var count = 0
        var c = 0
        while c < Self.fullResCols {
            scratch.rowSamples[count] = abs(Int(prevSamples[base + c]) - Int(curSamples[base + c]))
            count += 1
            c += 2
        }
        scratch.rowSamples[0..<count].sort()
        return scratch.rowSamples[min(count - 1, Int(Double(count - 1) * 0.85))]
    }

    private nonisolated func isSparseRowsStationary(prevSamples: [UInt8], curSamples: [UInt8], height: Int) -> Bool {
        let targetSamples = min(height, 128)
        let stepY = max(1, height / targetSamples)
        var sampleCount = 0
        var changedRows = 0
        var y = 0
        while y < height && sampleCount < 128 {
            let p85 = rowP85Diff(prevSamples: prevSamples, curSamples: curSamples, y: y)
            scratch.sparseRowDiffs[sampleCount] = p85
            if p85 > 4 { changedRows += 1 }
            sampleCount += 1
            y += stepY
        }
        guard sampleCount > 0 else { return false }
        scratch.sparseRowDiffs[0..<sampleCount].sort()
        let p90 = scratch.sparseRowDiffs[min(sampleCount - 1, Int(Double(sampleCount) * 0.90))]
        return changedRows < max(3, sampleCount / 35) && p90 <= 2
    }

    private nonisolated func detectOpaqueSafeBand(
        prevSamples: [UInt8],
        curSamples: [UInt8],
        height: Int
    ) -> (top: Int, bottom: Int) {
        let maxTrim = Int(Double(height) * 0.35)
        var top = 0
        while top < maxTrim {
            if rowP85Diff(prevSamples: prevSamples, curSamples: curSamples, y: top) > 2 { break }
            top += 1
        }
        if top < 6 || computeLumaStdDev(samples: curSamples, height: height, yStart: 0, yEnd: top) < 3.0 {
            top = 0
        }

        var bottom = height
        while bottom > height - maxTrim {
            if rowP85Diff(prevSamples: prevSamples, curSamples: curSamples, y: bottom - 1) > 2 { break }
            bottom -= 1
        }
        if height - bottom < 6 || computeLumaStdDev(samples: curSamples, height: height, yStart: bottom, yEnd: height) < 3.0 {
            bottom = height
        }
        return (top, bottom)
    }

    private nonisolated func computeLumaStdDev(
        samples: [UInt8],
        height: Int,
        yStart: Int,
        yEnd: Int
    ) -> Double {
        let clampedStart = max(0, yStart)
        let clampedEnd = min(height, yEnd)
        guard clampedEnd > clampedStart else { return 0 }
        let stepY = max(1, (clampedEnd - clampedStart) / 48)
        let stepX = 2
        let maxCount = 50 * 32
        scratch.ensureFloatCapacity(maxCount)
        var count = 0
        var y = clampedStart
        while y < clampedEnd && count < maxCount {
            let base = y * Self.fullResCols
            var c = 0
            while c < Self.fullResCols && count < maxCount {
                scratch.vecA[count] = Float(samples[base + c])
                count += 1
                c += stepX
            }
            y += stepY
        }
        guard count > 0 else { return 0 }
        let n = vDSP_Length(count)
        var mean: Float = 0
        vDSP_meanv(scratch.vecA, 1, &mean, n)
        var negMean = -mean
        vDSP_vsadd(scratch.vecA, 1, &negMean, &scratch.centeredA, 1, n)
        var sumSq: Float = 0
        vDSP_svesq(scratch.centeredA, 1, &sumSq, n)
        return sqrt(Double(sumSq) / Double(count))
    }

    // MARK: - Coarse-to-Fine Registration + Pixel Verification

    private nonisolated func registerAgainstAnchor(
        anchor: AnchorFrame,
        geom: FrameGeometry,
        safeTop: Int,
        safeBottom: Int
    ) -> RegistrationResult {
        let coarseStart = ContinuousClock.now
        let safeH = safeBottom - safeTop
        let safeTop4 = safeTop / geom.vScaleTotal4
        let safeBottom4 = min(geom.ds4H, (safeBottom + geom.vScaleTotal4 - 1) / geom.vScaleTotal4)
        let safeH4 = safeBottom4 - safeTop4
        guard safeH4 >= 12 else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: 0)
        }

        let columnCount = 5
        let maxDown4 = max(4, Int(Double(safeH4) * 0.78))
        let maxUp4 = config.allowBidirectional ? max(4, Int(Double(safeH4) * 0.78)) : max(4, Int(Double(safeH4) * 0.30))
        let minOverlap4 = max(6, safeH4 / 5)

        scratch.ensureFloatCapacity(safeH4)
        var coarseScores: [(shift4: Int, score: Double)] = []
        coarseScores.reserveCapacity(maxDown4 + maxUp4 + 1)

        var colVotes: [Double] = []
        colVotes.reserveCapacity(columnCount)

        for shift in (-maxUp4)...maxDown4 {
            let overlapLen = safeH4 - abs(shift)
            guard overlapLen >= minOverlap4 else { continue }
            let pStart = safeTop4 + (shift >= 0 ? shift : 0)
            let cStart = safeTop4 + (shift >= 0 ? 0 : -shift)
            colVotes.removeAll(keepingCapacity: true)
            for col in 0..<columnCount {
                if let ncc = normalizedCorrelation1D(anchor.col4Energies[col], startA: pStart, scratch.curCol4Energies[col], startB: cStart, length: overlapLen) {
                    colVotes.append(ncc)
                }
            }
            if !colVotes.isEmpty {
                colVotes.sort(by: >)
                let keep = max(1, Int(ceil(Double(colVotes.count) * 0.6)))
                coarseScores.append((shift, colVotes.prefix(keep).reduce(0, +) / Double(keep)))
            }
        }

        var distinctPeaks4: [Int] = []
        for candidate in coarseScores.sorted(by: { $0.score > $1.score }) {
            if !distinctPeaks4.contains(where: { abs($0 - candidate.shift4) <= 2 }) {
                distinctPeaks4.append(candidate.shift4)
                if distinctPeaks4.count == 6 { break }
            }
        }

        let safeTop2 = safeTop / geom.vScale2
        let safeBottom2 = min(geom.ds2H, (safeBottom + geom.vScale2 - 1) / geom.vScale2)
        let safeH2 = safeBottom2 - safeTop2
        let col2Width = max(4, geom.ds2W / columnCount)
        let minSep2 = max(4, 10 / geom.vScale2)

        var ds2Candidates: [(shiftDS: Int, score: Double)] = []
        ds2Candidates.reserveCapacity(distinctPeaks4.count * 3)
        for shift4 in distinctPeaks4 {
            let center2 = shift4 * geom.vScale4
            for shift2 in (center2 - 1)...(center2 + 1) {
                let overlap2 = safeH2 - abs(shift2)
                guard overlap2 >= max(8, safeH2 / 5) else { continue }
                let znccScore = multiColumnZNCC2D(
                    prevDS: anchor.ds2Luma,
                    curDS: scratch.curDS2Luma,
                    width: geom.ds2W,
                    safeTop2: safeTop2,
                    safeH2: safeH2,
                    shiftY: shift2,
                    columnCount: columnCount,
                    colWidth: col2Width
                )
                ds2Candidates.append((shift2, znccScore))
            }
        }

        var topPeaks2: [(shiftDS: Int, score: Double)] = []
        for cand in ds2Candidates.sorted(by: { $0.score > $1.score }) {
            if !topPeaks2.contains(where: { abs($0.shiftDS - cand.shiftDS) < minSep2 }) {
                topPeaks2.append(cand)
                if topPeaks2.count == 3 { break }
            }
        }

        let coarseElapsed = coarseStart.duration(to: .now)
        let coarseMs = Double(coarseElapsed.components.seconds) * 1000.0 + Double(coarseElapsed.components.attoseconds) / 1e15

        guard !topPeaks2.isEmpty else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: coarseMs)
        }

        let isAmbiguousAtDS2 = topPeaks2.count >= 2 && (topPeaks2[0].score < 0.90 || topPeaks2[0].score - topPeaks2[1].score <= 0.08)
        let peaksToRefine = isAmbiguousAtDS2 ? Array(topPeaks2.prefix(2)) : Array(topPeaks2.prefix(1))

        struct RefinedPeak {
            let deltaY: Int
            let zncc: Double
            let p25MAD: Double
            let p60MAD: Double
            let p85MAD: Double
        }

        var refinedPeaks: [RefinedPeak] = []
        refinedPeaks.reserveCapacity(peaksToRefine.count)
        var lastComputedResidualsDelta: Int?

        for peak2 in peaksToRefine {
            let centerFull = peak2.shiftDS * geom.vScale2
            var bestDelta = centerFull
            var bestScore = -1.0
            for delta in (centerFull - 2)...(centerFull + 2) {
                let overlap = safeH - abs(delta)
                guard overlap >= max(16, safeH / 5) else { continue }
                let score = multiColumnZNCCFullRes(
                    prevSamples: anchor.fullResSamples,
                    curSamples: scratch.curFullResSamples,
                    activeWidth: geom.activeWidth,
                    safeTop: safeTop,
                    safeHeight: safeH,
                    deltaY: delta
                )
                if score > bestScore {
                    bestScore = score
                    bestDelta = delta
                }
            }
            if bestScore > -0.5 {
                computeAlignedRowMADs(
                    prevSamples: anchor.fullResSamples,
                    curSamples: scratch.curFullResSamples,
                    safeTop: safeTop,
                    safeBottom: safeBottom,
                    deltaY: bestDelta,
                    out: &scratch.alignedResiduals
                )
                lastComputedResidualsDelta = bestDelta
                let (p25, p60, p85) = percentileMADs(scratch.alignedResiduals)
                refinedPeaks.append(RefinedPeak(deltaY: bestDelta, zncc: max(0, min(1, bestScore)), p25MAD: p25, p60MAD: p60, p85MAD: p85))
            }
        }

        guard !refinedPeaks.isEmpty else {
            return RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: coarseMs)
        }

        let sortedRefined = refinedPeaks.sorted { lhs, rhs in
            let lhsValid = lhs.p60MAD <= config.maxAlignedPixelMAD || (lhs.zncc >= 0.97 && lhs.p25MAD <= 4.0)
            let rhsValid = rhs.p60MAD <= config.maxAlignedPixelMAD || (rhs.zncc >= 0.97 && rhs.p25MAD <= 4.0)
            if lhsValid != rhsValid { return lhsValid }
            if abs(lhs.zncc - rhs.zncc) > 0.015 { return lhs.zncc > rhs.zncc }
            if abs(lhs.p85MAD - rhs.p85MAD) > 1.5 { return lhs.p85MAD < rhs.p85MAD }
            return lhs.p60MAD < rhs.p60MAD
        }

        let best = sortedRefined[0]
        if sortedRefined.count >= 2 {
            let second = sortedRefined[1]
            let sep = abs(best.deltaY - second.deltaY)
            if sep >= 10,
               best.zncc >= 0.96, second.zncc >= 0.96,
               best.p85MAD <= 2.5, second.p85MAD <= 2.5,
               abs(best.zncc - second.zncc) < 0.008,
               abs(best.p85MAD - second.p85MAD) < 0.6 {
                if abs(best.deltaY) <= 2 {
                    return RegistrationResult(deltaY: best.deltaY, confidence: best.zncc, p25AlignedMAD: best.p25MAD, p60AlignedMAD: best.p60MAD, isAmbiguousPeriodic: false, residualsReadyForDeltaY: lastComputedResidualsDelta == best.deltaY, coarseSearchMs: coarseMs)
                }
                if abs(second.deltaY) <= 2 {
                    return RegistrationResult(deltaY: second.deltaY, confidence: second.zncc, p25AlignedMAD: second.p25MAD, p60AlignedMAD: second.p60MAD, isAmbiguousPeriodic: false, residualsReadyForDeltaY: lastComputedResidualsDelta == second.deltaY, coarseSearchMs: coarseMs)
                }
                return RegistrationResult(deltaY: best.deltaY, confidence: best.zncc, p25AlignedMAD: best.p25MAD, p60AlignedMAD: best.p60MAD, isAmbiguousPeriodic: true, residualsReadyForDeltaY: false, coarseSearchMs: coarseMs)
            }
        }

        return RegistrationResult(
            deltaY: best.deltaY,
            confidence: best.zncc,
            p25AlignedMAD: best.p25MAD,
            p60AlignedMAD: best.p60MAD,
            isAmbiguousPeriodic: false,
            residualsReadyForDeltaY: lastComputedResidualsDelta == best.deltaY,
            coarseSearchMs: coarseMs
        )
    }

    private nonisolated func verifyZeroShiftDirect(
        anchor: AnchorFrame,
        safeTop: Int,
        safeBottom: Int
    ) -> (confidence: Double, p60MAD: Double) {
        let safeH = safeBottom - safeTop
        guard safeH >= 16 else { return (0, 999) }
        let zncc = multiColumnZNCCFullRes(
            prevSamples: anchor.fullResSamples,
            curSamples: scratch.curFullResSamples,
            activeWidth: 400,
            safeTop: safeTop,
            safeHeight: safeH,
            deltaY: 0
        )
        computeAlignedRowMADs(
            prevSamples: anchor.fullResSamples,
            curSamples: scratch.curFullResSamples,
            safeTop: safeTop,
            safeBottom: safeBottom,
            deltaY: 0,
            out: &scratch.alignedResiduals
        )
        return (max(0, min(1, zncc)), percentileMADs(scratch.alignedResiduals).p60)
    }

    private nonisolated func normalizedCorrelation1D(
        _ a: [Float],
        startA: Int,
        _ b: [Float],
        startB: Int,
        length: Int
    ) -> Double? {
        guard length > 4, startA + length <= a.count, startB + length <= b.count else { return nil }
        scratch.ensureFloatCapacity(length)
        return a.withUnsafeBufferPointer { ptrA in
            b.withUnsafeBufferPointer { ptrB in
                guard let baseA = ptrA.baseAddress?.advanced(by: startA),
                      let baseB = ptrB.baseAddress?.advanced(by: startB) else { return nil }
                let len = vDSP_Length(length)
                var meanA: Float = 0, meanB: Float = 0
                vDSP_meanv(baseA, 1, &meanA, len)
                vDSP_meanv(baseB, 1, &meanB, len)

                var negMeanA = -meanA, negMeanB = -meanB
                vDSP_vsadd(baseA, 1, &negMeanA, &scratch.centeredA, 1, len)
                vDSP_vsadd(baseB, 1, &negMeanB, &scratch.centeredB, 1, len)

                var sqA: Float = 0, sqB: Float = 0, dot: Float = 0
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
        prevDS: [UInt8],
        curDS: [UInt8],
        width: Int,
        safeTop2: Int,
        safeH2: Int,
        shiftY: Int,
        columnCount: Int,
        colWidth: Int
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
                    if idx >= 8, let zncc = vectorZNCCScratch(count: idx, minStdDev: 2.5) {
                        colScores.append(zncc)
                    }
                }
            }
        }
        guard !colScores.isEmpty else { return -1 }
        colScores.sort(by: >)
        let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
        let topMean = colScores.prefix(keep).reduce(0, +) / Double(keep)
        let allMean = colScores.reduce(0, +) / Double(colScores.count)
        return 0.85 * topMean + 0.15 * allMean
    }

    private nonisolated func multiColumnZNCCFullRes(
        prevSamples: [UInt8],
        curSamples: [UInt8],
        activeWidth: Int,
        safeTop: Int,
        safeHeight: Int,
        deltaY: Int
    ) -> Double {
        let overlapH = safeHeight - abs(deltaY)
        guard overlapH >= 16 else { return -1 }
        let pRowStart = safeTop + (deltaY >= 0 ? deltaY : 0)
        let cRowStart = safeTop + (deltaY >= 0 ? 0 : -deltaY)

        let columnCount = 5
        let samplesPerCol = 3
        let maxSamples = overlapH * samplesPerCol
        scratch.ensureFloatCapacity(maxSamples)

        var colScores: [Double] = []
        colScores.reserveCapacity(columnCount)

        prevSamples.withUnsafeBufferPointer { prevPtr in
            curSamples.withUnsafeBufferPointer { curPtr in
                guard let prevBasePtr = prevPtr.baseAddress, let curBasePtr = curPtr.baseAddress else { return }
                for col in 0..<columnCount {
                    let colOffset = col * 12
                    var idx = 0
                    for y in 0..<overlapH {
                        let pRow = prevBasePtr.advanced(by: (pRowStart + y) * Self.fullResCols + colOffset)
                        let cRow = curBasePtr.advanced(by: (cRowStart + y) * Self.fullResCols + colOffset)
                        var s = 0
                        while s < 12 {
                            scratch.vecA[idx] = Float(pRow[s])
                            scratch.vecB[idx] = Float(cRow[s])
                            idx += 1
                            s += 4
                        }
                    }
                    if idx >= 8, let zncc = vectorZNCCScratch(count: idx, minStdDev: 2.5) {
                        colScores.append(zncc)
                    }
                }
            }
        }
        let minTexturedCols = activeWidth >= 200 ? 2 : 1
        guard colScores.count >= minTexturedCols else { return -1 }
        colScores.sort(by: >)
        let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
        let topMean = colScores.prefix(keep).reduce(0, +) / Double(keep)
        let allMean = colScores.reduce(0, +) / Double(colScores.count)
        return 0.85 * topMean + 0.15 * allMean
    }

    private nonisolated func vectorZNCCScratch(count: Int, minStdDev: Double) -> Double? {
        let n = vDSP_Length(count)
        guard n >= 8 else { return nil }
        var meanA: Float = 0, meanB: Float = 0
        vDSP_meanv(scratch.vecA, 1, &meanA, n)
        vDSP_meanv(scratch.vecB, 1, &meanB, n)

        var negA = -meanA, negB = -meanB
        vDSP_vsadd(scratch.vecA, 1, &negA, &scratch.centeredA, 1, n)
        vDSP_vsadd(scratch.vecB, 1, &negB, &scratch.centeredB, 1, n)

        var sqA: Float = 0, sqB: Float = 0, dot: Float = 0
        vDSP_svesq(scratch.centeredA, 1, &sqA, n)
        vDSP_svesq(scratch.centeredB, 1, &sqB, n)
        let stdA = sqrt(Double(sqA) / Double(count))
        let stdB = sqrt(Double(sqB) / Double(count))
        guard stdA >= minStdDev, stdB >= minStdDev else { return nil }

        vDSP_dotpr(scratch.centeredA, 1, scratch.centeredB, 1, &dot, n)
        return Double(dot) / sqrt(Double(sqA) * Double(sqB))
    }

    // MARK: - Translucent Liquid Glass Header/Footer Gate & Pixel MAD

    private nonisolated func computeAlignedRowMADs(
        prevSamples: [UInt8],
        curSamples: [UInt8],
        safeTop: Int,
        safeBottom: Int,
        deltaY: Int,
        out: inout [(curRow: Int, mad: Double)]
    ) {
        out.removeAll(keepingCapacity: true)
        let safeH = safeBottom - safeTop
        let overlap = safeH - abs(deltaY)
        guard overlap > 0 else { return }
        let pRowStart = safeTop + (deltaY >= 0 ? deltaY : 0)
        let cRowStart = safeTop + (deltaY >= 0 ? 0 : -deltaY)

        prevSamples.withUnsafeBufferPointer { prevPtr in
            curSamples.withUnsafeBufferPointer { curPtr in
                guard let pBasePtr = prevPtr.baseAddress, let cBasePtr = curPtr.baseAddress else { return }
                for rowOffset in 0..<overlap {
                    let pRow = pBasePtr.advanced(by: (pRowStart + rowOffset) * Self.fullResCols)
                    let cRow = cBasePtr.advanced(by: (cRowStart + rowOffset) * Self.fullResCols)
                    var count = 0
                    var c = 0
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
        let idx25 = min(sorted.count - 1, Int(Double(sorted.count) * 0.25))
        let idx60 = min(sorted.count - 1, Int(Double(sorted.count) * 0.60))
        let idx85 = min(sorted.count - 1, Int(Double(sorted.count) * 0.85))
        return (sorted[idx25], sorted[idx60], sorted[idx85])
    }

    private nonisolated func updateTranslucentPersistenceGate(
        alignedResiduals: [(curRow: Int, mad: Double)],
        safeTop: Int,
        safeBottom: Int,
        height: Int,
        prevPersistentTop: Int,
        prevPersistentBottom: Int,
        topStreak: Int,
        bottomStreak: Int
    ) -> (top: Int, bottom: Int, nextTopStreak: Int, nextBottomStreak: Int) {
        guard !alignedResiduals.isEmpty else {
            return (max(safeTop, prevPersistentTop), min(safeBottom, prevPersistentBottom), 0, 0)
        }
        let maxGlassMargin = Int(Double(height) * 0.35)
        let threshold = 3.0
        let maxAllowedGap = 24

        var topElevated = 0
        var topGap = 0
        for (idx, entry) in alignedResiduals.prefix(maxGlassMargin).enumerated() {
            if entry.mad > threshold {
                topElevated = idx + 1
                topGap = 0
            } else {
                topGap += 1
                if topElevated > 0 && topGap > maxAllowedGap { break }
            }
        }

        var bottomElevated = 0
        var bottomGap = 0
        for (idx, entry) in alignedResiduals.suffix(maxGlassMargin).reversed().enumerated() {
            if entry.mad > threshold {
                bottomElevated = idx + 1
                bottomGap = 0
            } else {
                bottomGap += 1
                if bottomElevated > 0 && bottomGap > maxAllowedGap { break }
            }
        }

        let nextTopStreak = topElevated >= 12 ? topStreak + 1 : 0
        let nextBottomStreak = bottomElevated >= 12 ? bottomStreak + 1 : 0

        var outTop = max(safeTop, prevPersistentTop)
        var outBottom = min(safeBottom, prevPersistentBottom)

        if nextTopStreak >= 2 {
            outTop = min(maxGlassMargin, max(outTop, safeTop + topElevated))
        }
        if nextBottomStreak >= 2 {
            outBottom = max(height - maxGlassMargin, min(outBottom, safeBottom - bottomElevated))
        }
        if outBottom - outTop < 32 {
            outTop = max(safeTop, prevPersistentTop)
            outBottom = min(safeBottom, prevPersistentBottom)
        }
        return (outTop, outBottom, nextTopStreak, nextBottomStreak)
    }
}
