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

private nonisolated final class BaselineWriteGate: @unchecked Sendable {
    private struct State {
        var entered = false
        var completed = false
        var observedFullRing = false
        var timedOut = false
        var blockedMilliseconds = 0.0
        var droppedAtRelease: UInt64 = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func waitForFullRing(ring: ScrollingCaptureFrameRing) {
        let shouldWait = lock.withLock { state in
            guard !state.entered, !state.completed else { return false }
            state.entered = true
            return true
        }
        guard shouldWait else { return }
        let start = ContinuousClock.now
        while true {
            let stats = ring.stats
            let elapsed = start.duration(to: .now)
            let milliseconds = Double(elapsed.components.seconds) * 1000
                + Double(elapsed.components.attoseconds) / 1e15
            let isFull = stats.bufferedCount >= ring.capacity && stats.droppedCount > 0
            if isFull || milliseconds >= 100 {
                lock.withLock { state in
                    state.completed = true
                    state.observedFullRing = isFull
                    state.timedOut = !isFull
                    state.blockedMilliseconds = milliseconds
                    state.droppedAtRelease = stats.droppedCount
                }
                return
            }
            Thread.sleep(forTimeInterval: 0.001)
        }
    }

    var metrics: (entered: Bool, observedFullRing: Bool, timedOut: Bool, blockedMilliseconds: Double, droppedAtRelease: UInt64) {
        lock.withLock {
            ($0.entered, $0.observedFullRing, $0.timedOut, $0.blockedMilliseconds, $0.droppedAtRelease)
        }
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
        var activeFrameThreadID: UInt64?
        var frameAESSealCount = 0
        var framePwriteCount = 0
        var backpressureActivations = 0
        var activeBackpressureWaiters = 0
        var backpressureWaiterPeak = 0
        var finalizeStartResident = 0
        var finalizeStartFootprint = 0
        var finalizeResident = Peak()
        var finalizeFootprint = Peak()
        var finalizeSampleCount = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func record(_ event: ScrollingBaselineEvent) {
        let now = ContinuousClock.now
        lock.withLock { state in
            if event.isStart {
                if event.phase == .backpressureWait {
                    state.activeBackpressureWaiters += 1
                    state.backpressureActivations += 1
                    state.backpressureWaiterPeak = max(state.backpressureWaiterPeak, state.activeBackpressureWaiters)
                }
                if let activeID = state.activeFrameThreadID, activeID == event.threadID {
                    if event.phase == .aesSeal {
                        state.frameAESSealCount += 1
                    } else if event.phase == .diskPwrite {
                        state.framePwriteCount += 1
                    }
                }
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
                if event.phase == .backpressureWait {
                    state.activeBackpressureWaiters = max(0, state.activeBackpressureWaiters - 1)
                }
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

    func beginFrame() {
        let threadID = ScrollingBaselineProbe.currentThreadID()
        lock.withLock { $0.activeFrameThreadID = threadID }
    }

    func endFrame() {
        lock.withLock { $0.activeFrameThreadID = nil }
    }

    var frameThreadIO: (aesSeal: Int, pwrite: Int) {
        lock.withLock { ($0.frameAESSealCount, $0.framePwriteCount) }
    }

    var backpressureMetrics: (activations: Int, waiterPeak: Int) {
        lock.withLock { ($0.backpressureActivations, $0.backpressureWaiterPeak) }
    }

    func sampleProcess() {
        recordProcess(includeFinalize: false)
    }

    func beginFinalizing() {
        let process = Self.processBytes
        lock.withLock { state in
            state.finalizeStartResident = process.resident
            state.finalizeStartFootprint = process.footprint
        }
        sampleFinalizingProcess()
    }

    func sampleFinalizingProcess() {
        recordProcess(includeFinalize: true)
    }

    var finalizationMetrics: (startResident: Int, startFootprint: Int, resident: Peak, footprint: Peak, samples: Int) {
        lock.withLock {
            (
                $0.finalizeStartResident,
                $0.finalizeStartFootprint,
                $0.finalizeResident,
                $0.finalizeFootprint,
                $0.finalizeSampleCount
            )
        }
    }

    private func recordProcess(includeFinalize: Bool) {
        let process = Self.processBytes
        let now = Date().timeIntervalSince1970
        lock.withLock { state in
            Self.update(&state.resident, value: process.resident, time: now)
            Self.update(&state.footprint, value: process.footprint, time: now)
            if includeFinalize {
                state.finalizeSampleCount += 1
                Self.update(&state.finalizeResident, value: process.resident, time: now)
                Self.update(&state.finalizeFootprint, value: process.footprint, time: now)
            }
        }
    }

    private static func update(_ peak: inout Peak, value: Int, time: Double) {
        if value > peak.value {
            peak = Peak(value: value, time: time)
        }
    }

    func frame(milliseconds: Double, index: Int, stagingBytes: Int, surfaceBytes _: Int) {
        sampleProcess()
        lock.withLock { state in
            if milliseconds > state.maxFrameMilliseconds {
                state.maxFrameMilliseconds = milliseconds
                state.maxFrameIndex = index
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
    let meanAbsoluteError: Double?
    let outputHeight: Int
    let expectedHeight: Int
    let stitchedFrames: Int
    let ringStats: ScrollingFrameRingStats
    var maxBuffered = 0
    var producerIntervals: [Double] = []
    var deadlineOverruns = 0
}

private struct BaselineSeries: Sendable {
    let scenario: String
    let width: Int
    let sessions: Int
    let producerTargetMicroseconds: Int?
    var frameMilliseconds: [Double] = []
    var finalMilliseconds = 0.0
    var meanAbsoluteErrors: [Double] = []
    var outputHeight = 0
    var expectedHeight = 0
    var stitchedFrames = 0
    var ringPushed: UInt64 = 0
    var ringPopped: UInt64 = 0
    var ringDropped: UInt64 = 0
    var maxBuffered = 0
    var producerIntervals: [Double] = []
    var deadlineOverruns = 0
    var tooFastCount = 0

    mutating func append(_ result: BaselineRunResult) {
        frameMilliseconds.append(contentsOf: result.frameMilliseconds)
        finalMilliseconds += result.finalMilliseconds
        if let mae = result.meanAbsoluteError {
            meanAbsoluteErrors.append(mae)
        }
        outputHeight = result.outputHeight
        expectedHeight = result.expectedHeight
        stitchedFrames += result.stitchedFrames
        ringPushed += result.ringStats.pushedCount
        ringPopped += result.ringStats.poppedCount
        ringDropped += result.ringStats.droppedCount
        maxBuffered = max(maxBuffered, result.maxBuffered)
        producerIntervals.append(contentsOf: result.producerIntervals)
        deadlineOverruns += result.deadlineOverruns
        tooFastCount += result.statuses.reduce(into: 0) {
            if case .tooFast = $1 { $0 += 1 }
        }
    }
}

extension CaptureStore {
    func runScrollingProductionBaseline() async {
        do {
            for width in [1600, 2560] {
                let legacyReport = try await runProductionBaseline(width: width)
                try legacyReport.write(
                    to: VerificationPaths.outputURL(filename: "production-baseline-\(width).log"),
                    atomically: true,
                    encoding: .utf8
                )
                print(legacyReport)

                let pressureReport = try await runContinuous60FPSBaseline(width: width)
                try pressureReport.write(
                    to: VerificationPaths.outputURL(filename: "production-baseline-60fps-\(width).log"),
                    atomically: true,
                    encoding: .utf8
                )
                print(pressureReport)

                let blockedReport = try await runContinuous60FPSBaseline(width: width, blockedWriter: true)
                try blockedReport.write(
                    to: VerificationPaths.outputURL(filename: "production-baseline-60fps-blocked-\(width).log"),
                    atomically: true,
                    encoding: .utf8
                )
                print(blockedReport)
            }
        } catch {
            print("生产参数基线采集失败：\(error.localizedDescription)")
        }
        ScrollingBaselineProbe.setHandler(nil)
        ScrollingBaselineProbe.setBeforeWriteHandler(nil)
        NSApp.terminate(nil)
    }

    private func runProductionBaseline(width: Int) async throws -> String {
        let offsets = [0, 480, 1020, 1600, 2220, 2860, 3500, 4120, 4760, 5400, 6040, 6680, 7300, 7900, 8400]
        let master = try makeBaselineMaster(width: width, height: 9800)
        let recorder = BaselineRecorder()
        let surfaces = BaselineSurfaceTracker()
        ScrollingBaselineProbe.setHandler(nil)
        ScrollingBaselineProbe.setBeforeWriteHandler(nil)
        ScrollingBaselineProbe.setHandler { event in
            recorder.record(event)
        }

        var series = BaselineSeries(
            scenario: "legacy3x15",
            width: width,
            sessions: 3,
            producerTargetMicroseconds: nil
        )
        for _ in 0..<3 {
            series.append(try await runBaselineSession(
                width: width,
                viewportHeight: 1400,
                offsets: offsets,
                master: master,
                recorder: recorder,
                surfaces: surfaces
            ))
        }
        ScrollingBaselineProbe.setHandler(nil)
        return baselineReport(series: series, recorder: recorder, surfacePeak: surfaces.peak)
    }

    private func runContinuous60FPSBaseline(width: Int, blockedWriter: Bool = false) async throws -> String {
        let offsets = (0..<60).map { $0 * 360 }
        let master = try makeBaselineMaster(width: width, height: 1400 + offsets.last!)
        let recorder = BaselineRecorder()
        let surfaces = BaselineSurfaceTracker()
        let writeGate = blockedWriter ? BaselineWriteGate() : nil
        ScrollingBaselineProbe.setHandler(nil)
        ScrollingBaselineProbe.setBeforeWriteHandler(nil)
        ScrollingBaselineProbe.setHandler { event in
            recorder.record(event)
        }
        defer { ScrollingBaselineProbe.setBeforeWriteHandler(nil) }

        var series = BaselineSeries(
            scenario: blockedWriter ? "continuous60_60fps_blockedWriter" : "continuous60_60fps",
            width: width,
            sessions: 1,
            producerTargetMicroseconds: 16_700
        )
        series.append(try await runBaselineSession(
            width: width,
            viewportHeight: 1400,
            offsets: offsets,
            master: master,
            recorder: recorder,
            surfaces: surfaces,
            frameIntervalMicroseconds: 16_700,
            adaptiveCatchUp: true,
            deadlineScheduled: true,
            enforceAccuracy: false,
            writeGate: writeGate
        ))
        ScrollingBaselineProbe.setHandler(nil)
        return baselineReport(series: series, recorder: recorder, surfacePeak: surfaces.peak, writeGate: writeGate)
    }

    private func runBaselineSession(
        width: Int,
        viewportHeight: Int,
        offsets: [Int],
        master: CGImage,
        recorder: BaselineRecorder,
        surfaces: BaselineSurfaceTracker,
        frameIntervalMicroseconds: Int = 30_000,
        adaptiveCatchUp: Bool = false,
        deadlineScheduled: Bool = false,
        enforceAccuracy: Bool = true,
        writeGate: BaselineWriteGate? = nil
    ) async throws -> BaselineRunResult {
        let ring = ScrollingCaptureFrameRing(capacity: 5)
        if let writeGate {
            ScrollingBaselineProbe.setBeforeWriteHandler {
                writeGate.waitForFullRing(ring: ring)
            }
        }
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(
            scale: 2.0,
            spillThresholdPixels: 4096,
            recoveryGraceFrames: 4,
            minCommitStridePixels: 48
        ))
        let consumer = Task.detached(priority: .userInitiated) { () throws -> BaselineRunResult in
            var frameMilliseconds: [Double] = []
            var statuses: [ScrollingStitchStatus] = []
            var stitchedFrames = 0
            while true {
                await stitcher.waitForMemoryCapacity()
                let active: ScrollingPoppedFrame? = if adaptiveCatchUp {
                    await ring.nextAdaptiveFrameWithBackpressure(maxSkip: 1, minimumBuffered: 5)
                } else {
                    await ring.nextFrameWithBackpressure()
                }
                guard let active else { break }
                let hadDrop = active.droppedBeforeFrame > 0
                defer { active.frame.pooledBuffer?.release() }

                let start = ContinuousClock.now
                let progress = try {
                    recorder.beginFrame()
                    defer { recorder.endFrame() }
                    return try active.frame.withBGRABytes { pointer, bytesPerRow in
                        try stitcher.appendBGRA(
                            pointer,
                            width: active.frame.width,
                            height: active.frame.height,
                            bytesPerRow: bytesPerRow,
                            hadBackpressureDrop: hadDrop
                        )
                    }
                }()
                let elapsed = start.duration(to: .now)
                let milliseconds = Double(elapsed.components.seconds) * 1000
                    + Double(elapsed.components.attoseconds) / 1e15
                frameMilliseconds.append(milliseconds)
                statuses.append(progress.status)
                stitchedFrames += 1
                recorder.frame(
                    milliseconds: milliseconds,
                    index: frameMilliseconds.count - 1,
                    stagingBytes: stitcher.stagingPlaintextBytes,
                    surfaceBytes: surfaces.peak.bytes
                )
            }

            let finalMeasurement = try await self.measureBaselineFinalize(stitcher: stitcher, recorder: recorder)
            let output = finalMeasurement.image
            let expectedHeight = viewportHeight + offsets.last!
            let dimensionsMatch = output.width == width && abs(output.height - expectedHeight) <= 2
            let hasTooFast = statuses.contains {
                if case .tooFast = $0 { return true }
                return false
            }
            let ringStats = ring.stats
            let canMeasureAccuracy = dimensionsMatch && !hasTooFast && stitchedFrames > 0
            let mae = canMeasureAccuracy ? try baselineMeanAbsoluteError(output, master, insetX: 32) : nil
            if enforceAccuracy {
                guard dimensionsMatch else {
                    throw ProductionBaselineError.accuracyFailed("输出尺寸错误：\(output.width)×\(output.height)，状态：\(statuses.suffix(12))")
                }
                guard let mae, mae < 2.5 else {
                    throw ProductionBaselineError.accuracyFailed("MAE 超标或样本不完整：\(String(describing: mae))")
                }
            }
            return BaselineRunResult(
                frameMilliseconds: frameMilliseconds,
                statuses: statuses,
                finalMilliseconds: finalMeasurement.milliseconds,
                meanAbsoluteError: mae,
                outputHeight: output.height,
                expectedHeight: expectedHeight,
                stitchedFrames: stitchedFrames,
                ringStats: ringStats
            )
        }

        let scheduleStart = ContinuousClock.now
        var previousPush: ContinuousClock.Instant?
        var producerIntervals: [Double] = []
        var deadlineOverruns = 0
        var maxBuffered = 0
        for (index, offset) in offsets.enumerated() {
            let slice = try cropBaselineTopDown(master, y: offset, height: viewportHeight)
            guard let bgra = ScrollingFrameStreamEngine.convertCGImageToTightBGRA(slice) else {
                throw ProductionBaselineError.imageGenerationFailed
            }
            let box = try makeBaselinePixelBufferBox(data: bgra.data, width: width, height: viewportHeight, tracker: surfaces)

            if deadlineScheduled {
                let deadline = scheduleStart + .microseconds(frameIntervalMicroseconds * index)
                let now = ContinuousClock.now
                if now < deadline {
                    try await Task.sleep(for: now.duration(to: deadline))
                } else if index > 0 {
                    deadlineOverruns += 1
                }
            }

            ring.push(ScrollingCapturedFrame(
                sequence: UInt64(index + 1),
                timestampSeconds: Double(index) * (deadlineScheduled ? Double(frameIntervalMicroseconds) / 1_000_000 : 0.016),
                width: width,
                height: viewportHeight,
                bytesPerRow: bgra.bytesPerRow,
                scale: 2.0,
                bgraPixels: Data(),
                pixelBufferBox: box
            ))
            if deadlineScheduled {
                let pushedAt = ContinuousClock.now
                if let previousPush {
                    let interval = previousPush.duration(to: pushedAt)
                    producerIntervals.append(
                        Double(interval.components.seconds) * 1000
                            + Double(interval.components.attoseconds) / 1e15
                    )
                }
                previousPush = pushedAt
            }
            maxBuffered = max(maxBuffered, ring.stats.bufferedCount)

            if !deadlineScheduled, index + 1 < offsets.count {
                try await Task.sleep(for: .microseconds(frameIntervalMicroseconds))
            }
        }
        ring.finish()
        var result = try await consumer.value
        result.maxBuffered = maxBuffered
        result.producerIntervals = producerIntervals
        result.deadlineOverruns = deadlineOverruns
        if enforceAccuracy {
            let hasTooFast = result.statuses.contains {
                if case .tooFast = $0 { return true }
                return false
            }
            guard !hasTooFast else {
                throw ProductionBaselineError.accuracyFailed("快滚发生误报 tooFast")
            }
        }
        return result
    }

    private nonisolated func measureBaselineFinalize(
        stitcher: ScrollingStitcher,
        recorder: BaselineRecorder
    ) async throws -> (image: CGImage, milliseconds: Double) {
        recorder.beginFinalizing()
        let sampler = Task.detached(priority: .userInitiated) {
            while !Task.isCancelled {
                recorder.sampleFinalizingProcess()
                try? await Task.sleep(for: .milliseconds(1))
            }
            recorder.sampleFinalizingProcess()
        }
        let start = ContinuousClock.now
        do {
            let image = try stitcher.finalize()
            let elapsed = start.duration(to: .now)
            let milliseconds = Double(elapsed.components.seconds) * 1000
                + Double(elapsed.components.attoseconds) / 1e15
            sampler.cancel()
            await sampler.value
            recorder.sampleFinalizingProcess()
            return (image, milliseconds)
        } catch {
            sampler.cancel()
            await sampler.value
            throw error
        }
    }

    private func baselineReport(
        series: BaselineSeries,
        recorder: BaselineRecorder,
        surfacePeak: (bytes: Int, time: Double, backed: Bool),
        writeGate: BaselineWriteGate? = nil
    ) -> String {
        let sortedTimes = series.frameMilliseconds.sorted()
        let maxFrame = recorder.maxFrame
        let finalMetrics = recorder.finalizationMetrics
        let threadIO = recorder.frameThreadIO
        let backpressure = recorder.backpressureMetrics
        let consumerSkipped = series.ringPopped - UInt64(series.stitchedFrames)
        let statsConserved = series.ringPushed == series.ringPopped + series.ringDropped

        func percentile(_ values: [Double], _ fraction: Double) -> Double {
            values[min(values.count - 1, Int(Double(values.count) * fraction))]
        }
        func mib(_ bytes: Int) -> String {
            String(format: "%.3f", Double(bytes) / 1_048_576)
        }
        func peak(_ name: String, _ peak: BaselineRecorder.Peak) -> String {
            String(format: "peak.%@=%@ MiB @ %.6f", name, mib(peak.value), peak.time)
        }
        func phaseMilliseconds(_ phase: ScrollingBaselinePhase) -> Double {
            recorder.phaseMilliseconds(phase)
        }

        var lines = [
            "width=\(series.width) sessions=\(series.sessions) frames=\(sortedTimes.count) ringCapacity=5 delivery=zeroCopyPixelBuffer spillThresholdPixels=4096",
            "scenario=\(series.scenario)",
            String(format: "frame.p50=%.3f ms frame.p95=%.3f ms frame.p99=%.3f ms", percentile(sortedTimes, 0.50), percentile(sortedTimes, 0.95), percentile(sortedTimes, 0.99)),
            String(format: "frame.max=%.3f ms @ frame %d", maxFrame.milliseconds, maxFrame.index),
            "ring.pushed=\(series.ringPushed) ring.popped=\(series.ringPopped) ring.dropped=\(series.ringDropped) ring.maxBuffered=\(series.maxBuffered) ring.conserved=\(statsConserved)",
            "stitch.frames=\(series.stitchedFrames) consumer.skipped=\(consumerSkipped) tooFast=\(series.tooFastCount) output.height=\(series.outputHeight) expected.height=\(series.expectedHeight)"
        ]

        if let target = series.producerTargetMicroseconds {
            lines.append(String(format: "producer.targetInterval=%.3f ms deadlineOverruns=%d", Double(target) / 1000, series.deadlineOverruns))
            let intervals = series.producerIntervals.sorted()
            if !intervals.isEmpty {
                let totalSeconds = intervals.reduce(0, +) / 1000
                let effectiveFPS = totalSeconds > 0 ? Double(intervals.count) / totalSeconds : 0
                lines.append(String(
                    format: "producer.interval.p50=%.3f ms p95=%.3f ms max=%.3f ms effectiveFPS=%.3f",
                    percentile(intervals, 0.50),
                    percentile(intervals, 0.95),
                    intervals.last!,
                    effectiveFPS
                ))
            }
        }

        if let writeGate {
            let metrics = writeGate.metrics
            lines.append(String(
                format: "writeGate.entered=%@ fullRingObserved=%@ timedOut=%@ blocked=%.3f ms droppedAtRelease=%llu",
                String(metrics.entered),
                String(metrics.observedFullRing),
                String(metrics.timedOut),
                metrics.blockedMilliseconds,
                metrics.droppedAtRelease
            ))
        }

        lines.append(contentsOf: [
            String(format: "registration.total=%.3f ms", phaseMilliseconds(.registration)),
            String(format: "rgbaExtraction.total=%.3f ms", phaseMilliseconds(.rgbaExtraction)),
            String(format: "thumbnail.total=%.3f ms", phaseMilliseconds(.thumbnail)),
            String(format: "encryptionWrite.total=%.3f ms", phaseMilliseconds(.encryptionWrite)),
            String(format: "aesSeal.total=%.3f ms", phaseMilliseconds(.aesSeal)),
            String(format: "diskPwrite.total=%.3f ms", phaseMilliseconds(.diskPwrite)),
            String(format: "decryptionRead.total=%.3f ms", phaseMilliseconds(.decryptionRead)),
            String(format: "imageAssembly.total=%.3f ms", phaseMilliseconds(.imageAssembly)),
            String(format: "assembleTotal.total=%.3f ms", phaseMilliseconds(.assembleTotal)),
            String(format: "finalize.total=%.3f ms", series.finalMilliseconds),
            "frameThread.aesSealCalls=\(threadIO.aesSeal) frameThread.pwriteBatches=\(threadIO.pwrite)",
            String(format: "backpressure.activations=%d waiterPeak=%d", backpressure.activations, backpressure.waiterPeak),
            String(format: "backpressureWait.total=%.3f ms", phaseMilliseconds(.backpressureWait)),
            "finalize.processSamples=\(finalMetrics.samples) samplingTargetInterval=1 ms"
        ])

        if series.sessions == 1 {
            lines.append("finalize.start.processResidentBytes=\(mib(finalMetrics.startResident)) MiB delta.processResidentBytes=\(mib(finalMetrics.resident.value - finalMetrics.startResident)) MiB")
            lines.append("finalize.start.processPhysicalFootprint=\(mib(finalMetrics.startFootprint)) MiB delta.processPhysicalFootprint=\(mib(finalMetrics.footprint.value - finalMetrics.startFootprint)) MiB")
        }
        lines.append(peak("finalizeProcessResidentBytes", finalMetrics.resident))
        lines.append(peak("finalizeProcessPhysicalFootprint", finalMetrics.footprint))

        if series.meanAbsoluteErrors.isEmpty {
            lines.append("meanAbsoluteError=N/A (frame loss or invalid output)")
        } else {
            let mean = series.meanAbsoluteErrors.reduce(0, +) / Double(series.meanAbsoluteErrors.count)
            lines.append(String(format: "meanAbsoluteError=%.4f", mean))
        }
        lines.append(peak("processResidentBytes", recorder.peak("resident")))
        lines.append(peak("processPhysicalFootprint", recorder.peak("footprint")))
        if surfacePeak.backed {
            lines.append(String(format: "peak.iosurfaceAllocBytes=%@ MiB @ %.6f", mib(surfacePeak.bytes), surfacePeak.time))
        } else {
            lines.append("peak.iosurfaceAllocBytes=N/A (no IOSurface backend)")
        }
        lines.append(peak("stagingPlaintextBytes", recorder.peak("staging")))
        lines.append(peak("writerQueueBytes", recorder.peak("writer")))
        lines.append(peak("encryptionScratchBytes", recorder.peak("scratch")))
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
