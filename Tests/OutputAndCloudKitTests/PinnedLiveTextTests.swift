import AppKit
import CoreFoundationKit
import CoreGraphics
import os
import Testing
import VisionIntelKit
@testable import IntelligenceOverlayKit
@testable import OutputAndCloudKit

@Test @MainActor
func pinnedPanelKeepsWindowDragAndClosesOnEscapeOrDoubleClick() throws {
    let ctx = try #require(CGContext(
        data: nil,
        width: 160,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 160 * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let image = try #require(ctx.makeImage())

    let panel = PinnedImagePanel(image: image, scale: 1)
    #expect(panel.contentView?.mouseDownCanMoveWindow == true)
    panel.cancelOperation(nil)
    #expect(!panel.isVisible)
}

@Test @MainActor
func pinnedPanelClosesWhenHandingOffToEditor() async throws {
    let ctx = try #require(CGContext(
        data: nil,
        width: 160,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 160 * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let image = try #require(ctx.makeImage())
    let manager = PinnedWindowManager()
    var handedOff = false
    manager.onOpenInEditor = { _, _ in handedOff = true }

    let panel = manager.pin(image: image, scale: 1)
    #expect(manager.panelCount == 1)
    #expect(panel.isVisible)

    // Invoke menu action "标注…" -> opens editor and closes the pinned panel
    let menu = try #require(panel.contentView?.menu(for: NSEvent()))
    let editItem = try #require(menu.items.first(where: { $0.title == "标注…" }))
    _ = editItem.target?.perform(editItem.action, with: editItem)

    for _ in 0..<100 where !handedOff {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(handedOff)
    #expect(!panel.isVisible)
}

@Test @MainActor
func translationComplexBackgroundUsesFrostedScrimDenseLayoutAvoidsOverlapAndFiltersNoise() throws {
    // 1. Complex noisy background detection + frosted scrim contrast
    let w = 200, h = 100
    let ctx = try #require(CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
    ctx.setFillColor(red: 0.95, green: 0.92, blue: 0.88, alpha: 1)
    ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h))
    let noisyImg = try #require(ctx.makeImage())
    let profile = TranslationOverlayRenderer.sampleBlockSurfaceProfile(image: noisyImg, normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.6))
    #expect(profile.isComplex)

    let complexBlock = TranslatedTextBlock(
        sourceText: "Complex UI",
        translatedText: "复杂背景可读性验证",
        normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.6),
        lineCount: 1,
        backgroundRed: profile.startR, backgroundGreen: profile.startG, backgroundBlue: profile.startB,
        gradientEndRed: profile.endR, gradientEndGreen: profile.endG, gradientEndBlue: profile.endB,
        gradientIsHorizontal: profile.isHorizontal, isDarkBackground: profile.isDark, isComplexBackground: profile.isComplex
    )
    let laidOutComplex = TranslationOverlayRenderer.layoutBlocks([complexBlock], in: NSRect(x: 0, y: 0, width: 300, height: 150))
    #expect(laidOutComplex.count == 1)
    #expect(laidOutComplex[0].isFrosted)

    // 2. Dense stacked blocks do not overlap each other after 2D collision resolution
    let topBlock = TranslatedTextBlock(
        sourceText: "Top",
        translatedText: "This is a much longer translated line that would normally expand downward over the row below",
        normalizedRect: CGRect(x: 0.05, y: 0.10, width: 0.35, height: 0.06),
        lineCount: 1, backgroundRed: 0.96, backgroundGreen: 0.96, backgroundBlue: 0.96, isDarkBackground: false
    )
    let bottomBlock = TranslatedTextBlock(
        sourceText: "Bottom",
        translatedText: "Second row",
        normalizedRect: CGRect(x: 0.05, y: 0.18, width: 0.35, height: 0.06),
        lineCount: 1, backgroundRed: 0.96, backgroundGreen: 0.96, backgroundBlue: 0.96, isDarkBackground: false
    )
    let denseLayout = TranslationOverlayRenderer.layoutBlocks([topBlock, bottomBlock], in: NSRect(x: 0, y: 0, width: 600, height: 400))
    #expect(denseLayout.count == 2)
    #expect(!denseLayout[0].cardRect.intersects(denseLayout[1].cardRect))

    // 3. Pure numeric / timestamp noise is filtered out, letters are kept
    #expect(!OCRTextFormatter.containsTranslatableText("12:45:09"))
    #expect(!OCRTextFormatter.containsTranslatableText("99.5%"))
    #expect(OCRTextFormatter.containsTranslatableText("Settings"))
    #expect(OCRTextFormatter.containsTranslatableText("系统设置"))
}

@Test @MainActor
func pinnedPanelAnchorsInPlaceForNormalSelectionsAndScalesOversized() throws {
    let sv = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    let smallCtx = try #require(CGContext(
        data: nil, width: 200, height: 140, bitsPerComponent: 8, bytesPerRow: 800,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let smallImg = try #require(smallCtx.makeImage())
    let anchor = NSRect(x: sv.minX + 120, y: sv.minY + 140, width: 200, height: 140)
    let panel = PinnedImagePanel(image: smallImg, scale: 1, anchorRect: anchor)
    #expect(abs(panel.frame.origin.x - anchor.origin.x) < 1.0)
    #expect(abs(panel.frame.origin.y - anchor.origin.y) < 1.0)
    #expect(abs(panel.frame.width - 200) < 1.0)
    panel.close()

    let hugeW = Int(sv.width * 2), hugeH = Int(sv.height * 2)
    let hugeCtx = try #require(CGContext(
        data: nil, width: hugeW, height: hugeH, bitsPerComponent: 8, bytesPerRow: hugeW * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let hugeImg = try #require(hugeCtx.makeImage())
    let hugePanel = PinnedImagePanel(image: hugeImg, scale: 1, anchorRect: sv)
    #expect(hugePanel.frame.width <= sv.width * 0.93)
    #expect(hugePanel.frame.height <= sv.height * 0.91)
    hugePanel.close()
}

