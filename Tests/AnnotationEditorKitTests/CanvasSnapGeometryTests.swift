import CoreGraphics
import Testing
@testable import AnnotationEditorKit

@Test
func snapTranslationSnapsToCanvasCenterAndReportsFullCenterGuide() {
    let contentRect = CGRect(x: 40, y: 40, width: 400, height: 300) // center (240, 190)
    let moving = CGRect(x: 187, y: 136, width: 100, height: 100) // mid (237, 186) -> dx=+3, dy=+4

    let snap = CanvasSnapGeometry.snapTranslation(for: moving, contentRect: contentRect, otherBounds: [], threshold: 6.0)
    #expect(abs(snap.delta.dx - 3.0) < 1e-6)
    #expect(abs(snap.delta.dy - 4.0) < 1e-6)
    #expect(snap.guides.count == 2)

    let vGuide = snap.guides.first { $0.axis == .vertical }
    let hGuide = snap.guides.first { $0.axis == .horizontal }
    #expect(vGuide?.isCanvasCenter == true && vGuide?.position == 240)
    #expect(hGuide?.isCanvasCenter == true && hGuide?.position == 190)

    let far = CGRect(x: 170, y: 120, width: 100, height: 100) // mid (220, 170) -> outside threshold
    let noSnap = CanvasSnapGeometry.snapTranslation(for: far, contentRect: contentRect, otherBounds: [], threshold: 6.0)
    #expect(noSnap.delta == .zero)
    #expect(noSnap.guides.isEmpty)
}

@Test
func snapTranslationSnapsToSiblingEdgesAndRespectsDisabledThreshold() {
    let contentRect = CGRect(x: 0, y: 0, width: 800, height: 600)
    let sibling = CGRect(x: 100, y: 80, width: 120, height: 60) // minX=100, maxY=140
    let moving = CGRect(x: 104, y: 143, width: 80, height: 40) // minX=104 (dx=-4), minY=143 (dy=-3)

    let snap = CanvasSnapGeometry.snapTranslation(for: moving, contentRect: contentRect, otherBounds: [sibling], threshold: 6.0)
    #expect(abs(snap.delta.dx + 4.0) < 1e-6)
    #expect(abs(snap.delta.dy + 3.0) < 1e-6)
    #expect(snap.guides.count == 2)
    #expect(snap.guides.allSatisfy { !$0.isCanvasCenter })

    let bypassed = CanvasSnapGeometry.snapTranslation(for: moving, contentRect: contentRect, otherBounds: [sibling], threshold: 0)
    #expect(bypassed.delta == .zero)
    #expect(bypassed.guides.isEmpty)
}

@Test
func snapTranslationConvergesToNearestTwoSiblingsAndSupportsVelocityGating() {
    let contentRect = CGRect(x: 0, y: 0, width: 1200, height: 1200)
    let moving = CGRect(x: 104, y: 100, width: 60, height: 40) // mid (134, 120)
    let close1 = CGRect(x: 200, y: 110, width: 50, height: 40) // mid (225, 130) -> close, not aligned
    let close2 = CGRect(x: 20, y: 200, width: 50, height: 40)  // mid (45, 220) -> close, not aligned
    let farAligned = CGRect(x: 100, y: 900, width: 60, height: 40) // mid (130, 920) -> far, minX=100 aligned!

    let converged = CanvasSnapGeometry.snapTranslation(
        for: moving,
        contentRect: contentRect,
        otherBounds: [close1, close2, farAligned],
        threshold: 6.0,
        maxSiblingCandidates: 2
    )
    #expect(converged.delta == .zero)
    #expect(converged.guides.isEmpty)

    #expect(CanvasSnapGeometry.shouldSuppressSnap(speedPointsPerSecond: 300))
    #expect(!CanvasSnapGeometry.shouldSuppressSnap(speedPointsPerSecond: 120))
}
