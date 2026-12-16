import CoreGraphics
import Darwin
import Foundation
@testable import ImageProcessingKit
import os
import Testing

private func makePatternStrip(width: Int, height: Int, seed: UInt8) -> Data {
    var data = Data(count: width * height * 4)
    data.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                base[offset] = UInt8((Int(seed) + y * 7 + x) & 0xFF)
                base[offset + 1] = UInt8((Int(seed) &* 3 + y * 5 + x * 2) & 0xFF)
                base[offset + 2] = UInt8((Int(seed) &* 5 + y * 3 + x * 3) & 0xFF)
                base[offset + 3] = 255
            }
        }
    }
    return data
}

private func extractImageRGBA(_ image: CGImage) throws -> Data {
    let w = image.width
    let h = image.height
    var out = Data(count: w * h * 4)
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    try out.withUnsafeMutableBytes { raw in
        let ctx = try #require(CGContext(
            data: raw.baseAddress,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return out
}

@Test
func singleUnlinkedBackingFDHasZeroLinkCountAndZeroFilesystemResidue() async throws {
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 2,
        chunkPlaintextSize: 1024
    )
    defer { buf.purge() }

    for i in 0..<8 {
        _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(i * 19)), height: 150)
    }
    await buf.waitForWritesToDrain()

    #expect(buf.hasSpilledToDisk)
    #expect(buf.hasOpenBackingFD)
    #expect(!FileManager.default.fileExists(atPath: buf.stagingDirectoryURL.path))

    let st = try #require(buf.debugBackingFileStat())
    #expect(st.linkCount == 0)
    #expect((st.mode & 0o777) == 0o600)
    #expect(st.size == Int64(buf.backingFileOffset))
    #expect(buf.lastAssignedSpillSeq >= 1)

    let firstOffset = buf.backingFileOffset
    let firstSeq = buf.lastAssignedSpillSeq

    // Additional spill appends to the SAME backing FD with strictly advancing baseOffset & spillSeq
    for i in 8..<12 {
        _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(i * 19)), height: 150)
    }
    await buf.waitForWritesToDrain()
    #expect(buf.backingFileOffset > firstOffset)
    #expect(buf.lastAssignedSpillSeq > firstSeq)
    let st2 = try #require(buf.debugBackingFileStat())
    #expect(st2.linkCount == 0)
    #expect(st2.size == Int64(buf.backingFileOffset))
}

@Test
func chunkedAESGCMEncryptsAtRestAndDetectsBitFlipTampering() async throws {
    let width = 64
    let stripH = 120
    let buf = StripDiskStagingBuffer(
        width: width,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 1,
        chunkPlaintextSize: 1024
    )
    defer { buf.purge() }

    // Distinctive repeated plaintext marker unlikely to appear in ciphertext
    var markerStrip = Data(count: width * stripH * 4)
    markerStrip.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt32.self) else { return }
        for i in 0..<(width * stripH) {
            base[i] = 0xDEADBEEF
        }
    }

    _ = try buf.appendStrip(rgbaPixels: markerStrip, height: stripH)
    for _ in 0..<6 {
        _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: width, height: stripH, seed: 7), height: stripH)
    }
    await buf.waitForWritesToDrain()

    #expect(buf.hasSpilledToDisk)
    let rawSize = Int(buf.backingFileOffset)
    let rawBytes = try #require(buf.debugReadRawBackingBytes(at: 0, count: min(rawSize, 32 * 1024)))
    let markerPattern = Data([0xEF, 0xBE, 0xAD, 0xDE, 0xEF, 0xBE, 0xAD, 0xDE, 0xEF, 0xBE, 0xAD, 0xDE])
    #expect(rawBytes.range(of: markerPattern) == nil)

    // Flip 1 bit in the first encrypted record (ciphertext/tag) -> GCM authentication must fail
    #expect(buf.debugFlipBackingByte(at: 10))
    #expect(throws: StripStagingError.diskMapFailed) {
        _ = try buf.assembleImage()
    }
}

