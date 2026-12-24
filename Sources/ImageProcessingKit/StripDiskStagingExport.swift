import Accelerate
import CoreFoundationKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import os
import Security

extension StripDiskStagingBuffer {
    public func makeThumbnailImage(
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0
    ) -> CGImage? {
        let (purged, baseSlices, scale, thumbW): (Bool, [ThumbnailSlice], Double, Int) = lock.withLock {
            ($0.isPurged, Array($0.headThumbnailSlices.reversed()) + $0.tailThumbnailSlices, $0.thumbScale, $0.thumbWidth)
        }
        guard !purged else { return nil }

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
                slice.pixels.withUnsafeBytes {
                    if let src = $0.baseAddress {
                        memcpy(dstBase.advanced(by: offset), src, slice.pixels.count)
                    }
                }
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
        assemblyLock.withLock {
            let validHeaderH = (headerRGBA != nil && headerHeight > 0 && headerRGBA?.count == headerHeight * bytesPerRow) ? headerHeight : 0
            let validFooterH = (footerRGBA != nil && footerHeight > 0 && footerRGBA?.count == footerHeight * bytesPerRow) ? footerHeight : 0

            let snapshot: (purged: Bool, orderedStrips: [RowSpan], totalStripHeight: Int, lease: ReaderLease?) = lock.withLock { state in
                if state.isPurged {
                    return (true, [], 0, nil)
                }
                let strips: [RowSpan]
                if let sealed = sealedSpansLocked(state) {
                    strips = sealed
                } else {
                    var flattened: [RowSpan] = []
                    for entry in Array(state.headStrips.reversed()) + state.tailStrips {
                        for piece in entry.pieces {
                            flattened.append(RowSpan(startY: 0, height: piece.height, rowOffset: piece.rowOffset, payload: piece.payload))
                        }
                    }
                    strips = flattened
                }
                let needsDisk = strips.contains {
                    if case .disk = $0.payload { return true }
                    return false
                }
                let lease = needsDisk ? acquireReaderLeaseLocked(&state) : nil
                return (false, strips, state.totalHeight, lease)
            }
            defer { releaseReaderLease(snapshot.lease) }

            guard !snapshot.purged else { return nil }
            let finalHeight = validHeaderH + snapshot.totalStripHeight + validFooterH
            guard width > 0, finalHeight > 0, maxWidth > 0, maxHeight > 0 else { return nil }

            var spans: [RowSpan] = []
            spans.reserveCapacity(snapshot.orderedStrips.count + 2)
            var y = 0
            if validHeaderH > 0, let headerRGBA {
                spans.append(RowSpan(startY: y, height: validHeaderH, payload: .memory(headerRGBA)))
                y += validHeaderH
            }
            for entry in snapshot.orderedStrips {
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
                    try Self.copyPayloadSlice(
                        span.payload,
                        byteOffset: (span.rowOffset + (overlapStart - span.startY)) * bytesPerRow,
                        byteCount: (overlapEnd - overlapStart) * bytesPerRow,
                        into: dstBase.advanced(by: (overlapStart - cropStartY) * bytesPerRow),
                        lease: snapshot.lease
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
    }

    public func seal() throws {
        if hasProvisionalStrips {
            try commitProvisionalQueue()
        }
        let resumes: [CheckedContinuation<Void, Never>] = try lock.withLock { state in
            guard !state.isPurged else { throw StripStagingError.sessionPurged }
            if let error = state.terminalError { throw error }
            guard !state.isSealed else { return [] }
            state.isSealed = true
            state.sessionGeneration &+= 1
            return backpressureWaitersToResumeLocked(&state)
        }
        resumeBackpressureWaiters(resumes)
    }

    public func createSnapshot(
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0
    ) throws -> StripAssemblySnapshot {
        if let cached = lock.withLock({ sealedSpansLocked($0) }) {
            return StripAssemblySnapshot(
                totalHeight: cached.reduce(0) { $0 + $1.height },
                spans: cached,
                lease: nil
            )
        }
        try seal()
        let validHeaderH = (headerRGBA != nil && headerHeight > 0 && headerRGBA?.count == headerHeight * bytesPerRow) ? headerHeight : 0
        let validFooterH = (footerRGBA != nil && footerHeight > 0 && footerRGBA?.count == footerHeight * bytesPerRow) ? footerHeight : 0
        let result = try lock.withLock { state in
            guard !state.isPurged else { throw StripStagingError.sessionPurged }
            if let error = state.terminalError { throw error }
            let strips = Array(state.headStrips.reversed()) + state.tailStrips
            let finalHeight = validHeaderH + state.totalHeight + validFooterH
            guard finalHeight > 0 else { throw StripStagingError.imageAssemblyFailed }
            var pieceSpans: [(height: Int, rowOffset: Int, payload: Payload)] = []
            for entry in strips {
                for piece in entry.pieces {
                    pieceSpans.append((piece.height, piece.rowOffset, try snapshotPayloadForAssembly(piece.payload)))
                }
            }
            let needsDisk = pieceSpans.contains {
                if case .disk = $0.payload { return true }
                return false
            }
            let lease = needsDisk ? acquireReaderLeaseLocked(&state) : nil
            guard !needsDisk || lease != nil else { throw StripStagingError.diskMapFailed }

            var spans: [RowSpan] = []
            spans.reserveCapacity(pieceSpans.count + 2)
            var y = 0
            if validHeaderH > 0, let headerRGBA {
                spans.append(RowSpan(startY: y, height: validHeaderH, rowOffset: 0, payload: .memory(headerRGBA)))
                y += validHeaderH
            }
            for item in pieceSpans {
                spans.append(RowSpan(startY: y, height: item.height, rowOffset: item.rowOffset, payload: item.payload))
                y += item.height
            }
            if validFooterH > 0, let footerRGBA {
                spans.append(RowSpan(startY: y, height: validFooterH, rowOffset: 0, payload: .memory(footerRGBA)))
            }
            for idx in state.headStrips.indices {
                for pIdx in state.headStrips[idx].pieces.indices where Self.pixelData(state.headStrips[idx].pieces[pIdx].payload) != nil {
                    state.headStrips[idx].pieces[pIdx].payload = .empty
                }
            }
            for idx in state.tailStrips.indices {
                for pIdx in state.tailStrips[idx].pieces.indices where Self.pixelData(state.tailStrips[idx].pieces[pIdx].payload) != nil {
                    state.tailStrips[idx].pieces[pIdx].payload = .empty
                }
            }
            let snapshot = StripAssemblySnapshot(totalHeight: finalHeight, spans: spans, lease: lease)
            return (snapshot, backpressureWaitersToResumeLocked(&state))
        }
        resumeBackpressureWaiters(result.1)
        return result.0
    }

    func snapshotPayloadForAssembly(_ payload: Payload) throws -> Payload {
        switch payload {
        case .memory(let data), .queued(_, let data), .writing(_, let data):
            .memory(data)
        case .disk:
            payload
        case .failed(let error, _):
            throw error
        case .empty:
            throw StripStagingError.imageAssemblyFailed
        }
    }

    func sealedSpansLocked(_ state: State) -> [RowSpan]? {
        if let image = state.sealedFullImage, let data = image.dataProvider?.data {
            return [RowSpan(startY: 0, height: image.height, payload: .memory(data as Data))]
        }
        guard let tiles = state.sealedTileImages, !tiles.isEmpty else { return nil }
        var spans: [RowSpan] = []
        var y = 0
        for image in tiles {
            guard let data = image.dataProvider?.data else { return nil }
            spans.append(RowSpan(startY: y, height: image.height, payload: .memory(data as Data)))
            y += image.height
        }
        return spans
    }

    public func assembleImage(prependingHeader headerRGBA: Data? = nil, headerHeight: Int = 0, appendingFooter footerRGBA: Data? = nil, footerHeight: Int = 0) throws -> CGImage {
        try assemblyLock.withLock {
            if let cached = lock.withLock({ $0.sealedFullImage }) {
                return cached
            }
            var snapshot = try createSnapshot(
                prependingHeader: headerRGBA,
                headerHeight: headerHeight,
                appendingFooter: footerRGBA,
                footerHeight: footerHeight
            )
            return try assembleImage(from: &snapshot)
        }
    }

    public func assembleImage(from snapshot: inout StripAssemblySnapshot) throws -> CGImage {
        ScrollingBaselineProbe.record(.assembleTotal, isStart: true)
        defer { ScrollingBaselineProbe.record(.assembleTotal, isStart: false) }
        let lease = snapshot.lease
        defer { releaseReaderLease(lease) }

        var assembled = Data(count: snapshot.totalHeight * bytesPerRow)
        try assembled.withUnsafeMutableBytes { outRaw in
            guard let dstBase = outRaw.baseAddress else { throw StripStagingError.imageAssemblyFailed }
            for idx in snapshot.spans.indices {
                let span = snapshot.spans[idx]
                try Self.copyPayloadSlice(
                    span.payload,
                    byteOffset: span.rowOffset * bytesPerRow,
                    byteCount: span.height * bytesPerRow,
                    into: dstBase.advanced(by: span.startY * bytesPerRow),
                    lease: lease
                )
                snapshot.spans[idx].payload = .empty
            }
        }
        ScrollingBaselineProbe.record(.imageAssembly, isStart: true, bytes: assembled.count)
        defer { ScrollingBaselineProbe.record(.imageAssembly, isStart: false) }
        let image = try makeSRGBImage(from: assembled, width: width, height: snapshot.totalHeight)
        lock.withLock { state in
            if state.isSealed, !state.isPurged {
                state.sealedFullImage = image
            }
        }
        return image
    }

    public func assembleTiles(tileHeight: Int = 4096, prependingHeader headerRGBA: Data? = nil, headerHeight: Int = 0, appendingFooter footerRGBA: Data? = nil, footerHeight: Int = 0) throws -> [CGImage] {
        let clampedTileHeight = max(256, tileHeight)
        return try assemblyLock.withLock {
            if let cached = lock.withLock({ state in
                state.sealedTileHeight == clampedTileHeight ? state.sealedTileImages : nil
            }) {
                return cached
            }
            var snapshot = try createSnapshot(
                prependingHeader: headerRGBA,
                headerHeight: headerHeight,
                appendingFooter: footerRGBA,
                footerHeight: footerHeight
            )
            return try assembleTiles(tileHeight: clampedTileHeight, from: &snapshot)
        }
    }

    public func assembleTiles(tileHeight: Int = 4096, from snapshot: inout StripAssemblySnapshot) throws -> [CGImage] {
        let clampedTileHeight = max(256, tileHeight)
        let lease = snapshot.lease
        defer { releaseReaderLease(lease) }

        var tiles: [CGImage] = []
        var tileStartY = 0
        while tileStartY < snapshot.totalHeight {
            let currentTileH = min(clampedTileHeight, snapshot.totalHeight - tileStartY)
            let tileEndY = tileStartY + currentTileH
            var tileData = Data(count: currentTileH * bytesPerRow)
            try tileData.withUnsafeMutableBytes { tileRaw in
                guard let dstBase = tileRaw.baseAddress else { throw StripStagingError.imageAssemblyFailed }
                for idx in snapshot.spans.indices {
                    let span = snapshot.spans[idx]
                    let overlapStart = max(tileStartY, span.startY)
                    let overlapEnd = min(tileEndY, span.startY + span.height)
                    guard overlapEnd > overlapStart else { continue }
                    try Self.copyPayloadSlice(
                        span.payload,
                        byteOffset: (span.rowOffset + (overlapStart - span.startY)) * bytesPerRow,
                        byteCount: (overlapEnd - overlapStart) * bytesPerRow,
                        into: dstBase.advanced(by: (overlapStart - tileStartY) * bytesPerRow),
                        lease: lease
                    )
                    if overlapEnd == span.startY + span.height, Self.pixelData(span.payload) != nil {
                        snapshot.spans[idx].payload = .empty
                    }
                }
            }
            tiles.append(try makeSRGBImage(from: tileData, width: width, height: currentTileH))
            tileStartY = tileEndY
        }
        let assembledTiles = tiles
        lock.withLock { state in
            if state.isSealed, !state.isPurged {
                state.sealedTileImages = assembledTiles
                state.sealedTileHeight = clampedTileHeight
            }
        }
        return assembledTiles
    }

    public func streamRowBands(
        bandHeight: Int = 256,
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0,
        consumer: (Int, Int, UnsafeBufferPointer<UInt8>) throws -> Void
    ) throws {
        let clampedBandH = max(1, bandHeight)
        try assemblyLock.withLockUnchecked {
            var snapshot = try createSnapshot(
                prependingHeader: headerRGBA,
                headerHeight: headerHeight,
                appendingFooter: footerRGBA,
                footerHeight: footerHeight
            )
            let lease = snapshot.lease
            defer { releaseReaderLease(lease) }

            let allocRows = min(clampedBandH, snapshot.totalHeight)
            var bandBuffer = [UInt8](repeating: 0, count: allocRows * bytesPerRow)
            var bandStartY = 0
            while bandStartY < snapshot.totalHeight {
                let currentH = min(clampedBandH, snapshot.totalHeight - bandStartY)
                let bandEndY = bandStartY + currentH
                try bandBuffer.withUnsafeMutableBytes { outRaw in
                    guard let dstBase = outRaw.baseAddress else { throw StripStagingError.imageAssemblyFailed }
                    for idx in snapshot.spans.indices {
                        let span = snapshot.spans[idx]
                        let overlapStart = max(bandStartY, span.startY)
                        let overlapEnd = min(bandEndY, span.startY + span.height)
                        guard overlapEnd > overlapStart else { continue }
                        try Self.copyPayloadSlice(
                            span.payload,
                            byteOffset: (span.rowOffset + (overlapStart - span.startY)) * bytesPerRow,
                            byteCount: (overlapEnd - overlapStart) * bytesPerRow,
                            into: dstBase.advanced(by: (overlapStart - bandStartY) * bytesPerRow),
                            lease: lease
                        )
                        if overlapEnd == span.startY + span.height, Self.pixelData(span.payload) != nil {
                            snapshot.spans[idx].payload = .empty
                        }
                    }
                }
                let byteCount = currentH * bytesPerRow
                try bandBuffer.withUnsafeBufferPointer { rawBuf in
                    guard let base = rawBuf.baseAddress else { throw StripStagingError.imageAssemblyFailed }
                    try consumer(bandStartY, currentH, UnsafeBufferPointer(start: base, count: byteCount))
                }
                bandStartY = bandEndY
            }
        }
    }


    func mergedThumbnailPrefix(_ slices: [ThumbnailSlice], keepTrailing: Int) -> [ThumbnailSlice] {
        let prefixCount = slices.count - keepTrailing
        guard prefixCount > 12 else { return slices }
        let prefix = slices[0..<prefixCount]
        guard let thumbW = prefix.first?.width, thumbW > 0 else { return slices }
        let rawH = prefix.reduce(0) { $0 + $1.height }
        let totalSourceH = prefix.reduce(0) { $0 + $1.sourceHeight }
        guard rawH > 0 else { return slices }

        var mergedData = Data(capacity: thumbW * rawH * 4)
        for slice in prefix {
            mergedData.append(slice.pixels)
        }
        let merged = ThumbnailSlice(pixels: mergedData, width: thumbW, height: rawH, sourceHeight: totalSourceH)
        return [merged] + slices[prefixCount...]
    }

    func rescaleThumbnailSlice(_ slice: ThumbnailSlice, toWidth newThumbW: Int, scale: Double) -> ThumbnailSlice {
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

    func compactAndNormalizeThumbnailsIfNeeded() {
        while true {
            let plan = lock.withLock { state -> ThumbnailMaintenance? in
                let needsMerge = state.tailThumbnailSlices.count - max(2, maxInMemoryReferenceStrips) > 12
                    || state.headThumbnailSlices.count - max(1, maxInMemoryReferenceStrips) > 12
                let totalHeight = state.headThumbnailSlices.reduce(0) { $0 + $1.height }
                    + state.tailThumbnailSlices.reduce(0) { $0 + $1.height }
                guard !state.isPurged, needsMerge || (totalHeight > maxThumbnailHeight * 2 && state.thumbWidth > 24) else {
                    return nil
                }
                return ThumbnailMaintenance(
                    revision: state.thumbnailRevision,
                    head: state.headThumbnailSlices,
                    tail: state.tailThumbnailSlices,
                    scale: state.thumbScale,
                    width: state.thumbWidth
                )
            }
            guard let plan else { return }

            var head = mergedThumbnailPrefix(plan.head, keepTrailing: max(1, maxInMemoryReferenceStrips))
            var tail = mergedThumbnailPrefix(plan.tail, keepTrailing: max(2, maxInMemoryReferenceStrips))
            var scale = plan.scale
            var thumbWidth = plan.width
            var totalHeight = head.reduce(0) { $0 + $1.height } + tail.reduce(0) { $0 + $1.height }
            while totalHeight > maxThumbnailHeight * 2 && thumbWidth > 24 {
                scale *= 0.5
                thumbWidth = max(24, Int((Double(width) * scale).rounded()))
                head = head.map { rescaleThumbnailSlice($0, toWidth: thumbWidth, scale: scale) }
                tail = tail.map { rescaleThumbnailSlice($0, toWidth: thumbWidth, scale: scale) }
                let newHeight = head.reduce(0) { $0 + $1.height } + tail.reduce(0) { $0 + $1.height }
                if newHeight >= totalHeight { break }
                totalHeight = newHeight
            }

            let nextHead = head
            let nextTail = tail
            let nextScale = scale
            let nextWidth = thumbWidth
            let applied = lock.withLock { state in
                guard !state.isPurged, state.thumbnailRevision == plan.revision else { return false }
                state.headThumbnailSlices = nextHead
                state.tailThumbnailSlices = nextTail
                state.thumbScale = nextScale
                state.thumbWidth = nextWidth
                state.thumbnailRevision += 1
                return true
            }
            if applied { return }
        }
    }

    static func isPureMemoryEntry(_ entry: StripEntry) -> Bool {
        !entry.pieces.isEmpty && entry.pieces.allSatisfy {
            if case .memory = $0.payload { return true }
            return false
        }
    }

    func materializePureMemoryPixels(_ entry: StripEntry) throws -> Data {
        guard !entry.pieces.isEmpty else { throw StripStagingError.stripOutOfRange }
        if entry.pieces.count == 1 {
            let piece = entry.pieces[0]
            guard case .memory(let data) = piece.payload else { throw StripStagingError.stripOutOfRange }
            let startByte = piece.rowOffset * bytesPerRow
            let endByte = startByte + piece.height * bytesPerRow
            return (startByte == 0 && endByte == data.count) ? data : Data(data[startByte..<endByte])
        }
        var combined = Data(capacity: entry.height * bytesPerRow)
        for piece in entry.pieces {
            guard case .memory(let data) = piece.payload else { throw StripStagingError.stripOutOfRange }
            let startByte = piece.rowOffset * bytesPerRow
            let endByte = startByte + piece.height * bytesPerRow
            combined.append(data[startByte..<endByte])
        }
        return combined
    }

    func makeSpillSnapshotsLocked(_ state: inout State) throws -> [SpillSnapshot] {
        guard inMemoryHeight(state) > spillThresholdPixels else { return [] }
        try ensureActiveLocked(state)
        let keepTail = max(2, maxInMemoryReferenceStrips)
        let keepHead = max(1, maxInMemoryReferenceStrips / 2)
        var snapshots: [SpillSnapshot] = []

        let tailMem = state.tailStrips.indices.filter { idx in
            let entry = state.tailStrips[idx]
            return Self.isPureMemoryEntry(entry)
        }
        if tailMem.count > keepTail {
            snapshots.append(contentsOf: try makeSpillSnapshotsLocked(
                isHead: false,
                memIndices: Array(tailMem.prefix(tailMem.count - keepTail)),
                state: &state
            ))
        }

        let headMem = state.headStrips.indices.filter { idx in
            let entry = state.headStrips[idx]
            return Self.isPureMemoryEntry(entry)
        }
        if headMem.count > keepHead {
            snapshots.append(contentsOf: try makeSpillSnapshotsLocked(
                isHead: true,
                memIndices: Array(headMem.prefix(headMem.count - keepHead)),
                state: &state
            ))
        }
        return snapshots
    }

    func makeSpillSnapshotsLocked(
        isHead: Bool,
        memIndices: [Int],
        state: inout State
    ) throws -> [SpillSnapshot] {
        guard !memIndices.isEmpty else { return [] }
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

        var snapshots: [SpillSnapshot] = []
        for run in runs.reversed() {
            let generation = state.sessionGeneration
            let spillSeq = state.nextSpillSeq
            guard spillSeq != 0 else { throw StripStagingError.diskWriteFailed }
            state.nextSpillSeq &+= 1
            let orderedIndices = isHead ? Array(run.reversed()) : Array(run)
            var members: [SpillMember] = []
            members.reserveCapacity(run.count)
            var totalHeight = 0
            var totalBytes = 0
            for idx in orderedIndices {
                let entry = isHead ? state.headStrips[idx] : state.tailStrips[idx]
                let sliceData = try materializePureMemoryPixels(entry)
                members.append(SpillMember(
                    identity: StripOCCIdentity(
                        sessionGeneration: generation,
                        stripID: entry.id,
                        contentVersion: entry.contentVersion
                    ),
                    height: entry.height,
                    pixels: sliceData
                ))
                totalHeight += entry.height
                totalBytes += sliceData.count
            }
            for idx in run {
                let entry = isHead ? state.headStrips[idx] : state.tailStrips[idx]
                let sliceData = try materializePureMemoryPixels(entry)
                let queuedPiece = RowPiece(rowOffset: 0, height: entry.height, payload: .queued(spillSeq: spillSeq, pixels: sliceData))
                if isHead {
                    state.headStrips[idx].pieces = [queuedPiece]
                } else {
                    state.tailStrips[idx].pieces = [queuedPiece]
                }
            }
            state.activeWriters += 1
            snapshots.append(SpillSnapshot(
                sessionGeneration: generation,
                spillSeq: spillSeq,
                isHead: isHead,
                members: members,
                totalHeight: totalHeight,
                totalBytes: totalBytes
            ))
        }
        return snapshots
    }

    func scheduleSpillSnapshots(_ snapshots: [SpillSnapshot]) {
        for snapshot in snapshots {
            diskWriterQueue.async {
                self.processSpillSnapshot(snapshot)
            }
        }
    }

    func processSpillSnapshot(_ snapshot: SpillSnapshot) {
        defer { releaseWriterLeaseAsync() }
        do {
            guard beginWriting(snapshot) else { return }
            let context = try ensureWriterContext(sessionGeneration: snapshot.sessionGeneration)
            let baseOffset = try reserveWriteOffset(snapshot: snapshot, context: context)
            let span = try writeEncryptedSpan(
                sources: snapshot.members.map(\.pixels),
                spillSeq: snapshot.spillSeq,
                baseOffset: baseOffset,
                context: context
            )
            completeWriting(snapshot, span: span)
        } catch {
            failWriting(snapshot, error: error)
        }
    }

    func releaseWriterLeaseAsync() {
        diskWriterQueue.async {
            self.releaseWriterLease()
        }
    }

    func beginWriting(_ snapshot: SpillSnapshot) -> Bool {
        lock.withLock { state in
            guard !state.isPurged, !state.isSealed, state.terminalError == nil,
                  state.sessionGeneration == snapshot.sessionGeneration,
                  let indices = matchingIndicesLocked(snapshot, state: state) else { return false }
            let members = membersInStorageOrder(snapshot)
            for (idx, member) in zip(indices, members) {
                let entry = isHead(snapshot) ? state.headStrips[idx] : state.tailStrips[idx]
                guard entry.pieces.count == 1,
                      case .queued(let spillSeq, _) = entry.pieces[0].payload,
                      spillSeq == snapshot.spillSeq,
                      entry.contentVersion == member.identity.contentVersion else { return false }
            }
            for idx in indices {
                let entry = isHead(snapshot) ? state.headStrips[idx] : state.tailStrips[idx]
                guard entry.pieces.count == 1, case .queued(let spillSeq, let data) = entry.pieces[0].payload else { return false }
                let writingPiece = RowPiece(rowOffset: 0, height: entry.pieces[0].height, payload: .writing(spillSeq: spillSeq, pixels: data))
                if isHead(snapshot) {
                    state.headStrips[idx].pieces = [writingPiece]
                } else {
                    state.tailStrips[idx].pieces = [writingPiece]
                }
            }
            return true
        }
    }

    func ensureWriterContext(sessionGeneration: Int) throws -> WriterContext {
        if let context = lock.withLock({ state -> WriterContext? in
            guard !state.isPurged, !state.isSealed, state.terminalError == nil,
                  state.sessionGeneration == sessionGeneration,
                  state.backingFD >= 0, let key = state.sessionKey,
                  state.sessionSalt.count == Self.sessionSaltByteCount else { return nil }
            return WriterContext(fd: state.backingFD, key: key, sessionSalt: state.sessionSalt)
        }) {
            return context
        }

        do {
            try FileManager.default.createDirectory(
                at: stagingDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(stagingDirectoryURL.path, 0o700)
        } catch {
            throw StripStagingError.diskWriteFailed
        }

        let fileURL = stagingDirectoryURL.appendingPathComponent("session-\(UUID().uuidString).enc")
        let fd = open(fileURL.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: stagingDirectoryURL)
            throw StripStagingError.diskWriteFailed
        }
        let unlinked = unlinkHandler?(fileURL.path) ?? (Darwin.unlink(fileURL.path) == 0)
        guard unlinked else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(fileURL.path)
            try? FileManager.default.removeItem(at: stagingDirectoryURL)
            throw StripStagingError.diskWriteFailed
        }
        _ = Darwin.rmdir(stagingDirectoryURL.path)

        var salt = Data(count: Self.sessionSaltByteCount)
        let saltStatus = salt.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, Self.sessionSaltByteCount, base)
        }
        guard saltStatus == errSecSuccess else {
            _ = Darwin.close(fd)
            throw StripStagingError.diskWriteFailed
        }
        let key = SymmetricKey(size: .bits256)
        let sessionSalt = salt
        let context = WriterContext(fd: fd, key: key, sessionSalt: sessionSalt)
        let installed = lock.withLock { state in
            guard !state.isPurged, !state.isSealed, state.terminalError == nil,
                  state.sessionGeneration == sessionGeneration else { return false }
            state.backingFD = fd
            state.sessionKey = key
            state.sessionSalt = sessionSalt
            return true
        }
        guard installed else {
            _ = Darwin.close(fd)
            throw StripStagingError.sessionPurged
        }
        return context
    }

    func reserveWriteOffset(snapshot: SpillSnapshot, context: WriterContext) throws -> UInt64 {
        try lock.withLock { state in
            guard !state.isPurged, !state.isSealed, state.terminalError == nil,
                  state.sessionGeneration == snapshot.sessionGeneration,
                  state.backingFD == context.fd else { throw StripStagingError.diskWriteFailed }
            let baseOffset = state.nextWriteOffset
            let chunkCount = (snapshot.totalBytes + chunkPlaintextSize - 1) / chunkPlaintextSize
            state.nextWriteOffset += UInt64(snapshot.totalBytes + chunkCount * Self.gcmTagByteCount)
            return baseOffset
        }
    }

    func completeWriting(_ snapshot: SpillSnapshot, span: DiskSpan) {
        lock.withLock { state in
            guard !state.isPurged, !state.isSealed, state.terminalError == nil,
                  state.sessionGeneration == snapshot.sessionGeneration,
                  let indices = matchingIndicesLocked(snapshot, state: state) else { return }
            let members = membersInStorageOrder(snapshot)
            for (idx, member) in zip(indices, members) {
                let entry = isHead(snapshot) ? state.headStrips[idx] : state.tailStrips[idx]
                guard entry.pieces.count == 1,
                      case .writing(let spillSeq, _) = entry.pieces[0].payload,
                      spillSeq == snapshot.spillSeq,
                      entry.contentVersion == member.identity.contentVersion else { return }
            }
            if indices.count == 1, let idx = indices.first {
                let entry = isHead(snapshot) ? state.headStrips[idx] : state.tailStrips[idx]
                let diskPiece = RowPiece(rowOffset: 0, height: entry.height, payload: .disk(span))
                if isHead(snapshot) {
                    state.headStrips[idx].pieces = [diskPiece]
                } else {
                    state.tailStrips[idx].pieces = [diskPiece]
                }
            } else if let first = indices.first, let last = indices.last {
                let merged = StripEntry(id: UUID(), height: snapshot.totalHeight, payload: .disk(span))
                if isHead(snapshot) {
                    state.headStrips.replaceSubrange(first...last, with: [merged])
                } else {
                    state.tailStrips.replaceSubrange(first...last, with: [merged])
                }
            }
        }
    }

    func failWriting(_ snapshot: SpillSnapshot, error: Error) {
        let failure = (error as? StripStagingError) ?? .diskWriteFailed
        let outcome: (callback: (@Sendable (StripStagingError) -> Void)?, resumes: [CheckedContinuation<Void, Never>]) = lock.withLock { state in
            guard !state.isPurged, state.sessionGeneration == snapshot.sessionGeneration else { return (nil, []) }
            let shouldNotify = state.terminalError == nil
            if shouldNotify {
                state.terminalError = failure
            }
            for isHead in [false, true] {
                var entries = isHead ? state.headStrips : state.tailStrips
                for idx in entries.indices {
                    var mutated = false
                    for pIdx in entries[idx].pieces.indices {
                        switch entries[idx].pieces[pIdx].payload {
                        case .queued(_, let data), .writing(_, let data):
                            entries[idx].pieces[pIdx].payload = .failed(failure, pixels: data)
                            mutated = true
                        case .empty, .memory, .disk, .failed:
                            break
                        }
                    }
                    if mutated {
                        entries[idx].contentVersion += 1
                    }
                }
                if isHead {
                    state.headStrips = entries
                } else {
                    state.tailStrips = entries
                }
            }
            state.sessionGeneration &+= 1
            return (shouldNotify ? state.onFailure : nil, backpressureWaitersToResumeLocked(&state))
        }
        resumeBackpressureWaiters(outcome.resumes)
        outcome.callback?(failure)
    }

    func releaseWriterLease() {
        let resumes = lock.withLock { state in
            if state.activeWriters > 0 {
                state.activeWriters -= 1
            }
            return backpressureWaitersToResumeLocked(&state)
        }
        resumeBackpressureWaiters(resumes)
        checkAndPerformPhysicalClose()
    }

    func isHead(_ snapshot: SpillSnapshot) -> Bool {
        snapshot.isHead
    }

    func membersInStorageOrder(_ snapshot: SpillSnapshot) -> [SpillMember] {
        snapshot.isHead ? Array(snapshot.members.reversed()) : snapshot.members
    }

    func matchingIndicesLocked(_ snapshot: SpillSnapshot, state: State) -> [Int]? {
        let entries = snapshot.isHead ? state.headStrips : state.tailStrips
        let members = membersInStorageOrder(snapshot)
        guard let firstID = members.first?.identity.stripID,
              let first = entries.firstIndex(where: { $0.id == firstID }),
              first + members.count <= entries.count else { return nil }
        let indices = Array(first..<(first + members.count))
        for (idx, member) in zip(indices, members) {
            guard entries[idx].id == member.identity.stripID,
                  entries[idx].contentVersion == member.identity.contentVersion else { return nil }
        }
        return indices
    }

    func writeEncryptedSpan(
        sources: [Data],
        spillSeq: UInt64,
        baseOffset: UInt64,
        context: WriterContext
    ) throws -> DiskSpan {
        let fd = context.fd
        let key = context.key
        let salt = context.sessionSalt
        let totalPlaintextBytes = sources.reduce(0) { $0 + $1.count }
        guard totalPlaintextBytes > 0 else { throw StripStagingError.invalidDimensions }
        let scratchPeakBytes = chunkPlaintextSize + 2 * (chunkPlaintextSize + Self.gcmTagByteCount)
        ScrollingBaselineProbe.record(.encryptionWrite, isStart: true, bytes: totalPlaintextBytes, scratchBytes: scratchPeakBytes)
        defer { ScrollingBaselineProbe.record(.encryptionWrite, isStart: false) }

        let chunkLimit = chunkPlaintextSize
        var scratch = Data(count: chunkLimit)
        var scratchFilled = 0
        var chunkIndex: UInt32 = 0
        var writeCursor = baseOffset

        func flushScratch() throws {
            guard scratchFilled > 0 else { return }
            let nonce = Self.makeNonce(spillSeq: spillSeq, chunkIndex: chunkIndex)
            let aad = Self.makeAAD(salt: salt, spillSeq: spillSeq, chunkIndex: chunkIndex, baseOffset: baseOffset)
            let sealed: AES.GCM.SealedBox
            do {
                sealed = try scratch.prefix(scratchFilled).withUnsafeBytes { plainRaw in
                    ScrollingBaselineProbe.record(.aesSeal, isStart: true, bytes: scratchFilled)
                    defer { ScrollingBaselineProbe.record(.aesSeal, isStart: false) }
                    return try AES.GCM.seal(plainRaw, using: key, nonce: nonce, authenticating: aad)
                }
            } catch {
                throw StripStagingError.diskWriteFailed
            }

            var record = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
            record.append(sealed.ciphertext)
            record.append(sealed.tag)

            let wrote = record.withUnsafeBytes { recRaw -> Bool in
                guard let base = recRaw.baseAddress else { return false }
                beforeWriteHandler?()
                ScrollingBaselineProbe.beforeWrite()
                return Self.pwriteAll(fd: fd, buffer: base, count: record.count, offset: writeCursor)
            }
            guard wrote else {
                throw StripStagingError.diskWriteFailed
            }

            writeCursor += UInt64(record.count)
            chunkIndex &+= 1
            scratchFilled = 0
        }

        for source in sources {
            var sourceOffset = 0
            while sourceOffset < source.count {
                let take = min(chunkLimit - scratchFilled, source.count - sourceOffset)
                scratch.replaceSubrange(
                    scratchFilled..<(scratchFilled + take),
                    with: source[sourceOffset..<(sourceOffset + take)]
                )
                scratchFilled += take
                sourceOffset += take
                if scratchFilled == chunkLimit {
                    try flushScratch()
                }
            }
        }
        try flushScratch()

        let encryptedBytes = writeCursor - baseOffset
        return DiskSpan(
            spillSeq: spillSeq,
            baseOffset: baseOffset,
            plaintextByteCount: totalPlaintextBytes,
            encryptedByteCount: encryptedBytes,
            chunkPlaintextSize: chunkLimit
        )
    }


    func readPiecesRowSlice(_ pieces: [RowPiece], startRow: Int, rowCount: Int) throws -> Data {
        guard startRow >= 0, rowCount >= 0 else { throw StripStagingError.stripOutOfRange }
        guard rowCount > 0 else { return Data() }
        let requestEnd = startRow + rowCount
        var needsDisk = false
        var cursor = 0
        for piece in pieces {
            let pieceEnd = cursor + piece.height
            if pieceEnd > startRow && cursor < requestEnd {
                if case .disk = piece.payload { needsDisk = true; break }
            }
            cursor = pieceEnd
        }
        let lease: ReaderLease?
        if needsDisk {
            lease = try lock.withLock { state in
                guard !state.isPurged, let l = acquireReaderLeaseLocked(&state) else {
                    throw StripStagingError.diskMapFailed
                }
                return l
            }
        } else {
            lease = nil
        }
        defer { releaseReaderLease(lease) }

        var buffer = Data(count: rowCount * bytesPerRow)
        try buffer.withUnsafeMutableBytes { outRaw in
            guard let dstBase = outRaw.baseAddress else { throw StripStagingError.diskMapFailed }
            var pieceStart = 0
            for piece in pieces {
                let pieceEnd = pieceStart + piece.height
                let overlapStart = max(startRow, pieceStart)
                let overlapEnd = min(requestEnd, pieceEnd)
                if overlapEnd > overlapStart {
                    try Self.copyPayloadSlice(
                        piece.payload,
                        byteOffset: (piece.rowOffset + (overlapStart - pieceStart)) * bytesPerRow,
                        byteCount: (overlapEnd - overlapStart) * bytesPerRow,
                        into: dstBase.advanced(by: (overlapStart - startRow) * bytesPerRow),
                        lease: lease
                    )
                }
                pieceStart = pieceEnd
            }
        }
        return buffer
    }

    static func copyPayloadSlice(
        _ payload: Payload,
        byteOffset: Int,
        byteCount: Int,
        into dst: UnsafeMutableRawPointer,
        lease: ReaderLease?
    ) throws {
        guard byteOffset >= 0, byteCount >= 0 else { throw StripStagingError.stripOutOfRange }
        guard byteCount > 0 else { return }

        switch payload {
        case .empty:
            throw StripStagingError.stripOutOfRange
        case .memory, .queued, .writing, .failed:
            guard let data = pixelData(payload), byteOffset + byteCount <= data.count else {
                throw StripStagingError.stripOutOfRange
            }
            data.withUnsafeBytes {
                if let src = $0.baseAddress {
                    memcpy(dst, src.advanced(by: byteOffset), byteCount)
                }
            }
        case .disk(let span):
            guard byteOffset + byteCount <= span.plaintextByteCount else { throw StripStagingError.stripOutOfRange }
            guard let lease, lease.fd >= 0 else { throw StripStagingError.diskMapFailed }

            lease.onBeforePread?()
            ScrollingBaselineProbe.record(.decryptionRead, isStart: true, bytes: byteCount)
            defer { ScrollingBaselineProbe.record(.decryptionRead, isStart: false) }

            let chunkPlainLimit = span.chunkPlaintextSize
            let chunkStride = UInt64(chunkPlainLimit + gcmTagByteCount)
            let firstChunk = byteOffset / chunkPlainLimit
            let lastChunk = (byteOffset + byteCount - 1) / chunkPlainLimit
            let requestEnd = byteOffset + byteCount

            var encryptedScratch = Data(count: chunkPlainLimit + gcmTagByteCount)

            for chunkInt in firstChunk...lastChunk {
                let chunkPlainStart = chunkInt * chunkPlainLimit
                let chunkPlainEnd = min(span.plaintextByteCount, chunkPlainStart + chunkPlainLimit)
                let chunkPlainLen = chunkPlainEnd - chunkPlainStart
                let recordLen = chunkPlainLen + gcmTagByteCount
                let recordOffset = span.baseOffset + UInt64(chunkInt) * chunkStride

                let readOK = encryptedScratch.withUnsafeMutableBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    return preadAll(fd: lease.fd, buffer: base, count: recordLen, offset: recordOffset)
                }
                guard readOK else { throw StripStagingError.diskMapFailed }

                let chunkIndex = UInt32(chunkInt)
                let nonce = makeNonce(spillSeq: span.spillSeq, chunkIndex: chunkIndex)
                let aad = makeAAD(salt: lease.sessionSalt, spillSeq: span.spillSeq, chunkIndex: chunkIndex, baseOffset: span.baseOffset)

                let decrypted: Data
                do {
                    let ciphertext = encryptedScratch[0..<chunkPlainLen]
                    let tag = encryptedScratch[chunkPlainLen..<recordLen]
                    let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
                    decrypted = try AES.GCM.open(box, using: lease.key, authenticating: aad)
                } catch {
                    throw StripStagingError.diskMapFailed
                }

                let copyStart = max(byteOffset, chunkPlainStart)
                let copyEnd = min(requestEnd, chunkPlainEnd)
                let copyLen = copyEnd - copyStart
                let srcOffset = copyStart - chunkPlainStart
                let dstOffset = copyStart - byteOffset
                decrypted.withUnsafeBytes { decRaw in
                    if let srcBase = decRaw.baseAddress {
                        memcpy(dst.advanced(by: dstOffset), srcBase.advanced(by: srcOffset), copyLen)
                    }
                }
            }
        }
    }

