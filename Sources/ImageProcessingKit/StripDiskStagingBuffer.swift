import Accelerate
import CoreFoundationKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import os
import Security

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
    case sessionPurged
    case sessionSealed

    public var isFatalStorageError: Bool {
        self == .diskWriteFailed || self == .sessionPurged
    }

    public var errorDescription: String? {
        switch self {
        case .invalidDimensions: "分片图像尺寸无效"
        case .stripOutOfRange: "分片索引越界或长度不匹配"
        case .diskWriteFailed: "长截图磁盘分片写入失败"
        case .diskMapFailed: "长截图磁盘分片加密读取失败"
        case .imageAssemblyFailed: "长截图最终图像合成失败"
        case .sessionPurged: "长截图会话已清理，无法继续读写"
        case .sessionSealed: "长截图会话已封存，无法继续写入"
        }
    }
}

public final class StripDiskStagingBuffer: @unchecked Sendable {
    private static let gcmTagByteCount = 16
    private static let sessionSaltByteCount = 16
    private static let defaultChunkPlaintextSize = 256 * 1024

    struct DiskSpan: Sendable {
        let spillSeq: UInt64
        let baseOffset: UInt64
        let plaintextByteCount: Int
        let encryptedByteCount: UInt64
        let chunkPlaintextSize: Int
    }

    struct ReaderLease: Sendable {
        let fd: Int32
        let key: SymmetricKey
        let sessionSalt: Data
        let trackedAsActiveReader: Bool
        let onBeforePread: (@Sendable () -> Void)?
    }

    private struct WriterContext: Sendable {
        let fd: Int32
        let key: SymmetricKey
        let sessionSalt: Data
    }

    private struct StripOCCIdentity: Equatable, Sendable {
        let sessionGeneration: Int
        let stripID: UUID
        let contentVersion: Int
    }

    enum Payload: Sendable {
        case empty
        case memory(Data)
        case queued(spillSeq: UInt64, pixels: Data)
        case writing(spillSeq: UInt64, pixels: Data)
        case disk(DiskSpan)
        case failed(StripStagingError, pixels: Data)
    }

    private struct SpillMember: Sendable {
        let identity: StripOCCIdentity
        let height: Int
        let pixels: Data
    }

    private struct SpillSnapshot: Sendable {
        let sessionGeneration: Int
        let spillSeq: UInt64
        let isHead: Bool
        let members: [SpillMember]
        let totalHeight: Int
        let totalBytes: Int
    }

    struct RowPiece: Sendable {
        var rowOffset: Int
        var height: Int
        var payload: Payload
    }

    private struct StripEntry {
        let id: UUID
        var height: Int
        var contentVersion = 0
        var pieces: [RowPiece]

        init(id: UUID, height: Int, contentVersion: Int = 0, payload: Payload) {
            self.id = id
            self.height = height
            self.contentVersion = contentVersion
            self.pieces = [RowPiece(rowOffset: 0, height: height, payload: payload)]
        }

        init(id: UUID, height: Int, contentVersion: Int = 0, pieces: [RowPiece]) {
            self.id = id
            self.height = height
            self.contentVersion = contentVersion
            self.pieces = pieces
        }
    }

    private struct ThumbnailSlice {
        let pixels: Data
        let width: Int
        let height: Int
        let sourceHeight: Int
    }

    private struct ThumbnailMaintenance {
        let revision: Int
        let head: [ThumbnailSlice]
        let tail: [ThumbnailSlice]
        let scale: Double
        let width: Int
    }

    private struct ProvisionalStrip {
        let isHead: Bool
        let rgbaPixels: Data
        let height: Int
        let overlapRows: Data?
        let featherRows: Int
    }

    struct RowSpan {
        let startY: Int
        let height: Int
        let rowOffset: Int
        var payload: Payload

