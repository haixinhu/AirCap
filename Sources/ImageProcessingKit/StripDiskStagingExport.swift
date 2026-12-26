import CoreGraphics
import Foundation
import os

extension StripDiskStagingBuffer {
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

    public func assembleImage(
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0
    ) throws -> CGImage {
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

    public func assembleTiles(
        tileHeight: Int = 4096,
        prependingHeader headerRGBA: Data? = nil,
        headerHeight: Int = 0,
        appendingFooter footerRGBA: Data? = nil,
        footerHeight: Int = 0
    ) throws -> [CGImage] {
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