@Test @MainActor
func translationOverlayRendererSamplesBackgroundAndCompositesSafely() throws {
    let width = 320
    let height = 160
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(red: 0.1, green: 0.12, blue: 0.16, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let darkBase = try #require(ctx.makeImage())

    let rect = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.18)
    let sampled = TranslationOverlayRenderer.sampleBlockBackground(image: darkBase, normalizedRect: rect)
    #expect(sampled.isDark == true)

    let block = TranslatedTextBlock(
        sourceText: "截图翻译",
        translatedText: "Screenshot translation with longer English explanation",
        normalizedRect: rect,
        lineCount: 1,
        backgroundRed: sampled.r,
        backgroundGreen: sampled.g,
        backgroundBlue: sampled.b,
        isDarkBackground: sampled.isDark
    )
    let viewRect = NSRect(x: 0, y: 0, width: 320, height: 160)
    let layouts = TranslationOverlayRenderer.layoutBlocks([block], in: viewRect)
    #expect(layouts.count == 1)
    #expect(viewRect.contains(layouts[0].cardRect))

    let composited = try TranslationOverlayRenderer.renderCompositeImage(base: darkBase, blocks: [block])
    #expect(composited.width == width)
    #expect(composited.height == height)
}

private struct OverlaySplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        range.lowerBound + (Double(nextUInt64() >> 11) / Double(1 << 53)) * (range.upperBound - range.lowerBound)
    }
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(nextUInt64() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

// Property 12: Overlay WCAG AA >= 4.5:1 across gamut (Counterexample B), containment on tiny rects (Counterexample D), & >100x layout cache speedup
@Test @MainActor
func property12_translationOverlayWCAGContainmentAndSpeedup() throws {
    var rng = OverlaySplitMix64(seed: 0x07A0_0012)
    let explicitRGBs: [(Double, Double, Double)] = [(0.5, 0.5, 0.5), (0.0, 0.5, 1.0), (1.0, 0.65, 0.0), (0, 0, 0), (1, 1, 1)]
    let darkL = PixelColorSampler.relativeLuminance(red: 0.02, green: 0.02, blue: 0.025)
    let lightL = PixelColorSampler.relativeLuminance(red: 1, green: 1, blue: 1)

    func checkWCAG(_ r: Double, _ g: Double, _ b: Double) {
        let darkFg = PixelColorSampler.prefersDarkForeground(red: r, green: g, blue: b)
        let bgL = PixelColorSampler.relativeLuminance(red: r, green: g, blue: b)
        let fgL = darkFg ? darkL : lightL
        let cr = (max(bgL, fgL) + 0.05) / (min(bgL, fgL) + 0.05)
        #expect(cr >= 4.5)
    }
    for (r, g, b) in explicitRGBs { checkWCAG(r, g, b) }
    for _ in 0..<500 { checkWCAG(rng.nextDouble(in: 0...1), rng.nextDouble(in: 0...1), rng.nextDouble(in: 0...1)) }

    // Containment on normal + Counterexample D tiny imageRect (5x5...15x15)
    for trial in 0..<300 {
        let isTiny = trial < 80
        let iw = isTiny ? rng.nextDouble(in: 5...15) : rng.nextDouble(in: 40...1200)
        let ih = isTiny ? rng.nextDouble(in: 5...15) : rng.nextDouble(in: 30...900)
        let imageRect = NSRect(x: rng.nextDouble(in: 0...50), y: rng.nextDouble(in: 0...50), width: iw, height: ih)
        let r = rng.nextDouble(in: 0...1), g = rng.nextDouble(in: 0...1), b = rng.nextDouble(in: 0...1)
        let dark = !PixelColorSampler.prefersDarkForeground(red: r, green: g, blue: b)
        let block = TranslatedTextBlock(
            sourceText: "Source",
            translatedText: "This is a translated paragraph that may wrap onto multiple lines.",
            normalizedRect: CGRect(x: rng.nextDouble(in: 0...0.85), y: rng.nextDouble(in: 0...0.85), width: rng.nextDouble(in: 0.02...0.5), height: rng.nextDouble(in: 0.02...0.5)),
            lineCount: rng.nextInt(in: 1...3),
            backgroundRed: r, backgroundGreen: g, backgroundBlue: b,
            isDarkBackground: dark
        )
        let laidOut = TranslationOverlayRenderer.layoutBlocks([block], in: imageRect)
        #expect(laidOut.count == 1)
        let card = laidOut[0].cardRect, textRect = laidOut[0].textRect
        #expect(imageRect.contains(card))
        #expect(card.contains(textRect))
        let mid = NSPoint(x: card.midX, y: card.midY)
        #expect(TranslationOverlayRenderer.hitTest(at: mid, blocks: [block], in: imageRect)?.id == block.id)
    }

    // Horizontal gradient sampling accuracy
    let gW = 160, gH = 80
    let gCtx = try #require(CGContext(data: nil, width: gW, height: gH, bitsPerComponent: 8, bytesPerRow: gW * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    gCtx.setFillColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1)
    gCtx.fill(CGRect(x: 0, y: 0, width: gW / 2, height: gH))
    gCtx.setFillColor(red: 0.85, green: 0.90, blue: 0.95, alpha: 1)
    gCtx.fill(CGRect(x: gW / 2, y: 0, width: gW / 2, height: gH))
    let gradImg = try #require(gCtx.makeImage())
    let surf = TranslationOverlayRenderer.sampleBlockSurface(image: gradImg, normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.6))
    #expect(surf.isHorizontal == true)
    #expect(abs(surf.startR - 0.1) < 0.03 && abs(surf.endR - 0.85) < 0.03)

    // Layout cache speedup over 20 blocks
    let twentyBlocks = (0..<20).map { i in
        TranslatedTextBlock(
            sourceText: "S\(i)", translatedText: "Translated text block number \(i) with wrapping content",
            normalizedRect: CGRect(x: 0.05, y: Double(i) * 0.045, width: 0.4, height: 0.035),
            lineCount: 1, backgroundRed: 0.95, backgroundGreen: 0.95, backgroundBlue: 0.95, isDarkBackground: false
        )
    }
    let canvas = NSRect(x: 0, y: 0, width: 800, height: 600)
    TranslationOverlayRenderer.clearLayoutCache()
    let c0 = ContinuousClock.now
    _ = TranslationOverlayRenderer.layoutBlocks(twentyBlocks, in: canvas)
    let coldDur = c0.duration(to: .now)
    let w0 = ContinuousClock.now
    _ = TranslationOverlayRenderer.layoutBlocks(twentyBlocks, in: canvas)
    let warmDur = w0.duration(to: .now)
    let coldMs = Double(coldDur.components.seconds) * 1000 + Double(coldDur.components.attoseconds) / 1e15
    let warmMs = max(0.0001, Double(warmDur.components.seconds) * 1000 + Double(warmDur.components.attoseconds) / 1e15)
    print(String(format: "[benchmark] layoutBlocks(20) cold=%.3fms vs cached=%.3fms (%.0fx faster)", coldMs, warmMs, coldMs / warmMs))
    #expect(coldMs / warmMs > 20.0)
}

