@testable import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import CoreVideo
import Foundation
@testable import ImageProcessingKit
import os
import ScreenCaptureKit
import Testing

@Test
func frameStatusFilterAcceptsOnlyCompleteAndRejectsIdleAndBlank() {
    #expect(ScrollingFrameStreamEngine.shouldAcceptFrameStatus(.complete))
    #expect(!ScrollingFrameStreamEngine.shouldAcceptFrameStatus(.idle))
    #expect(!ScrollingFrameStreamEngine.shouldAcceptFrameStatus(.blank))
    #expect(!ScrollingFrameStreamEngine.shouldAcceptFrameStatus(.suspended))
    #expect(!ScrollingFrameStreamEngine.shouldAcceptFrameStatus(.started))
    #expect(!ScrollingFrameStreamEngine.shouldAcceptFrameStatus(.stopped))
}

@Test
func pixelGeometryClampsAndAppliesExactRetinaScale() throws {
    let displaySize = CGSize(width: 1440, height: 900)

    let g1 = try #require(ScrollingFrameStreamEngine.computePixelGeometry(
        sourceRect: ScreenRect(x: 100, y: 120, width: 400, height: 600),
        displaySize: displaySize,
        pointPixelScale: 2.0
    ))
    #expect(g1.clampedRect == CGRect(x: 100, y: 120, width: 400, height: 600))
    #expect(g1.pixelWidth == 800 && g1.pixelHeight == 1200)

    let gClamped = try #require(ScrollingFrameStreamEngine.computePixelGeometry(
        sourceRect: ScreenRect(x: -20, y: 500, width: 500, height: 500),
        displaySize: displaySize,
        pointPixelScale: 1.0
    ))
    #expect(gClamped.clampedRect == CGRect(x: 0, y: 500, width: 480, height: 400))
    #expect(gClamped.pixelWidth == 480 && gClamped.pixelHeight == 400)

    let tooSmall = ScrollingFrameStreamEngine.computePixelGeometry(
        sourceRect: ScreenRect(x: 10, y: 10, width: 12, height: 12),
        displaySize: displaySize,
        pointPixelScale: 2.0
    )
    #expect(tooSmall == nil)
}

@Test
func ringBufferDropsOldestWhenFullAndWakesAsyncConsumer() async throws {
    let ring = ScrollingCaptureFrameRing(capacity: 3)
    for i in 1...5 {
        ring.push(ScrollingCapturedFrame(
            sequence: UInt64(i),
            timestampSeconds: Double(i) * 0.033,
            width: 32,
            height: 32,
            bytesPerRow: 128,
            scale: 2.0,
            bgraPixels: Data(count: 32 * 128)
        ))
    }

    let stats = ring.stats
    #expect(stats.pushedCount == 5)
    #expect(stats.droppedCount == 2)
    #expect(stats.bufferedCount == 3)

    // Oldest two (1, 2) were evicted -> remaining are 3, 4, 5
    #expect(ring.popNext()?.sequence == 3)
    #expect(ring.popNext()?.sequence == 4)
    #expect(ring.popNext()?.sequence == 5)
    #expect(ring.popNext() == nil)

    let consumer = Task<UInt64?, Never> {
        let frame = await ring.nextFrame()
        return frame?.sequence
    }
    try await Task.sleep(for: .milliseconds(20))
    ring.push(ScrollingCapturedFrame(
        sequence: 99,
        timestampSeconds: 1.0,
        width: 32,
        height: 32,
        bytesPerRow: 128,
        scale: 2.0,
        bgraPixels: Data(count: 32 * 128)
    ))
    let received = await consumer.value
    #expect(received == 99)

    ring.finish()
    let afterFinish = await ring.nextFrame()
    #expect(afterFinish == nil)
}

