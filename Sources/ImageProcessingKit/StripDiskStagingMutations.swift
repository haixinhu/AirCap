import CoreFoundationKit
import Foundation
import os

extension StripDiskStagingBuffer {
    @discardableResult
    public func appendStrip(rgbaPixels: Data, height: Int) throws -> StagedStripMetadata {
        try insertStrip(rgbaPixels: rgbaPixels, height: height, isHead: false)
    }

    @discardableResult
    public func prependStrip(rgbaPixels: Data, height: Int) throws -> StagedStripMetadata {
        try insertStrip(rgbaPixels: rgbaPixels, height: height, isHead: true)
    }

    func insertStrip(rgbaPixels: Data, height: Int, isHead: Bool) throws -> StagedStripMetadata {
        guard height > 0, rgbaPixels.count == height * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        let id = UUID()
        while true {
            let (purged, terminalError, initialScale, initialW) = lock.withLock { ($0.isPurged, $0.terminalError, $0.thumbScale, $0.thumbWidth) }
            guard !purged else { throw StripStagingError.sessionPurged }
            if let terminalError { throw terminalError }
            let prebuiltSlice = makeThumbnailSlice(from: rgbaPixels, sourceHeight: height, scale: initialScale, thumbWidth: initialW)
            let result = try lock.withLock { state -> (StagedStripMetadata, [SpillSnapshot])? in
                try ensureActiveLocked(state)
                guard state.thumbScale == initialScale, state.thumbWidth == initialW else { return nil }
                let entry = StripEntry(id: id, height: height, payload: .memory(rgbaPixels))
                if isHead {
                    state.headStrips.append(entry)
                    if let prebuiltSlice { state.headThumbnailSlices.append(prebuiltSlice) }
                } else {
                    state.tailStrips.append(entry)
                    if let prebuiltSlice { state.tailThumbnailSlices.append(prebuiltSlice) }
                }
                state.totalHeight += height
                state.thumbnailRevision += 1
                let snapshots = try makeSpillSnapshotsLocked(&state)
                let lastEntry = isHead ? state.headStrips.last : state.tailStrips.last
                let isSpilled: Bool = lastEntry?.pieces.contains(where: {
                    if case .disk = $0.payload { return true }
                    return false
                }) ?? false
                return (StagedStripMetadata(id: id, height: height, isSpilledToDisk: isSpilled), snapshots)
            }
            guard let result else { continue }
            scheduleSpillSnapshots(result.1)
            compactAndNormalizeThumbnailsIfNeeded()
            return result.0
        }
    }

    public func stageProvisionalStrip(
        isHead: Bool,
        rgbaPixels: Data,
        height: Int,
        overlapRows: Data? = nil,
        featherRows: Int = 0,
        pendingTrimCount: Int = 0
    ) throws {
        guard height > 0, rgbaPixels.count == height * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        try lock.withLock { state in
            try ensureActiveLocked(state)
            state.provisionalQueue.append(ProvisionalStrip(
                isHead: isHead,
                rgbaPixels: rgbaPixels,
                height: height,
                overlapRows: overlapRows,
                featherRows: featherRows,
                pendingTrimCount: max(0, pendingTrimCount)
            ))
        }
    }