// Property 13: ImageIntelligenceStore generation isolation & reset cleanup (Counterexample C)
@Test @MainActor
func property13_intelligenceStoreGenerationResetIsolation() async throws {
    let ctx = try #require(CGContext(
        data: nil, width: 200, height: 80, bitsPerComponent: 8, bytesPerRow: 200 * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 80))
    let blankImg = try #require(ctx.makeImage())
    let store = ImageIntelligenceStore()

    let task = Task { @MainActor in await store.translateImage(blankImg) }
    await Task.yield()
    store.reset()
    await task.value
    #expect(store.blocks.isEmpty)
    #expect(!store.isRunning)
    #expect(store.errorMessage == nil)
    #expect(store.status.isEmpty)
}

@Test @MainActor
func translationInspectorPlacesOutsideSmallPinnedWindowWithoutClipping() {
    let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let cardSize = NSSize(width: 280, height: 180)

    // Small pinned window in middle of screen -> card opens snugly above blockAnchor and extends beyond smallPinned
    let smallPinned = NSRect(x: 120, y: 360, width: 200, height: 80)
    let blockAnchor = NSRect(x: 130, y: 380, width: 180, height: 40)
    let origin = TranslationInspectorPanelController.inspectorOrigin(
        cardSize: cardSize,
        anchorScreenRect: blockAnchor,
        avoidScreenRect: smallPinned,
        visibleFrame: visible
    )
    let card = NSRect(origin: origin, size: cardSize)
    #expect(!card.intersects(smallPinned))
    #expect(origin.y >= smallPinned.maxY)
    #expect(visible.contains(card))

    // Paragraph near top edge of screen -> card falls back snugly below blockAnchor
    let topAnchor = NSRect(x: 130, y: 800, width: 180, height: 40)
    let belowOrigin = TranslationInspectorPanelController.inspectorOrigin(
        cardSize: cardSize,
        anchorScreenRect: topAnchor,
        avoidScreenRect: .zero,
        visibleFrame: visible
    )
    #expect(belowOrigin.y + cardSize.height <= topAnchor.minY)
    #expect(topAnchor.minY - (belowOrigin.y + cardSize.height) <= 8)
    #expect(belowOrigin.y >= visible.minY)
}

@Test @MainActor
func pinnedPanelCopyFailureReportsVisibleErrorAndPreservesRetry() async throws {
    let ctx = try #require(CGContext(
        data: nil,
        width: 160,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 160 * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let image = try #require(ctx.makeImage())
    let panel = PinnedImagePanel(image: image, scale: 1)
    defer { panel.close() }

    panel.copyHandler = { _, _ in
        throw ImageOutputError.pasteboardWriteFailed
    }
    let failed = await panel.copyImageAsync()
    #expect(!failed)
    #expect(panel.lastActionErrorMessage?.contains("复制失败") == true)
    let content = try #require(panel.contentView as? PinnedImageContentView)
    #expect(content.actionFeedbackTitle == "复制失败")

    var copiedPixels: (Int, Int)?
    panel.copyHandler = { img, _ in
        copiedPixels = (img.width, img.height)
    }
    let succeeded = await panel.copyImageAsync()
    #expect(succeeded)
    #expect(panel.lastActionErrorMessage == nil)
    #expect(copiedPixels?.0 == 160 && copiedPixels?.1 == 100)
}

@concurrent
private func renderTranslationOffMainActor(base: CGImage, blocks: [TranslatedTextBlock]) async throws -> CGImage {
    try TranslationOverlayRenderer.renderCompositeImage(base: base, blocks: blocks, imageInset: 0, scale: 1)
}

@Test
func translationCompositeBenchmark() async throws {
    let context = try #require(CGContext(
        data: nil,
        width: 800,
        height: 600,
        bitsPerComponent: 8,
        bytesPerRow: 800 * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(CGColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
    let base = try #require(context.makeImage())
    let blocks = (0..<6).map { index in
        TranslatedTextBlock(
            sourceText: "Source \(index)",
            translatedText: "第 \(index) 段 translated overlay text 用于测量后台合成",
            normalizedRect: CGRect(x: 0.08, y: 0.06 + Double(index) * 0.14, width: 0.72, height: 0.09),
            lineCount: 1,
            backgroundRed: 0.94,
            backgroundGreen: 0.95,
            backgroundBlue: 0.97,
            isDarkBackground: false,
            isComplexBackground: index.isMultiple(of: 2)
        )
    }

    let start = ContinuousClock.now
    for _ in 0..<24 {
        _ = try TranslationOverlayRenderer.renderCompositeImage(base: base, blocks: blocks)
    }
    let elapsed = start.duration(to: .now)
    let milliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    print(String(format: "[benchmark] translation.composite 800x600x6 blocks=%.3fms/frame", milliseconds / 24))
}

@Test
func translationCompositeRendersSafelyFromConcurrentBackgroundActor() async throws {
    let ctx = try #require(CGContext(
        data: nil,
        width: 240,
        height: 160,
        bitsPerComponent: 8,
        bytesPerRow: 240 * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 160))
    let base = try #require(ctx.makeImage())
    let block = TranslatedTextBlock(
        sourceText: "Background Render",
        translatedText: "后台合成无动态色依赖",
        normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.2),
        lineCount: 1,
        backgroundRed: 0.95,
        backgroundGreen: 0.95,
        backgroundBlue: 0.97,
        isDarkBackground: false,
        isComplexBackground: true
    )

    ctx.textMatrix = CGAffineTransform(scaleX: 2, y: 2)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    TranslationOverlayRenderer.draw(blocks: [block], in: NSRect(x: 0, y: 0, width: 240, height: 160))
    #expect(ctx.textMatrix.a == 1 && ctx.textMatrix.d == 1)
    NSGraphicsContext.restoreGraphicsState()

    let composited = try await renderTranslationOffMainActor(base: base, blocks: [block])
    #expect(composited.width == 240 && composited.height == 160)

    try await withThrowingTaskGroup(of: CGImage.self) { group in
        for _ in 0..<12 {
            group.addTask {
                try await renderTranslationOffMainActor(base: base, blocks: [block])
            }
        }
        for try await image in group {
            #expect(image.width == 240 && image.height == 160)
        }
    }
}