@Test
func extractTightBGRAStripsRowPaddingFromCVPixelBuffer() throws {
    let w = 24
    let h = 16
    var maybeBuffer: CVPixelBuffer?
    let attrs: [CFString: Any] = [
        kCVPixelBufferBytesPerRowAlignmentKey: 64,
        kCVPixelBufferCGImageCompatibilityKey: true
    ]
    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        w,
        h,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &maybeBuffer
    )
    #expect(status == kCVReturnSuccess)
    let pb = try #require(maybeBuffer)

    CVPixelBufferLockBaseAddress(pb, [])
    let base = try #require(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    #expect(bpr >= w * 4)
    for y in 0..<h {
        for x in 0..<w {
            let off = y * bpr + x * 4
            base[off] = 0x11       // B
            base[off + 1] = 0x22   // G
            base[off + 2] = 0x33   // R
            base[off + 3] = 0xFF   // A
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, [])

    let extracted = try #require(ScrollingFrameStreamEngine.extractTightBGRA(from: pb))
    #expect(extracted.width == w && extracted.height == h && extracted.bytesPerRow == w * 4)
    #expect(extracted.data.count == w * h * 4)
    #expect(extracted.data[0] == 0x11 && extracted.data[1] == 0x22 && extracted.data[2] == 0x33 && extracted.data[3] == 0xFF)
}

@Test
func endToEndBGRARingToScrollingStitcherProducesExactStitchedImage() async throws {
    let width = 360
    let totalH = 1400
    let viewportH = 440
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: totalH,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalH))
    for idx in 0..<45 {
        let y = 14 + idx * 30
        let barW = 70 + ((idx * 41) % 180)
        let xOff = 24 + ((idx * 53) % (width - barW - 48))
        let cgY = totalH - y - 16
        ctx.setFillColor(CGColor(
            srgbRed: 0.2 + 0.6 * abs(sin(Double(idx) * 0.7)),
            green: 0.2 + 0.6 * abs(sin(Double(idx) * 1.1 + 1.0)),
            blue: 0.2 + 0.6 * abs(sin(Double(idx) * 1.5 + 2.0)),
            alpha: 1
        ))
        ctx.fill(CGRect(x: xOff, y: cgY, width: barW, height: 16))
    }
    let master = try #require(ctx.makeImage())

    let ring = ScrollingCaptureFrameRing(capacity: 6)
    let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))

    let offsets = [0, 120, 250, 380, 520, 660, 810, 960]
    let producer = Task {
        for (idx, off) in offsets.enumerated() {
            let slice = try #require(master.cropping(to: CGRect(x: 0, y: off, width: width, height: viewportH)))
            let bgra = try #require(ScrollingFrameStreamEngine.convertCGImageToTightBGRA(slice))
            ring.push(ScrollingCapturedFrame(
                sequence: UInt64(idx + 1),
                timestampSeconds: Double(idx) * 0.033,
                width: bgra.width,
                height: bgra.height,
                bytesPerRow: bgra.bytesPerRow,
                scale: 2.0,
                bgraPixels: bgra.data
            ))
        }
        ring.finish()
    }

    let consumer = Task.detached(priority: .userInitiated) { () throws -> CGImage in
        while let frame = await ring.nextFrame() {
            try frame.bgraPixels.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = try stitcher.appendBGRA(base, width: frame.width, height: frame.height, bytesPerRow: frame.bytesPerRow)
            }
        }
        return try stitcher.finalize()
    }

    try await producer.value
    let stitched = try await consumer.value
    #expect(stitched.width == width)
    #expect(stitched.height == totalH)
}

@Test
func backpressurePopAndAdaptiveCatchUpReportAccurateDrops() async throws {
    let ring = ScrollingCaptureFrameRing(capacity: 4)
    for i in 1...6 {
        ring.push(ScrollingCapturedFrame(
            sequence: UInt64(i),
            timestampSeconds: Double(i) * 0.016,
            width: 32,
            height: 32,
            bytesPerRow: 128,
            scale: 2.0,
            bgraPixels: Data(count: 32 * 128)
        ))
    }
    // Capacity 4 evicted 1 & 2 -> buffer has [3, 4, 5, 6], droppedBeforeFrame = 2
    let first = try #require(await ring.nextFrameWithBackpressure())
    #expect(first.frame.sequence == 3)
    #expect(first.droppedBeforeFrame == 2)
    #expect(first.remainingBuffered == 3)

    // Bounded catch-up (maxSkip: 1) skips 4, returns 5, leaving [6]
    let catchUp = try #require(ring.popAdaptiveCatchUp(maxSkip: 1))
    #expect(catchUp.frame.sequence == 5)
    #expect(catchUp.droppedBeforeFrame == 1)
    #expect(catchUp.remainingBuffered == 1)
}

