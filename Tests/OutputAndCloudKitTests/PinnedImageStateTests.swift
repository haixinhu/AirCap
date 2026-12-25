import AppKit
import CoreGraphics
import Foundation
@testable import OutputAndCloudKit
import Testing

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
struct PinnedWindowInteractionTests {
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

    // W3-T2-1: performKeyEquivalent handles ⌘C, ⌘S, ⌘=, ⌘+, ⌘-, ⌘0, ⌘W
    @Test
    func pinnedPanelPerformKeyEquivalentSupportsAllShortcuts() async throws {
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
            let initZoom = rng.nextDouble(in: 0.2...4.0)

            p.applyPinchZoom(magnification: (initZoom / max(0.2, p.state.zoom)) - 1.0)

            let event = try makeKeyEvent(char: keyChar, modifiers: mods, windowNumber: p.windowNumber)
            let handled = p.performKeyEquivalent(with: event)

            let isCommandOnly = mods.contains(.command) && !mods.contains(.control) && !mods.contains(.option)
            let isKnownCommand = ["c", "s", "=", "+", "-", "0", "w"].contains(keyChar)
            let expectedHandled = isCommandOnly && isKnownCommand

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
            let panel = PinnedImagePanel(image: img, scale: 1.0, anchorRect: nil)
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

@Suite(.serialized)
@MainActor
struct PinnedWindowRegressionTests {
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
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.85, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func makeKeyEvent(
        char: String,
        modifiers: NSEvent.ModifierFlags,
        keyCode: UInt16,
        windowNumber: Int
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: char,
            charactersIgnoringModifiers: char,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    @Test
    func commandShortcutsAcceptCapsLockNumericPadAndShiftAndAlwaysCopyOnPinnedPanel() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let img = try makeTestImage(width: 240, height: 160)
        let panel = PinnedImagePanel(image: img, scale: 1.0)
        defer { panel.close() }

        var copyCount = 0
        var saveCount = 0
        panel.copyHandler = { _, _ in copyCount += 1 }
        panel.saveHandler = { _, _, _ in saveCount += 1 }
        panel.orderFront(nil)

        // CapsLock + Command + C / S
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "C", modifiers: [.command, .capsLock], keyCode: 8, windowNumber: panel.windowNumber)))
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "S", modifiers: [.command, .capsLock], keyCode: 1, windowNumber: panel.windowNumber)))
        try await Task.sleep(for: .milliseconds(30))
        #expect(copyCount == 1)
        #expect(saveCount == 1)

        // NumericPad + Command + = / + / - / 0
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "=", modifiers: [.command, .numericPad], keyCode: 24, windowNumber: panel.windowNumber)))
        #expect(abs(panel.state.zoom - 1.15) < 1e-6)
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "+", modifiers: [.command, .shift, .numericPad], keyCode: 24, windowNumber: panel.windowNumber)))
        #expect(abs(panel.state.zoom - (1.15 * 1.15)) < 1e-6)
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "-", modifiers: [.command, .numericPad], keyCode: 27, windowNumber: panel.windowNumber)))
        #expect(abs(panel.state.zoom - 1.15) < 1e-6)
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "0", modifiers: [.command, .numericPad], keyCode: 29, windowNumber: panel.windowNumber)))
        #expect(abs(panel.state.zoom - 1.0) < 1e-6)

        // CapsLock + Command + W closes cleanly
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "W", modifiers: [.command, .capsLock], keyCode: 13, windowNumber: panel.windowNumber)))
        #expect(!panel.isVisible)
        #expect(panel.contentView == nil)
    }

    @Test
    func scrollWheelPreciseVsDiscreteAndMomentumPhasesAreHandledCorrectly() throws {
        var state = PinnedImageState()
        state.applyScrollZoom(delta: 2.0, isPrecise: false)
        #expect(abs(state.zoom - (1.0 * (1.0 - 2.0 * 0.08))) < 1e-9)

        var preciseState = PinnedImageState()
        preciseState.applyScrollZoom(delta: 20.0, isPrecise: true)
        #expect(abs(preciseState.zoom - (1.0 * (1.0 - 20.0 * 0.008))) < 1e-9)

        // Extreme precise delta clamps step at [-30, 30]
        var clampedHigh = PinnedImageState()
        clampedHigh.applyScrollZoom(delta: 500.0, isPrecise: true)
        #expect(abs(clampedHigh.zoom - (1.0 - 30.0 * 0.008)) < 1e-9)

        NSApplication.shared.setActivationPolicy(.accessory)
        let img = try makeTestImage(width: 200, height: 140)
        let panel = PinnedImagePanel(image: img, scale: 1.0)
        defer { panel.close() }
        panel.orderFront(nil)

        // Precise trackpad scrollWheel event uses 0.008 sensitivity instead of 0.08
        let cgPrecise = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -20,
            wheel2: 0,
            wheel3: 0
        ))
        cgPrecise.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        let preciseEvent = try #require(NSEvent(cgEvent: cgPrecise))
        #expect(preciseEvent.hasPreciseScrollingDeltas)
        #expect(preciseEvent.momentumPhase.isEmpty)
        panel.scrollWheel(with: preciseEvent)
        let expectedPreciseZoom = 1.0 * (1.0 - Double(preciseEvent.scrollingDeltaY) * 0.008)
        #expect(abs(panel.state.zoom - expectedPreciseZoom) < 1e-6)

        // Momentum scrollWheel event is ignored by PinnedImagePanel.scrollWheel
        let zoomBeforeMomentum = panel.state.zoom
        let cgScroll = try #require(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -20,
            wheel2: 0,
            wheel3: 0
        ))
        cgScroll.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cgScroll.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2)
        let momentumEvent = try #require(NSEvent(cgEvent: cgScroll))
        #expect(!momentumEvent.momentumPhase.isEmpty)
        panel.scrollWheel(with: momentumEvent)
        #expect(abs(panel.state.zoom - zoomBeforeMomentum) < 1e-9)
    }

    @Test
    func smallAndBoundaryPanelsFitHUDInsideBoundsAndHitTestCloseButtonInsteadOfResizeEdge() throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        let cases: [(w: Int, h: Int, expectCompact: Bool)] = [
            (44, 24, true),
            (60, 28, true),
            (85, 44, true),
            (86, 43, true),
            (86, 44, false)
        ]

        for item in cases {
            let img = try makeTestImage(width: item.w, height: item.h)
            let panel = PinnedImagePanel(image: img, scale: 1.0, anchorRect: nil)
            defer { panel.close() }
            panel.orderFront(nil)

            let content = try #require(panel.contentView as? PinnedImageContentView)
            content.layoutSubtreeIfNeeded()

            let enter = try #require(NSEvent.enterExitEvent(
                with: .mouseEntered,
                location: NSPoint(x: Double(item.w) * 0.5, y: Double(item.h) * 0.5),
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

            #expect(content.hudModel.isCompactCloseOnly == item.expectCompact, "Unexpected compact state for \(item.w)x\(item.h)")
            #expect(abs(content.overlayHUDHost.alphaValue - 1.0) < 0.05)
            #expect(
                content.bounds.contains(content.overlayHUDHost.frame),
                "HUD frame \(content.overlayHUDHost.frame) overflowed bounds \(content.bounds) for \(item.w)x\(item.h)"
            )

            // Hit-testing inside the close button corner (top-left of HUD) must NOT treat it as resize drag
            let hudCenter = NSPoint(x: content.overlayHUDHost.frame.minX + 10, y: content.overlayHUDHost.frame.midY)
            let hitView = content.hitTest(hudCenter)
            #expect(hitView != nil && hitView !== content, "Expected HUD subview hit at \(hudCenter) for \(item.w)x\(item.h)")

            // Invoking close button closes panel cleanly
            content.overlayHUDHost.rootView.onClose()
            #expect(!panel.isVisible)
            #expect(panel.contentView == nil)
        }
    }
}

