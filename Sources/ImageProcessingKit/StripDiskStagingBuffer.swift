import Accelerate
import CoreGraphics
import Darwin
import Foundation
import os

public struct StagedStripMetadata: Sendable, Equatable {
    public let id: UUID
    public let height: Int
    public let isSpilledToDisk: Bool
}

public enum PreviewFocusEdge: Sendable, Equatable {
    case top
    case bottom
}

public enum StripStagingError: LocalizedError {
    case invalidDimensions
    case stripOutOfRange
    case diskWriteFailed
    case diskMapFailed
    case imageAssemblyFailed

    public var errorDescription: String? {
        switch self {
        case .invalidDimensions: "分片图像尺寸无效"
        case .stripOutOfRange: "分片索引越界或长度不匹配"
        case .diskWriteFailed: "长截图磁盘分片写入失败"
        case .diskMapFailed: "长截图磁盘分片 mmap 读取失败"
        case .imageAssemblyFailed: "长截图最终图像合成失败"
        }
    }
}

public final class StripDiskStagingBuffer: @unchecked Sendable {
    private enum Payload {
        case memory(Data)
        case disk(URL, byteCount: Int)
    }

    private struct StripEntry {
        let id: UUID
        let height: Int
        var payload: Payload
    }

    private struct ThumbnailSlice {
        let pixels: Data
        let width: Int
        let height: Int
        let sourceHeight: Int
    }

    private struct ProvisionalStrip {
        let isHead: Bool
        let rgbaPixels: Data
        let height: Int
        let overlapRows: Data?
        let featherRows: Int
    }

    private struct RowSpan {
        let startY: Int
        let height: Int
        let payload: Payload
    }

    private struct State {
        var headStrips: [StripEntry] = []
        var tailStrips: [StripEntry] = []
        var headThumbnailSlices: [ThumbnailSlice] = []
        var tailThumbnailSlices: [ThumbnailSlice] = []
        var provisionalQueue: [ProvisionalStrip] = []
        var totalHeight: Int = 0
        var hasCreatedStagingDir = false
        var thumbScale: Double
        var thumbWidth: Int
    }

    public let width: Int
    public let spillThresholdPixels: Int
    public let maxInMemoryReferenceStrips: Int
    public let maxThumbnailHeight: Int
    public let maxThumbnailWidth: Int
    public let stagingDirectoryURL: URL

    private let bytesPerRow: Int
    private let initialThumbScale: Double
    private let initialThumbWidth: Int
    private let lock: OSAllocatedUnfairLock<State>

    public init(
        width: Int,
        spillThresholdPixels: Int = 8192,
        maxInMemoryReferenceStrips: Int = 2,
        maxThumbnailHeight: Int = 600,
        maxThumbnailWidth: Int = 220
    ) {
        let clampedW = max(1, width)
        let clampedThumbW = max(32, maxThumbnailWidth)
        let initScale = min(1.0, Double(clampedThumbW) / Double(clampedW))
        let initThumbW = max(16, Int((Double(clampedW) * initScale).rounded()))

        self.width = clampedW
        self.bytesPerRow = clampedW * 4
        self.spillThresholdPixels = max(512, spillThresholdPixels)
        self.maxInMemoryReferenceStrips = max(1, maxInMemoryReferenceStrips)
        self.maxThumbnailHeight = max(64, maxThumbnailHeight)
        self.maxThumbnailWidth = clampedThumbW
        self.initialThumbScale = initScale
        self.initialThumbWidth = initThumbW
        self.lock = OSAllocatedUnfairLock(initialState: State(thumbScale: initScale, thumbWidth: initThumbW))
        self.stagingDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aircap-scroll-\(UUID().uuidString)", isDirectory: true)
    }

    deinit { purge() }

    public var totalHeight: Int { lock.withLock { $0.totalHeight + $0.provisionalQueue.reduce(0) { $0 + $1.height } } }
    public var committedHeight: Int { lock.withLock { $0.totalHeight } }
    public var stripCount: Int { lock.withLock { $0.headStrips.count + $0.tailStrips.count } }
    public var firstStripHeight: Int? { lock.withLock { $0.headStrips.last?.height ?? $0.tailStrips.first?.height } }
    public var lastStripHeight: Int? { lock.withLock { $0.tailStrips.last?.height ?? $0.headStrips.first?.height } }
    public var hasProvisionalStrips: Bool { lock.withLock { !$0.provisionalQueue.isEmpty } }
    public var provisionalHeight: Int { lock.withLock { $0.provisionalQueue.reduce(0) { $0 + $1.height } } }
    public var hasSpilledToDisk: Bool { spilledStripCount > 0 }
    public var spilledStripCount: Int {
        lock.withLock { state in
            state.headStrips.reduce(into: 0) { if case .disk = $1.payload { $0 += 1 } }
                + state.tailStrips.reduce(into: 0) { if case .disk = $1.payload { $0 += 1 } }
        }
    }

