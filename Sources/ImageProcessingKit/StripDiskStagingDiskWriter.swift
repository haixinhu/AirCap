import CryptoKit
import Darwin
import Foundation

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

extension StripDiskStagingBuffer {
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
}