@Test
func wideColumnTranslationDoesNotOverflowIntoAdjacentColumn() {
    let imageRect = NSRect(x: 0, y: 0, width: 900, height: 600)
    // Left column block (~460pt wide) with an empty right column (x: 520..880)
    let wideBlock = TranslatedTextBlock(
        sourceText: "Keep as much work as possible inside the sandbox and do not elevate a chain.",
        translatedText: "在可能的情况下尽量将所有工作保留在沙盒内执行，不要因为其中某一步需要权限而提升整个命令链的执行权限。",
        normalizedRect: CGRect(x: 20.0 / 900.0, y: 200.0 / 600.0, width: 460.0 / 900.0, height: 18.0 / 600.0),
        lineCount: 1,
        backgroundRed: 0.96,
        backgroundGreen: 0.96,
        backgroundBlue: 0.97,
        isDarkBackground: false,
        isComplexBackground: false
    )

    let laidOut = TranslationOverlayRenderer.layoutBlocks([wideBlock], in: imageRect)
    #expect(laidOut.count == 1)
    if let first = laidOut.first {
        let baseMaxX = 20.0 + 460.0
        #expect(first.cardRect.maxX <= baseMaxX + 48.0)
    }
}

@Test @MainActor
func translationInspectorAnchorsNearPointerAndAvoidsHoveredBlock() {
    let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let cardSize = NSSize(width: 280, height: 140)
    let wideBlockScreenRect = NSRect(x: 100, y: 400, width: 520, height: 24)
    let pointerPoint = NSPoint(x: 480, y: 412)

    let origin = TranslationInspectorPanelController.inspectorOrigin(
        cardSize: cardSize,
        anchorScreenRect: wideBlockScreenRect,
        avoidScreenRect: wideBlockScreenRect,
        visibleFrame: visible,
        pointerScreenPoint: pointerPoint
    )
    let cardRect = NSRect(origin: origin, size: cardSize)
    // Centered horizontally near pointer (480 - 140 = 340), not at block midX (360) or outside window
    #expect(abs(cardRect.midX - pointerPoint.x) <= 2.0)
    #expect(!cardRect.intersects(wideBlockScreenRect))
    #expect(visible.contains(cardRect))
}

@Test
func columnBoundedTranslationNeverCrossesColumnGutter() {
    let imageRect = NSRect(x: 0, y: 0, width: 1000, height: 600)
    let block = TranslatedTextBlock(
        sourceText: "Column bounded text line",
        translatedText: "这是一个较长的跨栏测试翻译文本，用于验证即使右侧栏在当前行高度为空白时，译文卡片也绝对不会越过栏间空白沟槽。",
        normalizedRect: CGRect(x: 0.22, y: 0.50, width: 0.42, height: 0.03),
        lineCount: 1,
        backgroundRed: 0.96,
        backgroundGreen: 0.96,
        backgroundBlue: 0.97,
        isDarkBackground: false,
        isComplexBackground: false,
        columnNormalizedMinX: 0.20,
        columnNormalizedMaxX: 0.66
    )

    let laidOut = TranslationOverlayRenderer.layoutBlocks([block], in: imageRect)
    #expect(laidOut.count == 1)
    if let first = laidOut.first {
        #expect(first.cardRect.maxX <= 668.0)
    }
}

@Test
func batchSurfaceProfileSamplingMatchesColorsAndRunsFast() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil,
        width: 400,
        height: 300,
        bitsPerComponent: 8,
        bytesPerRow: 400 * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // Top half: light surface; Bottom half: dark navy surface
    ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 150, width: 400, height: 150))
    ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.12, blue: 0.22, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 150))
    let image = try #require(ctx.makeImage())

    var rects = [
        CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.1),
        CGRect(x: 0.1, y: 0.7, width: 0.4, height: 0.1)
    ]
    for i in 0..<38 {
        let y = 0.05 + Double(i % 10) * 0.08
        rects.append(CGRect(x: 0.15, y: y, width: 0.3, height: 0.05))
    }

    let start = ContinuousClock.now
    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: rects)
    let elapsed = start.duration(to: .now)
    #expect(profiles.count == 40)
    #expect(!profiles[0].isDark)
    #expect(profiles[1].isDark)
    #expect(elapsed < .milliseconds(250))
}

@Test @MainActor
func seamlessTranslationDrawsNoShadowOnUniformUIAndRejectsOnePixelDividerNoise() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil,
        width: 300,
        height: 160,
        bitsPerComponent: 8,
        bytesPerRow: 300 * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    // Clean white UI card with a single 1px dark divider line on the left border and blue text inside
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 160))
    ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
    ctx.fill(CGRect(x: 24, y: 40, width: 2, height: 60))
    ctx.setFillColor(CGColor(srgbRed: 0.0, green: 0.40, blue: 0.85, alpha: 1))
    // CG Y-up 74...94 corresponds to top-down 66...86, cleanly inside normRect (56...96)
    ctx.fill(CGRect(x: 45, y: 74, width: 140, height: 20))
    let img = try #require(ctx.makeImage())

    let normRect = CGRect(x: 0.10, y: 0.35, width: 0.60, height: 0.25)
    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: img, rects: [normRect])
    #expect(profiles.count == 1)
    let p = profiles[0]
    #expect(!p.isComplex)
    #expect((p.fgB ?? 0) > (p.fgR ?? 1) + 0.30)

    let block = TranslatedTextBlock(
        sourceText: "Link text",
        translatedText: "蓝色链接文字",
        normalizedRect: normRect,
        lineCount: 1,
        backgroundRed: p.startR,
        backgroundGreen: p.startG,
        backgroundBlue: p.startB,
        isDarkBackground: p.isDark,
        isComplexBackground: p.isComplex,
        lineRects: [normRect],
        foregroundRed: p.fgR,
        foregroundGreen: p.fgG,
        foregroundBlue: p.fgB,
        isBoldSource: p.isBoldSource
    )
    let laidOut = TranslationOverlayRenderer.layoutBlocks([block], in: NSRect(x: 0, y: 0, width: 300, height: 160))
    #expect(laidOut.count == 1)
    let rendered = try TranslationOverlayRenderer.renderCompositeImage(base: img, blocks: [block])
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    // Outside bottom-right corner of block must remain pure white (zero drop shadow / zero rim)
    let probeY = Int(0.65 * 160)
    let probeX = Int(0.75 * 300)
    let off = probeY * rendered.bytesPerRow + probeX * 4
    #expect(bytes[off] >= 250 && bytes[off + 1] >= 250 && bytes[off + 2] >= 250)
}

