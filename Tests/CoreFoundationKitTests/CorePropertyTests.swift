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
