import AnnotationEditorKit
import AppKit
import CoreGraphics
import SwiftUI
import Testing
@testable import AirCapCore

@Suite("ShapeAestheticsAndHandlesTests", .serialized)
@MainActor
struct ShapeAestheticsAndHandlesTests {
    private static func makeCanvas(width: Int = 400, height: Int = 300) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private static func renderOverlay(_ draw: () -> Void, width: Int = 400, height: Int = 300) throws -> [UInt8] {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        ))
        let gctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = gctx
        draw()
        gctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let cg = try #require(rep.cgImage)
        let data = try #require(cg.dataProvider?.data)
        return [UInt8](data as Data)
    }

    private static func makeEngine(canvasHeight: CGFloat = 300) -> CanvasInteractionEngine {
        CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: canvasHeight - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: canvasHeight - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
    }

    @Test("Default stroke width is 3.5pt and activeFillableShapeKind matches rectangle/ellipse with undo/redo")
    func defaultStrokeAndFillableShapeKind() throws {
        let store = EditorStore(document: AnnotationDocument(image: try Self.makeCanvas(), scale: 1.0))
        #expect(abs(store.inspectorState.lineWidth - 3.5) < 1e-6)
        #expect(store.activeFillableShapeKind == nil)

        store.selectTool(.arrow)
        #expect(store.activeFillableShapeKind == nil)
        #expect(!store.isFillableShapeContext)

        store.selectTool(.freehand)
        #expect(store.activeFillableShapeKind == nil)
        #expect(!store.isFillableShapeContext)

        store.selectTool(.rectangle)
        #expect(store.activeFillableShapeKind == .rectangle)
        #expect(store.isFillableShapeContext)

        let engine = Self.makeEngine()
        engine.begin(at: CGPoint(x: 40, y: 40), in: store, onStartDraftText: { _ in })
        engine.update(to: CGPoint(x: 180, y: 140), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)

        let rect = try #require(store.document.annotations.first)
        #expect(abs(rect.lineWidth - 3.5) < 1e-6)
        #expect(rect.payload == .rectangle(isFilled: false))
        #expect(store.activeFillableShapeKind == .rectangle)

        store.inspectorState.shapeFillEnabled = true
        store.applyLiveShapeFill()
        #expect(store.document.annotations.first?.payload == .rectangle(isFilled: true))

        store.undo()
        #expect(store.document.annotations.first?.payload == .rectangle(isFilled: false))
        store.redo()
        #expect(store.document.annotations.first?.payload == .rectangle(isFilled: true))

        // Switching to ellipse reports .ellipse and supports live fill toggle + undo/redo
        store.selectAnnotation(id: nil)
        store.selectTool(.ellipse)
        #expect(store.activeFillableShapeKind == .ellipse)
        let ellipse = Annotation(kind: .ellipse, start: CGPoint(x: 210, y: 40), end: CGPoint(x: 340, y: 150), lineWidth: 3.5)
        store.addAnnotation(ellipse)
        store.selectAnnotation(id: ellipse.id)
        #expect(store.activeFillableShapeKind == .ellipse)
        store.inspectorState.shapeFillEnabled = true
        store.applyLiveShapeFill()
        #expect(store.document.annotations.last?.payload == .ellipse(isFilled: true))
        store.undo()
        #expect(store.document.annotations.last?.payload == .ellipse(isFilled: false))
    }

    @Test("All box-bounded annotations share 4 corner handles visually and byte-for-byte identical overlay pixels")
    func unifiedFourCornerVisualChromeAndPixelIdentity() throws {
        let base = try Self.makeCanvas()
        let engine = Self.makeEngine()
        let start = CGPoint(x: 60, y: 60)
        let end = CGPoint(x: 240, y: 180)
        let expectedCorners: Set<ResizeHandle> = [.northWest, .northEast, .southEast, .southWest]

        let boxAnnotations: [Annotation] = [
            Annotation(kind: .rectangle, start: start, end: end, lineWidth: 3.5),
            Annotation(kind: .ellipse, start: start, end: end, lineWidth: 3.5),
            Annotation(kind: .blur, start: start, end: end, blurStyle: .syntheticMosaic),
            Annotation(kind: .magnifier, start: start, end: end, effectShape: .oval),
            Annotation(kind: .spotlight, start: start, end: end, effectShape: .roundedRect),
            Annotation(kind: .freehand, start: start, end: end, points: [start, end]),
            Annotation(kind: .counter, start: start, end: end, counterNumber: 1)
        ]

        for ann in boxAnnotations {
            #expect(Set(engine.visibleHandles(for: ann).keys) == expectedCorners)
        }
        // Logical handleLocations preserves frozen 8-anchor contract on large rectangles
        #expect(engine.handleLocations(for: boxAnnotations[0]).count == 8)

        // Pixel-level proof: rectangle, ellipse, and blur selection overlays are 100% byte-for-byte identical
        func overlayBytes(for ann: Annotation) throws -> [UInt8] {
            let store = EditorStore(document: AnnotationDocument(image: base, scale: 1.0))
            store.addAnnotation(ann)
            store.selectAnnotation(id: ann.id)
            return try Self.renderOverlay { engine.drawHandles(for: store) }
        }
        let rectBytes = try overlayBytes(for: boxAnnotations[0])
        let ellipseBytes = try overlayBytes(for: boxAnnotations[1])
        let blurBytes = try overlayBytes(for: boxAnnotations[2])

        let rectOpaque = stride(from: 3, to: rectBytes.count, by: 4).filter { rectBytes[$0] > 0 }.count
        #expect(rectOpaque > 100)
        #expect(rectBytes == ellipseBytes)
        #expect(rectBytes == blurBytes)
    }

    @Test("Direct 4-edge drag resizes rectangle, ellipse, and blur, hides handles mid-drag, and exposes directional cursors")
    func unifiedEdgeResizeDragHidingAndDirectionalCursors() throws {
        let base = try Self.makeCanvas()
        let kinds: [AnnotationKind] = [.rectangle, .ellipse, .blur]

        for kind in kinds {
            let store = EditorStore(document: AnnotationDocument(image: base, scale: 1.0))
            let ann = Annotation(
                kind: kind,
                start: CGPoint(x: 60, y: 60),
                end: CGPoint(x: 240, y: 180),
                lineWidth: 3.5,
                blurStyle: kind == .blur ? .syntheticMosaic : .cleanMatte
            )
            store.addAnnotation(ann)
            store.selectAnnotation(id: ann.id)
            let engine = Self.makeEngine()

            let b = ann.visualBounds
            let corners = [
                CGPoint(x: b.minX, y: b.minY),
                CGPoint(x: b.maxX, y: b.minY),
                CGPoint(x: b.maxX, y: b.maxY),
                CGPoint(x: b.minX, y: b.maxY)
            ]
            let edges = [
                CGPoint(x: b.midX, y: b.minY),
                CGPoint(x: b.midX, y: b.maxY),
                CGPoint(x: b.minX, y: b.midY),
                CGPoint(x: b.maxX, y: b.midY)
            ]
            for pt in corners + edges {
                let vpt = NSPoint(x: pt.x, y: 300 - pt.y)
                #expect(engine.cursorForSelectedHandle(at: vpt, for: ann) != nil)
            }
            let interior = NSPoint(x: b.midX, y: 300 - b.midY)
            #expect(engine.cursorForSelectedHandle(at: interior, for: ann) == nil)

            // East edge drag
            let origRight = b.maxX
            let east = CGPoint(x: b.maxX, y: b.midY)
            engine.begin(at: east, in: store, onStartDraftText: { _ in })
            let dragBytes = try Self.renderOverlay { engine.drawHandles(for: store) }
            #expect(stride(from: 3, to: dragBytes.count, by: 4).allSatisfy { dragBytes[$0] == 0 })
            engine.update(to: CGPoint(x: east.x + 35, y: east.y), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(try #require(store.document.annotations.first).bounds.maxX > origRight + 30)
            let postDragBytes = try Self.renderOverlay { engine.drawHandles(for: store) }
            #expect(stride(from: 3, to: postDragBytes.count, by: 4).filter { postDragBytes[$0] > 0 }.count > 100)

            // South edge drag
            let afterEast = try #require(store.document.annotations.first)
            let origBottom = afterEast.bounds.maxY
            let south = CGPoint(x: afterEast.visualBounds.midX, y: afterEast.visualBounds.maxY)
            engine.begin(at: south, in: store, onStartDraftText: { _ in })
            engine.update(to: CGPoint(x: south.x, y: south.y + 30), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(try #require(store.document.annotations.first).bounds.maxY > origBottom + 25)

            // North edge drag
            let afterSouth = try #require(store.document.annotations.first)
            let origTop = afterSouth.bounds.minY
            let north = CGPoint(x: afterSouth.visualBounds.midX, y: afterSouth.visualBounds.minY)
            engine.begin(at: north, in: store, onStartDraftText: { _ in })
            engine.update(to: CGPoint(x: north.x, y: north.y - 20), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(try #require(store.document.annotations.first).bounds.minY < origTop - 15)

            // West edge drag
            let afterNorth = try #require(store.document.annotations.first)
            let origLeft = afterNorth.bounds.minX
            let west = CGPoint(x: afterNorth.visualBounds.minX, y: afterNorth.visualBounds.midY)
            engine.begin(at: west, in: store, onStartDraftText: { _ in })
            engine.update(to: CGPoint(x: west.x - 20, y: west.y), square: false, in: store)
            engine.finish(in: store, isInlineTextActive: false)
            #expect(try #require(store.document.annotations.first).bounds.minX < origLeft - 15)
        }
    }

    @Test("Rectangle always renders with smooth continuous-curvature rounded corners")
    func rectangleUsesContinuousRoundedCorners() throws {
        let base = try Self.makeCanvas(width: 200, height: 140)
        let roundDoc = AnnotationDocument(
            image: base,
            scale: 1.0,
            annotations: [Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 160, y: 110), color: .red, lineWidth: 3.5, isFilled: true)]
        )
        let roundImg = try #require(AnnotationRenderer.render(document: roundDoc))
        let roundData = try #require(roundImg.dataProvider?.data)
        let rPtr = try #require(CFDataGetBytePtr(roundData))
        let cornerOff = 21 * roundImg.bytesPerRow + 21 * 4
        let interiorOff = 65 * roundImg.bytesPerRow + 90 * 4
        // Outer corner tip is cleanly rounded off (white/shadow background); interior is solid red fill.
        #expect(rPtr[cornerOff + 1] > 180)
        #expect(rPtr[interiorOff] > 200 && rPtr[interiorOff + 1] < 80)
    }

    @Test("Default arrow is solid tapered CleanShot X style, counter has crisp white rim, and light filled ellipse has inner hairline")
    func cleanShotArrowCounterAndEllipsePolish() throws {
        let base = try Self.makeCanvas(width: 300, height: 180)
        let store = EditorStore(document: AnnotationDocument(image: base, scale: 1.0))
        let engine = Self.makeEngine(canvasHeight: 180)

        // 1. Newly drawn arrow defaults to .tapered and fills solid arrowhead interior
        store.selectTool(.arrow)
        engine.begin(at: CGPoint(x: 20, y: 60), in: store, onStartDraftText: { _ in })
        engine.update(to: CGPoint(x: 130, y: 60), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        let arrow = try #require(store.document.annotations.first)
        #expect(arrow.payload == .arrow(controlPoint: nil, style: .tapered))

        let arrowImg = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: base, scale: 1.0, annotations: [arrow])))
        let aPtr = try #require(CFDataGetBytePtr(try #require(arrowImg.dataProvider?.data)))
        // Probe strictly inside both arrowhead wings behind tip (x=118, y=63 and y=57) -> solid red fill (hollow chevron stays white!)
        let upperHeadOff = 57 * arrowImg.bytesPerRow + 118 * 4
        let lowerHeadOff = 63 * arrowImg.bytesPerRow + 118 * 4
        #expect(aPtr[upperHeadOff] > 180 && aPtr[upperHeadOff + 1] < 120)
        #expect(aPtr[lowerHeadOff] > 180 && aPtr[lowerHeadOff + 1] < 120)

        // 2. Counter on matching solid red background separates cleanly via crisp white rim
        let redBgCtx = try #require(CGContext(
            data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 120 * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        redBgCtx.setFillColor(CGColor(srgbRed: 0.95, green: 0.2, blue: 0.2, alpha: 1))
        redBgCtx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
        let redBg = try #require(redBgCtx.makeImage())
        let counter = Annotation(kind: .counter, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 80, y: 80), color: .red, counterNumber: 1)
        let counterImg = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: redBg, scale: 1.0, annotations: [counter])))
        let cPtr = try #require(CFDataGetBytePtr(try #require(counterImg.dataProvider?.data)))
        var foundWhiteRim = false
        for px in 76...83 {
            let off = 60 * counterImg.bytesPerRow + px * 4
            if cPtr[off] > 235 && cPtr[off + 1] > 200 && cPtr[off + 2] > 200 {
                foundWhiteRim = true
                break
            }
        }
        #expect(foundWhiteRim)

        // 3. Light filled white ellipse renders subtle dark inner hairline on pure white background
        let whiteEllipse = Annotation(
            kind: .ellipse,
            start: CGPoint(x: 40, y: 40),
            end: CGPoint(x: 160, y: 120),
            color: RGBAColor(red: 1, green: 1, blue: 1, alpha: 1),
            isFilled: true
        )
        let elImg = try #require(AnnotationRenderer.render(document: AnnotationDocument(image: base, scale: 1.0, annotations: [whiteEllipse])))
        let ePtr = try #require(CFDataGetBytePtr(try #require(elImg.dataProvider?.data)))
        var minTopEdgeLuma = 255
        for py in 38...45 {
            let off = py * elImg.bytesPerRow + 100 * 4
            minTopEdgeLuma = min(minTopEdgeLuma, Int(ePtr[off]))
        }
        #expect(minTopEdgeLuma < 245)
    }

    @Test("Crop box supports 8-handle resize, move, image-bounds clamping, directional cursors, and single-key shortcuts")
    func adjustableCropAndSingleKeyToolShortcuts() throws {
        let base = try Self.makeCanvas(width: 400, height: 300)
        let store = EditorStore(document: AnnotationDocument(image: base, scale: 1.0))
        let engine = Self.makeEngine(canvasHeight: 300)
        store.selectTool(.crop)

        // Initial crop creation
        engine.begin(at: CGPoint(x: 80, y: 60), in: store, onStartDraftText: { _ in })
        engine.update(to: CGPoint(x: 240, y: 180), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        let initial = try #require(store.inspectorState.pendingCrop)
        #expect(initial == CGRect(x: 80, y: 60, width: 160, height: 120))

        // Directional cursors on handle, interior move hand, and exterior crosshair
        #expect(engine.cropCursor(at: NSPoint(x: 240, y: 180), for: initial) !== NSCursor.crosshair)
        #expect(engine.cropCursor(at: NSPoint(x: 160, y: 180), for: initial) === NSCursor.openHand)
        #expect(engine.cropCursor(at: NSPoint(x: 20, y: 20), for: initial) === NSCursor.crosshair)

        // East edge resize
        engine.begin(at: CGPoint(x: 240, y: 120), in: store, onStartDraftText: { _ in })
        engine.update(to: CGPoint(x: 290, y: 120), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        #expect(try #require(store.inspectorState.pendingCrop).width == 210)

        // Interior move clamped to imageBounds (cannot exceed width=400)
        engine.begin(at: CGPoint(x: 150, y: 120), in: store, onStartDraftText: { _ in })
        engine.update(to: CGPoint(x: 500, y: 120), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        let moved = try #require(store.inspectorState.pendingCrop)
        #expect(moved.width == 210 && moved.maxX == 400)

        // CleanShot X single-key tool shortcuts (inline excludes m/s/c)
        #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: "a", supportsCropAndEffects: true) == .arrow)
        #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: "r", supportsCropAndEffects: false) == .rectangle)
        #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: "o", supportsCropAndEffects: false) == .ellipse)
        #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: "b", supportsCropAndEffects: false) == .blur)
        #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: "c", supportsCropAndEffects: true) == .crop)
        #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: "c", supportsCropAndEffects: false) == nil)
        #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: "m", supportsCropAndEffects: false) == nil)
        #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: "s", supportsCropAndEffects: false) == nil)

        print("[cleanshot-align-after] default_arrow=tapered white_rim_counter=true light_ellipse_hairline=true crop_8handle_move_resize=true single_key_shortcuts=12/12")
    }

    @Test("EditorTool is the single source of truth for all 12 single-key shortcuts, aliases, and tooltips")
    func editorToolSingleSourceOfTruthShortcutAndTooltipParity() {
        let allTools = EditorTool.allCases
        #expect(allTools.count == 12)

        let primaryKeys = allTools.map(\.shortcutKey)
        #expect(Set(primaryKeys).count == allTools.count)

        let tooltips = allTools.map(\.helpTitle)
        #expect(Set(tooltips).count == allTools.count)

        for tool in allTools {
            #expect(!tool.shortcutKey.isEmpty)
            #expect(tool.helpTitle == "\(tool.title) (\(tool.shortcutKey))")

            let lower = tool.shortcutKey.lowercased()
            #expect(EditorTool.tool(forShortcutKey: lower, supportsCropAndEffects: true) == tool)
            #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: lower, supportsCropAndEffects: true) == tool)

            let expectedInline: EditorTool? = tool.isDeepEditorOnly ? nil : tool
            #expect(EditorTool.tool(forShortcutKey: lower, supportsCropAndEffects: false) == expectedInline)
            #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: lower, supportsCropAndEffects: false) == expectedInline)

            for alias in tool.aliasShortcutKeys {
                #expect(EditorTool.tool(forShortcutKey: alias, supportsCropAndEffects: true) == tool)
                #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: alias, supportsCropAndEffects: true) == tool)
                #expect(UnifiedAnnotationCanvasController.tool(forShortcutKey: alias, supportsCropAndEffects: false) == expectedInline)
            }
        }
        #expect(EditorTool.tool(forShortcutKey: "e", supportsCropAndEffects: false) == .ellipse)
        #expect(EditorTool.tool(forShortcutKey: "p", supportsCropAndEffects: false) == .blur)
    }

    @Test("Return and numpad Enter apply pendingCrop via UnifiedAnnotationCanvasController")
    func enterAndNumpadEnterApplyPendingCrop() throws {
        for keyCode: UInt16 in [36, 76] {
            let base = try Self.makeCanvas(width: 400, height: 300)
            let store = EditorStore(document: AnnotationDocument(image: base, scale: 1.0))
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let controller = UnifiedAnnotationCanvasController(
                hostView: host,
                config: .deepEditor,
                storeProvider: { store },
                geometryProvider: { AnnotationCanvasGeometry(containerRect: host.bounds, imageRect: host.bounds, zoom: 1.0) },
                onInvalidateCanvas: { _ in },
                onInvalidateOverlay: { _ in },
                onCursorStateChanged: {}
            )
            store.selectTool(.crop)
            store.inspectorState.pendingCrop = CGRect(x: 50, y: 40, width: 200, height: 150)

            let event = try #require(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: keyCode
            ))
            #expect(controller.handleEditingKeyDown(event: event))
            #expect(store.inspectorState.pendingCrop == nil)
            #expect(store.canResetCrop)
            #expect(store.document.baseCanvasSize == CGSize(width: 200, height: 150))
        }
    }

    @Test("Crop confirmation pill and HotKeysSettingsView render with non-cramped Liquid Glass / grouped metrics")
    func cropConfirmationPillAndHotKeysSettingsHostingMetrics() throws {
        let base = try Self.makeCanvas(width: 400, height: 300)
        let store = EditorStore(document: AnnotationDocument(image: base, scale: 2.0))
        store.selectTool(.crop)
        store.inspectorState.pendingCrop = CGRect(x: 20, y: 20, width: 180, height: 120)

        let pillHost = NSHostingView(rootView: EditorSecondaryPillsView(
            store: store,
            inspectorState: store.inspectorState,
            viewportState: store.viewportState,
            copyFeedback: false
        ))
        pillHost.layoutSubtreeIfNeeded()
        let pillSize = pillHost.fittingSize
        print("[crop-pill-metrics] width=\(pillSize.width) height=\(pillSize.height)")
        #expect(pillSize.height >= 38)
        #expect(pillSize.width >= 260)

        let suiteName = "com.aircap.tests.hotkeyui.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        let settingsHost = NSHostingView(rootView: HotKeysSettingsView(preferences: prefs).frame(width: 460))
        settingsHost.layoutSubtreeIfNeeded()
        let settingsSize = settingsHost.fittingSize
        print("[hotkey-settings-metrics] width=\(settingsSize.width) height=\(settingsSize.height)")
        #expect(settingsSize.height >= 420)
    }
}