    public func commitProvisionalQueue() throws {
        let queued: [ProvisionalStrip] = try lock.withLock { state in
            try ensureActiveLocked(state)
            let items = state.provisionalQueue
            state.provisionalQueue.removeAll(keepingCapacity: true)
            return items
        }
        for item in queued {
            if item.pendingTrimCount > 0 {
                _ = try trimEdgeRows(item.pendingTrimCount, fromTop: item.isHead)
            }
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

    func trimEdgeRows(_ count: Int, fromTop: Bool) throws -> Data? {
        guard count > 0 else { return nil }
        while true {
            let snapshot = try lock.withLock { state in
                try ensureActiveLocked(state)
                let useHead = fromTop ? !state.headStrips.isEmpty : state.tailStrips.isEmpty
                guard !(useHead ? state.headStrips.isEmpty : state.tailStrips.isEmpty) else {
                    throw StripStagingError.stripOutOfRange
                }
                let idx = fromTop
                    ? (useHead ? state.headStrips.count - 1 : 0)
                    : (useHead ? 0 : state.tailStrips.count - 1)
                let entry = useHead ? state.headStrips[idx] : state.tailStrips[idx]
                guard count < entry.height else { throw StripStagingError.stripOutOfRange }
                let shouldSliceThumb = useHead
                    ? !state.headThumbnailSlices.isEmpty && (fromTop || state.headThumbnailSlices.count == state.headStrips.count)
                    : !state.tailThumbnailSlices.isEmpty && (!fromTop || state.tailThumbnailSlices.count == state.tailStrips.count)
                return (
                    useHead: useHead,
                    entry: entry,
                    shouldSliceThumb: shouldSliceThumb,
                    revision: state.thumbnailRevision
                )
            }

            let sliceStart = fromTop ? 0 : (snapshot.entry.height - count)
            let removed = try readPiecesRowSlice(snapshot.entry.pieces, startRow: sliceStart, rowCount: count)
            let newHeight = snapshot.entry.height - count
            let newPieces = fromTop
                ? Self.slicingPieces(snapshot.entry.pieces, removingFromTop: count)
                : Self.slicingPieces(snapshot.entry.pieces, removingFromBottom: count)

            let outcome: (committed: Bool, resumes: [CheckedContinuation<Void, Never>]) = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard state.thumbnailRevision == snapshot.revision else { return (false, []) }
                let entries = snapshot.useHead ? state.headStrips : state.tailStrips
                guard let idx = entries.firstIndex(where: { $0.id == snapshot.entry.id }),
                      entries[idx].contentVersion == snapshot.entry.contentVersion else { return (false, []) }
                let updated = StripEntry(
                    id: snapshot.entry.id,
                    height: newHeight,
                    contentVersion: snapshot.entry.contentVersion + 1,
                    pieces: newPieces
                )
                if snapshot.useHead {
                    state.headStrips[idx] = updated
                    if snapshot.shouldSliceThumb {
                        let tIdx = fromTop ? state.headThumbnailSlices.count - 1 : 0
                        state.headThumbnailSlices[tIdx] = sliceThumbnail(
                            state.headThumbnailSlices[tIdx],
                            fromTop: fromTop,
                            newSourceHeight: newHeight
                        )
                    }
                } else {
                    state.tailStrips[idx] = updated
                    if snapshot.shouldSliceThumb {
                        let tIdx = fromTop ? 0 : state.tailThumbnailSlices.count - 1
                        state.tailThumbnailSlices[tIdx] = sliceThumbnail(
                            state.tailThumbnailSlices[tIdx],
                            fromTop: fromTop,
                            newSourceHeight: newHeight
                        )
                    }
                }
                state.totalHeight -= count
                state.thumbnailRevision += 1
                return (true, backpressureWaitersToResumeLocked(&state))
            }
            resumeBackpressureWaiters(outcome.resumes)
            if outcome.committed {
                return removed
            }
        }
    }

    public func appendTailRows(_ rowsData: Data, rowCount: Int) throws {
        guard rowCount > 0, rowsData.count == rowCount * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        while true {
            let snapshot = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard let last = state.tailStrips.last else { throw StripStagingError.stripOutOfRange }
                return (entry: last, scale: state.thumbScale, width: state.thumbWidth, revision: state.thumbnailRevision)
            }
            let addedThumb = makeThumbnailSlice(from: rowsData, sourceHeight: rowCount, scale: snapshot.scale, thumbWidth: snapshot.width)
            let outcome: (committed: Bool, resumes: [CheckedContinuation<Void, Never>]) = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard state.thumbnailRevision == snapshot.revision,
                      let idx = state.tailStrips.firstIndex(where: { $0.id == snapshot.entry.id }),
                      state.tailStrips[idx].contentVersion == snapshot.entry.contentVersion else { return (false, []) }
                var updatedPieces = state.tailStrips[idx].pieces.map { piece in
                    var p = piece
                    p.payload = Self.normalizeTouchedPayload(p.payload)
                    return p
                }
                updatedPieces.append(RowPiece(rowOffset: 0, height: rowCount, payload: .memory(rowsData)))
                state.tailStrips[idx] = StripEntry(
                    id: snapshot.entry.id,
                    height: snapshot.entry.height + rowCount,
                    contentVersion: snapshot.entry.contentVersion + 1,
                    pieces: updatedPieces
                )
                state.totalHeight += rowCount
                if let addedThumb {
                    if let oldThumb = state.tailThumbnailSlices.popLast() {
                        state.tailThumbnailSlices.append(appendThumbnail(oldThumb, added: addedThumb))
                    } else {
                        state.tailThumbnailSlices.append(addedThumb)
                    }
                }
                state.thumbnailRevision += 1
                return (true, backpressureWaitersToResumeLocked(&state))
            }
            resumeBackpressureWaiters(outcome.resumes)
            if outcome.committed { return }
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

    func blendEdgeRows(with overlapRows: Data, rowCount: Int, atHead: Bool) throws -> Data? {
        guard rowCount > 0, overlapRows.count == rowCount * bytesPerRow else { return nil }
        while true {
            let snapshot: (useHead: Bool, entry: StripEntry)? = try lock.withLock { state in
                try ensureActiveLocked(state)
                let useHead = atHead ? !state.headStrips.isEmpty : false
                let target: StripEntry? = atHead
                    ? (useHead ? state.headStrips.last : state.tailStrips.first)
                    : state.tailStrips.last
                guard let target, target.height >= rowCount else { return nil }
                return (useHead: useHead, entry: target)
            }
            guard let snapshot else { return nil }

            let startRow = atHead ? 0 : (snapshot.entry.height - rowCount)
            let original = try readPiecesRowSlice(snapshot.entry.pieces, startRow: startRow, rowCount: rowCount)
            var blended = original
            blended.withUnsafeMutableBytes { dstRaw in
                overlapRows.withUnsafeBytes { srcRaw in
                    let dst = dstRaw.bindMemory(to: UInt8.self)
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    for row in 0..<rowCount {
                        let alpha = atHead
                            ? Double(rowCount - row) / Double(rowCount + 1)
                            : Double(row + 1) / Double(rowCount + 1)
                        let invAlpha = 1.0 - alpha
                        let rowOff = row * bytesPerRow
                        for i in 0..<bytesPerRow {
                            let val = Double(dst[rowOff + i]) * invAlpha + Double(src[rowOff + i]) * alpha
                            dst[rowOff + i] = UInt8(min(255, max(0, Int(val.rounded()))))
                        }
                    }
                }
            }
            let blendedPiece = RowPiece(rowOffset: 0, height: rowCount, payload: .memory(blended))
            let newPieces: [RowPiece]
            if atHead {
                newPieces = [blendedPiece] + Self.slicingPieces(snapshot.entry.pieces, removingFromTop: rowCount)
            } else {
                newPieces = Self.slicingPieces(snapshot.entry.pieces, removingFromBottom: rowCount) + [blendedPiece]
            }

            let outcome: (committed: Bool, resumes: [CheckedContinuation<Void, Never>]) = try lock.withLock { state in
                try ensureActiveLocked(state)
                if snapshot.useHead {
                    guard let idx = state.headStrips.firstIndex(where: { $0.id == snapshot.entry.id }),
                          idx == state.headStrips.count - 1,
                          state.headStrips[idx].contentVersion == snapshot.entry.contentVersion else { return (false, []) }
                    state.headStrips[idx].pieces = newPieces
                    state.headStrips[idx].contentVersion += 1
                } else {
                    guard let idx = state.tailStrips.firstIndex(where: { $0.id == snapshot.entry.id }),
                          state.tailStrips[idx].contentVersion == snapshot.entry.contentVersion else { return (false, []) }
                    if atHead {
                        guard idx == 0 else { return (false, []) }
                    } else {
                        guard idx == state.tailStrips.count - 1 else { return (false, []) }
                    }
                    state.tailStrips[idx].pieces = newPieces
                    state.tailStrips[idx].contentVersion += 1
                }
                return (true, backpressureWaitersToResumeLocked(&state))
            }
            resumeBackpressureWaiters(outcome.resumes)
            if outcome.committed { return original }
        }
    }

    public func restoreTailRows(_ originalTail: Data, rowCount: Int) throws {
        guard rowCount > 0, originalTail.count == rowCount * bytesPerRow else {
            throw StripStagingError.invalidDimensions
        }
        while true {
            let snapshot = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard let last = state.tailStrips.last, last.height >= rowCount else {
                    throw StripStagingError.stripOutOfRange
                }
                return last
            }
            let restoredPieces = Self.slicingPieces(snapshot.pieces, removingFromBottom: rowCount)
                + [RowPiece(rowOffset: 0, height: rowCount, payload: .memory(originalTail))]
            let outcome: (committed: Bool, resumes: [CheckedContinuation<Void, Never>]) = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard let idx = state.tailStrips.firstIndex(where: { $0.id == snapshot.id }),
                      state.tailStrips[idx].contentVersion == snapshot.contentVersion else { return (false, []) }
                state.tailStrips[idx].pieces = restoredPieces
                state.tailStrips[idx].contentVersion += 1
                return (true, backpressureWaitersToResumeLocked(&state))
            }
            resumeBackpressureWaiters(outcome.resumes)
            if outcome.committed { return }
        }
    }

    @discardableResult
    public func undoLastStrip() -> Bool {
        lock.withLock { state in
            guard !state.isPurged, !state.isSealed, state.terminalError == nil,
                  state.tailStrips.count > 1 else { return false }
            state.tailStrips[state.tailStrips.count - 1].contentVersion += 1
            let removed = state.tailStrips.removeLast()
            state.totalHeight -= removed.height
            if !state.tailThumbnailSlices.isEmpty { state.tailThumbnailSlices.removeLast() }
            state.thumbnailRevision += 1
            return true
        }
    }

    static func normalizeTouchedPayload(_ payload: Payload) -> Payload {
        switch payload {
        case .queued(_, let data), .writing(_, let data):
            .memory(data)
        default:
            payload
        }
    }

    static func slicingPieces(_ pieces: [RowPiece], removingFromTop count: Int) -> [RowPiece] {
        var remaining = count
        var result: [RowPiece] = []
        result.reserveCapacity(pieces.count)
        for var piece in pieces {
            if remaining <= 0 {
                piece.payload = normalizeTouchedPayload(piece.payload)
                result.append(piece)
            } else if remaining >= piece.height {
                remaining -= piece.height
            } else {
                piece.rowOffset += remaining
                piece.height -= remaining
                piece.payload = normalizeTouchedPayload(piece.payload)
                remaining = 0
                result.append(piece)
            }
        }
        return result
    }

    static func slicingPieces(_ pieces: [RowPiece], removingFromBottom count: Int) -> [RowPiece] {
        var remaining = count
        var reversed: [RowPiece] = []
        reversed.reserveCapacity(pieces.count)
        for var piece in pieces.reversed() {
            if remaining <= 0 {
                piece.payload = normalizeTouchedPayload(piece.payload)
                reversed.append(piece)
            } else if remaining >= piece.height {
                remaining -= piece.height
            } else {
                piece.height -= remaining
                piece.payload = normalizeTouchedPayload(piece.payload)
                remaining = 0
                reversed.append(piece)
            }
        }
        return reversed.reversed()
    }
}
