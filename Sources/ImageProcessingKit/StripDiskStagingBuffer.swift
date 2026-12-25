import Accelerate
import CoreFoundationKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import os
import Security

final class SerialDiskWriterThread: @unchecked Sendable {
    private let condition = NSCondition()
    private var queue: [@Sendable () -> Void] = []
    private var queueHead = 0
    private var started = false
    private var shuttingDown = false

    func async(_ work: @escaping @Sendable () -> Void) {
        condition.lock()
        if shuttingDown {
            condition.unlock()
            return
        }
        queue.append(work)
        if !started {
            started = true
            let thread = Thread { [self] in
                self.runLoop()
            }
            thread.name = "com.aircap.DiskWriterThread"
            thread.qualityOfService = .utility
            thread.start()
        }
        condition.signal()
        condition.unlock()
    }

    func drainBarrier(_ completion: @escaping @Sendable () -> Void) {
        condition.lock()
        if (!started && queueHead >= queue.count) || shuttingDown {
            condition.unlock()
            completion()
            return
        }
        queue.append(completion)
        condition.signal()
        condition.unlock()
    }

    func shutdown() {
        condition.lock()
        shuttingDown = true
        condition.broadcast()
        condition.unlock()
    }

    private func runLoop() {
        while true {
            condition.lock()
            while queueHead >= queue.count && !shuttingDown {
                condition.wait()
            }
            if queueHead >= queue.count && shuttingDown {
                condition.unlock()
                return
            }
            let work = queue[queueHead]
            queue[queueHead] = {}
            queueHead += 1
            if queueHead >= queue.count {
                queue.removeAll(keepingCapacity: true)
                queueHead = 0
            } else if queueHead >= 64 {
                queue.removeFirst(queueHead)
                queueHead = 0
            }
            condition.unlock()
            autoreleasepool {
                work()
            }
        }
    }
}

public final class StripDiskStagingBuffer: @unchecked Sendable {
    static let gcmTagByteCount = 16
    static let sessionSaltByteCount = 16
    static let defaultChunkPlaintextSize = 256 * 1024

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

    struct WriterContext: Sendable {
        let fd: Int32
        let key: SymmetricKey
        let sessionSalt: Data
    }

    struct StripOCCIdentity: Equatable, Sendable {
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

    struct SpillMember: Sendable {
        let identity: StripOCCIdentity
        let height: Int
        let pixels: Data
    }

    struct SpillSnapshot: Sendable {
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

    struct StripEntry {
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

    struct ThumbnailSlice {
        let pixels: Data
        let width: Int
        let height: Int
        let sourceHeight: Int
    }

    struct ThumbnailMaintenance {
        let revision: Int
        let head: [ThumbnailSlice]
        let tail: [ThumbnailSlice]
        let scale: Double
        let width: Int
    }

    struct ProvisionalStrip {
        let isHead: Bool
        let rgbaPixels: Data
        let height: Int
        let overlapRows: Data?
        let featherRows: Int
        let pendingTrimCount: Int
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

    struct State {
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

    let bytesPerRow: Int
    let initialThumbScale: Double
    let initialThumbWidth: Int
    let chunkPlaintextSize: Int
    let unlinkHandler: (@Sendable (String) -> Bool)?
    let beforeWriteHandler: (@Sendable () -> Void)?
    let lock: OSAllocatedUnfairLock<State>
    let assemblyLock = OSAllocatedUnfairLock(initialState: ())
    let diskWriter = SerialDiskWriterThread()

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
        diskWriter.shutdown()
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
    public var totalHeight: Int { lock.withLock { $0.totalHeight + $0.provisionalQueue.reduce(0) { $0 + $1.height - $1.pendingTrimCount } } }
    public var committedHeight: Int { lock.withLock { $0.totalHeight } }
    public var stripCount: Int { lock.withLock { $0.headStrips.count + $0.tailStrips.count } }
    public var firstStripHeight: Int? { lock.withLock { $0.headStrips.last?.height ?? $0.tailStrips.first?.height } }
    public var lastStripHeight: Int? { lock.withLock { $0.tailStrips.last?.height ?? $0.headStrips.first?.height } }
    public var hasProvisionalStrips: Bool { lock.withLock { !$0.provisionalQueue.isEmpty } }
    public var provisionalHeight: Int { lock.withLock { $0.provisionalQueue.reduce(0) { $0 + $1.height - $1.pendingTrimCount } } }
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
            diskWriter.drainBarrier {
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

    public func stageProvisionalStrip(isHead: Bool, rgbaPixels: Data, height: Int, overlapRows: Data? = nil, featherRows: Int = 0, pendingTrimCount: Int = 0) throws {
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

    func checkAndPerformPhysicalClose() {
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

    func acquireReaderLeaseLocked(_ state: inout State) -> ReaderLease? {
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

    func releaseReaderLease(_ lease: ReaderLease?) {
        guard let lease, lease.trackedAsActiveReader else { return }
        lock.withLock { state in
            if state.activeReaders > 0 {
                state.activeReaders -= 1
            }
        }
        checkAndPerformPhysicalClose()
    }

    func residentStripBytesLocked(_ state: State) -> Int {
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

    func backpressureWaitersToResumeLocked(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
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

    func resumeBackpressureWaiters(_ waiters: [CheckedContinuation<Void, Never>]) {
        for waiter in waiters {
            waiter.resume()
        }
    }

    static func pixelData(_ payload: Payload) -> Data? {
        switch payload {
        case .memory(let data), .queued(_, let data), .writing(_, let data), .failed(_, let data):
            data
        case .empty, .disk:
            nil
        }
    }

    func ensureActiveLocked(_ state: State) throws {
        if state.isPurged { throw StripStagingError.sessionPurged }
        if state.isSealed { throw StripStagingError.sessionSealed }
        if let error = state.terminalError { throw error }
    }

    func inMemoryHeight(_ state: State) -> Int {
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
}