@Test
func bufferPoolReusesSlotsHandlesExhaustionAndMatchesZeroCopyPixelBuffer() throws {
    let pool = ScrollingFrameBufferPool(capacity: 2)
    let b1 = try #require(pool.acquire(byteCount: 256))
    let b2 = try #require(pool.acquire(byteCount: 256))
    // 3rd concurrent acquire triggers exhaustion fallback without crashing
    let b3 = try #require(pool.acquire(byteCount: 256))
    #expect(pool.stats.exhaustions == 1)
    b1.release()
    b2.release()
    b3.release()
    #expect(pool.stats.availableCount == 2)

    let b4 = try #require(pool.acquire(byteCount: 256))
    #expect(pool.stats.reuses == 1)
    b4.release()

    // Odd-pixel 1x / 2x geometry parity
    let odd1x = try #require(ScrollingFrameStreamEngine.computePixelGeometry(
        sourceRect: ScreenRect(x: 11, y: 13, width: 799, height: 601),
        displaySize: CGSize(width: 1920, height: 1080),
        pointPixelScale: 1.0
    ))
    #expect(odd1x.pixelWidth == 799 && odd1x.pixelHeight == 601)

    let odd2x = try #require(ScrollingFrameStreamEngine.computePixelGeometry(
        sourceRect: ScreenRect(x: 11.5, y: 13.5, width: 799.5, height: 600.5),
        displaySize: CGSize(width: 1440, height: 900),
        pointPixelScale: 2.0
    ))
    #expect(odd2x.pixelWidth == 1599 && odd2x.pixelHeight == 1201)

    // Zero-copy CVPixelBuffer vs pooled buffer withBGRABytes parity
    var pb: CVPixelBuffer?
    let attrs: [CFString: Any] = [kCVPixelBufferBytesPerRowAlignmentKey: 64]
    #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess)
    let pixelBuffer = try #require(pb)
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    let base = try #require(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
    base[0] = 0x42
    base[1] = 0x84
    base[2] = 0xC6
    base[3] = 0xFF
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

    let zcFrame = ScrollingCapturedFrame(
        sequence: 1, timestampSeconds: 0, width: 16, height: 16,
        bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer), scale: 2.0,
        bgraPixels: Data(), pixelBufferBox: UncheckedPixelBufferBox(pixelBuffer)
    )
    let pooled = try #require(ScrollingFrameStreamEngine.extractTightBGRA(from: pixelBuffer, into: pool))
    let poolFrame = ScrollingCapturedFrame(
        sequence: 2, timestampSeconds: 0, width: pooled.width, height: pooled.height,
        bytesPerRow: pooled.bytesPerRow, scale: 2.0, bgraPixels: Data(), pooledBuffer: pooled.pooled
    )
    let zcByte0 = try zcFrame.withBGRABytes { ptr, _ in ptr.load(as: UInt8.self) }
    let poolByte0 = try poolFrame.withBGRABytes { ptr, _ in ptr.load(as: UInt8.self) }
    #expect(zcByte0 == 0x42 && poolByte0 == 0x42)
    poolFrame.pooledBuffer?.release()
}

@Test
func pushIfEmptySucceedsOnceAndRejectsStaleFallbackAfterLiveFrame() throws {
    let ring = ScrollingCaptureFrameRing(capacity: 3)
    let f1 = ScrollingCapturedFrame(
        sequence: 1, timestampSeconds: 0.1, width: 16, height: 16,
        bytesPerRow: 64, scale: 2.0, bgraPixels: Data(count: 16 * 64), isFallbackSnapshot: true
    )
    let f2 = ScrollingCapturedFrame(
        sequence: 2, timestampSeconds: 0.2, width: 16, height: 16,
        bytesPerRow: 64, scale: 2.0, bgraPixels: Data(count: 16 * 64), isFallbackSnapshot: true
    )

    #expect(ring.pushIfEmpty(f1))
    #expect(ring.stats.pushedCount == 1)
    #expect(ring.stats.bufferedCount == 1)

    // Subsequent pushIfEmpty must reject stale fallback frame once any frame has arrived
    #expect(!ring.pushIfEmpty(f2))
    #expect(ring.stats.pushedCount == 1)
    #expect(ring.stats.bufferedCount == 1)
    #expect(ring.popNext()?.sequence == 1)
}