private struct PinnedPropertySplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }
}

// Property 10: Pinned window zoom & opacity state bounds conservation
@Test
func property10_pinnedImageStateBoundsConservation() {
    var rng = PinnedPropertySplitMix64(seed: 0x91CC_0010)
    var state = PinnedImageState()

    for _ in 0..<300 {
        switch rng.nextInt(in: 0...4) {
        case 0, 1:
            state.applyScrollZoom(delta: rng.nextDouble(in: -20...20))
        case 2:
            state.applyOpacityKey(rng.nextInt(in: 0...11))
        case 3:
            state.setZoom(rng.nextDouble(in: 0.05...6.0))
        case 4:
            state.applyMagnification(rng.nextDouble(in: -0.6...0.8))
        default:
            state.resetZoom()
            #expect(state.zoom == 1.0)
            state.resetOpacity()
            #expect(state.opacity == 1.0)
            #expect(state.shouldShowShadow)
        }
        #expect(state.zoom >= 0.2 && state.zoom <= 4.0)
        #expect(state.opacity >= 0.1 && state.opacity <= 1.0)
        #expect(state.shouldShowShadow == (state.opacity >= 0.99))
    }
}

// Property 18 (Pinned): Minimal sticky-image invariants — always movable, single-Esc close, and dynamic minimal menu
@Test @MainActor
func property18_pinnedPanelMinimalStickyInvariantsAndDynamicMenu() throws {
    let ctx = try #require(CGContext(data: nil, width: 140, height: 90, bitsPerComponent: 8, bytesPerRow: 560, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let img = try #require(ctx.makeImage())
    let manager = PinnedWindowManager()
    manager.onOpenInEditor = { _, _ in }
    defer { manager.closeAll() }

    let panel = manager.present(image: img, scale: 1)
    #expect(panel.contentView?.mouseDownCanMoveWindow == true)

    let defaultMenu = try #require(panel.contentView?.menu(for: NSEvent()))
    #expect(!defaultMenu.items.contains(where: { $0.title == "还原 100%" }))
    #expect(!defaultMenu.items.contains(where: { $0.title == "关闭全部" }))
    #expect(defaultMenu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["复制图片", "保存图片…", "标注…", "关闭"])

    var rng = PinnedPropertySplitMix64(seed: 0x91CC_0018)
    for _ in 0..<40 {
        switch rng.nextInt(in: 0...3) {
        case 0: panel.applyScrollZoom(delta: rng.nextDouble(in: -4...4))
        case 1: panel.applyOpacityKey(rng.nextInt(in: 1...9))
        case 2: panel.resetZoom()
        default: panel.resetOpacity()
        }
        #expect(panel.contentView?.mouseDownCanMoveWindow == true)
        let menu = try #require(panel.contentView?.menu(for: NSEvent()))
        let isModified = abs(panel.state.zoom - 1.0) > 0.01 || panel.state.opacity < 0.99
        #expect(menu.items.contains(where: { $0.title == "还原 100%" }) == isModified)
    }

    let second = manager.present(image: img, scale: 1)
    let multiMenu = try #require(second.contentView?.menu(for: NSEvent()))
    #expect(multiMenu.items.contains(where: { $0.title == "关闭全部" }))

    panel.cancelOperation(nil)
    #expect(!panel.isVisible)
}

