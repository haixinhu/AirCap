import AppKit
import CoreFoundationKit
import Foundation
import Testing
@testable import AirCapCore

private struct LifecycleSplitMix64 {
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

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

extension UIInvariantTests {
    private func pumpRunLoopOnce() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    private func drainMainRunLoop() async {
        for _ in 0..<6 {
            pumpRunLoopOnce()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // W1-T2-4: Closing PermissionOnboardingWindow via NSWindow.close() must release window and cancel tasks
    @Test
    func permissionOnboardingWindowReleasesAndCancelsTasksWhenClosedDirectlyViaWindow() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        defer { PermissionOnboardingWindowController.shared.close() }

        weak var weakWin: NSWindow?
        autoreleasepool {
            PermissionOnboardingWindowController.shared.show()
            weakWin = PermissionOnboardingWindowController.shared.captureExemptWindow
            #expect(weakWin != nil)
            #expect(PermissionOnboardingWindowController.shared.isLifecycleActiveForTesting)
            weakWin?.close()
        }

        #expect(PermissionOnboardingWindowController.shared.captureExemptWindow == nil)
        #expect(!PermissionOnboardingWindowController.shared.isLifecycleActiveForTesting)

        await drainMainRunLoop()
        #expect(weakWin == nil)
    }

    // W1-T2-4 Property: Repeated open/close cycles across close paths remain idempotent with zero leaked windows
    @Test
    func property_permissionOnboardingRepeatedOpenCloseCycleHasZeroLeaks() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        defer { PermissionOnboardingWindowController.shared.close() }

        var rng = LifecycleSplitMix64(seed: 0x1204_0004)
        for _ in 0..<12 {
            let closeViaWindow = rng.nextBool()
            let extraCloseCalls = rng.nextBool()
            weak var weakWin: NSWindow?

            autoreleasepool {
                PermissionOnboardingWindowController.shared.show()
                if rng.nextBool() {
                    PermissionOnboardingWindowController.shared.show()
                }
                weakWin = PermissionOnboardingWindowController.shared.captureExemptWindow
                #expect(weakWin != nil)
                #expect(PermissionOnboardingWindowController.shared.isLifecycleActiveForTesting)

                if closeViaWindow {
                    weakWin?.close()
                } else {
                    PermissionOnboardingWindowController.shared.close()
                }
                if extraCloseCalls {
                    PermissionOnboardingWindowController.shared.close()
                }
            }

            #expect(PermissionOnboardingWindowController.shared.captureExemptWindow == nil)
            #expect(!PermissionOnboardingWindowController.shared.isLifecycleActiveForTesting)

            await drainMainRunLoop()
            #expect(weakWin == nil)
        }
    }

    // W1-T2-5: AirCapAppBootstrap launch must not unconditionally prewarm OCRService
    @Test
    func appBootstrapLaunchDoesNotTriggerUnconditionalOCRPrewarm() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let runtimeURL = repoRoot.appendingPathComponent("Sources/AirCapCore/AirCapAppRuntime.swift")
        let runtimeSource = try String(contentsOf: runtimeURL, encoding: .utf8)
        #expect(!runtimeSource.contains("OCRService.prewarm"))
        #expect(!runtimeSource.contains("Task.sleep"))

        let prevHideDock = AppPreferences.shared.hideDockIcon
        defer {
            AppPreferences.shared.hideDockIcon = prevHideDock
            NSApplication.shared.setActivationPolicy(.accessory)
        }

        AirCapAppBootstrap.shared.start { _ in false }
        NotificationCenter.default.post(name: NSApplication.didFinishLaunchingNotification, object: NSApp)
        try await Task.sleep(for: .milliseconds(450))
        #expect(AppPreferences.shared.onDockVisibilityChanged != nil)
    }
}
