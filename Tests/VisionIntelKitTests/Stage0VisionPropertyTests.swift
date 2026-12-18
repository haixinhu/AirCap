import CoreFoundationKit
import CoreGraphics
import Darwin
import Foundation
import os
import Testing
@testable import VisionIntelKit

private struct Stage0VisionSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }

    mutating func unit() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }
}

@MainActor
private func runC8HangChild() async -> Int32 {
    let context = CGContext(
        data: nil,
        width: 32,
        height: 32,
        bitsPerComponent: 8,
        bytesPerRow: 128,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    guard let image = context?.makeImage() else { return 2 }
    let started = OSAllocatedUnfairLock(initialState: 0)
    let completed = OSAllocatedUnfairLock(initialState: 0)
    var tasks: [Task<Void, Never>] = []
    for _ in 0..<200 {
        tasks.append(Task {
            do {
                _ = try await OCRService.$fingerprintOverride.withValue({ CGImageContentFingerprint.forSession($0) }) {
                    try await OCRService.$accurateRecognizeOverride.withValue({ _ in
                        started.withLock { $0 += 1 }
                        return try await withCheckedThrowingContinuation { (_: CheckedContinuation<[OCRTextObservation], Error>) in }
                    }) {
                        try await OCRService.recognize(image: image, timeoutSeconds: 0.001)
                    }
                }
            } catch {
            }
            completed.withLock { $0 += 1 }
        })
    }
    for _ in 0..<1_000 where started.withLock({ $0 }) < 200 {
        await Task.yield()
    }
    try? await Task.sleep(for: .milliseconds(100))
    let startedCount = started.withLock { $0 }
    let completedCount = completed.withLock { $0 }
    print("C8 child started=\(startedCount) completed=\(completedCount)")
    withExtendedLifetime(tasks) {}
    return completedCount == 200 ? 0 : 1
}

private func stage0DeveloperDirectory() throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    process.arguments = ["--print-path"]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "Stage0VisionPropertyTests", code: Int(process.terminationStatus))
    }
    return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

@Suite(.serialized)
struct Stage0VisionPropertyTests {
    @Test
    func c6DuplicateObservationsConserveSourceCountAndThinBlocksDoNotOverlap() {
        var rng = Stage0VisionSplitMix64(seed: 0xC600)
        var duplicateFailure: String?
        for count in 1...200 {
            let obs = OCRTextObservation(
                text: "Line",
                normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.03),
                confidence: 0.8
            )
            let layout = TextLayoutAnalyzer.analyze(observations: Array(repeating: obs, count: count))
            let total = layout.blocks.reduce(0) { $0 + $1.sourceObservationCount }
            if total != count {
                duplicateFailure = "count=\(count) actual=\(total)"
                break
            }
        }
        #expect(duplicateFailure == nil, "\(duplicateFailure ?? "")")

        var overlapFailure: String?
        for iteration in 0..<200 {
            let height = 0.0005 + rng.unit() * 0.003
            let y = 0.1 + rng.unit() * 0.7
            let first = OCRTextObservation(
                text: "A prose line that must remain separate.",
                normalizedRect: CGRect(x: 0.1, y: y, width: 0.6, height: height)
            )
            let second = OCRTextObservation(
                text: "1. List item",
                normalizedRect: CGRect(x: 0.1, y: y + height * 0.5, width: 0.3, height: height)
            )
            let blocks = TextLayoutAnalyzer.analyze(observations: [first, second]).blocks
            for i in blocks.indices {
                for j in blocks.indices where j > i {
                    let intersection = blocks[i].normalizedRect.intersection(blocks[j].normalizedRect)
                    if !intersection.isNull && intersection.width > 0 && intersection.height > 0 {
                        overlapFailure = "iteration=\(iteration) height=\(height) blocks=\(blocks.map(\.normalizedRect))"
                        break
                    }
                }
                if overlapFailure != nil { break }
            }
            if overlapFailure != nil { break }
        }
        #expect(overlapFailure == nil, "\(overlapFailure ?? "")")
    }

    @Test
    func n1CoalescedConfidenceUsesBothObservationsRatherThanMaximum() {
        var rng = Stage0VisionSplitMix64(seed: 0xD100)
        var failure: String?
        for iteration in 0..<200 {
            let leftConfidence = 0.05 + rng.unit() * 0.4
            let rightConfidence = 0.55 + rng.unit() * 0.4
            let left = OCRTextObservation(
                text: "Left",
                normalizedRect: CGRect(x: 0.05, y: 0.1, width: 0.15, height: 0.03),
                confidence: Float(leftConfidence)
            )
            let right = OCRTextObservation(
                text: "Right",
                normalizedRect: CGRect(x: 0.21, y: 0.1, width: 0.15, height: 0.03),
                confidence: Float(rightConfidence)
            )
            let merged = TextLayoutAnalyzer.analyze(observations: [left, right]).columns.flatMap(\.observations)
            let expected = Float((leftConfidence + rightConfidence) * 0.5)
            if merged.count != 1 || abs(merged[0].confidence - expected) > 0.0001 {
                failure = "iteration=\(iteration) expected=\(expected) actual=\(merged.map(\.confidence))"
                break
            }
        }
        #expect(failure == nil, "\(failure ?? "")")
    }

    @Test
    func c8TwoHundredHungAccurateRequestsAllReachTimeout() async throws {
        if ProcessInfo.processInfo.environment["AIRCAP_STAGE0_HANG_CHILD"] == "1" {
            let status = await runC8HangChild()
            exit(status)
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let developer = try stage0DeveloperDirectory()
        let executable = URL(fileURLWithPath: developer)
            .appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper")
        let testBundle = root.appendingPathComponent(".build/out/Products/Debug/VisionIntelKitTests.xctest/Contents/MacOS/VisionIntelKitTests")
        try #require(FileManager.default.fileExists(atPath: executable.path))
        try #require(FileManager.default.fileExists(atPath: testBundle.path))
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = root
        process.arguments = [
            "--test-bundle-path", testBundle.path,
            "--filter", "c8TwoHundredHungAccurateRequestsAllReachTimeout",
            testBundle.path,
            "--testing-library", "swift-testing"
        ]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "AIRCAP_STAGE0_HANG_CHILD": "1",
            "DYLD_FRAMEWORK_PATH": "\(developer)/Platforms/MacOSX.platform/Developer/Library/Frameworks",
            "DYLD_LIBRARY_PATH": "\(developer)/Platforms/MacOSX.platform/Developer/usr/lib"
        ]) { _, new in new }
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("aircap-c8-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let outputHandle = try FileHandle(forWritingTo: outputURL)
        defer {
            try? outputHandle.close()
            try? FileManager.default.removeItem(at: outputURL)
        }
        process.standardOutput = outputHandle
        process.standardError = outputHandle
        try process.run()
        let deadline = ContinuousClock.now + .seconds(30)
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            Issue.record("C8 child exceeded 30 seconds")
            return
        }
        try outputHandle.close()
        let fullOutput = String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
        let output = String(fullOutput.suffix(2_000))
        #expect(process.terminationStatus == 0, "\(output)")
        #expect(output.contains("started=200 completed=200"), "\(output)")
    }
}
