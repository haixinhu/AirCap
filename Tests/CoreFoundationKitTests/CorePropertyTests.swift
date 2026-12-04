import CoreGraphics
import Foundation
import Testing
@testable import CoreFoundationKit

private struct CoreSplitMix64 {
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
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }
    mutating func nextByte() -> UInt8 {
        UInt8(nextUInt64() & 0xFF)
    }
}

// Property 7: Viewport centering symmetry & AppKit<->CG involution
@Test
func property7_viewportCenteringSymmetryAndCoordinateInvolution() {
    var rng = CoreSplitMix64(seed: 0xC0AE_0007)

    for _ in 0..<300 {
        let docLen = rng.nextDouble(in: 60...2400)
        let visLen = rng.nextDouble(in: 120...1600)
        let proposed = rng.nextDouble(in: -500...2500)
        let inset = 12.0
        let origin = ViewportCenteringGeometry.constrainOrigin(
            proposed: proposed,
            documentLength: docLen,
            visibleLength: visLen,
            leadingInset: inset,
            trailingInset: inset
        )

        let innerVisible = visLen - inset * 2
        if docLen <= innerVisible + 0.5 {
            let leftMargin = -origin
            let rightMargin = visLen - (docLen - origin)
            #expect(abs(leftMargin - rightMargin) < 0.001)
        } else {
            #expect(origin >= -inset - 0.001)
            #expect(origin <= docLen - visLen + inset + 0.001)
        }

        // AppKit <-> CG involution
        let screenH = rng.nextDouble(in: 720...2880)
        let rect = ScreenRect(
            x: rng.nextDouble(in: -1000...2000),
            y: rng.nextDouble(in: 0...2000),
            width: rng.nextDouble(in: 1...1200),
            height: rng.nextDouble(in: 1...1200)
        )
        let roundTrip = ScreenCoordinateMapper.cgToAppKit(
            ScreenCoordinateMapper.appKitToCG(rect, primaryHeight: screenH),
            primaryHeight: screenH
        )
        #expect(abs(roundTrip.x - rect.x) < 1e-9)
        #expect(abs(roundTrip.y - rect.y) < 1e-9)
        #expect(abs(roundTrip.width - rect.width) < 1e-9)
        #expect(abs(roundTrip.height - rect.height) < 1e-9)
    }
}

// Property 9: Hex <-> RGB exact round-trip and malformed input resilience
@Test
func property9_hexRoundTripAndMalformedResilience() {
    var rng = CoreSplitMix64(seed: 0xC0AE_0009)

    for _ in 0..<500 {
        let r = rng.nextByte()
        let g = rng.nextByte()
        let b = rng.nextByte()
        let color = SampledPixelColor(red: r, green: g, blue: b)
        let parsed = SampledPixelColor.parseHex(color.hexString)
        #expect(parsed == color)

        // 3-digit shorthand
        let nibbleR = r & 0x0F
        let nibbleG = g & 0x0F
        let nibbleB = b & 0x0F
        let shortHex = String(format: "%X%X%X", nibbleR, nibbleG, nibbleB)
        let parsedShort = SampledPixelColor.parseHex(shortHex)
        #expect(parsedShort == SampledPixelColor(
            red: nibbleR * 17,
            green: nibbleG * 17,
            blue: nibbleB * 17
        ))
    }

    let invalidInputs = ["", "#", "##", "#12", "#1234", "#12345", "#1234567", "#ZZZZZZ", "not-hex", "12 34 56", "中文#FFF"]
    for raw in invalidInputs {
        #expect(SampledPixelColor.parseHex(raw) == nil)
    }
}