@Test
func chunkBoundaryRandomAccessReadsMatchInMemoryPixelsExactly() async throws {
    // 16px wide * 4 = 64 bytes/row; chunkPlaintextSize = 1024 (16 rows/chunk)
    let width = 16
    let rowBytes = width * 4
    let heights = [15, 16, 17, 31, 32, 33, 47, 48, 49]

    let diskBuf = StripDiskStagingBuffer(
        width: width,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 1,
        chunkPlaintextSize: 1024
    )
    let memBuf = StripDiskStagingBuffer(
        width: width,
        spillThresholdPixels: 100_000,
        maxInMemoryReferenceStrips: 100,
        chunkPlaintextSize: 1024
    )
    defer {
        diskBuf.purge()
        memBuf.purge()
    }

    // Exercise head + tail strips crossing chunkSize - rowBytes, chunkSize, and chunkSize + rowBytes
    for (idx, h) in heights.enumerated() {
        let pixels = makePatternStrip(width: width, height: h, seed: UInt8((idx * 29) & 0xFF))
        if idx % 3 == 0 {
            _ = try diskBuf.prependStrip(rgbaPixels: pixels, height: h)
            _ = try memBuf.prependStrip(rgbaPixels: pixels, height: h)
        } else {
            _ = try diskBuf.appendStrip(rgbaPixels: pixels, height: h)
            _ = try memBuf.appendStrip(rgbaPixels: pixels, height: h)
        }
    }
    // Force additional coalesced spill
    for idx in 0..<8 {
        let pixels = makePatternStrip(width: width, height: 110, seed: UInt8(200 + idx))
        _ = try diskBuf.appendStrip(rgbaPixels: pixels, height: 110)
        _ = try memBuf.appendStrip(rgbaPixels: pixels, height: 110)
    }
    await diskBuf.waitForWritesToDrain()

    #expect(diskBuf.hasSpilledToDisk)

    // Mutate spilled head/tail strips (trim, blend, append, restore) and re-verify parity
    let trimTopDisk = try diskBuf.trimTopRows(3)
    let trimTopMem = try memBuf.trimTopRows(3)
    #expect(trimTopDisk == trimTopMem)

    let trimBotDisk = try diskBuf.trimBottomRows(4)
    let trimBotMem = try memBuf.trimBottomRows(4)
    #expect(trimBotDisk == trimBotMem)

    let overlap = makePatternStrip(width: width, height: 5, seed: 99)
    let origHeadDisk = try diskBuf.blendHeadRows(with: overlap, rowCount: 5)
    let origHeadMem = try memBuf.blendHeadRows(with: overlap, rowCount: 5)
    #expect(origHeadDisk == origHeadMem)

    let origTailDisk = try diskBuf.blendTailRows(with: overlap, rowCount: 5)
    let origTailMem = try memBuf.blendTailRows(with: overlap, rowCount: 5)
    #expect(origTailDisk == origTailMem)
    if let origTailDisk, let origTailMem {
        try diskBuf.restoreTailRows(origTailDisk, rowCount: 5)
        try memBuf.restoreTailRows(origTailMem, rowCount: 5)
    }

    let extraRows = makePatternStrip(width: width, height: 6, seed: 42)
    try diskBuf.appendTailRows(extraRows, rowCount: 6)
    try memBuf.appendTailRows(extraRows, rowCount: 6)

    // Re-spill mutated tail strip cleanly
    for idx in 0..<4 {
        let pixels = makePatternStrip(width: width, height: 200, seed: UInt8(10 + idx))
        _ = try diskBuf.appendStrip(rgbaPixels: pixels, height: 200)
        _ = try memBuf.appendStrip(rgbaPixels: pixels, height: 200)
    }
    await diskBuf.waitForWritesToDrain()

    // 1. Full assembleImage parity
    let diskImage = try diskBuf.assembleImage()
    let memImage = try memBuf.assembleImage()
    #expect(diskImage.width == memImage.width && diskImage.height == memImage.height)
    #expect(try extractImageRGBA(diskImage) == extractImageRGBA(memImage))

    // 2. Tiled assembly parity across chunk boundaries
    let diskTiles = try diskBuf.assembleTiles(tileHeight: 277)
    let memTiles = try memBuf.assembleTiles(tileHeight: 277)
    #expect(diskTiles.count == memTiles.count)
    for (dt, mt) in zip(diskTiles, memTiles) {
        #expect(try extractImageRGBA(dt) == extractImageRGBA(mt))
    }

    // 3. Tail preview parity (.top and .bottom)
    let diskPreviewBot = try #require(diskBuf.makeTailPreviewImage(maxWidth: width, maxHeight: 150, focusEdge: .bottom))
    let memPreviewBot = try #require(memBuf.makeTailPreviewImage(maxWidth: width, maxHeight: 150, focusEdge: .bottom))
    #expect(try extractImageRGBA(diskPreviewBot.image) == extractImageRGBA(memPreviewBot.image))

    let diskPreviewTop = try #require(diskBuf.makeTailPreviewImage(maxWidth: width, maxHeight: 150, focusEdge: .top))
    let memPreviewTop = try #require(memBuf.makeTailPreviewImage(maxWidth: width, maxHeight: 150, focusEdge: .top))
    #expect(try extractImageRGBA(diskPreviewTop.image) == extractImageRGBA(memPreviewTop.image))
    _ = rowBytes
}