    @discardableResult
    public func appendStrip(rgbaPixels: Data, height: Int) throws -> StagedStripMetadata {
        try insertStrip(rgbaPixels: rgbaPixels, height: height, isHead: false)
    }

    @discardableResult
    public func prependStrip(rgbaPixels: Data, height: Int) throws -> StagedStripMetadata {
        try insertStrip(rgbaPixels: rgbaPixels, height: height, isHead: true)
    }

    private func insertStrip(rgbaPixels: Data, height: Int, isHead: Bool) throws -> StagedStripMetadata {
        guard height > 0, rgbaPixels.count == height * bytesPerRow else { throw StripStagingError.invalidDimensions }
        let (initialScale, initialW) = lock.withLock { ($0.thumbScale, $0.thumbWidth) }
        let prebuiltSlice = makeThumbnailSlice(from: rgbaPixels, sourceHeight: height, scale: initialScale, thumbWidth: initialW)
        let id = UUID()
        return try lock.withLock { state in
            let entry = StripEntry(id: id, height: height, payload: .memory(rgbaPixels))
            let thumbSlice = (state.thumbScale == initialScale && state.thumbWidth == initialW)
                ? prebuiltSlice
                : makeThumbnailSlice(from: rgbaPixels, sourceHeight: height, scale: state.thumbScale, thumbWidth: state.thumbWidth)
            if isHead {
                state.headStrips.append(entry)
                if let thumbSlice { state.headThumbnailSlices.append(thumbSlice) }
            } else {
                state.tailStrips.append(entry)
                if let thumbSlice { state.tailThumbnailSlices.append(thumbSlice) }
            }
            state.totalHeight += height
            compactAndNormalizeThumbnailsIfNeeded(&state)
            try spillOldestIfNeeded(&state)
            let lastEntry = isHead ? state.headStrips.last : state.tailStrips.last
            let isSpilled: Bool = if let lastEntry, case .disk = lastEntry.payload { true } else { false }
            return StagedStripMetadata(id: id, height: height, isSpilledToDisk: isSpilled)
        }
    }

    public func stageProvisionalStrip(isHead: Bool, rgbaPixels: Data, height: Int, overlapRows: Data? = nil, featherRows: Int = 0) throws {
        guard height > 0, rgbaPixels.count == height * bytesPerRow else { throw StripStagingError.invalidDimensions }
        lock.withLock {
            $0.provisionalQueue.append(ProvisionalStrip(isHead: isHead, rgbaPixels: rgbaPixels, height: height, overlapRows: overlapRows, featherRows: featherRows))
        }
    }

    public func commitProvisionalQueue() throws {
        let queued: [ProvisionalStrip] = lock.withLock {
            let items = $0.provisionalQueue
            $0.provisionalQueue.removeAll(keepingCapacity: true)
            return items
        }
        for item in queued {
            if let overlap = item.overlapRows, item.featherRows > 0 {
                _ = try? blendEdgeRows(with: overlap, rowCount: item.featherRows, atHead: item.isHead)
            }
            _ = try insertStrip(rgbaPixels: item.rgbaPixels, height: item.height, isHead: item.isHead)
        }
    }

    public func discardProvisionalQueue() {
        lock.withLock { $0.provisionalQueue.removeAll(keepingCapacity: false) }
    }

    @discardableResult
    public func trimBottomRows(_ count: Int) throws -> Data? { try trimEdgeRows(count, fromTop: false) }

    @discardableResult
    public func trimTopRows(_ count: Int) throws -> Data? { try trimEdgeRows(count, fromTop: true) }

