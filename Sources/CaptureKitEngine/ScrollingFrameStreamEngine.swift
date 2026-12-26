import CoreFoundationKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
@preconcurrency import ScreenCaptureKit

public enum ScrollingFrameDeliveryMode: Sendable, Equatable {
    case bufferPool
    case zeroCopyPixelBuffer
}

public struct ScrollingStreamConfig: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let sourceRect: ScreenRect
    public let fps: Int
    public let queueDepth: Int
    public let ringCapacity: Int
    public let deliveryMode: ScrollingFrameDeliveryMode

    public init(
        displayID: CGDirectDisplayID,
        sourceRect: ScreenRect,
        fps: Int = 30,
        queueDepth: Int = 4,
        ringCapacity: Int = 4,
        deliveryMode: ScrollingFrameDeliveryMode = .bufferPool
    ) {
        self.displayID = displayID
        self.sourceRect = sourceRect
        self.fps = min(60, max(15, fps))
        self.queueDepth = min(8, max(3, queueDepth))
        self.ringCapacity = min(24, max(1, ringCapacity))
        self.deliveryMode = deliveryMode
    }
}

public struct ScrollingStreamStartInfo: Sendable {
    public let ring: ScrollingCaptureFrameRing
    public let scale: Double
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let clampedSourceRect: CGRect

    public init(
        ring: ScrollingCaptureFrameRing,
        scale: Double,
        pixelWidth: Int,
        pixelHeight: Int,
        clampedSourceRect: CGRect
    ) {
        self.ring = ring
        self.scale = scale
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.clampedSourceRect = clampedSourceRect
    }
}

public protocol ScrollingFrameStreamControlling: AnyObject, Sendable {
    var onStreamStopped: (@Sendable (Error?) -> Void)? { get set }
    func start(config: ScrollingStreamConfig) async throws -> ScrollingStreamStartInfo
    func stop(discardBuffered: Bool) async
}

public final class ScrollingFrameStreamEngine: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate, ScrollingFrameStreamControlling {
    private struct ActiveState: @unchecked Sendable {
        var stream: SCStream?
        var filter: SCContentFilter?
        var ring: ScrollingCaptureFrameRing?
        var bufferPool: ScrollingFrameBufferPool?
        var deliveryMode: ScrollingFrameDeliveryMode = .bufferPool
        var clampedSourceRect: CGRect = .zero
        var scale: Double = 1.0
        var pixelWidth: Int = 0
        var pixelHeight: Int = 0
        var sequence: UInt64 = 0
        var isActive = false
        var isStarting = false
        var startGeneration: UInt64 = 0
        var fallbackSeedTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(initialState: ActiveState())
    private let sampleQueue = DispatchQueue(label: "com.aegis.aircap.scrolling-stream", qos: .userInteractive)
    public var onStreamStopped: (@Sendable (Error?) -> Void)?

    public override init() {
        super.init()
    }

    // MARK: - Static Testable Geometry & Pixel Helpers

    public static func shouldAcceptFrameStatus(_ status: SCFrameStatus) -> Bool {
        status == .complete
    }

    public static func computePixelGeometry(
        sourceRect: ScreenRect,
        displaySize: CGSize,
        pointPixelScale: Double
    ) -> (clampedRect: CGRect, pixelWidth: Int, pixelHeight: Int)? {
        guard displaySize.width >= 16, displaySize.height >= 16, pointPixelScale > 0 else { return nil }
        let displayBounds = CGRect(origin: .zero, size: displaySize)
        let rawRect = CGRect(x: sourceRect.x, y: sourceRect.y, width: sourceRect.width, height: sourceRect.height)
        let clamped = rawRect.standardized.intersection(displayBounds)
        guard !clamped.isNull, clamped.width >= 16, clamped.height >= 16 else { return nil }
        let pixelW = max(16, Int(ceil(clamped.width * pointPixelScale)))
        let pixelH = max(16, Int(ceil(clamped.height * pointPixelScale)))
        return (clamped, pixelW, pixelH)
    }