        init(startY: Int, height: Int, rowOffset: Int = 0, payload: Payload) {
            self.startY = startY
            self.height = height
            self.rowOffset = rowOffset
            self.payload = payload
        }
    }

    public struct StripAssemblySnapshot: Sendable {
        let totalHeight: Int
        var spans: [RowSpan]
        let lease: ReaderLease?
    }

    private struct State {
        var headStrips: [StripEntry] = []
        var tailStrips: [StripEntry] = []
        var headThumbnailSlices: [ThumbnailSlice] = []
        var tailThumbnailSlices: [ThumbnailSlice] = []
        var provisionalQueue: [ProvisionalStrip] = []
        var totalHeight: Int = 0
        var thumbScale: Double
        var thumbWidth: Int
        var thumbnailRevision = 0
        var backingFD: Int32 = -1
        var nextWriteOffset: UInt64 = 0
        var nextSpillSeq: UInt64 = 1
        var sessionGeneration = 1
        var sessionKey: SymmetricKey?
        var sessionSalt = Data()
        var activeReaders: Int = 0
        var activeWriters: Int = 0
        var terminalError: StripStagingError?
        var backpressureWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var isUnderBackpressure = false
        var fdClosePending = false
        var isPurged = false
        var isSealed = false
        var sealedFullImage: CGImage?
        var sealedTileImages: [CGImage]?
        var sealedTileHeight: Int?
        var onFailure: (@Sendable (StripStagingError) -> Void)?
        var onBeforeReaderPread: (@Sendable () -> Void)?
    }

    public let width: Int
    public let spillThresholdPixels: Int
    public let maxInMemoryReferenceStrips: Int
    public let maxThumbnailHeight: Int
    public let maxThumbnailWidth: Int
    public let highWatermarkBytes: Int
    public let lowWatermarkBytes: Int
    public let stagingDirectoryURL: URL

    private let bytesPerRow: Int
    private let initialThumbScale: Double
    private let initialThumbWidth: Int
    private let chunkPlaintextSize: Int
    private let unlinkHandler: (@Sendable (String) -> Bool)?
    private let beforeWriteHandler: (@Sendable () -> Void)?
    private let lock: OSAllocatedUnfairLock<State>
    private let assemblyLock = OSAllocatedUnfairLock(initialState: ())
    private let diskWriterQueue = DispatchQueue(label: "com.aircap.DiskWriterQueue", qos: .userInitiated)

    public convenience init(
        width: Int,
        spillThresholdPixels: Int = 8192,
        maxInMemoryReferenceStrips: Int = 2,
        maxThumbnailHeight: Int = 600,
        maxThumbnailWidth: Int = 220,
        highWatermarkBytes: Int = 60 * 1024 * 1024,
        lowWatermarkBytes: Int = 40 * 1024 * 1024
    ) {
        self.init(
            width: width,
            spillThresholdPixels: spillThresholdPixels,
            maxInMemoryReferenceStrips: maxInMemoryReferenceStrips,
            maxThumbnailHeight: maxThumbnailHeight,
            maxThumbnailWidth: maxThumbnailWidth,
            chunkPlaintextSize: Self.defaultChunkPlaintextSize,
            unlinkHandler: nil,
            highWatermarkBytes: highWatermarkBytes,
            lowWatermarkBytes: lowWatermarkBytes
        )
    }

    internal init(
        width: Int,
        spillThresholdPixels: Int = 8192,
        maxInMemoryReferenceStrips: Int = 2,
        maxThumbnailHeight: Int = 600,
        maxThumbnailWidth: Int = 220,
        chunkPlaintextSize: Int = 256 * 1024,
        unlinkHandler: (@Sendable (String) -> Bool)? = nil,
        highWatermarkBytes: Int = 60 * 1024 * 1024,
        lowWatermarkBytes: Int = 40 * 1024 * 1024,
        beforeWriteHandler: (@Sendable () -> Void)? = nil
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
        self.lowWatermarkBytes = max(1, lowWatermarkBytes)
        self.highWatermarkBytes = max(self.lowWatermarkBytes + 1, highWatermarkBytes)
        self.initialThumbScale = initScale
        self.initialThumbWidth = initThumbW
        self.chunkPlaintextSize = max(256, chunkPlaintextSize)
        self.unlinkHandler = unlinkHandler
        self.beforeWriteHandler = beforeWriteHandler
        self.lock = OSAllocatedUnfairLock(initialState: State(thumbScale: initScale, thumbWidth: initThumbW))
        self.stagingDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aircap-scroll-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        purge()
    }