@Test
func unlinkFailureFailsClosedWithZeroResidue() async throws {
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 1,
        chunkPlaintextSize: 1024,
        unlinkHandler: { _ in false }
    )
    defer { buf.purge() }
    let reportedErrors = OSAllocatedUnfairLock<[StripStagingError]>(initialState: [])
    buf.onFailure = { error in
        reportedErrors.withLock { $0.append(error) }
    }

    _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 300, seed: 1), height: 300)
    _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 300, seed: 2), height: 300)
    _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 300, seed: 3), height: 300)
    await buf.waitForWritesToDrain()

    #expect(buf.failureError == .diskWriteFailed)
    #expect(reportedErrors.withLock { $0 } == [.diskWriteFailed])
    #expect(throws: StripStagingError.diskWriteFailed) {
        _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 300, seed: 4), height: 300)
    }
    #expect(!buf.hasOpenBackingFD)
    #expect(!FileManager.default.fileExists(atPath: buf.stagingDirectoryURL.path))
}

@Test
func concurrentPurgeDuringActiveReaderLeaseDefersFDCloseAndEnforcesTerminalState() async throws {
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 1,
        chunkPlaintextSize: 1024
    )

    for i in 0..<6 {
        _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(i * 11)), height: 150)
    }
    await buf.waitForWritesToDrain()
    #expect(buf.hasSpilledToDisk)
    #expect(buf.hasOpenBackingFD)

    // 1. Deterministic pause inside ReaderLease before pread while purge() runs concurrently
    let enteredFlag = OSAllocatedUnfairLock(initialState: false)
    let enteredCont = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
    let allowPread = DispatchSemaphore(value: 0)
    let didPause = OSAllocatedUnfairLock(initialState: false)
    buf.onBeforeReaderPread = {
        let shouldWait = didPause.withLock { flag -> Bool in
            guard !flag else { return false }
            flag = true
            return true
        }
        if shouldWait {
            let contToResume = enteredCont.withLock { c -> CheckedContinuation<Void, Never>? in
                enteredFlag.withLock { $0 = true }
                let current = c
                c = nil
                return current
            }
            contToResume?.resume()
            allowPread.wait()
        }
    }

    let readerTask = Task.detached {
        try buf.assembleImage()
    }
    await withCheckedContinuation { continuation in
        let alreadyEntered = enteredCont.withLock { c -> Bool in
            if enteredFlag.withLock({ $0 }) {
                return true
            }
            c = continuation
            return false
        }
        if alreadyEntered {
            continuation.resume()
        }
    }
    #expect(buf.activeReaderCount == 1)

    // Trigger purge() while reader holds active lease
    buf.purge()
    #expect(buf.isPurged)
    // Backing FD stays open until active reader completes and releases lease
    #expect(buf.hasOpenBackingFD)
    #expect(buf.activeReaderCount == 1)

    allowPread.signal()
    let assembled = try await readerTask.value
    #expect(assembled.height == 900)
    #expect(buf.activeReaderCount == 0)
    #expect(!buf.hasOpenBackingFD)

    // 2. Terminal post-purge invariants
    #expect(throws: StripStagingError.sessionPurged) {
        _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 10, seed: 1), height: 10)
    }
    #expect(throws: StripStagingError.sessionPurged) {
        _ = try buf.prependStrip(rgbaPixels: makePatternStrip(width: 32, height: 10, seed: 1), height: 10)
    }
    #expect(throws: StripStagingError.sessionPurged) {
        try buf.stageProvisionalStrip(isHead: false, rgbaPixels: makePatternStrip(width: 32, height: 10, seed: 1), height: 10)
    }
    #expect(throws: StripStagingError.sessionPurged) {
        try buf.commitProvisionalQueue()
    }
    #expect(throws: StripStagingError.sessionPurged) {
        _ = try buf.trimTopRows(1)
    }
    #expect(throws: StripStagingError.sessionPurged) {
        _ = try buf.assembleImage()
    }
    #expect(throws: StripStagingError.sessionPurged) {
        _ = try buf.assembleTiles()
    }
    #expect(buf.makeThumbnailImage() == nil)
    #expect(buf.makeTailPreviewImage() == nil)
    #expect(!buf.undoLastStrip())
    buf.purge()
    #expect(!buf.hasOpenBackingFD)

    // 3. Multi-task concurrent read + purge stress
    for _ in 0..<12 {
        let stressBuf = StripDiskStagingBuffer(
            width: 32,
            spillThresholdPixels: 512,
            maxInMemoryReferenceStrips: 1,
            chunkPlaintextSize: 1024
        )
        for i in 0..<6 {
            _ = try stressBuf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(i * 13)), height: 150)
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    do {
                        let img = try stressBuf.assembleImage()
                        #expect(img.height == 900)
                    } catch StripStagingError.sessionPurged {
                    } catch {
                        Issue.record("Unexpected error during concurrent assembleImage: \(error)")
                    }
                }
            }
            group.addTask {
                stressBuf.purge()
            }
        }
        await stressBuf.waitForWritesToDrain()
        #expect(stressBuf.isPurged)
        #expect(stressBuf.activeReaderCount == 0)
        #expect(!stressBuf.hasOpenBackingFD)
    }
}