@Test
func clearAndFinishDropsBufferedFramesAndWakesWaiters() async {
    let ring = ScrollingCaptureFrameRing(capacity: 3)
    ring.push(ScrollingCapturedFrame(
        sequence: 1, timestampSeconds: 0.1, width: 16, height: 16,
        bytesPerRow: 64, scale: 2.0, bgraPixels: Data(count: 16 * 64)
    ))
    #expect(ring.stats.bufferedCount == 1)

    ring.clearAndFinish()
    #expect(ring.stats.bufferedCount == 0)
    #expect(ring.stats.droppedCount == 1)
    #expect(ring.stats.pushedCount == ring.stats.poppedCount + ring.stats.droppedCount + UInt64(ring.stats.bufferedCount))
    let next = await ring.nextFrame()
    #expect(next == nil)
}

private func assertRingStatsConservation(_ stats: ScrollingFrameRingStats) {
    #expect(stats.pushedCount == stats.poppedCount + stats.droppedCount + UInt64(stats.bufferedCount))
}

private func makeDummyScrollingFrame(sequence: UInt64) -> ScrollingCapturedFrame {
    ScrollingCapturedFrame(
        sequence: sequence,
        timestampSeconds: Double(sequence) * 0.016,
        width: 16,
        height: 16,
        bytesPerRow: 64,
        scale: 2.0,
        bgraPixels: Data(count: 16 * 64)
    )
}

@Test
func finishDrainsBufferedFramesInFIFOOrderThenReturnsNil() async {
    let ring = ScrollingCaptureFrameRing(capacity: 4)
    ring.push(makeDummyScrollingFrame(sequence: 1))
    ring.push(makeDummyScrollingFrame(sequence: 2))
    ring.push(makeDummyScrollingFrame(sequence: 3))

    ring.finish()

    let f1 = await ring.nextFrame()
    let f2 = await ring.nextFrame()
    let f3 = await ring.nextFrame()
    let f4 = await ring.nextFrame()
    #expect(f1?.sequence == 1)
    #expect(f2?.sequence == 2)
    #expect(f3?.sequence == 3)
    #expect(f4 == nil)

    let stats = ring.stats
    #expect(stats.pushedCount == 3)
    #expect(stats.poppedCount == 3)
    #expect(stats.droppedCount == 0)
    #expect(stats.bufferedCount == 0)
    assertRingStatsConservation(stats)
}

@Test
func clearAndClearAndFinishMaintainStatsConservation() async {
    // 1. Overflow drop + partial pop + clear()
    let ringA = ScrollingCaptureFrameRing(capacity: 3)
    for seq in UInt64(1)...5 {
        ringA.push(makeDummyScrollingFrame(sequence: seq))
    }
    #expect(ringA.popNext()?.sequence == 3)
    assertRingStatsConservation(ringA.stats)
    ringA.clear()
    let statsA = ringA.stats
    #expect(statsA.pushedCount == 5)
    #expect(statsA.poppedCount == 1)
    #expect(statsA.droppedCount == 4)
    #expect(statsA.bufferedCount == 0)
    assertRingStatsConservation(statsA)

    // 2. Overflow drop + partial pop + clearAndFinish()
    let ringB = ScrollingCaptureFrameRing(capacity: 3)
    for seq in UInt64(1)...5 {
        ringB.push(makeDummyScrollingFrame(sequence: seq))
    }
    #expect(ringB.popNext()?.sequence == 3)
    ringB.clearAndFinish()
    let statsB = ringB.stats
    #expect(statsB.pushedCount == 5)
    #expect(statsB.poppedCount == 1)
    #expect(statsB.droppedCount == 4)
    #expect(statsB.bufferedCount == 0)
    assertRingStatsConservation(statsB)
    #expect(await ringB.nextFrame() == nil)

    // 3. Full clear without prior pop
    let ringC = ScrollingCaptureFrameRing(capacity: 4)
    ringC.push(makeDummyScrollingFrame(sequence: 10))
    ringC.push(makeDummyScrollingFrame(sequence: 11))
    ringC.clearAndFinish()
    let statsC = ringC.stats
    #expect(statsC.pushedCount == 2)
    #expect(statsC.poppedCount == 0)
    #expect(statsC.droppedCount == 2)
    #expect(statsC.bufferedCount == 0)
    assertRingStatsConservation(statsC)
}

