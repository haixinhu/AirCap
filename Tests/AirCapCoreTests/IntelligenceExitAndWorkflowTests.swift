import AppKit
import AnnotationEditorKit
import CaptureKitEngine
import CoreGraphics
import OutputAndCloudKit
import SwiftUI
import Testing
@testable import AirCapCore

private func makeSyntheticImage(width: Int, height: Int) throws -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw CaptureError.missingImage
    }
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let cg = ctx.makeImage() else {
        throw CaptureError.missingImage
    }
    return cg
}

@MainActor
@Suite(.serialized)
struct IntelligenceExitAndWorkflowTests {
    @Test
    func pinnedPanelExitsTranslationAndLiveTextOnEscapeAndCommandW() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let manager = PinnedWindowManager()
        defer { manager.closeAll() }

        let image = try makeSyntheticImage(width: 240, height: 120)
        let escEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))

        let livePanel = manager.present(image: image, scale: 1, mode: .liveText)
        #expect(manager.panelCount == 1)
        #expect(livePanel.isLiveTextActive)
        #expect(livePanel.performKeyEquivalent(with: escEvent))
        #expect(manager.panelCount == 0)

        let transPanel = manager.present(image: image, scale: 1, mode: .translation)
        #expect(manager.panelCount == 1)
        #expect(transPanel.isTranslationActive)
        transPanel.cancelOperation(nil)
        #expect(manager.panelCount == 0)
    }

    @Test
    func pinnedPanelAllowsClosingNarrowSingleLineImagesUnder40ptHeight() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let manager = PinnedWindowManager()
        defer { manager.closeAll() }

        let narrowImage = try makeSyntheticImage(width: 180, height: 24)
        let panel = manager.present(image: narrowImage, scale: 1, mode: .liveText)
        #expect(manager.panelCount == 1)
        panel.cancelOperation(nil)
        #expect(manager.panelCount == 0)
    }

    @Test
    func editorCanvasExitsTranslationOnEscapeAndYieldsCopyOnlyWhenTextSelected() throws {
        let image = try makeSyntheticImage(width: 320, height: 200)
        let store = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        let canvas = EditorCanvasView()
        canvas.frame = NSRect(x: 0, y: 0, width: 320, height: 200)

        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 120))
        store.addAnnotation(rect)
        store.selectAnnotation(id: nil)

        #expect(!store.shouldYieldCopyShortcut)
        store.liveTextSelectedText = "selected snippet"
        #expect(store.shouldYieldCopyShortcut)
        store.liveTextSelectedText = ""
        #expect(!store.shouldYieldCopyShortcut)

        store.setTranslationActive(true)
        #expect(store.isTranslationActive)
        let mirrorCanvas = EditorCanvasView()
        mirrorCanvas.store = store
        mirrorCanvas.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        mirrorCanvas.cancelOperation(nil)
        #expect(!store.isTranslationActive)
        #expect(!store.isLiveTextActive)
    }

    @Test
    func captureQuickOCRCopiesMergedTextSilentlyWithoutOpeningPinnedPanel() async throws {
        let store = CaptureStore.shared
        store.resetOutputHandlersToDefault()
        defer {
            store.resetOutputHandlersToDefault()
            store.pinnedManager.closeAll()
        }

        let sample = try makeSyntheticImage(width: 240, height: 80)
        var copiedText: String?
        var toastMessages: [(String, Bool)] = []

        store.quickRegionHandler = {
            CapturedImage(image: sample, scale: 1, displayID: nil, sourceName: "快速区域", elapsed: nil)
        }
        store.quickOCRHandler = { _ in
            "第一行中文\n第二行中文\n\nHello\nworld"
        }
        store.pasteboardTextCopyHandler = { text in
            copiedText = text
        }
        store.quickToastHandler = { message, isError in
            toastMessages.append((message, isError))
        }

        await store.captureQuickOCR()

        #expect(copiedText == "第一行中文第二行中文\n\nHello world")
        #expect(store.pinnedCount == 0)
        #expect(!store.isCapturing)
        #expect(toastMessages.count == 1)
        #expect(toastMessages.first?.1 == false)
    }

    @Test
    func iPhoneColorGridPaletteHasComplete10x12ValidSRGBMatrix() {
        #expect(IPhoneColorGridPalette.rows.count == 10)
        for row in IPhoneColorGridPalette.rows {
            #expect(row.count == 12)
            for swatch in row {
                let srgb = NSColor(swatch).usingColorSpace(.sRGB)
                #expect(srgb != nil)
                if let srgb {
                    #expect(srgb.redComponent >= 0 && srgb.redComponent <= 1)
                    #expect(srgb.greenComponent >= 0 && srgb.greenComponent <= 1)
                    #expect(srgb.blueComponent >= 0 && srgb.blueComponent <= 1)
                }
            }
        }
    }
}