@Suite(.serialized)
@MainActor
struct PinnedExportPreferencesTests {
    private func makeImage() throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: 160,
            height: 100,
            bitsPerComponent: 8,
            bytesPerRow: 160 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(context.makeImage())
    }

    @Test
    func pinnedSaveUsesInjectedExportPreferences() async throws {
        let panel = PinnedImagePanel(image: try makeImage(), scale: 1)
        defer { panel.close() }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pinned-export-test-\(UUID().uuidString)")
        let expected = PinnedExportPreferences(
            format: .jpeg,
            quality: 0.72,
            filenameTemplate: "Pinned_{width}x{height}",
            directoryURL: directory,
            usesAutoSaveDirectory: true
        )
        panel.exportPreferencesProvider = { expected }

        var received: PinnedExportPreferences?
        panel.saveHandler = { _, _, preferences in
            received = preferences
        }
        panel.saveImage()

        for _ in 0..<100 where received == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let actual = try #require(received)
        #expect(actual.format == .jpeg)
        #expect(abs(actual.quality - 0.72) < 1e-6)
        #expect(actual.filenameTemplate == "Pinned_{width}x{height}")
        #expect(actual.directoryURL == directory)
        #expect(actual.usesAutoSaveDirectory)
    }

    @Test
    func pinnedSaveFailureProvidesVisibleErrorFeedback() async throws {
        let panel = PinnedImagePanel(image: try makeImage(), scale: 1)
        defer { panel.close() }
        panel.saveHandler = { _, _, _ in
            throw ImageOutputError.compositionFailed
        }

        panel.saveImage()
        for _ in 0..<100 where panel.lastActionErrorMessage == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(panel.lastActionErrorMessage?.contains("保存失败") == true)
        #expect(panel.lastActionErrorMessage?.contains("无法合成图像") == true)
        let content = try #require(panel.contentView as? PinnedImageContentView)
        #expect(content.actionFeedbackTitle == "保存失败")
    }
}
