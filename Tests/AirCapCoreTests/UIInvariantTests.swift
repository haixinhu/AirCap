import AppKit
import AnnotationEditorKit
import CoreGraphics
import Foundation
import Testing
@testable import AirCapCore

@MainActor
struct UIInvariantTests {
    private func makeTestImage(width: Int = 640, height: Int = 360) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.94, green: 0.95, blue: 0.97, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    @Test
    func editorToolbarHasNoOverflowAndDistinctTooltips() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let editor = EditorStore(document: AnnotationDocument(image: try makeTestImage(), scale: 1))
        CaptureStore.shared.editor = editor
        CaptureStore.shared.canCopyOrSave = true
        CaptureStore.shared.showMainWindow()

        let win = try #require(NSApp.windows.first(where: { !($0 is NSPanel) }))
        defer { win.close() }

        for width in [940.0, 1080.0] {
            win.setContentSize(NSSize(width: width, height: 560))
            win.layoutIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))

            let tb = try #require(win.toolbar)
            let visible = try #require(tb.visibleItems)
            #expect(tb.items.count == visible.count)

            var tips: [String] = []
            for item in tb.items {
                if item.itemIdentifier == .space || item.itemIdentifier == .flexibleSpace { continue }
                let tip = try #require(item.toolTip)
                #expect(!tip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                tips.append(tip)
            }
            #expect(Set(tips).count == tips.count)
        }
    }

    @Test
    func editorStoreIntelligenceAndModeMutualExclusion() throws {
        let img = try makeTestImage(width: 400, height: 240)
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 1))

        store.setIntelligenceActive(true)
        #expect(store.isIntelligenceActive)
        #expect(store.isLiveTextActive)
        #expect(!store.isTranslationActive)

        store.toggleTranslationInIntelligenceMode()
        #expect(store.isIntelligenceActive)
        #expect(!store.isLiveTextActive)
        #expect(store.isTranslationActive)

        store.toggleTranslationInIntelligenceMode()
        #expect(store.isLiveTextActive)
        #expect(!store.isTranslationActive)

        store.setIntelligenceActive(false)
        #expect(!store.isIntelligenceActive)

        for step in 0..<120 {
            switch step % 7 {
            case 0: store.setIntelligenceActive(true)
            case 1: store.toggleTranslationInIntelligenceMode()
            case 2: store.setIntelligenceActive(false)
            case 3: store.toggleBackdropPanel()
            case 4: store.selectTool(.rectangle)
            case 5: store.selectTool(.text)
            default: store.selectTool(.select)
            }
            let activeModes = (store.isBackdropPanelActive ? 1 : 0)
                + (store.isLiveTextActive ? 1 : 0)
                + (store.isTranslationActive ? 1 : 0)
            #expect(activeModes <= 1)
        }

        store.setIntelligenceActive(true)
        store.rotate()
        #expect(!store.isIntelligenceActive)

        store.setIntelligenceActive(true)
        store.pendingCrop = CGRect(x: 10, y: 10, width: 120, height: 100)
        store.applyCrop()
        #expect(!store.isIntelligenceActive)

        store.replaceBaseImage(img, scale: 1)
        #expect(!store.canUndo && !store.canRedo)
    }

    @Test
    func annotationContextKindCoversAllToolsAndSelectionOverride() {
        let expectations: [(EditorTool, AnnotationContextKind?)] = [
            (.select, nil),
            (.crop, nil),
            (.rectangle, .shape),
            (.ellipse, .shape),
            (.arrow, .shape),
            (.freehand, .shape),
            (.counter, .counter),
            (.text, .text),
            (.blur, .blur),
            (.magnifier, .magnifier),
            (.spotlight, .spotlight)
        ]

        let doc = AnnotationDocument(
            image: {
                let ctx = CGContext(
                    data: nil, width: 200, height: 120, bitsPerComponent: 8, bytesPerRow: 800,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                return ctx.makeImage()!
            }(),
            scale: 1
        )
        let store = EditorStore(document: doc)
        for (tool, expected) in expectations {
            store.selectTool(tool)
            #expect(AnnotationContextKind.resolve(for: store) == expected)
        }

        store.selectTool(.select)
        store.addAnnotation(Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 60, y: 60)))
        #expect(AnnotationContextKind.resolve(for: store) == .blur)
    }

    @Test
    func uiInvariantLinterScriptPasses() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let script = root.appendingPathComponent("Scripts/lint-ui-invariants.sh")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [script.path]
        let pipe = Pipe()
        proc.standardError = pipe
        proc.standardOutput = pipe
        try proc.run()
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "\(out)")
    }

    @Test
    func closingEditorWindowClearsSessionAndSensitiveCaches() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let editor = EditorStore(document: AnnotationDocument(image: try makeTestImage(), scale: 1))
        CaptureStore.shared.editor = editor
        CaptureStore.shared.canCopyOrSave = true
        CaptureStore.shared.detectedBarcodes = []
        CaptureStore.shared.showMainWindow()

        let win = try #require(NSApp.windows.first(where: { !($0 is NSPanel) }))
        win.close()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        #expect(CaptureStore.shared.editor == nil)
        #expect(!CaptureStore.shared.canCopyOrSave)
        #expect(CaptureStore.shared.detectedBarcodes.isEmpty)
    }
}
