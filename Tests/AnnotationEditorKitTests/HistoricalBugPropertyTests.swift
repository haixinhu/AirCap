import CoreGraphics
import Foundation
import Testing
@testable import AnnotationEditorKit

@Suite("HistoricalBugPropertyTests.AnnotationEditorKit")
struct AnnotationEditorHistoricalBugPropertyTests {
    // BEGIN_HISTORICAL_TEST:0c21c95
    @Test("0c21c95: crop and resetCrop restore outside and clipped blur privacy annotations")
    func historical_0c21c95_cropResetRestoresPrivacyAnnotations() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: 240, height: 160, bitsPerComponent: 8, bytesPerRow: 240 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for y in 0..<160 {
            ctx.setFillColor(y % 8 < 4 ? CGColor(srgbRed: 0.9, green: 0.2, blue: 0.2, alpha: 1) : CGColor(srgbRed: 0.1, green: 0.2, blue: 0.9, alpha: 1))
            ctx.fill(CGRect(x: 0, y: y, width: 240, height: 1))
        }
        let img = try #require(ctx.makeImage())
        for iter in 0..<12 {
            var doc = AnnotationDocument(image: img, scale: 1.0)
            let outsideBlur = Annotation(kind: .blur, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 70, y: 50), color: .red)
            let partialBlur = Annotation(kind: .blur, start: CGPoint(x: 60, y: 70), end: CGPoint(x: 140, y: 120), color: .red)
            doc.annotations = [outsideBlur, partialBlur]
            let cropRect = CGRect(x: 90 + (iter % 4) * 5, y: 60 + (iter % 3) * 5, width: 110, height: 80)
            try doc.crop(to: cropRect)
            #expect(doc.annotations.count == 1)
            doc.resetCrop()
            #expect(doc.canvasSize == CGSize(width: 240, height: 160))
            let rOut = try #require(doc.annotations.first { $0.id == outsideBlur.id })
            let rPart = try #require(doc.annotations.first { $0.id == partialBlur.id })
            #expect(abs(rOut.bounds.minX - 10) < 1e-4)
            #expect(abs(rOut.bounds.width - 60) < 1e-4)
            #expect(abs(rPart.bounds.minX - 60) < 1e-4)
            #expect(abs(rPart.bounds.width - 80) < 1e-4)
        }
    }
    // END_HISTORICAL_TEST:0c21c95

    // BEGIN_HISTORICAL_TEST:59b3ed5
    @Test("59b3ed5: union spotlight veil dims exterior while keeping overlapping spotlights bright")
    func historical_59b3ed5_unionSpotlightVeilPreservesOverlaps() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 320 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        let base = try #require(ctx.makeImage())

        for iter in 0..<10 {
            let dx = Double(iter * 4)
            let s1 = Annotation(kind: .spotlight, start: CGPoint(x: 60, y: 60), end: CGPoint(x: 180, y: 180), color: RGBAColor(red: 0, green: 0, blue: 0))
            let s2 = Annotation(kind: .spotlight, start: CGPoint(x: 110 + dx, y: 60), end: CGPoint(x: 230 + dx, y: 180), color: RGBAColor(red: 0, green: 0, blue: 0))
            var doc = AnnotationDocument(image: base, scale: 1.0)
            doc.annotations = [s1, s2]
            let rendered = try #require(AnnotationRenderer.render(document: doc))
            let data = try #require(rendered.dataProvider?.data)
            let ptr = try #require(CFDataGetBytePtr(data))
            func luma(_ x: Int, _ y: Int) -> Int {
                let o = y * rendered.bytesPerRow + x * 4
                return (Int(ptr[o]) + Int(ptr[o + 1]) + Int(ptr[o + 2])) / 3
            }
            #expect(luma(10, 10) < 160)
            #expect(luma(155, 120) > 235)
        }
    }
    // END_HISTORICAL_TEST:59b3ed5

    // BEGIN_HISTORICAL_TEST:e168614
    @Test("e168614: curved arrow resize clamps negative spans to >= 4pt and preserves anchor edge")
    func historical_e168614_curvedArrowResizeClamp() {
        for i in 0..<20 {
            let dy = Double(i * 3)
            let curved = Annotation(
                kind: .arrow,
                start: CGPoint(x: 40, y: 140 + dy),
                end: CGPoint(x: 240, y: 140 + dy),
                controlPoint: CGPoint(x: 140, y: 40 + dy)
            )
            let orig = curved.bounds

            let eastOvershot = AnnotationResizeGeometry.resize(curved, handle: .east, to: CGPoint(x: orig.minX - 50, y: orig.midY))
            #expect(abs(eastOvershot.bounds.minX - orig.minX) < 1e-6)
            #expect(eastOvershot.bounds.width >= 4.0)
            guard case .arrow(let controlPoint, _) = eastOvershot.payload else {
                Issue.record("Expected arrow payload")
                return
            }
            #expect(controlPoint != nil)

            let westOvershot = AnnotationResizeGeometry.resize(curved, handle: .west, to: CGPoint(x: orig.maxX + 50, y: orig.midY))
            #expect(abs(westOvershot.bounds.maxX - orig.maxX) < 1e-6)
            #expect(westOvershot.bounds.width >= 4.0)

            let southOvershot = AnnotationResizeGeometry.resize(curved, handle: .south, to: CGPoint(x: orig.midX, y: orig.minY - 50))
            #expect(abs(southOvershot.bounds.minY - orig.minY) < 1e-6)
            #expect(southOvershot.bounds.height >= 4.0)

            let northOvershot = AnnotationResizeGeometry.resize(curved, handle: .north, to: CGPoint(x: orig.midX, y: orig.maxY + 50))
            #expect(abs(northOvershot.bounds.maxY - orig.maxY) < 1e-6)
            #expect(northOvershot.bounds.height >= 4.0)

            let nwOvershot = AnnotationResizeGeometry.resize(curved, handle: .northWest, to: CGPoint(x: orig.maxX + 30, y: orig.maxY + 30))
            #expect(abs(nwOvershot.bounds.maxX - orig.maxX) < 1e-6)
            #expect(abs(nwOvershot.bounds.maxY - orig.maxY) < 1e-6)
            #expect(nwOvershot.bounds.width >= 4.0)
            #expect(nwOvershot.bounds.height >= 4.0)
        }
    }
    // END_HISTORICAL_TEST:e168614

    // BEGIN_HISTORICAL_TEST:887c828
    @Test("887c828: overlapping same-color highlighters are idempotent while distinct colors blend")
    func historical_887c828_highlighterIdempotence() throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: 220, height: 100, bitsPerComponent: 8, bytesPerRow: 220 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 220, height: 100))
        let base = try #require(ctx.makeImage())
        let yellow = RGBAColor(red: 1.0, green: 0.92, blue: 0.25, alpha: 1.0)
        let green = RGBAColor(red: 0.25, green: 0.92, blue: 0.50, alpha: 1.0)
        let pts = [CGPoint(x: 40, y: 50), CGPoint(x: 180, y: 50)]
        let h1 = Annotation(kind: .highlighter, start: pts[0], end: pts[1], color: yellow, lineWidth: 18, points: pts)
        let h2 = Annotation(kind: .highlighter, start: pts[0], end: pts[1], color: yellow, lineWidth: 18, points: pts)
        let h3 = Annotation(kind: .highlighter, start: pts[0], end: pts[1], color: green, lineWidth: 18, points: pts)

        var singleDoc = AnnotationDocument(image: base, scale: 1.0)
        singleDoc.annotations = [h1]
        var doubleDoc = AnnotationDocument(image: base, scale: 1.0)
        doubleDoc.annotations = [h1, h2]
        var mixedDoc = AnnotationDocument(image: base, scale: 1.0)
        mixedDoc.annotations = [h1, h3]

        let sImg = try #require(AnnotationRenderer.render(document: singleDoc))
        let dImg = try #require(AnnotationRenderer.render(document: doubleDoc))
        let mImg = try #require(AnnotationRenderer.render(document: mixedDoc))
        let sData = try #require(sImg.dataProvider?.data)
        let dData = try #require(dImg.dataProvider?.data)
        let mData = try #require(mImg.dataProvider?.data)
        let sPtr = try #require(CFDataGetBytePtr(sData))
        let dPtr = try #require(CFDataGetBytePtr(dData))
        let mPtr = try #require(CFDataGetBytePtr(mData))
        let offset = 50 * sImg.bytesPerRow + 110 * 4
        #expect(abs(Int(sPtr[offset]) - Int(dPtr[offset])) <= 1)
        #expect(abs(Int(sPtr[offset + 1]) - Int(dPtr[offset + 1])) <= 1)
        #expect(abs(Int(sPtr[offset + 2]) - Int(dPtr[offset + 2])) <= 1)
        #expect(abs(Int(sPtr[offset + 1]) - Int(mPtr[offset + 1])) > 12 || abs(Int(sPtr[offset]) - Int(mPtr[offset])) > 12)
    }
    // END_HISTORICAL_TEST:887c828

    // BEGIN_HISTORICAL_TEST:f9da798
    @Test("f9da798: straight arrows crossing opposite edge never collapse to zero span")
    func historical_f9da798_straightArrowCrossingClamp() {
        for i in 0..<30 {
            let offset = Double(i * 5)
            let hArrow = Annotation(kind: .arrow, start: CGPoint(x: 100, y: 120 + offset), end: CGPoint(x: 200, y: 120 + offset), color: .red)
            let crossedH = AnnotationResizeGeometry.resize(hArrow, handle: .west, to: CGPoint(x: 340, y: 120 + offset))
            #expect(crossedH.bounds.width >= 4.0)

            let vArrow = Annotation(kind: .arrow, start: CGPoint(x: 120 + offset, y: 100), end: CGPoint(x: 120 + offset, y: 200), color: .red)
            let crossedV = AnnotationResizeGeometry.resize(vArrow, handle: .north, to: CGPoint(x: 120 + offset, y: 340))
            #expect(crossedV.bounds.height >= 4.0)
        }
    }
    // END_HISTORICAL_TEST:f9da798
}
