import AppKit
import CoreFoundationKit
import CoreGraphics
import Foundation
import os
import Testing
@testable import OutputAndCloudKit
@testable import TranslationKit
import VisionIntelKit

private struct MockTranslationBackend: TranslationBackend {
    let availabilityResult: TranslationBackendAvailability
    let events: [TranslationBackendEvent]
    let delayMs: UInt64

    func availability(from source: Locale.Language, to target: Locale.Language) async throws -> TranslationBackendAvailability {
        _ = source; _ = target
        return availabilityResult
    }

    func translateStreaming(
        requests: [TranslationBackendRequest],
        source: Locale.Language,
        target: Locale.Language,
        preferHighFidelity: Bool
    ) -> AsyncThrowingStream<TranslationBackendEvent, Error> {
        _ = source; _ = target; _ = preferHighFidelity
        let emitted = events.isEmpty
            ? requests.map { TranslationBackendEvent(offset: $0.offset, text: "译:\($0.plainText)") }
            : events
        let delay = delayMs
        return AsyncThrowingStream { continuation in
            let task = Task {
                for event in emitted {
                    if delay > 0 {
                        try? await Task.sleep(for: .milliseconds(delay))
                    }
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.yield(event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

@Suite("TranslationV2Tests", .serialized)
struct TranslationV2Tests {
    private static func makeCanvas(width: Int, height: Int, p3: Bool = true, draw: (CGContext, CGColorSpace) -> Void) throws -> CGImage {
        let cs = try #require(CGColorSpace(name: p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        draw(ctx, cs)
        return try #require(ctx.makeImage())
    }

    private static func rgba(_ img: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8, UInt8) {
        let data = try #require(img.dataProvider?.data)
        let ptr = try #require(CFDataGetBytePtr(data))
        let off = y * img.bytesPerRow + x * 4
        return (ptr[off], ptr[off + 1], ptr[off + 2], ptr[off + 3])
    }

    private static func drawText(_ ctx: CGContext, _ text: String, x: CGFloat, y: CGFloat, size: CGFloat, color: CGColor, bold: Bool = false) {
        let font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }

    @Test("Scene decomposer protects colored circle icon and keeps iconDamagePx == 0")
    func connectedComponentIconProtection() async throws {
        defer {
            FeatureFlags.shared.resetOverrides()
            TranslationOverlayRenderer.clearLayoutCache()
        }
        FeatureFlags.shared.setOverride(true, for: .translationSceneV2)
        FeatureFlags.shared.setOverride(true, for: .translationPatchInpainting)

        let width = 480, height = 140
        let image = try Self.makeCanvas(width: width, height: height, p3: false) { ctx, cs in
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.95, 0.96, 0.98, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // Red circle icon at CGContext y: 40..96 -> top-down y: 44..100, x: 40..96
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 0.1, 0.25, 1])!)
            ctx.fillEllipse(in: CGRect(x: 40, y: 40, width: 56, height: 56))
            Self.drawText(ctx, "Favorites", x: 118, y: 54, size: 30, color: CGColor(colorSpace: cs, components: [0.06, 0.07, 0.09, 1])!)
        }

        // Intentional OCR box enclosing BOTH the icon and the label
        let ocrRect = CGRect(x: 34.0 / Double(width), y: 38.0 / Double(height), width: 250.0 / Double(width), height: 68.0 / Double(height))
        let profile = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: [ocrRect])[0]
        #expect(!profile.protectedBoxesNormalized.isEmpty)
        let tight = try #require(profile.tightInkRectNormalized)
        #expect(tight.minX * Double(width) > 94.0, "tightInkRect must exclude icon at x=40..96, got minX=\(tight.minX * Double(width))")

        let block = TranslatedTextBlock(
            sourceText: "Favorites",
            translatedText: "收藏",
            normalizedRect: ocrRect,
            lineCount: 1,
            backgroundRed: profile.startR, backgroundGreen: profile.startG, backgroundBlue: profile.startB,
            isDarkBackground: profile.isDark, isComplexBackground: profile.isComplex,
            foregroundRed: profile.fgR, foregroundGreen: profile.fgG, foregroundBlue: profile.fgB,
            tightInkRectNormalized: profile.tightInkRectNormalized,
            isDisplayP3: profile.isDisplayP3,
            protectedBoxesNormalized: profile.protectedBoxesNormalized,
            measuredContainerMinX: profile.measuredContainerMinX,
            measuredContainerMaxX: profile.measuredContainerMaxX,
            isCleanUniformSurface: profile.isCleanUniformSurface,
            strokeInkConfidence: profile.strokeInkConfidence
        )
        let rendered = try TranslationOverlayRenderer.renderCompositeImage(base: image, blocks: [block], scale: 1.0)
        // Check interior pixels of the red circle icon are completely untouched (iconDamagePx == 0).
        var iconDamage = 0
        for py in 56..<88 {
            for px in 56..<88 {
                let a = try Self.rgba(image, x: px, y: py)
                let b = try Self.rgba(rendered, x: px, y: py)
                if max(abs(Int(a.0) - Int(b.0)), max(abs(Int(a.1) - Int(b.1)), abs(Int(a.2) - Int(b.2)))) > 2 {
                    iconDamage += 1
                }
            }
        }
        #expect(iconDamage == 0)
    }

    @Test("Pitch-histogram layout separates 6 evenly spaced sentence-case IDE rows")
    func pitchHistogramSeparatesIDERows() {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .translationSceneV2)

        let labels = ["Open Terminal", "Run swift test", "Build succeeded", "Git status", "Inspector", "Debug navigator"]
        let obs = labels.enumerated().map { idx, text in
            OCRTextObservation(
                text: text,
                normalizedRect: CGRect(x: 0.08, y: 0.14 + Double(idx) * 0.115, width: 0.22, height: 0.036)
            )
        }
        let layout = TextLayoutAnalyzer.analyze(observations: obs)
        #expect(layout.blocks.count == 6, "Expected 6 separate IDE rows, got \(layout.blocks.count): \(layout.blocks.map(\.sourceText))")
    }

    @Test("Display P3 saturated buttons keep light ink polarity and zero unexpected frosted scrims")
    func displayP3SaturatedButtonPolarity() async throws {
        defer {
            FeatureFlags.shared.resetOverrides()
            TranslationOverlayRenderer.clearLayoutCache()
        }
        FeatureFlags.shared.setOverride(true, for: .translationSceneV2)

        let image = try Self.makeCanvas(width: 720, height: 480, p3: true) { ctx, cs in
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.96, 0.97, 1.0, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: 720, height: 480))
            let colors: [[CGFloat]] = [
                [1.0, 0.05, 0.2, 1], [0.0, 0.95, 0.35, 1],
                [0.05, 0.25, 1.0, 1], [1.0, 0.72, 0.0, 1]
            ]
            let labels = ["Create Project", "Upgrade Now", "Cancel", "Save"]
            for idx in 0..<4 {
                let rect = CGRect(x: 45 + (idx % 2) * 325, y: 280 - (idx / 2) * 155, width: 285, height: 105)
                ctx.setFillColor(CGColor(colorSpace: cs, components: colors[idx])!)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 21, cornerHeight: 21, transform: nil))
                ctx.fillPath()
                Self.drawText(ctx, labels[idx], x: rect.minX + 26, y: rect.midY - 9, size: 22, color: CGColor(colorSpace: cs, components: [0.97, 0.98, 1.0, 1])!, bold: true)
            }
        }
        let topDownRects = (0..<4).map { idx -> CGRect in
            let x = Double(70 + (idx % 2) * 325) / 720.0
            let yBottomUp = Double(280 - (idx / 2) * 155 + 42)
            let yTopDown = (480.0 - (yBottomUp + 28.0)) / 480.0
            return CGRect(x: x, y: yTopDown, width: 210.0 / 720.0, height: 28.0 / 480.0)
        }
        let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: topDownRects)
        let blocks = topDownRects.indices.map { idx in
            let p = profiles[idx]
            return TranslatedTextBlock(
                sourceText: "Button \(idx)", translatedText: "按钮\(idx)",
                normalizedRect: topDownRects[idx], lineCount: 1,
                backgroundRed: p.startR, backgroundGreen: p.startG, backgroundBlue: p.startB,
                isDarkBackground: p.isDark, isComplexBackground: p.isComplex,
                foregroundRed: p.fgR, foregroundGreen: p.fgG, foregroundBlue: p.fgB,
                tightInkRectNormalized: p.tightInkRectNormalized, isDisplayP3: p.isDisplayP3,
                protectedBoxesNormalized: p.protectedBoxesNormalized,
                measuredContainerMinX: p.measuredContainerMinX,
                measuredContainerMaxX: p.measuredContainerMaxX,
                isCleanUniformSurface: p.isCleanUniformSurface,
                strokeInkConfidence: p.strokeInkConfidence
            )
        }
        let laidOut = TranslationOverlayRenderer.layoutBlocks(blocks, in: NSRect(x: 0, y: 0, width: 360, height: 240))
        #expect(laidOut.count == 4)
        for item in laidOut {
            #expect(!item.isFrosted)
            let c = item.textColor.cgColor.components ?? [0, 0, 0]
            let lum = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
            #expect(lum > 0.85, "Expected light ink on saturated button, got lum=\(lum)")
        }
    }

    @Test("Stroke-mask inpainting preserves unmasked poster background bit-for-bit within byte budget")
    func strokeMaskInpaintingOnComplexStripedPoster() throws {
        defer {
            FeatureFlags.shared.resetOverrides()
            TranslationOverlayRenderer.clearLayoutCache()
        }
        FeatureFlags.shared.setOverride(true, for: .translationPatchInpainting)

        let width = 480, height = 160
        let bgOnly = try Self.makeCanvas(width: width, height: height, p3: true) { ctx, cs in
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.08, 0.10, 0.20, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.85, 0.22, 0.55, 0.8])!)
            ctx.fillEllipse(in: CGRect(x: 60, y: 20, width: 120, height: 120))
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.95, 0.96, 1.0, 0.65])!)
            for x in stride(from: 30, to: width, by: 48) {
                ctx.fill(CGRect(x: x, y: 0, width: 4, height: height))
            }
        }
        let full = try Self.makeCanvas(width: width, height: height, p3: true) { ctx, cs in
            ctx.draw(bgOnly, in: CGRect(x: 0, y: 0, width: width, height: height))
            Self.drawText(ctx, "Design", x: 100, y: 66, size: 40, color: CGColor(colorSpace: cs, components: [0.98, 0.98, 1.0, 1])!, bold: true)
        }

        let normRect = CGRect(x: 90.0 / Double(width), y: 46.0 / Double(height), width: 190.0 / Double(width), height: 58.0 / Double(height))
        let block = TranslatedTextBlock(
            sourceText: "Design", translatedText: "设计",
            normalizedRect: normRect, lineCount: 1,
            backgroundRed: 0.12, backgroundGreen: 0.12, backgroundBlue: 0.22,
            isDarkBackground: true, isComplexBackground: true,
            foregroundRed: 0.98, foregroundGreen: 0.98, foregroundBlue: 1.0,
            tightInkRectNormalized: normRect, isDisplayP3: true
        )
        TranslationOverlayRenderer.prewarmSurfacePatches(image: full, blocks: [block], scale: 1.0)
        let patch = try #require(TranslationOverlayRenderer.patchCache.value(forKey: block.id))
        #expect(patch.retainedBytes <= 4_500_000)

        let pData = try #require(patch.image.dataProvider?.data)
        let pPtr = try #require(CFDataGetBytePtr(pData))
        var zeroAlphaCount = 0
        var opaqueCount = 0
        for y in 0..<patch.image.height {
            let rowOff = y * patch.image.bytesPerRow
            for x in 0..<patch.image.width {
                let a = pPtr[rowOff + x * 4 + 3]
                if a == 0 { zeroAlphaCount += 1 }
                else if a == 255 { opaqueCount += 1 }
            }
        }
        #expect(opaqueCount > 0, "Expected stroke pixels to be masked and inpainted")
        #expect(zeroAlphaCount > patch.image.width * patch.image.height / 4, "Expected unmasked background pixels to remain alpha=0")

        // Verify pixels outside the patch rect in composite output are bit-for-bit untouched.
        let rendered = try TranslationOverlayRenderer.renderCompositeImage(base: full, blocks: [block], scale: 1.0)
        for px in [10, 20, 400, 450] {
            for py in [10, 80, 145] {
                #expect(try Self.rgba(rendered, x: px, y: py) == Self.rgba(full, x: px, y: py))
            }
        }
    }

    @Test("Cross-column sibling harmonization aligns font sizes within 0.5pt")
    func crossColumnSiblingHarmonization() {
        defer {
            FeatureFlags.shared.resetOverrides()
            TranslationOverlayRenderer.clearLayoutCache()
        }
        FeatureFlags.shared.setOverride(true, for: .translationSceneV2)

        let labels = [
            ("通用", "General", 0.06, 0.22),
            ("显示器", "Displays", 0.06, 0.36),
            ("通知", "Notifications", 0.38, 0.22),
            ("屏幕使用时间", "Screen Time", 0.70, 0.36)
        ]
        let blocks = labels.enumerated().map { idx, entry in
            TranslatedTextBlock(
                sourceText: entry.0,
                translatedText: entry.1,
                normalizedRect: CGRect(x: entry.2, y: entry.3, width: idx == 2 ? 0.14 : 0.20, height: 0.045),
                lineCount: 1,
                backgroundRed: 0.89, backgroundGreen: 0.90, backgroundBlue: 0.93,
                isDarkBackground: false,
                columnNormalizedMinX: entry.2 - 0.01,
                columnNormalizedMaxX: entry.2 + 0.26,
                role: .body,
                isCleanUniformSurface: true
            )
        }
        let items = TranslationOverlayRenderer.layoutBlocks(blocks, in: NSRect(x: 0, y: 0, width: 720, height: 480))
        let sizes = items.map(\.font.pointSize)
        let spread = (sizes.max() ?? 0) - (sizes.min() ?? 0)
        #expect(spread <= 0.5, "Expected cross-column sibling spread <= 0.5pt, got \(spread) (\(sizes))")
    }

    @Test("Unified TranslationBackend mock guarantees batch/streaming equivalence and placeholder conservation")
    func unifiedTranslationBackendEquivalence() async throws {
        defer {
            FeatureFlags.shared.resetOverrides()
            TranslationService.clearCache()
        }
        FeatureFlags.shared.setOverride(true, for: .translationUnifiedStreaming)
        TranslationService.clearCache()

        let mock = MockTranslationBackend(
            availabilityResult: .installed(preferHighFidelity: true),
            events: [
                TranslationBackendEvent(offset: 1, text: "打开设置"),
                TranslationBackendEvent(offset: 0, text: "保存文件")
            ],
            delayMs: 5
        )
        let inputs = ["Save file", "Open Settings"]
        let batchRes = try await TranslationService.$backendOverride.withValue(mock) {
            try await TranslationService.translateBlocks(inputs, direction: .englishToChinese)
        }
        TranslationService.clearCache()
        let progressCount = OSAllocatedUnfairLock(initialState: 0)
        let streamRes = try await TranslationService.$backendOverride.withValue(mock) {
            try await TranslationService.translateBlocksStreaming(inputs, direction: .englishToChinese) { _, _ in
                progressCount.withLock { $0 += 1 }
            }
        }
        #expect(batchRes.translatedTexts == ["保存文件", "打开设置"])
        #expect(streamRes.translatedTexts == batchRes.translatedTexts)
        #expect(progressCount.withLock { $0 } >= 2)
    }

    @Test("Flat white paragraph adjacent to lower sibling stays non-complex and clean uniform surface")
    func flatWhiteParagraphAdjacentToLowerSiblingIsNotComplex() async throws {
        defer {
            FeatureFlags.shared.resetOverrides()
            TranslationOverlayRenderer.clearLayoutCache()
        }
        FeatureFlags.shared.setOverride(true, for: .translationSceneV2)

        let width = 640, height = 320
        let image = try Self.makeCanvas(width: width, height: height, p3: false) { ctx, cs in
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 1.0])!)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let ink = CGColor(colorSpace: cs, components: [0.08, 0.09, 0.11, 1.0])!
            // Multi-line paragraph in top-down y: 0.10...0.50 -> CGContext y: 160...288
            for lineIdx in 0..<5 {
                let yBottomUp = CGFloat(262 - lineIdx * 24)
                Self.drawText(ctx, "Dense paragraph line \(lineIdx + 1) describing native macOS rendering", x: 48, y: yBottomUp, size: 16, color: ink)
            }
            // Adjacent sibling block directly below in top-down y: 0.51...0.85 -> CGContext y: 48...157
            for lineIdx in 0..<4 {
                let yBottomUp = CGFloat(130 - lineIdx * 24)
                Self.drawText(ctx, "Adjacent lower sibling block row \(lineIdx + 1) sitting near border", x: 48, y: yBottomUp, size: 16, color: ink)
            }
        }
        let rects = [
            CGRect(x: 44.0 / Double(width), y: 0.10, width: 550.0 / Double(width), height: 0.40),
            CGRect(x: 44.0 / Double(width), y: 0.51, width: 550.0 / Double(width), height: 0.34)
        ]
        let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: rects)
        #expect(profiles.count == 2)
        #expect(!profiles[0].isComplex, "Expected flat white paragraph to be non-complex")
        #expect(profiles[0].isCleanUniformSurface, "Expected flat white paragraph to be clean uniform surface")
    }

    @Test("Vivid gradient with vertical stripes classifies complex and inpaints white text without erasing stripes")
    func vividGradientWithVerticalStripesTriggersComplexInpaintingWithoutGhosting() async throws {
        defer {
            FeatureFlags.shared.resetOverrides()
            TranslationOverlayRenderer.clearLayoutCache()
        }
        FeatureFlags.shared.setOverride(true, for: .translationSceneV2)
        FeatureFlags.shared.setOverride(true, for: .translationPatchInpainting)

        let width = 720, height = 240
        let bgOnly = try Self.makeCanvas(width: width, height: height, p3: true) { ctx, cs in
            let colors = [
                CGColor(colorSpace: cs, components: [0.92, 0.08, 0.42, 1.0])!,
                CGColor(colorSpace: cs, components: [0.92, 0.68, 0.06, 1.0])!,
                CGColor(colorSpace: cs, components: [0.12, 0.35, 0.92, 1.0])!
            ] as CFArray
            let locations: [CGFloat] = [0.0, 0.5, 1.0]
            let grad = CGGradient(colorsSpace: cs, colors: colors, locations: locations)!
            ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: width, y: 0), options: [])
            // 6px vertical translucent white stripes every 72px
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.38])!)
            for x in stride(from: 36, to: width, by: 72) {
                ctx.fill(CGRect(x: x, y: 0, width: 6, height: height))
            }
        }
        let full = try Self.makeCanvas(width: width, height: height, p3: true) { ctx, cs in
            ctx.draw(bgOnly, in: CGRect(x: 0, y: 0, width: width, height: height))
            let white = CGColor(colorSpace: cs, components: [0.99, 0.99, 1.0, 1.0])!
            Self.drawText(ctx, "Summer Design Conference", x: 32, y: 152, size: 32, color: white, bold: true)
            Self.drawText(ctx, "Short Title", x: 32, y: 66, size: 22, color: white, bold: true)
        }

        let wideRect = CGRect(x: 24.0 / Double(width), y: 40.0 / Double(height), width: 470.0 / Double(width), height: 56.0 / Double(height))
        let shortRect = CGRect(x: 24.0 / Double(width), y: 136.0 / Double(height), width: 180.0 / Double(width), height: 48.0 / Double(height))
        let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: full, rects: [wideRect, shortRect])
        #expect(profiles[0].isComplex, "Expected wide headline block on striped gradient to be complex")
        #expect(profiles[1].isComplex, "Expected short headline block on striped gradient to be complex")

        let patch = try #require(TranslationInpainter.makeInpaintedSurfacePatch(
            image: full,
            normalizedRect: wideRect,
            tightRect: profiles[0].tightInkRectNormalized ?? wideRect,
            protectedBoxes: [],
            bgRGB: (profiles[0].startR, profiles[0].startG, profiles[0].startB),
            fgRGB: (profiles[0].fgR ?? 0.99, profiles[0].fgG ?? 0.99, profiles[0].fgB ?? 1.0),
            scale: 1.0
        ))
        let rendered = try Self.makeCanvas(width: width, height: height, p3: true) { ctx, _ in
            ctx.draw(full, in: CGRect(x: 0, y: 0, width: width, height: height))
            let r = patch.normalizedRect
            ctx.draw(patch.image, in: CGRect(
                x: r.minX * CGFloat(width),
                y: (1.0 - r.maxY) * CGFloat(height),
                width: r.width * CGFloat(width),
                height: r.height * CGFloat(height)
            ))
        }
        // Verify vertical stripe columns stay close to bgOnly (max RGB error < 0.12)
        var maxStripeError = 0.0
        for sx in stride(from: 38, to: 480, by: 72) {
            for sy in stride(from: 46, to: 90, by: 4) {
                let ref = try Self.rgba(bgOnly, x: sx, y: sy)
                let out = try Self.rgba(rendered, x: sx, y: sy)
                let err = max(
                    abs(Int(ref.0) - Int(out.0)),
                    max(abs(Int(ref.1) - Int(out.1)), abs(Int(ref.2) - Int(out.2)))
                )
                let normErr = Double(err) / 255.0
                if normErr > maxStripeError { maxStripeError = normErr }
            }
        }
        #expect(maxStripeError < 0.12, "Expected vertical stripes preserved under inpainting, max err=\(maxStripeError)")

        // Verify white text strokes were erased (average diff vs bgOnly much smaller than full vs bgOnly)
        var fullWhiteDiff = 0
        var outWhiteDiff = 0
        for sy in 48..<88 {
            for sx in 32..<460 {
                let ref = try Self.rgba(bgOnly, x: sx, y: sy)
                let orig = try Self.rgba(full, x: sx, y: sy)
                let out = try Self.rgba(rendered, x: sx, y: sy)
                fullWhiteDiff += abs(Int(orig.0) - Int(ref.0)) + abs(Int(orig.1) - Int(ref.1)) + abs(Int(orig.2) - Int(ref.2))
                outWhiteDiff += abs(Int(out.0) - Int(ref.0)) + abs(Int(out.1) - Int(ref.1)) + abs(Int(out.2) - Int(ref.2))
            }
        }
        #expect(outWhiteDiff * 4 < fullWhiteDiff, "Expected inpainting to remove >75% of text error vs clean backdrop, got \(outWhiteDiff) vs \(fullWhiteDiff)")
    }

    @Test("Global Invariant A: non-empty Chinese button text never silently renders 0 visible glyphs")
    func zeroSilentBlankGlyphInvariantOnCompactButton() throws {
        let block = TranslatedTextBlock(
            sourceText: "Review",
            translatedText: "审查",
            normalizedRect: CGRect(x: 0.40, y: 0.45, width: 0.20, height: 0.08),
            lineCount: 1,
            backgroundRed: 245.0 / 255.0,
            backgroundGreen: 245.0 / 255.0,
            backgroundBlue: 245.0 / 255.0,
            isDarkBackground: false,
            isCleanUniformSurface: true
        )
        // Tiny 10pt tall imageRect representing an ultra-compact pill button.
        let tinyRect = NSRect(x: 0, y: 0, width: 120, height: 125)
        let laidOut = TranslationOverlayRenderer.layoutBlocks([block], in: tinyRect)
        let item = try #require(laidOut.first)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: item.font,
            .foregroundColor: item.textColor
        ]
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: item.block.translatedText, attributes: attrs))
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: item.textRect, transform: nil), nil)
        #expect(CTFrameGetVisibleStringRange(frame).length > 0)
    }

    @Test("Global Invariant B: compact gray pill button samples as clean uniform surface and keeps adjacent icon untouched")
    func compactButtonClosePerimeterSurfaceAndIconPreservation() async throws {
        let width = 360, height = 100
        let img = try Self.makeCanvas(width: width, height: height) { ctx, _ in
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

            // Light gray pill button with crisp border
            let pill = CGRect(x: 100, y: 24, width: 153, height: 52)
            let p = CGPath(roundedRect: pill, cornerWidth: 10, cornerHeight: 10, transform: nil)
            ctx.addPath(p)
            ctx.setFillColor(red: 245.0 / 255.0, green: 245.0 / 255.0, blue: 245.0 / 255.0, alpha: 1)
            ctx.fillPath()
            ctx.addPath(p)
            ctx.setStrokeColor(red: 185.0 / 255.0, green: 185.0 / 255.0, blue: 190.0 / 255.0, alpha: 1)
            ctx.setLineWidth(2.0)
            ctx.strokePath()

            // Monochrome file icon inside pill (left of "Review")
            ctx.setStrokeColor(red: 0.42, green: 0.42, blue: 0.46, alpha: 1)
            ctx.setLineWidth(2.2)
            ctx.stroke(CGRect(x: 120, y: 38, width: 16, height: 22))
            ctx.move(to: CGPoint(x: 124, y: 49))
            ctx.addLine(to: CGPoint(x: 132, y: 49))
            ctx.strokePath()

            let attr = NSAttributedString(string: "Review", attributes: [
                .font: NSFont.systemFont(ofSize: 22, weight: .medium),
                .foregroundColor: NSColor(srgbRed: 0.25, green: 0.25, blue: 0.28, alpha: 1)
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.saveGState()
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: 148, y: 42)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }

        // Tight rect strictly around "Review" text (right of icon x=120..136)
        let reviewRect = CGRect(x: 147.0 / Double(width), y: 35.0 / Double(height), width: 82.0 / Double(width), height: 28.0 / Double(height))
        let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: img, rects: [reviewRect])
        let p = try #require(profiles.first)
        #expect(!p.isComplex, "Expected uniform #F5F5F5 pill button to avoid complex inpainting fallback")
        #expect(!p.isDark)
        #expect(abs(p.startR - 245.0 / 255.0) < 0.06)

        let translatedBlock = TranslatedTextBlock(
            sourceText: "Review",
            translatedText: "审查",
            normalizedRect: reviewRect,
            lineCount: 1,
            backgroundRed: p.startR,
            backgroundGreen: p.startG,
            backgroundBlue: p.startB,
            isDarkBackground: p.isDark,
            isComplexBackground: p.isComplex,
            isCleanUniformSurface: p.isCleanUniformSurface
        )
        let out = try TranslationOverlayRenderer.renderCompositeImage(base: img, blocks: [translatedBlock], scale: 1.0)
        // Verify dark Chinese ink pixels exist inside the button text region AND icon pixels are untouched
        var darkTextPx = 0
        for y in 34..<66 {
            for x in 148..<232 {
                let c = try Self.rgba(out, x: x, y: y)
                if c.0 < 150 && c.1 < 150 && c.2 < 150 {
                    darkTextPx += 1
                }
            }
        }
        #expect(darkTextPx > 40, "Expected crisp dark Chinese glyphs rendered inside Review pill, got \(darkTextPx)")

        var iconDiffPx = 0
        for y in 36..<64 {
            for x in 116..<140 {
                let a = try Self.rgba(img, x: x, y: y)
                let b = try Self.rgba(out, x: x, y: y)
                if a.0 != b.0 || a.1 != b.1 || a.2 != b.2 {
                    iconDiffPx += 1
                }
            }
        }
        #expect(iconDiffPx == 0, "Expected monochrome file icon untouched, got \(iconDiffPx) modified pixels")
    }
}
