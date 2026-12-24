import AppKit
import CoreFoundationKit
import CoreGraphics
import Foundation
import Testing
@testable import OutputAndCloudKit

private struct Stage52Random {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }

    mutating func unit() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

private func stage52Block(background: (Double, Double, Double), foreground: (Double, Double, Double), p3: Bool) -> TranslatedTextBlock {
    TranslatedTextBlock(
        sourceText: "Source",
        translatedText: "Translation",
        normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.2),
        lineCount: 1,
        backgroundRed: background.0,
        backgroundGreen: background.1,
        backgroundBlue: background.2,
        isDarkBackground: false,
        foregroundRed: foreground.0,
        foregroundGreen: foreground.1,
        foregroundBlue: foreground.2,
        isDisplayP3: p3
    )
}

private func stage52RGB(_ color: NSColor) -> (Double, Double, Double) {
    let components = color.cgColor.components ?? []
    return components.count >= 3 ? (components[0], components[1], components[2]) : (0, 0, 0)
}

private func stage52Near(_ lhs: (Double, Double, Double), _ rhs: (Double, Double, Double)) -> Bool {
    abs(lhs.0 - rhs.0) < 0.002 && abs(lhs.1 - rhs.1) < 0.002 && abs(lhs.2 - rhs.2) < 0.002
}

private func stage52ComplexBlock(id: UUID, gray: Double) -> TranslatedTextBlock {
    TranslatedTextBlock(
        id: id,
        sourceText: "Source",
        translatedText: "译文",
        normalizedRect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
        lineCount: 1,
        backgroundRed: gray,
        backgroundGreen: gray,
        backgroundBlue: gray,
        isDarkBackground: false,
        isComplexBackground: true
    )
}

@Suite(.serialized)
struct Stage52LayoutAndCacheTests {
    @Test
    func i1APCAPolarityAndForegroundMixingHaveZeroCounterexamples() {
        var random = Stage52Random(seed: 0x52A1)
        var polarityFailures = 0
        for iteration in 0..<500 {
            let background = (random.unit(), random.unit(), random.unit())
            let p3 = iteration.isMultiple(of: 2)
            let dark = abs(PixelColorSampler.apcaContrast(text: (0.04, 0.04, 0.05), background: background, isDisplayP3: p3))
            let light = abs(PixelColorSampler.apcaContrast(text: (0.99, 0.99, 0.99), background: background, isDisplayP3: p3))
            let actual = PixelColorSampler.prefersDarkForegroundAPCA(red: background.0, green: background.1, blue: background.2, isDisplayP3: p3)
            if actual != (dark >= light) || (actual ? dark < light : light < dark) {
                polarityFailures += 1
            }
        }
        #expect(polarityFailures == 0)

        let red = (1.0, 0.05, 0.2)
        let redBlock = stage52Block(background: red, foreground: (0.99, 0.99, 0.99), p3: true)
        let redRendered = TranslationOverlayRenderer.layoutBlocks([redBlock], in: CGRect(x: 0, y: 0, width: 400, height: 200))
        #expect(redRendered.first?.isFrosted == false)
        let redInk = redRendered.first.map { stage52RGB($0.textColor) } ?? (0, 0, 0)
        #expect(redInk.0 > 0.9 && redInk.1 > 0.9 && redInk.2 > 0.9)

        var foregroundFailures = 0
        for iteration in 0..<200 {
            let background = (random.unit(), random.unit(), random.unit())
            let foreground = (random.unit(), random.unit(), random.unit())
            let p3 = iteration.isMultiple(of: 2)
            let block = stage52Block(background: background, foreground: foreground, p3: p3)
            let rendered = TranslationOverlayRenderer.layoutBlocks([block], in: CGRect(x: 0, y: 0, width: 400, height: 200))[0]
            let text = stage52RGB(rendered.textColor)
            let start = stage52RGB(rendered.startColor), end = stage52RGB(rendered.endColor)
            let surface = ((start.0 + end.0) * 0.5, (start.1 + end.1) * 0.5, (start.2 + end.2) * 0.5)
            let contrast = abs(PixelColorSampler.apcaContrast(text: text, background: surface, isDisplayP3: p3))
            let isDefault = stage52Near(text, (0.114, 0.114, 0.122)) || stage52Near(text, (0.96, 0.96, 0.97))
            if contrast < 45.0 && !isDefault {
                foregroundFailures += 1
            }
        }
        #expect(foregroundFailures == 0)
    }

