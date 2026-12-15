import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ImageProcessingKit

private func makeMockAppWindowImage(width: Int = 260, height: Int = 160) throws -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let g = try #require(context)
    // Light macOS-like window background
    g.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1))
    g.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // Top titlebar
    g.setFillColor(CGColor(red: 0.91, green: 0.93, blue: 0.96, alpha: 1))
    g.fill(CGRect(x: 0, y: height - 28, width: width, height: 28))
    // Colored content card
    g.setFillColor(CGColor(red: 0.22, green: 0.50, blue: 0.92, alpha: 1))
    g.fill(CGRect(x: 20, y: 24, width: 110, height: 80))
    g.setFillColor(CGColor(red: 0.93, green: 0.42, blue: 0.35, alpha: 1))
    g.fill(CGRect(x: 146, y: 24, width: 94, height: 80))
    return try #require(g.makeImage())
}

@Test
func backdropConfigHasExpectedDefaults() {
    let config = BackdropConfig()
    #expect(config.padding == 40)
    #expect(config.cornerRadius == 18)
    #expect(config.shadowRadius == 28)
    #expect(config.shadowOpacity == 0.28)
}

@Test
func backdropRendererDrawsGradientMarginRealDropShadowAndCenterImage() throws {
    let baseWidth = 100
    let baseHeight = 80
    let context = CGContext(
        data: nil,
        width: baseWidth,
        height: baseHeight,
        bitsPerComponent: 8,
        bytesPerRow: baseWidth * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
    let graphics = try #require(context)
    graphics.setFillColor(CGColor(red: 0.9, green: 0.15, blue: 0.15, alpha: 1))
    graphics.fill(CGRect(x: 0, y: 0, width: baseWidth, height: baseHeight))
    let baseImage = try #require(graphics.makeImage())

    let config = BackdropConfig(
        padding: 40,
        cornerRadius: 12,
        shadowRadius: 24,
        shadowOpacity: 0.5,
        topColor: BackdropColor(red: 0.95, green: 0.95, blue: 0.95),
        bottomColor: BackdropColor(red: 0.95, green: 0.95, blue: 0.95)
    )
    let totalWidth = baseWidth + 80
    let totalHeight = baseHeight + 80
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: totalWidth,
        pixelsHigh: totalHeight,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let nsContext = NSGraphicsContext(bitmapImageRep: rep) else {
        Issue.record("无法创建 Backdrop 测试位图")
        return
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsContext
    BackdropRenderer.draw(
        image: baseImage,
        logicalSize: CGSize(width: baseWidth, height: baseHeight),
        config: config,
        in: NSRect(x: 0, y: 0, width: totalWidth, height: totalHeight),
        zoom: 1
    )
    nsContext.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()

    let rendered = try #require(rep.cgImage)
    let data = try #require(rendered.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let bpr = rendered.bytesPerRow

    // Far top-left corner should stay bright (~242)
    let cornerOffset = 2 * bpr + 2 * 4
    // Pixel right below the card (in CGImage top-down coords, card bottom is at y = 40 + 80 = 120)
    let belowCardOffset = 126 * bpr + (totalWidth / 2) * 4
    #expect(bytes[belowCardOffset] < bytes[cornerOffset])

    // Center should contain the red base image
    let centerOffset = (totalHeight / 2) * bpr + (totalWidth / 2) * 4
    #expect(bytes[centerOffset + 3] == 255)
    #expect(bytes[centerOffset] > 180)
    #expect(bytes[centerOffset] > bytes[centerOffset + 2])
}

@Test
func adaptivePaletteAndAllPresetsRenderCleanGallery() throws {
    let sample = try makeMockAppWindowImage()
    let adaptive = BackdropPalette.adaptiveConfig(for: sample, padding: 36)
    #expect(adaptive.glows.count == 2)
    #expect(adaptive.padding == 36)

    // Render all 5 built-in presets into a 5x1 gallery image for visual verification
    let cellW = 340
    let cellH = 240
    let presets = BackdropStylePreset.builtInPresets
    let galleryW = cellW * presets.count
    let galleryH = cellH
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: galleryW,
        pixelsHigh: galleryH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let nsContext = NSGraphicsContext(bitmapImageRep: rep) else {
        Issue.record("无法创建画廊位图")
        return
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsContext
    for (index, preset) in presets.enumerated() {
        let rect = NSRect(x: index * cellW, y: 0, width: cellW, height: cellH)
        let config = BackdropPalette.config(for: preset, image: sample, padding: 40)
        BackdropRenderer.draw(
            image: sample,
            logicalSize: CGSize(width: 260, height: 160),
            config: config,
            in: rect,
            zoom: 1
        )
    }
    nsContext.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()

    let gallery = try #require(rep.cgImage)
    let url = URL(fileURLWithPath: "/tmp/prismshot-backdrop-gallery.png")
    if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, gallery, nil)
        #expect(CGImageDestinationFinalize(dest))
    }
}

@Test
func customBackdropConstrainsExtremeNeonColorsAndNeutrals() throws {
    let sample = try makeMockAppWindowImage()
    let seeds: [BackdropColor] = [
        BackdropColor(red: 0, green: 1, blue: 0),       // Pure neon green
        BackdropColor(red: 1, green: 0, blue: 1),       // Pure neon magenta
        BackdropColor(red: 0.2, green: 0.5, blue: 1.0), // Vivid blue
        BackdropColor(red: 1, green: 1, blue: 1),       // Pure white
        BackdropColor(red: 0, green: 0, blue: 0)        // Pure black
    ]

    let cellW = 340
    let cellH = 240
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: cellW * seeds.count,
        pixelsHigh: cellH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let nsContext = NSGraphicsContext(bitmapImageRep: rep) else {
        Issue.record("无法创建自选背景画廊位图")
        return
    }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsContext
    for (index, seed) in seeds.enumerated() {
        let config = BackdropPalette.customConfig(seedColor: seed, padding: 40)
        #expect(config.padding == 40)
        if seed.red == 0 && seed.green == 1 && seed.blue == 0 {
            // Neon green must be softened so red/blue are not crushed to 0
            #expect(config.topColor.green <= 0.92)
            #expect(config.topColor.red > 0.15)
        }
        BackdropRenderer.draw(
            image: sample,
            logicalSize: CGSize(width: 260, height: 160),
            config: config,
            in: NSRect(x: index * cellW, y: 0, width: cellW, height: cellH),
            zoom: 1
        )
    }
    nsContext.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()

    let gallery = try #require(rep.cgImage)
    let url = URL(fileURLWithPath: "/tmp/prismshot-custom-backdrop-gallery.png")
    if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, gallery, nil)
        #expect(CGImageDestinationFinalize(dest))
    }
}

