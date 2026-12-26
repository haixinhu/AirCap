import AppKit
import AnnotationEditorKit
@testable import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import CoreImage
import CoreText
import os
import IntelligenceOverlayKit
import OutputAndCloudKit
import SwiftUI
import Testing
@testable import TranslationKit
@testable import VisionIntelKit
@testable import AirCapCore

private func makeSyntheticImage(width: Int, height: Int) throws -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw CaptureError.missingImage
    }
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let cg = ctx.makeImage() else {
        throw CaptureError.missingImage
    }
    return cg
}

extension UIInvariantTests {
    @MainActor
    @Suite(.serialized)
    struct IntelligenceExitAndWorkflowTests {
        private func pumpMainRunLoopOnce() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }

        private func makeIsolatedStore() -> (store: CaptureStore, prefs: AppPreferences, cleanup: () -> Void) {
            let suiteName = "AirCap.IntelWorkflow.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName) ?? .standard
            let prefs = AppPreferences(defaults: defaults)
            let store = CaptureStore(preferences: prefs)
            let cleanup = {
                store.resetOutputHandlersToDefault()
                store.pinnedManager.closeAll()
                store.handleEditorSessionEnded()
                defaults.removePersistentDomain(forName: suiteName)
            }
            return (store, prefs, cleanup)
        }
    @Test
    func pinnedPanelClosesOnEscapeAndCommandW() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let manager = PinnedWindowManager()
        defer { manager.closeAll() }