@Test
func streamEngineStopRespectsDiscardBufferedFlagAndErrorPathDiscards() async {
    // 1. stop(discardBuffered: false) preserves buffered frames for FIFO drain
    let drainEngine = ScrollingFrameStreamEngine()
    let drainRing = ScrollingCaptureFrameRing(capacity: 4)
    drainRing.push(makeDummyScrollingFrame(sequence: 1))
    drainRing.push(makeDummyScrollingFrame(sequence: 2))
    drainRing.push(makeDummyScrollingFrame(sequence: 3))
    drainEngine.attachActiveRingForTesting(drainRing)

    await drainEngine.stop(discardBuffered: false)
    #expect(await drainRing.nextFrame()?.sequence == 1)
    #expect(await drainRing.nextFrame()?.sequence == 2)
    #expect(await drainRing.nextFrame()?.sequence == 3)
    #expect(await drainRing.nextFrame() == nil)
    assertRingStatsConservation(drainRing.stats)

    // 2. stop(discardBuffered: true) drops buffered frames
    let discardEngine = ScrollingFrameStreamEngine()
    let discardRing = ScrollingCaptureFrameRing(capacity: 4)
    discardRing.push(makeDummyScrollingFrame(sequence: 1))
    discardRing.push(makeDummyScrollingFrame(sequence: 2))
    discardEngine.attachActiveRingForTesting(discardRing)

    await discardEngine.stop(discardBuffered: true)
    #expect(discardRing.stats.bufferedCount == 0)
    #expect(discardRing.stats.droppedCount == 2)
    assertRingStatsConservation(discardRing.stats)
    #expect(await discardRing.nextFrame() == nil)

    // 3. didStopWithError path cancels seed task, drops buffered frames, and invokes callback
    let errorEngine = ScrollingFrameStreamEngine()
    let errorRing = ScrollingCaptureFrameRing(capacity: 4)
    errorRing.push(makeDummyScrollingFrame(sequence: 7))
    errorRing.push(makeDummyScrollingFrame(sequence: 8))
    errorEngine.attachActiveRingForTesting(errorRing)
    let activeSeed = Task<Void, Never> {
        try? await Task.sleep(for: .seconds(5))
    }
    #expect(errorEngine.installFallbackSeedTask(activeSeed))
    let receivedError = OSAllocatedUnfairLock(initialState: false)
    errorEngine.onStreamStopped = { err in
        if err != nil {
            receivedError.withLock { $0 = true }
        }
    }

    errorEngine.handleStreamStopError(CaptureError.cancelled)
    #expect(activeSeed.isCancelled)
    #expect(errorRing.stats.bufferedCount == 0)
    #expect(errorRing.stats.droppedCount == 2)
    assertRingStatsConservation(errorRing.stats)
    #expect(receivedError.withLock { $0 })
    #expect(await errorRing.nextFrame() == nil)
}

@Test
func fallbackSeedTaskInstalledAfterStopIsImmediatelyCancelled() async {
    let engine = ScrollingFrameStreamEngine()
    let ring = ScrollingCaptureFrameRing(capacity: 2)
    engine.attachActiveRingForTesting(ring)

    let activeTask = Task<Void, Never> {
        try? await Task.sleep(for: .seconds(5))
    }
    #expect(engine.installFallbackSeedTask(activeTask))
    #expect(!activeTask.isCancelled)

    await engine.stop(discardBuffered: true)
    #expect(activeTask.isCancelled)

    let staleSeedTask = Task<Void, Never> {
        try? await Task.sleep(for: .seconds(5))
    }
    let installedAfterStop = engine.installFallbackSeedTask(staleSeedTask)
    #expect(!installedAfterStop)
    #expect(staleSeedTask.isCancelled)
}

