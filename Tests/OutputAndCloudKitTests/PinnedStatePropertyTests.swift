import AppKit
import CoreGraphics
import Testing
@testable import OutputAndCloudKit

private struct PinnedSplitMix64 {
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
}

// Property 10: Pinned window zoom & opacity state bounds conservation
@Test
func property10_pinnedImageStateBoundsConservation() {
    var rng = PinnedSplitMix64(seed: 0x91CC_0010)
    var state = PinnedImageState()

    for _ in 0..<300 {
        switch rng.nextInt(in: 0...4) {
        case 0, 1:
            state.applyScrollZoom(delta: rng.nextDouble(in: -20...20))
        case 2:
            state.applyOpacityKey(rng.nextInt(in: 0...11))
        case 3:
            state.setZoom(rng.nextDouble(in: 0.05...6.0))
        case 4:
            state.applyMagnification(rng.nextDouble(in: -0.6...0.8))
        default:
            state.resetZoom()
            #expect(state.zoom == 1.0)
            state.resetOpacity()
            #expect(state.opacity == 1.0)
            #expect(state.shouldShowShadow)
        }
        #expect(state.zoom >= 0.2 && state.zoom <= 4.0)
        #expect(state.opacity >= 0.1 && state.opacity <= 1.0)
        #expect(state.shouldShowShadow == (state.opacity >= 0.99))
    }
}

// Property 18 (Pinned): LiveText & Translation mutual exclusion across random toggles (Counterexample H)
@Test @MainActor
func property18_pinnedPanelModeMutualExclusion() throws {
    let ctx = try #require(CGContext(data: nil, width: 140, height: 90, bitsPerComponent: 8, bytesPerRow: 560, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let img = try #require(ctx.makeImage())
    let panel = PinnedImagePanel(image: img, scale: 1)
    var rng = PinnedSplitMix64(seed: 0x91CC_0018)

    for _ in 0..<60 {
        switch rng.nextInt(in: 0...2) {
        case 0: panel.toggleLiveText()
        case 1: panel.toggleTranslation()
        default: panel.resetOpacity()
        }
        #expect(!(panel.isLiveTextActive && panel.isTranslationActive))
        if panel.isLiveTextActive { #expect(panel.contentView?.mouseDownCanMoveWindow == false) }
        else { #expect(panel.contentView?.mouseDownCanMoveWindow == true) }
    }
    panel.close()
}