    private func trimEdgeRows(_ count: Int, fromTop: Bool) throws -> Data? {
        guard count > 0 else { return nil }
        return try lock.withLock { state in
            let trimBytes = count * bytesPerRow
            let useHead = fromTop ? !state.headStrips.isEmpty : state.tailStrips.isEmpty
            guard !(useHead ? state.headStrips.isEmpty : state.tailStrips.isEmpty) else {
                throw StripStagingError.stripOutOfRange
            }
            let idx = fromTop
                ? (useHead ? state.headStrips.count - 1 : 0)
                : (useHead ? 0 : state.tailStrips.count - 1)
            let entry = useHead ? state.headStrips[idx] : state.tailStrips[idx]
            guard count < entry.height else { throw StripStagingError.stripOutOfRange }

            let oldData = try readStripData(entry.payload)
            let removed = fromTop ? Data(oldData.prefix(trimBytes)) : Data(oldData.suffix(trimBytes))
            let remaining = fromTop ? Data(oldData.suffix(oldData.count - trimBytes)) : Data(oldData.prefix(oldData.count - trimBytes))
            let newHeight = entry.height - count
            if case .disk(let url, _) = entry.payload { try? FileManager.default.removeItem(at: url) }

            let updated = StripEntry(id: entry.id, height: newHeight, payload: .memory(remaining))
            if useHead {
                state.headStrips[idx] = updated
                if !state.headThumbnailSlices.isEmpty,
                   (fromTop || state.headThumbnailSlices.count == state.headStrips.count),
                   let rebuilt = makeThumbnailSlice(from: remaining, sourceHeight: newHeight, scale: state.thumbScale, thumbWidth: state.thumbWidth) {
                    let tIdx = fromTop ? (state.headThumbnailSlices.count - 1) : 0
                    state.headThumbnailSlices[tIdx] = rebuilt
                }
            } else {
                state.tailStrips[idx] = updated
                if !state.tailThumbnailSlices.isEmpty,
                   (!fromTop || state.tailThumbnailSlices.count == state.tailStrips.count),
                   let rebuilt = makeThumbnailSlice(from: remaining, sourceHeight: newHeight, scale: state.thumbScale, thumbWidth: state.thumbWidth) {
                    let tIdx = fromTop ? 0 : (state.tailThumbnailSlices.count - 1)
                    state.tailThumbnailSlices[tIdx] = rebuilt
                }
            }
            state.totalHeight -= count
            return removed
        }
    }

    public func appendTailRows(_ rowsData: Data, rowCount: Int) throws {
        guard rowCount > 0, rowsData.count == rowCount * bytesPerRow else { throw StripStagingError.invalidDimensions }
        try lock.withLock { state in
            guard let last = state.tailStrips.popLast() else { throw StripStagingError.stripOutOfRange }
            var merged = try readStripData(last.payload)
            merged.append(rowsData)
            if case .disk(let url, _) = last.payload { try? FileManager.default.removeItem(at: url) }
            let newHeight = last.height + rowCount
            state.tailStrips.append(StripEntry(id: last.id, height: newHeight, payload: .memory(merged)))
            state.totalHeight += rowCount
            if !state.tailThumbnailSlices.isEmpty { state.tailThumbnailSlices.removeLast() }
            if let rebuilt = makeThumbnailSlice(from: merged, sourceHeight: newHeight, scale: state.thumbScale, thumbWidth: state.thumbWidth) { state.tailThumbnailSlices.append(rebuilt) }
        }
    }

    @discardableResult
    public func blendTailRows(with overlapRows: Data, rowCount: Int) throws -> Data? {
        try blendEdgeRows(with: overlapRows, rowCount: rowCount, atHead: false)
    }

    @discardableResult
    public func blendHeadRows(with overlapRows: Data, rowCount: Int) throws -> Data? {
        try blendEdgeRows(with: overlapRows, rowCount: rowCount, atHead: true)
    }

    private func blendEdgeRows(with overlapRows: Data, rowCount: Int, atHead: Bool) throws -> Data? {
        guard rowCount > 0, overlapRows.count == rowCount * bytesPerRow else { return nil }
        return try lock.withLock { state in
            let useHead = atHead ? !state.headStrips.isEmpty : false
            let targetOpt: StripEntry? = atHead
                ? (useHead ? state.headStrips.last : state.tailStrips.first)
                : state.tailStrips.last
            guard let target = targetOpt, target.height >= rowCount else { return nil }

            var data = try readStripData(target.payload)
            let bandBytes = rowCount * bytesPerRow
            let bandStart = atHead ? 0 : (data.count - bandBytes)
            let original = Data(data[bandStart..<(bandStart + bandBytes)])

            data.withUnsafeMutableBytes { dstRaw in
                overlapRows.withUnsafeBytes { srcRaw in
                    let dst = dstRaw.bindMemory(to: UInt8.self)
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    for row in 0..<rowCount {
                        let alpha = atHead
                            ? Double(rowCount - row) / Double(rowCount + 1)
                            : Double(row + 1) / Double(rowCount + 1)
                        let invAlpha = 1.0 - alpha
                        let rowDst = bandStart + row * bytesPerRow
                        let rowSrc = row * bytesPerRow
                        for i in 0..<bytesPerRow {
                            let blended = Double(dst[rowDst + i]) * invAlpha + Double(src[rowSrc + i]) * alpha
                            dst[rowDst + i] = UInt8(min(255, max(0, Int(blended.rounded()))))
                        }
                    }
                }
            }

            if case .disk(let url, _) = target.payload { try? FileManager.default.removeItem(at: url) }
            if atHead {
                if useHead { state.headStrips[state.headStrips.count - 1].payload = .memory(data) }
                else { state.tailStrips[0].payload = .memory(data) }
            } else {
                state.tailStrips[state.tailStrips.count - 1].payload = .memory(data)
            }
            return original
        }
    }

