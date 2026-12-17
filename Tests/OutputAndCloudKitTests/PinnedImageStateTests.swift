import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit

@Test
func pinnedZoomIsClampedToDocumentedLimits() {
    var state = PinnedImageState()
    state.applyScrollZoom(delta: -1000)
    #expect(state.zoom == 4.0)
    state.applyScrollZoom(delta: 1000)
    #expect(state.zoom == 0.2)
}

@Test
func pinnedOpacityKeysControlShadowAndRejectInvalidInput() {
    var state = PinnedImageState()
    #expect(state.shouldShowShadow)
    state.applyOpacityKey(5)
    #expect(state.opacity == 0.5)
    #expect(!state.shouldShowShadow)
    state.applyOpacityKey(0)
    #expect(state.opacity == 0.5)
    state.applyOpacityKey(9)
    #expect(state.opacity == 0.9)
    #expect(!state.shouldShowShadow)
}

@Test
func pinnedResetZoomAndOpacityRestoreDefaults() {
    var state = PinnedImageState()
    state.applyScrollZoom(delta: -5)
    state.applyOpacityKey(4)
    #expect(state.zoom > 1.0)
    #expect(state.opacity == 0.4)
    #expect(!state.shouldShowShadow)

    state.resetZoom()
    state.resetOpacity()
    #expect(state.zoom == 1.0)
    #expect(state.opacity == 1.0)
    #expect(state.shouldShowShadow)
}

private struct PinnedSplitMix64 {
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

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }
}

@Suite(.serialized)
@MainActor
struct PinnedWindowWave3Tests {
    private func makeTestImage(width: Int, height: Int) throws -> CGImage {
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
        ctx.setFillColor(CGColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func makeKeyEvent(
        char: String,
        modifiers: NSEvent.ModifierFlags,
        windowNumber: Int
    ) throws -> NSEvent {
        let keyCodeMap: [String: UInt16] = [
            "c": 8,
            "s": 1,
            "w": 13,
            "=": 24,
            "+": 24,
            "-": 27,
            "0": 29,
            "k": 40
        ]
        return try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: char,
            charactersIgnoringModifiers: char,
            isARepeat: false,
            keyCode: keyCodeMap[char] ?? 0
        ))
    }

    // W3-T2-1: performKeyEquivalent handles ⌘C, ⌘S, ⌘=, ⌘+, ⌘-, ⌘0, ⌘W and yields ⌘C on LiveText selection
    @Test
    func pinnedPanelPerformKeyEquivalentSupportsAllShortcutsAndLiveTextCopyYield() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let img = try makeTestImage(width: 240, height: 160)
        let panel = PinnedImagePanel(image: img, scale: 1.0)
        defer { panel.close() }

        var copyCount = 0
        var saveCount = 0
        panel.copyHandler = { _, _ in
            copyCount += 1
        }
        panel.saveHandler = { _, _, _ in
            saveCount += 1
        }
        panel.orderFront(nil)