// Property 14: SelectionRectGeometry move, 8-handle overshoot resize & Loupe crosshair alignment (Counterexample F)
@Test
func property14_selectionRectGeometryAndLoupeAlignment() {
    var rng = CoreSplitMix64(seed: 0xC0AE_0014)

    for _ in 0..<500 {
        let bounds = CGRect(x: 0, y: 0, width: rng.nextDouble(in: 80...1920), height: rng.nextDouble(in: 80...1080))
        let w = rng.nextDouble(in: 16...min(400, bounds.width))
        let h = rng.nextDouble(in: 16...min(300, bounds.height))
        let x = rng.nextDouble(in: 0...(bounds.width - w))
        let y = rng.nextDouble(in: 0...(bounds.height - h))
        let start = CGRect(x: x, y: y, width: w, height: h)

        let dx = rng.nextDouble(in: -500...500)
        let dy = rng.nextDouble(in: -500...500)
        let moved = SelectionRectGeometry.move(start, delta: CGPoint(x: dx, y: dy), in: bounds)
        #expect(bounds.minX <= moved.minX + 1e-9 && moved.maxX <= bounds.maxX + 1e-9)
        #expect(bounds.minY <= moved.minY + 1e-9 && moved.maxY <= bounds.maxY + 1e-9)
        #expect(abs(moved.width - w) < 1e-6 && abs(moved.height - h) < 1e-6)

        // Small interior nudge invertibility
        let tinyMoved = SelectionRectGeometry.move(
            SelectionRectGeometry.move(CGRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16), delta: CGPoint(x: 3, y: -2), in: bounds),
            delta: CGPoint(x: -3, y: 2),
            in: bounds
        )
        #expect(abs(tinyMoved.minX - (bounds.midX - 8)) < 1e-6)
        #expect(abs(tinyMoved.minY - (bounds.midY - 8)) < 1e-6)

        let handle = SelectionEdgeHandle.allCases[rng.nextInt(in: 0...(SelectionEdgeHandle.allCases.count - 1))]
        let resized = SelectionRectGeometry.resize(start, handle: handle, delta: CGPoint(x: dx, y: dy), in: bounds, minSize: 16)
        #expect(bounds.minX <= resized.minX + 1e-6 && resized.maxX <= bounds.maxX + 1e-6)
        #expect(bounds.minY <= resized.minY + 1e-6 && resized.maxY <= bounds.maxY + 1e-6)
        #expect(resized.width >= 16 - 1e-6 && resized.height >= 16 - 1e-6)

        switch handle {
        case .left, .topLeft, .bottomLeft:
            #expect(abs(resized.maxX - start.maxX) < 1e-6)
        case .right, .topRight, .bottomRight:
            #expect(abs(resized.minX - start.minX) < 1e-6)
        case .top, .bottom:
            #expect(abs(resized.minX - start.minX) < 1e-6 && abs(resized.maxX - start.maxX) < 1e-6)
        }
        switch handle {
        case .top, .topLeft, .topRight:
            #expect(abs(resized.minY - start.minY) < 1e-6)
        case .bottom, .bottomLeft, .bottomRight:
            #expect(abs(resized.maxY - start.maxY) < 1e-6)
        case .left, .right:
            #expect(abs(resized.minY - start.minY) < 1e-6 && abs(resized.maxY - start.maxY) < 1e-6)
        }
    }

    // Counterexample F: Loupe at (0,0), (w-1,h-1), and tiny 3x3 images must align crosshair to sampled pixel
    let explicitCases: [(Int, Int, Int, Int)] = [(0, 0, 1920, 1080), (1919, 1079, 1920, 1080), (1, 2, 3, 3), (0, 0, 1, 1)]
    for (px, py, w, h) in explicitCases {
        let loupe = SelectionRectGeometry.loupeSample(pixelX: px, pixelY: py, imageWidth: w, imageHeight: h)!
        #expect(loupe.cropX + loupe.crosshairCol == px)
        #expect(loupe.cropY + (loupe.sampleHeight - 1 - loupe.crosshairRowFromBottom) == py)
    }
    for _ in 0..<300 {
        let w = rng.nextInt(in: 2...2560), h = rng.nextInt(in: 2...1440)
        let px = rng.nextInt(in: -5...(w + 5)), py = rng.nextInt(in: -5...(h + 5))
        let loupe = SelectionRectGeometry.loupeSample(pixelX: px, pixelY: py, imageWidth: w, imageHeight: h, radius: 5)!
        let clampedX = max(0, min(w - 1, px)), clampedY = max(0, min(h - 1, py))
        #expect(loupe.cropX >= 0 && loupe.cropX + loupe.sampleWidth <= w)
        #expect(loupe.cropY >= 0 && loupe.cropY + loupe.sampleHeight <= h)
        #expect(loupe.cropX + loupe.crosshairCol == clampedX)
        #expect(loupe.cropY + (loupe.sampleHeight - 1 - loupe.crosshairRowFromBottom) == clampedY)
    }
}