    private static func copyTightBGRA(from srcBase: UnsafeRawPointer, srcBytesPerRow: Int, into dstBase: UnsafeMutableRawPointer, width: Int, height: Int) {
        let tightBPR = width * 4
        if srcBytesPerRow == tightBPR {
            memcpy(dstBase, srcBase, tightBPR * height)
        } else {
            for row in 0..<height {
                memcpy(dstBase.advanced(by: row * tightBPR), srcBase.advanced(by: row * srcBytesPerRow), tightBPR)
            }
        }
    }

    public static func extractTightBGRA(from pixelBuffer: CVPixelBuffer, into pool: ScrollingFrameBufferPool) -> (pooled: PooledBGRABuffer, width: Int, height: Int, bytesPerRow: Int)? {
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcBPR = CVPixelBufferGetBytesPerRow(pixelBuffer), tightBPR = width * 4
        guard srcBPR >= tightBPR, let pooled = pool.acquire(byteCount: tightBPR * height) else { return nil }
        do {
            try pooled.withMutableBytes { destination in
                copyTightBGRA(from: srcBase, srcBytesPerRow: srcBPR, into: destination, width: width, height: height)
            }
            return (pooled, width, height, tightBPR)
        } catch {
            return nil
        }
    }

    public static func extractTightBGRA(from pixelBuffer: CVPixelBuffer) -> (data: Data, width: Int, height: Int, bytesPerRow: Int)? {
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let srcBPR = CVPixelBufferGetBytesPerRow(pixelBuffer), tightBPR = width * 4
        guard srcBPR >= tightBPR else { return nil }

        var out = Data(count: tightBPR * height)
        out.withUnsafeMutableBytes { dstRaw in
            if let dstBase = dstRaw.baseAddress {
                copyTightBGRA(from: srcBase, srcBytesPerRow: srcBPR, into: dstBase, width: width, height: height)
            }
        }
        return (out, width, height, tightBPR)
    }

