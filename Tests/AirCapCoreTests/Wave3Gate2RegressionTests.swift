import AnnotationEditorKit
import AppKit
import Carbon.HIToolbox
import CaptureKitEngine
import Foundation
import SwiftUI
import Testing
@testable import AirCapCore

extension UIInvariantTests {
    @Suite(.serialized)
    @MainActor
    struct Wave3Gate2RegressionTests {
        private final class Gate2KeyPanel: NSPanel {
            override var canBecomeKey: Bool { true }
            override var isKeyWindow: Bool { super.isKeyWindow || isVisible }
        }

        private func makeTestImage(width: Int = 520, height: Int = 360) throws -> CGImage {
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
            ctx.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.97, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return try #require(ctx.makeImage())
        }

        private func makeHostedCanvas(
            width: Int = 520,
            height: Int = 360,
            annotations: [Annotation] = []
        ) throws -> (window: NSWindow, container: NSView, canvas: EditorCanvasView, store: EditorStore) {
            NSApplication.shared.setActivationPolicy(.accessory)
            let img = try makeTestImage(width: width, height: height)
            let store = EditorStore(document: AnnotationDocument(image: img, scale: 1, annotations: annotations))
            store.zoom = 1.0

            let container = NSView(frame: NSRect(x: 0, y: 0, width: CGFloat(width) + 120, height: CGFloat(height) + 120))
            let canvas = EditorCanvasView(frame: NSRect(x: 60, y: 60, width: CGFloat(width), height: CGFloat(height)))
            canvas.store = store
            store.onCommitInlineText = { [weak canvas] in canvas?.commitInlineTextEditing() }
            store.onCancelInlineText = { [weak canvas] in canvas?.cancelInlineTextEditing() }
            store.onUndoInlineText = { [weak canvas] in canvas?.undoInlineTextEditing() ?? false }
            container.addSubview(canvas)

            let window = Gate2KeyPanel(
                contentRect: container.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = container
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            return (window, container, canvas, store)
        }

        private func activeInlineTextField(in canvas: NSView) -> NSTextField? {
            for subview in canvas.subviews {
                if let tf = subview.subviews.compactMap({ $0 as? NSTextField }).first {
                    return tf
                }
            }
            return nil
        }

        // Track 2: AppPreferences rejects invalid shortcuts (no modifiers / shift-only / unknown keyCode) & handles clear
        @Test
        func appPreferencesRejectsInvalidGlobalShortcutsAndAllowsClearing() throws {
            let suiteName = "com.aircap.tests.gate2hotkey.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
            let original = prefs.hotKeys[.captureArea]

            let noMods = HotKeyBinding(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0)
            #expect(prefs.setHotKey(noMods, for: .captureArea) != nil)
            #expect(prefs.hotKeys[.captureArea] == original)

            let shiftOnly = HotKeyBinding(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(shiftKey))
            #expect(prefs.setHotKey(shiftOnly, for: .captureArea) != nil)
            #expect(prefs.hotKeys[.captureArea] == original)

            let invalidKey = HotKeyBinding(keyCode: UInt32(kVK_Return), carbonModifiers: UInt32(cmdKey | optionKey))
            #expect(prefs.setHotKey(invalidKey, for: .captureArea) != nil)
            #expect(prefs.hotKeys[.captureArea] == original)

            // Clearing hotkey removes binding and persists cleanly
            #expect(prefs.setHotKey(nil, for: .captureArea) == nil)
            #expect(prefs.hotKeys[.captureArea] == nil)

            let reloaded = AppPreferences(defaults: defaults, manageSystemServices: false)
            #expect(reloaded.hotKeys[.captureArea] == nil)
        }

        // Track 2 Counterexample: HotKeyManager ignores EventHotKeyID.signature, misfiring .captureArea on foreign signature with id == 1
        @Test
        func hotKeyManagerIgnoresForeignSignatureHotKeyEvents() async throws {
            let manager = HotKeyManager()
            defer { manager.unregisterAll() }

            var captureAreaTriggered = 0
            let keyCode = UInt32(kVK_F11)
            let mods = UInt32(controlKey | optionKey | shiftKey | cmdKey)
            let regStatus = manager.register(action: .captureArea, keyCode: keyCode, modifiers: mods) {
                captureAreaTriggered += 1
            }
            guard regStatus == noErr else { return }

            var event: EventRef?
            let createStatus = CreateEvent(
                nil,
                OSType(kEventClassKeyboard),
                UInt32(kEventHotKeyPressed),
                0,
                EventAttributes(kEventAttributeNone),
                &event
            )
            #expect(createStatus == noErr)
            if let event {
                defer { ReleaseEvent(event) }
                var foreignID = EventHotKeyID(signature: OSType(0x41434443), id: 1)
                let setStatus = SetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    MemoryLayout<EventHotKeyID>.size,
                    &foreignID
                )
                #expect(setStatus == noErr)
                _ = SendEventToEventTarget(event, GetApplicationEventTarget())
                try await Task.sleep(for: .milliseconds(30))
                #expect(captureAreaTriggered == 0, "HotKeyManager misfired .captureArea on foreign signature 0x41434443 with id == 1")
            }
        }

