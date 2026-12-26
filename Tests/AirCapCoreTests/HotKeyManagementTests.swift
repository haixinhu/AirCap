@testable import AirCapCore
import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing

private struct HotKeySplitMix64 {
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

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }
}

extension UIInvariantTests {
    @Suite(.serialized)
    @MainActor
    struct HotKeyConflictTests {
    private final class KeyHotKeyTestPanel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private func makeIsolatedPreferences() throws -> (prefs: AppPreferences, defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.aircap.tests.hotkey.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        return (prefs, defaults, suiteName)
    }

    // W3-T2-4: Recording state toggle notifies onHotKeyRecordingChanged & system conflict probe rejects atomically
    @Test
    func recordingToggleAndSystemConflictProbePreservePreviousBindingAtomically() throws {
        let setup = try makeIsolatedPreferences()
        let prefs = setup.prefs
        defer { setup.defaults.removePersistentDomain(forName: setup.suiteName) }

        var recordingEvents: [Bool] = []
        prefs.onHotKeyRecordingChanged = { active in
            recordingEvents.append(active)
        }

        prefs.setHotKeyRecordingActive(true)
        prefs.setHotKeyRecordingActive(true)
        prefs.setHotKeyRecordingActive(false)
        prefs.setHotKeyRecordingActive(false)
        #expect(recordingEvents == [true, false])

        let originalArea = try #require(prefs.hotKeys[.captureArea])
        let conflictingCandidate = HotKeyBinding(
            keyCode: UInt32(kVK_ANSI_K),
            carbonModifiers: UInt32(controlKey | optionKey | cmdKey)
        )
        let allowedCandidate = HotKeyBinding(
            keyCode: UInt32(kVK_ANSI_J),
            carbonModifiers: UInt32(controlKey | optionKey | cmdKey)
        )

        var probedCalls: [(HotKeyAction, HotKeyBinding)] = []
        prefs.hotKeyConflictProbe = { action, binding in
            probedCalls.append((action, binding))
            if binding == conflictingCandidate {
                return OSStatus(eventHotKeyExistsErr)
            }
            return noErr
        }

        let err = prefs.setHotKey(conflictingCandidate, for: .captureArea)
        #expect(err != nil)
        #expect(prefs.hotKeys[.captureArea] == originalArea)
        #expect(probedCalls.count == 1)

        let okErr = prefs.setHotKey(allowedCandidate, for: .captureArea)
        #expect(okErr == nil)
        #expect(prefs.hotKeys[.captureArea] == allowedCandidate)
    }

    // W3-T2-4: HotKeyManager.probeAvailable & registeredBinding(for:) contract
    @Test
    func hotKeyManagerProbeAvailableAndRegisteredBindingContract() {
        let manager = HotKeyManager()
        defer { manager.unregisterAll() }

        let keyCode = UInt32(kVK_F11)
        let mods = UInt32(controlKey | optionKey | shiftKey | cmdKey)

        #expect(manager.registeredBinding(for: .captureArea) == nil)
        let initialProbe = HotKeyManager.probeAvailable(keyCode: keyCode, modifiers: mods)
        if initialProbe == noErr {
            // Probing must be stateless and not leave a hotkey registered
            #expect(HotKeyManager.probeAvailable(keyCode: keyCode, modifiers: mods) == noErr)

            let regStatus = manager.register(action: .captureArea, keyCode: keyCode, modifiers: mods) {}
            #expect(regStatus == noErr)
            let recorded = manager.registeredBinding(for: .captureArea)
            #expect(recorded?.keyCode == keyCode)
            #expect(recorded?.modifiers == mods)

            // Probing while registered detects conflict
            #expect(HotKeyManager.probeAvailable(keyCode: keyCode, modifiers: mods) != noErr)

            manager.unregister(action: .captureArea)
            #expect(manager.registeredBinding(for: .captureArea) == nil)
            #expect(HotKeyManager.probeAvailable(keyCode: keyCode, modifiers: mods) == noErr)
        }
    }