    public static func cleanupLegacyStagingDirectories(
        rootDirectory: URL = FileManager.default.temporaryDirectory,
        referenceDate: Date = Date(),
        maximumAge: TimeInterval = 3600
    ) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = referenceDate.addingTimeInterval(-maximumAge)
        for entry in entries where entry.lastPathComponent.hasPrefix("aircap-scroll-") {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true,
                  values.isSymbolicLink != true else { continue }
            let modified = values.contentModificationDate ?? .distantPast
            if modified <= cutoff {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    public var residentStripBytes: Int {
        lock.withLock { residentStripBytesLocked($0) }
    }

    public var stagingPlaintextBytes: Int {
        lock.withLock { state in
            let provisionalBytes = state.provisionalQueue.reduce(0) { $0 + $1.rgbaPixels.count }
            var stripBytes = 0
            for entry in state.headStrips {
                for piece in entry.pieces where Self.pixelData(piece.payload) != nil {
                    stripBytes += piece.height * bytesPerRow
                }
            }
            for entry in state.tailStrips {
                for piece in entry.pieces where Self.pixelData(piece.payload) != nil {
                    stripBytes += piece.height * bytesPerRow
                }
            }
            return provisionalBytes + stripBytes
        }
    }

    public var isPurged: Bool { lock.withLock { $0.isPurged } }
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
            let headDisk = state.headStrips.reduce(into: 0) { count, entry in
                if entry.pieces.contains(where: { if case .disk = $0.payload { return true }; return false }) {
                    count += 1
                }
            }
            let tailDisk = state.tailStrips.reduce(into: 0) { count, entry in
                if entry.pieces.contains(where: { if case .disk = $0.payload { return true }; return false }) {
                    count += 1
                }
            }
            return headDisk + tailDisk
        }
    }

    internal var activeReaderCount: Int { lock.withLock { $0.activeReaders } }
    internal var activeWriterCount: Int { lock.withLock { $0.activeWriters } }
    internal var backpressureWaiterCount: Int { lock.withLock { $0.backpressureWaiters.count } }
    internal var isUnderBackpressure: Bool { lock.withLock { $0.isUnderBackpressure } }
    public var failureError: StripStagingError? { lock.withLock { $0.terminalError } }
    public var onFailure: (@Sendable (StripStagingError) -> Void)? {
        get { lock.withLock { $0.onFailure } }
        set { lock.withLock { $0.onFailure = newValue } }
    }
    internal var hasOpenBackingFD: Bool { lock.withLock { $0.backingFD >= 0 } }
    internal var backingFileOffset: UInt64 { lock.withLock { $0.nextWriteOffset } }
    internal var lastAssignedSpillSeq: UInt64 { lock.withLock { $0.nextSpillSeq - 1 } }

    internal var onBeforeReaderPread: (@Sendable () -> Void)? {
        get { lock.withLock { $0.onBeforeReaderPread } }
        set { lock.withLock { $0.onBeforeReaderPread = newValue } }
    }

    internal func waitForWritesToDrain() async {
        await withCheckedContinuation { continuation in
            diskWriterQueue.async {
                continuation.resume()
            }
        }
    }