        // Track 3: EditorCanvasView hitTest on selected handle vs unselected overlay vs blank inside/outside, and cancelOperation pendingCrop vs selectedID
        @Test
        func editorCanvasHitTestSelectedHandleUnselectedOverlayAndCancelOperationCropOrder() throws {
            let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 120), isFilled: true)
            let hosted = try makeHostedCanvas(width: 480, height: 320, annotations: [rect])
            defer { hosted.window.close() }

            let canvas = hosted.canvas
            let store = hosted.store
            let overlaySubview = NSView(frame: canvas.bounds)
            canvas.addSubview(overlaySubview)

            store.selectTool(.select)
            store.selectAnnotation(id: nil)

            // When unselected, blank inside-bounds falls through to overlaySubview (LiveText), while annotation interior hits canvas
            let blankSuper = NSPoint(x: 60 + 350, y: 60 + 220)
            #expect(canvas.hitTest(blankSuper) === overlaySubview)

            let rectCenterSuper = NSPoint(x: 60 + 100, y: 60 + (320 - 80))
            #expect(canvas.hitTest(rectCenterSuper) === canvas)

            // When selected, handle point (SE corner: doc (160, 120)) hits canvas
            store.selectAnnotation(id: rect.id)
            let handleSuper = NSPoint(x: 60 + 160, y: 60 + (320 - 120))
            #expect(canvas.hitTest(handleSuper) === canvas)