    public func restoreTailRows(_ originalTail: Data, rowCount: Int) throws {
        guard rowCount > 0, originalTail.count == rowCount * bytesPerRow else { throw StripStagingError.invalidDimensions }
        try lock.withLock { state in
            guard let last = state.tailStrips.last, last.height >= rowCount else { throw StripStagingError.stripOutOfRange }
            var data = try readStripData(last.payload)
            data.replaceSubrange((data.count - originalTail.count)..<data.count, with: originalTail)
            if case .disk(let url, _) = last.payload { try? FileManager.default.removeItem(at: url) }
            state.tailStrips[state.tailStrips.count - 1].payload = .memory(data)
        }
    }

    @discardableResult
    public func undoLastStrip() -> Bool {
        lock.withLock { state in
            guard state.tailStrips.count > 1, let removed = state.tailStrips.popLast() else { return false }
            if case .disk(let url, _) = removed.payload { try? FileManager.default.removeItem(at: url) }
            state.totalHeight -= removed.height
            if !state.tailThumbnailSlices.isEmpty { state.tailThumbnailSlices.removeLast() }
            return true
        }
    }

    public func makeThumbnailImage(
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0
    ) -> CGImage? {
        let (baseSlices, scale, thumbW): ([ThumbnailSlice], Double, Int) = lock.withLock {
            (Array($0.headThumbnailSlices.reversed()) + $0.tailThumbnailSlices, $0.thumbScale, $0.thumbWidth)
        }
        var snapshot: [ThumbnailSlice] = []
        snapshot.reserveCapacity(baseSlices.count + 2)
        if let headerRGBA, headerHeight > 0, headerRGBA.count == headerHeight * bytesPerRow,
           let hSlice = makeThumbnailSlice(from: headerRGBA, sourceHeight: headerHeight, scale: scale, thumbWidth: thumbW) {
            snapshot.append(hSlice)
        }
        snapshot.append(contentsOf: baseSlices)
        if let footerRGBA, footerHeight > 0, footerRGBA.count == footerHeight * bytesPerRow,
           let fSlice = makeThumbnailSlice(from: footerRGBA, sourceHeight: footerHeight, scale: scale, thumbWidth: thumbW) {
            snapshot.append(fSlice)
        }

        let rawTotalH = snapshot.reduce(0) { $0 + $1.height }
        guard thumbW > 0, rawTotalH > 0 else { return nil }

        var rawBuffer = Data(count: thumbW * rawTotalH * 4)
        rawBuffer.withUnsafeMutableBytes { outRaw in
            guard let dstBase = outRaw.baseAddress else { return }
            var offset = 0
            for slice in snapshot {
                slice.pixels.withUnsafeBytes { if let src = $0.baseAddress { memcpy(dstBase.advanced(by: offset), src, slice.pixels.count) } }
                offset += slice.pixels.count
            }
        }
        guard let fullThumb = try? makeSRGBImage(from: rawBuffer, width: thumbW, height: rawTotalH) else { return nil }
        if rawTotalH <= maxThumbnailHeight { return fullThumb }

        let targetH = maxThumbnailHeight
        let targetW = max(1, Int((Double(thumbW) * Double(targetH) / Double(rawTotalH)).rounded()))
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: targetW, height: targetH, bitsPerComponent: 8, bytesPerRow: targetW * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return fullThumb
        }
        ctx.interpolationQuality = .high
        ctx.draw(fullThumb, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }

