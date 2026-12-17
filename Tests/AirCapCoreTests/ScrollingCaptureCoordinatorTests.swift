import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit
import os
import Testing
@testable import AirCapCore

private final class MockScrollingFrameStreamEngine: ScrollingFrameStreamControlling, @unchecked Sendable {
    struct State: @unchecked Sendable {
        var ring: ScrollingCaptureFrameRing?
        var stopDiscardFlags: [Bool] = []
        var tailFramesOnStop: [ScrollingCapturedFrame] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    var onStreamStopped: (@Sendable (Error?) -> Void)?
    var beforeStop: (@Sendable () async -> Void)?
    private let startScale: Double
    private let pixelWidth: Int
    private let pixelHeight: Int

    init(scale: Double = 1.0, pixelWidth: Int = 360, pixelHeight: Int = 440) {
        self.startScale = scale
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    var currentRing: ScrollingCaptureFrameRing? {
        lock.withLock { $0.ring }
    }

    var stopDiscardFlags: [Bool] {
        lock.withLock { $0.stopDiscardFlags }
    }

    func setTailFramesOnStop(_ frames: [ScrollingCapturedFrame]) {
        lock.withLock { $0.tailFramesOnStop = frames }
    }

    func start(config: ScrollingStreamConfig) async throws -> ScrollingStreamStartInfo {
        let ring = ScrollingCaptureFrameRing(capacity: config.ringCapacity)
        lock.withLock { state in
            state.ring = ring
        }
        return ScrollingStreamStartInfo(
            ring: ring,
            scale: startScale,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            clampedSourceRect: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        )
    }

    func stop(discardBuffered: Bool) async {
        await beforeStop?()
        let (ring, tailFrames) = lock.withLock { state -> (ScrollingCaptureFrameRing?, [ScrollingCapturedFrame]) in
            state.stopDiscardFlags.append(discardBuffered)
            let frames = state.tailFramesOnStop
            state.tailFramesOnStop = []
            return (state.ring, frames)
        }
        guard let ring else { return }
        for frame in tailFrames {
            ring.push(frame)
        }
        if discardBuffered {
            ring.clearAndFinish()
        } else {
            ring.finish()
        }
    }

    func simulateStreamError(_ error: Error) {
        let ring = lock.withLock { $0.ring }
        ring?.clearAndFinish()
        onStreamStopped?(error)
    }
}

@Suite(.serialized)
@MainActor
struct ScrollingCaptureCoordinatorTests {
    private func makeTexturedMasterImage(width: Int = 360, height: Int = 720) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for idx in 0..<24 {
            let y = 14 + idx * 28
            let barW = 70 + ((idx * 41) % 180)
            let xOff = 24 + ((idx * 53) % (width - barW - 48))
            let cgY = height - y - 16
            ctx.setFillColor(CGColor(
                srgbRed: 0.2 + 0.6 * abs(sin(Double(idx) * 0.7)),
                green: 0.2 + 0.6 * abs(sin(Double(idx) * 1.1 + 1.0)),
                blue: 0.2 + 0.6 * abs(sin(Double(idx) * 1.5 + 2.0)),
                alpha: 1
            ))
            ctx.fill(CGRect(x: xOff, y: cgY, width: barW, height: 16))
        }
        return try #require(ctx.makeImage())
    }

    private func makeSliceFrame(from master: CGImage, offsetY: Int, viewportH: Int, sequence: UInt64) throws -> ScrollingCapturedFrame {
        let slice = try #require(master.cropping(to: CGRect(x: 0, y: offsetY, width: master.width, height: viewportH)))
        let bgra = try #require(ScrollingFrameStreamEngine.convertCGImageToTightBGRA(slice))
        return ScrollingCapturedFrame(
            sequence: sequence,
            timestampSeconds: Double(sequence) * 0.033,
            width: bgra.width,
            height: bgra.height,
            bytesPerRow: bgra.bytesPerRow,
            scale: 1.0,
            bgraPixels: bgra.data
        )
    }

    private func makeTarget() -> ScrollingCaptureTarget {
        ScrollingCaptureTarget(
            displayID: 1,
            localCGRect: ScreenRect(x: 0, y: 0, width: 360, height: 440),
            screenRect: NSRect(x: 0, y: 0, width: 360, height: 440),
            scale: 1.0
        )
    }

