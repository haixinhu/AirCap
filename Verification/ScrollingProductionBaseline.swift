import AirCapCore
import AppKit
import CaptureKitEngine
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import ImageProcessingKit
import IOSurface
import os

private enum ProductionBaselineError: LocalizedError {
    case imageGenerationFailed
    case accuracyFailed(String)

    var errorDescription: String? {
        switch self {
        case .imageGenerationFailed: "无法生成基线图像"
        case .accuracyFailed(let message): message
        }
    }
}

private nonisolated final class BaselineSurfaceTracker: @unchecked Sendable {
    private struct State {
        var values: [UInt32: Int] = [:]
        var peakBytes = 0
        var peakTime = 0.0
        var backed = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func add(id: UInt32, bytes: Int, isBacked: Bool) {
        lock.withLock { state in
            state.values[id] = bytes
            state.backed = state.backed || isBacked
            let total = state.values.values.reduce(0, +)
            if total > state.peakBytes {
                state.peakBytes = total
                state.peakTime = Date().timeIntervalSince1970
            }
        }
    }

    func remove(id: UInt32) {
        _ = lock.withLock { $0.values.removeValue(forKey: id) }
    }

    var peak: (bytes: Int, time: Double, backed: Bool) {
        lock.withLock { ($0.peakBytes, $0.peakTime, $0.backed) }
    }
}

private nonisolated final class BaselineRecorder: @unchecked Sendable {
    struct Peak {
        var value = 0
        var time = 0.0
    }

    private struct State {
        var starts: [ScrollingBaselinePhase: ContinuousClock.Instant] = [:]
        var phaseMilliseconds: [ScrollingBaselinePhase: Double] = [:]
        var writerBytes = 0
        var scratchBytes = 0
        var resident = Peak()
        var footprint = Peak()
        var staging = Peak()
        var writer = Peak()
        var scratch = Peak()
        var maxFrameMilliseconds = 0.0
        var maxFrameIndex = -1
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func record(_ event: ScrollingBaselineEvent) {
        let now = ContinuousClock.now
        lock.withLock { state in
            if event.isStart {
                state.starts[event.phase] = now
                if event.phase == .encryptionWrite {
                    state.writerBytes = event.bytes
                    state.scratchBytes = event.scratchBytes
                    if event.bytes > state.writer.value {
                        state.writer = Peak(value: event.bytes, time: Date().timeIntervalSince1970)
                    }
                    if event.scratchBytes > state.scratch.value {
                        state.scratch = Peak(value: event.scratchBytes, time: Date().timeIntervalSince1970)
                    }
                }
            } else {
                if let start = state.starts.removeValue(forKey: event.phase) {
                    let duration = start.duration(to: now)
                    let milliseconds = Double(duration.components.seconds) * 1000
                        + Double(duration.components.attoseconds) / 1e15
                    state.phaseMilliseconds[event.phase, default: 0] += milliseconds
                }
                if event.phase == .encryptionWrite {
                    state.writerBytes = 0
                    state.scratchBytes = 0
                }
            }
        }
    }

    func frame(milliseconds: Double, index: Int, stagingBytes: Int, surfaceBytes: Int) {
        let process = Self.processBytes
        lock.withLock { state in
            if milliseconds > state.maxFrameMilliseconds {
                state.maxFrameMilliseconds = milliseconds
                state.maxFrameIndex = index
            }
            if process.resident > state.resident.value {
                state.resident = Peak(value: process.resident, time: Date().timeIntervalSince1970)
            }
            if process.footprint > state.footprint.value {
                state.footprint = Peak(value: process.footprint, time: Date().timeIntervalSince1970)
            }
            if stagingBytes > state.staging.value {
                state.staging = Peak(value: stagingBytes, time: Date().timeIntervalSince1970)
            }
            if state.writerBytes > state.writer.value {
                state.writer = Peak(value: state.writerBytes, time: Date().timeIntervalSince1970)
            }
            if state.scratchBytes > state.scratch.value {
                state.scratch = Peak(value: state.scratchBytes, time: Date().timeIntervalSince1970)
            }
        }
    }

    func phaseMilliseconds(_ phase: ScrollingBaselinePhase) -> Double {
        lock.withLock { $0.phaseMilliseconds[phase] ?? 0 }
    }

    func peak(_ key: String) -> Peak {
        lock.withLock { state in
            switch key {
            case "resident": state.resident
            case "footprint": state.footprint
            case "staging": state.staging
            case "writer": state.writer
            case "scratch": state.scratch
            default: Peak()
            }
        }
    }

    var maxFrame: (milliseconds: Double, index: Int) {
        lock.withLock { ($0.maxFrameMilliseconds, $0.maxFrameIndex) }
    }

    private static var processBytes: (resident: Int, footprint: Int) {
        var info = rusage_info_current()
        let status = withUnsafeMutablePointer(to: &info) { pointer -> Int32 in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(getpid(), RUSAGE_SELF, rebound)
            }
        }
        guard status == 0 else { return (0, 0) }
        return (Int(info.ri_resident_size), Int(info.ri_phys_footprint))
    }
}

private struct BaselineRunResult: Sendable {
    let frameMilliseconds: [Double]
    let statuses: [ScrollingStitchStatus]
    let finalMilliseconds: Double
    let meanAbsoluteError: Double
}

extension CaptureStore {
    func runScrollingProductionBaseline() async {
        do {
            for width in [1600, 2560] {
                let report = try await runProductionBaseline(width: width)
                try report.write(
                    to: VerificationPaths.outputURL(filename: "production-baseline-\(width).log"),
                    atomically: true,
                    encoding: .utf8
                )
                print(report)
            }
        } catch {
            print("生产参数基线采集失败：\(error.localizedDescription)")
        }
        ScrollingBaselineProbe.setHandler(nil)
        NSApp.terminate(nil)
    }

    private func runProductionBaseline(width: Int) async throws -> String {
        let offsets = [0, 480, 1020, 1600, 2220, 2860, 3500, 4120, 4760, 5400, 6040, 6680, 7300, 7900, 8400]
        let master = try makeBaselineMaster(width: width, height: 9800)
        let recorder = BaselineRecorder()
        let surfaces = BaselineSurfaceTracker()
        ScrollingBaselineProbe.setHandler(nil)
        ScrollingBaselineProbe.setHandler { event in
            recorder.record(event)
        }

        var allTimes: [Double] = []
        var finalMilliseconds = 0.0
        var meanAbsoluteError = 0.0
        for _ in 0..<3 {
            let result = try await runBaselineSession(
                width: width,
                viewportHeight: 1400,
                offsets: offsets,
                master: master,
                recorder: recorder,
                surfaces: surfaces
            )
            allTimes.append(contentsOf: result.frameMilliseconds)
            finalMilliseconds += result.finalMilliseconds
            meanAbsoluteError += result.meanAbsoluteError
        }
        let sorted = allTimes.sorted()
        ScrollingBaselineProbe.setHandler(nil)
        return baselineReport(
            width: width,
            sortedTimes: sorted,
            maxFrame: recorder.maxFrame,
            finalMilliseconds: finalMilliseconds,
            meanAbsoluteError: meanAbsoluteError / 3,
            phaseMilliseconds: { recorder.phaseMilliseconds($0) },
            residentPeak: recorder.peak("resident"),
            footprintPeak: recorder.peak("footprint"),
            surfacePeak: surfaces.peak,
            stagingPeak: recorder.peak("staging"),
            writerPeak: recorder.peak("writer"),
            scratchPeak: recorder.peak("scratch")
        )
    }

    private func runBaselineSession(
        width: Int,
        viewportHeight: Int,
        offsets: [Int],
        master: CGImage,
        recorder: BaselineRecorder,
        surfaces: BaselineSurfaceTracker
    ) async throws -> BaselineRunResult {
        let ring = ScrollingCaptureFrameRing(capacity: 5)
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
            scale: 2.0,
            spillThresholdPixels: 4096,
            recoveryGraceFrames: 4,
            minCommitStridePixels: 48
        ))
        let consumer = Task.detached(priority: .userInitiated) { () throws -> BaselineRunResult in
            var frameMilliseconds: [Double] = []
            var statuses: [ScrollingStitchStatus] = []
            while let popped = await ring.nextFrameWithBackpressure() {
                let start = ContinuousClock.now
                let status = try popped.frame.withBGRABytes { pointer, bytesPerRow in
                    try stitcher.appendBGRA(
                        pointer,
                        width: popped.frame.width,
                        height: popped.frame.height,
                        bytesPerRow: bytesPerRow,
                        hadBackpressureDrop: popped.droppedBeforeFrame > 0
                    )
                }
                let elapsed = start.duration(to: .now)
                let milliseconds = Double(elapsed.components.seconds) * 1000
                    + Double(elapsed.components.attoseconds) / 1e15
                frameMilliseconds.append(milliseconds)
                statuses.append(status.status)
                recorder.frame(
                    milliseconds: milliseconds,
                    index: frameMilliseconds.count - 1,
                    stagingBytes: stitcher.stagingPlaintextBytes,
                    surfaceBytes: surfaces.peak.bytes
                )
            }
            let finalStart = ContinuousClock.now
            let output = try stitcher.finalize()
            let finalDuration = finalStart.duration(to: .now)
            let finalMilliseconds = Double(finalDuration.components.seconds) * 1000
                + Double(finalDuration.components.attoseconds) / 1e15
            guard output.width == width,
                  abs(output.height - (viewportHeight + offsets.last!)) <= 2 else {
                throw ProductionBaselineError.accuracyFailed("输出尺寸错误：\(output.width)×\(output.height)，状态：\(statuses.suffix(12))")
            }
            let mae = try baselineMeanAbsoluteError(output, master, insetX: 32)
            guard mae < 2.5 else {
                throw ProductionBaselineError.accuracyFailed("MAE 超标：\(mae)")
            }
            return BaselineRunResult(
                frameMilliseconds: frameMilliseconds,
                statuses: statuses,
                finalMilliseconds: finalMilliseconds,
                meanAbsoluteError: mae
            )
        }

        for (index, offset) in offsets.enumerated() {
            let slice = try cropBaselineTopDown(master, y: offset, height: viewportHeight)
            guard let bgra = ScrollingFrameStreamEngine.convertCGImageToTightBGRA(slice) else {
                throw ProductionBaselineError.imageGenerationFailed
            }
            let box = try makeBaselinePixelBufferBox(data: bgra.data, width: width, height: viewportHeight, tracker: surfaces)
            ring.push(ScrollingCapturedFrame(
                sequence: UInt64(index + 1),
                timestampSeconds: Double(index) * 0.016,
                width: width,
                height: viewportHeight,
                bytesPerRow: bgra.bytesPerRow,
                scale: 2.0,
                bgraPixels: Data(),
                pixelBufferBox: box
            ))
            if index + 1 < offsets.count {
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        ring.finish()
        let result = try await consumer.value
        let hasTooFast = result.statuses.contains {
            if case .tooFast = $0 { return true }
            return false
        }
        guard !hasTooFast else {
            throw ProductionBaselineError.accuracyFailed("快滚发生误报 tooFast")
        }
        return result
    }

    private func baselineReport(
        width: Int,
        sortedTimes: [Double],
        maxFrame: (milliseconds: Double, index: Int),
        finalMilliseconds: Double,
        meanAbsoluteError: Double,
        phaseMilliseconds: (ScrollingBaselinePhase) -> Double,
        residentPeak: BaselineRecorder.Peak,
        footprintPeak: BaselineRecorder.Peak,
        surfacePeak: (bytes: Int, time: Double, backed: Bool),
        stagingPeak: BaselineRecorder.Peak,
        writerPeak: BaselineRecorder.Peak,
        scratchPeak: BaselineRecorder.Peak
    ) -> String {
        func percentile(_ fraction: Double) -> Double {
            sortedTimes[min(sortedTimes.count - 1, Int(Double(sortedTimes.count) * fraction))]
        }
        func mib(_ bytes: Int) -> String {
            String(format: "%.3f", Double(bytes) / 1_048_576)
        }
        func peak(_ name: String, _ peak: BaselineRecorder.Peak) -> String {
            String(format: "peak.%@=%@ MiB @ %.6f", name, mib(peak.value), peak.time)
        }

        var lines = [
            "width=\(width) sessions=3 frames=\(sortedTimes.count) ringCapacity=5 delivery=zeroCopyPixelBuffer spillThresholdPixels=4096",
            String(format: "frame.p50=%.3f ms frame.p95=%.3f ms frame.p99=%.3f ms", percentile(0.50), percentile(0.95), percentile(0.99)),
            String(format: "frame.max=%.3f ms @ frame %d", maxFrame.milliseconds, maxFrame.index),
            String(format: "registration.total=%.3f ms", phaseMilliseconds(.registration)),
            String(format: "rgbaExtraction.total=%.3f ms", phaseMilliseconds(.rgbaExtraction)),
            String(format: "thumbnail.total=%.3f ms", phaseMilliseconds(.thumbnail)),
            String(format: "encryptionWrite.total=%.3f ms", phaseMilliseconds(.encryptionWrite)),
            String(format: "decryptionRead.total=%.3f ms", phaseMilliseconds(.decryptionRead)),
            String(format: "imageAssembly.total=%.3f ms", phaseMilliseconds(.imageAssembly)),
            String(format: "assembleTotal.total=%.3f ms", phaseMilliseconds(.assembleTotal)),
            String(format: "finalize.total=%.3f ms", finalMilliseconds),
            String(format: "meanAbsoluteError=%.4f", meanAbsoluteError),
            peak("processResidentBytes", residentPeak),
            peak("processPhysicalFootprint", footprintPeak)
        ]
        if surfacePeak.backed {
            lines.append(String(format: "peak.iosurfaceAllocBytes=%@ MiB @ %.6f", mib(surfacePeak.bytes), surfacePeak.time))
        } else {
            lines.append("peak.iosurfaceAllocBytes=N/A (no IOSurface backend)")
        }
        lines.append(peak("stagingPlaintextBytes", stagingPeak))
        lines.append(peak("writerQueueBytes", writerPeak))
        lines.append(peak("encryptionScratchBytes", scratchPeak))
        return lines.joined(separator: "\n") + "\n"
    }
}

private func cropBaselineTopDown(_ image: CGImage, y: Int, height: Int) throws -> CGImage {
    guard let cropped = image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height)) else {
        throw ProductionBaselineError.imageGenerationFailed
    }
    return cropped
}

