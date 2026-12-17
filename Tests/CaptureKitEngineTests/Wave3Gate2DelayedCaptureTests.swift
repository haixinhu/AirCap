import AppKit
import CoreFoundationKit
import Foundation
import Testing
@testable import CaptureKitEngine

@Suite(.serialized)
@MainActor
struct Wave3Gate2DelayedCaptureTests {
    @Test
    func negativeDelayThrowsInvalidDelayAndLeavesZeroMonitors() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = DelayedCaptureCoordinator()

        for bad in [-5, -1, 0] {
            do {
                _ = try await coordinator.capture(after: bad, screen: screen)
                Issue.record("Expected invalidDelay for seconds=\(bad)")
            } catch let error as CaptureError {
                #expect(error == .invalidDelay)
            }
            #expect(!coordinator.hasActiveEscapeMonitorsForTesting)
        }
    }

    @Test
    func concurrentCaptureCallIsRejectedWithoutClobberingActiveCountdownMonitors() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = DelayedCaptureCoordinator()
        defer { coordinator.cancel() }

        let firstTask = Task { @MainActor in
            try await coordinator.capture(after: 4, screen: screen)
        }

        for _ in 0..<40 where !coordinator.hasActiveEscapeMonitorsForTesting {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.hasActiveEscapeMonitorsForTesting)

        // Second concurrent capture call must reject cleanly with .sessionAlreadyActive
        // and MUST NOT wipe out firstTask's monitors or fail firstTask with CancellationError!
        do {
            _ = try await coordinator.capture(after: 2, screen: screen)
            Issue.record("Expected CaptureError.sessionAlreadyActive for concurrent capture call")
        } catch let error as CaptureError {
            #expect(error == .sessionAlreadyActive)
        }

        // First countdown should still have its Escape monitors active and respond to Escape cleanly
        #expect(coordinator.hasActiveEscapeMonitorsForTesting)
        #expect(coordinator.handleEscapeKeyEvent())
        #expect(!coordinator.hasActiveEscapeMonitorsForTesting)

        do {
            _ = try await firstTask.value
            Issue.record("Expected CaptureError.cancelled when Escape cancelled firstTask")
        } catch let error as CaptureError {
            #expect(error == .cancelled)
        }
    }

    @Test
    func repeatedCancelAndEscapeCallsAreIdempotentAndClean() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let coordinator = DelayedCaptureCoordinator()

        coordinator.cancel()
        coordinator.cancel()
        #expect(!coordinator.handleEscapeKeyEvent())
        #expect(!coordinator.hasActiveEscapeMonitorsForTesting)

        let task = Task { @MainActor in
            try await coordinator.capture(after: 3, screen: screen)
        }
        for _ in 0..<40 where !coordinator.hasActiveEscapeMonitorsForTesting {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(coordinator.handleEscapeKeyEvent())
        #expect(!coordinator.handleEscapeKeyEvent())
        coordinator.cancel()
        #expect(!coordinator.hasActiveEscapeMonitorsForTesting)

        do {
            _ = try await task.value
            Issue.record("Expected CaptureError.cancelled")
        } catch let error as CaptureError {
            #expect(error == .cancelled)
        }
    }
}
