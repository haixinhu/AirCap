import Accelerate
import CoreGraphics
import Foundation
import os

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
                spans.append(RowSpan(startY: y, height: entry.height, rowOffset: entry.rowOffset, payload: entry.payload))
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

    func sliceThumbnail(_ slice: ThumbnailSlice, fromTop: Bool, newSourceHeight: Int) -> ThumbnailSlice {
        let clampedSourceH = max(1, newSourceHeight)
        let newThumbH = max(1, Int((Double(clampedSourceH) * Double(slice.height) / Double(max(1, slice.sourceHeight))).rounded()))
        if newThumbH >= slice.height {
            return ThumbnailSlice(pixels: slice.pixels, width: slice.width, height: slice.height, sourceHeight: clampedSourceH)
        }
        let targetBytes = newThumbH * slice.width * 4
        let sliced = fromTop
            ? Data(slice.pixels.suffix(targetBytes))
            : Data(slice.pixels.prefix(targetBytes))
        return ThumbnailSlice(pixels: sliced, width: slice.width, height: newThumbH, sourceHeight: clampedSourceH)
    }

    func appendThumbnail(_ oldSlice: ThumbnailSlice, added: ThumbnailSlice) -> ThumbnailSlice {
        var combined = Data(capacity: oldSlice.pixels.count + added.pixels.count)
        combined.append(oldSlice.pixels)
        combined.append(added.pixels)
        return ThumbnailSlice(
            pixels: combined,
            width: oldSlice.width,
            height: oldSlice.height + added.height,
            sourceHeight: oldSlice.sourceHeight + added.sourceHeight
        )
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
}