private func makeBaselineMaster(width: Int, height: Int) throws -> CGImage {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw ProductionBaselineError.imageGenerationFailed
    }
    for row in 0..<height {
        let red = 0.94 + 0.03 * sin(Double(row) * 0.037)
        let green = 0.95 + 0.025 * sin(Double(row) * 0.043 + 0.7)
        let blue = 0.96 + 0.02 * sin(Double(row) * 0.059 + 1.3)
        context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: row, width: width, height: 1))
    }
    var y = 12
    var index = 0
    while y < height - 24 {
        let barWidth = 120 + ((index * 41) % max(120, width - 260))
        let x = 36 + ((index * 53) % max(40, width - barWidth - 72))
        let cgY = height - y - 20
        context.setFillColor(CGColor(
            srgbRed: 0.2 + 0.65 * abs(sin(Double(index) * 0.55)),
            green: 0.2 + 0.65 * abs(sin(Double(index) * 0.95 + 1.1)),
            blue: 0.2 + 0.65 * abs(sin(Double(index) * 1.35 + 2.2)),
            alpha: 1
        ))
        context.fill(CGRect(x: x, y: cgY, width: barWidth, height: 20))
        context.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
        context.fill(CGRect(x: 42 + ((index * 31) % 90), y: cgY + 4, width: 18, height: 12))
        context.fill(CGRect(x: width - 150 - ((index * 19) % 80), y: cgY + 4, width: 24, height: 12))
        let detailX = 24 + ((index * 97) % max(1, width - 96))
        let detailWidth = 12 + (index % 5) * 4
        context.setFillColor(CGColor(
            srgbRed: 0.16 + 0.5 * abs(sin(Double(index) * 1.7)),
            green: 0.2 + 0.55 * abs(cos(Double(index) * 0.73)),
            blue: 0.25 + 0.45 * abs(sin(Double(index) * 0.31)),
            alpha: 1
        ))
        context.fill(CGRect(x: detailX, y: cgY + 3, width: detailWidth, height: 14))
        y += 32
        index += 1
    }
    guard let image = context.makeImage() else {
        throw ProductionBaselineError.imageGenerationFailed
    }
    return image
}