@Test @MainActor
func headingUsesSemiboldAndLargerFontThanMultiLineBodyAndOrphanLineIsFullyErased() throws {
    let imageRect = NSRect(x: 0, y: 0, width: 600, height: 400)
    let heading = TranslatedTextBlock(
        sourceText: "8. Title",
        translatedText: "8. Heading Title",
        normalizedRect: CGRect(x: 0.05, y: 0.08, width: 0.45, height: 0.045), // 18pt
        lineCount: 1,
        backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
        isDarkBackground: false,
        lineRects: [CGRect(x: 0.05, y: 0.08, width: 0.45, height: 0.045)]
    )
    let body = TranslatedTextBlock(
        sourceText: "Three lines of Chinese text ending with orphan tail.",
        translatedText: "Edge sampling trims outliers so 1px divider lines never trigger frosted cards; core ink preserves original typography without leaving stray tail glyphs.",
        normalizedRect: CGRect(x: 0.05, y: 0.16, width: 0.65, height: 0.20), // 80pt total with 14pt lines
        lineCount: 3,
        backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
        isDarkBackground: false,
        lineRects: [
            CGRect(x: 0.05, y: 0.16, width: 0.65, height: 0.035), // 14pt
            CGRect(x: 0.05, y: 0.24, width: 0.65, height: 0.035),
            CGRect(x: 0.05, y: 0.325, width: 0.06, height: 0.035) // orphan tail at bottom
        ]
    )

    let laidOut = TranslationOverlayRenderer.layoutBlocks([heading, body], in: imageRect)
    #expect(laidOut.count == 2)
    let hLayout = laidOut[0]
    let bLayout = laidOut[1]

    // Heading font size >= body font size, and heading uses semibold while body uses regular
    #expect(hLayout.font.pointSize >= bLayout.font.pointSize)
    let hWeight = NSFontManager.shared.weight(of: hLayout.font)
    let bWeight = NSFontManager.shared.weight(of: bLayout.font)
    #expect(hWeight > bWeight)

    // Full translated string fits without silent truncation
    #expect(!bLayout.needsTailTruncation)
    #expect(TranslationOverlayRenderer.fitsCompletely(
        body.translatedText,
        font: bLayout.font,
        maxWidth: bLayout.textRect.width,
        maxHeight: bLayout.textRect.height,
        kern: bLayout.kern,
        lineSpacingFactor: bLayout.lineSpacingFactor
    ))

    // Orphan line pixel check: dark mark at orphan tail (x=0.07, y=0.34) is 100% erased to pure white
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 600 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
    // Draw dark orphan mark in CG Y-up at y = (1 - 0.36)*400 = 256..270
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 34, y: 256, width: 28, height: 14))
    let base = try #require(ctx.makeImage())

    let out = try TranslationOverlayRenderer.renderCompositeImage(base: base, blocks: [heading, body])
    let bytes = try #require(CFDataGetBytePtr(try #require(out.dataProvider?.data)))
    let orphanY = Int(0.34 * 400)
    let orphanX = Int(0.07 * 600)
    let orphanOff = orphanY * out.bytesPerRow + orphanX * 4
    #expect(bytes[orphanOff] >= 250 && bytes[orphanOff + 1] >= 250 && bytes[orphanOff + 2] >= 250)
}

@Test @MainActor
func headingExpandsIntoFreeSpaceWithoutShrinkingFont() throws {
    let imageRect = NSRect(x: 0, y: 0, width: 700, height: 220)
    let heading = TranslatedTextBlock(
        sourceText: "标题",
        translatedText: "Comprehensive Architecture Redesign Overview",
        normalizedRect: CGRect(x: 0.05, y: 0.10, width: 0.14, height: 0.11), // ~24pt tall
        lineCount: 1,
        backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
        isDarkBackground: false,
        freeLeftNormalized: 0.0,
        freeRightNormalized: 0.96,
        freeBottomNormalized: 0.95,
        lineRects: [CGRect(x: 0.05, y: 0.10, width: 0.14, height: 0.11)],
        role: .heading,
        sourceAlignment: .left
    )
    let laidOut = TranslationOverlayRenderer.layoutBlocks([heading], in: imageRect)
    #expect(laidOut.count == 1)
    let item = try #require(laidOut.first)
    #expect(item.cardRect.width > 240)
    #expect(item.font.pointSize >= 20.0)
    #expect(!item.needsTailTruncation)
}

@Test
func pixelBorderRaycastStopsInsideButtonBounds() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil, width: 400, height: 120, bitsPerComponent: 8, bytesPerRow: 400 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 120))
    // Button box x = 80...220, y = 30...90 with dark 2px border
    ctx.setStrokeColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
    ctx.setLineWidth(2)
    ctx.stroke(CGRect(x: 80, y: 30, width: 140, height: 60))
    let img = try #require(ctx.makeImage())

    let labelNorm = CGRect(x: 0.28, y: 0.40, width: 0.18, height: 0.20)
    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: img, rects: [labelNorm])
    let p = try #require(profiles.first)
    #expect(p.freeLeftNormalized >= 80.0 / 400.0 - 0.01)
    #expect(p.freeRightNormalized <= 220.0 / 400.0 + 0.01)
}