        let image = try makeSyntheticImage(width: 240, height: 120)
        let escEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))

        let panel1 = manager.present(image: image, scale: 1)
        #expect(manager.panelCount == 1)
        #expect(panel1.performKeyEquivalent(with: escEvent))
        #expect(manager.panelCount == 0)

        let panel2 = manager.present(image: image, scale: 1)
        #expect(manager.panelCount == 1)
        panel2.cancelOperation(nil)
        #expect(manager.panelCount == 0)
    }

    @Test
    func pinnedPanelAllowsClosingNarrowSingleLineImagesUnder40ptHeight() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let manager = PinnedWindowManager()
        defer { manager.closeAll() }

        let narrowImage = try makeSyntheticImage(width: 180, height: 24)
        let panel = manager.present(image: narrowImage, scale: 1)
        #expect(manager.panelCount == 1)
        panel.cancelOperation(nil)
        #expect(manager.panelCount == 0)
    }

    @Test
    func editorCanvasExitsTranslationOnEscapeAndYieldsCopyOnlyWhenTextSelected() throws {
        let image = try makeSyntheticImage(width: 320, height: 200)
        let store = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        let canvas = EditorCanvasView()
        canvas.frame = NSRect(x: 0, y: 0, width: 320, height: 200)

        let rect = Annotation(kind: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 160, y: 120))
        store.addAnnotation(rect)
        store.selectAnnotation(id: nil)

        #expect(!store.shouldYieldCopyShortcut)
        store.overlayState.liveTextSelectedText = "selected snippet"
        #expect(store.shouldYieldCopyShortcut)
        store.overlayState.liveTextSelectedText = ""
        #expect(!store.shouldYieldCopyShortcut)

        store.setTranslationActive(true)
        #expect(store.isTranslationActive)
        let mirrorCanvas = EditorCanvasView()
        mirrorCanvas.store = store
        mirrorCanvas.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        mirrorCanvas.cancelOperation(nil)
        #expect(!store.isTranslationActive)
        #expect(!store.isLiveTextActive)
    }

    @Test
    func captureQuickOCRCopiesMergedTextSilentlyByDefaultAndToastsWhenEnabledOrFailed() async throws {
        let env = makeIsolatedStore()
        let store = env.store
        let prefs = env.prefs
        defer { env.cleanup() }

        let sample = try makeSyntheticImage(width: 240, height: 80)
        var copiedText: String?
        var toastMessages: [(String, Bool)] = []

        store.quickRegionHandler = {
            CapturedImage(image: sample, scale: 1, displayID: nil, sourceName: "快速区域", elapsed: nil)
        }
        store.quickOCRHandler = { _ in
            "第一行中文\n第二行中文\n\nHello\nworld"
        }
        store.pasteboardTextCopyHandler = { text in
            copiedText = text
        }
        store.quickToastHandler = { message, isError in
            toastMessages.append((message, isError))
        }

        // Default: silent copy, zero success toast
        prefs.showQuickOCRToast = false
        await store.captureQuickOCR()
        #expect(copiedText == "第一行中文第二行中文\n\nHello world")
        #expect(store.pinnedCount == 0)
        #expect(!store.isCapturing)
        #expect(toastMessages.isEmpty)

        // When enabled in Settings: toast fires
        prefs.showQuickOCRToast = true
        await store.captureQuickOCR()
        #expect(toastMessages.count == 1)
        #expect(toastMessages.first?.1 == false)

        // Empty OCR result always surfaces an error toast even when showQuickOCRToast is false
        prefs.showQuickOCRToast = false
        toastMessages.removeAll()
        store.quickOCRHandler = { _ in "   " }
        await store.captureQuickOCR()
        #expect(toastMessages.count == 1)
        #expect(toastMessages.first?.1 == true)
    }

    private struct ColorLabMetrics {
        let r: Double
        let g: Double
        let b: Double
        let hex: String
        let L: Double
        let a: Double
        let bStar: Double
        let chroma: Double
        let hue: Double

        static func fromSRGB(r: Double, g: Double, b: Double) -> ColorLabMetrics {
            func linearize(_ c: Double) -> Double {
                let x = min(1.0, max(0.0, c))
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            let rl = linearize(r), gl = linearize(g), bl = linearize(b)
            let x = (rl * 0.4124564 + gl * 0.3575761 + bl * 0.1804375) / 0.95047
            let y = (rl * 0.2126729 + gl * 0.7151522 + bl * 0.0721750) / 1.00000
            let z = (rl * 0.0193339 + gl * 0.1191920 + bl * 0.9503041) / 1.08883
            func f(_ t: Double) -> Double {
                t > 0.008856 ? pow(t, 1.0 / 3.0) : (7.787 * t + 16.0 / 116.0)
            }
            let fx = f(x), fy = f(y), fz = f(z)
            let L = 116.0 * fy - 16.0
            let a = 500.0 * (fx - fy)
            let bStar = 200.0 * (fy - fz)
            let chroma = hypot(a, bStar)
            var hue = atan2(bStar, a) * 180.0 / .pi
            if hue < 0 { hue += 360.0 }
            let hex = String(
                format: "#%02X%02X%02X",
                max(0, min(255, Int((r * 255.0).rounded()))),
                max(0, min(255, Int((g * 255.0).rounded()))),
                max(0, min(255, Int((b * 255.0).rounded())))
            )
            return ColorLabMetrics(r: r, g: g, b: b, hex: hex, L: L, a: a, bStar: bStar, chroma: chroma, hue: hue)
        }

        func deltaE76(to other: ColorLabMetrics) -> Double {
            sqrt(pow(L - other.L, 2) + pow(a - other.a, 2) + pow(bStar - other.bStar, 2))
        }
    }

    private static func wcagContrast(_ a: ColorLabMetrics, _ b: ColorLabMetrics) -> Double {
        let l1 = PixelColorSampler.relativeLuminance(red: a.r, green: a.g, blue: a.b)
        let l2 = PixelColorSampler.relativeLuminance(red: b.r, green: b.g, blue: b.b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private static func sampleSRGBPixel(from image: CGImage, x: Int, yTopDown: Int) throws -> ColorLabMetrics {
        let sampled = try #require(PixelColorSampler.sampleUncached(from: image, pixelX: x, pixelY: yTopDown))
        return ColorLabMetrics.fromSRGB(
            r: Double(sampled.red) / 255.0,
            g: Double(sampled.green) / 255.0,
            b: Double(sampled.blue) / 255.0
        )
    }

    private static func drawProofText(
        _ text: String,
        at origin: CGPoint,
        size: CGFloat,
        weight: NSFont.Weight,
        color: CGColor,
        in cg: CGContext
    ) {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let line = CTLineCreateWithAttributedString(attr)
        cg.saveGState()
        cg.textMatrix = .identity
        cg.textPosition = origin
        CTLineDraw(line, cg)
        cg.restoreGState()
    }

    private static func makeHighlighterSurfaceCard(
        width: Int,
        height: Int,
        bg: (Double, Double, Double),
        ink: (Double, Double, Double),
        presets: [InlineAnnotationColorPicker.PresetColor],
        sampleLabelPrefix: String
    ) throws -> (base: CGImage, annotations: [Annotation], probePoints: [(bgX: Int, inkX: Int, yTopDown: Int)]) {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let cg = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CaptureError.missingImage
        }
        cg.setFillColor(CGColor(srgbRed: bg.0, green: bg.1, blue: bg.2, alpha: 1))
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let inkCG = CGColor(srgbRed: ink.0, green: ink.1, blue: ink.2, alpha: 1)
        var annotations: [Annotation] = []
        var probes: [(Int, Int, Int)] = []

        for (idx, preset) in presets.enumerated() {
            // Top-down doc coordinates for AnnotationDocument
            let rowTop = 26 + idx * 54
            let rectTopDown = CGRect(x: 20, y: Double(rowTop), width: Double(width - 40), height: 28)
            // CoreGraphics bottom-up coordinates for text drawing
            let rowBottomY = CGFloat(height) - CGFloat(rowTop + 28)
            let srgb = try #require(NSColor(preset.color).usingColorSpace(.sRGB))
            let swatchLab = ColorLabMetrics.fromSRGB(
                r: Double(srgb.redComponent),
                g: Double(srgb.greenComponent),
                b: Double(srgb.blueComponent)
            )
            // Solid ink reference block on the right (inside highlight) for exact ink pixel probing,
            // plus crisp real San Francisco typography on the left.
            drawProofText(
                "\(sampleLabelPrefix)  \(preset.name)  \(swatchLab.hex)  —  The quick brown fox jumps over 12345",
                at: CGPoint(x: 30, y: rowBottomY + 8),
                size: 13.5,
                weight: .medium,
                color: inkCG,
                in: cg
            )
            // Small crisp glyph bar ("Aa" stroke thickness reference) at x = width - 46 .. width - 34
            cg.setFillColor(inkCG)
            cg.fill(CGRect(x: width - 48, y: Int(rowBottomY) + 9, width: 10, height: 10))

            let ann = Annotation(
                kind: .highlighter,
                start: CGPoint(x: rectTopDown.minX, y: rectTopDown.midY),
                end: CGPoint(x: rectTopDown.maxX, y: rectTopDown.midY),
                color: RGBAColor(
                    red: Double(srgb.redComponent),
                    green: Double(srgb.greenComponent),
                    blue: Double(srgb.blueComponent),
                    alpha: 1.0
                ),
                lineWidth: 24,
                highlightRects: [rectTopDown]
            )
            annotations.append(ann)
            // Probe pure highlighted background at x = width - 80 (clear of text) and solid ink at x = width - 43
            probes.append((bgX: width - 80, inkX: width - 43, yTopDown: rowTop + 14))
        }

        let base = try #require(cg.makeImage())
        return (base, annotations, probes)
    }

    private static func exportHighlighterProofSheet(
        to path: String,
        title: String,
        subtitle: String,
        presets: [InlineAnnotationColorPicker.PresetColor],
        lightRendered: CGImage,
        grayRendered: CGImage,
        darkRendered: CGImage,
        lightRows: [(out: ColorLabMetrics, dE: Double, wcag: Double)],
        grayRows: [(out: ColorLabMetrics, dE: Double, wcag: Double)],
        darkRows: [(out: ColorLabMetrics, dE: Double, wcag: Double)]
    ) throws {
        let cardW = lightRendered.width
        let cardH = lightRendered.height
        let margin = 28
        let gap = 22
        let sheetW = margin * 2 + cardW * 2 + gap
        let headerH = 112
        let cardHeaderH = 26
        let sheetH = headerH + cardHeaderH + cardH + 26 + cardHeaderH + cardH + margin

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let cg = CGContext(
            data: nil,
            width: sheetW,
            height: sheetH,
            bitsPerComponent: 8,
            bytesPerRow: sheetW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CaptureError.missingImage
        }

        // Clean neutral presentation backdrop
        cg.setFillColor(CGColor(srgbRed: 0.945, green: 0.953, blue: 0.969, alpha: 1))
        cg.fill(CGRect(x: 0, y: 0, width: sheetW, height: sheetH))

        // Header title + subtitle
        drawProofText(
            title,
            at: CGPoint(x: margin, y: sheetH - 40),
            size: 20,
            weight: .bold,
            color: CGColor(srgbRed: 0.07, green: 0.09, blue: 0.14, alpha: 1),
            in: cg
        )
        drawProofText(
            subtitle,
            at: CGPoint(x: margin, y: sheetH - 64),
            size: 12.5,
            weight: .regular,
            color: CGColor(srgbRed: 0.34, green: 0.38, blue: 0.45, alpha: 1),
            in: cg
        )

        // Swatch toolbar pills (Light & Dark chrome)
        for (pIdx, isDarkPill) in [false, true].enumerated() {
            let pillW: CGFloat = 218
            let pillH: CGFloat = 34
            let px = CGFloat(sheetW - margin) - CGFloat(2 - pIdx) * pillW - CGFloat(1 - pIdx) * 12
            let py = CGFloat(sheetH - 64)
            let pillRect = CGRect(x: px, y: py, width: pillW, height: pillH)
            cg.setFillColor(isDarkPill ? CGColor(srgbRed: 0.14, green: 0.14, blue: 0.16, alpha: 1) : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            cg.addPath(CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil))
            cg.fillPath()
            cg.setStrokeColor(CGColor(srgbRed: isDarkPill ? 1 : 0, green: isDarkPill ? 1 : 0, blue: isDarkPill ? 1 : 0, alpha: 0.14))
            cg.setLineWidth(1)
            cg.addPath(CGPath(roundedRect: pillRect, cornerWidth: 10, cornerHeight: 10, transform: nil))
            cg.strokePath()
            drawProofText(
                isDarkPill ? "Dark" : "Light",
                at: CGPoint(x: pillRect.minX + 10, y: pillRect.midY - 4.5),
                size: 10,
                weight: .semibold,
                color: CGColor(srgbRed: isDarkPill ? 0.72 : 0.42, green: isDarkPill ? 0.74 : 0.45, blue: isDarkPill ? 0.78 : 0.50, alpha: 1),
                in: cg
            )
            for (i, preset) in presets.enumerated() {
                let srgb = try #require(NSColor(preset.color).usingColorSpace(.sRGB))
                let cx = pillRect.minX + 60 + CGFloat(i) * 32
                let dot = CGRect(x: cx - 9.5, y: pillRect.midY - 9.5, width: 19, height: 19)
                cg.setFillColor(CGColor(srgbRed: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent, alpha: 1))
                cg.fillEllipse(in: dot)
                cg.setStrokeColor(i == 0 ? CGColor(srgbRed: 0.04, green: 0.52, blue: 1.0, alpha: 1) : CGColor(srgbRed: isDarkPill ? 1 : 0, green: isDarkPill ? 1 : 0, blue: isDarkPill ? 1 : 0, alpha: 0.25))
                cg.setLineWidth(i == 0 ? 2.2 : 0.8)
                cg.strokeEllipse(in: dot)
            }
        }

        func placeCard(
            image: CGImage,
            label: String,
            x: Int,
            y: Int,
            rows: [(out: ColorLabMetrics, dE: Double, wcag: Double)],
            isDark: Bool
        ) {
            drawProofText(
                label,
                at: CGPoint(x: x, y: y + cardH + 8),
                size: 12.5,
                weight: .semibold,
                color: CGColor(srgbRed: 0.18, green: 0.21, blue: 0.28, alpha: 1),
                in: cg
            )
            let rect = CGRect(x: x, y: y, width: cardW, height: cardH)
            cg.saveGState()
            let clip = CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil)
            cg.addPath(clip)
            cg.clip()
            cg.draw(image, in: rect)
            cg.restoreGState()
            cg.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.12))
            cg.setLineWidth(1)
            cg.addPath(clip)
            cg.strokePath()

            // Stamp real measured pixel readouts beneath each highlight bar
            for (idx, row) in rows.enumerated() {
                let rowTop = 26 + idx * 54
                let lineY = CGFloat(y + cardH) - CGFloat(rowTop + 42)
                let readout = String(
                    format: "Composited: %@   C* = %.1f   ΔE = %.1f   WCAG = %.2f:1",
                    row.out.hex,
                    row.out.chroma,
                    row.dE,
                    row.wcag
                )
                drawProofText(
                    readout,
                    at: CGPoint(x: CGFloat(x + 28), y: lineY),
                    size: 10.5,
                    weight: .medium,
                    color: CGColor(
                        srgbRed: isDark ? 0.68 : 0.36,
                        green: isDark ? 0.71 : 0.40,
                        blue: isDark ? 0.76 : 0.46,
                        alpha: 1
                    ),
                    in: cg
                )
            }
        }

        let topCardY = sheetH - headerH - cardHeaderH - cardH
        let botCardY = topCardY - 26 - cardHeaderH - cardH
        placeCard(image: lightRendered, label: "1. Light Paper (#FFFFFF) · Black Ink (#000000) · Real AnnotationRenderer Output", x: margin, y: topCardY, rows: lightRows, isDark: false)
        placeCard(image: darkRendered, label: "2. Dark Surface (#1E1E1E) · White Ink (#FFFFFF) · Real AnnotationRenderer Output", x: margin + cardW + gap, y: topCardY, rows: darkRows, isDark: true)
        placeCard(image: grayRendered, label: "3. macOS Light UI (#F5F5F7) · #1D1D1F Text · Real AnnotationRenderer Output", x: margin, y: botCardY, rows: grayRows, isDark: false)

        // Summary metrics box in bottom-right slot
        let summaryRect = CGRect(x: margin + cardW + gap, y: botCardY, width: cardW, height: cardH)
        cg.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        let summaryPath = CGPath(roundedRect: summaryRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
        cg.addPath(summaryPath)
        cg.fillPath()
        cg.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.12))
        cg.setLineWidth(1)
        cg.addPath(summaryPath)
        cg.strokePath()
        drawProofText(
            "4. Empirical Pixel Telemetry (Measured Directly From Composited PNGs)",
            at: CGPoint(x: margin + cardW + gap, y: botCardY + cardH + 8),
            size: 12.5,
            weight: .semibold,
            color: CGColor(srgbRed: 0.18, green: 0.21, blue: 0.28, alpha: 1),
            in: cg
        )
        drawProofText(
            "Preset        Swatch     Light Out (C* / WCAG)        Dark Out (C* / WCAG)",
            at: CGPoint(x: summaryRect.minX + 18, y: summaryRect.maxY - 34),
            size: 11,
            weight: .bold,
            color: CGColor(srgbRed: 0.22, green: 0.26, blue: 0.34, alpha: 1),
            in: cg
        )
        for (idx, preset) in presets.enumerated() {
            let srgb = try #require(NSColor(preset.color).usingColorSpace(.sRGB))
            let sw = ColorLabMetrics.fromSRGB(r: Double(srgb.redComponent), g: Double(srgb.greenComponent), b: Double(srgb.blueComponent))
            let lr = lightRows[idx]
            let dr = darkRows[idx]
            let rowY = summaryRect.maxY - 68 - CGFloat(idx) * 44
            let dot = CGRect(x: summaryRect.minX + 18, y: rowY - 3, width: 14, height: 14)
            cg.setFillColor(CGColor(srgbRed: srgb.redComponent, green: srgb.greenComponent, blue: srgb.blueComponent, alpha: 1))
            cg.fillEllipse(in: dot)
            cg.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.22))
            cg.setLineWidth(0.8)
            cg.strokeEllipse(in: dot)
            let line = String(
                format: "%@  %@ (C*%.0f)  →  %@ (C*%.1f / %.2f)   %@ (C*%.1f / %.2f)",
                preset.name,
                sw.hex,
                sw.chroma,
                lr.out.hex,
                lr.out.chroma,
                lr.wcag,
                dr.out.hex,
                dr.out.chroma,
                dr.wcag
            )
            drawProofText(
                line,
                at: CGPoint(x: summaryRect.minX + 40, y: rowY),
                size: 10.5,
                weight: .medium,
                color: CGColor(srgbRed: 0.12, green: 0.15, blue: 0.22, alpha: 1),
                in: cg
            )
        }

        let outImg = try #require(cg.makeImage())
        let rep = NSBitmapImageRep(cgImage: outImg)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path))
    }

    @Test
    func highlighterEditorialPresetsAndDefaultColorMaintainWCAGAAAContrast() async throws {
        let presets = InlineAnnotationColorPicker.highlighterPresets
        #expect(presets.count == 5)

        let cardW = 620
        let cardH = 304
        let lightSpec = try Self.makeHighlighterSurfaceCard(
            width: cardW, height: cardH, bg: (1.0, 1.0, 1.0), ink: (0.0, 0.0, 0.0), presets: presets, sampleLabelPrefix: "Highlight"
        )
        let graySpec = try Self.makeHighlighterSurfaceCard(
            width: cardW, height: cardH, bg: (245.0 / 255.0, 245.0 / 255.0, 247.0 / 255.0), ink: (29.0 / 255.0, 29.0 / 255.0, 31.0 / 255.0), presets: presets, sampleLabelPrefix: "Highlight"
        )
        let darkSpec = try Self.makeHighlighterSurfaceCard(
            width: cardW, height: cardH, bg: (30.0 / 255.0, 30.0 / 255.0, 30.0 / 255.0), ink: (1.0, 1.0, 1.0), presets: presets, sampleLabelPrefix: "Highlight"
        )

        let lightRendered = try await AnnotationRenderer.renderOffscreen(
            document: AnnotationDocument(image: lightSpec.base, scale: 1, annotations: lightSpec.annotations)
        )
        let grayRendered = try await AnnotationRenderer.renderOffscreen(
            document: AnnotationDocument(image: graySpec.base, scale: 1, annotations: graySpec.annotations)
        )
        let darkRendered = try await AnnotationRenderer.renderOffscreen(
            document: AnnotationDocument(image: darkSpec.base, scale: 1, annotations: darkSpec.annotations)
        )

        let whiteLab = ColorLabMetrics.fromSRGB(r: 1, g: 1, b: 1)
        let grayLab = ColorLabMetrics.fromSRGB(r: 245.0 / 255.0, g: 245.0 / 255.0, b: 247.0 / 255.0)
        let darkLab = ColorLabMetrics.fromSRGB(r: 30.0 / 255.0, g: 30.0 / 255.0, b: 30.0 / 255.0)

        var lightRows: [(out: ColorLabMetrics, dE: Double, wcag: Double)] = []
        var grayRows: [(out: ColorLabMetrics, dE: Double, wcag: Double)] = []
        var darkRows: [(out: ColorLabMetrics, dE: Double, wcag: Double)] = []

        let tag = ProcessInfo.processInfo.environment["AIRCAP_HIGHLIGHTER_PROOF_TAG"] ?? "AFTER"
        for (idx, preset) in presets.enumerated() {
            let srgb = try #require(NSColor(preset.color).usingColorSpace(.sRGB))
            let swatch = ColorLabMetrics.fromSRGB(r: Double(srgb.redComponent), g: Double(srgb.greenComponent), b: Double(srgb.blueComponent))

            let lp = lightSpec.probePoints[idx]
            let lBg = try Self.sampleSRGBPixel(from: lightRendered, x: lp.bgX, yTopDown: lp.yTopDown)
            let lInk = try Self.sampleSRGBPixel(from: lightRendered, x: lp.inkX, yTopDown: lp.yTopDown)
            let lCR = Self.wcagContrast(lBg, lInk)
            let lDE = lBg.deltaE76(to: whiteLab)
            lightRows.append((lBg, lDE, lCR))

            let gp = graySpec.probePoints[idx]
            let gBg = try Self.sampleSRGBPixel(from: grayRendered, x: gp.bgX, yTopDown: gp.yTopDown)
            let gInk = try Self.sampleSRGBPixel(from: grayRendered, x: gp.inkX, yTopDown: gp.yTopDown)
            let gCR = Self.wcagContrast(gBg, gInk)
            let gDE = gBg.deltaE76(to: grayLab)
            grayRows.append((gBg, gDE, gCR))

            let dp = darkSpec.probePoints[idx]
            let dBg = try Self.sampleSRGBPixel(from: darkRendered, x: dp.bgX, yTopDown: dp.yTopDown)
            let dInk = try Self.sampleSRGBPixel(from: darkRendered, x: dp.inkX, yTopDown: dp.yTopDown)
            let dCR = Self.wcagContrast(dBg, dInk)
            let dDE = dBg.deltaE76(to: darkLab)
            darkRows.append((dBg, dDE, dCR))

            #expect(swatch.chroma >= 44.0, "Preset \(preset.name) swatch should be vivid CleanShot marker chroma, got C*=\(swatch.chroma)")
            #expect(lInk.r < 0.08 && lInk.g < 0.08 && lInk.b < 0.08, "Black text ink under .multiply must remain crisp black for \(preset.name)")
            #expect(lCR >= 11.0, "Light-paper black-text contrast for \(preset.name) regressed: \(lCR)")
            #expect(lBg.chroma >= 35.0, "Light-paper composited chroma for \(preset.name) too washed-out: \(lBg.chroma)")
            #expect(lDE >= 40.0, "Light-paper tint delta for \(preset.name) too faint: \(lDE)")

            #expect(gCR >= 8.0, "macOS #F5F5F7 UI text contrast for \(preset.name) below AAA: \(gCR)")
            #expect(gDE >= 40.0, "macOS #F5F5F7 tint delta for \(preset.name) too faint: \(gDE)")

            #expect(dInk.r > 0.94 && dInk.g > 0.94 && dInk.b > 0.94, "White text ink under .screen must remain crisp white for \(preset.name)")
            #expect(dCR >= 7.0, "Dark-surface white-text contrast for \(preset.name) below WCAG AAA 7.0: \(dCR)")
            #expect(dBg.chroma >= 23.0, "Dark-surface composited chroma for \(preset.name) turned muddy/gray: \(dBg.chroma)")
            #expect(dDE >= 32.0, "Dark-surface tint delta for \(preset.name) too faint: \(dDE)")

            if idx == 0 {
                #expect(swatch.hex == "#FFE01B")
                #expect(swatch.chroma >= 80.0)
                #expect(lBg.chroma >= 73.0)
            }
            if ProcessInfo.processInfo.environment["AIRCAP_EXPORT_HIGHLIGHTER_PROOF_PNG"] != nil {
                print("[\(tag)] \(preset.name) swatch=\(swatch.hex) sRGB=(\(String(format: "%.3f,%.3f,%.3f", swatch.r, swatch.g, swatch.b))) C*=\(String(format: "%.1f", swatch.chroma)) | Light=\(lBg.hex) C*=\(String(format: "%.1f", lBg.chroma)) dE=\(String(format: "%.1f", lDE)) WCAG=\(String(format: "%.2f", lCR)) | Gray=\(gBg.hex) dE=\(String(format: "%.1f", gDE)) WCAG=\(String(format: "%.2f", gCR)) | Dark=\(dBg.hex) C*=\(String(format: "%.1f", dBg.chroma)) dE=\(String(format: "%.1f", dDE)) WCAG=\(String(format: "%.2f", dCR))")
            }
        }

        if let outPath = ProcessInfo.processInfo.environment["AIRCAP_EXPORT_HIGHLIGHTER_PROOF_PNG"] {
            let title = tag == "BEFORE"
                ? "BEFORE — Legacy Pastel Presets + Fixed 0.78 / 0.32 Compositing"
                : "AFTER — CleanShot X Vivid Marker Palette + Luminance/Chroma-Calibrated Spec"
            let subtitle = tag == "BEFORE"
                ? "Pre-diluted pastels double-wash on white paper and inject gray fog under .screen on dark mode"
                : "High-chroma marker pigments with continuous luminance-calibrated .multiply and fog-stripped .screen"
            try Self.exportHighlighterProofSheet(
                to: outPath,
                title: title,
                subtitle: subtitle,
                presets: presets,
                lightRendered: lightRendered,
                grayRendered: grayRendered,
                darkRendered: darkRendered,
                lightRows: lightRows,
                grayRows: grayRows,
                darkRows: darkRows
            )
        }

        let image = try makeSyntheticImage(width: 120, height: 80)
        let store = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        store.selectTool(.highlighter)
        let selected = NSColor(store.inspectorState.color).usingColorSpace(.sRGB)
        let firstPreset = NSColor(presets[0].color).usingColorSpace(.sRGB)
        #expect(selected != nil && firstPreset != nil)
        if let selected, let firstPreset {
            #expect(abs(selected.redComponent - firstPreset.redComponent) < 0.01)
            #expect(abs(selected.greenComponent - firstPreset.greenComponent) < 0.01)
            #expect(abs(selected.blueComponent - firstPreset.blueComponent) < 0.01)
        }
    }

    @Test
    func highlighterRenderingSpecEnsuresCustomColorSafetyContinuityAndGPUCompositingParity() async throws {
        // 1. Custom color stress test (deep dark colors + neutral gray) on real rendered Light & Dark cards
        let customPresets: [InlineAnnotationColorPicker.PresetColor] = [
            .init(name: "CustomRed", color: Color(.sRGB, red: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0, opacity: 1)),
            .init(name: "CustomBlue", color: Color(.sRGB, red: 0.0, green: 85.0 / 255.0, blue: 204.0 / 255.0, opacity: 1)),
            .init(name: "CustomForest", color: Color(.sRGB, red: 21.0 / 255.0, green: 128.0 / 255.0, blue: 61.0 / 255.0, opacity: 1)),
            .init(name: "CustomTeal", color: Color(.sRGB, red: 6.0 / 255.0, green: 214.0 / 255.0, blue: 160.0 / 255.0, opacity: 1)),
            .init(name: "CustomGray", color: Color(.sRGB, red: 142.0 / 255.0, green: 142.0 / 255.0, blue: 147.0 / 255.0, opacity: 1))
        ]
        let lightSpec = try Self.makeHighlighterSurfaceCard(
            width: 620, height: 304, bg: (1, 1, 1), ink: (0, 0, 0), presets: customPresets, sampleLabelPrefix: "Custom"
        )
        let darkSpec = try Self.makeHighlighterSurfaceCard(
            width: 620, height: 304, bg: (30.0 / 255.0, 30.0 / 255.0, 30.0 / 255.0), ink: (1, 1, 1), presets: customPresets, sampleLabelPrefix: "Custom"
        )
        let lightImg = try await AnnotationRenderer.renderOffscreen(
            document: AnnotationDocument(image: lightSpec.base, scale: 1, annotations: lightSpec.annotations)
        )
        let darkImg = try await AnnotationRenderer.renderOffscreen(
            document: AnnotationDocument(image: darkSpec.base, scale: 1, annotations: darkSpec.annotations)
        )
        for idx in customPresets.indices {
            let lBg = try Self.sampleSRGBPixel(from: lightImg, x: lightSpec.probePoints[idx].bgX, yTopDown: lightSpec.probePoints[idx].yTopDown)
            let lInk = try Self.sampleSRGBPixel(from: lightImg, x: lightSpec.probePoints[idx].inkX, yTopDown: lightSpec.probePoints[idx].yTopDown)
            let dBg = try Self.sampleSRGBPixel(from: darkImg, x: darkSpec.probePoints[idx].bgX, yTopDown: darkSpec.probePoints[idx].yTopDown)
            let dInk = try Self.sampleSRGBPixel(from: darkImg, x: darkSpec.probePoints[idx].inkX, yTopDown: darkSpec.probePoints[idx].yTopDown)
            #expect(Self.wcagContrast(lBg, lInk) >= 10.5, "Custom \(customPresets[idx].name) light WCAG must stay >= 10.5")
            #expect(Self.wcagContrast(dBg, dInk) >= 7.0, "Custom \(customPresets[idx].name) dark WCAG must stay AAA >= 7.0")
            if idx == 4 {
                #expect(dBg.chroma < 3.0, "Neutral custom gray must stay achromatic on dark surface")
            }
        }

        // 2. Smooth continuity across saturation sweep (no sudden jumps when dragging color picker)
        var prevDark = HighlighterRenderingSpec.resolve(for: RGBAColor(red: 0.7, green: 0.7, blue: 0.7), isDarkSurface: true)
        for step in 1...50 {
            let s = Double(step) / 50.0
            let sample = RGBAColor(red: 0.7 + 0.3 * s, green: 0.7 - 0.5 * s, blue: 0.7 - 0.4 * s)
            let cur = HighlighterRenderingSpec.resolve(for: sample, isDarkSurface: true)
            #expect(abs(cur.alpha - prevDark.alpha) < 0.04)
            #expect(abs(cur.fillColor.red - prevDark.fillColor.red) < 0.08)
            #expect(abs(cur.fillColor.green - prevDark.fillColor.green) < 0.08)
            #expect(abs(cur.fillColor.blue - prevDark.fillColor.blue) < 0.08)
            prevDark = cur
        }

        // 3. Bit-exact parity between CGContext export and CoreImage GPU overlay (AreaSelectionView rawHighlighterFill: true)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ciCtx = CIContext(options: [.workingColorSpace: cs, .outputColorSpace: cs])
        for preset in InlineAnnotationColorPicker.highlighterPresets {
            let srgb = try #require(NSColor(preset.color).usingColorSpace(.sRGB))
            let color = RGBAColor(red: Double(srgb.redComponent), green: Double(srgb.greenComponent), blue: Double(srgb.blueComponent))
            for isDark in [false, true] {
                let bgCh = isDark ? 30.0 / 255.0 : 1.0
                let bgCtx = try #require(CGContext(
                    data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                bgCtx.setFillColor(CGColor(srgbRed: bgCh, green: bgCh, blue: bgCh, alpha: 1))
                bgCtx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
                let bgImg = try #require(bgCtx.makeImage())

                let hl = Annotation(
                    kind: .highlighter,
                    start: CGPoint(x: 4, y: 16),
                    end: CGPoint(x: 28, y: 16),
                    color: color,
                    lineWidth: 20,
                    highlightRects: [CGRect(x: 4, y: 6, width: 24, height: 20)]
                )
                let doc = AnnotationDocument(image: bgImg, scale: 1, annotations: [hl])
                let cgOut = try await AnnotationRenderer.renderOffscreen(document: doc)

                let ovCtx = try #require(CGContext(
                    data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32 * 4,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                AnnotationRenderer.drawVectorOverlay(
                    document: doc,
                    in: CGRect(x: 0, y: 0, width: 32, height: 32),
                    cg: ovCtx,
                    zoom: 1.0,
                    selectedID: nil,
                    layers: [isDark ? .darkHighlighters : .lightHighlighters],
                    rawHighlighterFill: true
                )
                let ovImg = try #require(ovCtx.makeImage())
                let filter = try #require(CIFilter(name: isDark ? "CIScreenBlendMode" : "CIMultiplyBlendMode"))
                filter.setValue(CIImage(cgImage: ovImg), forKey: kCIInputImageKey)
                filter.setValue(CIImage(cgImage: bgImg), forKey: kCIInputBackgroundImageKey)
                let filtered = try #require(filter.outputImage)
                let ciOut = try #require(
                    ciCtx.createCGImage(
                        filtered,
                        from: CGRect(x: 0, y: 0, width: 32, height: 32),
                        format: .RGBA8,
                        colorSpace: cs
                    )
                )

                let cgPx = try #require(PixelColorSampler.sampleUncached(from: cgOut, pixelX: 16, pixelY: 16))
                let ciPx = try #require(PixelColorSampler.sampleUncached(from: ciOut, pixelX: 16, pixelY: 16))
                let maxDiff = max(
                    abs(Int(cgPx.red) - Int(ciPx.red)),
                    max(abs(Int(cgPx.green) - Int(ciPx.green)), abs(Int(cgPx.blue) - Int(ciPx.blue)))
                )
                #expect(maxDiff <= 1, "CG vs CoreImage parity diverged for \(preset.name) dark=\(isDark): maxDiff=\(maxDiff)")
            }
        }
    }

    @Test
    func quickTranslateShortcutHasZeroChromeAndCopiesOrDismissesCleanly() async throws {
        let binding = try #require(AppPreferences.defaultHotKeys[.quickTranslate])
        #expect(binding.displayString == "⌃⌥⌘T")

        let pillModel = QuickTranslatePillModel()
        #expect(pillModel.phase == .translating)
        #expect(pillModel.copiedTarget == nil)
        pillModel.phase = .ready
        #expect(pillModel.phase == .ready)
        pillModel.copiedTarget = .text
        #expect(pillModel.copiedTarget == .text)
        pillModel.copiedTarget = nil
        #expect(pillModel.copiedTarget == nil)

        let env = makeIsolatedStore()
        let store = env.store
        defer { env.cleanup() }

        var copiedText: String?
        var toastCount = 0
        store.pasteboardTextCopyHandler = { copiedText = $0 }
        store.quickToastHandler = { _, _ in toastCount += 1 }

        // 1. Copy path copies translated text, creates zero pinned panels, opens zero editor windows
        store.quickTranslateSessionHandler = { _ in
            .copied("翻译后的纯文本")
        }
        await store.captureQuickTranslate()
        #expect(copiedText == "翻译后的纯文本")
        #expect(store.pinnedCount == 0)
        #expect(store.editor == nil)
        #expect(!store.isCapturing)
        #expect(toastCount == 0)

        // 2. Dismiss path exits cleanly with zero residue
        copiedText = nil
        store.quickTranslateSessionHandler = { _ in
            .dismissed
        }
        await store.captureQuickTranslate()
        #expect(copiedText == nil)
        #expect(store.pinnedCount == 0)
        #expect(store.editor == nil)
        #expect(!store.isCapturing)
    }

    @Test
    func quickOCRUsesColumnOrderedDenoisedLayout() async throws {
        let env = makeIsolatedStore()
        let store = env.store
        let prefs = env.prefs
        OCRService.clearCache()
        defer {
            OCRService.clearCache()
            env.cleanup()
        }

        let sample = try makeSyntheticImage(width: 320, height: 180)
        var copiedText: String?
        prefs.showQuickOCRToast = false
        store.quickRegionHandler = {
            CapturedImage(image: sample, scale: 1, displayID: nil, sourceName: "快速区域", elapsed: nil)
        }
        store.pasteboardTextCopyHandler = { copiedText = $0 }
        store.quickToastHandler = { _, _ in }

        await OCRService.$accurateRecognizeOverride.withValue({ _ in
            [
                OCRTextObservation(text: "S", normalizedRect: CGRect(x: 0.05, y: 0.10, width: 0.015, height: 0.025), confidence: 0.30),
                OCRTextObservation(text: "Left.swift", normalizedRect: CGRect(x: 0.075, y: 0.10, width: 0.22, height: 0.025), confidence: 0.96),
                OCRTextObservation(text: "Right Top", normalizedRect: CGRect(x: 0.65, y: 0.10, width: 0.22, height: 0.025), confidence: 0.96),
                OCRTextObservation(text: "Left Bottom", normalizedRect: CGRect(x: 0.05, y: 0.24, width: 0.24, height: 0.025), confidence: 0.96),
                OCRTextObservation(text: "Right Bottom", normalizedRect: CGRect(x: 0.65, y: 0.24, width: 0.22, height: 0.025), confidence: 0.96)
            ]
        }) {
            await store.captureQuickOCR()
        }

        let text = try #require(copiedText)
        #expect(!text.contains("S Left.swift"))
        #expect(text.contains("Left.swift"))
        let leftBottomIdx = text.range(of: "Left Bottom")?.lowerBound
        let rightTopIdx = text.range(of: "Right Top")?.lowerBound
        #expect(leftBottomIdx != nil && rightTopIdx != nil)
        if let l = leftBottomIdx, let r = rightTopIdx {
            #expect(l < r)
        }
    }

    @Test
    func quickTranslateLoupeAllowedDuringFramingAndHiddenDuringTranslation() {
        #expect(CaptureSessionController.shouldShowLoupe(isAnnotating: false, isQuickTranslating: false, isWindowMode: false))
        #expect(!CaptureSessionController.shouldShowLoupe(isAnnotating: false, isQuickTranslating: true, isWindowMode: false))
        #expect(!CaptureSessionController.shouldShowLoupe(isAnnotating: true, isQuickTranslating: false, isWindowMode: false))
        #expect(!CaptureSessionController.shouldShowLoupe(isAnnotating: false, isQuickTranslating: false, isWindowMode: true))
    }

    @Test
    func inlineTranslationPreservesBlocksOnDeliveryAndClearsOnCancel() async throws {
        let image = try makeSyntheticImage(width: 240, height: 120)
        let editor = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        let sampleBlock = TranslatedTextBlock(
            sourceText: "Overview",
            translatedText: "概览",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.15),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
        editor.setTranslationActive(true)
        editor.translationStore.blocks = [sampleBlock]

        let view = AreaSelectionView(
            snapshot: DisplaySnapshot(displayID: 1, cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 120), scale: 1, image: image, elapsed: .zero),
            mode: .interactiveArea
        )
        view.beginInlineAnnotation(captured: CapturedImage(image: image, scale: 1, displayID: nil, sourceName: "区域", elapsed: nil), rect: NSRect(x: 0, y: 0, width: 240, height: 120))
        view.setEditorForTesting(editor)
        view.teardownInlineAnnotation(preserveTranslation: true)
        #expect(editor.translationStore.blocks == [sampleBlock])

        let cancelEditor = EditorStore(document: AnnotationDocument(image: image, scale: 1))
        cancelEditor.setTranslationActive(true)
        cancelEditor.translationStore.blocks = [sampleBlock]
        let cancelView = AreaSelectionView(
            snapshot: DisplaySnapshot(displayID: 1, cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 120), scale: 1, image: image, elapsed: .zero),
            mode: .interactiveArea
        )
        cancelView.beginInlineAnnotation(captured: CapturedImage(image: image, scale: 1, displayID: nil, sourceName: "区域", elapsed: nil), rect: NSRect(x: 0, y: 0, width: 240, height: 120))
        cancelView.setEditorForTesting(cancelEditor)
        cancelView.teardownInlineAnnotation(preserveTranslation: false)
        #expect(cancelEditor.translationStore.blocks.isEmpty)
    }

    @Test
    func unifiedTranslationPipelineProducesIdenticalBlocksForQuickAndEditorPaths() async throws {
        let image = try makeSyntheticImage(width: 240, height: 120)
        TranslationService.clearCache()
        OCRService.clearCache()
        defer {
            TranslationService.clearCache()
            OCRService.clearCache()
        }

        let obs = [
            OCRTextObservation(text: "Overview", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.25, height: 0.08), confidence: 0.99),
            OCRTextObservation(text: "Files", normalizedRect: CGRect(x: 0.1, y: 0.25, width: 0.18, height: 0.08), confidence: 0.99)
        ]

        let pipelineOut = try await OCRService.$accurateRecognizeOverride.withValue({ _ in obs }) {
            try await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                texts.map { "译:\($0)" }
            }) {
                try await TranslationOverlayRenderer.translateImageBlocks(image: image, direction: .automatic)
            }
        }

        let intelStore = ImageIntelligenceStore()
        await OCRService.$accurateRecognizeOverride.withValue({ _ in obs }) {
            await TranslationService.$testTranslatorOverride.withValue({ texts, _, _ in
                texts.map { "译:\($0)" }
            }) {
                await intelStore.translateImage(image, force: true)
            }
        }

        #expect(pipelineOut.blocks.map(\.sourceText) == intelStore.blocks.map(\.sourceText))
        #expect(pipelineOut.blocks.map(\.translatedText) == intelStore.blocks.map(\.translatedText))
        #expect(pipelineOut.translatedText == intelStore.translatedText)
    }

    @Test
    func quickTranslateSupportsLightweightCopyImageAlongsideCopyText() async throws {
        let pillModel = QuickTranslatePillModel()
        #expect(pillModel.phase == .translating)
        #expect(pillModel.copiedTarget == nil)
        pillModel.phase = .ready
        pillModel.copiedTarget = .image
        #expect(pillModel.copiedTarget == .image)

        let env = makeIsolatedStore()
        let store = env.store
        defer { env.cleanup() }

        let sample = try makeSyntheticImage(width: 320, height: 200)
        var copiedImages: [(width: Int, height: Int, scale: Double)] = []
        var copiedTexts: [String] = []
        var toasts: [(String, Bool)] = []
        store.pasteboardCopyHandler = { image, scale in
            copiedImages.append((image.width, image.height, scale))
        }
        store.pasteboardTextCopyHandler = { text in
            copiedTexts.append(text)
        }
        store.quickToastHandler = { msg, isError in
            toasts.append((msg, isError))
        }

        // 1. Copy translated image path copies Retina composite image without saving to disk or opening editor
        store.quickTranslateSessionHandler = { _ in
            .copiedImage(sample, 2.0)
        }
        await store.captureQuickTranslate()
        #expect(copiedImages.count == 1)
        #expect(copiedImages.first?.width == 320)
        #expect(copiedImages.first?.height == 200)
        #expect(copiedImages.first?.scale == 2.0)
        #expect(copiedTexts.isEmpty)
        #expect(store.pinnedCount == 0)
        #expect(store.editor == nil)
        #expect(!store.isCapturing)
        #expect(toasts.isEmpty)

        // 2. Copy image failure surfaces error toast cleanly without crashing
        store.pasteboardCopyHandler = { _, _ in
            throw ImageOutputError.pasteboardWriteFailed
        }
        await store.captureQuickTranslate()
        #expect(toasts.count == 1)
        #expect(toasts.first?.1 == true)
        #expect(!store.isCapturing)
    }

    @Test
    func captureOverlayWindowLevelStaysBelowForceQuitAndNeverUsesNonActivatingPanel() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screen = try #require(NSScreen.main ?? NSScreen.screens.first)
        let overlayLevel = CaptureSessionController.overlayLevelForTesting
        let inspectorLevel = CaptureSessionController.inspectorLevelForTesting

        #expect(overlayLevel.rawValue > NSWindow.Level.statusBar.rawValue)
        #expect(overlayLevel.rawValue < NSWindow.Level.popUpMenu.rawValue)
        #expect(overlayLevel.rawValue < NSWindow.Level.screenSaver.rawValue)
        #expect(inspectorLevel.rawValue > overlayLevel.rawValue)
        #expect(inspectorLevel.rawValue < NSWindow.Level.popUpMenu.rawValue)

        var cancelled = false
        let panel = CaptureSessionController.makeCapturePanelForTesting(
            screen: screen,
            contentView: NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        ) {
            cancelled = true
        }
        defer { panel.close() }

        #expect(panel.level == overlayLevel)
        #expect(!panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.canBecomeKey)
        #expect(panel.canBecomeMain)
        panel.cancelOperation(nil)
        #expect(cancelled)
    }

    @Test
    func automatedTestGuardBlocksLiveFullscreenCaptureOverlayAcrossAllModes() async throws {
        #expect(CaptureSessionController.isRunningUnderAutomatedTests)
        let image = try makeSyntheticImage(width: 240, height: 160)
        let controller = CaptureSessionController()
        let modes: [CaptureSessionController.TestSessionMode] = [
            .scrolling,
            .quickArea,
            .quickTranslate,
            .delayedArea,
            .interactiveArea
        ]

        for mode in modes {
            do {
                try await controller.runNonEmptyDisplayGuardForTesting(mode: mode, image: image)
                Issue.record("Expected CaptureError.cancelled guard for mode \(mode)")
            } catch let error as CaptureError {
                #expect(error == .cancelled)
            }
            #expect(!controller.hasActiveSession)
            #expect(!controller.hasActiveEscapeMonitorsForTesting)
        }
    }

    @Test
    func captureSessionEscapeMonitorsRightClickTaskCancellationAndDeinitAreBulletproof() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let image = try makeSyntheticImage(width: 240, height: 160)

        // 1. Staged Escape during inline annotation: exits translation first, then exits session
        do {
            let controller = CaptureSessionController()
            let (inlineView, editor) = controller.makeInlineEditorViewForTesting(image: image, scale: 2)
            editor.setTranslationActive(true)
            #expect(editor.isTranslationActive)

            let task = Task { @MainActor in
                try await controller.runHeadlessEscapeSessionForTesting(
                    mode: .interactiveArea,
                    annotatingView: inlineView
                )
            }
            for _ in 0..<40 where !controller.hasActiveSession {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(controller.hasActiveSession)
            #expect(controller.hasActiveEscapeMonitorsForTesting)

            // First Esc exits translation overlay while keeping capture session alive
            #expect(controller.handleEscapeKeyEvent())
            #expect(!editor.isTranslationActive)
            #expect(controller.hasActiveSession)

            // Second Esc cancels capture session and tears down all monitors
            #expect(controller.handleEscapeKeyEvent())
            let outcome = try await task.value
            #expect(outcome == "cancelled")
            #expect(!controller.hasActiveSession)
            #expect(!controller.hasActiveEscapeMonitorsForTesting)
        }

        // 2. Right-click cancels pre-selection and quick-translate immediately
        do {
            let selectingView = AreaSelectionView(
                snapshot: nil,
                image: image,
                scale: 1,
                cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 160),
                displayID: 0,
                mode: .interactiveArea
            )
            var selectionCancelled = false
            selectingView.onCancel = { selectionCancelled = true }
            let rightClick = try #require(NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: NSPoint(x: 40, y: 40),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
            selectingView.rightMouseDown(with: rightClick)
            #expect(selectionCancelled)

            let qtView = AreaSelectionView(
                snapshot: nil,
                image: image,
                scale: 1,
                cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 160),
                displayID: 0,
                mode: .quickTranslate
            )
            qtView.frame = NSRect(x: 0, y: 0, width: 240, height: 160)
            let captured = CapturedImage(image: image, scale: 1, displayID: nil, sourceName: "选区", elapsed: nil)
            qtView.beginQuickTranslate(captured: captured, rect: NSRect(x: 20, y: 20, width: 120, height: 80))
            var qtDismissed = false
            qtView.onFinishQuickTranslate = { outcome in
                if case .dismissed = outcome {
                    qtDismissed = true
                }
            }
            qtView.rightMouseDown(with: rightClick)
            #expect(qtDismissed)
        }

        // 3. External Task cancellation tears down active session and monitors without retain cycle
        weak var weakController: CaptureSessionController?
        do {
            let controller = CaptureSessionController()
            weakController = controller
            let task = Task { @MainActor in
                try await controller.runHeadlessEscapeSessionForTesting(mode: .quickArea)
            }
            for _ in 0..<40 where !controller.hasActiveSession {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(controller.hasActiveEscapeMonitorsForTesting)
            task.cancel()
            do {
                _ = try await task.value
                Issue.record("Expected CaptureError.cancelled when task cancelled")
            } catch let error as CaptureError {
                #expect(error == .cancelled)
            }
            #expect(!controller.hasActiveSession)
            #expect(!controller.hasActiveEscapeMonitorsForTesting)
        }
        for _ in 0..<10 where weakController != nil {
            pumpMainRunLoopOnce()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(weakController == nil)
    }

    @Test
    func property_randomizedCaptureSessionExitCyclesNeverLeakMonitorsOrTrapSession() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var state: UInt64 = 0xCA97_0027
        func nextInt(_ upper: Int) -> Int {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            let value = z ^ (z >> 31)
            return Int(value % UInt64(upper))
        }

        let modes: [CaptureSessionController.TestSessionMode] = [
            .scrolling,
            .quickArea,
            .quickTranslate,
            .delayedArea,
            .interactiveArea
        ]

        let controller = CaptureSessionController()
        for _ in 0..<20 {
            let mode = modes[nextInt(modes.count)]
            let trigger = nextInt(3)
            let task = Task { @MainActor in
                try await controller.runHeadlessEscapeSessionForTesting(mode: mode)
            }
            for _ in 0..<40 where !controller.hasActiveSession {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(controller.hasActiveSession)
            #expect(controller.hasActiveEscapeMonitorsForTesting)

            switch trigger {
            case 0:
                #expect(controller.handleEscapeKeyEvent())
            case 1:
                controller.cancel()
            default:
                task.cancel()
            }

            switch mode {
            case .interactiveArea:
                let out = try await task.value
                #expect(out == "cancelled")
            case .quickTranslate:
                let out = try await task.value
                #expect(out == "dismissed")
            case .scrolling, .quickArea, .delayedArea:
                do {
                    _ = try await task.value
                    Issue.record("Expected CaptureError.cancelled for \(mode)")
                } catch let error as CaptureError {
                    #expect(error == .cancelled)
                }
            }

            #expect(!controller.hasActiveSession)
            #expect(!controller.hasActiveEscapeMonitorsForTesting)
        }
    }

    @Test
    func quickTranslateIgnoresCopyShortcutsWhileTranslatingAndCopiesOnlyWhenReady() async throws {
        let image = try makeSyntheticImage(width: 240, height: 160)
        let qtView = AreaSelectionView(
            snapshot: nil,
            image: image,
            scale: 1,
            cgFrame: ScreenRect(x: 0, y: 0, width: 240, height: 160),
            displayID: 0,
            mode: .quickTranslate
        )
        qtView.frame = NSRect(x: 0, y: 0, width: 240, height: 160)
        let captured = CapturedImage(image: image, scale: 1, displayID: nil, sourceName: "选区", elapsed: nil)
        qtView.beginQuickTranslate(captured: captured, rect: NSRect(x: 20, y: 20, width: 120, height: 80))

        var finishedCount = 0
        qtView.onFinishQuickTranslate = { _ in
            finishedCount += 1
        }

        let cmdC = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))
        let shiftCmdC = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "C",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ))

        // While still translating: ⌘C and ⇧⌘C MUST be ignored and must NOT dismiss/cancel translation
        #expect(!qtView.handleQuickTranslateKeyDown(event: cmdC))
        #expect(!qtView.handleQuickTranslateKeyDown(event: shiftCmdC))
        #expect(finishedCount == 0)

        // Once ready: ⌘C and ⇧⌘C copy immediately without dismissing the overlay
        let sampleBlock = TranslatedTextBlock(
            sourceText: "Overview",
            translatedText: "概览",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
        var copiedTexts: [String] = []
        var copiedImages: [(width: Int, height: Int, scale: Double)] = []
        qtView.onCopyQuickTranslateText = { text in
            copiedTexts.append(text)
        }
        qtView.onCopyQuickTranslateImage = { image, scale in
            copiedImages.append((image.width, image.height, scale))
        }
        qtView.applyQuickTranslateResult(QuickTranslateOverlayResult(blocks: [sampleBlock], translatedText: "概览"))

        #expect(qtView.handleQuickTranslateKeyDown(event: cmdC))
        #expect(copiedTexts == ["概览"])
        #expect(finishedCount == 0)

        #expect(qtView.handleQuickTranslateKeyDown(event: shiftCmdC))
        for _ in 0..<40 where copiedImages.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(copiedImages.count == 1)
        #expect(copiedImages.first?.width == image.width)
        #expect(copiedImages.first?.height == image.height)
        #expect(finishedCount == 0)

        // Right-click outside or inside exits cleanly via .dismissed
        let rightClick = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 30, y: 30),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        qtView.rightMouseDown(with: rightClick)
        #expect(finishedCount == 1)
        qtView.teardownForDealloc()
    }

    @Test
    func captureSessionYieldsGlobalEscapeHotKeyForIMEWhileEditingTextInKeyPanel() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let image = try makeSyntheticImage(width: 240, height: 160)
        let controller = CaptureSessionController()
        let (inlineView, editor) = controller.makeInlineEditorViewForTesting(image: image, scale: 1)

        let task = Task { @MainActor in
            try await controller.runHeadlessEscapeSessionForTesting(
                mode: .interactiveArea,
                annotatingView: inlineView
            )
        }
        for _ in 0..<40 where !controller.hasActiveSession {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.hasActiveGlobalEscapeHotKeyForTesting)

        // When editing hex/text in key capture panel: global Carbon Esc yields so IME handles Esc natively
        editor.overlayState.isEditingHexField = true
        controller.syncGlobalEscapeHotKeySuspension(assumeKeyWindowForTesting: true)
        #expect(!controller.hasActiveGlobalEscapeHotKeyForTesting)

        // If focus leaves capture panel (not key): global Esc immediately restores so user can never get trapped
        controller.syncGlobalEscapeHotKeySuspension(assumeKeyWindowForTesting: false)
        #expect(controller.hasActiveGlobalEscapeHotKeyForTesting)

        // When text/hex editing ends: global Esc stays active
        editor.overlayState.isEditingHexField = false
        controller.syncGlobalEscapeHotKeySuspension(assumeKeyWindowForTesting: true)
        #expect(controller.hasActiveGlobalEscapeHotKeyForTesting)

        controller.cancel()
        let outcome = try await task.value
        #expect(outcome == "cancelled")
        #expect(!controller.hasActiveEscapeMonitorsForTesting)
    }

    @Test
    func automatedTestGuardBlocksLiveCaptureEntryPointsImmediately() async {
        let controller = CaptureSessionController()
        do {
            _ = try await controller.captureInteractiveSession()
            Issue.record("Expected CaptureError.cancelled in automated test harness")
        } catch let error as CaptureError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        do {
            _ = try await controller.captureQuickTranslateSession { _ in
                QuickTranslateOverlayResult(blocks: [], translatedText: "")
            }
            Issue.record("Expected CaptureError.cancelled in automated test harness")
        } catch let error as CaptureError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(!controller.hasActiveSession)
    }
}
}
