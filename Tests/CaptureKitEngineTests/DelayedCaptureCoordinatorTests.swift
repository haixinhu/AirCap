import AppKit
import Carbon.HIToolbox
import CoreFoundationKit
import CoreGraphics
import Foundation
import Testing
@testable import CaptureKitEngine

private struct DelayedCaptureSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

@Suite(.serialized)
@MainActor
struct DelayedCaptureCoordinatorTests {
    private func pumpMainRunLoopOnce() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    // W3-T2-3: Active countdown cancels via handleEscapeKeyEvent(), throws CaptureError.cancelled, and tears down all monitors/hotkeys
    @Test
    func escapeKeyEventCancelsActiveCountdownAndCleansUpMonitors() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = DelayedCaptureCoordinator()
        defer { coordinator.cancel() }

        #expect(!coordinator.hasActiveEscapeMonitorsForTesting)
        #expect(!coordinator.handleEscapeKeyEvent())

        let task = Task { @MainActor in
            try await coordinator.capture(
                after: 4,
                screen: screen,
                displayID: nil,
                localRect: nil,
                selectionScreenRect: NSRect(x: 80, y: 80, width: 220, height: 140)
            )
        }

        for _ in 0..<40 where !coordinator.hasActiveEscapeMonitorsForTesting {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.hasActiveEscapeMonitorsForTesting)

        let handled = coordinator.handleEscapeKeyEvent()
        #expect(handled)
        #expect(!coordinator.hasActiveEscapeMonitorsForTesting)

        do {
            _ = try await task.value
            Issue.record("Expected CaptureError.cancelled when Esc cancelled countdown")
        } catch let error as CaptureError {
            #expect(error == .cancelled)
        }
        #expect(!coordinator.hasActiveEscapeMonitorsForTesting)
    }

    // W3-T2-3: Invalid delay throws and leaves zero monitors; coordinator deallocates cleanly with no retain cycle
    @Test
    func invalidDelayAndDeinitLeaveZeroMonitorsAndNoRetainCycle() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)

        weak var weakCoordinator: DelayedCaptureCoordinator?
        try await {
            let coordinator = DelayedCaptureCoordinator()
            weakCoordinator = coordinator

            do {
                _ = try await coordinator.capture(after: 0, screen: screen)
                Issue.record("Expected CaptureError.invalidDelay for seconds == 0")
            } catch let error as CaptureError {
                #expect(error == .invalidDelay)
            }
            #expect(!coordinator.hasActiveEscapeMonitorsForTesting)

            let task = Task { @MainActor in
                try await coordinator.capture(after: 3, screen: screen)
            }
            for _ in 0..<40 where !coordinator.hasActiveEscapeMonitorsForTesting {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(coordinator.hasActiveEscapeMonitorsForTesting)
            _ = coordinator.handleEscapeKeyEvent()
            _ = try? await task.value
            #expect(!coordinator.hasActiveEscapeMonitorsForTesting)
        }()

        for _ in 0..<10 where weakCoordinator != nil {
            pumpMainRunLoopOnce()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(weakCoordinator == nil)
    }

    // W3-T2-3 Property: Seeded start/cancel cycles across randomized delays deterministically tear down all monitors
    @Test
    func property_randomizedDelayAndCancelCyclesNeverLeakMonitors() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        var rng = DelayedCaptureSplitMix64(seed: 0x3203_0003)

        for _ in 0..<12 {
            let coordinator = DelayedCaptureCoordinator()
            defer { coordinator.cancel() }

            let delaySeconds = rng.nextInt(in: 1...6)
            let useSelectionRect = rng.nextBool()
            let cancelViaEscapeHelper = rng.nextBool()
            let selRect: NSRect? = useSelectionRect ? NSRect(x: 120, y: 120, width: 180, height: 120) : nil

            let task = Task { @MainActor in
                try await coordinator.capture(
                    after: delaySeconds,
                    screen: screen,
                    displayID: nil,
                    localRect: nil,
                    selectionScreenRect: selRect
                )
            }

            for _ in 0..<40 where !coordinator.hasActiveEscapeMonitorsForTesting {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(coordinator.hasActiveEscapeMonitorsForTesting)

            if cancelViaEscapeHelper {
                #expect(coordinator.handleEscapeKeyEvent())
            } else {
                coordinator.cancel()
            }
            #expect(!coordinator.hasActiveEscapeMonitorsForTesting)

            do {
                _ = try await task.value
                Issue.record("Expected CaptureError.cancelled")
            } catch let error as CaptureError {
                #expect(error == .cancelled)
            }
            #expect(!coordinator.hasActiveEscapeMonitorsForTesting)
        }
    }
}
