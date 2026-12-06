import CoreGraphics
import Testing
@testable import ImageProcessingKit

private struct BackdropSplitMix64 {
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
    mutating func pick<T>(_ items: [T]) -> T {
        items[Int(nextUInt64() % UInt64(items.count))]
    }
}

// Property 6: Backdrop concentric corners, proportional padding range, and idempotent adaptation
@Test
func property6_backdropConcentricCornersAndProportionalPadding() {
    var rng = BackdropSplitMix64(seed: 0xBA0C_0006)
    let presets: [BackdropStylePreset] = [.studioLight, .obsidianDark, .warmSunset, .oceanTeal, .custom]

    for _ in 0..<250 {
        let w = rng.nextDouble(in: 48...3840)
        let h = rng.nextDouble(in: 32...2160)
        let size = CGSize(width: w, height: h)
        let range = BackdropPalette.paddingRange(for: size)
        #expect(range.lowerBound >= 4.0)
        #expect(range.upperBound <= 72.0)
        #expect(range.lowerBound <= range.upperBound)

        let rawPad = rng.nextDouble(in: 2...160)
        let preset = rng.pick(presets)
        let initial = BackdropPalette.config(
            for: preset,
            image: nil,
            customColor: BackdropColor(red: 0.4, green: 0.6, blue: 0.9),
            padding: rawPad,
            logicalSize: size,
            outerRounded: true
        )
        let adapted = initial.adapted(for: size)
        #expect(range.contains(adapted.padding))
        #expect(adapted.outerCornerRadius > adapted.cornerRadius)
        #expect(adapted.cornerRadius <= min(w, h) * 0.08 + 4.0)

        // Idempotency
        let twice = adapted.adapted(for: size)
        #expect(twice == adapted)
    }
}