    public static func convertCGImageToTightBGRA(_ image: CGImage) -> (data: Data, width: Int, height: Int, bytesPerRow: Int)? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        var out = Data(count: bytesPerRow * height)
        let ok = out.withUnsafeMutableBytes { outRaw -> Bool in
            guard let ctx = CGContext(
                data: outRaw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? (out, width, height, bytesPerRow) : nil
    }

    // MARK: - Stream Lifecycle

    @concurrent
    public func start(config: ScrollingStreamConfig) async throws -> ScrollingStreamStartInfo {
        guard CaptureService.preflight() else {
            throw CaptureError.screenRecordingPermissionMissing
        }
        let gen: UInt64? = lock.withLock { state in
            guard !state.isActive, !state.isStarting else { return nil }
            state.isStarting = true
            state.startGeneration &+= 1
            return state.startGeneration
        }
        guard let gen else {
            throw CaptureError.sessionAlreadyActive
        }
        defer {
            lock.withLock { state in
                if state.startGeneration == gen {
                    state.isStarting = false
                }
            }
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard lock.withLock({ $0.startGeneration == gen }) else {
            throw CaptureError.cancelled
        }
        guard let display = content.displays.first(where: { $0.displayID == config.displayID }) else {
            throw CaptureError.displayNotFound
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        let scale = max(1.0, Double(filter.pointPixelScale))

        guard let geometry = Self.computePixelGeometry(
            sourceRect: config.sourceRect,
            displaySize: CGSize(width: CGFloat(display.width), height: CGFloat(display.height)),
            pointPixelScale: scale
        ) else {
            throw CaptureError.invalidCrop
        }

        let streamConfig = SCStreamConfiguration()
        streamConfig.sourceRect = geometry.clampedRect
        streamConfig.width = geometry.pixelWidth
        streamConfig.height = geometry.pixelHeight
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        streamConfig.queueDepth = config.queueDepth
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.colorSpaceName = CGColorSpace.sRGB
        streamConfig.showsCursor = false
        streamConfig.scalesToFit = false

        let ring = ScrollingCaptureFrameRing(capacity: config.ringCapacity)
        let pool: ScrollingFrameBufferPool? = config.deliveryMode == .bufferPool
            ? ScrollingFrameBufferPool(capacity: max(3, min(6, config.ringCapacity)))
            : nil
        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)

        let installed = lock.withLock { state -> Bool in
            guard state.startGeneration == gen else { return false }
            state.stream = stream
            state.filter = filter
            state.ring = ring
            state.bufferPool = pool
            state.deliveryMode = config.deliveryMode
            state.clampedSourceRect = geometry.clampedRect
            state.scale = scale
            state.pixelWidth = geometry.pixelWidth
            state.pixelHeight = geometry.pixelHeight
            state.sequence = 0
            state.isActive = true
            state.isStarting = false
            return true
        }
        guard installed else {
            try? stream.removeStreamOutput(self, type: .screen)
            ring.clearAndFinish()
            throw CaptureError.cancelled
        }

        do {
            try await stream.startCapture()
        } catch {
            await stop(discardBuffered: true)
            throw error
        }
        guard lock.withLock({ $0.startGeneration == gen && $0.isActive }) else {
            try? stream.removeStreamOutput(self, type: .screen)
            try? await stream.stopCapture()
            ring.clearAndFinish()
            throw CaptureError.cancelled
        }

        // Guarantee fast initial frame if display is stationary when stream starts
        let seedTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            let needsSeed: Bool = self.lock.withLock { $0.isActive && ($0.ring?.stats.pushedCount ?? 0) == 0 }
            if needsSeed {
                _ = try? await self.captureFallbackFrame(onlyIfEmpty: true)
            }
        }
        installFallbackSeedTask(seedTask)

        return ScrollingStreamStartInfo(
            ring: ring,
            scale: scale,
            pixelWidth: geometry.pixelWidth,
            pixelHeight: geometry.pixelHeight,
            clampedSourceRect: geometry.clampedRect
        )
    }

    @concurrent
    @discardableResult
    public func captureFallbackFrame(onlyIfEmpty: Bool = false) async throws -> ScrollingCapturedFrame {
        let snap = lock.withLock { state in
            (state.filter, state.ring, state.clampedSourceRect, state.scale, state.pixelWidth, state.pixelHeight, state.isActive)
        }
        guard snap.6, let filter = snap.0, let ring = snap.1 else {
            throw CaptureError.windowNotFound
        }

        let shotConfig = SCScreenshotConfiguration()
        shotConfig.width = max(1, Int(ceil(filter.contentRect.width * CGFloat(filter.pointPixelScale))))
        shotConfig.height = max(1, Int(ceil(filter.contentRect.height * CGFloat(filter.pointPixelScale))))
        shotConfig.showsCursor = false
        shotConfig.dynamicRange = .sdr

        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: shotConfig)
        guard let fullImage = output.sdrImage else {
            throw CaptureError.missingImage
        }

        let sourceRect = snap.2
        let scale = snap.3
        let cropX = min(max(0, Int((sourceRect.origin.x * scale).rounded())), max(0, fullImage.width - snap.4))
        let cropY = min(max(0, Int((sourceRect.origin.y * scale).rounded())), max(0, fullImage.height - snap.5))
        let cropRect = CGRect(
            x: cropX,
            y: cropY,
            width: snap.4,
            height: snap.5
        )
        let cropped = fullImage.cropping(to: cropRect) ?? fullImage
        guard let bgra = Self.convertCGImageToTightBGRA(cropped),
              bgra.width == snap.4,
              bgra.height == snap.5 else {
            throw CaptureError.missingImage
        }

        let seq: UInt64 = lock.withLock { state in
            state.sequence += 1
            return state.sequence
        }
        let frame = ScrollingCapturedFrame(
            sequence: seq,
            timestampSeconds: ProcessInfo.processInfo.systemUptime,
            width: bgra.width,
            height: bgra.height,
            bytesPerRow: bgra.bytesPerRow,
            scale: scale,
            bgraPixels: bgra.data,
            isFallbackSnapshot: true
        )
        if onlyIfEmpty {
            _ = ring.pushIfEmpty(frame)
        } else {
            ring.push(frame)
        }
        return frame
    }