    private func waitUntil(timeoutSeconds: Double = 2.0, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for coordinator condition")
                throw CaptureError.cancelled
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test
    func coordinatorNormalCompletionRequestsDiscardBufferedFalseAndDrainsTailFrames() async throws {
        let master = try makeTexturedMasterImage(width: 360, height: 720)
        let f1 = try makeSliceFrame(from: master, offsetY: 0, viewportH: 440, sequence: 1)
        let f2 = try makeSliceFrame(from: master, offsetY: 140, viewportH: 440, sequence: 2)
        let tailFrame = try makeSliceFrame(from: master, offsetY: 280, viewportH: 440, sequence: 3)

        let mockEngine = MockScrollingFrameStreamEngine(scale: 1.0, pixelWidth: 360, pixelHeight: 440)
        let coordinator = ScrollingCaptureCoordinator(streamEngine: mockEngine, showsOverlayUI: false)
        let hotKeys = HotKeyManager()

        let captureTask = Task {
            try await coordinator.capture(target: makeTarget(), hotKeyManager: hotKeys)
        }

        try await waitUntil { mockEngine.currentRing != nil }
        let ring = try #require(mockEngine.currentRing)
        ring.push(f1)
        ring.push(f2)

        try await waitUntil { ring.stats.poppedCount >= 2 }

        // Inject tail frame right as stop(discardBuffered: false) runs so only FIFO drain stitches it
        mockEngine.setTailFramesOnStop([tailFrame])
        let stopEntered = OSAllocatedUnfairLock(initialState: false)
        let stopGate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        mockEngine.beforeStop = {
            stopEntered.withLock { $0 = true }
            await withCheckedContinuation { continuation in
                stopGate.withLock { $0 = continuation }
            }
        }
        coordinator.finish()
        try await waitUntil { stopEntered.withLock { $0 } }
        coordinator.cancel()
        #expect(mockEngine.stopDiscardFlags.isEmpty)
        stopGate.withLock { $0 }?.resume()

        let outcome = try await captureTask.value
        guard case .copy(let captured) = outcome else {
            Issue.record("Expected .copy outcome")
            return
        }

        #expect(mockEngine.stopDiscardFlags == [false])
        #expect(captured.image.width == 360)
        #expect(captured.image.height == 720)

        let stats = ring.stats
        #expect(stats.pushedCount == 3)
        #expect(stats.poppedCount == 3)
        #expect(stats.droppedCount == 0)
        #expect(stats.bufferedCount == 0)
    }

    @Test
    func coordinatorCancelAndStreamErrorRequestDiscardBufferedTrueAndDiscardBuffer() async throws {
        let master = try makeTexturedMasterImage(width: 360, height: 720)
        let f1 = try makeSliceFrame(from: master, offsetY: 0, viewportH: 440, sequence: 1)
        let unconsumed = try makeSliceFrame(from: master, offsetY: 140, viewportH: 440, sequence: 2)

        // 1. User cancel requests stop(discardBuffered: true)
        let cancelEngine = MockScrollingFrameStreamEngine(scale: 1.0, pixelWidth: 360, pixelHeight: 440)
        let cancelCoordinator = ScrollingCaptureCoordinator(streamEngine: cancelEngine, showsOverlayUI: false)
        let cancelHotKeys = HotKeyManager()

        let cancelTask = Task {
            try await cancelCoordinator.capture(target: makeTarget(), hotKeyManager: cancelHotKeys)
        }

        try await waitUntil { cancelEngine.currentRing != nil }
        let cancelRing = try #require(cancelEngine.currentRing)
        cancelRing.push(f1)
        try await waitUntil { cancelRing.stats.poppedCount >= 1 }

        cancelEngine.setTailFramesOnStop([unconsumed])
        cancelCoordinator.cancel()

        await #expect(throws: CaptureError.self) {
            _ = try await cancelTask.value
        }
        try await waitUntil { !cancelEngine.stopDiscardFlags.isEmpty }
        #expect(cancelEngine.stopDiscardFlags == [true])
        let cancelStats = cancelRing.stats
        #expect(cancelStats.bufferedCount == 0)
        #expect(cancelStats.pushedCount == cancelStats.poppedCount + cancelStats.droppedCount + UInt64(cancelStats.bufferedCount))

        // 2. Stream error triggers coordinator cancel -> stop(discardBuffered: true) & buffer discarded
        let errEngine = MockScrollingFrameStreamEngine(scale: 1.0, pixelWidth: 360, pixelHeight: 440)
        let errCoordinator = ScrollingCaptureCoordinator(streamEngine: errEngine, showsOverlayUI: false)
        let errHotKeys = HotKeyManager()

        let errTask = Task {
            try await errCoordinator.capture(target: makeTarget(), hotKeyManager: errHotKeys)
        }

        try await waitUntil { errEngine.currentRing != nil && errEngine.onStreamStopped != nil }
        let errRing = try #require(errEngine.currentRing)
        errRing.push(f1)
        try await waitUntil { errRing.stats.poppedCount >= 1 }

        errEngine.setTailFramesOnStop([unconsumed])
        errEngine.simulateStreamError(CaptureError.cancelled)

        await #expect(throws: CaptureError.self) {
            _ = try await errTask.value
        }
        try await waitUntil { !errEngine.stopDiscardFlags.isEmpty }
        #expect(errEngine.stopDiscardFlags == [true])
        let errStats = errRing.stats
        #expect(errStats.bufferedCount == 0)
        #expect(errStats.pushedCount == errStats.poppedCount + errStats.droppedCount + UInt64(errStats.bufferedCount))
    }

    @Test
    func parentTaskCancellationCancelsScrollingCaptureAndTearsDownStream() async throws {
        let engine = MockScrollingFrameStreamEngine(scale: 1.0, pixelWidth: 360, pixelHeight: 440)
        let coordinator = ScrollingCaptureCoordinator(streamEngine: engine, showsOverlayUI: false)
        let hotKeys = HotKeyManager()

        let task = Task {
            try await coordinator.capture(target: makeTarget(), hotKeyManager: hotKeys)
        }
        try await waitUntil { engine.currentRing != nil }
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CaptureError.cancelled when parent task cancelled")
        } catch let error as CaptureError {
            #expect(error == .cancelled)
        }
        try await waitUntil { !engine.stopDiscardFlags.isEmpty }
        #expect(engine.stopDiscardFlags == [true])
    }
}