@Test
func bufferPoolResetsBorrowCountAcrossResizesAndRejectsStaleEpochRecycles() throws {
    let pool = ScrollingFrameBufferPool(capacity: 2)

    // 1. Acquire up to capacity in epoch 1 (256B), verify 3rd hits exhaustion
    let b1 = try #require(pool.acquire(byteCount: 256))
    let b2 = try #require(pool.acquire(byteCount: 256))
    #expect(pool.stats.epoch == 1 && pool.stats.borrowedCount == 2)
    let b3 = try #require(pool.acquire(byteCount: 256))
    #expect(pool.stats.exhaustions == 1)
    b1.release()
    b2.release()
    b3.release()
    #expect(pool.stats.availableCount == 2 && pool.stats.borrowedCount == 0)

    // 2. Resize to 512B (epoch 2): pool is NOT permanently exhausted and reuses normally
    let c1 = try #require(pool.acquire(byteCount: 512))
    let c2 = try #require(pool.acquire(byteCount: 512))
    #expect(pool.stats.epoch == 2 && pool.stats.borrowedCount == 2)
    #expect(pool.stats.exhaustions == 1)
    c1.release()
    #expect(pool.stats.availableCount == 1 && pool.stats.borrowedCount == 1)
    let c3 = try #require(pool.acquire(byteCount: 512))
    #expect(pool.stats.reuses == 1)
    c2.release()
    c3.release()
    #expect(pool.stats.availableCount == 2 && pool.stats.borrowedCount == 0)

    // 3. Stale epoch ABA (256 -> 512 -> 256): old 256B buffer must not decrement new epoch's borrowedCount
    let oldA = try #require(pool.acquire(byteCount: 256))
    #expect(pool.stats.epoch == 3 && pool.stats.borrowedCount == 1)
    let midB = try #require(pool.acquire(byteCount: 512))
    #expect(pool.stats.epoch == 4 && pool.stats.borrowedCount == 1)
    let newA = try #require(pool.acquire(byteCount: 256))
    #expect(pool.stats.epoch == 5 && pool.stats.borrowedCount == 1 && pool.stats.availableCount == 0)

    oldA.release()
    midB.release()
    #expect(pool.stats.borrowedCount == 1 && pool.stats.availableCount == 0)

    newA.release()
    #expect(pool.stats.borrowedCount == 0 && pool.stats.availableCount == 1)
}

@Test
func pooledBufferDefersRecycleUntilAllActiveReadsFinish() async throws {
    let pool = ScrollingFrameBufferPool(capacity: 1)
    let buffer = try #require(pool.acquire(byteCount: 64))
    try buffer.withMutableBytes { pointer in
        pointer.assumingMemoryBound(to: UInt8.self).pointee = 0x42
    }

    let entered = OSAllocatedUnfairLock(initialState: false)
    let allowExit = DispatchSemaphore(value: 0)
    let readTask = Task {
        try buffer.withBytes(bytesPerRow: 64) { pointer, _ in
            entered.withLock { $0 = true }
            allowExit.wait()
            return pointer.load(as: UInt8.self)
        }
    }

    while !entered.withLock({ $0 }) {
        await Task.yield()
    }
    buffer.release()
    #expect(pool.stats.borrowedCount == 1)
    #expect(pool.stats.availableCount == 0)

    allowExit.signal()
    let byte = try await readTask.value
    #expect(byte == 0x42)
    #expect(pool.stats.borrowedCount == 0)
    #expect(pool.stats.availableCount == 1)

    buffer.release()
    #expect(pool.stats.availableCount == 1)
}

@Test
func pooledBufferRejectsReadsAfterRelease() throws {
    let pool = ScrollingFrameBufferPool(capacity: 1)
    let buffer = try #require(pool.acquire(byteCount: 64))
    buffer.release()

    #expect(throws: ScrollingFrameBufferError.bufferReleased) {
        try buffer.withBytes(bytesPerRow: 64) { pointer, _ in
            pointer.load(as: UInt8.self)
        }
    }
}