    @discardableResult
    internal func installFallbackSeedTask(_ seedTask: Task<Void, Never>) -> Bool {
        let (installed, previous): (Bool, Task<Void, Never>?) = lock.withLock { state in
            guard state.isActive else { return (false, nil) }
            let prev = state.fallbackSeedTask
            state.fallbackSeedTask = seedTask
            return (true, prev)
        }
        previous?.cancel()
        if !installed {
            seedTask.cancel()
        }
        return installed
    }

    #if DEBUG
    internal func attachActiveRingForTesting(_ ring: ScrollingCaptureFrameRing) {
        lock.withLock { state in
            state.ring = ring
            state.isActive = true
        }
    }
    #endif

    @concurrent
    public func stop(discardBuffered: Bool = true) async {
        let (stream, ring, seedTask): (SCStream?, ScrollingCaptureFrameRing?, Task<Void, Never>?) = lock.withLock { state in
            let s = state.stream
            let r = state.ring
            let t = state.fallbackSeedTask
            state.stream = nil
            state.filter = nil
            state.ring = nil
            state.bufferPool = nil
            state.fallbackSeedTask = nil
            state.isActive = false
            state.isStarting = false
            state.startGeneration &+= 1
            return (s, r, t)
        }
        seedTask?.cancel()
        if let stream {
            try? stream.removeStreamOutput(self, type: .screen)
            try? await stream.stopCapture()
        }
        if discardBuffered {
            ring?.clearAndFinish()
        } else {
            ring?.finish()
        }
    }

    // MARK: - SCStreamOutput & SCStreamDelegate

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let statusRaw = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              Self.shouldAcceptFrameStatus(status) else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timestamp = pts.isValid ? pts.seconds : ProcessInfo.processInfo.systemUptime

        let target: (ring: ScrollingCaptureFrameRing, pool: ScrollingFrameBufferPool?, mode: ScrollingFrameDeliveryMode, seq: UInt64, scale: Double)? = lock.withLock { state in
            guard state.isActive, let ring = state.ring else { return nil }
            state.sequence += 1
            return (ring, state.bufferPool, state.deliveryMode, state.sequence, state.scale)
        }
        guard let target else { return }

        let frame: ScrollingCapturedFrame
        switch target.mode {
        case .zeroCopyPixelBuffer:
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard w > 0, h > 0, bpr >= w * 4 else { return }
            frame = ScrollingCapturedFrame(
                sequence: target.seq,
                timestampSeconds: timestamp,
                width: w,
                height: h,
                bytesPerRow: bpr,
                scale: target.scale,
                bgraPixels: Data(),
                pixelBufferBox: UncheckedPixelBufferBox(pixelBuffer),
                isFallbackSnapshot: false
            )
        case .bufferPool:
            if let pool = target.pool, let pooled = Self.extractTightBGRA(from: pixelBuffer, into: pool) {
                frame = ScrollingCapturedFrame(
                    sequence: target.seq,
                    timestampSeconds: timestamp,
                    width: pooled.width,
                    height: pooled.height,
                    bytesPerRow: pooled.bytesPerRow,
                    scale: target.scale,
                    bgraPixels: Data(),
                    pooledBuffer: pooled.pooled,
                    isFallbackSnapshot: false
                )
            } else if let bgra = Self.extractTightBGRA(from: pixelBuffer) {
                frame = ScrollingCapturedFrame(
                    sequence: target.seq,
                    timestampSeconds: timestamp,
                    width: bgra.width,
                    height: bgra.height,
                    bytesPerRow: bgra.bytesPerRow,
                    scale: target.scale,
                    bgraPixels: bgra.data,
                    isFallbackSnapshot: false
                )
            } else {
                return
            }
        }
        target.ring.push(frame)
    }

    internal func handleStreamStopError(_ error: any Error) {
        let callback = onStreamStopped
        let (ring, seedTask): (ScrollingCaptureFrameRing?, Task<Void, Never>?) = lock.withLock { state in
            let r = state.ring
            let t = state.fallbackSeedTask
            state.stream = nil
            state.filter = nil
            state.ring = nil
            state.bufferPool = nil
            state.fallbackSeedTask = nil
            state.isActive = false
            return (r, t)
        }
        seedTask?.cancel()
        ring?.clearAndFinish()
        callback?(error)
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        handleStreamStopError(error)
    }
}
