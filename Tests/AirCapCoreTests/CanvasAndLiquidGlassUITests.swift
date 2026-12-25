@testable import AirCapCore
import AnnotationEditorKit
import AppKit
import CoreFoundationKit
import CoreGraphics
import Foundation
@testable import IntelligenceOverlayKit
import SwiftUI
import Testing
import TranslationKit

@Suite(.serialized)
@MainActor
struct CanvasAndLiquidGlassUITests {
    private func makeTestImage(width: Int = 320, height: Int = 200) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    @Test
    func canvasNudgeKeyHelperMapsAllArrowsAndShiftSteps() {
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 123, shift: false)?.0 == -1.0)
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 123, shift: false)?.1 == 0.0)
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 124, shift: false)?.0 == 1.0)
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 125, shift: false)?.1 == 1.0)
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 126, shift: false)?.1 == -1.0)

        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 123, shift: true)?.0 == -10.0)
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 124, shift: true)?.0 == 10.0)
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 125, shift: true)?.1 == 10.0)
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 126, shift: true)?.1 == -10.0)

        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 49, shift: false) == nil)
        #expect(CanvasNudgeKeyHelper.nudgeDelta(for: 0, shift: true) == nil)
    }

    @Test
    func translationHoverHelperTracksTransitionsAndCopiesActiveBlock() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        TranslationOverlayRenderer.clearLayoutCache()
        let inspector = TranslationInspectorPanelController()
        defer {
            inspector.hide()
            TranslationOverlayRenderer.clearLayoutCache()
        }

        let imageRect = NSRect(x: 0, y: 0, width: 400, height: 240)
        let block = TranslatedTextBlock(
            sourceText: "Hello World",
            translatedText: "你好，世界",
            normalizedRect: CGRect(x: 0.1, y: 0.4, width: 0.4, height: 0.15),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
        let layout = try #require(TranslationOverlayRenderer.layoutBlocks([block], in: imageRect).first)
        let insidePt = NSPoint(x: layout.cardRect.midX, y: layout.cardRect.midY)
        let outsidePt = NSPoint(x: imageRect.maxX - 4, y: imageRect.maxY - 4)

        let view = NSView(frame: imageRect)
        let window = NSWindow(
            contentRect: imageRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        let enter = TranslationHoverHelper.updateHover(
            at: insidePt,
            blocks: [block],
            imageRect: imageRect,
            in: view,
            inspector: inspector,
            level: .floating,
            currentHoveredID: nil
        )
        #expect(enter.hoveredID == block.id)
        #expect(enter.changed)

        let repeatHover = TranslationHoverHelper.updateHover(
            at: insidePt,
            blocks: [block],
            imageRect: imageRect,
            in: view,
            inspector: inspector,
            level: .floating,
            currentHoveredID: enter.hoveredID
        )
        #expect(repeatHover.hoveredID == block.id)
        #expect(!repeatHover.changed)

        let exit = TranslationHoverHelper.updateHover(
            at: outsidePt,
            blocks: [block],
            imageRect: imageRect,
            in: view,
            inspector: inspector,
            level: .floating,
            currentHoveredID: repeatHover.hoveredID
        )
        #expect(exit.hoveredID == nil)
        #expect(exit.changed)

        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(), scale: 1.0))
        store.translationStore.blocks = [block]
        store.translationStore.showingOriginal = false

        store.isTranslationActive = false
        #expect(!TranslationHoverHelper.handleClickCopy(at: insidePt, store: store, imageRect: imageRect))

        store.isTranslationActive = true
        let prevString = NSPasteboard.general.string(forType: .string)
        defer {
            NSPasteboard.general.clearContents()
            if let prevString {
                NSPasteboard.general.setString(prevString, forType: .string)
            }
        }
        #expect(TranslationHoverHelper.handleClickCopy(at: insidePt, store: store, imageRect: imageRect))
        #expect(NSPasteboard.general.string(forType: .string) == "你好，世界")
    }

    @Test
    func liquidGlassControlsProducePositiveCompactFittingSizes() {
        let stripPresets = [
            LiquidGlassOptionPreset(value: 2.0, style: .dot(6), help: "细"),
            LiquidGlassOptionPreset(value: 4.0, style: .dot(9), help: "中"),
            LiquidGlassOptionPreset(value: 6.0, style: .dot(12), help: "粗")
        ]
        var lineWidth = 4.0
        var sliderValue = 1.0
        var counterValue = 3

        let hosts: [NSHostingView<AnyView>] = [
            NSHostingView(rootView: AnyView(
                LiquidGlassOptionStrip(
                    selection: Binding(get: { lineWidth }, set: { lineWidth = $0 }),
                    presets: stripPresets,
                    tolerance: 0.5,
                    onSelect: {}
                )
            )),
            NSHostingView(rootView: AnyView(
                LiquidGlassCompactSlider(
                    value: Binding(get: { sliderValue }, set: { sliderValue = $0 }),
                    range: 0.25...2.2,
                    symbol: "square.grid.2x2",
                    help: "粒度",
                    readoutText: "40%",
                    onUpdate: { _ in }
                )
            )),
            NSHostingView(rootView: AnyView(
                LiquidGlassCounterStepper(
                    value: Binding(get: { counterValue }, set: { counterValue = $0 }),
                    range: 1...99,
                    onChange: { counterValue = $0 }
                )
            ))
        ]

        for host in hosts {
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            #expect(size.width.isFinite && size.width > 0)
            #expect(size.height.isFinite && size.height > 0 && size.height <= 44)
        }

        let bgHost = NSHostingView(rootView: StudioWorkbenchBackground().frame(width: 120, height: 80))
        bgHost.layoutSubtreeIfNeeded()
        #expect(bgHost.fittingSize.width >= 120)
        #expect(bgHost.fittingSize.height >= 80)
    }

    @Test
    func editorViewLabelsAndEditorWindowControllerLifecycle() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let prefs = AppPreferences.shared
        let prevFormat = prefs.exportFormat
        let prevQuality = prefs.exportQuality
        defer {
            prefs.exportFormat = prevFormat
            prefs.exportQuality = prevQuality
            CaptureStore.shared.editor = nil
        }

        let editor = EditorStore(document: AnnotationDocument(image: try makeTestImage(), scale: 2.0))
        let view = EditorView(store: editor, captureStore: CaptureStore.shared)
        prefs.exportFormat = .png
        #expect(view.saveFormatLabel == "PNG")
        #expect(view.saveHelp.contains("PNG"))

        prefs.exportFormat = .jpeg
        #expect(view.saveFormatLabel == "JPEG")
        #expect(view.saveHelp.contains("JPEG"))

        var closedCount = 0
        weak var weakWindow: NSWindow?
        autoreleasepool {
            let controller = EditorWindowController()
            controller.onWindowWillClose = { closedCount += 1 }
            CaptureStore.shared.editor = editor
            controller.show(store: CaptureStore.shared)

            let win = controller.allNonPanelWindow
            weakWindow = win
            #expect(win != nil)
            #expect(win?.title == "AirCap · 轻截")
            #expect(win?.minSize.width == 940)
            #expect((win?.minSize.height ?? 0) >= 460)

            controller.hide()
            #expect(win?.isVisible == false)
            win?.close()
            #expect(closedCount == 1)
        }
        #expect(weakWindow == nil)
    }
}
