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

    @Test("Default stroke width is 3.5pt and rectangle corner style toggles with selection sync and undo/redo")
    func defaultStrokeAndRoundedCornerUndoRedo() throws {
        let store = EditorStore(document: AnnotationDocument(image: try Self.makeCanvas(), scale: 1.0))
        #expect(abs(store.lineWidth - 3.5) < 1e-6)
        #expect(store.shapeRoundedEnabled == true)

        store.selectTool(.rectangle)
        #expect(store.isRectangleCornerContext == true)

        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        engine.begin(at: CGPoint(x: 40, y: 40), in: store, onStartDraftText: { _ in })
        engine.update(to: CGPoint(x: 180, y: 140), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)

        let rect = try #require(store.document.annotations.first)
        #expect(rect.isRounded == true)
        #expect(abs(rect.lineWidth - 3.5) < 1e-6)

        store.shapeRoundedEnabled = false
        store.applyLiveShapeRounded()
        #expect(store.document.annotations.first?.isRounded == false)

        store.undo()
        #expect(store.document.annotations.first?.isRounded == true)
        store.redo()
        #expect(store.document.annotations.first?.isRounded == false)

        // Switching to ellipse hides rectangle corner context
        store.selectAnnotation(id: nil)
        store.selectTool(.ellipse)
        #expect(store.isRectangleCornerContext == false)
    }

    @Test("Ellipse exposes 4 corner handles visually while supporting direct edge dragging")
    func ellipseFourCornerHandlesAndEdgeResize() throws {
        let store = EditorStore(document: AnnotationDocument(image: try Self.makeCanvas(), scale: 1.0))
        let ellipse = Annotation(kind: .ellipse, start: CGPoint(x: 60, y: 60), end: CGPoint(x: 240, y: 180), lineWidth: 3.5)
        store.addAnnotation(ellipse)
        store.selectAnnotation(id: ellipse.id)

        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 300 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 300 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )

        #expect(Set(engine.handleLocations(for: ellipse).keys) == [.northWest, .northEast, .southEast, .southWest])

        // Verify idle draw draws wireframe + white corner dots
        let idleBytes = try Self.renderOverlay { engine.drawHandles(for: store) }
        let idleOpaqueCount = stride(from: 3, to: idleBytes.count, by: 4).filter { idleBytes[$0] > 0 }.count
        #expect(idleOpaqueCount > 100)

        // Direct east edge drag resizes ellipse horizontally even without an east dot
        let origRight = ellipse.bounds.maxX
        let edgePoint = CGPoint(x: ellipse.visualBounds.maxX, y: ellipse.visualBounds.midY)
        engine.begin(at: edgePoint, in: store, onStartDraftText: { _ in })

        // While actively resizing, drawHandles must render ZERO handle/wireframe pixels
        let dragBytes = try Self.renderOverlay { engine.drawHandles(for: store) }
        let dragOpaqueCount = stride(from: 3, to: dragBytes.count, by: 4).filter { dragBytes[$0] > 0 }.count
        #expect(dragOpaqueCount == 0)

        engine.update(to: CGPoint(x: edgePoint.x + 40, y: edgePoint.y), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        let resized = try #require(store.document.annotations.first)
        #expect(resized.bounds.maxX > origRight + 30)

        // After releasing drag, handles reappear cleanly
        let postDragBytes = try Self.renderOverlay { engine.drawHandles(for: store) }
        let postDragOpaqueCount = stride(from: 3, to: postDragBytes.count, by: 4).filter { postDragBytes[$0] > 0 }.count
        #expect(postDragOpaqueCount > 100)
    }

    @Test("Sharp rectangle keeps crisp square corners while rounded rectangle cuts corner pixels")
    func roundedVsSharpRectangleRendering() throws {
        let base = try Self.makeCanvas(width: 200, height: 140)
        let sharpDoc = AnnotationDocument(
            image: base,
            scale: 1.0,
            annotations: [Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 160, y: 110), color: .red, lineWidth: 3.5, isFilled: true, isRounded: false)]
        )
        let roundDoc = AnnotationDocument(
            image: base,
            scale: 1.0,
            annotations: [Annotation(kind: .rectangle, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 160, y: 110), color: .red, lineWidth: 3.5, isFilled: true, isRounded: true)]
        )
        let sharpImg = try #require(AnnotationRenderer.render(document: sharpDoc))
        let roundImg = try #require(AnnotationRenderer.render(document: roundDoc))
        let sharpData = try #require(sharpImg.dataProvider?.data)
        let roundData = try #require(roundImg.dataProvider?.data)
        let sPtr = try #require(CFDataGetBytePtr(sharpData))
        let rPtr = try #require(CFDataGetBytePtr(roundData))
        let off = 21 * sharpImg.bytesPerRow + 21 * 4
        // Sharp corner pixel is saturated red; rounded corner pixel is light white/shadow background.
        #expect(sPtr[off] > 200 && sPtr[off + 1] < 80)
        #expect(rPtr[off + 1] > 180)
    }
}