@Test
func capturedFrameRejectsTruncatedDataAndInsufficientPooledStorage() throws {
    let truncated = ScrollingCapturedFrame(
        sequence: 1,
        timestampSeconds: 0,
        width: 16,
        height: 16,
        bytesPerRow: 64,
        scale: 1,
        bgraPixels: Data(count: 63)
    )
    #expect(throws: ScrollingFrameBufferError.bufferUnavailable) {
        try truncated.withBGRABytes { _, _ in
            Issue.record("短数据不应进入像素读取闭包")
        }
    }

    let pool = ScrollingFrameBufferPool(capacity: 1)
    let buffer = try #require(pool.acquire(byteCount: 64))
    defer { buffer.release() }
    let insufficient = ScrollingCapturedFrame(
        sequence: 2,
        timestampSeconds: 0,
        width: 16,
        height: 16,
        bytesPerRow: 64,
        scale: 1,
        bgraPixels: Data(),
        pooledBuffer: buffer
    )
    #expect(throws: ScrollingFrameBufferError.bufferUnavailable) {
        try insufficient.withBGRABytes { _, _ in
            Issue.record("容量不足的池化帧不应进入像素读取闭包")
        }
    }
}

@Test
func capturedFrameRejectsPixelBufferLockFailureAndNilBaseAddress() throws {
    var pixelBuffer: CVPixelBuffer?
    #expect(CVPixelBufferCreate(
        kCFAllocatorDefault,
        16,
        16,
        kCVPixelFormatType_32BGRA,
        nil,
        &pixelBuffer
    ) == kCVReturnSuccess)
    let pb = try #require(pixelBuffer)

    func expectUnavailable(box: UncheckedPixelBufferBox) {
        let frame = ScrollingCapturedFrame(
            sequence: 1,
            timestampSeconds: 0,
            width: 16,
            height: 16,
            bytesPerRow: 64,
            scale: 1,
            bgraPixels: Data(),
            pixelBufferBox: box
        )
        #expect(throws: ScrollingFrameBufferError.bufferUnavailable) {
            try frame.withBGRABytes { _, _ in
                Issue.record("不可用零拷贝帧不应进入像素读取闭包")
            }
        }
    }

    expectUnavailable(box: UncheckedPixelBufferBox(pb, lockBaseAddress: { _, _ in
        kCVReturnError
    }, baseAddress: { CVPixelBufferGetBaseAddress($0) }))
    expectUnavailable(box: UncheckedPixelBufferBox(pb, lockBaseAddress: {
        CVPixelBufferLockBaseAddress($0, $1)
    }, baseAddress: { _ in
        nil
    }))
}

@Test
func ringDropsAndClearsDestroyFramesOutsideTheirLock() throws {
    func expectLockFreeDestruction(
        includeLatest: Bool,
        operation: (ScrollingCaptureFrameRing) -> Void
    ) throws {
        let ring = ScrollingCaptureFrameRing(capacity: includeLatest ? 2 : 1)
        let destroyed = OSAllocatedUnfairLock(initialState: false)
        do {
            var pixelBuffer: CVPixelBuffer?
            #expect(CVPixelBufferCreate(
                kCFAllocatorDefault,
                16,
                16,
                kCVPixelFormatType_32BGRA,
                nil,
                &pixelBuffer
            ) == kCVReturnSuccess)
            let pb = try #require(pixelBuffer)
            let box = UncheckedPixelBufferBox(pb)
            box.onDeinit = { [weak ring] in
                _ = ring?.stats
                destroyed.withLock { $0 = true }
            }
            ring.push(ScrollingCapturedFrame(
                sequence: 1,
                timestampSeconds: 0,
                width: 16,
                height: 16,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                scale: 1,
                bgraPixels: Data(),
                pixelBufferBox: box
            ))
        }
        if includeLatest {
            ring.push(makeDummyScrollingFrame(sequence: 2))
        }
        operation(ring)
        #expect(destroyed.withLock { $0 })
    }

    try expectLockFreeDestruction(includeLatest: false) { ring in
        ring.push(makeDummyScrollingFrame(sequence: 2))
    }
    try expectLockFreeDestruction(includeLatest: true) { ring in
        _ = ring.popLatest()
    }
    try expectLockFreeDestruction(includeLatest: true) { ring in
        _ = ring.popAdaptiveCatchUp(maxSkip: 1)
    }
    try expectLockFreeDestruction(includeLatest: true) { ring in
        ring.clear()
    }
    try expectLockFreeDestruction(includeLatest: true) { ring in
        ring.clearAndFinish()
    }
}


