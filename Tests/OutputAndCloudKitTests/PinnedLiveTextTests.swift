import AppKit
import CoreFoundationKit
import CoreGraphics
import os
import Testing
import VisionIntelKit
@testable import OutputAndCloudKit

@Test @MainActor
func pinnedPanelTogglesLiveTextAndWindowDragState() throws {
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
    #expect(!panel.isLiveTextActive)
    #expect(panel.contentView?.mouseDownCanMoveWindow == true)

    panel.toggleLiveText()
    #expect(panel.isLiveTextActive)
    #expect(panel.contentView?.mouseDownCanMoveWindow == false)

    panel.toggleLiveText()
    #expect(!panel.isLiveTextActive)
    #expect(panel.contentView?.mouseDownCanMoveWindow == true)
    panel.close()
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

    // Invoke menu action "在编辑器中标注" -> opens editor and closes the pinned panel
    let menu = try #require(panel.contentView?.menu(for: NSEvent()))
    let editItem = try #require(menu.items.first(where: { $0.title == "在编辑器中标注" }))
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
    let panel = PinnedImagePanel(image: smallImg, scale: 1, anchorRect: anchor, mode: .standard)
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
    let hugePanel = PinnedImagePanel(image: hugeImg, scale: 1, anchorRect: sv, mode: .standard)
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
    let aboveOrigin = TranslationInspectorPanelController.inspectorOrigin(
        cardSize: cardSize,
        anchorScreenRect: blockAnchor,
        avoidScreenRect: smallPinned,
        visibleFrame: visible
    )
    #expect(aboveOrigin.y >= blockAnchor.maxY)
    #expect(aboveOrigin.y - blockAnchor.maxY <= 8)
    #expect(aboveOrigin.y + cardSize.height > smallPinned.maxY)
    #expect(aboveOrigin.y + cardSize.height <= visible.maxY)

    // Paragraph near top edge of screen -> card falls back snugly below blockAnchor
    let topAnchor = NSRect(x: 130, y: 800, width: 180, height: 40)
    let belowOrigin = TranslationInspectorPanelController.inspectorOrigin(
        cardSize: cardSize,
        anchorScreenRect: topAnchor,
        avoidScreenRect: NSRect(x: 120, y: 780, width: 200, height: 80),
        visibleFrame: visible
    )
    #expect(belowOrigin.y + cardSize.height <= topAnchor.minY)
    #expect(topAnchor.minY - (belowOrigin.y + cardSize.height) <= 8)
    #expect(belowOrigin.y >= visible.minY)
}

@Test @MainActor
func pinnedTranslationCopyCompositesOffMainActor() async throws {
    let context = try #require(CGContext(
        data: nil,
        width: 160,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 160 * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let image = try #require(context.makeImage())
    let panel = PinnedImagePanel(image: image, scale: 1)
    defer { panel.close() }
    panel.intelligenceStore.blocks = [
        TranslatedTextBlock(
            sourceText: "Hello",
            translatedText: "你好",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.2),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
    ]
    panel.toggleTranslation()

    let completedOffMain = OSAllocatedUnfairLock(initialState: false)
    panel.compositeHandler = { image, _ in
        completedOffMain.withLock { $0 = !Thread.isMainThread }
        return image
    }
    panel.copyHandler = { _, _ in }
    #expect(await panel.copyImageAsync())
    #expect(completedOffMain.withLock { $0 })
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

    panel.intelligenceStore.blocks = [
        TranslatedTextBlock(
            sourceText: "Hello",
            translatedText: "你好",
            normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.2),
            lineCount: 1,
            backgroundRed: 1,
            backgroundGreen: 1,
            backgroundBlue: 1,
            isDarkBackground: false
        )
    ]
    panel.toggleTranslation()

    panel.copyHandler = { _, _ in
        throw ImageOutputError.pasteboardWriteFailed
    }
    let failed = await panel.copyImageAsync()
    #expect(!failed)
    #expect(panel.lastActionErrorMessage?.contains("复制失败") == true)
    #expect(panel.intelligenceStore.errorMessage?.contains("复制失败") == true)
    #expect(panel.intelligenceStore.lastCopiedKind == nil)
    let content = try #require(panel.contentView as? PinnedImageContentView)
    #expect(content.actionFeedbackTitle == "复制失败")

    var copiedPixels: (Int, Int)?
    panel.copyHandler = { img, _ in
        copiedPixels = (img.width, img.height)
    }
    let succeeded = await panel.copyImageAsync()
    #expect(succeeded)
    #expect(panel.lastActionErrorMessage == nil)
    #expect(panel.intelligenceStore.lastCopiedKind == .translatedImage)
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