    // W3-T2-4: HotKeysSettingsView tear-down / resign-key resumes hotkeys cleanly
    @Test
    func hotKeysSettingsViewResignsKeyAndDisappearResumesHotKeys() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let setup = try makeIsolatedPreferences()
        let prefs = setup.prefs
        defer { setup.defaults.removePersistentDomain(forName: setup.suiteName) }

        var recordingEvents: [Bool] = []
        prefs.onHotKeyRecordingChanged = { recordingEvents.append($0) }

        let win = KeyHotKeyTestPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: HotKeysSettingsView(preferences: prefs))
        win.contentView = host
        win.orderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        prefs.setHotKeyRecordingActive(true)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: win)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(recordingEvents.last == false)

        prefs.setHotKeyRecordingActive(true)
        win.contentView = nil
        win.close()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(recordingEvents.last == false)
    }

    // W3-T2-4 Property: Seeded random mutations across valid/invalid/conflicting bindings maintain uniqueness invariant
    @Test
    func property_hotKeyMutationsMaintainUniqueBindingInvariant() throws {
        let setup = try makeIsolatedPreferences()
        let prefs = setup.prefs
        defer { setup.defaults.removePersistentDomain(forName: setup.suiteName) }

        var rng = HotKeySplitMix64(seed: 0x3204_0004)
        let actions = HotKeyAction.configurableActions
        let keyCodes: [UInt32] = [
            UInt32(kVK_ANSI_A), UInt32(kVK_ANSI_B), UInt32(kVK_ANSI_C), UInt32(kVK_ANSI_D),
            UInt32(kVK_ANSI_E), UInt32(kVK_ANSI_F), UInt32(kVK_ANSI_G), UInt32(kVK_ANSI_P),
            UInt32(kVK_ANSI_O), UInt32(kVK_ANSI_T), UInt32(kVK_ANSI_L), UInt32(999)
        ]
        let modChoices: [UInt32] = [
            0,
            UInt32(shiftKey),
            UInt32(cmdKey),
            UInt32(controlKey | optionKey),
            UInt32(controlKey | optionKey | cmdKey),
            UInt32(controlKey | optionKey | shiftKey | cmdKey)
        ]
        let blockedBySystem = HotKeyBinding(
            keyCode: UInt32(kVK_ANSI_E),
            carbonModifiers: UInt32(controlKey | optionKey | cmdKey)
        )

        prefs.hotKeyConflictProbe = { _, binding in
            binding == blockedBySystem ? OSStatus(eventHotKeyExistsErr) : noErr
        }

        for _ in 0..<200 {
            let action = rng.pick(actions)
            let before = prefs.hotKeys

            if rng.nextInt(in: 0...6) == 0 {
                let err = prefs.setHotKey(nil, for: action)
                #expect(err == nil)
                #expect(prefs.hotKeys[action] == nil)
            } else {
                let binding = HotKeyBinding(keyCode: rng.pick(keyCodes), carbonModifiers: rng.pick(modChoices))
                let isIntraDuplicate = prefs.hotKeys.contains { $0.key != action && $0.value == binding }
                let shouldFail = !binding.isValidGlobalShortcut || isIntraDuplicate || binding == blockedBySystem
                let err = prefs.setHotKey(binding, for: action)

                if shouldFail {
                    #expect(err != nil)
                    #expect(prefs.hotKeys == before)
                } else {
                    #expect(err == nil)
                    #expect(prefs.hotKeys[action] == binding)
                }
            }

            let values = Array(prefs.hotKeys.values)
            #expect(Set(values).count == values.count)
            for value in values {
                #expect(value.isValidGlobalShortcut)
                #expect(value != blockedBySystem)
            }
        }
    }

    @Test
    func reservedSystemShortcutsAreRejectedAndInternalConflictsNameAction() throws {
        let setup = try makeIsolatedPreferences()
        let prefs = setup.prefs
        defer { setup.defaults.removePersistentDomain(forName: setup.suiteName) }

        let originalArea = try #require(prefs.hotKeys[.captureArea])
        let reservedCases: [(HotKeyBinding, String)] = [
            (HotKeyBinding(keyCode: UInt32(kVK_ANSI_Q), carbonModifiers: UInt32(cmdKey)), "⌘Q"),
            (HotKeyBinding(keyCode: UInt32(kVK_ANSI_W), carbonModifiers: UInt32(cmdKey)), "⌘W"),
            (HotKeyBinding(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(cmdKey)), "⌘C"),
            (HotKeyBinding(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: UInt32(cmdKey)), "⌘V"),
            (HotKeyBinding(keyCode: UInt32(kVK_ANSI_Z), carbonModifiers: UInt32(cmdKey)), "⌘Z"),
            (HotKeyBinding(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: UInt32(cmdKey)), "⌘S"),
            (HotKeyBinding(keyCode: UInt32(kVK_ANSI_Comma), carbonModifiers: UInt32(cmdKey)), "⌘,"),
            (HotKeyBinding(keyCode: UInt32(kVK_Tab), carbonModifiers: UInt32(cmdKey)), "⌘Tab"),
            (HotKeyBinding(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(cmdKey)), "⌘Space"),
            (HotKeyBinding(keyCode: UInt32(kVK_Space), carbonModifiers: UInt32(controlKey)), "⌃Space"),
            (HotKeyBinding(keyCode: UInt32(kVK_ANSI_Q), carbonModifiers: UInt32(controlKey | cmdKey)), "⌃⌘Q"),
            (HotKeyBinding(keyCode: UInt32(kVK_Escape), carbonModifiers: UInt32(optionKey | cmdKey)), "⌥⌘Esc")
        ]

        var probeCalls = 0
        prefs.hotKeyConflictProbe = { _, _ in
            probeCalls += 1
            return noErr
        }

        for (binding, label) in reservedCases {
            #expect(!binding.isValidGlobalShortcut, "Expected \(label) to be rejected")
            let err = try #require(prefs.setHotKey(binding, for: .captureArea))
            #expect(err.contains(label), "Expected error '\(err)' to mention '\(label)'")
            #expect(prefs.hotKeys[.captureArea] == originalArea)
        }
        #expect(probeCalls == 0)

        // ⇧⌘4 delegates to live OS probe rather than hard-blocking
        let shiftCmd4 = HotKeyBinding(keyCode: UInt32(kVK_ANSI_4), carbonModifiers: UInt32(shiftKey | cmdKey))
        #expect(shiftCmd4.isValidGlobalShortcut)
        #expect(prefs.setHotKey(shiftCmd4, for: .captureArea) == nil)
        #expect(probeCalls == 1)

        // Internal duplicate conflict explicitly names the conflicting action
        let dupErr = try #require(prefs.setHotKey(shiftCmd4, for: .captureFullScreen))
        #expect(dupErr.contains("区域截图"))
    }

    @Test
    func hasHotKeyConflictsAndRevalidateHookContract() throws {
        let setup = try makeIsolatedPreferences()
        let prefs = setup.prefs
        defer { setup.defaults.removePersistentDomain(forName: setup.suiteName) }

        #expect(!prefs.hasHotKeyConflicts)
        prefs.hotKeyStatuses[.captureArea] = OSStatus(eventHotKeyExistsErr)
        #expect(prefs.hasHotKeyConflicts)

        var revalidated = 0
        prefs.onRevalidateHotKeys = { revalidated += 1 }
        prefs.revalidateHotKeys()
        #expect(revalidated == 1)

        prefs.hotKeyStatuses[.captureArea] = noErr
        #expect(!prefs.hasHotKeyConflicts)
    }
    }
}