        // Zoom shortcuts: ⌘=, ⌘+, ⌘-, ⌘0
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "=", modifiers: [.command], windowNumber: panel.windowNumber)))
        #expect(abs(panel.state.zoom - 1.15) < 1e-6)

        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "+", modifiers: [.command, .shift], windowNumber: panel.windowNumber)))
        #expect(abs(panel.state.zoom - (1.15 * 1.15)) < 1e-6)

        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "-", modifiers: [.command], windowNumber: panel.windowNumber)))
        #expect(abs(panel.state.zoom - 1.15) < 1e-6)

        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "0", modifiers: [.command], windowNumber: panel.windowNumber)))
        #expect(abs(panel.state.zoom - 1.0) < 1e-6)

        // Copy (⌘C) & Save (⌘S)
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "c", modifiers: [.command], windowNumber: panel.windowNumber)))
        try await Task.sleep(for: .milliseconds(30))
        #expect(copyCount == 1)

        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "s", modifiers: [.command], windowNumber: panel.windowNumber)))
        try await Task.sleep(for: .milliseconds(30))
        #expect(saveCount == 1)

        // LiveText active + selection yields ⌘C (returns false)
        panel.toggleLiveText()
        #expect(panel.isLiveTextActive)
        let content = try #require(panel.contentView as? PinnedImageContentView)
        content.setLiveTextSelectionForTesting(true)
        #expect(content.hasLiveTextSelection)
        #expect(!panel.performKeyEquivalent(with: try makeKeyEvent(char: "c", modifiers: [.command], windowNumber: panel.windowNumber)))
        try await Task.sleep(for: .milliseconds(30))
        #expect(copyCount == 1)

        // Clearing LiveText selection restores ⌘C copy
        content.setLiveTextSelectionForTesting(false)
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "c", modifiers: [.command], windowNumber: panel.windowNumber)))
        try await Task.sleep(for: .milliseconds(30))
        #expect(copyCount == 2)

        // Close (⌘W)
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "w", modifiers: [.command], windowNumber: panel.windowNumber)))
        #expect(!panel.isVisible)
        #expect(panel.contentView == nil)
    }

    // W3-T2-1 Property: 150-trial SplitMix64 command dispatch & zoom bounds & non-swallowing of ⌃⌥⌘*
    @Test
    func property_pinnedPanelPerformKeyEquivalentCommandDispatchAndBounds() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let img = try makeTestImage(width: 200, height: 140)
        var rng = PinnedSplitMix64(seed: 0x3201_0001)

        let keyChoices = ["c", "s", "=", "+", "-", "0", "w", "k"]
        let modChoices: [NSEvent.ModifierFlags] = [
            [.command],
            [.command, .shift],
            [.command, .control, .option],
            [.command, .option],
            [.command, .control],
            []
        ]

        var panel: PinnedImagePanel?
        defer { panel?.close() }

        func ensureOpenPanel() -> PinnedImagePanel {
            if let existing = panel, existing.contentView != nil {
                return existing
            }
            let created = PinnedImagePanel(image: img, scale: 1.0)
            created.copyHandler = { _, _ in }
            created.saveHandler = { _, _, _ in }
            created.orderFront(nil)
            panel = created
            return created
        }

        for _ in 0..<150 {
            let p = ensureOpenPanel()
            let keyChar = rng.pick(keyChoices)
            let mods = rng.pick(modChoices)
            let liveText = rng.nextBool()
            let hasLiveTextSel = rng.nextBool()
            let initZoom = rng.nextDouble(in: 0.2...4.0)

            p.applyPinchZoom(magnification: (initZoom / max(0.2, p.state.zoom)) - 1.0)
            if p.isLiveTextActive != liveText {
                p.toggleLiveText()
            }
            let content = try #require(p.contentView as? PinnedImageContentView)
            content.setLiveTextSelectionForTesting(liveText && hasLiveTextSel)

            let event = try makeKeyEvent(char: keyChar, modifiers: mods, windowNumber: p.windowNumber)
            let handled = p.performKeyEquivalent(with: event)

            let isCommandOnly = mods.contains(.command) && !mods.contains(.control) && !mods.contains(.option)
            let isKnownCommand = ["c", "s", "=", "+", "-", "0", "w"].contains(keyChar)
            let shouldYieldCopy = keyChar == "c" && liveText && hasLiveTextSel
            let expectedHandled = isCommandOnly && isKnownCommand && !shouldYieldCopy

            #expect(handled == expectedHandled)
            #expect(p.state.zoom >= 0.2 && p.state.zoom <= 4.0)
            if !isCommandOnly && (mods.contains(.control) || mods.contains(.option)) {
                #expect(!handled)
            }
            if handled && keyChar == "w" {
                #expect(p.contentView == nil)
                panel = nil
            }
        }
    }

    // W3-T2-2 Property: 200-trial SplitMix64 verifying smooth precise trackpad zoom sensitivity & clamping
    @Test
    func property_applyScrollZoomPreciseTrackpadScalesSmoothlyWithinBounds() {
        var rng = PinnedSplitMix64(seed: 0x3202_0002)

        for trial in 0..<200 {
            var state = PinnedImageState()
            let delta = trial < 160
                ? rng.nextDouble(in: -25.0...25.0)
                : rng.nextDouble(in: -120.0...120.0)

            state.applyScrollZoom(delta: delta, isPrecise: true)
            let clamped = max(-30.0, min(30.0, delta))
            let expectedSingle = min(4.0, max(0.2, 1.0 * (1.0 - clamped * 0.008)))
            #expect(abs(state.zoom - expectedSingle) < 1e-9)
            #expect(state.zoom >= 0.2 && state.zoom <= 4.0)

            // Typical single trackpad delta in [-25...25] must NOT slam to 0.2 or 4.0
            if abs(delta) <= 25.0 {
                #expect(state.zoom >= 0.79 && state.zoom <= 1.21)
            }

            // Multi-event sequence stays strictly within [0.2, 4.0]
            for _ in 0..<15 {
                let nextDelta = rng.nextDouble(in: -40.0...40.0)
                state.applyScrollZoom(delta: nextDelta, isPrecise: true)
                #expect(state.zoom >= 0.2 && state.zoom <= 4.0)
            }
        }
    }

    // W3-T2-2: Small PinnedImagePanel (60x28 and 44x24) shows compact close-only HUD on hover inside bounds and closes
    @Test
    func smallPinnedPanelsShowCompactCloseOnlyHUDWithinBoundsAndClose() throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        for size in [(60, 28), (44, 24)] {
            let img = try makeTestImage(width: size.0, height: size.1)
            let panel = PinnedImagePanel(image: img, scale: 1.0, anchorRect: nil, mode: .standard)
            defer { panel.close() }

            panel.orderFront(nil)
            let content = try #require(panel.contentView as? PinnedImageContentView)
            content.layoutSubtreeIfNeeded()

            let enter = try #require(NSEvent.enterExitEvent(
                with: .mouseEntered,
                location: NSPoint(x: Double(size.0) * 0.5, y: Double(size.1) * 0.5),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 1,
                trackingNumber: 0,
                userData: nil
            ))
            content.mouseEntered(with: enter)
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            content.layoutSubtreeIfNeeded()

            #expect(content.hudModel.isCompactCloseOnly)
            #expect(abs(content.overlayHUDHost.alphaValue - 1.0) < 0.05)
            #expect(content.bounds.contains(content.overlayHUDHost.frame))

            content.overlayHUDHost.rootView.onClose()
            #expect(!panel.isVisible)
            #expect(panel.contentView == nil)
        }
    }
}