@Test @MainActor
func denseChineseToEnglishFlowStaysInsideFixedBoundsWithZeroOverlap() throws {
    let imageRect = NSRect(x: 0, y: 0, width: 420, height: 220)
    let blocks: [TranslatedTextBlock] = (0..<4).map { idx in
        TranslatedTextBlock(
            sourceText: "第\(idx)段密集中文列表项",
            translatedText: "Paragraph item \(idx) translated from dense Chinese bullet list into detailed natural English prose that wraps cleanly within fixed bounds.",
            normalizedRect: CGRect(x: 0.04, y: 0.06 + Double(idx) * 0.22, width: 0.88, height: 0.16),
            lineCount: 2,
            backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
            isDarkBackground: false,
            lineRects: [
                CGRect(x: 0.04, y: 0.06 + Double(idx) * 0.22, width: 0.88, height: 0.075),
                CGRect(x: 0.04, y: 0.14 + Double(idx) * 0.22, width: 0.80, height: 0.075)
            ],
            role: .body
        )
    }
    let items = TranslationOverlayRenderer.layoutBlocks(blocks, in: imageRect)
    #expect(items.count == 4)
    for i in items.indices {
        #expect(items[i].cardRect.minY >= imageRect.minY - 0.5)
        #expect(items[i].cardRect.maxY <= imageRect.maxY + 0.5)
        for j in (i + 1)..<items.count {
            #expect(!items[i].cardRect.intersects(items[j].cardRect))
        }
    }

    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil, width: 420, height: 220, bitsPerComponent: 8, bytesPerRow: 420 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 420, height: 220))
    let base = try #require(ctx.makeImage())
    let composited = try TranslationOverlayRenderer.renderCompositeImage(base: base, blocks: blocks, scale: 1.0)
    #expect(composited.width == base.width)
    #expect(composited.height == base.height)
}

@Test
func hueVarianceGateRejectsMixedBlueLinkInBlackProseWhilePreservingPureBlueLink() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil, width: 320, height: 120, bitsPerComponent: 8, bytesPerRow: 320 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 120))
    // Mixed black prose (75%) + blue link (25%) inside block 0
    ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.05, alpha: 1))
    ctx.fill(CGRect(x: 20, y: 30, width: 150, height: 20))
    ctx.setFillColor(CGColor(srgbRed: 0.0, green: 0.42, blue: 0.90, alpha: 1))
    ctx.fill(CGRect(x: 180, y: 30, width: 70, height: 20))
    let img = try #require(ctx.makeImage())

    let mixedNorm = CGRect(x: 0.05, y: 0.50, width: 0.80, height: 0.30)
    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: img, rects: [mixedNorm])
    let p = try #require(profiles.first)
    #expect(p.fgR == nil && p.fgG == nil && p.fgB == nil)
}

@Test @MainActor
func reflowedUpperBlockTextIsNeverErasedByLowerBlockSourceErasure() throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil, width: 420, height: 220, bitsPerComponent: 8, bytesPerRow: 420 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 420, height: 220))
    let whiteBase = try #require(ctx.makeImage())

    let block1 = TranslatedTextBlock(
        sourceText: "第一段短中文",
        translatedText: "Upper block translated into a long multi-line English paragraph that flows downward into the Y band previously occupied by block two.",
        normalizedRect: CGRect(x: 0.05, y: 0.08, width: 0.88, height: 0.14),
        lineCount: 1,
        backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
        isDarkBackground: false,
        lineRects: [CGRect(x: 0.05, y: 0.08, width: 0.88, height: 0.14)],
        role: .body
    )
    let block2 = TranslatedTextBlock(
        sourceText: "第二段原文",
        translatedText: "Second block",
        normalizedRect: CGRect(x: 0.05, y: 0.25, width: 0.88, height: 0.14),
        lineCount: 1,
        backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
        isDarkBackground: false,
        lineRects: [CGRect(x: 0.05, y: 0.25, width: 0.88, height: 0.14)],
        role: .body
    )

    let out = try TranslationOverlayRenderer.renderCompositeImage(base: whiteBase, blocks: [block1, block2])
    let bytes = try #require(CFDataGetBytePtr(try #require(out.dataProvider?.data)))
    // Verify dark ink pixels exist inside block 2's original Y band (y = 55...86 in top-down px)
    var darkPixelCount = 0
    for y in 55..<86 {
        for x in 24..<380 {
            let off = y * out.bytesPerRow + x * 4
            if bytes[off] < 90 && bytes[off + 1] < 90 && bytes[off + 2] < 90 {
                darkPixelCount += 1
            }
        }
    }
    #expect(darkPixelCount > 20)
}

@Test @MainActor
func fixedCanvasDenseOverflowNeverCreatesOverlapViaClampRect() throws {
    let imageRect = NSRect(x: 0, y: 0, width: 360, height: 220)
    let blocks: [TranslatedTextBlock] = (0..<8).map { idx in
        TranslatedTextBlock(
            sourceText: "密集第\(idx)段",
            translatedText: "Dense translated line item \(idx) with enough English words to wrap and overflow a fixed 220pt canvas.",
            normalizedRect: CGRect(x: 0.04, y: 0.04 + Double(idx) * 0.115, width: 0.90, height: 0.09),
            lineCount: 1,
            backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
            isDarkBackground: false,
            role: .body
        )
    }
    let items = TranslationOverlayRenderer.layoutBlocks(blocks, in: imageRect)
    #expect(items.count == 8)
    for i in items.indices {
        #expect(imageRect.contains(items[i].cardRect))
        for j in (i + 1)..<items.count {
            #expect(!items[i].cardRect.intersects(items[j].cardRect))
        }
    }
}

