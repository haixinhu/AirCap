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

    @Test("EditorStore and CanvasInteractionEngine follow zeroLeakRedactionDefault flag")
    func storeRespectsFeatureFlagForNewAnnotations() throws {
        defer { FeatureFlags.shared.resetOverrides() }
        let img = try Self.makeImage()

        FeatureFlags.shared.setOverride(false, for: .zeroLeakRedactionDefault)
        let offStore = EditorStore(document: AnnotationDocument(image: img, scale: 1.0))
        #expect(offStore.blurStyle == .aestheticBlur)
        let engineOff = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 200 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 200 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        offStore.selectTool(.blur)
        engineOff.begin(at: CGPoint(x: 20, y: 20), in: offStore, onStartDraftText: { _ in })
        engineOff.update(to: CGPoint(x: 100, y: 80), square: false, in: offStore)
        engineOff.finish(in: offStore, isInlineTextActive: false)
        #expect(offStore.document.annotations.first?.blurStyle == .aestheticBlur)

        FeatureFlags.shared.setOverride(true, for: .zeroLeakRedactionDefault)
        let onStore = EditorStore(document: AnnotationDocument(image: img, scale: 1.0))
        #expect(onStore.blurStyle == .syntheticMosaic)
        let engineOn = CanvasInteractionEngine(
            supportsCropAndEffects: true,
            docToView: { NSPoint(x: $0.x, y: 200 - $0.y) },
            docRectToView: { NSRect(x: $0.minX, y: 200 - $0.maxY, width: $0.width, height: $0.height) },
            zoomProvider: { 1.0 }
        )
        onStore.selectTool(.blur)
        engineOn.begin(at: CGPoint(x: 20, y: 20), in: onStore, onStartDraftText: { _ in })
        engineOn.update(to: CGPoint(x: 100, y: 80), square: false, in: onStore)
        engineOn.finish(in: onStore, isInlineTextActive: false)
        #expect(onStore.document.annotations.first?.blurStyle == .syntheticMosaic)
        #expect(onStore.document.annotations.first?.redactionNonce != 0)
    }

    @Test("applyLiveBlurStyle syncs selection, preserves unselected blurs, and supports undo/redo")
    func selectionSyncAndUndoRedoForBlurStyle() throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .zeroLeakRedactionDefault)
        let img = try Self.makeImage()
        let store = EditorStore(document: AnnotationDocument(image: img, scale: 1.0))
        let b1 = Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 80, y: 60), blurStyle: .solidMask)
        let b2 = Annotation(kind: .blur, start: CGPoint(x: 120, y: 10), end: CGPoint(x: 200, y: 60), blurStyle: .aestheticBlur)
        store.addAnnotation(b1)
        store.addAnnotation(b2)
        store.selectAnnotation(id: nil)
        #expect(store.blurStyle == .syntheticMosaic)

        // Changing tool preset without selection does not mutate b1 or b2
        store.selectTool(.blur)
        store.blurStyle = .aestheticBlur
        store.applyLiveBlurStyle()
        #expect(store.document.annotations.first { $0.id == b1.id }?.blurStyle == .solidMask)
        #expect(store.document.annotations.first { $0.id == b2.id }?.blurStyle == .aestheticBlur)

        // Selecting b2 syncs UI state; deselecting restores pending preset (.aestheticBlur)
        store.selectAnnotation(id: b2.id)
        #expect(store.blurStyle == .aestheticBlur)
        store.selectAnnotation(id: nil)
        #expect(store.blurStyle == .aestheticBlur)

        // Mutating selected b1 supports undo & redo cleanly
        store.selectAnnotation(id: b1.id)
        #expect(store.blurStyle == .solidMask)
        store.blurStyle = .syntheticMosaic
        store.applyLiveBlurStyle()
        #expect(store.document.annotations.first { $0.id == b1.id }?.blurStyle == .syntheticMosaic)
        store.undo()
        #expect(store.document.annotations.first { $0.id == b1.id }?.blurStyle == .solidMask)
        store.redo()
        #expect(store.document.annotations.first { $0.id == b1.id }?.blurStyle == .syntheticMosaic)
    }
}