    internal func debugSetContentVersionForTesting(stripID: UUID, version: Int) {
        lock.withLock { state in
            for isHead in [false, true] {
                var entries = isHead ? state.headStrips : state.tailStrips
                if let idx = entries.firstIndex(where: { $0.id == stripID }) {
                    entries[idx].contentVersion = version
                }
                if isHead {
                    state.headStrips = entries
                } else {
                    state.tailStrips = entries
                }
            }
        }
    }

    internal func debugBackingFileStat() -> (linkCount: UInt16, mode: UInt16, size: Int64)? {
        lock.withLock { state in
            guard state.backingFD >= 0 else { return nil }
            var st = stat()
            guard Darwin.fstat(state.backingFD, &st) == 0 else { return nil }
            return (linkCount: UInt16(st.st_nlink), mode: UInt16(st.st_mode), size: Int64(st.st_size))
        }
    }

    internal func debugReadRawBackingBytes(at offset: UInt64, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        return lock.withLock { state in
            guard state.backingFD >= 0 else { return nil }
            var data = Data(count: count)
            let ok: Bool = data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return false }
                return Self.preadAll(fd: state.backingFD, buffer: base, count: count, offset: offset)
            }
            return ok ? data : nil
        }
    }

    internal func debugFlipBackingByte(at offset: UInt64) -> Bool {
        lock.withLock { state in
            guard state.backingFD >= 0 else { return false }
            var byte: UInt8 = 0
            guard Self.preadAll(fd: state.backingFD, buffer: &byte, count: 1, offset: offset) else {
                return false
            }
            byte ^= 0x01
            return Self.pwriteAll(fd: state.backingFD, buffer: &byte, count: 1, offset: offset)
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

    public func stageProvisionalStrip(isHead: Bool, rgbaPixels: Data, height: Int, overlapRows: Data? = nil, featherRows: Int = 0) throws {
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
                featherRows: featherRows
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
        if FeatureFlags.shared.isEnabled(.scrollingSlabPieceTable) {
            return try trimEdgeRowsPieceTable(count, fromTop: fromTop)
        }
        let trimBytes = count * bytesPerRow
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
                let shouldRebuild = useHead
                    ? !state.headThumbnailSlices.isEmpty && (fromTop || state.headThumbnailSlices.count == state.headStrips.count)
                    : !state.tailThumbnailSlices.isEmpty && (!fromTop || state.tailThumbnailSlices.count == state.tailStrips.count)
                return (
                    useHead: useHead,
                    entry: entry,
                    shouldRebuild: shouldRebuild,
                    scale: state.thumbScale,
                    width: state.thumbWidth,
                    revision: state.thumbnailRevision
                )
            }

            let oldData = try readStripData(snapshot.entry.pieces)
            let removed = fromTop ? Data(oldData.prefix(trimBytes)) : Data(oldData.suffix(trimBytes))
            let remaining = fromTop ? Data(oldData.suffix(oldData.count - trimBytes)) : Data(oldData.prefix(oldData.count - trimBytes))
            let newHeight = snapshot.entry.height - count
            let rebuilt = snapshot.shouldRebuild
                ? makeThumbnailSlice(from: remaining, sourceHeight: newHeight, scale: snapshot.scale, thumbWidth: snapshot.width)
                : nil

            if let committed = try lock.withLock({ state -> Data? in
                try ensureActiveLocked(state)
                guard state.thumbnailRevision == snapshot.revision else { return nil }
                let entries = snapshot.useHead ? state.headStrips : state.tailStrips
                guard let idx = entries.firstIndex(where: { $0.id == snapshot.entry.id }),
                      entries[idx].contentVersion == snapshot.entry.contentVersion else { return nil }
                let updated = StripEntry(
                    id: snapshot.entry.id,
                    height: newHeight,
                    contentVersion: snapshot.entry.contentVersion + 1,
                    payload: .memory(remaining)
                )
                if snapshot.useHead {
                    state.headStrips[idx] = updated
                    if let rebuilt {
                        let tIdx = fromTop ? state.headThumbnailSlices.count - 1 : 0
                        state.headThumbnailSlices[tIdx] = rebuilt
                    }
                } else {
                    state.tailStrips[idx] = updated
                    if let rebuilt {
                        let tIdx = fromTop ? 0 : state.tailThumbnailSlices.count - 1
                        state.tailThumbnailSlices[tIdx] = rebuilt
                    }
                }
                state.totalHeight -= count
                state.thumbnailRevision += 1
                return removed
            }) {
                return committed
            }
        }
    }

    private func trimEdgeRowsPieceTable(_ count: Int, fromTop: Bool) throws -> Data? {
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
        if FeatureFlags.shared.isEnabled(.scrollingSlabPieceTable) {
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
        while true {
            let snapshot = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard let last = state.tailStrips.last else { throw StripStagingError.stripOutOfRange }
                return (entry: last, scale: state.thumbScale, width: state.thumbWidth, revision: state.thumbnailRevision)
            }
            var merged = try readStripData(snapshot.entry.pieces)
            merged.append(rowsData)
            let newHeight = snapshot.entry.height + rowCount
            let rebuilt = makeThumbnailSlice(from: merged, sourceHeight: newHeight, scale: snapshot.scale, thumbWidth: snapshot.width)
            let mergedData = merged
            let committed = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard state.thumbnailRevision == snapshot.revision,
                      let idx = state.tailStrips.firstIndex(where: { $0.id == snapshot.entry.id }),
                      state.tailStrips[idx].contentVersion == snapshot.entry.contentVersion else { return false }
                state.tailStrips[idx] = StripEntry(
                    id: snapshot.entry.id,
                    height: newHeight,
                    contentVersion: snapshot.entry.contentVersion + 1,
                    payload: .memory(mergedData)
                )
                state.totalHeight += rowCount
                if !state.tailThumbnailSlices.isEmpty { state.tailThumbnailSlices.removeLast() }
                if let rebuilt { state.tailThumbnailSlices.append(rebuilt) }
                state.thumbnailRevision += 1
                return true
            }
            if committed { return }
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
        if FeatureFlags.shared.isEnabled(.scrollingSlabPieceTable) {
            return try blendEdgeRowsPieceTable(with: overlapRows, rowCount: rowCount, atHead: atHead)
        }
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

            var data = try readStripData(snapshot.entry.pieces)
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

            let blendedData = data
            let committed = try lock.withLock { state in
                try ensureActiveLocked(state)
                if snapshot.useHead {
                    guard let idx = state.headStrips.firstIndex(where: { $0.id == snapshot.entry.id }),
                          idx == state.headStrips.count - 1,
                          state.headStrips[idx].contentVersion == snapshot.entry.contentVersion else { return false }
                    state.headStrips[idx].pieces = [RowPiece(rowOffset: 0, height: snapshot.entry.height, payload: .memory(blendedData))]
                    state.headStrips[idx].contentVersion += 1
                } else {
                    guard let idx = state.tailStrips.firstIndex(where: { $0.id == snapshot.entry.id }),
                          state.tailStrips[idx].contentVersion == snapshot.entry.contentVersion else { return false }
                    if atHead {
                        guard idx == 0 else { return false }
                        state.tailStrips[0].pieces = [RowPiece(rowOffset: 0, height: snapshot.entry.height, payload: .memory(blendedData))]
                        state.tailStrips[0].contentVersion += 1
                    } else {
                        guard idx == state.tailStrips.count - 1 else { return false }
                        state.tailStrips[idx].pieces = [RowPiece(rowOffset: 0, height: snapshot.entry.height, payload: .memory(blendedData))]
                        state.tailStrips[idx].contentVersion += 1
                    }
                }
                return true
            }
            if committed { return original }
        }
    }

    private func blendEdgeRowsPieceTable(with overlapRows: Data, rowCount: Int, atHead: Bool) throws -> Data? {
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
        if FeatureFlags.shared.isEnabled(.scrollingSlabPieceTable) {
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
        while true {
            let snapshot = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard let last = state.tailStrips.last, last.height >= rowCount else {
                    throw StripStagingError.stripOutOfRange
                }
                return last
            }
            var data = try readStripData(snapshot.pieces)
            data.replaceSubrange((data.count - originalTail.count)..<data.count, with: originalTail)
            let restoredData = data
            let committed = try lock.withLock { state in
                try ensureActiveLocked(state)
                guard let idx = state.tailStrips.firstIndex(where: { $0.id == snapshot.id }),
                      state.tailStrips[idx].contentVersion == snapshot.contentVersion else { return false }
                state.tailStrips[idx].pieces = [RowPiece(rowOffset: 0, height: snapshot.height, payload: .memory(restoredData))]
                state.tailStrips[idx].contentVersion += 1
                return true
            }
            if committed { return }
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

    private func snapshotPayloadForAssembly(_ payload: Payload) throws -> Payload {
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

    private func sealedSpansLocked(_ state: State) -> [RowSpan]? {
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

    public func purge() {
        let resumes: [CheckedContinuation<Void, Never>] = lock.withLock { state in
            guard !state.isPurged else { return [] }
            state.isPurged = true
            state.sessionGeneration &+= 1
            state.headStrips.removeAll()
            state.tailStrips.removeAll()
            state.sealedFullImage = nil
            state.sealedTileImages = nil
            state.sealedTileHeight = nil
            state.headThumbnailSlices.removeAll()
            state.tailThumbnailSlices.removeAll()
            state.provisionalQueue.removeAll()
            state.totalHeight = 0
            state.thumbScale = initialThumbScale
            state.thumbWidth = initialThumbWidth
            state.thumbnailRevision += 1
            state.sessionKey = nil
            if !state.sessionSalt.isEmpty {
                state.sessionSalt.resetBytes(in: 0..<state.sessionSalt.count)
                state.sessionSalt.removeAll(keepingCapacity: false)
            }
            state.onFailure = nil
            state.onBeforeReaderPread = nil
            state.fdClosePending = state.fdClosePending || state.backingFD >= 0
            return backpressureWaitersToResumeLocked(&state)
        }
        resumeBackpressureWaiters(resumes)
        checkAndPerformPhysicalClose()
    }

    private func checkAndPerformPhysicalClose() {
        let fdToClose: Int32? = lock.withLock { state in
            guard state.fdClosePending, state.activeReaders == 0,
                  state.activeWriters == 0, state.backingFD >= 0 else { return nil }
            let fd = state.backingFD
            state.backingFD = -1
            state.fdClosePending = false
            return fd
        }
        guard let fdToClose else { return }
        _ = Darwin.close(fdToClose)
        try? FileManager.default.removeItem(at: stagingDirectoryURL)
    }

    private func acquireReaderLeaseLocked(_ state: inout State) -> ReaderLease? {
        guard state.backingFD >= 0, let key = state.sessionKey else { return nil }
        state.activeReaders += 1
        return ReaderLease(
            fd: state.backingFD,
            key: key,
            sessionSalt: state.sessionSalt,
            trackedAsActiveReader: true,
            onBeforePread: state.onBeforeReaderPread
        )
    }

    private func releaseReaderLease(_ lease: ReaderLease?) {
        guard let lease, lease.trackedAsActiveReader else { return }
        lock.withLock { state in
            if state.activeReaders > 0 {
                state.activeReaders -= 1
            }
        }
        checkAndPerformPhysicalClose()
    }

    private func residentStripBytesLocked(_ state: State) -> Int {
        var bytes = state.provisionalQueue.reduce(0) { $0 + $1.rgbaPixels.count }
        for entry in state.headStrips {
            for piece in entry.pieces {
                switch piece.payload {
                case .queued, .writing:
                    bytes += piece.height * bytesPerRow
                default:
                    break
                }
            }
        }
        for entry in state.tailStrips {
            for piece in entry.pieces {
                switch piece.payload {
                case .queued, .writing:
                    bytes += piece.height * bytesPerRow
                default:
                    break
                }
            }
        }
        return bytes
    }

    public func waitUntilMemoryRecovers() async {
        let (needsWait, resumes) = lock.withLock { state in
            let resumes = backpressureWaitersToResumeLocked(&state)
            return (state.isUnderBackpressure, resumes)
        }
        resumeBackpressureWaiters(resumes)
        guard needsWait else { return }
        let id = UUID()
        ScrollingBaselineProbe.record(.backpressureWait, isStart: true, bytes: residentStripBytes)
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let (shouldResumeImmediately, resumes) = lock.withLock { state -> (Bool, [CheckedContinuation<Void, Never>]) in
                    let resumes = backpressureWaitersToResumeLocked(&state)
                    if state.isUnderBackpressure {
                        state.backpressureWaiters[id] = continuation
                        return (false, resumes)
                    }
                    return (true, resumes)
                }
                resumeBackpressureWaiters(resumes)
                if shouldResumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: {
            let cancelled = lock.withLock { state in
                state.backpressureWaiters.removeValue(forKey: id)
            }
            cancelled?.resume()
        }
        ScrollingBaselineProbe.record(.backpressureWait, isStart: false)
    }

    private func backpressureWaitersToResumeLocked(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
        if state.isUnderBackpressure {
            if residentStripBytesLocked(state) <= lowWatermarkBytes
                || state.activeWriters == 0
                || state.isSealed
                || state.isPurged
                || state.terminalError != nil {
                state.isUnderBackpressure = false
                let waiters = Array(state.backpressureWaiters.values)
                state.backpressureWaiters.removeAll()
                return waiters
            }
        } else if residentStripBytesLocked(state) > highWatermarkBytes,
                  !state.isSealed,
                  !state.isPurged,
                  state.terminalError == nil {
            state.isUnderBackpressure = true
        }
        return []
    }

    private func resumeBackpressureWaiters(_ waiters: [CheckedContinuation<Void, Never>]) {
        for waiter in waiters {
            waiter.resume()
        }
    }

    private static func pixelData(_ payload: Payload) -> Data? {
        switch payload {
        case .memory(let data), .queued(_, let data), .writing(_, let data), .failed(_, let data):
            data
        case .empty, .disk:
            nil
        }
    }

    private func ensureActiveLocked(_ state: State) throws {
        if state.isPurged { throw StripStagingError.sessionPurged }
        if state.isSealed { throw StripStagingError.sessionSealed }
        if let error = state.terminalError { throw error }
    }

    private func inMemoryHeight(_ state: State) -> Int {
        let headMem = state.headStrips.reduce(into: 0) { sum, entry in
            for piece in entry.pieces where Self.pixelData(piece.payload) != nil {
                sum += piece.height
            }
        }
        let tailMem = state.tailStrips.reduce(into: 0) { sum, entry in
            for piece in entry.pieces where Self.pixelData(piece.payload) != nil {
                sum += piece.height
            }
        }
        return headMem + tailMem
    }

    private func mergedThumbnailPrefix(_ slices: [ThumbnailSlice], keepTrailing: Int) -> [ThumbnailSlice] {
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

    private func compactAndNormalizeThumbnailsIfNeeded() {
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

    private static func isPureMemoryEntry(_ entry: StripEntry) -> Bool {
        !entry.pieces.isEmpty && entry.pieces.allSatisfy {
            if case .memory = $0.payload { return true }
            return false
        }
    }

    private func materializePureMemoryPixels(_ entry: StripEntry) throws -> Data {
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

    private func makeSpillSnapshotsLocked(_ state: inout State) throws -> [SpillSnapshot] {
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

    private func makeSpillSnapshotsLocked(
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

    private func scheduleSpillSnapshots(_ snapshots: [SpillSnapshot]) {
        for snapshot in snapshots {
            diskWriterQueue.async {
                self.processSpillSnapshot(snapshot)
            }
        }
    }

    private func processSpillSnapshot(_ snapshot: SpillSnapshot) {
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

    private func releaseWriterLeaseAsync() {
        diskWriterQueue.async {
            self.releaseWriterLease()
        }
    }

    private func beginWriting(_ snapshot: SpillSnapshot) -> Bool {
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

    private func ensureWriterContext(sessionGeneration: Int) throws -> WriterContext {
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

    private func reserveWriteOffset(snapshot: SpillSnapshot, context: WriterContext) throws -> UInt64 {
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

    private func completeWriting(_ snapshot: SpillSnapshot, span: DiskSpan) {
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

    private func failWriting(_ snapshot: SpillSnapshot, error: Error) {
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

    private func releaseWriterLease() {
        let resumes = lock.withLock { state in
            if state.activeWriters > 0 {
                state.activeWriters -= 1
            }
            return backpressureWaitersToResumeLocked(&state)
        }
        resumeBackpressureWaiters(resumes)
        checkAndPerformPhysicalClose()
    }

    private func isHead(_ snapshot: SpillSnapshot) -> Bool {
        snapshot.isHead
    }

    private func membersInStorageOrder(_ snapshot: SpillSnapshot) -> [SpillMember] {
        snapshot.isHead ? Array(snapshot.members.reversed()) : snapshot.members
    }

    private func matchingIndicesLocked(_ snapshot: SpillSnapshot, state: State) -> [Int]? {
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

    private func writeEncryptedSpan(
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

    private static func normalizeTouchedPayload(_ payload: Payload) -> Payload {
        switch payload {
        case .queued(_, let data), .writing(_, let data):
            .memory(data)
        default:
            payload
        }
    }

    private static func slicingPieces(_ pieces: [RowPiece], removingFromTop count: Int) -> [RowPiece] {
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

    private static func slicingPieces(_ pieces: [RowPiece], removingFromBottom count: Int) -> [RowPiece] {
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

    private func sliceThumbnail(_ slice: ThumbnailSlice, fromTop: Bool, newSourceHeight: Int) -> ThumbnailSlice {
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

    private func appendThumbnail(_ oldSlice: ThumbnailSlice, added: ThumbnailSlice) -> ThumbnailSlice {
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

    private func readPiecesRowSlice(_ pieces: [RowPiece], startRow: Int, rowCount: Int) throws -> Data {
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

    private func readStripData(_ pieces: [RowPiece]) throws -> Data {
        let totalRows = pieces.reduce(0) { $0 + $1.height }
        return try readPiecesRowSlice(pieces, startRow: 0, rowCount: totalRows)
    }

    private static func copyPayloadSlice(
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

    private static func makeNonce(spillSeq: UInt64, chunkIndex: UInt32) -> AES.GCM.Nonce {
        var bytes = Data(capacity: 12)
        var seqBE = spillSeq.bigEndian
        var idxBE = chunkIndex.bigEndian
        withUnsafeBytes(of: &seqBE) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: &idxBE) { bytes.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: bytes)
    }

    private static func makeAAD(salt: Data, spillSeq: UInt64, chunkIndex: UInt32, baseOffset: UInt64) -> Data {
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

    private static func pwriteAll(fd: Int32, buffer: UnsafeRawPointer, count: Int, offset: UInt64) -> Bool {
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

    private static func preadAll(fd: Int32, buffer: UnsafeMutableRawPointer, count: Int, offset: UInt64) -> Bool {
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

    private func makeThumbnailSlice(from rgbaPixels: Data, sourceHeight: Int, scale: Double, thumbWidth: Int) -> ThumbnailSlice? {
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
