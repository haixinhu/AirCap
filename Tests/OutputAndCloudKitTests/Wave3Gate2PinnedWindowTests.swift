import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit

@Suite(.serialized)
@MainActor
struct Wave3Gate2PinnedWindowTests {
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
    func commandShortcutsAcceptCapsLockNumericPadAndShiftAndToggleLiveTextClearsSelection() async throws {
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

        // LiveText active with selection yields ⌘C, and toggling LiveText off clears selection so ⌘C copies again
        panel.toggleLiveText()
        let content = try #require(panel.contentView as? PinnedImageContentView)
        content.setLiveTextSelectionForTesting(true)
        #expect(panel.isLiveTextActive)
        #expect(content.hasLiveTextSelection)
        #expect(!panel.performKeyEquivalent(with: try makeKeyEvent(char: "c", modifiers: [.command], keyCode: 8, windowNumber: panel.windowNumber)))

        panel.toggleLiveText()
        #expect(!panel.isLiveTextActive)
        #expect(!content.hasLiveTextSelection)
        #expect(panel.performKeyEquivalent(with: try makeKeyEvent(char: "c", modifiers: [.command], keyCode: 8, windowNumber: panel.windowNumber)))
        try await Task.sleep(for: .milliseconds(30))
        #expect(copyCount == 2)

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
            (113, 44, true),
            (114, 43, true),
            (114, 44, false)
        ]

        for item in cases {
            let img = try makeTestImage(width: item.w, height: item.h)
            let panel = PinnedImagePanel(image: img, scale: 1.0, anchorRect: nil, mode: .standard)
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