private func makeBaselinePixelBufferBox(
    data: Data,
    width: Int,
    height: Int,
    tracker: BaselineSurfaceTracker
) throws -> UncheckedPixelBufferBox {
    var pixelBuffer: CVPixelBuffer?
    let attributes: [CFString: Any] = [
        kCVPixelBufferBytesPerRowAlignmentKey: 64,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
    ]
    guard CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        attributes as CFDictionary,
        &pixelBuffer
    ) == kCVReturnSuccess, let pixelBuffer else {
        throw ProductionBaselineError.imageGenerationFailed
    }
    guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess,
          let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
        throw ProductionBaselineError.imageGenerationFailed
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    data.withUnsafeBytes { raw in
        guard let source = raw.baseAddress else { return }
        for row in 0..<height {
            memcpy(base.advanced(by: row * bytesPerRow), source.advanced(by: row * width * 4), width * 4)
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

    if let surface = CVPixelBufferGetIOSurface(pixelBuffer)?.takeUnretainedValue() {
        let id = IOSurfaceGetID(surface)
        tracker.add(id: id, bytes: IOSurfaceGetAllocSize(surface), isBacked: true)
        let box = UncheckedPixelBufferBox(pixelBuffer)
        box.onDeinit = {
            tracker.remove(id: id)
        }
        return box
    }
    return UncheckedPixelBufferBox(pixelBuffer)
}

private nonisolated func baselineMeanAbsoluteError(_ lhs: CGImage, _ rhs: CGImage, insetX: Int) throws -> Double {
    guard lhs.width == rhs.width, lhs.height == rhs.height,
          let dataA = CFDataGetBytePtr(lhs.dataProvider?.data),
          let dataB = CFDataGetBytePtr(rhs.dataProvider?.data) else {
        throw ProductionBaselineError.imageGenerationFailed
    }
    let width = lhs.width
    let height = lhs.height
    var totalDifference = 0
    var count = 0
    for y in stride(from: 0, to: height, by: 2) {
        for x in stride(from: insetX, to: width - insetX, by: 2) {
            let offsetA = y * lhs.bytesPerRow + x * 4
            let offsetB = y * rhs.bytesPerRow + x * 4
            totalDifference += abs(Int(dataA[offsetA]) - Int(dataB[offsetB]))
            totalDifference += abs(Int(dataA[offsetA + 1]) - Int(dataB[offsetB + 1]))
            totalDifference += abs(Int(dataA[offsetA + 2]) - Int(dataB[offsetB + 2]))
            count += 3
        }
    }
    return Double(totalDifference) / Double(max(1, count))
}