@Test
func legacyStagingCleanupRemovesOnlyExpiredPrefixedDirectories() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("aircap-legacy-cleanup-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let expired = root.appendingPathComponent("aircap-scroll-expired", isDirectory: true)
    let fresh = root.appendingPathComponent("aircap-scroll-fresh", isDirectory: true)
    let unrelated = root.appendingPathComponent("unrelated", isDirectory: true)
    for directory in [expired, fresh, unrelated] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let oldDate = Date(timeIntervalSince1970: 1_000)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: expired.path)

    StripDiskStagingBuffer.cleanupLegacyStagingDirectories(
        rootDirectory: root,
        referenceDate: Date(),
        maximumAge: 60
    )

    #expect(!FileManager.default.fileExists(atPath: expired.path))
    #expect(FileManager.default.fileExists(atPath: fresh.path))
    #expect(FileManager.default.fileExists(atPath: unrelated.path))
}

@Test
func sigkillAfterSpillLeavesNoNamedStripOrStagingResidue() throws {
    let helperURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".build/debug/AirCapVerify", isDirectory: false)
    #expect(FileManager.default.fileExists(atPath: helperURL.path))

    let verifyDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("aircap-sigkill-test-\(UUID().uuidString)", isDirectory: true)
    let process = Process()
    defer {
        if process.isRunning {
            process.terminate()
        }
        try? FileManager.default.removeItem(at: verifyDir)
    }

    process.executableURL = helperURL
    process.arguments = ["--strip-sigkill-helper", "--verify-dir", verifyDir.path]
    try process.run()

    let deadline = Date().addingTimeInterval(15)
    while process.isRunning && Date() < deadline {
        usleep(20_000)
    }
    if process.isRunning {
        process.terminate()
    }
    process.waitUntilExit()

    #expect(!process.isRunning)
    #expect(process.terminationReason == .uncaughtSignal)
    #expect(process.terminationStatus == SIGKILL)

    let reportURL = verifyDir.appendingPathComponent("strip-sigkill-report.txt")
    let report = try String(contentsOf: reportURL, encoding: .utf8)
    #expect(report.contains("spilled=1"))

    let stagingLine = try #require(report.split(separator: "\n").first { $0.hasPrefix("staging=") })
    let stagingPath = String(stagingLine.dropFirst("staging=".count))
    #expect(!stagingPath.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: stagingPath))
}