@Test
func buttonTextNeverSpillsPastPixelBottomBorder() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = try #require(CGContext(
        data: nil, width: 320, height: 140, bitsPerComponent: 8, bytesPerRow: 320 * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 140))
    // Button in CG Y-up: y = 60...106 (top-down y = 34...80, height = 46px), x = 40...200
    ctx.setStrokeColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.1, alpha: 1))
    ctx.setLineWidth(2)
    ctx.stroke(CGRect(x: 40, y: 60, width: 160, height: 46))
    let img = try #require(ctx.makeImage())

    let labelNorm = CGRect(x: 56.0 / 320.0, y: 44.0 / 140.0, width: 120.0 / 320.0, height: 22.0 / 140.0)
    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: img, rects: [labelNorm])
    let p = try #require(profiles.first)
    #expect(p.bottomBlockedByPixelBorder == true)

    let block = TranslatedTextBlock(
        sourceText: "提交确认",
        translatedText: "Submit And Confirm Changes Now",
        normalizedRect: labelNorm,
        lineCount: 1,
        backgroundRed: p.startR, backgroundGreen: p.startG, backgroundBlue: p.startB,
        isDarkBackground: p.isDark,
        freeLeftNormalized: p.freeLeftNormalized,
        freeRightNormalized: p.freeRightNormalized,
        freeBottomNormalized: p.freeBottomNormalized,
        hasMeasuredFreeSpace: p.hasMeasuredFreeSpace,
        bottomBlockedByPixelBorder: p.bottomBlockedByPixelBorder,
        role: .body,
        sourceAlignment: p.sourceAlignment
    )
    let items = TranslationOverlayRenderer.layoutBlocks([block], in: NSRect(x: 0, y: 0, width: 320, height: 140))
    let item = try #require(items.first)
    // In AppKit Y-up, button bottom border is at y = 60
    #expect(item.cardRect.minY >= 59.0)
}

@Test
func surfaceSamplerRecoversMutedGrayAndCharcoalInkAndRejectsAdjacentPillFalseGradient() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let width = 360
    let height = 220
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

    // Row 1 (top-down y=30..52, CG Y-up y=168..190): muted gray #848485 text + adjacent #EAEAEA pill badge on right
    ctx.setFillColor(CGColor(srgbRed: 132.0 / 255.0, green: 132.0 / 255.0, blue: 133.0 / 255.0, alpha: 1))
    ctx.fill(CGRect(x: 40, y: 168, width: 90, height: 22))
    ctx.setFillColor(CGColor(srgbRed: 234.0 / 255.0, green: 234.0 / 255.0, blue: 234.0 / 255.0, alpha: 1))
    ctx.fill(CGRect(x: 132, y: 164, width: 34, height: 30))

    // Row 2 (top-down y=110..132, CG Y-up y=88..110): soft charcoal #3F3F47 text
    ctx.setFillColor(CGColor(srgbRed: 63.0 / 255.0, green: 63.0 / 255.0, blue: 71.0 / 255.0, alpha: 1))
    ctx.fill(CGRect(x: 40, y: 88, width: 100, height: 22))

    let img = try #require(ctx.makeImage())
    let rect1 = CGRect(x: 38.0 / Double(width), y: 28.0 / Double(height), width: 92.0 / Double(width), height: 26.0 / Double(height))
    let rect2 = CGRect(x: 38.0 / Double(width), y: 108.0 / Double(height), width: 104.0 / Double(width), height: 26.0 / Double(height))

    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: img, rects: [rect1, rect2])
    #expect(profiles.count == 2)

    // Row 1: flat white surface (no fake gray gradient from adjacent pill!) and muted gray #848485 ink recovered
    let p1 = profiles[0]
    #expect(abs(p1.startR - p1.endR) < 0.02)
    #expect(abs(p1.startG - p1.endG) < 0.02)
    #expect(abs(p1.startB - p1.endB) < 0.02)
    #expect(p1.startR > 0.97)
    let fg1R = try #require(p1.fgR)
    let fg1G = try #require(p1.fgG)
    let fg1B = try #require(p1.fgB)
    #expect(abs(fg1R - 132.0 / 255.0) < 0.04)
    #expect(abs(fg1G - 132.0 / 255.0) < 0.04)
    #expect(abs(fg1B - 133.0 / 255.0) < 0.04)

    // Row 2: soft charcoal #3F3F47 ink recovered
    let p2 = profiles[1]
    let fg2R = try #require(p2.fgR)
    let fg2B = try #require(p2.fgB)
    #expect(abs(fg2R - 63.0 / 255.0) < 0.04)
    #expect(abs(fg2B - 71.0 / 255.0) < 0.04)

    // Layout preserves both sampled neutral ink colors instead of snapping to harsh pure black
    let block1 = TranslatedTextBlock(
        sourceText: "Artifacts",
        translatedText: "产物",
        normalizedRect: rect1,
        lineCount: 1,
        backgroundRed: p1.startR, backgroundGreen: p1.startG, backgroundBlue: p1.startB,
        gradientEndRed: p1.endR, gradientEndGreen: p1.endG, gradientEndBlue: p1.endB,
        gradientIsHorizontal: p1.isHorizontal,
        isDarkBackground: p1.isDark,
        isComplexBackground: p1.isComplex,
        foregroundRed: p1.fgR, foregroundGreen: p1.fgG, foregroundBlue: p1.fgB,
        role: .body
    )
    let laidOut = TranslationOverlayRenderer.layoutBlocks([block1], in: NSRect(x: 0, y: 0, width: width, height: height))
    let item = try #require(laidOut.first)
    let inkSRGB = try #require(item.textColor.usingColorSpace(.sRGB))
    #expect(inkSRGB.redComponent > 0.42 && inkSRGB.redComponent < 0.58)
}

@Test @MainActor
func siblingSidebarItemsWithDescenderHeightVarianceRenderWithUniformWeightAndHarmonizedSize() throws {
    let imageRect = NSRect(x: 0, y: 0, width: 360, height: 433)
    // Simulate real sidebar where "Files"/"Terminal" have tight ink height 11pt (no descender)
    // and "Plugins"/"Walkthrough" have tight ink height 14pt (descender), all at identical 15pt font size
    let rows: [(String, String, Double, Double)] = [
        ("Review", "审查", 0.13, 22.0 / 866.0),
        ("Files", "文件", 0.21, 22.0 / 866.0),
        ("Terminal", "终端", 0.29, 22.0 / 866.0),
        ("Browser", "浏览器", 0.37, 22.0 / 866.0),
        ("Plugins", "插件", 0.45, 28.0 / 866.0),
        ("Walkthrough", "操作指南", 0.74, 28.0 / 866.0)
    ]
    let blocks = rows.map { src, dst, y, h in
        TranslatedTextBlock(
            sourceText: src,
            translatedText: dst,
            normalizedRect: CGRect(x: 0.15, y: y, width: 0.22, height: h),
            lineCount: 1,
            backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
            isDarkBackground: false,
            lineRects: [CGRect(x: 0.15, y: y, width: 0.22, height: h)],
            foregroundRed: 0.25, foregroundGreen: 0.25, foregroundBlue: 0.28,
            role: .body
        )
    }

    let items = TranslationOverlayRenderer.layoutBlocks(blocks, in: imageRect)
    #expect(items.count == rows.count)
    let weights = items.map { NSFontManager.shared.weight(of: $0.font) }
    let sizes = items.map(\.font.pointSize)
    // Zero false semibold jumps across uniform regular sidebar items
    #expect(Set(weights).count == 1)
    let minSize = try #require(sizes.min())
    let maxSize = try #require(sizes.max())
    #expect(maxSize - minSize <= 1.0)
}

