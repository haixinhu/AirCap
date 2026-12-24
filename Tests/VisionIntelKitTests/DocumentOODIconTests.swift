import AppKit
import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import VisionIntelKit

@Suite("DocumentOODIconTests", .serialized)
struct DocumentOODIconTests {
    private static func makeAntigravityUIImage() throws -> CGImage {
        let w = 1940, h = 660
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        func drawText(_ s: String, x: CGFloat, topY: CGFloat, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = NSColor(srgbRed: 0.25, green: 0.25, blue: 0.28, alpha: 1)) {
            let attr = NSAttributedString(string: s, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight),
                .foregroundColor: color
            ])
            let line = CTLineCreateWithAttributedString(attr)
            var asc: CGFloat = 0, desc: CGFloat = 0, lead: CGFloat = 0
            CTLineGetTypographicBounds(line, &asc, &desc, &lead)
            ctx.saveGState()
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: x, y: CGFloat(h) - topY - asc)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }

        func drawChevron(cx: CGFloat, cyTop: CGFloat, size: CGFloat = 14) {
            let cy = CGFloat(h) - cyTop
            ctx.saveGState()
            ctx.setStrokeColor(red: 0.55, green: 0.55, blue: 0.60, alpha: 1)
            ctx.setLineWidth(2.2)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: cx - size * 0.28, y: cy + size * 0.45))
            ctx.addLine(to: CGPoint(x: cx + size * 0.28, y: cy))
            ctx.addLine(to: CGPoint(x: cx - size * 0.28, y: cy - size * 0.45))
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Top-right user bubble
        let bubbleRect = CGRect(x: 1664, y: CGFloat(h) - 158, width: 142, height: 82)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: bubbleRect, cornerWidth: 41, cornerHeight: 41, transform: nil))
        ctx.setStrokeColor(red: 0.90, green: 0.90, blue: 0.91, alpha: 1)
        ctx.setLineWidth(2)
        ctx.strokePath()
        ctx.restoreGState()
        drawText("继续吧", x: 1696, topY: 102, size: 28)

        let muted = NSColor(srgbRed: 0.45, green: 0.45, blue: 0.48, alpha: 1)
        drawText("Worked for 12m", x: 286, topY: 185, size: 26, color: muted)
        drawChevron(cx: 500, cyTop: 201, size: 15)

        ctx.saveGState()
        ctx.setFillColor(red: 0.55, green: 0.55, blue: 0.60, alpha: 1)
        ctx.fillEllipse(in: CGRect(x: 290, y: CGFloat(h) - 252, width: 10, height: 10))
        ctx.restoreGState()
        drawText("0/5 steps", x: 312, topY: 232, size: 24, color: muted)

        ctx.saveGState()
        ctx.setStrokeColor(red: 0.85, green: 0.25, blue: 0.25, alpha: 1)
        ctx.setLineWidth(2.4)
        ctx.strokeEllipse(in: CGRect(x: 288, y: CGFloat(h) - 306, width: 24, height: 24))
        ctx.move(to: CGPoint(x: 300, y: CGFloat(h) - 288))
        ctx.addLine(to: CGPoint(x: 300, y: CGFloat(h) - 297))
        ctx.strokePath()
        ctx.fillEllipse(in: CGRect(x: 298.5, y: CGFloat(h) - 302, width: 3, height: 3))
        ctx.restoreGState()
        drawText("Error", x: 322, topY: 280, size: 26, weight: .semibold, color: NSColor(srgbRed: 0.20, green: 0.20, blue: 0.22, alpha: 1))

        drawText("Personal quota reached. Upgrade your subscription to increase your limit. Resets in 2h39m44s.", x: 286, topY: 320, size: 24)
        drawChevron(cx: 294, cyTop: 372, size: 14)
        drawText("Error ID: 64545ce3-eb8a-48fb-8f34-51d1788f553b-2015", x: 312, topY: 358, size: 22, color: muted)

        // Rounded bordered card containing diff stats and Review button
        let cardRect = CGRect(x: 272, y: CGFloat(h) - 488, width: 1534, height: 87)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: cardRect, cornerWidth: 16, cornerHeight: 16, transform: nil))
        ctx.setStrokeColor(red: 0.90, green: 0.90, blue: 0.91, alpha: 1)
        ctx.setLineWidth(2)
        ctx.strokePath()
        ctx.restoreGState()

        drawText("3 files with changes", x: 304, topY: 430, size: 24)
        drawText("+581", x: 545, topY: 430, size: 24, color: NSColor(srgbRed: 0.10, green: 0.62, blue: 0.34, alpha: 1))
        drawText("-128", x: 616, topY: 430, size: 24, color: NSColor(srgbRed: 0.85, green: 0.24, blue: 0.24, alpha: 1))
        drawChevron(cx: 688, cyTop: 444, size: 14)

        let pillRect = CGRect(x: 1636, y: CGFloat(h) - 470, width: 153, height: 52)
        ctx.saveGState()
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.addPath(pillPath)
        ctx.setFillColor(red: 245 / 255.0, green: 245 / 255.0, blue: 245 / 255.0, alpha: 1)
        ctx.fillPath()
        ctx.addPath(pillPath)
        ctx.setStrokeColor(red: 215 / 255.0, green: 215 / 255.0, blue: 218 / 255.0, alpha: 1)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.setStrokeColor(red: 0.42, green: 0.42, blue: 0.46, alpha: 1)
        ctx.setLineWidth(2.0)
        ctx.stroke(CGRect(x: 1658, y: CGFloat(h) - 452, width: 15, height: 19))
        ctx.move(to: CGPoint(x: 1653, y: CGFloat(h) - 438))
        ctx.addLine(to: CGPoint(x: 1653, y: CGFloat(h) - 457))
        ctx.addLine(to: CGPoint(x: 1668, y: CGFloat(h) - 457))
        ctx.strokePath()
        ctx.move(to: CGPoint(x: 1662, y: CGFloat(h) - 440))
        ctx.addLine(to: CGPoint(x: 1669, y: CGFloat(h) - 440))
        ctx.move(to: CGPoint(x: 1665.5, y: CGFloat(h) - 436.5))
        ctx.addLine(to: CGPoint(x: 1665.5, y: CGFloat(h) - 443.5))
        ctx.move(to: CGPoint(x: 1662, y: CGFloat(h) - 447))
        ctx.addLine(to: CGPoint(x: 1669, y: CGFloat(h) - 447))
        ctx.strokePath()
        ctx.restoreGState()
        drawText("Review", x: 1686, topY: 430, size: 24, weight: .medium, color: NSColor(srgbRed: 0.25, green: 0.25, blue: 0.28, alpha: 1))

        // Stylized A-logo SVG icon + 13h ago + real control sentence starting with "A "
        ctx.saveGState()
        ctx.setStrokeColor(red: 0.30, green: 0.30, blue: 0.34, alpha: 1)
        ctx.setLineWidth(3.0)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: CGPoint(x: 290, y: CGFloat(h) - 569))
        ctx.addQuadCurve(to: CGPoint(x: 302, y: CGFloat(h) - 546), control: CGPoint(x: 295, y: CGFloat(h) - 554))
        ctx.addQuadCurve(to: CGPoint(x: 314, y: CGFloat(h) - 569), control: CGPoint(x: 309, y: CGFloat(h) - 554))
        ctx.strokePath()
        ctx.restoreGState()
        drawText("13h ago", x: 328, topY: 546, size: 24, color: muted)
        drawText("A quick brown fox jumps over the lazy dog.", x: 750, topY: 546, size: 24, color: muted)

        return try #require(ctx.makeImage())
    }

    @Test("Cross-prior OOD edge stripping removes mutated icons while keeping real leading letters")
    func oodEdgeConsensusUnitChecks() {
        func checkLeading(_ primary: String, oracle: String) -> String? {
            guard let r = DocumentOCREngine.stripOODLeadingEdge(in: primary, range: primary.startIndex..<primary.endIndex, oracleText: oracle) else {
                return nil
            }
            return String(primary[r]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func checkTrailing(_ primary: String, oracle: String) -> String? {
            guard let r = DocumentOCREngine.stripOODTrailingEdge(in: primary, range: primary.startIndex..<primary.endIndex, oracleText: oracle) else {
                return nil
            }
            return String(primary[r]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // True icon mutations across priors -> stripped
        #expect(checkLeading("Л 13h ago", oracle: "A 13hago") == "13h ago")
        #expect(checkLeading("個 Review", oracle: "画 Review") == "Review")
        #expect(checkLeading("O Error", oracle: "① Error") == "Error")
        #expect(checkLeading("> Error ID: 64545ce3", oracle: "＞ErrorID:64545ce3") == "Error ID: 64545ce3")
        #expect(checkTrailing("Worked for 12m ›", oracle: "Worked for 12m>") == "Worked for 12m")
        #expect(checkTrailing("MacBook Pro ›", oracle: "MacBook Pro>") == "MacBook Pro")

        // Real sentences & identifiers where priors agree -> preserved (zero false positives)
        #expect(checkLeading("A quick brown fox jumps over the lazy dog.", oracle: "A quick brown foxjumps over the lazy dog.") == nil)
        #expect(checkLeading("I am ready", oracle: "I am ready") == nil)
        #expect(checkLeading("Use StripDiskStagingBuffer", oracle: "Use stripDiskstagingBuffer") == nil)
        #expect(checkTrailing("Hello world.", oracle: "Hello world.") == nil)
        #expect(checkTrailing("Ready?", oracle: "Ready?") == nil)
    }

    @Test("RecognizeDocumentsRequest + OOD consensus cleanly separates icons, card text, and controls")
    func endToEndAntigravityUISeparation() async throws {
        OCRService.clearCache()
        await OCRService.prewarmDocumentEngine()
        let img = try Self.makeAntigravityUIImage()
        let result = try await OCRService.recognize(image: img)
        let texts = result.blocks.map(\.sourceText)
        print("[doc-ocr] blocks(\(texts.count)):", texts)

        #expect(texts.contains("13h ago"))
        #expect(texts.contains("Review"))
        #expect(texts.contains("Error"))
        #expect(texts.contains("Worked for 12m"))
        #expect(texts.contains(where: { $0.contains("A quick brown fox") }))
        #expect(texts.contains("继续吧"))

        // Rounded card diff row must NOT be merged into the error prose/ID block
        let cardBlock = try #require(result.blocks.first(where: { $0.sourceText.contains("3 files with changes") }))
        #expect(!cardBlock.sourceText.contains("Error ID"))
        #expect(!cardBlock.sourceText.contains("Personal quota"))

        // Review pill rect must stay strictly right of the diff-file icon (x=1653..1673 -> norm maxX=0.8624)
        let reviewBlock = try #require(result.blocks.first(where: { $0.sourceText == "Review" }))
        #expect(reviewBlock.normalizedRect.minX >= 0.860)
    }
}