    static func makeNonce(spillSeq: UInt64, chunkIndex: UInt32) -> AES.GCM.Nonce {
        var bytes = Data(capacity: 12)
        var seqBE = spillSeq.bigEndian
        var idxBE = chunkIndex.bigEndian
        withUnsafeBytes(of: &seqBE) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &idxBE) { bytes.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: bytes)
    }

    static func makeAAD(salt: Data, spillSeq: UInt64, chunkIndex: UInt32, baseOffset: UInt64) -> Data {
        var aad = Data(capacity: salt.count + 20)
        aad.append(salt)
        var seqBE = spillSeq.bigEndian
        var idxBE = chunkIndex.bigEndian
        var offBE = baseOffset.bigEndian
        withUnsafeBytes(of: &seqBE) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: &idxBE) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: &offBE) { aad.append(contentsOf: $0) }
        return aad
    }

    static func pwriteAll(fd: Int32, buffer: UnsafeRawPointer, count: Int, offset: UInt64) -> Bool {
        ScrollingBaselineProbe.record(.diskPwrite, isStart: true, bytes: count)
        defer { ScrollingBaselineProbe.record(.diskPwrite, isStart: false) }
        var written = 0
        while written < count {
            let n = Darwin.pwrite(fd, buffer.advanced(by: written), count - written, off_t(offset) + off_t(written))
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            written += n
        }
        return true
    }

    static func preadAll(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int, offset: UInt64) -> Bool {
        var readTotal = 0
        while readTotal < count {
            let n = Darwin.pread(fd, buffer.advanced(by: readTotal), count - readTotal, off_t(offset) + off_t(readTotal))
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            readTotal += n
        }
        return true
    }

    func makeThumbnailSlice(from rgbaPixels: Data, sourceHeight: Int, scale: Double, thumbWidth: Int) -> ThumbnailSlice? {
        ScrollingBaselineProbe.record(.thumbnail, isStart: true)
        defer { ScrollingBaselineProbe.record(.thumbnail, isStart: false) }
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

    func makeSRGBImage(from data: Data, width: Int, height: Int) throws -> CGImage {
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