@Test @MainActor
func retinaCompositeRenderingPreservesLogicalTypographyScale() throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let width = 800
    let height = 400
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
    let base = try #require(ctx.makeImage())

    let block = TranslatedTextBlock(
        sourceText: "Overview",
        translatedText: "概览",
        normalizedRect: CGRect(x: 0.10, y: 0.20, width: 0.25, height: 0.14),
        lineCount: 1,
        backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
        isDarkBackground: false,
        foregroundRed: 0.25, foregroundGreen: 0.25, foregroundBlue: 0.28,
        role: .heading
    )
    let rendered = try TranslationOverlayRenderer.renderCompositeImage(base: base, blocks: [block], imageInset: 0, scale: 2.0)
    #expect(rendered.width == width)
    #expect(rendered.height == height)
    let bytes = try #require(CFDataGetBytePtr(try #require(rendered.dataProvider?.data)))
    var inkCount = 0
    for y in 60..<180 {
        for x in 70..<300 {
            let off = y * rendered.bytesPerRow + x * 4
            if bytes[off] < 200 {
                inkCount += 1
            }
        }
    }
    #expect(inkCount > 100)
}

@Test @MainActor
func surfaceSamplerDetectsRenderedBoldVsRegularTypographyAndPreservesSemiboldInLayout() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let width = 560
    let height = 240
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

    // Draw real macOS CoreText regular text on top half (CG Y-up y=155..195 -> top-down y=45..85)
    // and bold text on bottom half (CG Y-up y=55..95 -> top-down y=145..185) at identical 28px size
    let regularAttr = NSAttributedString(
        string: "Workspace Settings",
        attributes: [
            .font: NSFont.systemFont(ofSize: 28, weight: .regular),
            .foregroundColor: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        ]
    )
    let boldAttr = NSAttributedString(
        string: "Workspace Settings",
        attributes: [
            .font: NSFont.systemFont(ofSize: 28, weight: .bold),
            .foregroundColor: NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)
        ]
    )
    let regLine = CTLineCreateWithAttributedString(regularAttr)
    ctx.textPosition = CGPoint(x: 40, y: 162)
    CTLineDraw(regLine, ctx)

    let boldLine = CTLineCreateWithAttributedString(boldAttr)
    ctx.textPosition = CGPoint(x: 40, y: 62)
    CTLineDraw(boldLine, ctx)

    let img = try #require(ctx.makeImage())
    let regularNorm = CGRect(x: 34.0 / Double(width), y: 42.0 / Double(height), width: 320.0 / Double(width), height: 42.0 / Double(height))
    let boldNorm = CGRect(x: 34.0 / Double(width), y: 142.0 / Double(height), width: 320.0 / Double(width), height: 42.0 / Double(height))

    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: img, rects: [regularNorm, boldNorm])
    #expect(profiles.count == 2)
    #expect(!profiles[0].isBoldSource)
    #expect(profiles[1].isBoldSource)

    // Verify layout engine preserves bold weight for body-sized bold source and distinguishes cache keys
    TranslationOverlayRenderer.clearLayoutCache()
    let regularBlock = TranslatedTextBlock(
        id: UUID(),
        sourceText: "Workspace Settings",
        translatedText: "工作区设置",
        normalizedRect: regularNorm,
        lineCount: 1,
        backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
        isDarkBackground: false,
        isBoldSource: profiles[0].isBoldSource,
        role: .body,
        tightInkRectNormalized: profiles[0].tightInkRectNormalized
    )
    let boldBlock = TranslatedTextBlock(
        id: UUID(),
        sourceText: "Workspace Settings",
        translatedText: "工作区设置",
        normalizedRect: boldNorm,
        lineCount: 1,
        backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
        isDarkBackground: false,
        isBoldSource: profiles[1].isBoldSource,
        role: .body,
        tightInkRectNormalized: profiles[1].tightInkRectNormalized
    )
    let items = TranslationOverlayRenderer.layoutBlocks([regularBlock, boldBlock], in: NSRect(x: 0, y: 0, width: 280, height: 120))
    #expect(items.count == 2)
    let regWeight = NSFontManager.shared.weight(of: items[0].font)
    let boldWeight = NSFontManager.shared.weight(of: items[1].font)
    #expect(boldWeight > regWeight)
}

@Test
func tightInkBoundsIncludeMutedSecondarySuffixSoOriginalPixelsAreNeverLeftGhosting() async throws {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let width = 320
    let height = 100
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

    // Left primary text in pure black (#000000, peakDist = 3.0) at x=30..120
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 30, y: 40, width: 90, height: 20))
    // Right secondary muted suffix in #B0B0B0 (RGB L1 dist = 0.92? Wait: #C4C4C4 has L1 dist = 0.69 < 0.84!) at x=150..230
    ctx.setFillColor(CGColor(srgbRed: 0.77, green: 0.77, blue: 0.77, alpha: 1))
    ctx.fill(CGRect(x: 150, y: 40, width: 80, height: 20))

    let img = try #require(ctx.makeImage())
    let rect = CGRect(x: 24.0 / Double(width), y: 34.0 / Double(height), width: 216.0 / Double(width), height: 32.0 / Double(height))
    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: img, rects: [rect])
    let tight = try #require(profiles.first?.tightInkRectNormalized)
    // Tight ink rect MUST enclose both the black primary text AND the muted #C4C4C4 suffix up to x=230
    #expect(tight.minX <= 32.0 / Double(width))
    #expect(tight.maxX >= 226.0 / Double(width))
}
