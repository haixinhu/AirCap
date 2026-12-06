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

    public init(
        scale: Double = 2.0,
        horizontalInsetPoints: Double = 14.0,
        minConfidence: Double = 0.72,
        minTextureStdDev: Double = 4.5,
        seamFeatherRows: Int = 3,
        spillThresholdPixels: Int = 8192,
        maxOutputHeightPixels: Int = 32768
    ) {
        self.scale = max(1.0, scale)
        self.horizontalInsetPoints = max(0.0, horizontalInsetPoints)
        self.minConfidence = min(0.99, max(0.3, minConfidence))
        self.minTextureStdDev = max(0.5, minTextureStdDev)
        self.seamFeatherRows = max(0, min(8, seamFeatherRows))
        self.spillThresholdPixels = max(512, spillThresholdPixels)
        self.maxOutputHeightPixels = max(2048, maxOutputHeightPixels)
    }
}

public enum ScrollingStitchStatus: Sendable, Equatable {
    case initialized
    case appended(deltaY: Int, confidence: Double, totalHeight: Int)
    case stationary
    case rolledBack(deltaY: Int)
    case tooFast(confidence: Double)
    case lowTexture
    case heightLimitReached(totalHeight: Int)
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

    public init(
        status: ScrollingStitchStatus,
        totalHeight: Int,
        width: Int,
        confidence: Double,
        stripCount: Int,
        safeBand: ClosedRange<Int>,
        spilledToDisk: Bool,
        isPaused: Bool
    ) {
        self.status = status
        self.totalHeight = totalHeight
        self.width = width
        self.confidence = confidence
        self.stripCount = stripCount
        self.safeBand = safeBand
        self.spilledToDisk = spilledToDisk
        self.isPaused = isPaused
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
    private struct UndoCheckpoint {
        let prevRGBA: Data
        let prevLuma: [UInt8]
        let prevSafeTop: Int
        let prevSafeBottom: Int
        let prevPersistentTop: Int
        let prevPersistentBottom: Int
        let prevTopStreak: Int
        let prevBottomStreak: Int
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
        var referenceRGBA: Data?
        var referenceLuma: [UInt8] = []
        var safeTop: Int = 0
        var safeBottom: Int = 0
        var persistentSafeTop: Int = 0
        var persistentSafeBottom: Int = 0
        var topResidualStreak: Int = 0
        var bottomResidualStreak: Int = 0
        var pendingFooterRGBA: Data?
        var pendingFooterHeight: Int = 0
        var undoStack: [UndoCheckpoint] = []
        var lastConfidence: Double = 1.0
        var isPaused: Bool = false
    }

    public let config: ScrollingStitchConfig
    private let lock = OSAllocatedUnfairLock(initialState: SessionState())

    public init(config: ScrollingStitchConfig = ScrollingStitchConfig()) {
        self.config = config
    }

    deinit {
        cancel()
    }

    public nonisolated var stagingDirectoryURL: URL? {
        lock.withLock { $0.staging?.stagingDirectoryURL }
    }

    public nonisolated var hasSpilledToDisk: Bool {
        lock.withLock { $0.staging?.hasSpilledToDisk ?? false }
    }

    @discardableResult
    public nonisolated func append(image: CGImage) throws -> ScrollingStitchProgress {
        let w = image.width, h = image.height
        guard w >= 16, h >= 16 else { throw ScrollingStitchError.invalidImage }
        let rgba = try extractRGBA(from: image)
        return try processFrame(rgba: rgba, width: w, height: h)
    }

    @discardableResult
    public nonisolated func appendBGRA(
        _ bgraPointer: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) throws -> ScrollingStitchProgress {
        guard width >= 16, height >= 16, bytesPerRow >= width * 4 else {
            throw ScrollingStitchError.invalidImage
        }
        var rgba = Data(count: width * height * 4)
        let ok = rgba.withUnsafeMutableBytes { outRaw -> Bool in
            guard let dstBase = outRaw.baseAddress else { return false }
            var srcBuf = vImage_Buffer(
                data: UnsafeMutableRawPointer(mutating: bgraPointer),
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: bytesPerRow
            )
            var dstBuf = vImage_Buffer(
                data: dstBase,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: width * 4
            )
            let map: [UInt8] = [2, 1, 0, 3]
            return vImagePermuteChannels_ARGB8888(&srcBuf, &dstBuf, map, vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
        guard ok else { throw ScrollingStitchError.invalidImage }
        return try processFrame(rgba: rgba, width: width, height: height)
    }

    public nonisolated func undoLastSegment() -> ScrollingStitchProgress? {
        lock.withLock { state in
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
            state.referenceRGBA = checkpoint.prevRGBA
            state.referenceLuma = checkpoint.prevLuma
            state.safeTop = checkpoint.prevSafeTop
            state.safeBottom = checkpoint.prevSafeBottom
            state.persistentSafeTop = checkpoint.prevPersistentTop
            state.persistentSafeBottom = checkpoint.prevPersistentBottom
            state.topResidualStreak = checkpoint.prevTopStreak
            state.bottomResidualStreak = checkpoint.prevBottomStreak
            state.pendingFooterRGBA = checkpoint.prevPendingFooterRGBA
            state.pendingFooterHeight = checkpoint.prevPendingFooterHeight
            state.isPaused = false
            return makeProgress(state: state, status: .stationary, confidence: state.lastConfidence)
        }
    }

    public nonisolated func previewThumbnail() -> CGImage? {
        let staging = lock.withLock { $0.staging }
        return staging?.makeThumbnailImage()
    }

    public nonisolated func finalize() throws -> CGImage {
        let (staging, footerRGBA, footerHeight) = lock.withLock { state in
            (state.staging, state.pendingFooterRGBA, state.pendingFooterHeight)
        }
        guard let staging else { throw ScrollingStitchError.emptySession }
        defer { cancel() }
        return try staging.assembleImage(appendingFooter: footerRGBA, footerHeight: footerHeight)
    }

    public nonisolated func finalizeTiles(tileHeight: Int = 4096) throws -> [CGImage] {
        let (staging, footerRGBA, footerHeight) = lock.withLock { state in
            (state.staging, state.pendingFooterRGBA, state.pendingFooterHeight)
        }
        guard let staging else { throw ScrollingStitchError.emptySession }
        defer { cancel() }
        return try staging.assembleTiles(tileHeight: tileHeight, appendingFooter: footerRGBA, footerHeight: footerHeight)
    }

    public nonisolated func cancel() {
        let staging: StripDiskStagingBuffer? = lock.withLock { state in
            let s = state.staging
            state.staging = nil
            state.referenceRGBA = nil
            state.referenceLuma.removeAll()
            state.pendingFooterRGBA = nil
            state.pendingFooterHeight = 0
            state.undoStack.removeAll()
            state.width = 0
            state.height = 0
            state.isPaused = false
            return s
        }
        staging?.purge()
    }

    // MARK: - Core Frame Processing

    private nonisolated func processFrame(rgba: Data, width: Int, height: Int) throws -> ScrollingStitchProgress {
        let luma = try extractLuma(fromRGBA: rgba, width: width, height: height)

        let snapshot: (
            isFirst: Bool,
            prevRGBA: Data?,
            prevLuma: [UInt8],
            safeTop: Int,
            safeBottom: Int,
            persistentTop: Int,
            persistentBottom: Int,
            topStreak: Int,
            bottomStreak: Int,
            staging: StripDiskStagingBuffer?
        ) = try lock.withLock { state in
            if state.staging == nil {
                let buf = StripDiskStagingBuffer(
                    width: width,
                    spillThresholdPixels: config.spillThresholdPixels
                )
                try buf.appendStrip(rgbaPixels: rgba, height: height)
                state.width = width
                state.height = height
                state.staging = buf
                state.referenceRGBA = rgba
                state.referenceLuma = luma
                state.safeTop = 0
                state.safeBottom = height
                state.persistentSafeTop = 0
                state.persistentSafeBottom = height
                state.lastConfidence = 1.0
                state.isPaused = false
                return (true, nil, [], 0, height, 0, height, 0, 0, buf)
            }
            guard state.width == width, state.height == height, let prevRGBA = state.referenceRGBA else {
                throw ScrollingStitchError.dimensionMismatch
            }
            return (
                false,
                prevRGBA,
                state.referenceLuma,
                state.safeTop,
                state.safeBottom,
                state.persistentSafeTop,
                state.persistentSafeBottom,
                state.topResidualStreak,
                state.bottomResidualStreak,
                state.staging
            )
        }

        if snapshot.isFirst {
            return lock.withLock { makeProgress(state: $0, status: .initialized, confidence: 1.0) }
        }

        guard let prevRGBA = snapshot.prevRGBA, let staging = snapshot.staging else {
            throw ScrollingStitchError.emptySession
        }

        let totalWithPending = staging.totalHeight + lock.withLock { $0.pendingFooterHeight }
        if totalWithPending >= config.maxOutputHeightPixels {
            return lock.withLock {
                makeProgress(state: $0, status: .heightLimitReached(totalHeight: totalWithPending), confidence: $0.lastConfidence)
            }
        }

        let insetX = min(Int((config.horizontalInsetPoints * config.scale).rounded()), width / 10)
        let activeWidth = max(8, width - insetX * 2)

        // 1. Row MAD between previous reference and current frame to strip opaque static headers/footers & detect stationary
        let rowMADs = computeRowMADs(prev: snapshot.prevLuma, cur: luma, width: width, height: height, insetX: insetX, activeWidth: activeWidth)
        let changedRows = rowMADs.reduce(into: 0) { if $1 > 2.5 { $0 += 1 } }
        let sortedMADs = rowMADs.sorted()
        let p90MAD = sortedMADs[min(sortedMADs.count - 1, Int(Double(sortedMADs.count) * 0.90))]
        if changedRows < max(4, height / 35) || p90MAD <= 2.0 {
            return lock.withLock {
                $0.isPaused = false
                return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
            }
        }

        let (opaqueTop, opaqueBottom) = detectOpaqueSafeBand(rowMADs: rowMADs, luma: luma, width: width, insetX: insetX, activeWidth: activeWidth, height: height)
        let candidateTop = max(snapshot.persistentTop, opaqueTop)
        let candidateBottom = min(snapshot.persistentBottom, opaqueBottom)
        let safeHeight = candidateBottom - candidateTop
        guard safeHeight >= 32 else {
            return lock.withLock {
                $0.isPaused = true
                return makeProgress(state: $0, status: .tooFast(confidence: 0), confidence: 0)
            }
        }

        // 2. Low-texture energy gate
        let safeStdDev = computeLumaStdDev(luma: luma, width: width, insetX: insetX, activeWidth: activeWidth, yStart: candidateTop, yEnd: candidateBottom)
        if safeStdDev < config.minTextureStdDev {
            return lock.withLock {
                makeProgress(state: $0, status: .lowTexture, confidence: $0.lastConfidence)
            }
        }

        // 3. Coarse-to-fine multi-column registration (Accelerate vImage + vDSP)
        let registration = registerVerticalShift(
            prev: snapshot.prevLuma,
            cur: luma,
            width: width,
            height: height,
            insetX: insetX,
            activeWidth: activeWidth,
            safeTop: candidateTop,
            safeBottom: candidateBottom
        )

        if registration.confidence < config.minConfidence {
            return lock.withLock {
                $0.lastConfidence = registration.confidence
                $0.isPaused = true
                return makeProgress(state: $0, status: .tooFast(confidence: registration.confidence), confidence: registration.confidence)
            }
        }

        if registration.deltaY < -2 {
            return lock.withLock {
                $0.lastConfidence = registration.confidence
                $0.isPaused = true
                return makeProgress(state: $0, status: .rolledBack(deltaY: registration.deltaY), confidence: registration.confidence)
            }
        }

        if abs(registration.deltaY) <= 2 {
            return lock.withLock {
                $0.lastConfidence = registration.confidence
                $0.isPaused = false
                return makeProgress(state: $0, status: .stationary, confidence: registration.confidence)
            }
        }

        let maxAllowedStep = Int(Double(safeHeight) * 0.78)
        if registration.deltaY > maxAllowedStep {
            return lock.withLock {
                $0.lastConfidence = registration.confidence
                $0.isPaused = true
                return makeProgress(state: $0, status: .tooFast(confidence: registration.confidence), confidence: registration.confidence)
            }
        }

        // 4. Aligned residual + 2-frame temporal persistence gate to strip translucent Liquid Glass bars
        let alignedResiduals = computeAlignedRowMADs(
            prev: snapshot.prevLuma,
            cur: luma,
            width: width,
            insetX: insetX,
            activeWidth: activeWidth,
            safeTop: candidateTop,
            safeBottom: candidateBottom,
            deltaY: registration.deltaY
        )
        let (refinedTop, refinedBottom, nextTopStreak, nextBottomStreak) = updateTranslucentPersistenceGate(
            alignedResiduals: alignedResiduals,
            safeTop: candidateTop,
            safeBottom: candidateBottom,
            height: height,
            prevPersistentTop: snapshot.persistentTop,
            prevPersistentBottom: snapshot.persistentBottom,
            topStreak: snapshot.topStreak,
            bottomStreak: snapshot.bottomStreak
        )

        let effectiveSafeHeight = refinedBottom - refinedTop
        let deltaY = min(registration.deltaY, effectiveSafeHeight)
        guard deltaY > 2 else {
            return lock.withLock {
                $0.isPaused = false
                return makeProgress(state: $0, status: .stationary, confidence: registration.confidence)
            }
        }

        // 5. Commit new strip & update staging buffer
        let bytesPerRow = width * 4
        return try lock.withLock { state in
            let prevPendingH = state.pendingFooterHeight
            let prevPendingData = state.pendingFooterRGBA
            let newFooterHeight = max(0, height - refinedBottom)
            let newFooterData: Data? = newFooterHeight > 0
                ? Data(rgba[(refinedBottom * bytesPerRow)..<(height * bytesPerRow)])
                : nil

            // Trim newly discovered sticky footer rows from the tail before appending dynamic content
            var trimmedFooterData: Data?
            var trimmedFooterCount = 0
            if newFooterHeight > prevPendingH {
                let extraTrim = newFooterHeight - prevPendingH
                if extraTrim < staging.totalHeight {
                    trimmedFooterData = try staging.trimBottomRows(extraTrim)
                    trimmedFooterCount = extraTrim
                }
            }

            // Feather seam over up to seamFeatherRows using the corresponding overlapping rows from cur
            let featherRows = min(config.seamFeatherRows, max(0, deltaY / 2))
            let overlapStartRowInCur = refinedBottom - deltaY - featherRows
            var originalTailRows: Data?
            var blendedTailCount = 0
            if featherRows > 0 && overlapStartRowInCur >= refinedTop {
                let overlapSlice = Data(rgba[(overlapStartRowInCur * bytesPerRow)..<((overlapStartRowInCur + featherRows) * bytesPerRow)])
                originalTailRows = try staging.blendTailRows(with: overlapSlice, rowCount: featherRows)
                if originalTailRows != nil {
                    blendedTailCount = featherRows
                }
            }

            let checkpoint = UndoCheckpoint(
                prevRGBA: prevRGBA,
                prevLuma: snapshot.prevLuma,
                prevSafeTop: state.safeTop,
                prevSafeBottom: state.safeBottom,
                prevPersistentTop: state.persistentSafeTop,
                prevPersistentBottom: state.persistentSafeBottom,
                prevTopStreak: state.topResidualStreak,
                prevBottomStreak: state.bottomResidualStreak,
                prevPendingFooterRGBA: prevPendingData,
                prevPendingFooterHeight: prevPendingH,
                trimmedFooterRows: trimmedFooterData,
                trimmedFooterCount: trimmedFooterCount,
                originalTailRows: originalTailRows,
                blendedTailCount: blendedTailCount
            )

            let appendStartRow = refinedBottom - deltaY
            let newStripData = Data(rgba[(appendStartRow * bytesPerRow)..<(refinedBottom * bytesPerRow)])
            let clampedAppendRows = min(deltaY, max(0, config.maxOutputHeightPixels - staging.totalHeight - newFooterHeight))
            if clampedAppendRows <= 0 {
                return makeProgress(state: state, status: .heightLimitReached(totalHeight: staging.totalHeight + prevPendingH), confidence: registration.confidence)
            }
            let finalStripData = clampedAppendRows == deltaY
                ? newStripData
                : Data(newStripData.prefix(clampedAppendRows * bytesPerRow))
            try staging.appendStrip(rgbaPixels: finalStripData, height: clampedAppendRows)

            state.undoStack.append(checkpoint)
            state.referenceRGBA = rgba
            state.referenceLuma = luma
            state.safeTop = refinedTop
            state.safeBottom = refinedBottom
            state.persistentSafeTop = refinedTop
            state.persistentSafeBottom = refinedBottom
            state.topResidualStreak = nextTopStreak
            state.bottomResidualStreak = nextBottomStreak
            state.pendingFooterRGBA = newFooterData
            state.pendingFooterHeight = newFooterHeight
            state.lastConfidence = registration.confidence
            state.isPaused = false

            let reportedHeight = staging.totalHeight + newFooterHeight
            return makeProgress(
                state: state,
                status: .appended(deltaY: clampedAppendRows, confidence: registration.confidence, totalHeight: reportedHeight),
                confidence: registration.confidence
            )
        }
    }

    private nonisolated func makeProgress(state: SessionState, status: ScrollingStitchStatus, confidence: Double) -> ScrollingStitchProgress {
        let total = (state.staging?.totalHeight ?? 0) + state.pendingFooterHeight
        let upper = max(state.safeTop, state.safeBottom - 1)
        return ScrollingStitchProgress(
            status: status,
            totalHeight: total,
            width: state.width,
            confidence: confidence,
            stripCount: state.staging?.stripCount ?? 0,
            safeBand: state.safeTop...upper,
            spilledToDisk: state.staging?.hasSpilledToDisk ?? false,
            isPaused: state.isPaused
        )
    }

    // MARK: - Accelerate Pixel Extraction & Registration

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

    private nonisolated func extractLuma(fromRGBA rgba: Data, width: Int, height: Int) throws -> [UInt8] {
        var luma = [UInt8](repeating: 0, count: width * height)
        let err: vImage_Error = rgba.withUnsafeBytes { srcRaw in
            luma.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else {
                    return kvImageMemoryAllocationError
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width * 4
                )
                var dstBuf = vImage_Buffer(
                    data: dstBase,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width
                )
                let matrix: [Int16] = [54, 183, 18, 0] // BT.709 RGB->Y over 256
                return vImageMatrixMultiply_ARGB8888ToPlanar8(&srcBuf, &dstBuf, matrix, 256, nil, 0, vImage_Flags(kvImageNoFlags))
            }
        }
        guard err == kvImageNoError else { throw ScrollingStitchError.invalidImage }
        return luma
    }

    private nonisolated func computeRowMADs(
        prev: [UInt8],
        cur: [UInt8],
        width: Int,
        height: Int,
        insetX: Int,
        activeWidth: Int
    ) -> [Double] {
        let sampleCount = min(32, max(8, activeWidth / 12))
        let stepX = max(1, activeWidth / sampleCount)
        var rowMADs = [Double](repeating: 0, count: height)
        var rowSamples = [Int](repeating: 0, count: sampleCount)

        for y in 0..<height {
            let rowBase = y * width + insetX
            var count = 0
            var x = 0
            while x < activeWidth && count < sampleCount {
                let idx = rowBase + x
                rowSamples[count] = abs(Int(prev[idx]) - Int(cur[idx]))
                count += 1
                x += stepX
            }
            if count > 0 {
                rowSamples[0..<count].sort()
                rowMADs[y] = Double(rowSamples[count / 2])
            }
        }
        return rowMADs
    }

    private nonisolated func detectOpaqueSafeBand(
        rowMADs: [Double],
        luma: [UInt8],
        width: Int,
        insetX: Int,
        activeWidth: Int,
        height: Int
    ) -> (top: Int, bottom: Int) {
        let maxTrim = Int(Double(height) * 0.35)
        var top = 0
        while top < maxTrim && rowMADs[top] <= 2.5 {
            top += 1
        }
        // Only treat as a real header if >= 6 rows AND the band has real chrome texture (not uniform page whitespace)
        if top < 6 || computeLumaStdDev(luma: luma, width: width, insetX: insetX, activeWidth: activeWidth, yStart: 0, yEnd: top) < 3.0 {
            top = 0
        }

        var bottom = height
        while bottom > height - maxTrim && rowMADs[bottom - 1] <= 2.5 {
            bottom -= 1
        }
        if height - bottom < 6 || computeLumaStdDev(luma: luma, width: width, insetX: insetX, activeWidth: activeWidth, yStart: bottom, yEnd: height) < 3.0 {
            bottom = height
        }
        return (top, bottom)
    }

    private nonisolated func computeLumaStdDev(
        luma: [UInt8],
        width: Int,
        insetX: Int,
        activeWidth: Int,
        yStart: Int,
        yEnd: Int
    ) -> Double {
        let stepY = max(1, (yEnd - yStart) / 48)
        let stepX = max(1, activeWidth / 48)
        var samples: [Float] = []
        samples.reserveCapacity(48 * 48)
        var y = yStart
        while y < yEnd {
            let base = y * width + insetX
            var x = 0
            while x < activeWidth {
                samples.append(Float(luma[base + x]))
                x += stepX
            }
            y += stepY
        }
        guard !samples.isEmpty else { return 0 }
        var mean: Float = 0
        vDSP_meanv(samples, 1, &mean, vDSP_Length(samples.count))
        var negMean = -mean
        var centered = [Float](repeating: 0, count: samples.count)
        vDSP_vsadd(samples, 1, &negMean, &centered, 1, vDSP_Length(samples.count))
        var sumSq: Float = 0
        vDSP_svesq(centered, 1, &sumSq, vDSP_Length(centered.count))
        return sqrt(Double(sumSq) / Double(samples.count))
    }

    private nonisolated func registerVerticalShift(
        prev: [UInt8],
        cur: [UInt8],
        width: Int,
        height: Int,
        insetX: Int,
        activeWidth: Int,
        safeTop: Int,
        safeBottom: Int
    ) -> (deltaY: Int, confidence: Double) {
        let safeH = safeBottom - safeTop
        // 3-level pyramid: 4x coarse 1D gradient projection -> 2x multi-column ZNCC -> 1:1 fine refinement
        let ds4W = max(16, activeWidth / 4)
        let ds4H = max(16, safeH / 4)
        let ds2W = max(16, activeWidth / 2)
        let ds2H = max(16, safeH / 2)

        guard let prev4 = downsampleLumaBand(prev, fullWidth: width, insetX: insetX, activeWidth: activeWidth, yStart: safeTop, yEnd: safeBottom, dstW: ds4W, dstH: ds4H),
              let cur4 = downsampleLumaBand(cur, fullWidth: width, insetX: insetX, activeWidth: activeWidth, yStart: safeTop, yEnd: safeBottom, dstW: ds4W, dstH: ds4H),
              let prevDS = downsampleLumaBand(prev, fullWidth: width, insetX: insetX, activeWidth: activeWidth, yStart: safeTop, yEnd: safeBottom, dstW: ds2W, dstH: ds2H),
              let curDS = downsampleLumaBand(cur, fullWidth: width, insetX: insetX, activeWidth: activeWidth, yStart: safeTop, yEnd: safeBottom, dstW: ds2W, dstH: ds2H) else {
            return (0, 0)
        }

        let columnCount = 5
        let col4Width = max(3, ds4W / columnCount)
        let prevColEnergies = (0..<columnCount).map { col in
            columnGradientProjection(prev4, width: ds4W, height: ds4H, xStart: col * col4Width, colWidth: min(col4Width, ds4W - col * col4Width))
        }
        let curColEnergies = (0..<columnCount).map { col in
            columnGradientProjection(cur4, width: ds4W, height: ds4H, xStart: col * col4Width, colWidth: min(col4Width, ds4W - col * col4Width))
        }

        let maxDown4 = max(4, Int(Double(ds4H) * 0.78))
        let maxUp4 = max(4, Int(Double(ds4H) * 0.30))
        let minOverlap4 = max(6, ds4H / 5)

        var coarseScores: [(shift4: Int, score: Double)] = []
        coarseScores.reserveCapacity(maxDown4 + maxUp4 + 1)

        for shift in (-maxUp4)...maxDown4 {
            let overlapLen = ds4H - abs(shift)
            guard overlapLen >= minOverlap4 else { continue }
            let pStart = shift >= 0 ? shift : 0
            let cStart = shift >= 0 ? 0 : -shift
            var colVotes: [Double] = []
            colVotes.reserveCapacity(columnCount)
            for col in 0..<columnCount {
                if let ncc = normalizedCorrelation1D(prevColEnergies[col], startA: pStart, curColEnergies[col], startB: cStart, length: overlapLen) {
                    colVotes.append(ncc)
                }
            }
            if !colVotes.isEmpty {
                colVotes.sort(by: >)
                let keep = max(1, Int(ceil(Double(colVotes.count) * 0.6)))
                coarseScores.append((shift, colVotes.prefix(keep).reduce(0, +) / Double(keep)))
            }
        }

        // Deduplicate 4x peaks -> verify Top-5 clusters on 2x band
        var distinctPeaks4: [Int] = []
        for candidate in coarseScores.sorted(by: { $0.score > $1.score }) {
            if !distinctPeaks4.contains(where: { abs($0 - candidate.shift4) <= 2 }) {
                distinctPeaks4.append(candidate.shift4)
                if distinctPeaks4.count == 5 { break }
            }
        }

        let col2Width = max(4, ds2W / columnCount)
        var bestCoarse: (shiftDS: Int, score: Double)?
        for shift4 in distinctPeaks4 {
            let center2 = shift4 * 2
            for shift2 in (center2 - 1)...(center2 + 1) {
                let overlap2 = ds2H - abs(shift2)
                guard overlap2 >= max(8, ds2H / 5) else { continue }
                let znccScore = multiColumnZNCC2D(
                    prevDS: prevDS,
                    curDS: curDS,
                    width: ds2W,
                    height: ds2H,
                    shiftY: shift2,
                    columnCount: columnCount,
                    colWidth: col2Width
                )
                if bestCoarse == nil || znccScore > bestCoarse!.score {
                    bestCoarse = (shift2, znccScore)
                }
            }
        }

        guard let bestCoarse else {
            return (0, 0)
        }

        // 1:1 full-resolution fine search over +/- 4 px
        let centerFull = bestCoarse.shiftDS * 2
        var bestFullShift = centerFull
        var bestFullScore = -1.0
        for delta in (centerFull - 4)...(centerFull + 4) {
            let overlap = safeH - abs(delta)
            guard overlap >= max(16, safeH / 5) else { continue }
            let score = multiColumnZNCCFullRes(
                prev: prev,
                cur: cur,
                fullWidth: width,
                insetX: insetX,
                activeWidth: activeWidth,
                safeTop: safeTop,
                safeHeight: safeH,
                deltaY: delta
            )
            if score > bestFullScore {
                bestFullScore = score
                bestFullShift = delta
            }
        }

        return (bestFullShift, max(0, min(1, bestFullScore)))
    }

    private nonisolated func downsampleLumaBand(
        _ luma: [UInt8],
        fullWidth: Int,
        insetX: Int,
        activeWidth: Int,
        yStart: Int,
        yEnd: Int,
        dstW: Int,
        dstH: Int
    ) -> [UInt8]? {
        let bandH = yEnd - yStart
        guard bandH > 0, activeWidth > 0 else { return nil }
        var dst = [UInt8](repeating: 0, count: dstW * dstH)
        let err: vImage_Error = luma.withUnsafeBufferPointer { srcPtr in
            dst.withUnsafeMutableBufferPointer { dstPtr in
                guard let srcBase = srcPtr.baseAddress, let dstBase = dstPtr.baseAddress else {
                    return kvImageMemoryAllocationError
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase.advanced(by: yStart * fullWidth + insetX)),
                    height: vImagePixelCount(bandH),
                    width: vImagePixelCount(activeWidth),
                    rowBytes: fullWidth
                )
                var dstBuf = vImage_Buffer(
                    data: dstBase,
                    height: vImagePixelCount(dstH),
                    width: vImagePixelCount(dstW),
                    rowBytes: dstW
                )
                return vImageScale_Planar8(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        return err == kvImageNoError ? dst : nil
    }

    private nonisolated func columnGradientProjection(
        _ luma: [UInt8],
        width: Int,
        height: Int,
        xStart: Int,
        colWidth: Int
    ) -> [Float] {
        var energy = [Float](repeating: 0, count: height)
        let xEnd = min(width - 1, xStart + colWidth)
        let xBegin = max(1, xStart)
        guard xEnd > xBegin else { return energy }
        for y in 1..<(height - 1) {
            let row = y * width
            let prevRow = (y - 1) * width
            let nextRow = (y + 1) * width
            var sum = 0
            for x in xBegin..<xEnd {
                let gx = abs(Int(luma[row + x + 1]) - Int(luma[row + x - 1]))
                let gy = abs(Int(luma[nextRow + x]) - Int(luma[prevRow + x]))
                sum += gx + gy
            }
            energy[y] = Float(sum) / Float(xEnd - xBegin)
        }
        return energy
    }

    private nonisolated func normalizedCorrelation1D(
        _ a: [Float],
        startA: Int,
        _ b: [Float],
        startB: Int,
        length: Int
    ) -> Double? {
        guard length > 4 else { return nil }
        return a.withUnsafeBufferPointer { ptrA in
            b.withUnsafeBufferPointer { ptrB in
                guard let baseA = ptrA.baseAddress?.advanced(by: startA),
                      let baseB = ptrB.baseAddress?.advanced(by: startB) else { return nil }
                var meanA: Float = 0, meanB: Float = 0
                vDSP_meanv(baseA, 1, &meanA, vDSP_Length(length))
                vDSP_meanv(baseB, 1, &meanB, vDSP_Length(length))

                var centeredA = [Float](repeating: 0, count: length)
                var centeredB = [Float](repeating: 0, count: length)
                var negMeanA = -meanA, negMeanB = -meanB
                vDSP_vsadd(baseA, 1, &negMeanA, &centeredA, 1, vDSP_Length(length))
                vDSP_vsadd(baseB, 1, &negMeanB, &centeredB, 1, vDSP_Length(length))

                var sqA: Float = 0, sqB: Float = 0, dot: Float = 0
                vDSP_svesq(centeredA, 1, &sqA, vDSP_Length(length))
                vDSP_svesq(centeredB, 1, &sqB, vDSP_Length(length))
                let denom = sqrt(Double(sqA) * Double(sqB))
                guard denom > 1e-3 else { return nil }
                vDSP_dotpr(centeredA, 1, centeredB, 1, &dot, vDSP_Length(length))
                return Double(dot) / denom
            }
        }
    }

    private nonisolated func multiColumnZNCC2D(
        prevDS: [UInt8],
        curDS: [UInt8],
        width: Int,
        height: Int,
        shiftY: Int,
        columnCount: Int,
        colWidth: Int
    ) -> Double {
        let overlapH = height - abs(shiftY)
        guard overlapH >= 8 else { return -1 }
        let pRowStart = shiftY >= 0 ? shiftY : 0
        let cRowStart = shiftY >= 0 ? 0 : -shiftY

        var colScores: [Double] = []
        colScores.reserveCapacity(columnCount)
        let strideX = max(2, colWidth / 10)
        let strideY = overlapH > 260 ? 2 : 1
        let sampledCols = (colWidth + strideX - 1) / strideX
        let sampledRows = (overlapH + strideY - 1) / strideY
        let n = sampledRows * sampledCols
        var vecA = [Float](repeating: 0, count: n)
        var vecB = [Float](repeating: 0, count: n)

        for col in 0..<columnCount {
            let x0 = col * colWidth
            let cw = min(colWidth, width - x0)
            guard cw >= 2 else { continue }
            var idx = 0
            var y = 0
            while y < overlapH {
                let pBase = (pRowStart + y) * width + x0
                let cBase = (cRowStart + y) * width + x0
                var x = 0
                while x < cw && idx < n {
                    vecA[idx] = Float(prevDS[pBase + x])
                    vecB[idx] = Float(curDS[cBase + x])
                    idx += 1
                    x += strideX
                }
                y += strideY
            }
            if idx >= 8, let zncc = vectorZNCC(vecA, vecB, count: idx, minStdDev: 2.5) {
                colScores.append(zncc)
            }
        }
        guard !colScores.isEmpty else { return -1 }
        colScores.sort(by: >)
        let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
        return colScores.prefix(keep).reduce(0, +) / Double(keep)
    }

    private nonisolated func multiColumnZNCCFullRes(
        prev: [UInt8],
        cur: [UInt8],
        fullWidth: Int,
        insetX: Int,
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
        let colStepX = max(12, activeWidth / 12)
        let rowStepY = 1
        let colBandW = max(4, activeWidth / columnCount)
        let maxSamples = overlapH * ((colBandW + colStepX - 1) / colStepX + 1)

        var colScores: [Double] = []
        colScores.reserveCapacity(columnCount)
        var vecA = [Float](repeating: 0, count: maxSamples)
        var vecB = [Float](repeating: 0, count: maxSamples)

        for col in 0..<columnCount {
            let xStart = insetX + col * colBandW
            let xEnd = min(insetX + activeWidth, xStart + colBandW)
            var idx = 0
            var y = 0
            while y < overlapH {
                let pBase = (pRowStart + y) * fullWidth
                let cBase = (cRowStart + y) * fullWidth
                var x = xStart
                while x < xEnd && idx < maxSamples {
                    vecA[idx] = Float(prev[pBase + x])
                    vecB[idx] = Float(cur[cBase + x])
                    idx += 1
                    x += colStepX
                }
                y += rowStepY
            }
            if idx >= 8, let zncc = vectorZNCC(vecA, vecB, count: idx, minStdDev: 2.5) {
                colScores.append(zncc)
            }
        }
        guard !colScores.isEmpty else { return -1 }
        colScores.sort(by: >)
        let keep = max(1, Int(ceil(Double(colScores.count) * 0.6)))
        return colScores.prefix(keep).reduce(0, +) / Double(keep)
    }

    private nonisolated func vectorZNCC(_ a: [Float], _ b: [Float], count: Int, minStdDev: Double) -> Double? {
        let n = vDSP_Length(count)
        guard n >= 8 else { return nil }
        var meanA: Float = 0, meanB: Float = 0
        vDSP_meanv(a, 1, &meanA, n)
        vDSP_meanv(b, 1, &meanB, n)

        var negA = -meanA, negB = -meanB
        var centeredA = [Float](repeating: 0, count: count)
        var centeredB = [Float](repeating: 0, count: count)
        vDSP_vsadd(a, 1, &negA, &centeredA, 1, n)
        vDSP_vsadd(b, 1, &negB, &centeredB, 1, n)

        var sqA: Float = 0, sqB: Float = 0, dot: Float = 0
        vDSP_svesq(centeredA, 1, &sqA, n)
        vDSP_svesq(centeredB, 1, &sqB, n)
        let stdA = sqrt(Double(sqA) / Double(count))
        let stdB = sqrt(Double(sqB) / Double(count))
        guard stdA >= minStdDev, stdB >= minStdDev else { return nil }

        vDSP_dotpr(centeredA, 1, centeredB, 1, &dot, n)
        return Double(dot) / sqrt(Double(sqA) * Double(sqB))
    }

    // MARK: - Translucent Liquid Glass Header/Footer Gate

    private nonisolated func computeAlignedRowMADs(
        prev: [UInt8],
        cur: [UInt8],
        width: Int,
        insetX: Int,
        activeWidth: Int,
        safeTop: Int,
        safeBottom: Int,
        deltaY: Int
    ) -> [(curRow: Int, mad: Double)] {
        let safeH = safeBottom - safeTop
        let overlap = safeH - deltaY
        guard overlap > 0 else { return [] }
        let sampleCount = min(32, max(8, activeWidth / 12))
        let stepX = max(1, activeWidth / sampleCount)
        var rowSamples = [Int](repeating: 0, count: sampleCount)
        var result: [(curRow: Int, mad: Double)] = []
        result.reserveCapacity(overlap)

        for rowOffset in 0..<overlap {
            let pRow = safeTop + deltaY + rowOffset
            let cRow = safeTop + rowOffset
            let pBase = pRow * width + insetX
            let cBase = cRow * width + insetX
            var count = 0
            var x = 0
            while x < activeWidth && count < sampleCount {
                rowSamples[count] = abs(Int(prev[pBase + x]) - Int(cur[cBase + x]))
                count += 1
                x += stepX
            }
            if count > 0 {
                rowSamples[0..<count].sort()
                result.append((cRow, Double(rowSamples[count / 2])))
            }
        }
        return result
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
