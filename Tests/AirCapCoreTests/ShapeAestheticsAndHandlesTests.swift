import AnnotationEditorKit
import AppKit
import CoreGraphics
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
        #expect(abs(store.lineWidth - 3.5) < 1e-6)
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
        #expect(rect.isFilled == false)
        #expect(store.activeFillableShapeKind == .rectangle)

        store.shapeFillEnabled = true
        store.applyLiveShapeFill()
        #expect(store.document.annotations.first?.isFilled == true)

        store.undo()
        #expect(store.document.annotations.first?.isFilled == false)
        store.redo()
        #expect(store.document.annotations.first?.isFilled == true)

        // Switching to ellipse reports .ellipse and supports live fill toggle + undo/redo
        store.selectAnnotation(id: nil)
        store.selectTool(.ellipse)
        #expect(store.activeFillableShapeKind == .ellipse)
        let ellipse = Annotation(kind: .ellipse, start: CGPoint(x: 210, y: 40), end: CGPoint(x: 340, y: 150), lineWidth: 3.5)
        store.addAnnotation(ellipse)
        store.selectAnnotation(id: ellipse.id)
        #expect(store.activeFillableShapeKind == .ellipse)
        store.shapeFillEnabled = true
        store.applyLiveShapeFill()
        #expect(store.document.annotations.last?.isFilled == true)
        store.undo()
        #expect(store.document.annotations.last?.isFilled == false)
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
                blurStyle: kind == .blur ? .syntheticMosaic : .aestheticBlur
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
}