            // cancelOperation clears pendingCrop cleanly
            store.selectTool(.crop)
            store.pendingCrop = CGRect(x: 20, y: 20, width: 100, height: 100)
            canvas.cancelOperation(nil)
            #expect(store.pendingCrop == nil)
        }

        // Track 3: snapGuideDirtyRect handles negative, large, and zero-length guides
        @Test
        func snapGuideDirtyRectHandlesNegativeLargeAndZeroLengthGuides() throws {
            let zeroV = SnapGuideLine(axis: .vertical, position: -50, start: 100, end: 100, isCanvasCenter: false)
            let zeroH = SnapGuideLine(axis: .horizontal, position: 10_000, start: -200, end: -200, isCanvasCenter: true)
            let reversedV = SnapGuideLine(axis: .vertical, position: 0, start: 500, end: -100, isCanvasCenter: false)

            for g in [zeroV, zeroH, reversedV] {
                let d = EditorCanvasView.snapGuideDirtyRect(for: g)
                #expect(d.width >= 4.0)
                #expect(d.height >= 4.0)
                let base = NSRect(x: 10, y: 10, width: 20, height: 20)
                let combined = try #require(EditorCanvasView.combinedDirtyRect(base, d))
                let minSpan = min(g.start, g.end)
                let maxSpan = max(g.start, g.end)
                if g.axis == .vertical {
                    #expect(combined.contains(NSPoint(x: g.position, y: minSpan)))
                    #expect(combined.contains(NSPoint(x: g.position, y: maxSpan)))
                } else {
                    #expect(combined.contains(NSPoint(x: minSpan, y: g.position)))
                    #expect(combined.contains(NSPoint(x: maxSpan, y: g.position)))
                }
            }
        }

        // Track 3: deleteSelected while editing draft vs existing text, undo while inline text active, childWindows focus retention
        @Test
        func inlineTextDeleteSelectedUndoAndChildWindowFocusRetention() throws {
            let existingText = Annotation(
                kind: .text,
                start: CGPoint(x: 50, y: 60),
                end: CGPoint(x: 180, y: 100),
                color: RGBAColor(red: 0.9, green: 0.2, blue: 0.2),
                text: "KeepMe",
                textSize: 22,
                textBackground: nil
            )
            let hosted = try makeHostedCanvas(width: 500, height: 340, annotations: [existingText])
            defer { hosted.window.close() }
            let canvas = hosted.canvas
            let store = hosted.store

            // 1. Delete while editing a DRAFT text discards draft with ZERO undo push
            let undoBeforeDraftDelete = store.undoCountForTesting
            store.selectTool(.text)
            canvas.performVerificationClick(at: CGPoint(x: 240, y: 160))
            #expect(store.isEditingInlineText)
            #expect(store.document.annotations.count == 2)
            store.deleteSelected()
            #expect(!store.isEditingInlineText)
            #expect(store.document.annotations.count == 1)
            #expect(store.selectedID == nil)
            #expect(store.undoCountForTesting == undoBeforeDraftDelete)

            // 2. Delete while editing an EXISTING text reverts uncommitted changes and pushes 1 clean delete Undo
            let viewPt = NSPoint(x: existingText.bounds.midX, y: canvas.bounds.height - existingText.bounds.midY)
            let winPt = canvas.convert(viewPt, to: nil)
            let dbl = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: hosted.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 2,
                pressure: 1
            ))
            canvas.mouseDown(with: dbl)
            #expect(store.isEditingInlineText)
            let tf1 = try #require(activeInlineTextField(in: canvas))
            store.textSize = 48
            store.applyLiveTextSize()
            if let ed = tf1.currentEditor() { ed.string = "Mutated" }

            let undoBeforeExistingDelete = store.undoCountForTesting
            store.deleteSelected()
            #expect(!store.isEditingInlineText)
            #expect(store.document.annotations.isEmpty)
            #expect(store.undoCountForTesting == undoBeforeExistingDelete + 1)

            // Undo restores ORIGINAL pre-edit annotation ("KeepMe", size 22)
            store.undo()
            #expect(store.document.annotations.count == 1)
            #expect(store.document.annotations[0].text == "KeepMe")
            #expect(abs(store.document.annotations[0].textSize - 22) < 0.01)

            // 3. Undo while inline text active: with no field undo actions, cancels inline edit cleanly
            canvas.mouseDown(with: dbl)
            #expect(store.isEditingInlineText)
            if let ed = activeInlineTextField(in: canvas)?.currentEditor() {
                ed.string = "Uncommitted"
            }
            store.undo()
            #expect(!store.isEditingInlineText)
            #expect(store.document.annotations[0].text == "KeepMe")

            // 4. Undo while inline text active WITH field typing undo action undoes typing without cancelling session
            canvas.mouseDown(with: dbl)
            #expect(store.isEditingInlineText)
            let tf2 = try #require(activeInlineTextField(in: canvas))
            if let tv = tf2.currentEditor() as? NSTextView {
                tv.insertText("Typed", replacementRange: NSRange(location: (tv.string as NSString).length, length: 0))
            }
            store.undo()
            #expect(store.isEditingInlineText)
            canvas.cancelInlineTextEditing()

            // 5. Child window (popover) open prevents controlTextDidEndEditing from committing
            canvas.mouseDown(with: dbl)
            #expect(store.isEditingInlineText)
            let tf3 = try #require(activeInlineTextField(in: canvas))
            let childWin = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            hosted.window.addChildWindow(childWin, ordered: .above)
            tf3.delegate?.controlTextDidEndEditing?(
                Notification(name: NSControl.textDidEndEditingNotification, object: tf3)
            )
            #expect(store.isEditingInlineText)
            hosted.window.removeChildWindow(childWin)
            childWin.close()
            canvas.cancelInlineTextEditing()
        }

        // Track 3: syncLifecycle restores focus to inline text field after hex/childWindow closes
        @Test
        func inlineTextSyncLifecycleRestoresFocusAfterHexFieldEditingEnds() throws {
            let textAnn = Annotation(
                kind: .text,
                start: CGPoint(x: 60, y: 60),
                end: CGPoint(x: 180, y: 100),
                color: RGBAColor(red: 0.9, green: 0.2, blue: 0.2),
                text: "FocusTest",
                textSize: 22
            )
            let hosted = try makeHostedCanvas(width: 480, height: 320, annotations: [textAnn])
            defer { hosted.window.close() }
            let canvas = hosted.canvas
            let store = hosted.store

            let viewPt = NSPoint(x: textAnn.bounds.midX, y: canvas.bounds.height - textAnn.bounds.midY)
            let winPt = canvas.convert(viewPt, to: nil)
            let dbl = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: hosted.window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 2,
                pressure: 1
            ))
            canvas.mouseDown(with: dbl)
            #expect(store.isEditingInlineText)
            let tf = try #require(activeInlineTextField(in: canvas))

            // Simulate hex field stealing focus, then ending hex edit
            store.isEditingHexField = true
            let dummyField = NSTextField(frame: NSRect(x: 0, y: 0, width: 60, height: 20))
            hosted.container.addSubview(dummyField)
            hosted.window.makeFirstResponder(dummyField)
            #expect(store.isEditingInlineText)

            store.isEditingHexField = false
            canvas.syncInlineEditorLifecycle()
            let fr = hosted.window.firstResponder
            #expect(fr === tf || fr === tf.currentEditor())
            canvas.cancelInlineTextEditing()
        }

        // Track 3 Counterexample: AreaSelectionView inline panel missing onUndoInlineText cancels inline text on store.undo()
        @Test
        func inlineFloatingPanelUndoWhileEditingTextPreservesSessionWhenTypingUndoAvailable() throws {
            let img = try makeTestImage(width: 400, height: 300)
            let controller = CaptureSessionController()
            let inline = controller.makeInlineEditorViewForTesting(image: img, scale: 1)
            defer { inline.view.teardownForDealloc() }

            let win = Gate2KeyPanel(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.contentView = inline.view
            win.makeKeyAndOrderFront(nil)
            defer { win.close() }

            inline.editor.selectTool(.text)
            let draft = inline.editor.beginDraftTextAnnotation(at: CGPoint(x: 80, y: 80))
            // Simulate InlineTextSession begin via double-click or direct canvas text click
            inline.view.teardownInlineAnnotation()
            let inline2 = controller.makeInlineEditorViewForTesting(image: img, scale: 1)
            win.contentView = inline2.view
            _ = draft

            inline2.editor.selectTool(.text)
            let downPt = NSPoint(x: 100, y: 150)
            let winPt = inline2.view.convert(downPt, to: nil)
            let ev = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: win.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            inline2.view.mouseDown(with: ev)
            inline2.view.mouseUp(with: ev)
            #expect(inline2.editor.isEditingInlineText)

            let tf = try #require(activeInlineTextField(in: inline2.view))
            let tv = try #require(tf.currentEditor() as? NSTextView)
            tv.insertText("Hello", replacementRange: NSRange(location: 0, length: 0))
            #expect(tv.undoManager?.canUndo == true)

            // Clicking the Undo toolbar button calls editor.undo(): must undo typing, NOT destroy the inline session!
            inline2.editor.undo()
            #expect(inline2.editor.isEditingInlineText, "Inline floating panel editor.undo() cancelled inline text instead of undoing typing")
            inline2.view.teardownForDealloc()
        }

        // Track 3: Arrow nudge >600ms gap, selectTool/undo/redo/commit breaks coalescing
        @Test
        func arrowNudgeCoalescingBreaksOn600msGapUndoRedoCommitAndSelectTool() async throws {
            let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(), scale: 1))
            let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 100, y: 100))
            store.addAnnotation(rect)
            let baseUndo = store.undoCountForTesting

            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            try await Task.sleep(for: .milliseconds(650))
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            #expect(store.undoCountForTesting == baseUndo + 2)

            // selectTool breaks coalescing
            store.selectTool(.select)
            store.selectAnnotation(id: rect.id)
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            #expect(store.undoCountForTesting == baseUndo + 3)

            // undo + redo break coalescing
            store.undo()
            store.redo()
            store.selectAnnotation(id: rect.id)
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            #expect(store.undoCountForTesting == baseUndo + 4)

            // commit (via applyLiveColor) breaks coalescing
            store.color = Color(.sRGB, red: 0.1, green: 0.8, blue: 0.2, opacity: 1)
            store.applyLiveColor()
            store.nudgeSelectedAnnotation(dx: 1, dy: 0)
            #expect(store.undoCountForTesting == baseUndo + 6)
        }

        // Track 3 Counterexample: rotate()/applyCrop()/resetCrop()/toggleBackdropPanel() clear selectedID without restoring presets,
        // causing subsequent selectTool() to overwrite tool presets with the previously selected annotation's style!
        @Test
        func geometryMutationAndModeActivationDoNotLeakSelectedStyleIntoToolPresets() throws {
            let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 500, height: 360), scale: 1))

            // Establish clean standard preset (red, 5.5pt)
            store.selectTool(.rectangle)
            store.color = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
            store.applyLiveColor()
            store.lineWidth = 5.5
            store.applyLiveLineWidth(isEditing: false)

            let greenRect = Annotation(
                kind: .rectangle,
                start: CGPoint(x: 40, y: 40),
                end: CGPoint(x: 120, y: 100),
                color: RGBAColor(red: 0.15, green: 0.78, blue: 0.30),
                lineWidth: 11.0
            )
            store.addAnnotation(greenRect)
            store.selectAnnotation(id: greenRect.id)
            #expect(abs(store.lineWidth - 11.0) < 0.01)

            // Rotating clears selectedID; must restore clean presets instead of leaving green 11pt in store.color/lineWidth
            store.rotate()
            #expect(store.selectedID == nil)
            store.selectTool(.arrow)
            #expect(abs(store.lineWidth - 5.5) < 0.01, "rotate() leaked selected lineWidth \(store.lineWidth) into tool presets")
            #expect(abs(store.rgbaColor().red - 0.941) < 0.02, "rotate() leaked selected color into tool presets")

            // Switching back to rectangle must also preserve clean presets
            store.selectTool(.rectangle)
            #expect(abs(store.lineWidth - 5.5) < 0.01)
            #expect(abs(store.rgbaColor().red - 0.941) < 0.02)
        }

        // Track 4: Multi-display validIntersection handles NaN, infinite, null, zero-width, zero-height, and negative coordinates
        @Test
        func validIntersectionRejectsPathologicalNaNInfiniteNullAndZeroDimensionRects() {
            let negDisplay = CGRect(x: -1920, y: -120, width: 1920, height: 1080)
            let nanRect = CGRect(x: CGFloat.nan, y: 0, width: 200, height: 200)
            let infRect = CGRect(x: CGFloat.infinity, y: 0, width: 200, height: 200)
            let infSizeRect = CGRect(x: -1000, y: 0, width: CGFloat.infinity, height: 200)
            let zeroW = CGRect(x: -1000, y: 100, width: 0, height: 200)
            let zeroH = CGRect(x: -1000, y: 100, width: 200, height: 0)

            #expect(CaptureSessionController.validIntersection(CGRect.null, with: negDisplay) == nil)
            #expect(CaptureSessionController.validIntersection(nanRect, with: negDisplay) == nil)
            #expect(CaptureSessionController.validIntersection(infRect, with: negDisplay) == nil)
            #expect(CaptureSessionController.validIntersection(infSizeRect, with: CGRect.infinite) == nil)
            #expect(CaptureSessionController.validIntersection(zeroW, with: negDisplay) == nil)
            #expect(CaptureSessionController.validIntersection(zeroH, with: negDisplay) == nil)

            let validSpan = CGRect(x: -200, y: -50, width: 400, height: 200)
            let inter = CaptureSessionController.validIntersection(validSpan, with: negDisplay)
            #expect(inter == CGRect(x: -200, y: -50, width: 200, height: 200))
        }
    }
}
