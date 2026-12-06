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
    }

    private struct ProvisionalStrip {
        let isHead: Bool
        let rgbaPixels: Data
        let height: Int
        let overlapRows: Data?
        let featherRows: Int
    }

    private struct State {
        // headStrips are stored in prepend order, so reversed() yields top-to-bottom order
        var headStrips: [StripEntry] = []
        var tailStrips: [StripEntry] = []
        var headThumbnailSlices: [ThumbnailSlice] = []
        var tailThumbnailSlices: [ThumbnailSlice] = []
        var provisionalQueue: [ProvisionalStrip] = []
        var totalHeight: Int = 0
        var hasCreatedStagingDir = false
    }

    public let width: Int
    public let spillThresholdPixels: Int
    public let maxInMemoryReferenceStrips: Int
    public let maxThumbnailHeight: Int
    public let maxThumbnailWidth: Int
    public let stagingDirectoryURL: URL

    private let bytesPerRow: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(
        width: Int,
        spillThresholdPixels: Int = 8192,
        maxInMemoryReferenceStrips: Int = 4,
        maxThumbnailHeight: Int = 600,
        maxThumbnailWidth: Int = 220
    ) {
        self.width = max(1, width)
        self.bytesPerRow = self.width * 4
        self.spillThresholdPixels = max(512, spillThresholdPixels)
        self.maxInMemoryReferenceStrips = max(1, maxInMemoryReferenceStrips)
        self.maxThumbnailHeight = max(64, maxThumbnailHeight)
        self.maxThumbnailWidth = max(32, maxThumbnailWidth)
        self.stagingDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aircap-scroll-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        purge()
    }

    public var totalHeight: Int {
        lock.withLock { state in
            state.totalHeight + state.provisionalQueue.reduce(0) { $0 + $1.height }
        }
    }

    public var committedHeight: Int {
        lock.withLock { $0.totalHeight }
    }

    public var stripCount: Int {
        lock.withLock { $0.headStrips.count + $0.tailStrips.count }
    }

    public var firstStripHeight: Int? {
        lock.withLock { $0.headStrips.last?.height ?? $0.tailStrips.first?.height }
    }

    public var lastStripHeight: Int? {
        lock.withLock { $0.tailStrips.last?.height ?? $0.headStrips.first?.height }
    }

    public var hasProvisionalStrips: Bool {
        lock.withLock { !$0.provisionalQueue.isEmpty }
    }

    public var provisionalHeight: Int {
        lock.withLock { $0.provisionalQueue.reduce(0) { $0 + $1.height } }
    }

    public var spilledStripCount: Int {
        lock.withLock { state in
            let h = state.headStrips.reduce(into: 0) { if case .disk = $1.payload { $0 += 1 } }
            let t = state.tailStrips.reduce(into: 0) { if case .disk = $1.payload { $0 += 1 } }
            return h + t
        }
    }

    public var hasSpilledToDisk: Bool {
        spilledStripCount > 0
    }

    @discardableResult
    public func appendStrip(rgbaPixels: Data, height: Int) throws -> StagedStripMetadata {
        guard height > 0, rgbaPixels.count == height * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        let thumbSlice = makeThumbnailSlice(from: rgbaPixels, sourceHeight: height)
        let id = UUID()
        return try lock.withLock { state in
            state.tailStrips.append(StripEntry(id: id, height: height, payload: .memory(rgbaPixels)))
            if let thumbSlice {
                state.tailThumbnailSlices.append(thumbSlice)
            }
            state.totalHeight += height
            try spillOldestIfNeeded(&state)
            let isSpilled: Bool
            if let last = state.tailStrips.last, case .disk = last.payload {
                isSpilled = true
            } else {
                isSpilled = false
            }
            return StagedStripMetadata(id: id, height: height, isSpilledToDisk: isSpilled)
        }
    }

    @discardableResult
    public func prependStrip(rgbaPixels: Data, height: Int) throws -> StagedStripMetadata {
        guard height > 0, rgbaPixels.count == height * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        let thumbSlice = makeThumbnailSlice(from: rgbaPixels, sourceHeight: height)
        let id = UUID()
        return try lock.withLock { state in
            state.headStrips.append(StripEntry(id: id, height: height, payload: .memory(rgbaPixels)))
            if let thumbSlice {
                state.headThumbnailSlices.append(thumbSlice)
            }
            state.totalHeight += height
            try spillOldestIfNeeded(&state)
            let isSpilled: Bool
            if let last = state.headStrips.last, case .disk = last.payload {
                isSpilled = true
            } else {
                isSpilled = false
            }
            return StagedStripMetadata(id: id, height: height, isSpilledToDisk: isSpilled)
        }
    }

    // Memory-only delayed commit queue for provisional safe-band strips (never spills to disk)
    public func stageProvisionalStrip(
        isHead: Bool,
        rgbaPixels: Data,
        height: Int,
        overlapRows: Data? = nil,
        featherRows: Int = 0
    ) throws {
        guard height > 0, rgbaPixels.count == height * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        lock.withLock { state in
            state.provisionalQueue.append(
                ProvisionalStrip(
                    isHead: isHead,
                    rgbaPixels: rgbaPixels,
                    height: height,
                    overlapRows: overlapRows,
                    featherRows: featherRows
                )
            )
        }
    }

    public func commitProvisionalQueue() throws {
        let queued: [ProvisionalStrip] = lock.withLock { state in
            let items = state.provisionalQueue
            state.provisionalQueue.removeAll(keepingCapacity: true)
            return items
        }
        for item in queued {
            if item.isHead {
                if let overlap = item.overlapRows, item.featherRows > 0 {
                    _ = try? blendHeadRows(with: overlap, rowCount: item.featherRows)
                }
                _ = try prependStrip(rgbaPixels: item.rgbaPixels, height: item.height)
            } else {
                if let overlap = item.overlapRows, item.featherRows > 0 {
                    _ = try? blendTailRows(with: overlap, rowCount: item.featherRows)
                }
                _ = try appendStrip(rgbaPixels: item.rgbaPixels, height: item.height)
            }
        }
    }

    public func discardProvisionalQueue() {
        lock.withLock { state in
            state.provisionalQueue.removeAll(keepingCapacity: false)
        }
    }

    @discardableResult
    public func trimBottomRows(_ count: Int) throws -> Data? {
        guard count > 0 else { return nil }
        return try lock.withLock { state in
            if !state.tailStrips.isEmpty {
                guard var last = state.tailStrips.popLast(), count < last.height else {
                    throw StripStagingError.stripOutOfRange
                }
                let trimBytes = count * bytesPerRow
                let oldData = try readStripData(last.payload)
                let removed = Data(oldData.suffix(trimBytes))
                let remaining = Data(oldData.prefix(oldData.count - trimBytes))
                let newHeight = last.height - count
                if case .disk(let url, _) = last.payload {
                    try? FileManager.default.removeItem(at: url)
                }
                last = StripEntry(id: last.id, height: newHeight, payload: .memory(remaining))
                state.tailStrips.append(last)
                state.totalHeight -= count
                if !state.tailThumbnailSlices.isEmpty {
                    state.tailThumbnailSlices.removeLast()
                    if let rebuilt = makeThumbnailSlice(from: remaining, sourceHeight: newHeight) {
                        state.tailThumbnailSlices.append(rebuilt)
                    }
                }
                return removed
            } else if !state.headStrips.isEmpty {
                var first = state.headStrips.removeFirst()
                guard count < first.height else {
                    state.headStrips.insert(first, at: 0)
                    throw StripStagingError.stripOutOfRange
                }
                let trimBytes = count * bytesPerRow
                let oldData = try readStripData(first.payload)
                let removed = Data(oldData.suffix(trimBytes))
                let remaining = Data(oldData.prefix(oldData.count - trimBytes))
                let newHeight = first.height - count
                if case .disk(let url, _) = first.payload {
                    try? FileManager.default.removeItem(at: url)
                }
                first = StripEntry(id: first.id, height: newHeight, payload: .memory(remaining))
                state.headStrips.insert(first, at: 0)
                state.totalHeight -= count
                if !state.headThumbnailSlices.isEmpty {
                    state.headThumbnailSlices.removeFirst()
                    if let rebuilt = makeThumbnailSlice(from: remaining, sourceHeight: newHeight) {
                        state.headThumbnailSlices.insert(rebuilt, at: 0)
                    }
                }
                return removed
            } else {
                throw StripStagingError.stripOutOfRange
            }
        }
    }

    @discardableResult
    public func trimTopRows(_ count: Int) throws -> Data? {
        guard count > 0 else { return nil }
        return try lock.withLock { state in
            if !state.headStrips.isEmpty {
                guard var top = state.headStrips.popLast(), count < top.height else {
                    throw StripStagingError.stripOutOfRange
                }
                let trimBytes = count * bytesPerRow
                let oldData = try readStripData(top.payload)
                let removed = Data(oldData.prefix(trimBytes))
                let remaining = Data(oldData.suffix(oldData.count - trimBytes))
                let newHeight = top.height - count
                if case .disk(let url, _) = top.payload {
                    try? FileManager.default.removeItem(at: url)
                }
                top = StripEntry(id: top.id, height: newHeight, payload: .memory(remaining))
                state.headStrips.append(top)
                state.totalHeight -= count
                if !state.headThumbnailSlices.isEmpty {
                    state.headThumbnailSlices.removeLast()
                    if let rebuilt = makeThumbnailSlice(from: remaining, sourceHeight: newHeight) {
                        state.headThumbnailSlices.append(rebuilt)
                    }
                }
                return removed
            } else if !state.tailStrips.isEmpty {
                var first = state.tailStrips.removeFirst()
                guard count < first.height else {
                    state.tailStrips.insert(first, at: 0)
                    throw StripStagingError.stripOutOfRange
                }
                let trimBytes = count * bytesPerRow
                let oldData = try readStripData(first.payload)
                let removed = Data(oldData.prefix(trimBytes))
                let remaining = Data(oldData.suffix(oldData.count - trimBytes))
                let newHeight = first.height - count
                if case .disk(let url, _) = first.payload {
                    try? FileManager.default.removeItem(at: url)
                }
                first = StripEntry(id: first.id, height: newHeight, payload: .memory(remaining))
                state.tailStrips.insert(first, at: 0)
                state.totalHeight -= count
                if !state.tailThumbnailSlices.isEmpty {
                    state.tailThumbnailSlices.removeFirst()
                    if let rebuilt = makeThumbnailSlice(from: remaining, sourceHeight: newHeight) {
                        state.tailThumbnailSlices.insert(rebuilt, at: 0)
                    }
                }
                return removed
            } else {
                throw StripStagingError.stripOutOfRange
            }
        }
    }

    public func appendTailRows(_ rowsData: Data, rowCount: Int) throws {
        guard rowCount > 0, rowsData.count == rowCount * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        try lock.withLock { state in
            guard let last = state.tailStrips.popLast() else {
                throw StripStagingError.stripOutOfRange
            }
            var merged = try readStripData(last.payload)
            merged.append(rowsData)
            if case .disk(let url, _) = last.payload {
                try? FileManager.default.removeItem(at: url)
            }
            let newHeight = last.height + rowCount
            state.tailStrips.append(StripEntry(id: last.id, height: newHeight, payload: .memory(merged)))
            state.totalHeight += rowCount
            if !state.tailThumbnailSlices.isEmpty {
                state.tailThumbnailSlices.removeLast()
            }
            if let rebuilt = makeThumbnailSlice(from: merged, sourceHeight: newHeight) {
                state.tailThumbnailSlices.append(rebuilt)
            }
        }
    }

    @discardableResult
    public func blendTailRows(with overlapRows: Data, rowCount: Int) throws -> Data? {
        guard rowCount > 0, overlapRows.count == rowCount * bytesPerRow else {
            return nil
        }
        return try lock.withLock { state in
            guard let last = state.tailStrips.last, last.height >= rowCount else {
                return nil
            }
            var data = try readStripData(last.payload)
            let tailByteCount = rowCount * bytesPerRow
            let tailStart = data.count - tailByteCount
            let originalTail = Data(data[tailStart..<data.count])

            data.withUnsafeMutableBytes { dstRaw in
                overlapRows.withUnsafeBytes { srcRaw in
                    let dst = dstRaw.bindMemory(to: UInt8.self)
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    for row in 0..<rowCount {
                        let alpha = Double(row + 1) / Double(rowCount + 1)
                        let invAlpha = 1.0 - alpha
                        let rowBaseDst = tailStart + row * bytesPerRow
                        let rowBaseSrc = row * bytesPerRow
                        for i in 0..<bytesPerRow {
                            let blended = Double(dst[rowBaseDst + i]) * invAlpha + Double(src[rowBaseSrc + i]) * alpha
                            dst[rowBaseDst + i] = UInt8(min(255, max(0, Int(blended.rounded()))))
                        }
                    }
                }
            }

            if case .disk(let url, _) = last.payload {
                try? FileManager.default.removeItem(at: url)
            }
            state.tailStrips[state.tailStrips.count - 1].payload = .memory(data)
            return originalTail
        }
    }

    @discardableResult
    public func blendHeadRows(with overlapRows: Data, rowCount: Int) throws -> Data? {
        guard rowCount > 0, overlapRows.count == rowCount * bytesPerRow else {
            return nil
        }
        return try lock.withLock { state in
            let isHead = !state.headStrips.isEmpty
            let targetOpt = isHead ? state.headStrips.last : state.tailStrips.first
            guard let target = targetOpt, target.height >= rowCount else {
                return nil
            }
            var data = try readStripData(target.payload)
            let headByteCount = rowCount * bytesPerRow
            let originalHead = Data(data.prefix(headByteCount))

            data.withUnsafeMutableBytes { dstRaw in
                overlapRows.withUnsafeBytes { srcRaw in
                    let dst = dstRaw.bindMemory(to: UInt8.self)
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    for row in 0..<rowCount {
                        // Topmost row gets strongest blend toward new head strip
                        let alpha = Double(rowCount - row) / Double(rowCount + 1)
                        let invAlpha = 1.0 - alpha
                        let rowBase = row * bytesPerRow
                        for i in 0..<bytesPerRow {
                            let blended = Double(dst[rowBase + i]) * invAlpha + Double(src[rowBase + i]) * alpha
                            dst[rowBase + i] = UInt8(min(255, max(0, Int(blended.rounded()))))
                        }
                    }
                }
            }

            if case .disk(let url, _) = target.payload {
                try? FileManager.default.removeItem(at: url)
            }
            if isHead {
                state.headStrips[state.headStrips.count - 1].payload = .memory(data)
            } else {
                state.tailStrips[0].payload = .memory(data)
            }
            return originalHead
        }
    }

    public func restoreTailRows(_ originalTail: Data, rowCount: Int) throws {
        guard rowCount > 0, originalTail.count == rowCount * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        try lock.withLock { state in
            guard let last = state.tailStrips.last, last.height >= rowCount else {
                throw StripStagingError.stripOutOfRange
            }
            var data = try readStripData(last.payload)
            let tailStart = data.count - originalTail.count
            data.replaceSubrange(tailStart..<data.count, with: originalTail)
            if case .disk(let url, _) = last.payload {
                try? FileManager.default.removeItem(at: url)
            }
            state.tailStrips[state.tailStrips.count - 1].payload = .memory(data)
        }
    }

    @discardableResult
    public func undoLastStrip() -> Bool {
        lock.withLock { state in
            guard state.tailStrips.count > 1, let removed = state.tailStrips.popLast() else {
                return false
            }
            if case .disk(let url, _) = removed.payload {
                try? FileManager.default.removeItem(at: url)
            }
            state.totalHeight -= removed.height
            if state.tailThumbnailSlices.count > state.tailStrips.count {
                state.tailThumbnailSlices.removeLast()
            }
            return true
        }
    }

    public func makeThumbnailImage() -> CGImage? {
        let snapshot: [ThumbnailSlice] = lock.withLock { state in
            Array(state.headThumbnailSlices.reversed()) + state.tailThumbnailSlices
        }
        guard !snapshot.isEmpty else { return nil }
        let thumbW = snapshot[0].width
        let rawTotalH = snapshot.reduce(0) { $0 + $1.height }
        guard thumbW > 0, rawTotalH > 0 else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var rawBuffer = Data(count: thumbW * rawTotalH * 4)
        rawBuffer.withUnsafeMutableBytes { rawOut in
            guard let dstBase = rawOut.baseAddress else { return }
            var offset = 0
            for slice in snapshot {
                slice.pixels.withUnsafeBytes { sliceRaw in
                    if let srcBase = sliceRaw.baseAddress {
                        memcpy(dstBase.advanced(by: offset), srcBase, slice.pixels.count)
                    }
                }
                offset += slice.pixels.count
            }
        }
        guard let provider = CGDataProvider(data: rawBuffer as CFData),
              let fullThumb = CGImage(
                  width: thumbW,
                  height: rawTotalH,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: thumbW * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return nil
        }

        if rawTotalH <= maxThumbnailHeight {
            return fullThumb
        }
        let targetH = maxThumbnailHeight
        let targetW = max(1, Int((Double(thumbW) * Double(targetH) / Double(rawTotalH)).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return fullThumb
        }
        ctx.interpolationQuality = .medium
        ctx.draw(fullThumb, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }

    public func assembleImage(
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0
    ) throws -> CGImage {
        if hasProvisionalStrips {
            try? commitProvisionalQueue()
        }
        let validHeaderH = (headerRGBA != nil && headerHeight > 0 && headerRGBA?.count == headerHeight * bytesPerRow) ? headerHeight : 0
        let validFooterH = (footerRGBA != nil && footerHeight > 0 && footerRGBA?.count == footerHeight * bytesPerRow) ? footerHeight : 0
        let (orderedStrips, totalStripHeight) = lock.withLock { state in
            (Array(state.headStrips.reversed()) + state.tailStrips, state.totalHeight)
        }
        let finalHeight = validHeaderH + totalStripHeight + validFooterH
        guard finalHeight > 0 else {
            throw StripStagingError.imageAssemblyFailed
        }

        var assembled = Data(count: finalHeight * bytesPerRow)
        try assembled.withUnsafeMutableBytes { outRaw in
            guard let dstBase = outRaw.baseAddress else {
                throw StripStagingError.imageAssemblyFailed
            }
            var byteOffset = 0
            if validHeaderH > 0, let headerRGBA {
                headerRGBA.withUnsafeBytes { headerRaw in
                    if let src = headerRaw.baseAddress {
                        memcpy(dstBase.advanced(by: byteOffset), src, headerRGBA.count)
                    }
                }
                byteOffset += headerRGBA.count
            }
            for entry in orderedStrips {
                let expectedBytes = entry.height * bytesPerRow
                try copyPayload(entry.payload, expectedBytes: expectedBytes, into: dstBase.advanced(by: byteOffset))
                byteOffset += expectedBytes
            }
            if validFooterH > 0, let footerRGBA {
                footerRGBA.withUnsafeBytes { footerRaw in
                    if let src = footerRaw.baseAddress {
                        memcpy(dstBase.advanced(by: byteOffset), src, footerRGBA.count)
                    }
                }
            }
        }

        return try makeSRGBImage(from: assembled, width: width, height: finalHeight)
    }

    public func assembleTiles(
        tileHeight: Int = 4096,
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0
    ) throws -> [CGImage] {
        if hasProvisionalStrips {
            try? commitProvisionalQueue()
        }
        let clampedTileHeight = max(256, tileHeight)
        let validHeaderH = (headerRGBA != nil && headerHeight > 0 && headerRGBA?.count == headerHeight * bytesPerRow) ? headerHeight : 0
        let validFooterH = (footerRGBA != nil && footerHeight > 0 && footerRGBA?.count == footerHeight * bytesPerRow) ? footerHeight : 0
        let (orderedStrips, totalStripHeight) = lock.withLock { state in
            (Array(state.headStrips.reversed()) + state.tailStrips, state.totalHeight)
        }
        let finalHeight = validHeaderH + totalStripHeight + validFooterH
        guard finalHeight > 0 else {
            throw StripStagingError.imageAssemblyFailed
        }

        var sourceOffset = 0
        struct RowSpan {
            let startY: Int
            let height: Int
            let payload: Payload
        }
        var spans: [RowSpan] = []
        spans.reserveCapacity(orderedStrips.count + 2)
        if validHeaderH > 0, let headerRGBA {
            spans.append(RowSpan(startY: sourceOffset, height: validHeaderH, payload: .memory(headerRGBA)))
            sourceOffset += validHeaderH
        }
        for entry in orderedStrips {
            spans.append(RowSpan(startY: sourceOffset, height: entry.height, payload: entry.payload))
            sourceOffset += entry.height
        }
        if validFooterH > 0, let footerRGBA {
            spans.append(RowSpan(startY: sourceOffset, height: validFooterH, payload: .memory(footerRGBA)))
        }

        var tiles: [CGImage] = []
        var tileStartY = 0
        while tileStartY < finalHeight {
            let currentTileH = min(clampedTileHeight, finalHeight - tileStartY)
            let tileEndY = tileStartY + currentTileH
            var tileData = Data(count: currentTileH * bytesPerRow)
            try tileData.withUnsafeMutableBytes { tileRaw in
                guard let dstBase = tileRaw.baseAddress else {
                    throw StripStagingError.imageAssemblyFailed
                }
                for span in spans {
                    let spanEndY = span.startY + span.height
                    let overlapStart = max(tileStartY, span.startY)
                    let overlapEnd = min(tileEndY, spanEndY)
                    guard overlapEnd > overlapStart else { continue }
                    let srcRowOffset = overlapStart - span.startY
                    let dstRowOffset = overlapStart - tileStartY
                    let copyBytes = (overlapEnd - overlapStart) * bytesPerRow
                    try copyPayloadSlice(
                        span.payload,
                        byteOffset: srcRowOffset * bytesPerRow,
                        byteCount: copyBytes,
                        into: dstBase.advanced(by: dstRowOffset * bytesPerRow)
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
            state.headStrips.removeAll()
            state.tailStrips.removeAll()
            state.headThumbnailSlices.removeAll()
            state.tailThumbnailSlices.removeAll()
            state.provisionalQueue.removeAll()
            state.totalHeight = 0
            let hadDir = state.hasCreatedStagingDir
            state.hasCreatedStagingDir = false
            return hadDir ? stagingDirectoryURL : nil
        }
        if let dirToDelete {
            try? FileManager.default.removeItem(at: dirToDelete)
        }
    }

    private func spillOldestIfNeeded(_ state: inout State) throws {
        guard state.totalHeight > spillThresholdPixels else { return }

        // Keep at most maxInMemoryReferenceStrips in RAM across both head & tail ends
        var inMemoryTail: [Int] = []
        for (idx, entry) in state.tailStrips.enumerated() {
            if case .memory = entry.payload { inMemoryTail.append(idx) }
        }
        let keepTail = max(1, maxInMemoryReferenceStrips - (state.headStrips.isEmpty ? 0 : 1))
        if inMemoryTail.count > keepTail {
            try ensureStagingDirectory(&state)
            for idx in inMemoryTail.prefix(inMemoryTail.count - keepTail) {
                try spillStripEntry(&state.tailStrips[idx])
            }
        }

        var inMemoryHead: [Int] = []
        for (idx, entry) in state.headStrips.enumerated() {
            if case .memory = entry.payload { inMemoryHead.append(idx) }
        }
        let keepHead = max(1, maxInMemoryReferenceStrips / 2)
        if inMemoryHead.count > keepHead {
            try ensureStagingDirectory(&state)
            for idx in inMemoryHead.prefix(inMemoryHead.count - keepHead) {
                try spillStripEntry(&state.headStrips[idx])
            }
        }
    }

    private func spillStripEntry(_ entry: inout StripEntry) throws {
        guard case .memory(let data) = entry.payload else { return }
        let fileURL = stagingDirectoryURL.appendingPathComponent("\(entry.id.uuidString).rgba")
        let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw StripStagingError.diskWriteFailed }
        var writeOK = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                writeOK = false
                return
            }
            var written = 0
            let total = data.count
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n <= 0 {
                    if errno == EINTR { continue }
                    writeOK = false
                    break
                }
                written += n
            }
        }
        close(fd)
        guard writeOK else {
            try? FileManager.default.removeItem(at: fileURL)
            throw StripStagingError.diskWriteFailed
        }
        entry.payload = .disk(fileURL, byteCount: data.count)
    }

    private func ensureStagingDirectory(_ state: inout State) throws {
        guard !state.hasCreatedStagingDir else { return }
        do {
            try FileManager.default.createDirectory(
                at: stagingDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(stagingDirectoryURL.path, 0o700)
            state.hasCreatedStagingDir = true
        } catch {
            throw StripStagingError.diskWriteFailed
        }
    }

    private func readStripData(_ payload: Payload) throws -> Data {
        switch payload {
        case .memory(let data):
            return data
        case .disk(let url, let byteCount):
            var buffer = Data(count: byteCount)
            try buffer.withUnsafeMutableBytes { outRaw in
                guard let dst = outRaw.baseAddress else { throw StripStagingError.diskMapFailed }
                try copyPayload(.disk(url, byteCount: byteCount), expectedBytes: byteCount, into: dst)
            }
            return buffer
        }
    }

    private func copyPayload(_ payload: Payload, expectedBytes: Int, into dst: UnsafeMutableRawPointer) throws {
        try copyPayloadSlice(payload, byteOffset: 0, byteCount: expectedBytes, into: dst)
    }

    private func copyPayloadSlice(_ payload: Payload, byteOffset: Int, byteCount: Int, into dst: UnsafeMutableRawPointer) throws {
        switch payload {
        case .memory(let data):
            guard byteOffset >= 0, byteOffset + byteCount <= data.count else {
                throw StripStagingError.stripOutOfRange
            }
            data.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(dst, src.advanced(by: byteOffset), byteCount)
                }
            }
        case .disk(let url, let totalBytes):
            guard byteOffset >= 0, byteOffset + byteCount <= totalBytes else {
                throw StripStagingError.stripOutOfRange
            }
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { throw StripStagingError.diskMapFailed }
            defer { close(fd) }
            let mapped = mmap(nil, totalBytes, PROT_READ, MAP_PRIVATE, fd, 0)
            guard mapped != MAP_FAILED, let mappedPtr = mapped else {
                throw StripStagingError.diskMapFailed
            }
            defer { munmap(mappedPtr, totalBytes) }
            memcpy(dst, mappedPtr.advanced(by: byteOffset), byteCount)
        }
    }

    private func makeThumbnailSlice(from rgbaPixels: Data, sourceHeight: Int) -> ThumbnailSlice? {
        let thumbW = min(maxThumbnailWidth, width)
        let thumbH = max(1, Int((Double(sourceHeight) * Double(thumbW) / Double(width)).rounded()))
        var out = Data(count: thumbW * thumbH * 4)
        let err: vImage_Error = rgbaPixels.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else {
                    return kvImageMemoryAllocationError
                }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcBase),
                    height: vImagePixelCount(sourceHeight),
                    width: vImagePixelCount(width),
                    rowBytes: bytesPerRow
                )
                var dstBuf = vImage_Buffer(
                    data: dstBase,
                    height: vImagePixelCount(thumbH),
                    width: vImagePixelCount(thumbW),
                    rowBytes: thumbW * 4
                )
                return vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        return err == kvImageNoError ? ThumbnailSlice(pixels: out, width: thumbW, height: thumbH) : nil
    }

    private func makeSRGBImage(from data: Data, width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            throw StripStagingError.imageAssemblyFailed
        }
        return cgImage
    }
}
