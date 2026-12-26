import Accelerate
import CoreFoundationKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import os
import Security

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

    #if DEBUG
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
    #endif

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
}