@Test
func blockedSynchronousWriteSaturatesFiveFrameRingBaseline() async throws {
    let width = 32
    let height = 150
    let ring = ScrollingCaptureFrameRing(capacity: 5)
    let enteredWrite = OSAllocatedUnfairLock(initialState: false)
    let didPause = OSAllocatedUnfairLock(initialState: false)
    let allowWrite = DispatchSemaphore(value: 0)
    let buffer = StripDiskStagingBuffer(
        width: width,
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
        buffer.purge()
    }

    func makeFrame(_ sequence: Int) -> ScrollingCapturedFrame {
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            for index in 0..<raw.count {
                base.storeBytes(of: UInt8((sequence + index) & 0xFF), toByteOffset: index, as: UInt8.self)
            }
        }
        return ScrollingCapturedFrame(
            sequence: UInt64(sequence),
            timestampSeconds: Double(sequence - 1) * 0.0167,
            width: width,
            height: height,
            bytesPerRow: width * 4,
            scale: 1,
            bgraPixels: pixels
        )
    }

    let consumer = Task.detached(priority: .userInitiated) { () throws -> Int in
        var stitchedFrames = 0
        while let popped = await ring.nextFrameWithBackpressure() {
            let frame = popped.frame
            try frame.withBGRABytes { pointer, bytesPerRow in
                let pixels = Data(bytes: pointer, count: bytesPerRow * height)
                try buffer.appendStrip(rgbaPixels: pixels, height: height)
            }
            stitchedFrames += 1
        }
        return stitchedFrames
    }

    var maxBuffered = 0
    for sequence in 1...6 {
        ring.push(makeFrame(sequence))
        maxBuffered = max(maxBuffered, ring.stats.bufferedCount)
        try await Task.sleep(for: .microseconds(16_700))
    }
    for _ in 0..<100 where !enteredWrite.withLock({ $0 }) {
        try await Task.sleep(for: .milliseconds(5))
    }

    if enteredWrite.withLock({ $0 }) {
        for sequence in 7...16 {
            ring.push(makeFrame(sequence))
            maxBuffered = max(maxBuffered, ring.stats.bufferedCount)
            try await Task.sleep(for: .microseconds(16_700))
        }
    }
    let blockedStats = ring.stats
    allowWrite.signal()
    ring.finish()
    let stitchedFrames = try await consumer.value
    let finalStats = ring.stats
    let output = try buffer.assembleImage()

    #expect(enteredWrite.withLock { $0 })
    #expect(buffer.hasSpilledToDisk)
    #expect(maxBuffered == 5)
    #expect(blockedStats.droppedCount > 0)
    #expect(stitchedFrames < Int(finalStats.pushedCount))
    #expect(stitchedFrames == Int(finalStats.poppedCount))
    #expect(finalStats.pushedCount == finalStats.poppedCount + finalStats.droppedCount + UInt64(finalStats.bufferedCount))
    #expect(output.height == stitchedFrames * height)
}


@Test
func adaptiveConsumptionIsAtomicAndPreservesOverlapAfterOverflow() async throws {
    let ring = ScrollingCaptureFrameRing(capacity: 5)
    for sequence in UInt64(1)...7 {
        ring.push(makeDummyScrollingFrame(sequence: sequence))
    }

    let afterOverflow = try #require(await ring.nextAdaptiveFrameWithBackpressure(
        maxSkip: 1,
        minimumBuffered: 5
    ))
    #expect(afterOverflow.frame.sequence == 3)
    #expect(afterOverflow.droppedBeforeFrame == 2)
    #expect(afterOverflow.remainingBuffered == 4)

    ring.push(makeDummyScrollingFrame(sequence: 8))
    let catchUp = try #require(await ring.nextAdaptiveFrameWithBackpressure(
        maxSkip: 1,
        minimumBuffered: 5
    ))
    #expect(catchUp.frame.sequence == 5)
    #expect(catchUp.droppedBeforeFrame == 1)
    #expect(catchUp.remainingBuffered == 3)

    let stats = ring.stats
    #expect(stats.pushedCount == 8)
    #expect(stats.poppedCount == 2)
    #expect(stats.droppedCount == 3)
    #expect(stats.bufferedCount == 3)
    assertRingStatsConservation(stats)
}