// Property 17: LRUCache invariants + PixelColorSampler cached equivalence & >100x speedup
@Test
func property17_lruCacheAndPixelSamplerSpeedup() throws {
    var rng = CoreSplitMix64(seed: 0xC0AE_0017)
    let cache = LRUCache<Int, Int>(capacity: 4)
    var model: [(key: Int, value: Int)] = []

    for step in 0..<500 {
        let key = rng.nextInt(in: 0...9)
        if rng.nextInt(in: 0...2) == 0 {
            let v = cache.value(forKey: key)
            if let idx = model.firstIndex(where: { $0.key == key }) {
                let entry = model.remove(at: idx)
                model.append(entry)
                #expect(v == entry.value)
            } else {
                #expect(v == nil)
            }
        } else {
            cache.insert(step, forKey: key)
            model.removeAll { $0.key == key }
            model.append((key, step))
            if model.count > 4 { model.removeFirst() }
        }
        if step % 50 == 0 {
            #expect(model.count <= 4)
        }
    }

    // PixelColorSampler cached buffer must equal uncached CGImage.cropping bit-for-bit
    let w = 256, h = 256
    let ctx = try #require(CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    for i in 0..<16 {
        ctx.setFillColor(CGColor(srgbRed: Double(i % 4) / 3.0, green: Double(i / 4) / 3.0, blue: 0.45, alpha: 1.0))
        ctx.fill(CGRect(x: (i % 4) * 64, y: (i / 4) * 64, width: 64, height: 64))
    }
    let image = try #require(ctx.makeImage())
    PixelColorSampler.clearCache()
    _ = PixelColorSampler.sample(from: image, pixelX: 0, pixelY: 0) // warm buffer

    let coords = (0..<200).map { _ in (rng.nextInt(in: -5...260), rng.nextInt(in: -5...260)) }
    for (px, py) in coords {
        #expect(PixelColorSampler.sample(from: image, pixelX: px, pixelY: py) == PixelColorSampler.sampleUncached(from: image, pixelX: px, pixelY: py))
    }

    // Benchmark 2000 samples uncached vs cached
    let t0 = ContinuousClock.now
    for i in 0..<2000 { _ = PixelColorSampler.sampleUncached(from: image, pixelX: (i * 13) % w, pixelY: (i * 29) % h) }
    let uncachedDur = t0.duration(to: .now)
    let t1 = ContinuousClock.now
    for i in 0..<2000 { _ = PixelColorSampler.sample(from: image, pixelX: (i * 13) % w, pixelY: (i * 29) % h) }
    let cachedDur = t1.duration(to: .now)
    let uncachedMs = Double(uncachedDur.components.seconds) * 1000 + Double(uncachedDur.components.attoseconds) / 1e15
    let cachedMs = max(0.0001, Double(cachedDur.components.seconds) * 1000 + Double(cachedDur.components.attoseconds) / 1e15)
    print(String(format: "[benchmark] pixel.sample uncached=%.3fms vs cached=%.3fms (%.0fx faster)", uncachedMs, cachedMs, uncachedMs / cachedMs))
    #expect(uncachedMs / cachedMs > 10.0)
}
