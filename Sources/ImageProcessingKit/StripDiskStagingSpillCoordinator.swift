import CoreFoundationKit
import CryptoKit
import Darwin
import Foundation
import os
import Security

extension StripDiskStagingBuffer {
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
            Self.isPureMemoryEntry(state.tailStrips[idx])
        }
        if tailMem.count > keepTail {
            snapshots.append(contentsOf: try makeSpillSnapshotsLocked(
                isHead: false,
                memIndices: Array(tailMem.prefix(tailMem.count - keepTail)),
                state: &state
            ))
        }

        let headMem = state.headStrips.indices.filter { idx in
            Self.isPureMemoryEntry(state.headStrips[idx])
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
            diskWriter.async {
                self.processSpillSnapshot(snapshot)
            }
        }
    }

    func processSpillSnapshot(_ snapshot: SpillSnapshot) {
        defer { releaseWriterLease() }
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
}