    @Test
    func i2FontSolverStaysBoundedAndConvergesWithinSevenSteps() {
        var random = Stage52Random(seed: 0x52A2)
        let phrases = [
            "Network", "Notifications", "https://example.com/a/very/long/path",
            "保存 document0 到 folder0", "A longer phrase that wraps normally", "RenderLayerMask"
        ]
        var failures = 0
        for iteration in 0..<200 {
            let text = phrases[iteration % phrases.count]
            let raw = random.unit() * 22 + 10
            let minimum = text.contains(where: \.isWhitespace) ? 7.0 : max(9.0, raw * 0.72)
            let width = random.unit() * 240 + 24
            let height = random.unit() * 160 + 16
            let singleLine = !text.contains(where: \.isWhitespace)
            let fitted = TranslationOverlayRenderer.fitFontSize(
                text: text,
                rawStartSize: raw,
                minSize: minimum,
                weight: iteration.isMultiple(of: 3) ? .semibold : .regular,
                maxWidth: width,
                maxHeight: height,
                singleLineOnly: singleLine
            )
            if fitted.font.pointSize < minimum || fitted.font.pointSize > raw || fitted.iterations > 7 {
                failures += 1
            }
        }
        #expect(failures == 0)
    }

    @Test
    func i3PatchCacheConservesBytesAcrossFiveHundredDeterministicOperations() throws {
        let context = try #require(CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(context.makeImage())
        let cache = BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)
        var random = Stage52Random(seed: 0x52A3)
        var expected: [UUID: Int] = [:]
        var order: [UUID] = []
        var failures = 0
        var countEvictions = 0, byteEvictions = 0, oversizedRejections = 0

        for iteration in 0..<500 {
            if iteration >= 280, iteration.isMultiple(of: 47) {
                cache.removeAll()
                expected.removeAll()
                order.removeAll()
            } else if iteration.isMultiple(of: 13), !order.isEmpty {
                let key = order[random.int(0...(order.count - 1))]
                #expect(cache.value(forKey: key)?.retainedBytes == expected[key])
                order.removeAll { $0 == key }
                order.append(key)
            } else {
                let key = UUID()
                let bytes: Int
                if iteration < 270 {
                    bytes = 1_024
                } else if iteration.isMultiple(of: 23) {
                    bytes = 5_000_000
                } else if iteration.isMultiple(of: 7) {
                    bytes = 2_000_000
                } else {
                    bytes = random.int(1_024...160_000)
                }
                let patch = SurfaceBackdropPatch(
                    image: image,
                    normalizedRect: .zero,
                    isDark: false,
                    retainedBytes: bytes
                )
                let inserted = cache.insert(patch, forKey: key)
                if bytes > 4_500_000 {
                    oversizedRejections += 1
                    #expect(!inserted)
                } else {
                    expected[key] = bytes
                    order.append(key)
                    while expected.count > 256 || expected.values.reduce(0, +) > 4_500_000 {
                        let oldest = order.removeFirst()
                        let wasCountEviction = expected.count > 256
                        expected.removeValue(forKey: oldest)
                        if wasCountEviction { countEvictions += 1 } else { byteEvictions += 1 }
                    }
                }
            }
            let activeBytes = expected.values.reduce(0, +)
            if cache.count != expected.count || cache.totalBytes != activeBytes || cache.count > 256 || cache.totalBytes > 4_500_000 {
                failures += 1
            }
        }
        #expect(countEvictions > 0)
        #expect(byteEvictions > 0)
        #expect(oversizedRejections > 0)
        #expect(failures == 0)
    }

    @Test
    func i3GrayscaleAndCMYKPatchFallbackUsesActualDisplayP3RenderSpace() throws {
        let graySpace = CGColorSpaceCreateDeviceGray()
        let grayContext = try #require(CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 64,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        grayContext.setFillColor(gray: 0.65, alpha: 1)
        grayContext.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let grayImage = try #require(grayContext.makeImage())

        var cmykBytes = [UInt8](repeating: 0, count: 64 * 64 * 4)
        for offset in stride(from: 0, to: cmykBytes.count, by: 4) {
            cmykBytes[offset] = 0
            cmykBytes[offset + 1] = 0
            cmykBytes[offset + 2] = 0
            cmykBytes[offset + 3] = 89
        }
        let provider = try #require(CGDataProvider(data: Data(cmykBytes) as CFData))
        let cmykImage = try #require(CGImage(
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 64 * 4,
            space: CGColorSpaceCreateDeviceCMYK(),
            bitmapInfo: CGBitmapInfo(),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))

        try TranslationOverlayRenderer.$patchCacheOverride.withValue(BoundedPatchCache(maxCount: 256, maxBytes: 4_500_000)) {
            for image in [grayImage, cmykImage] {
                TranslationOverlayRenderer.clearLayoutCache()
                let block = stage52ComplexBlock(id: UUID(), gray: 0.65)
                TranslationOverlayRenderer.prewarmSurfacePatches(image: image, blocks: [block], scale: 1.0)
                let patch = try #require(TranslationOverlayRenderer.patchCache.value(forKey: block.id))
                #expect(patch.image.colorSpace?.name == CGColorSpace.displayP3)
                #expect(patch.isDark == false)
            }
            TranslationOverlayRenderer.clearLayoutCache()
        }
    }
}