@Test
func spillSnapshotIsSingleFlightAndStaleVersionDoesNotPublishDiskSpan() async throws {
    let enteredWrite = OSAllocatedUnfairLock(initialState: false)
    let didPause = OSAllocatedUnfairLock(initialState: false)
    let allowWrite = DispatchSemaphore(value: 0)
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 2,
        chunkPlaintextSize: 1024,
        beforeWriteHandler: {
            let shouldWait = didPause.withLock { paused in
                guard !paused else { return false }
                paused = true
                return true
            }
            if shouldWait {
                enteredWrite.withLock { $0 = true }
                allowWrite.wait()
            }
        }
    )
    defer {
        allowWrite.signal()
        buf.purge()
    }

    var ids: [UUID] = []
    var expected = Data()
    for index in 0..<4 {
        let pixels = makePatternStrip(width: 32, height: 150, seed: UInt8(index * 31))
        expected.append(pixels)
        let metadata = try buf.appendStrip(rgbaPixels: pixels, height: 150)
        ids.append(metadata.id)
    }
    for _ in 0..<100 where !enteredWrite.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
    }

    #expect(enteredWrite.withLock { $0 })
    #expect(buf.activeWriterCount == 1)
    #expect(buf.lastAssignedSpillSeq == 1)
    buf.debugSetContentVersionForTesting(stripID: ids[0], version: 99)
    allowWrite.signal()
    await buf.waitForWritesToDrain()

    #expect(!buf.hasSpilledToDisk)
    let image = try buf.assembleImage()
    #expect(image.height == 600)
    #expect(try extractImageRGBA(image) == expected)
}

@Test
func purgeDuringBlockedWriterDefersFDCloseUntilWriterFinishes() async throws {
    let enteredWrite = OSAllocatedUnfairLock(initialState: false)
    let didPause = OSAllocatedUnfairLock(initialState: false)
    let allowWrite = DispatchSemaphore(value: 0)
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 2,
        chunkPlaintextSize: 1024,
        beforeWriteHandler: {
            let shouldWait = didPause.withLock { paused in
                guard !paused else { return false }
                paused = true
                return true
            }
            if shouldWait {
                enteredWrite.withLock { $0 = true }
                allowWrite.wait()
            }
        }
    )
    defer {
        allowWrite.signal()
        buf.purge()
    }

    for index in 0..<4 {
        _ = try buf.appendStrip(
            rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(index * 17)),
            height: 150
        )
    }
    for _ in 0..<100 where !enteredWrite.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
    }

    #expect(enteredWrite.withLock { $0 })
    #expect(buf.activeWriterCount == 1)
    #expect(buf.hasOpenBackingFD)
    buf.purge()
    #expect(buf.hasOpenBackingFD)

    allowWrite.signal()
    await buf.waitForWritesToDrain()
    #expect(buf.activeWriterCount == 0)
    #expect(!buf.hasOpenBackingFD)
}


@Test
func diskEncryptionAndWriteRunOffCallingThread() async throws {
    let callerThread = ScrollingBaselineProbe.currentThreadID()
    let writerThread = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 2,
        chunkPlaintextSize: 1024,
        beforeWriteHandler: {
            writerThread.withLock { thread in
                if thread == nil {
                    thread = ScrollingBaselineProbe.currentThreadID()
                }
            }
        }
    )
    defer { buf.purge() }

    for index in 0..<4 {
        _ = try buf.appendStrip(
            rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(index * 23)),
            height: 150
        )
    }
    await buf.waitForWritesToDrain()

    let writer = try #require(writerThread.withLock { $0 })
    #expect(writer != callerThread)
}


