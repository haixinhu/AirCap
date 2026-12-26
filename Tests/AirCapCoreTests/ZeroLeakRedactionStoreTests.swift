import AnnotationEditorKit
import CoreFoundationKit
import CoreGraphics
import Foundation
import Testing
@testable import AirCapCore

@Suite("ZeroLeakRedactionStoreTests", .serialized)
@MainActor
struct ZeroLeakRedactionStoreTests {
    private static func makeImage() throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil,
            width: 300,
            height: 200,
            bitsPerComponent: 8,
            bytesPerRow: 300 * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        return try #require(ctx.makeImage())
    }

    @Test("EditorStore and CanvasInteractionEngine default new blur annotations to cleanMatte with non-zero nonce")
    func storeDefaultsToSyntheticMosaicForNewAnnotations() throws {
        let img = try Self.makeImage()

        let store = EditorStore(document: AnnotationDocument(image: img, scale: 1.0))
        #expect(store.inspectorState.blurStyle == .cleanMatte)
        #expect(EditorTool.blur.symbolName == "drop.halffull")
        let engine = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 200 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 200 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        store.selectTool(.blur)
        engine.begin(at: CGPoint(x: 20, y: 20), in: store, onStartDraftText: { _ in })
        engine.update(to: CGPoint(x: 100, y: 80), square: false, in: store)
        engine.finish(in: store, isInlineTextActive: false)
        let annotation = try #require(store.document.annotations.first)
        guard case .blur(let style, let nonce) = annotation.payload else {
            Issue.record("Expected blur payload")
            return
        }
        #expect(style == .cleanMatte)
        #expect(nonce != 0)
    }

    @Test("applyLiveBlurStyle syncs selection, preserves unselected blurs, and supports undo/redo")
    func selectionSyncAndUndoRedoForBlurStyle() throws {
        let img = try Self.makeImage()
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 1.0))
        let b1 = Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 80, y: 60), blurStyle: .cleanMatte)
        let b2 = Annotation(kind: .blur, start: CGPoint(x: 120, y: 10), end: CGPoint(x: 200, y: 60), blurStyle: .syntheticMosaic)
        guard case .blur(_, let originalNonce) = b1.payload else {
            Issue.record("Expected blur payload")
            return
        }
        store.addAnnotation(b1)
        store.addAnnotation(b2)
        store.selectAnnotation(id: nil)
        #expect(store.inspectorState.blurStyle == .cleanMatte)

        // Changing tool preset without selection does not mutate b1 or b2
        store.selectTool(.blur)
        store.inspectorState.blurStyle = .syntheticMosaic
        store.applyLiveBlurStyle()
        #expect(store.document.annotations.first { $0.id == b1.id }?.payload == b1.payload)
        #expect(store.document.annotations.first { $0.id == b2.id }?.payload == b2.payload)

        // Selecting b2 syncs UI state; deselecting restores pending preset (.syntheticMosaic)
        store.selectAnnotation(id: b2.id)
        #expect(store.inspectorState.blurStyle == .syntheticMosaic)
        store.selectAnnotation(id: nil)
        #expect(store.inspectorState.blurStyle == .syntheticMosaic)

        // Mutating selected b1 supports undo & redo cleanly
        store.selectAnnotation(id: b1.id)
        #expect(store.inspectorState.blurStyle == .cleanMatte)
        store.inspectorState.blurStyle = .syntheticMosaic
        store.applyLiveBlurStyle()
        #expect(store.document.annotations.first { $0.id == b1.id }?.payload == .blur(style: .syntheticMosaic, redactionNonce: originalNonce))
        store.undo()
        #expect(store.document.annotations.first { $0.id == b1.id }?.payload == b1.payload)
        store.redo()
        #expect(store.document.annotations.first { $0.id == b1.id }?.payload == .blur(style: .syntheticMosaic, redactionNonce: originalNonce))
    }
}