    public func makeTailPreviewImage(
        maxWidth: Int = 380,
        maxHeight: Int = 640,
        focusEdge: PreviewFocusEdge = .bottom,
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0
    ) -> (image: CGImage, isCroppedTop: Bool, isCroppedBottom: Bool)? {
        let validHeaderH = (headerRGBA != nil && headerHeight > 0 && headerRGBA?.count == headerHeight * bytesPerRow) ? headerHeight : 0
        let validFooterH = (footerRGBA != nil && footerHeight > 0 && footerRGBA?.count == footerHeight * bytesPerRow) ? footerHeight : 0
        let (orderedStrips, totalStripHeight) = lock.withLock {
            (Array($0.headStrips.reversed()) + $0.tailStrips, $0.totalHeight)
        }
        let finalHeight = validHeaderH + totalStripHeight + validFooterH
        guard width > 0, finalHeight > 0, maxWidth > 0, maxHeight > 0 else { return nil }

        var spans: [RowSpan] = []
        spans.reserveCapacity(orderedStrips.count + 2)
        var y = 0
        if validHeaderH > 0, let headerRGBA {
            spans.append(RowSpan(startY: y, height: validHeaderH, payload: .memory(headerRGBA)))
            y += validHeaderH
        }
        for entry in orderedStrips {
            spans.append(RowSpan(startY: y, height: entry.height, payload: entry.payload))
            y += entry.height
        }
        if validFooterH > 0, let footerRGBA {
            spans.append(RowSpan(startY: y, height: validFooterH, payload: .memory(footerRGBA)))
        }

        let targetW = max(1, min(width, maxWidth))
        let scale = Double(targetW) / Double(width)
        let maxSourceRows = max(1, Int(ceil(Double(maxHeight) / max(scale, 0.001))))
        let isCropped = finalHeight > maxSourceRows
        let cropStartY: Int
        let cropEndY: Int
        let isCroppedTop: Bool
        let isCroppedBottom: Bool
        switch focusEdge {
        case .bottom:
            cropStartY = max(0, finalHeight - maxSourceRows)
            cropEndY = finalHeight
            isCroppedTop = isCropped
            isCroppedBottom = false
        case .top:
            cropStartY = 0
            cropEndY = min(finalHeight, maxSourceRows)
            isCroppedTop = false
            isCroppedBottom = isCropped
        }
        let cropH = cropEndY - cropStartY

        var rawSlice = Data(count: cropH * bytesPerRow)
        let copiedOK: Bool = (try? rawSlice.withUnsafeMutableBytes { outRaw in
            guard let dstBase = outRaw.baseAddress else { return false }
            for span in spans {
                let overlapStart = max(cropStartY, span.startY)
                let overlapEnd = min(cropEndY, span.startY + span.height)
                guard overlapEnd > overlapStart else { continue }
                try copyPayloadSlice(
                    span.payload,
                    byteOffset: (overlapStart - span.startY) * bytesPerRow,
                    byteCount: (overlapEnd - overlapStart) * bytesPerRow,
                    into: dstBase.advanced(by: (overlapStart - cropStartY) * bytesPerRow)
                )
            }
            return true
        }) ?? false
        guard copiedOK else { return nil }

        if targetW == width {
            guard let img = try? makeSRGBImage(from: rawSlice, width: width, height: cropH) else { return nil }
            return (img, isCroppedTop, isCroppedBottom)
        }

        let outH = min(maxHeight, max(1, Int((Double(cropH) * scale).rounded())))
        var scaled = Data(count: targetW * outH * 4)
        let err: vImage_Error = rawSlice.withUnsafeBytes { srcRaw in
            scaled.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return kvImageMemoryAllocationError }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: vImagePixelCount(cropH),
                    width: vImagePixelCount(width),
                    rowBytes: bytesPerRow
                )
                var dstBuf = vImage_Buffer(
                    data: dstBase,
                    height: vImagePixelCount(outH),
                    width: vImagePixelCount(targetW),
                    rowBytes: targetW * 4
                )
                return vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        guard err == kvImageNoError, let img = try? makeSRGBImage(from: scaled, width: targetW, height: outH) else {
            return nil
        }
        return (img, isCroppedTop, isCroppedBottom)
    }

    private func orderedSpans(headerRGBA: Data?, headerHeight: Int, footerRGBA: Data?, footerHeight: Int) throws -> (spans: [RowSpan], totalHeight: Int) {
        if hasProvisionalStrips { try? commitProvisionalQueue() }
        let validHeaderH = (headerRGBA != nil && headerHeight > 0 && headerRGBA?.count == headerHeight * bytesPerRow) ? headerHeight : 0
        let validFooterH = (footerRGBA != nil && footerHeight > 0 && footerRGBA?.count == footerHeight * bytesPerRow) ? footerHeight : 0
        let (orderedStrips, totalStripHeight) = lock.withLock { (Array($0.headStrips.reversed()) + $0.tailStrips, $0.totalHeight) }
        let finalHeight = validHeaderH + totalStripHeight + validFooterH
        guard finalHeight > 0 else { throw StripStagingError.imageAssemblyFailed }

        var spans: [RowSpan] = []
        spans.reserveCapacity(orderedStrips.count + 2)
        var y = 0
        if validHeaderH > 0, let headerRGBA { spans.append(RowSpan(startY: y, height: validHeaderH, payload: .memory(headerRGBA))); y += validHeaderH }
        for entry in orderedStrips { spans.append(RowSpan(startY: y, height: entry.height, payload: entry.payload)); y += entry.height }
        if validFooterH > 0, let footerRGBA { spans.append(RowSpan(startY: y, height: validFooterH, payload: .memory(footerRGBA))) }
        return (spans, finalHeight)
    }

    public func assembleImage(prependingHeader headerRGBA: Data? = nil, headerHeight: Int = 0, appendingFooter footerRGBA: Data? = nil, footerHeight: Int = 0) throws -> CGImage {
        let (spans, finalHeight) = try orderedSpans(headerRGBA: headerRGBA, headerHeight: headerHeight, footerRGBA: footerRGBA, footerHeight: footerHeight)
        var assembled = Data(count: finalHeight * bytesPerRow)
        try assembled.withUnsafeMutableBytes { outRaw in
            guard let dstBase = outRaw.baseAddress else { throw StripStagingError.imageAssemblyFailed }
            for span in spans {
                try copyPayloadSlice(span.payload, byteOffset: 0, byteCount: span.height * bytesPerRow, into: dstBase.advanced(by: span.startY * bytesPerRow))
            }
        }
        return try makeSRGBImage(from: assembled, width: width, height: finalHeight)
    }

    public func assembleTiles(tileHeight: Int = 4096, prependingHeader headerRGBA: Data? = nil, headerHeight: Int = 0, appendingFooter footerRGBA: Data? = nil, footerHeight: Int = 0) throws -> [CGImage] {
        let clampedTileHeight = max(256, tileHeight)
        let (spans, finalHeight) = try orderedSpans(headerRGBA: headerRGBA, headerHeight: headerHeight, footerRGBA: footerRGBA, footerHeight: footerHeight)
        var tiles: [CGImage] = []
        var tileStartY = 0
        while tileStartY < finalHeight {
            let currentTileH = min(clampedTileHeight, finalHeight - tileStartY)
            let tileEndY = tileStartY + currentTileH
            var tileData = Data(count: currentTileH * bytesPerRow)
            try tileData.withUnsafeMutableBytes { tileRaw in
                guard let dstBase = tileRaw.baseAddress else { throw StripStagingError.imageAssemblyFailed }
                for span in spans {
                    let overlapStart = max(tileStartY, span.startY)
                    let overlapEnd = min(tileEndY, span.startY + span.height)
                    guard overlapEnd > overlapStart else { continue }
                    try copyPayloadSlice(
                        span.payload,
                        byteOffset: (overlapStart - span.startY) * bytesPerRow,
                        byteCount: (overlapEnd - overlapStart) * bytesPerRow,
                        into: dstBase.advanced(by: (overlapStart - tileStartY) * bytesPerRow)
                    )
                }
            }
            tiles.append(try makeSRGBImage(from: tileData, width: width, height: currentTileH))
            tileStartY = tileEndY
        }
        return tiles
    }

    public func purge() {
        let dirToDelete: URL? = lock.withLock { state in
            state.headStrips.removeAll(); state.tailStrips.removeAll()
            state.headThumbnailSlices.removeAll(); state.tailThumbnailSlices.removeAll()
            state.provisionalQueue.removeAll(); state.totalHeight = 0
            state.thumbScale = initialThumbScale; state.thumbWidth = initialThumbWidth
            let hadDir = state.hasCreatedStagingDir; state.hasCreatedStagingDir = false
            return hadDir ? stagingDirectoryURL : nil
        }
        if let dirToDelete { try? FileManager.default.removeItem(at: dirToDelete) }
    }

    private func inMemoryHeight(_ state: State) -> Int {
        state.headStrips.reduce(into: 0) { if case .memory = $1.payload { $0 += $1.height } }
            + state.tailStrips.reduce(into: 0) { if case .memory = $1.payload { $0 += $1.height } }
    }

    private func mergePrefixIfNeeded(_ slices: inout [ThumbnailSlice], keepTrailing: Int) {
        let prefixCount = slices.count - keepTrailing
        guard prefixCount > 12 else { return }
        let prefix = slices[0..<prefixCount]
        guard let thumbW = prefix.first?.width, thumbW > 0 else { return }
        let rawH = prefix.reduce(0) { $0 + $1.height }
        let totalSourceH = prefix.reduce(0) { $0 + $1.sourceHeight }
        guard rawH > 0 else { return }

        var mergedData = Data(capacity: thumbW * rawH * 4)
        for s in prefix {
            mergedData.append(s.pixels)
        }
        slices.replaceSubrange(0..<prefixCount, with: [ThumbnailSlice(pixels: mergedData, width: thumbW, height: rawH, sourceHeight: totalSourceH)])
    }

    private func rescaleThumbnailSlice(_ slice: ThumbnailSlice, toWidth newThumbW: Int, scale: Double) -> ThumbnailSlice {
        let newH = max(1, Int((Double(slice.sourceHeight) * scale).rounded()))
        var out = Data(count: newThumbW * newH * 4)
        let err: vImage_Error = slice.pixels.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return kvImageMemoryAllocationError }
                var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcBase), height: vImagePixelCount(slice.height), width: vImagePixelCount(slice.width), rowBytes: slice.width * 4)
                var dstBuf = vImage_Buffer(data: dstBase, height: vImagePixelCount(newH), width: vImagePixelCount(newThumbW), rowBytes: newThumbW * 4)
                return vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        return err == kvImageNoError ? ThumbnailSlice(pixels: out, width: newThumbW, height: newH, sourceHeight: slice.sourceHeight) : slice
    }

    private func compactAndNormalizeThumbnailsIfNeeded(_ state: inout State) {
        mergePrefixIfNeeded(&state.tailThumbnailSlices, keepTrailing: max(2, maxInMemoryReferenceStrips))
        mergePrefixIfNeeded(&state.headThumbnailSlices, keepTrailing: max(1, maxInMemoryReferenceStrips))

        var totalThumbH = state.headThumbnailSlices.reduce(0) { $0 + $1.height }
            + state.tailThumbnailSlices.reduce(0) { $0 + $1.height }
        while totalThumbH > maxThumbnailHeight * 2 && state.thumbWidth > 24 {
            let nextScale = state.thumbScale * 0.5
            let nextW = max(24, Int((Double(width) * nextScale).rounded()))
            state.thumbScale = nextScale
            state.thumbWidth = nextW
            state.headThumbnailSlices = state.headThumbnailSlices.map { rescaleThumbnailSlice($0, toWidth: nextW, scale: nextScale) }
            state.tailThumbnailSlices = state.tailThumbnailSlices.map { rescaleThumbnailSlice($0, toWidth: nextW, scale: nextScale) }
            let newTotalH = state.headThumbnailSlices.reduce(0) { $0 + $1.height }
                + state.tailThumbnailSlices.reduce(0) { $0 + $1.height }
            if newTotalH >= totalThumbH { break }
            totalThumbH = newTotalH
        }
    }

    private func spillOldestIfNeeded(_ state: inout State) throws {
        guard inMemoryHeight(state) > spillThresholdPixels else { return }
        let keepTail = max(2, maxInMemoryReferenceStrips)
        let keepHead = max(1, maxInMemoryReferenceStrips / 2)

        let tailMem = state.tailStrips.indices.filter { if case .memory = state.tailStrips[$0].payload { return true }; return false }
        if tailMem.count > keepTail {
            try ensureStagingDirectory(&state)
            try coalesceAndSpill(&state.tailStrips, memIndices: Array(tailMem.prefix(tailMem.count - keepTail)))
        }

        let headMem = state.headStrips.indices.filter { if case .memory = state.headStrips[$0].payload { return true }; return false }
        if headMem.count > keepHead {
            try ensureStagingDirectory(&state)
            try coalesceAndSpill(&state.headStrips, memIndices: Array(headMem.prefix(headMem.count - keepHead)))
        }
    }

    private func coalesceAndSpill(_ strips: inout [StripEntry], memIndices: [Int]) throws {
        guard !memIndices.isEmpty else { return }
        // Group contiguous indices in reverse order so subrange replacement doesn't shift earlier indices
        var runs: [ClosedRange<Int>] = []
        var runStart = memIndices[0]
        var runEnd = memIndices[0]
        for idx in memIndices.dropFirst() {
            if idx == runEnd + 1 {
                runEnd = idx
            } else {
                runs.append(runStart...runEnd)
                runStart = idx
                runEnd = idx
            }
        }
        runs.append(runStart...runEnd)

        for run in runs.reversed() {
            if run.count == 1 {
                try spillStripEntry(&strips[run.lowerBound])
                continue
            }
            let mergedID = UUID()
            let fileURL = stagingDirectoryURL.appendingPathComponent("\(mergedID.uuidString).rgba")
            let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0 else { throw StripStagingError.diskWriteFailed }

            var totalBytes = 0
            var totalH = 0
            var writeOK = true
            for idx in run {
                guard case .memory(let data) = strips[idx].payload else { continue }
                totalH += strips[idx].height
                totalBytes += data.count
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { writeOK = false; return }
                    var written = 0
                    while written < data.count {
                        let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                        if n <= 0 { if errno == EINTR { continue }; writeOK = false; break }
                        written += n
                    }
                }
                if !writeOK { break }
            }
            close(fd)
            guard writeOK else {
                try? FileManager.default.removeItem(at: fileURL)
                throw StripStagingError.diskWriteFailed
            }
            strips.replaceSubrange(run, with: [StripEntry(id: mergedID, height: totalH, payload: .disk(fileURL, byteCount: totalBytes))])
        }
    }

    private func spillStripEntry(_ entry: inout StripEntry) throws {
        guard case .memory(let data) = entry.payload else { return }
        let fileURL = stagingDirectoryURL.appendingPathComponent("\(entry.id.uuidString).rgba")
        let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw StripStagingError.diskWriteFailed }
        var writeOK = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { writeOK = false; return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n <= 0 { if errno == EINTR { continue }; writeOK = false; break }
                written += n
            }
        }
        close(fd)
        guard writeOK else { try? FileManager.default.removeItem(at: fileURL); throw StripStagingError.diskWriteFailed }
        entry.payload = .disk(fileURL, byteCount: data.count)
    }

    private func ensureStagingDirectory(_ state: inout State) throws {
        guard !state.hasCreatedStagingDir else { return }
        do {
            try FileManager.default.createDirectory(at: stagingDirectoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = chmod(stagingDirectoryURL.path, 0o700)
            state.hasCreatedStagingDir = true
        } catch { throw StripStagingError.diskWriteFailed }
    }

    private func readStripData(_ payload: Payload) throws -> Data {
        switch payload {
        case .memory(let data): return data
        case .disk(let url, let byteCount):
            var buffer = Data(count: byteCount)
            try buffer.withUnsafeMutableBytes { outRaw in
                guard let dst = outRaw.baseAddress else { throw StripStagingError.diskMapFailed }
                try copyPayloadSlice(.disk(url, byteCount: byteCount), byteOffset: 0, byteCount: byteCount, into: dst)
            }
            return buffer
        }
    }

    private func copyPayloadSlice(_ payload: Payload, byteOffset: Int, byteCount: Int, into dst: UnsafeMutableRawPointer) throws {
        switch payload {
        case .memory(let data):
            guard byteOffset >= 0, byteOffset + byteCount <= data.count else { throw StripStagingError.stripOutOfRange }
            data.withUnsafeBytes { if let src = $0.baseAddress { memcpy(dst, src.advanced(by: byteOffset), byteCount) } }
        case .disk(let url, let totalBytes):
            guard byteOffset >= 0, byteOffset + byteCount <= totalBytes else { throw StripStagingError.stripOutOfRange }
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { throw StripStagingError.diskMapFailed }
            defer { close(fd) }
            guard let mapped = mmap(nil, totalBytes, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else { throw StripStagingError.diskMapFailed }
            defer { munmap(mapped, totalBytes) }
            memcpy(dst, mapped.advanced(by: byteOffset), byteCount)
        }
    }

    private func makeThumbnailSlice(from rgbaPixels: Data, sourceHeight: Int, scale: Double, thumbWidth: Int) -> ThumbnailSlice? {
        let thumbH = max(1, Int((Double(sourceHeight) * scale).rounded()))
        var out = Data(count: thumbWidth * thumbH * 4)
        let err: vImage_Error = rgbaPixels.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return kvImageMemoryAllocationError }
                var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcBase), height: vImagePixelCount(sourceHeight), width: vImagePixelCount(width), rowBytes: bytesPerRow)
                var dstBuf = vImage_Buffer(data: dstBase, height: vImagePixelCount(thumbH), width: vImagePixelCount(thumbWidth), rowBytes: thumbWidth * 4)
                return vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        return err == kvImageNoError ? ThumbnailSlice(pixels: out, width: thumbWidth, height: thumbH, sourceHeight: sourceHeight) : nil
    }

    private func makeSRGBImage(from data: Data, width: Int, height: Int) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                  space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { throw StripStagingError.imageAssemblyFailed }
        return cgImage
    }
}