@Test
func sealConsumesOriginalPixelsAndPreservesRepeatedAssemblyReads() async throws {
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 2,
        chunkPlaintextSize: 1024
    )
    defer { buf.purge() }

    var expected = Data()
    for index in 0..<8 {
        let pixels = makePatternStrip(width: 32, height: 150, seed: UInt8(index * 19))
        expected.append(pixels)
        _ = try buf.appendStrip(rgbaPixels: pixels, height: 150)
    }
    await buf.waitForWritesToDrain()
    #expect(buf.stagingPlaintextBytes > 0)

    var snapshot = try buf.createSnapshot()
    #expect(buf.stagingPlaintextBytes == 0)
    #expect(throws: StripStagingError.sessionSealed) {
        _ = try buf.appendStrip(rgbaPixels: makePatternStrip(width: 32, height: 10, seed: 99), height: 10)
    }
    let row = makePatternStrip(width: 32, height: 1, seed: 1)
    #expect(throws: StripStagingError.sessionSealed) { _ = try buf.trimBottomRows(1) }
    #expect(throws: StripStagingError.sessionSealed) { _ = try buf.blendTailRows(with: row, rowCount: 1) }
    #expect(throws: StripStagingError.sessionSealed) { try buf.restoreTailRows(row, rowCount: 1) }
    #expect(throws: StripStagingError.sessionSealed) { try buf.appendTailRows(row, rowCount: 1) }
    #expect(!buf.undoLastStrip())

    let image = try buf.assembleImage(from: &snapshot)
    #expect(image.height == 1200)
    #expect(try extractImageRGBA(image) == expected)
    #expect(snapshot.spans.allSatisfy {
        if case .empty = $0.payload { return true }
        return false
    })

    let tiles = try buf.assembleTiles(tileHeight: 277)
    #expect(tiles.count == 5)
    #expect(tiles.reduce(0) { $0 + $1.height } == 1200)
    let largerTiles = try buf.assembleTiles(tileHeight: 400)
    #expect(largerTiles.count == 3)
    #expect(largerTiles.reduce(0) { $0 + $1.height } == 1200)
    let cachedImage = try buf.assembleImage()
    #expect(cachedImage === image)
    let preview = try #require(buf.makeTailPreviewImage(maxWidth: 32, maxHeight: 150))
    #expect(preview.image.width == 32)
    #expect(preview.image.height == 150)
}


@Test
func backpressureResumesOnlyAfterWriterActuallyReleasesPixels() async throws {
    let enteredWrite = OSAllocatedUnfairLock(initialState: false)
    let didPause = OSAllocatedUnfairLock(initialState: false)
    let allowWrite = DispatchSemaphore(value: 0)
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 2,
        chunkPlaintextSize: 1024,
        highWatermarkBytes: 30_000,
        lowWatermarkBytes: 20_000,
        beforeWriteHandler: {
            let shouldWait = didPause.withLock { paused in
                guard !paused else { return false }
                paused = true
                return true
            }
            if shouldWait {
                enteredWrite.withLock { $0 = true }
                allowWrite.wait()
            }
        }
    )
    defer {
        allowWrite.signal()
        buf.purge()
    }

    for index in 0..<4 {
        _ = try buf.appendStrip(
            rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(index * 17)),
            height: 150
        )
    }
    #expect(buf.residentStripBytes == 2 * 32 * 150 * 4)
    for _ in 0..<100 where !enteredWrite.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
    }

    let resumed = OSAllocatedUnfairLock(initialState: false)
    let waiter = Task {
        await buf.waitUntilMemoryRecovers()
        resumed.withLock { $0 = true }
    }
    for _ in 0..<100 where buf.backpressureWaiterCount == 0 {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(buf.backpressureWaiterCount == 1)
    #expect(buf.isUnderBackpressure)
    #expect(!resumed.withLock { $0 })

    allowWrite.signal()
    await waiter.value
    await buf.waitForWritesToDrain()
    #expect(resumed.withLock { $0 })
    #expect(buf.residentStripBytes == 0)
    #expect(buf.stagingPlaintextBytes == 2 * 32 * 150 * 4)
    #expect(!buf.isUnderBackpressure)
    #expect(buf.activeWriterCount == 0)
    await buf.waitUntilMemoryRecovers()
}

@Test
func backpressureWaitersCancelIndependentlyAndWakeOnSeal() async throws {
    let enteredWrite = OSAllocatedUnfairLock(initialState: false)
    let didPause = OSAllocatedUnfairLock(initialState: false)
    let allowWrite = DispatchSemaphore(value: 0)
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 2,
        chunkPlaintextSize: 1024,
        highWatermarkBytes: 30_000,
        lowWatermarkBytes: 20_000,
        beforeWriteHandler: {
            let shouldWait = didPause.withLock { paused in
                guard !paused else { return false }
                paused = true
                return true
            }
            if shouldWait {
                enteredWrite.withLock { $0 = true }
                allowWrite.wait()
            }
        }
    )
    defer {
        allowWrite.signal()
        buf.purge()
    }

    for index in 0..<4 {
        _ = try buf.appendStrip(
            rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(index * 23)),
            height: 150
        )
    }
    for _ in 0..<100 where !enteredWrite.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
    }

    let firstResumed = OSAllocatedUnfairLock(initialState: false)
    let secondResumed = OSAllocatedUnfairLock(initialState: false)
    let first = Task {
        await buf.waitUntilMemoryRecovers()
        firstResumed.withLock { $0 = true }
    }
    let second = Task {
        await buf.waitUntilMemoryRecovers()
        secondResumed.withLock { $0 = true }
    }
    for _ in 0..<100 where buf.backpressureWaiterCount < 2 {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(buf.backpressureWaiterCount == 2)

    first.cancel()
    for _ in 0..<100 where !firstResumed.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(firstResumed.withLock { $0 })
    #expect(!secondResumed.withLock { $0 })

    try buf.seal()
    await first.value
    await second.value
    #expect(secondResumed.withLock { $0 })
    #expect(buf.backpressureWaiterCount == 0)
    allowWrite.signal()
    await buf.waitForWritesToDrain()
}