@Test
func concentricOuterCornerRadiusClipsCornersTransparentlyAndRestrainsSmallImages() throws {
    let small = try makeMockAppWindowImage(width: 120, height: 80)
    let roundedConfig = BackdropPalette.config(
        for: .oceanTeal,
        image: small,
        padding: 10,
        logicalSize: CGSize(width: 120, height: 80),
        outerRounded: true
    )
    #expect(roundedConfig.cornerRadius <= 6.5)
    #expect(roundedConfig.outerCornerRadius > roundedConfig.cornerRadius)

    let squareConfig = BackdropPalette.config(
        for: .oceanTeal,
        image: small,
        padding: 10,
        logicalSize: CGSize(width: 120, height: 80),
        outerRounded: false
    )
    #expect(squareConfig.outerCornerRadius == 0)

    func cornerAlpha(for config: BackdropConfig) throws -> UInt8 {
        let totalW = 140
        let totalH = 100
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: totalW,
            pixelsHigh: totalH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        BackdropRenderer.draw(
            image: small,
            logicalSize: CGSize(width: 120, height: 80),
            config: config,
            in: NSRect(x: 0, y: 0, width: totalW, height: totalH),
            zoom: 1
        )
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let img = try #require(rep.cgImage)
        let data = try #require(img.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        return bytes[3] // top-left pixel (0, 0) alpha
    }

    #expect(try cornerAlpha(for: roundedConfig) == 0)
    #expect(try cornerAlpha(for: squareConfig) == 255)
}

@Test
func backdropRendererDirectCGContextPreservesDisplayP3AndGlows() throws {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let srcCtx = try #require(CGContext(
        data: nil,
        width: 100,
        height: 80,
        bitsPerComponent: 8,
        bytesPerRow: 100 * 4,
        space: p3,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    srcCtx.setFillColor(CGColor(colorSpace: p3, components: [0.92, 0.18, 0.22, 1.0])!)
    srcCtx.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
    let p3Image = try #require(srcCtx.makeImage())

    let config = BackdropPalette.config(
        for: .warmSunset,
        image: p3Image,
        padding: 20,
        logicalSize: CGSize(width: 100, height: 80),
        outerRounded: true
    )
    let outCtx = try #require(CGContext(
        data: nil,
        width: 140,
        height: 120,
        bitsPerComponent: 8,
        bytesPerRow: 140 * 4,
        space: p3,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    BackdropRenderer.draw(
        image: p3Image,
        logicalSize: CGSize(width: 100, height: 80),
        config: config,
        in: CGRect(x: 0, y: 0, width: 140, height: 120),
        cg: outCtx,
        zoom: 1.0
    )
    let out = try #require(outCtx.makeImage())
    #expect(out.colorSpace?.name == CGColorSpace.displayP3)
    let bytes = try #require(CFDataGetBytePtr(try #require(out.dataProvider?.data)))
    let centerOffset = 60 * out.bytesPerRow + 70 * 4
    #expect(bytes[centerOffset] > 180)
}
