import AppKit
import AnnotationEditorKit
import CaptureKitEngine
import Carbon.HIToolbox
import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageIO
import ImageProcessingKit
import os
@testable import IntelligenceOverlayKit
@testable import OutputAndCloudKit
import SwiftUI
import Testing
@testable import TranslationKit
@testable import VisionIntelKit
@testable import AirCapCore

@Suite(.serialized)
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
        store.inspectorState.pendingCrop = CGRect(x: 10, y: 10, width: 120, height: 100)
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
        CaptureStore.shared.showMainWindow()

        let win = try #require(NSApp.windows.first(where: { !($0 is NSPanel) }))
        win.close()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        #expect(CaptureStore.shared.editor == nil)
        #expect(!CaptureStore.shared.canCopyOrSave)
    }

    @Test
    func scrollingHUDStateMachineAndPlacementGeometry() {
        let model = ScrollingHUDModel()
        #expect(model.phase == .idle)
        #expect(model.statusBadgeText == "准备中")
        #expect(!model.hasExtendedContent)
        #expect(!model.canComplete)

        model.phase = .preparing
        #expect(model.statusBadgeText == "准备中")
        #expect(!model.isWarning)

        let initProg = ScrollingStitchProgress(
            status: .initialized, totalHeight: 800, width: 600, confidence: 1.0,
            stripCount: 1, safeBand: 0...799, spilledToDisk: false, isPaused: false
        )
        model.applyProgress(initProg, thumbnailImage: nil)
        #expect(model.phase == .capturing)
        #expect(model.statusBadgeText == "拼接中")
        #expect(!model.isWarning)
        #expect(model.canComplete)
        #expect(!model.hasExtendedContent)

        let stationaryProg = ScrollingStitchProgress(
            status: .stationary, totalHeight: 800, width: 600, confidence: 1.0,
            stripCount: 1, safeBand: 0...799, spilledToDisk: false, isPaused: false
        )
        model.applyProgress(stationaryProg, thumbnailImage: nil)
        #expect(!model.hasExtendedContent)

        let appendedProg = ScrollingStitchProgress(
            status: .appended(deltaY: 200, confidence: 0.96, totalHeight: 1000),
            totalHeight: 1000, width: 600, confidence: 0.96,
            stripCount: 2, safeBand: 0...799, spilledToDisk: false, isPaused: false
        )
        model.applyProgress(appendedProg, thumbnailImage: nil)
        #expect(model.phase == .capturing)
        #expect(model.confidencePercent == 96)
        #expect(model.hasExtendedContent)

        let prependedModel = ScrollingHUDModel()
        prependedModel.applyProgress(initProg, thumbnailImage: nil)
        #expect(!prependedModel.hasExtendedContent)
        prependedModel.applyProgress(ScrollingStitchProgress(
            status: .prepended(deltaY: 160, confidence: 0.95, totalHeight: 960),
            totalHeight: 960, width: 600, confidence: 0.95,
            stripCount: 2, safeBand: 0...799, spilledToDisk: false, isPaused: false
        ), thumbnailImage: nil)
        #expect(prependedModel.hasExtendedContent)

        let inRangeProg = ScrollingStitchProgress(
            status: .inCapturedRange(viewportY: 120, confidence: 0.95),
            totalHeight: 1000, width: 600, confidence: 0.95,
            stripCount: 2, safeBand: 0...799, spilledToDisk: false, isPaused: false, viewportY: 120
        )
        model.applyProgress(inRangeProg, thumbnailImage: nil)
        #expect(model.phase == .inCapturedRange)
        #expect(model.statusBadgeText == "已覆盖")
        #expect(!model.isWarning)

        let recoveringProg = ScrollingStitchProgress(
            status: .recovering(confidence: 0.55, missCount: 1), totalHeight: 1000, width: 600, confidence: 0.96,
            stripCount: 2, safeBand: 0...799, spilledToDisk: false, isPaused: false
        )
        model.applyProgress(recoveringProg, thumbnailImage: nil)
        #expect(model.phase == .recovering)
        #expect(model.statusBadgeText == "对齐中")
        #expect(!model.isWarning)

        let tooFastProg = ScrollingStitchProgress(
            status: .tooFast(confidence: 0.42), totalHeight: 1000, width: 600, confidence: 0.42,
            stripCount: 2, safeBand: 0...799, spilledToDisk: false, isPaused: true
        )
        model.applyProgress(tooFastProg, thumbnailImage: nil)
        #expect(model.phase == .pausedTooFast)
        #expect(model.statusBadgeText == "请放慢")
        #expect(model.isWarning)
        #expect(model.statusHint.contains("缓慢滚动"))

        let rollbackProg = ScrollingStitchProgress(
            status: .rolledBack(deltaY: -60), totalHeight: 1000, width: 600, confidence: 0.94,
            stripCount: 2, safeBand: 0...799, spilledToDisk: false, isPaused: true
        )
        model.applyProgress(rollbackProg, thumbnailImage: nil)
        #expect(model.phase == .pausedRollback)
        #expect(model.statusBadgeText == "已回滚")
        #expect(model.isWarning)
        #expect(model.statusHint.contains("回滚"))

        model.applyProgress(appendedProg, thumbnailImage: nil)
        #expect(model.phase == .capturing)
        #expect(!model.isWarning)

        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let hudSize = NSSize(width: 212, height: 480)
        let rightFrame = ScrollingCaptureCoordinator.hudFrame(
            forSelection: NSRect(x: 100, y: 200, width: 400, height: 500),
            hudSize: hudSize,
            inVisibleFrame: visible
        )
        #expect(rightFrame.minX > 500)
        #expect(visible.contains(rightFrame))

        let flippedLeft = ScrollingCaptureCoordinator.hudFrame(
            forSelection: NSRect(x: 1000, y: 200, width: 400, height: 500),
            hudSize: hudSize,
            inVisibleFrame: visible
        )
        #expect(flippedLeft.maxX < 1000)
        #expect(visible.contains(flippedLeft))
    }

    @Test
    func counterPresetNextValueAndEditSelectedAreDecoupled() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(), scale: 1))
        store.selectTool(.counter)
        store.updateSelectedCounterNumber(5)
        let c5 = store.addCounter(at: CGPoint(x: 40, y: 40))
        #expect(c5.payload == .counter(number: 5, customDiameter: nil))
        #expect(store.inspectorState.selectedID == nil)
        #expect(store.inspectorState.nextCounterValue == 6)

        // Adjusting stepper while no counter is selected sets NEXT counter without modifying c5
        store.updateSelectedCounterNumber(3)
        #expect(store.document.annotations.first(where: { $0.id == c5.id })?.payload == .counter(number: 5, customDiameter: nil))
        let c3 = store.addCounter(at: CGPoint(x: 100, y: 40))
        #expect(c3.payload == .counter(number: 3, customDiameter: nil))
        #expect(store.inspectorState.nextCounterValue == 4)

        // Selecting an existing counter edits that counter and restores pending next value on deselect
        store.selectAnnotation(id: c5.id)
        #expect(store.inspectorState.nextCounterValue == 5)
        store.updateSelectedCounterNumber(8)
        #expect(store.document.annotations.first(where: { $0.id == c5.id })?.payload == .counter(number: 8, customDiameter: nil))

        store.selectAnnotation(id: nil)
        #expect(store.inspectorState.nextCounterValue == 4)
    }

    @Test
    func tallImageUsesFitWidthAutoZoomAndDisablesBackdrop() throws {
        let tallImage = try makeTestImage(width: 800, height: 18_000)
        let store = EditorStore(document: AnnotationDocument(image: tallImage, scale: 2.0))
        #expect(store.isTallImage)
        #expect(store.viewportState.zoom >= 0.8 && store.viewportState.zoom <= 1.0)
        store.toggleBackdropPanel()
        #expect(!store.isBackdropPanelActive)
        #expect(store.document.backdrop == nil)
    }

    @Test
    func magnifierAndSpotlightShapePresetsAreDecoupledFromUnselectedAnnotations() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 400, height: 300), scale: 1))

        // 1. Magnifier: toggling shape with no selection updates preset without mutating existing magnifiers
        store.selectTool(.magnifier)
        let m1 = Annotation(kind: .magnifier, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 80, y: 80), effectShape: store.inspectorState.magnifierShape)
        store.addAnnotation(m1)
        #expect(m1.payload == .magnifier(magnification: 2.0, shape: .oval))

        store.selectAnnotation(id: nil)
        store.inspectorState.magnifierShape = .roundedRect
        store.applyLiveMagnifierShape()
        #expect(store.document.annotations.first(where: { $0.id == m1.id })?.payload == .magnifier(magnification: 2.0, shape: .oval))

        let m2 = Annotation(kind: .magnifier, start: CGPoint(x: 100, y: 20), end: CGPoint(x: 160, y: 80), effectShape: store.inspectorState.magnifierShape)
        store.addAnnotation(m2)
        #expect(m2.payload == .magnifier(magnification: 2.0, shape: .roundedRect))

        // Selecting m1 syncs bar to .oval, deselecting restores preset .roundedRect
        store.selectAnnotation(id: m1.id)
        #expect(store.inspectorState.magnifierShape == .oval)
        store.selectAnnotation(id: nil)
        #expect(store.inspectorState.magnifierShape == .roundedRect)

        // Selecting m1 and toggling edits m1
        store.selectAnnotation(id: m1.id)
        store.inspectorState.magnifierShape = .roundedRect
        store.applyLiveMagnifierShape()
        #expect(store.document.annotations.first(where: { $0.id == m1.id })?.payload == .magnifier(magnification: 2.0, shape: .roundedRect))

        // 2. Spotlight: toggling shape with no selection updates preset without mutating existing spotlights
        store.selectTool(.spotlight)
        let s1 = Annotation(kind: .spotlight, start: CGPoint(x: 20, y: 120), end: CGPoint(x: 100, y: 180), effectShape: store.inspectorState.spotlightShape)
        store.addAnnotation(s1)
        #expect(s1.payload == .spotlight(dimOpacity: 0.55, shape: .roundedRect))

        store.selectAnnotation(id: nil)
        store.inspectorState.spotlightShape = .oval
        store.applyLiveSpotlightShape()
        #expect(store.document.annotations.first(where: { $0.id == s1.id })?.payload == .spotlight(dimOpacity: 0.55, shape: .roundedRect))

        let s2 = Annotation(kind: .spotlight, start: CGPoint(x: 120, y: 120), end: CGPoint(x: 200, y: 180), effectShape: store.inspectorState.spotlightShape)
        store.addAnnotation(s2)
        #expect(s2.payload == .spotlight(dimOpacity: 0.55, shape: .oval))

        store.selectAnnotation(id: s1.id)
        #expect(store.inspectorState.spotlightShape == .roundedRect)
        store.selectAnnotation(id: nil)
        #expect(store.inspectorState.spotlightShape == .oval)

        store.selectAnnotation(id: s1.id)
        store.inspectorState.spotlightShape = .oval
        store.applyLiveSpotlightShape()
        #expect(store.document.annotations.first(where: { $0.id == s1.id })?.payload == .spotlight(dimOpacity: 0.55, shape: .oval))

        // 3. Unselected blur style / magnifier slider do not mutate existing annotations
        let blur = Annotation(kind: .blur, start: CGPoint(x: 220, y: 20), end: CGPoint(x: 280, y: 80), blurStyle: .cleanMatte)
        store.addAnnotation(blur)
        store.selectTool(.blur)
        #expect(store.inspectorState.selectedID == nil)
        store.inspectorState.blurStyle = .syntheticMosaic
        store.applyLiveBlurStyle()
        #expect(store.document.annotations.first(where: { $0.id == blur.id })?.payload == blur.payload)

        store.selectTool(.magnifier)
        #expect(store.inspectorState.selectedID == nil)
        store.inspectorState.magnification = 3.5
        store.applyLiveMagnification(isEditing: false)
        #expect(store.document.annotations.first(where: { $0.id == m1.id })?.payload == .magnifier(magnification: 2.0, shape: .roundedRect))

        // 4. Practical Backdrop padding range bounds
        let smallRange = BackdropPalette.paddingRange(for: CGSize(width: 160, height: 120))
        let medRange = BackdropPalette.paddingRange(for: CGSize(width: 400, height: 300))
        let largeRange = BackdropPalette.paddingRange(for: CGSize(width: 1200, height: 750))
        #expect(smallRange.lowerBound >= 4 && smallRange.upperBound <= 32)
        #expect(medRange.lowerBound >= 4 && medRange.lowerBound <= 8 && medRange.upperBound <= 48)
        #expect(largeRange.lowerBound == 8 && largeRange.upperBound == 72)
    }

    @Test
    func drawingToolClickSelectsForegroundBorderWithoutHijackingBackgroundOrInterior() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 400, height: 300), scale: 1))
        let blur = Annotation(kind: .blur, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 320, y: 220))
        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 80, y: 80), end: CGPoint(x: 200, y: 180), lineWidth: 4)
        store.addAnnotation(blur)
        store.addAnnotation(rect)
        store.selectAnnotation(id: nil)

        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )

        // 1. Clicking rectangle border while in .rectangle tool selects the rectangle directly
        store.selectTool(.rectangle)
        engine.begin(at: CGPoint(x: 80, y: 130), in: store, onStartDraftText: { _ in })
        #expect(store.inspectorState.selectedID == rect.id)
        #expect(!engine.creating)
        engine.reset()

        // 2. Clicking hollow rectangle interior over blur starts a new rectangle (does NOT hijack blur or rect)
        store.selectAnnotation(id: nil)
        let beforeCount = store.document.annotations.count
        engine.begin(at: CGPoint(x: 140, y: 130), in: store, onStartDraftText: { _ in })
        #expect(engine.creating)
        #expect(store.document.annotations.count == beforeCount + 1)
        engine.reset()
    }

    @Test
    func shapeFillPresetIsDecoupledAndFilledShapeHitsInterior() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 400, height: 300), scale: 1))
        store.selectTool(.arrow)
        #expect(!store.isFillableShapeContext)
        store.selectTool(.rectangle)
        #expect(store.isFillableShapeContext)

        let hollow = Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 120, y: 100), isFilled: false)
        store.addAnnotation(hollow)
        #expect(!hollow.hitTest(CGPoint(x: 70, y: 60)))

        store.selectAnnotation(id: nil)
        store.inspectorState.shapeFillEnabled = true
        store.applyLiveShapeFill()
        #expect(store.document.annotations.first(where: { $0.id == hollow.id })?.payload == .rectangle(isFilled: false))

        let filled = Annotation(kind: .ellipse, start: CGPoint(x: 150, y: 20), end: CGPoint(x: 250, y: 100), isFilled: store.inspectorState.shapeFillEnabled)
        store.addAnnotation(filled)
        #expect(filled.payload == .ellipse(isFilled: true))
        #expect(filled.hitTest(CGPoint(x: 200, y: 60)))

        store.selectAnnotation(id: hollow.id)
        #expect(!store.inspectorState.shapeFillEnabled)
        store.selectAnnotation(id: nil)
        #expect(store.inspectorState.shapeFillEnabled)

        store.selectAnnotation(id: hollow.id)
        store.inspectorState.shapeFillEnabled = true
        store.applyLiveShapeFill()
        #expect(store.document.annotations.first(where: { $0.id == hollow.id })?.payload == .rectangle(isFilled: true))
    }

    @Test
    func annotationDuplicateOptionCloneAndKeyboardNudgeSupportUndo() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 500, height: 400), scale: 1))
        store.selectTool(.counter)
        let c1 = store.addCounter(at: CGPoint(x: 60, y: 60))
        #expect(c1.payload == .counter(number: 1, customDiameter: nil))

        // Duplicate selected counter (⌘D) -> increments counter number, offsets (+16,+16), selects copy, supports Undo
        store.selectAnnotation(id: c1.id)
        let c2 = try #require(store.duplicateSelectedAnnotation())
        #expect(c2.id != c1.id)
        #expect(c2.payload == .counter(number: 2, customDiameter: nil))
        #expect(abs(c2.bounds.minX - (c1.bounds.minX + 16)) < 1e-6)
        #expect(store.inspectorState.selectedID == c2.id)

        store.undo()
        #expect(store.document.annotations.count == 1)
        #expect(store.document.annotations.first?.id == c1.id)

        // Keyboard nudge (1pt & Shift 10pt) + Undo
        store.selectAnnotation(id: c1.id)
        store.nudgeSelectedAnnotation(dx: 1, dy: 0)
        #expect(abs((store.document.annotations.first?.bounds.minX ?? 0) - (c1.bounds.minX + 1)) < 1e-6)
        store.nudgeSelectedAnnotation(dx: -10, dy: 10)
        #expect(abs((store.document.annotations.first?.bounds.minX ?? 0) - (c1.bounds.minX - 9)) < 1e-6)
        store.undo()
        #expect(abs((store.document.annotations.first?.bounds.minX ?? 0) - (c1.bounds.minX + 1)) < 1e-6)

        // Option + drag cloning via CanvasInteractionEngine
        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 150, y: 100), end: CGPoint(x: 230, y: 160))
        store.addAnnotation(rect)
        store.selectTool(.select)
        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 400 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 400 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        let countBeforeClone = store.document.annotations.count
        engine.begin(at: CGPoint(x: 170, y: 100), in: store, optionClone: true) { _ in }
        engine.update(to: CGPoint(x: 230, y: 150), square: false, bypassSnap: true, in: store)
        engine.finish(in: store, isInlineTextActive: false)

        #expect(store.document.annotations.count == countBeforeClone + 1)
        #expect(store.document.annotations.first(where: { $0.id == rect.id })?.start == CGPoint(x: 150, y: 100))
        let clonedRect = try #require(store.document.annotations.last)
        #expect(clonedRect.id != rect.id)
        #expect(abs(clonedRect.start.x - 210) < 1e-6 && abs(clonedRect.start.y - 150) < 1e-6)

        store.undo()
        #expect(store.document.annotations.count == countBeforeClone)
    }

    @Test
    func preferencesPersistDetectHotKeyConflictsAndResetDefaults() throws {
        let suiteName = "com.aircap.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(!prefs.showQuickOCRToast)
        prefs.hideDockIcon = true
        prefs.showQuickOCRToast = true
        prefs.exportFormat = .jpeg
        prefs.exportQuality = 0.72
        prefs.autoSaveEnabled = true
        prefs.filenameTemplate = "Snap_{width}x{height}"

        // Rejects shortcut without modifiers
        let noModErr = prefs.setHotKey(HotKeyBinding(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0), for: .captureFullScreen)
        #expect(noModErr != nil)

        // Rejects shortcut conflicting with .captureArea (⌃⌥⌘P)
        let dupBinding = try #require(prefs.hotKeys[.captureArea])
        let conflictErr = prefs.setHotKey(dupBinding, for: .captureFullScreen)
        #expect(conflictErr != nil)

        // Accepts valid non-conflicting shortcut
        let validBinding = HotKeyBinding(keyCode: UInt32(kVK_ANSI_F), carbonModifiers: UInt32(controlKey | optionKey | cmdKey))
        #expect(prefs.setHotKey(validBinding, for: .captureFullScreen) == nil)
        #expect(validBinding.displayString == "⌃⌥⌘F")

        // Persistence round-trip across fresh instance
        let reloaded = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(reloaded.hideDockIcon)
        #expect(reloaded.showQuickOCRToast)
        #expect(reloaded.exportFormat == .jpeg)
        #expect(abs(reloaded.exportQuality - 0.72) < 1e-6)
        #expect(reloaded.autoSaveEnabled)
        #expect(reloaded.filenameTemplate == "Snap_{width}x{height}")
        #expect(reloaded.hotKeys[.captureFullScreen] == validBinding)

        reloaded.resetHotKeysToDefaults()
        #expect(reloaded.hotKeys[.captureFullScreen] == nil)
        #expect(reloaded.hotKeys[.captureArea]?.displayString == "⌃⌥⌘P")
    }

    @Test
    func counterDeletionAutoCompactsContiguousSequenceAndUndoesAtomically() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 500, height: 400), scale: 1))
        store.selectTool(.counter)
        let c1 = store.addCounter(at: CGPoint(x: 60, y: 60))
        let c2 = store.addCounter(at: CGPoint(x: 120, y: 60))
        let c3 = store.addCounter(at: CGPoint(x: 180, y: 60))
        let c4 = store.addCounter(at: CGPoint(x: 240, y: 60))
        #expect([c1, c2, c3, c4].compactMap { if case .counter(let number, _) = $0.payload { number } else { nil } } == [1, 2, 3, 4])

        store.selectAnnotation(id: c2.id)
        store.deleteSelected()
        let compacted = store.document.annotations.compactMap { if case .counter(let number, _) = $0.payload { number } else { nil } }
        #expect(compacted == [1, 2, 3])
        #expect(store.inspectorState.nextCounterValue == 4)

        // Single ⌘Z restores deleted counter AND original sequence [1, 2, 3, 4]
        store.undo()
        let restored = store.document.annotations.compactMap { if case .counter(let number, _) = $0.payload { number } else { nil } }
        #expect(restored == [1, 2, 3, 4])

        // Non-contiguous manual numbers are preserved when deleting one
        let gapStore = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 500, height: 400), scale: 1))
        let g1 = Annotation(kind: .counter, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 72, y: 72), counterNumber: 1)
        let g5 = Annotation(kind: .counter, start: CGPoint(x: 100, y: 40), end: CGPoint(x: 132, y: 72), counterNumber: 5)
        let g9 = Annotation(kind: .counter, start: CGPoint(x: 160, y: 40), end: CGPoint(x: 192, y: 72), counterNumber: 9)
        gapStore.addAnnotation(g1)
        gapStore.addAnnotation(g5)
        gapStore.addAnnotation(g9)
        gapStore.selectAnnotation(id: g5.id)
        gapStore.deleteSelected()
        let nonContiguous = gapStore.document.annotations.compactMap { if case .counter(let number, _) = $0.payload { number } else { nil } }
        #expect(nonContiguous == [1, 9])
    }

    @Test
    func preferencesExportPresetsNamingPresetsDefaultScrollingHotKeyAndNativeSettings() throws {
        let suiteName = "com.aircap.tests.presets.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(HotKeyAction.configurableActions.count == 6)
        #expect(HotKeyAction.quickOCR.displayTitle == "截图识字")
        #expect(HotKeyAction.quickTranslate.displayTitle == "截图翻译")
        #expect(prefs.hotKeys[.captureArea]?.displayString == "⌃⌥⌘P")
        #expect(prefs.hotKeys[.quickOCR]?.displayString == "⌃⌥⌘O")
        #expect(prefs.hotKeys[.quickTranslate]?.displayString == "⌃⌥⌘T")
        #expect(prefs.hotKeys[.captureScrolling]?.displayString == "⌃⌥⌘L")
        #expect(prefs.filenameTemplate == "截图 {date} {time}")
        #expect(prefs.filenameNamingPreset == .dateTime)

        HDRPolicy.withOverrides([HDRPolicy.pipelineKey: false]) {
            #expect(ImageExportFormat.allCases == [.png, .jpeg])

            for rawDisabled in ["webp", "heic"] {
                let disabledSuite = "com.aircap.tests.disabled-hdr.\(UUID().uuidString)"
                guard let disabledDefaults = UserDefaults(suiteName: disabledSuite) else {
                    Issue.record("Failed to create UserDefaults suite \(disabledSuite)")
                    continue
                }
                disabledDefaults.set(rawDisabled, forKey: "aircap.pref.exportFormat")
                let migrated = AppPreferences(defaults: disabledDefaults, manageSystemServices: false)
                #expect(migrated.exportFormat == .jpeg)
                #expect(abs(migrated.exportQuality - 0.88) < 1e-6)
                disabledDefaults.removePersistentDomain(forName: disabledSuite)
            }
        }

        HDRPolicy.withOverrides([HDRPolicy.pipelineKey: true]) {
            #expect(ImageExportFormat.allCases == [.png, .jpeg, .heic])
        }

        prefs.exportFormat = .jpeg
        #expect(prefs.exportFormat == .jpeg)
        #expect(abs(prefs.exportQuality - 0.88) < 1e-6)

        prefs.exportFormat = .png
        #expect(prefs.exportFormat == .png)
        #expect(abs(prefs.exportQuality - 1.0) < 1e-6)

        prefs.filenameTemplate = FilenameNamingPreset.dateTimeDimensions.template ?? ""
        #expect(prefs.filenameNamingPreset == .dateTimeDimensions)
        prefs.filenameTemplate = "Custom_{width}"
        #expect(prefs.filenameNamingPreset == .custom)

        let standardDefaults = UserDefaults.standard
        let key = AirCapSettingsView.currentTabStorageKey
        let previousTab = standardDefaults.object(forKey: key)
        defer {
            if let previousTab {
                standardDefaults.set(previousTab, forKey: key)
            } else {
                standardDefaults.removeObject(forKey: key)
            }
        }
        let settings = AirCapSettingsView(preferences: prefs)
        settings.currentTab = .hotKeys
        #expect(standardDefaults.string(forKey: key) == PreferencesTab.hotKeys.rawValue)
        settings.currentTab = .captureAndExport
        #expect(standardDefaults.string(forKey: key) == PreferencesTab.captureAndExport.rawValue)
        settings.currentTab = .general
        #expect(standardDefaults.string(forKey: key) == PreferencesTab.general.rawValue)
        #expect(PreferencesTab.allCases.count == 3)
    }

    @Test
    func dockIconManagerPersistsAndResolvesWithoutKVO() {
        let manager = DockIconManager.shared
        let original = manager.selectedStyle
        defer { manager.apply(original) }

        #expect(DockIconManager.resolvedIconName(for: .automatic, isDarkAppearance: false) == "AppIcon")
        #expect(DockIconManager.resolvedIconName(for: .automatic, isDarkAppearance: true) == "AppIconDark")
        #expect(DockIconManager.resolvedIconName(for: .light, isDarkAppearance: true) == "AppIcon")
        #expect(DockIconManager.resolvedIconName(for: .dark, isDarkAppearance: false) == "AppIconDark")

        manager.apply(.dark)
        #expect(UserDefaults.standard.string(forKey: DockIconManager.storageKey) == DockIconStyle.dark.rawValue)
        manager.apply(.light)
        #expect(UserDefaults.standard.string(forKey: DockIconManager.storageKey) == DockIconStyle.light.rawValue)
        manager.restore()
        #expect(manager.selectedStyle == .light)
    }

    @Test
    func hotKeyBindingBuildsNativeSwiftUIKeyboardShortcut() throws {
        let areaShortcut = try #require(AppPreferences.defaultHotKeys[.captureArea]?.swiftUIKeyboardShortcut)
        #expect(areaShortcut.key == "p")
        #expect(areaShortcut.modifiers == [.control, .option, .command])

        let scrollShortcut = try #require(AppPreferences.defaultHotKeys[.captureScrolling]?.swiftUIKeyboardShortcut)
        #expect(scrollShortcut.key == "l")
        #expect(scrollShortcut.modifiers == [.control, .option, .command])
    }

    @Test
    func canvasDragDirtyRectUnitesOldAndNewGeometry() {
        let old = NSRect(x: 20, y: 30, width: 40, height: 50)
        let new = NSRect(x: 60, y: 10, width: 30, height: 40)
        #expect(EditorCanvasView.combinedDirtyRect(old, new) == NSUnionRect(old, new))
        #expect(EditorCanvasView.combinedDirtyRect(old, nil) == old)
        #expect(EditorCanvasView.combinedDirtyRect(nil, new) == new)
        #expect(EditorCanvasView.combinedDirtyRect(nil, nil) == nil)
    }

    @Test
    func delayedCaptureHudPlacesOutsideSelectionAndCentersForFullScreen() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let hudSize = NSSize(width: 190, height: 52)

        // Centered when selection is nil (full screen)
        let fullOrigin = DelayedCaptureCoordinator.hudOrigin(hudSize: hudSize, selectionRect: nil, visibleFrame: visible)
        #expect(abs(fullOrigin.x - (visible.midX - hudSize.width / 2)) < 1e-6)
        #expect(abs(fullOrigin.y - (visible.midY - hudSize.height / 2)) < 1e-6)

        // Placed above selection when space exists above
        let midSel = NSRect(x: 300, y: 200, width: 400, height: 300)
        let aboveOrigin = DelayedCaptureCoordinator.hudOrigin(hudSize: hudSize, selectionRect: midSel, visibleFrame: visible)
        #expect(aboveOrigin.y >= midSel.maxY)

        // Falls back below selection when selection is near top edge
        let topSel = NSRect(x: 300, y: 650, width: 400, height: 230)
        let belowOrigin = DelayedCaptureCoordinator.hudOrigin(hudSize: hudSize, selectionRect: topSel, visibleFrame: visible)
        #expect(belowOrigin.y + hudSize.height <= topSel.minY)
    }

    @Test
    func editorStoreResetCropIsAtomicAndUndoable() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 400, height: 300), scale: 1))
        #expect(!store.canResetCrop)

        store.inspectorState.pendingCrop = CGRect(x: 50, y: 40, width: 200, height: 150)
        store.applyCrop()
        #expect(store.canResetCrop)
        #expect(store.document.baseCanvasSize == CGSize(width: 200, height: 150))

        store.resetCrop()
        #expect(!store.canResetCrop)
        #expect(store.document.baseCanvasSize == CGSize(width: 400, height: 300))

        store.undo()
        #expect(store.canResetCrop)
        #expect(store.document.baseCanvasSize == CGSize(width: 200, height: 150))
    }

    @Test
    func freehandDwellSnapsStraightLineOnlyWithTwoStepUndo() async throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 400, height: 300), scale: 1))
        store.selectTool(.freehand)
        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        engine.dwellDelay = .milliseconds(25)

        // 1. Near-horizontal straight line dwell -> snaps to crisp 2-point horizontal line -> 1st undo reverts to raw points -> 2nd undo removes
        engine.begin(at: CGPoint(x: 40, y: 100), in: store) { _ in }
        for step in 1...12 {
            let t = Double(step) / 12.0
            engine.update(to: CGPoint(x: 40 + 180 * t, y: 100 + 3 * t), square: false, in: store)
        }
        try await Task.sleep(for: .milliseconds(80))
        engine.finish(in: store, isInlineTextActive: false)

        #expect(store.document.annotations.count == 1)
        let snappedLine = try #require(store.document.annotations.first)
        #expect(snappedLine.kind == .freehand)
        guard case .freehand(let snappedPoints, let snappedStyle, _) = snappedLine.payload else {
            Issue.record("Expected freehand payload")
            return
        }
        #expect(snappedStyle == .crispPolyline)
        #expect(snappedPoints.count == 2)
        #expect(abs(snappedPoints[0].y - snappedPoints[1].y) < 1e-6)

        store.undo()
        #expect(store.document.annotations.count == 1)
        guard case .freehand(let rawPoints, let rawStyle, _) = store.document.annotations[0].payload else {
            Issue.record("Expected freehand payload")
            return
        }
        #expect(rawStyle == .smooth)
        #expect(rawPoints.count > 2)

        store.undo()
        #expect(store.document.annotations.isEmpty)

        // 2. Circle stroke no longer hijacks freehand into .ellipse
        let circlePts = (0...40).map { idx -> CGPoint in
            let theta = (Double(idx) / 40.0) * 2.0 * Double.pi
            return CGPoint(x: 150 + cos(theta) * 45, y: 150 + sin(theta) * 44)
        }
        engine.begin(at: circlePts[0], in: store) { _ in }
        for pt in circlePts.dropFirst() {
            engine.update(to: pt, square: false, in: store)
        }
        try await Task.sleep(for: .milliseconds(80))
        engine.finish(in: store, isInlineTextActive: false)
        #expect(store.document.annotations.count == 1)
        #expect(store.document.annotations[0].kind == .freehand)
        guard case .freehand(_, let circleStyle, _) = store.document.annotations[0].payload else {
            Issue.record("Expected freehand payload")
            return
        }
        #expect(circleStyle == .smooth)
    }

    @Test
    func freehandToolSupportsDirectSelectionMoveAndResizeWithoutSwitchingToSelect() async throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 400, height: 300), scale: 1))
        store.selectTool(.freehand)
        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        engine.dwellDelay = .milliseconds(25)

        // 1. Draw a raw diagonal freehand stroke -> selectedID is cleared on finish
        engine.begin(at: CGPoint(x: 40, y: 40), in: store) { _ in }
        engine.update(to: CGPoint(x: 120, y: 120), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        #expect(store.document.annotations.count == 1)
        #expect(store.inspectorState.selectedID == nil)

        // 2. While STILL in .freehand tool, click directly on the stroke to select & drag it
        let origBounds = store.document.annotations[0].bounds
        engine.begin(at: CGPoint(x: 80, y: 80), in: store) { _ in }
        engine.update(to: CGPoint(x: 110, y: 100), square: false, bypassSnap: true, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        #expect(store.inspectorState.selectedID == store.document.annotations[0].id)
        #expect(abs(store.document.annotations[0].bounds.minX - (origBounds.minX + 30)) < 1e-6)

        // 3. Grab its southEast resize handle while STILL in .freehand tool -> expands bounds
        let curBounds = store.document.annotations[0].bounds
        engine.begin(at: CGPoint(x: curBounds.maxX, y: curBounds.maxY), in: store) { _ in }
        engine.update(to: CGPoint(x: curBounds.maxX + 40, y: curBounds.maxY + 30), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        #expect(store.document.annotations[0].bounds.width > curBounds.width + 30)

        // 4. Draw a straight line with dwell while in .freehand tool -> snaps to crisp line and stays immediately selected
        engine.begin(at: CGPoint(x: 200, y: 40), in: store) { _ in }
        for step in 1...10 {
            let t = Double(step) / 10.0
            engine.update(to: CGPoint(x: 200 + 120 * t, y: 40), square: false, in: store)
        }
        try await Task.sleep(for: .milliseconds(80))
        engine.finish(in: store, isInlineTextActive: false)
        #expect(store.document.annotations.count == 2)
        #expect(store.document.annotations[1].kind == .freehand)
        guard case .freehand(_, let selectedStyle, _) = store.document.annotations[1].payload else {
            Issue.record("Expected freehand payload")
            return
        }
        #expect(selectedStyle == .crispPolyline)
        #expect(store.inspectorState.selectedID == store.document.annotations[1].id)

        // 5. Highlighter tool isolates its own default width (22pt) and color from freehand (4pt)
        let freehandWidth = store.inspectorState.lineWidth
        store.selectTool(.highlighter)
        #expect(abs(store.inspectorState.lineWidth - 22.0) < 1e-6)
        store.selectTool(.freehand)
        #expect(abs(store.inspectorState.lineWidth - freehandWidth) < 1e-6)
    }

    @Test
    func tallScrollingImageRendersVisibleNonBlankPixelsInDeepEditorWindow() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let w = 600, h = 9000
        let ctx = try #require(CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Distinctive deep cobalt sRGB image so any rendered pixel stays unmistakably non-white across wide-gamut displays
        ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.08, blue: 0.72, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let tallImg = try #require(ctx.makeImage())

        let editor = EditorStore(document: AnnotationDocument(image: tallImg, scale: 1))
        #expect(editor.isTallImage)
        CaptureStore.shared.editor = editor
        CaptureStore.shared.canCopyOrSave = true
        CaptureStore.shared.showMainWindow()

        let win = try #require(NSApp.windows.first(where: { !($0 is NSPanel) }))
        defer { win.close() }
        win.setContentSize(NSSize(width: 960, height: 600))
        win.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.12))

        let contentView = try #require(win.contentView)
        let rep = try #require(contentView.bitmapImageRepForCachingDisplay(in: contentView.bounds))
        contentView.cacheDisplay(in: contentView.bounds, to: rep)

        // Sample center area of the editor window to verify real tall-image pixels rendered (not blank white)
        let sampleX = Int(rep.pixelsWide / 2)
        let sampleY = Int(rep.pixelsHigh / 2)
        let color = try #require(rep.colorAt(x: sampleX, y: sampleY)?.usingColorSpace(.sRGB))
        #expect(color.redComponent < 0.35)
        #expect(color.blueComponent > 0.35)
        #expect(color.blueComponent > color.redComponent + 0.20)
    }

    private final class ReleaseTracker: @unchecked Sendable {
        private let flag = OSAllocatedUnfairLock(initialState: false)
        var isReleased: Bool { flag.withLock { $0 } }
        func markReleased() { flag.withLock { $0 = true } }
    }

    private func makeTrackedImage(width: Int, height: Int, tracker: ReleaseTracker) throws -> CGImage {
        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        buffer.initializeMemory(as: UInt8.self, repeating: 0xCC, count: byteCount)

        final class ProviderContext {
            let tracker: ReleaseTracker
            let buffer: UnsafeMutableRawPointer
            init(tracker: ReleaseTracker, buffer: UnsafeMutableRawPointer) {
                self.tracker = tracker
                self.buffer = buffer
            }
        }

        let contextBox = Unmanaged.passRetained(ProviderContext(tracker: tracker, buffer: buffer))
        guard let provider = CGDataProvider(
            dataInfo: contextBox.toOpaque(),
            data: buffer,
            size: byteCount,
            releaseData: { info, _, _ in
                guard let info else { return }
                let box = Unmanaged<ProviderContext>.fromOpaque(info).takeRetainedValue()
                box.buffer.deallocate()
                box.tracker.markReleased()
            }
        ) else {
            contextBox.release()
            buffer.deallocate()
            Issue.record("Failed to allocate tracked CGDataProvider")
            throw AnnotationRenderError.renderingFailed
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        return try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    @Test
    func eagerCopyReleasesDocumentAndUncroppedSourceImagesWhileKeepingPasteboardData() async throws {
        defer {
            CaptureStore.shared.resetOutputHandlersToDefault()
            CaptureStore.shared.handleEditorSessionEnded()
            AnnotationRenderer.clearRenderCaches()
            NSPasteboard.general.clearContents()
        }

        let tracker = ReleaseTracker()
        weak var weakEditor: EditorStore?

        let copied: Bool = try await {
            var doc = AnnotationDocument(image: try makeTrackedImage(width: 240, height: 180, tracker: tracker), scale: 2)
            // Cropping populates doc.uncroppedSource so both cropped & uncropped CGImages are held
            try doc.crop(to: CGRect(x: 10, y: 10, width: 80, height: 60))
            doc.annotations.append(Annotation(kind: .rectangle, start: CGPoint(x: 12, y: 12), end: CGPoint(x: 40, y: 36)))

            let editor = EditorStore(document: doc)
            weakEditor = editor
            CaptureStore.shared.editor = editor
            CaptureStore.shared.canCopyOrSave = true
            return await CaptureStore.shared.copyImage()
        }()

        try await Task.sleep(for: .milliseconds(50))
        #expect(copied)
        #expect(CaptureStore.shared.editor == nil)
        #expect(!CaptureStore.shared.canCopyOrSave)
        #expect(weakEditor == nil)
        #expect(tracker.isReleased)

        let png = try #require(NSPasteboard.general.data(forType: .png))
        let src = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any])
        #expect(props[kCGImagePropertyPixelWidth as String] as? Int == 160)
        #expect(props[kCGImagePropertyPixelHeight as String] as? Int == 120)
        let dpi = try #require(props[kCGImagePropertyDPIWidth as String] as? NSNumber)
        #expect(abs(dpi.doubleValue - 144) < 0.01)
        #expect(NSPasteboard.general.data(forType: .tiff)?.isEmpty == false)
    }

    @Test
    func eagerCopyRendersDocumentOnceAcrossPNGAndTIFFReads() async throws {
        defer {
            CaptureStore.shared.resetOutputHandlersToDefault()
            CaptureStore.shared.handleEditorSessionEnded()
            AnnotationRenderer.clearRenderCaches()
            NSPasteboard.general.clearContents()
        }

        let renderCount = OSAllocatedUnfairLock(initialState: 0)
        CaptureStore.shared.documentRenderHandler = { doc in
            renderCount.withLock { $0 += 1 }
            return try await AnnotationRenderer.renderOffscreen(document: doc)
        }

        let img = try makeTestImage(width: 240, height: 160)
        let editor = EditorStore(document: AnnotationDocument(
            image: img,
            scale: 2,
            annotations: [Annotation(kind: .arrow, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 80, y: 60))]
        ))
        CaptureStore.shared.editor = editor
        CaptureStore.shared.canCopyOrSave = true

        let copied = await CaptureStore.shared.copyImage()
        #expect(copied)

        let png1 = try #require(NSPasteboard.general.data(forType: .png))
        let png2 = try #require(NSPasteboard.general.data(forType: .png))
        let tiff1 = try #require(NSPasteboard.general.data(forType: .tiff))
        let tiff2 = try #require(NSPasteboard.general.data(forType: .tiff))
        #expect(png1 == png2)
        #expect(tiff1 == tiff2)
        #expect(renderCount.withLock { $0 } == 1)

        let pngSource = try #require(CGImageSourceCreateWithData(png1 as CFData, nil))
        let pngProps = try #require(CGImageSourceCopyPropertiesAtIndex(pngSource, 0, nil) as? [String: Any])
        #expect(pngProps[kCGImagePropertyPixelWidth as String] as? Int == 240)
        #expect(pngProps[kCGImagePropertyPixelHeight as String] as? Int == 160)
        let dpi = try #require(pngProps[kCGImagePropertyDPIWidth as String] as? NSNumber)
        #expect(abs(dpi.doubleValue - 144) < 0.01)

        let tiffImage = try #require(NSImage(data: tiff1))
        #expect(abs(tiffImage.size.width - 120) < 0.01)
        #expect(abs(tiffImage.size.height - 80) < 0.01)
    }

    @Test
    func eagerCopyFailurePreservesEditorStateAndDoesNotReportSuccess() async throws {
        defer {
            CaptureStore.shared.resetOutputHandlersToDefault()
            CaptureStore.shared.handleEditorSessionEnded()
            AnnotationRenderer.clearRenderCaches()
            NSPasteboard.general.clearContents()
        }

        let img = try makeTestImage(width: 200, height: 120)
        let editor = EditorStore(document: AnnotationDocument(image: img, scale: 1))
        CaptureStore.shared.resetSessionFlagForTesting()
        CaptureStore.shared.editor = editor
        CaptureStore.shared.canCopyOrSave = true

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("sentinel", forType: .string)

        // 1. Render failure preserves editor session, sets error, does not overwrite pasteboard
        CaptureStore.shared.documentRenderHandler = { _ in
            throw AnnotationRenderError.renderingFailed
        }
        let renderOK = await CaptureStore.shared.copyImage()
        #expect(!renderOK)
        #expect(CaptureStore.shared.editor === editor)
        #expect(CaptureStore.shared.canCopyOrSave)
        #expect(!CaptureStore.shared.hasCompletedCurrentSession)
        #expect(CaptureStore.shared.status.contains("复制失败"))
        #expect(editor.inspectorState.errorMessage?.contains("复制失败") == true)
        #expect(NSPasteboard.general.string(forType: .string) == "sentinel")

        // 2. Encoding/pasteboard failure preserves editor session and allows retry
        editor.inspectorState.errorMessage = nil
        CaptureStore.shared.resetOutputHandlersToDefault()
        CaptureStore.shared.pasteboardCopyHandler = { _, _ in
            throw ImageOutputError.encodingFailed(format: "PNG")
        }
        let encodeOK = await CaptureStore.shared.copyImage()
        #expect(!encodeOK)
        #expect(CaptureStore.shared.editor === editor)
        #expect(CaptureStore.shared.canCopyOrSave)
        #expect(!CaptureStore.shared.hasCompletedCurrentSession)
        #expect(CaptureStore.shared.status.contains("复制失败"))
        #expect(editor.inspectorState.errorMessage?.contains("复制失败") == true)
        #expect(NSPasteboard.general.string(forType: .string) == "sentinel")

        // 3. Retry succeeds cleanly once handlers are restored
        editor.inspectorState.errorMessage = nil
        CaptureStore.shared.resetOutputHandlersToDefault()
        let retryOK = await CaptureStore.shared.copyImage()
        #expect(retryOK)
        #expect(CaptureStore.shared.editor == nil)
        #expect(!CaptureStore.shared.canCopyOrSave)
        #expect(CaptureStore.shared.hasCompletedCurrentSession)
        #expect(NSPasteboard.general.data(forType: .png)?.isEmpty == false)
    }

    @Test
    func scrollingCopyOutcomeFailurePreservesEditorAndShowsMainWindowForRetry() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        defer {
            NSApp?.windows.filter { !($0 is NSPanel) }.forEach { $0.close() }
            CaptureStore.shared.resetOutputHandlersToDefault()
            CaptureStore.shared.handleEditorSessionEnded()
            AnnotationRenderer.clearRenderCaches()
            NSPasteboard.general.clearContents()
        }

        CaptureStore.shared.resetSessionFlagForTesting()
        CaptureStore.shared.pasteboardCopyHandler = { _, _ in
            throw ImageOutputError.pasteboardWriteFailed
        }

        let result = CapturedImage(
            image: try makeTestImage(width: 240, height: 180),
            scale: 2,
            displayID: nil,
            sourceName: "滚动长截图",
            elapsed: nil
        )
        await CaptureStore.shared.handleScrollingOutcome(.copy(result))

        #expect(CaptureStore.shared.editor != nil)
        #expect(CaptureStore.shared.canCopyOrSave)
        #expect(!CaptureStore.shared.hasCompletedCurrentSession)
        #expect(CaptureStore.shared.isEditorWindowVisible)
        #expect(CaptureStore.shared.status.contains("复制失败"))
        #expect(CaptureStore.shared.editor?.inspectorState.errorMessage?.contains("复制失败") == true)

        CaptureStore.shared.editor?.inspectorState.errorMessage = nil
        CaptureStore.shared.resetOutputHandlersToDefault()
        let retried = await CaptureStore.shared.copyImage()
        #expect(retried)
        #expect(CaptureStore.shared.editor == nil)
        #expect(!CaptureStore.shared.canCopyOrSave)
        #expect(CaptureStore.shared.hasCompletedCurrentSession)
        #expect(NSPasteboard.general.data(forType: .png)?.isEmpty == false)
    }

    @Test
    func interactiveCopyOutcomeFailurePreservesAnnotationsAndShowsMainWindowForRetry() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        defer {
            NSApp?.windows.filter { !($0 is NSPanel) }.forEach { $0.close() }
            CaptureStore.shared.resetOutputHandlersToDefault()
            CaptureStore.shared.handleEditorSessionEnded()
            AnnotationRenderer.clearRenderCaches()
            NSPasteboard.general.clearContents()
        }

        let img = try makeTestImage(width: 240, height: 180)
        let captured = CapturedImage(image: img, scale: 2, displayID: nil, sourceName: "选区截图", elapsed: nil)
        let inlineEditor = EditorStore(document: AnnotationDocument(
            image: img,
            scale: 2,
            annotations: [Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 60, y: 50))]
        ))

        CaptureStore.shared.resetSessionFlagForTesting()
        CaptureStore.shared.documentRenderHandler = { _ in
            throw AnnotationRenderError.renderingFailed
        }
        await CaptureStore.shared.handleInteractiveOutcome(.copy(captured, inlineEditor))

        #expect(CaptureStore.shared.editor === inlineEditor)
        #expect(inlineEditor.document.annotations.count == 1)
        #expect(CaptureStore.shared.canCopyOrSave)
        #expect(!CaptureStore.shared.hasCompletedCurrentSession)
        #expect(CaptureStore.shared.isEditorWindowVisible)
        #expect(CaptureStore.shared.status.contains("复制失败"))
        #expect(inlineEditor.inspectorState.errorMessage?.contains("复制失败") == true)

        inlineEditor.inspectorState.errorMessage = nil
        CaptureStore.shared.resetOutputHandlersToDefault()
        let retried = await CaptureStore.shared.copyImage()
        #expect(retried)
        #expect(CaptureStore.shared.editor == nil)
        #expect(!CaptureStore.shared.canCopyOrSave)
        #expect(CaptureStore.shared.hasCompletedCurrentSession)
        #expect(NSPasteboard.general.data(forType: .png)?.isEmpty == false)
    }

    @Test
    func endingEditorSessionPurgesAllGlobalCachesWithoutBreakingActivePinnedPanel() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        defer {
            CaptureStore.shared.pinnedManager.closeAll()
            CaptureStore.shared.resetOutputHandlersToDefault()
            CaptureStore.shared.handleEditorSessionEnded()
        }

        let img = try makeTestImage(width: 240, height: 160)
        let panel = CaptureStore.shared.pinnedManager.present(image: img, scale: 2)
        panel.copyHandler = { _, _ in }
        let pinnedBlock = TranslatedTextBlock(
            sourceText: "Pinned",
            translatedText: "置顶保留",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
        // Populate global caches using task-local overrides
        _ = try await OCRService.$accurateRecognizeOverride.withValue({ _ in
            [OCRTextObservation(text: "SensitiveOCR", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1))]
        }) {
            try await OCRService.recognize(image: img)
        }
        _ = try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
            texts.map { "译:\($0)" }
        }) {
            try await TranslationService.translateBlocks(["SensitiveSource"], direction: .englishToChinese)
        }
        _ = PixelColorSampler.sample(from: img, pixelX: 10, pixelY: 10)
        _ = TranslationOverlayRenderer.layoutBlocks([pinnedBlock], in: NSRect(x: 0, y: 0, width: 240, height: 160))

        #expect(OCRService.cacheEntryCount > 0)
        #expect(TranslationService.cacheEntryCount > 0)
        #expect(PixelColorSampler.cacheEntryCount > 0)
        #expect(TranslationOverlayRenderer.layoutCacheEntryCount > 0)

        // End editor session while pinned panel remains active
        CaptureStore.shared.editor = EditorStore(document: AnnotationDocument(image: img, scale: 2))
        CaptureStore.shared.handleEditorSessionEnded()

        #expect(OCRService.cacheEntryCount == 0)
        #expect(TranslationService.cacheEntryCount == 0)
        #expect(LiveTextService.cacheEntryCount == 0)
        #expect(PixelColorSampler.cacheEntryCount == 0)
        #expect(TranslationOverlayRenderer.layoutCacheEntryCount == 0)

        // Active pinned panel still exists and works cleanly after global caches are purged
        #expect(CaptureStore.shared.pinnedCount == 1)
        #expect(panel.isVisible)
        #expect(await panel.copyImageAsync())
    }

    @Test
    func curvedArrowMidpointHandleAndDoubleClickStraighten() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 400, height: 300), scale: 1))
        let arrow = Annotation(kind: .arrow, start: CGPoint(x: 50, y: 150), end: CGPoint(x: 250, y: 150))
        store.addAnnotation(arrow)
        store.selectTool(.select)
        store.selectAnnotation(id: arrow.id)

        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )

        // Drag midpoint upward to y=90
        engine.begin(at: CGPoint(x: 150, y: 150), in: store) { _ in }
        engine.update(to: CGPoint(x: 150, y: 90), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)

        let bent = try #require(store.document.annotations.first)
        guard case .arrow(let controlPoint, _) = bent.payload else {
            Issue.record("Expected arrow payload")
            return
        }
        #expect(controlPoint != nil)

        // Double-click at curved midpoint (150, 90) straightens it
        let handled = engine.handleDoubleClick(at: CGPoint(x: 150, y: 90), in: store)
        #expect(handled)
        #expect(store.document.annotations[0].payload == .arrow(controlPoint: nil, style: .tapered))

        // Undo restores curved state
        store.undo()
        #expect(store.document.annotations[0].payload == bent.payload)
    }

    @Test @MainActor
    func hotKeyManagerIsolatedDeinitUnregistersCleanly() {
        weak var weakManager: HotKeyManager?
        do {
            let manager = HotKeyManager()
            weakManager = manager
            _ = manager.register(action: .captureArea, keyCode: 0x12, modifiers: 0x100800) {}
            manager.unregister(action: .captureArea)
        }
        #expect(weakManager == nil)

        let fresh = HotKeyManager()
        _ = fresh.register(action: .captureArea, keyCode: 0x12, modifiers: 0x100800) {}
        fresh.unregisterAll()
    }

    @Test @MainActor
    func handlePoliciesSuppressSelectionChromeDuringCreationAndSupportOptionCenterDraw() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 400, height: 300), scale: 1))
        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )

        // 1. Text exposes only west, east, southEast handles
        let textAnn = Annotation(kind: .text, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 70), text: "Hi")
        #expect(Set(engine.handleLocations(for: textAnn).keys) == [.west, .east, .southEast])

        // 2. Highlighter has no 8-handle box; freehand exposes only 4 corner handles when explicitly selected
        let freeAnn = Annotation(kind: .freehand, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 80, y: 50), points: [CGPoint(x: 10, y: 10), CGPoint(x: 80, y: 50)])
        let hiAnn = Annotation(kind: .highlighter, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 80, y: 30), highlightRects: [CGRect(x: 10, y: 10, width: 70, height: 20)])
        #expect(Set(engine.handleLocations(for: freeAnn).keys) == [.northWest, .northEast, .southEast, .southWest])
        #expect(engine.handleLocations(for: hiAnn).isEmpty)

        // 3. Small rectangle (< 44pt) exposes only 4 corner handles; large rectangle exposes all 8
        let smallRect = Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 40, y: 35))
        let largeRect = Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 120, y: 90))
        #expect(Set(engine.handleLocations(for: smallRect).keys) == [.northWest, .northEast, .southEast, .southWest])
        #expect(engine.handleLocations(for: largeRect).count == 8)

        // 4. Creating-time suppresses selection outline, and Option center-outward creates symmetric rect around start
        store.selectTool(.rectangle)
        engine.begin(at: CGPoint(x: 200, y: 150), in: store) { _ in }
        engine.update(to: CGPoint(x: 240, y: 180), square: false, fromCenter: true, in: store)
        #expect(engine.creating)
        let planWhileCreating = store.document.renderPlan(selectedID: engine.creating ? nil : store.inspectorState.selectedID)
        #expect(planWhileCreating.selectedOutlineAnnotation == nil)
        engine.finish(in: store, isInlineTextActive: false)
        let created = try #require(store.document.annotations.first)
        #expect(abs(created.bounds.midX - 200) < 1e-6 && abs(created.bounds.midY - 150) < 1e-6)
        #expect(abs(created.bounds.width - 80) < 1e-6 && abs(created.bounds.height - 60) < 1e-6)
    }

    @Test @MainActor
    func noBlueGhostShadowOnSelectedShapesWithOffsetCanvas() throws {
        let store = EditorStore(document: AnnotationDocument(image: try makeTestImage(width: 240, height: 180), scale: 1))
        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 120))
        store.addAnnotation(rect)
        store.selectAnnotation(id: rect.id)

        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: 120 + $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: 120 + $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )

        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 400,
            pixelsHigh: 360,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let gctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gctx
        engine.drawHandles(for: store)
        gctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        // Displaced origin region (20, 20) in view coordinates must have zero blue ghost pixels
        let cg = try #require(rep.cgImage)
        let bytes = try #require(CFDataGetBytePtr(try #require(cg.dataProvider?.data)))
        let off = (360 - 20) * cg.bytesPerRow + 20 * 4
        #expect(bytes[off + 3] == 0)
    }

    @Test @MainActor
    func selectionRectSnapsToPhysicalPixelsAndSettingsFitsCompactly() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let raw = CGRect(x: 100.3, y: 200.7, width: 311.4, height: 145.6)
        let snapped = SelectionRectGeometry.snapToPixels(raw, scale: 2.0, in: bounds)
        #expect(abs((snapped.minX * 2.0).rounded() - snapped.minX * 2.0) < 1e-6)
        #expect(abs((snapped.minY * 2.0).rounded() - snapped.minY * 2.0) < 1e-6)
        #expect(abs((snapped.width * 2.0).rounded() - snapped.width * 2.0) < 1e-6)
        #expect(abs((snapped.height * 2.0).rounded() - snapped.height * 2.0) < 1e-6)

        let crop = try #require(PixelCropper.cropRect(
            localRect: ScreenRect(x: snapped.minX, y: snapped.minY, width: snapped.width, height: snapped.height),
            scale: 2.0,
            imageWidth: 2000,
            imageHeight: 1600
        ))
        #expect(crop.width == Int((snapped.width * 2.0).rounded()))
        #expect(crop.height == Int((snapped.height * 2.0).rounded()))

        let suiteName = "com.aircap.tests.compactsettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        let host = NSHostingView(rootView: GeneralSettingsView(preferences: prefs))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        #expect(size.width <= 520)
        #expect(size.height < 320)
    }

    @Test @MainActor
    func settingsSidebarMaintainsFixedSizeAcrossTabsAndHidesDockPickerInMenuBarMode() throws {
        let suiteName = "com.aircap.tests.settingslayout.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)

        let standardDefaults = UserDefaults.standard
        let tabKey = AirCapSettingsView.currentTabStorageKey
        let previousTab = standardDefaults.object(forKey: tabKey)
        defer {
            if let previousTab {
                standardDefaults.set(previousTab, forKey: tabKey)
            } else {
                standardDefaults.removeObject(forKey: tabKey)
            }
        }

        // Fixed 640x460 frame across all 3 sidebar tabs (zero resize jump on switch).
        var sizes: [PreferencesTab: CGSize] = [:]
        for tab in PreferencesTab.allCases {
            standardDefaults.set(tab.rawValue, forKey: tabKey)
            let host = NSHostingView(rootView: AirCapSettingsView(preferences: prefs))
            host.layoutSubtreeIfNeeded()
            let fit = host.fittingSize
            sizes[tab] = fit
            #expect(abs(fit.width - 640) <= 1, "tab \(tab) width=\(fit.width)")
            #expect(abs(fit.height - 460) <= 1, "tab \(tab) height=\(fit.height)")
        }
        #expect(sizes[.general] == sizes[.hotKeys])
        #expect(sizes[.hotKeys] == sizes[.captureAndExport])

        // Dock icon picker hides when pure menu-bar mode is enabled.
        prefs.hideDockIcon = false
        let visibleHost = NSHostingView(rootView: GeneralSettingsView(preferences: prefs))
        visibleHost.layoutSubtreeIfNeeded()
        let visibleHeight = visibleHost.fittingSize.height

        prefs.hideDockIcon = true
        let hiddenHost = NSHostingView(rootView: GeneralSettingsView(preferences: prefs))
        hiddenHost.layoutSubtreeIfNeeded()
        let hiddenHeight = hiddenHost.fittingSize.height

        #expect(hiddenHeight < visibleHeight, "hidden=\(hiddenHeight) should be < visible=\(visibleHeight)")
        #expect(visibleHeight < 320)
        #expect(hiddenHeight < 320)
    }
}