@Test
func backpressureWaiterWakesOnPurge() async throws {
    let enteredWrite = OSAllocatedUnfairLock(initialState: false)
    let didPause = OSAllocatedUnfairLock(initialState: false)
    let allowWrite = DispatchSemaphore(value: 0)
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 2,
        chunkPlaintextSize: 1024,
        highWatermarkBytes: 30_000,
        lowWatermarkBytes: 20_000,
        beforeWriteHandler: {
            let shouldWait = didPause.withLock { paused in
                guard !paused else { return false }
                paused = true
                return true
            }
            if shouldWait {
                enteredWrite.withLock { $0 = true }
                allowWrite.wait()
            }
        }
    )
    defer { allowWrite.signal() }

    for index in 0..<4 {
        _ = try buf.appendStrip(
            rgbaPixels: makePatternStrip(width: 32, height: 150, seed: UInt8(index * 29)),
            height: 150
        )
    }
    for _ in 0..<100 where !enteredWrite.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
    }

    let resumed = OSAllocatedUnfairLock(initialState: false)
    let waiter = Task {
        await buf.waitUntilMemoryRecovers()
        resumed.withLock { $0 = true }
    }
    for _ in 0..<100 where buf.backpressureWaiterCount == 0 {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(buf.backpressureWaiterCount == 1)

    buf.purge()
    await waiter.value
    #expect(resumed.withLock { $0 })
    #expect(buf.backpressureWaiterCount == 0)
    allowWrite.signal()
    await buf.waitForWritesToDrain()
}


@Test
func backpressureWaiterWakesOnWriteFailure() async throws {
    let buf = StripDiskStagingBuffer(
        width: 32,
        spillThresholdPixels: 512,
        maxInMemoryReferenceStrips: 1,
        chunkPlaintextSize: 1024,
        unlinkHandler: { _ in false },
        highWatermarkBytes: 30_000,
        lowWatermarkBytes: 20_000
    )
    defer { buf.purge() }

    for index in 0..<3 {
        _ = try buf.appendStrip(
            rgbaPixels: makePatternStrip(width: 32, height: 300, seed: UInt8(index * 17)),
            height: 300
        )
    }
    let resumed = OSAllocatedUnfairLock(initialState: false)
    let waiter = Task {
        await buf.waitUntilMemoryRecovers()
        resumed.withLock { $0 = true }
    }
    await waiter.value

    #expect(resumed.withLock { $0 })
    #expect(buf.failureError == .diskWriteFailed)
    #expect(!buf.isUnderBackpressure)
    #expect(throws: StripStagingError.diskWriteFailed) { _ = try buf.trimBottomRows(1) }
    #expect(!buf.undoLastStrip())
}

@Test
func backpressureWaitersNeverHangUnderConcurrentSealAndPurgeRace() async throws {
    for round in 0..<60 {
        let buf = StripDiskStagingBuffer(
            width: 32,
            spillThresholdPixels: 64,
            maxInMemoryReferenceStrips: 1,
            chunkPlaintextSize: 1024,
            highWatermarkBytes: 4_096,
            lowWatermarkBytes: 1_024
        )
        defer { buf.purge() }

        for i in 0..<4 {
            _ = try buf.appendStrip(
                rgbaPixels: makePatternStrip(width: 32, height: 120, seed: UInt8((round + i) & 0xff)),
                height: 120
            )
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await buf.waitUntilMemoryRecovers()
                }
            }
            group.addTask {
                if round.isMultiple(of: 2) {
                    try? buf.seal()
                } else {
                    buf.purge()
                }
            }
            await group.waitForAll()
        }
        #expect(!buf.isUnderBackpressure)
    }
}
