import Foundation
import Testing
@testable import CaptureKitEngine

private struct HistCapSplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.upperBound - range.lowerBound + 1))
    }
}

@Suite("HistoricalBugPropertyTests.CaptureKitEngine")
struct CaptureKitHistoricalBugPropertyTests {
    private static func makeFrame(seq: UInt64) -> ScrollingCapturedFrame {
        ScrollingCapturedFrame(
            sequence: seq,
            timestampSeconds: Double(seq) * 0.016,
            width: 4,
            height: 4,
            bytesPerRow: 16,
            scale: 2.0,
            bgraPixels: Data(count: 64)
        )
    }

    // BEGIN_HISTORICAL_TEST:1a9d0de
    @Test("1a9d0de: ScrollingCaptureFrameRing conserves pushed == popped + dropped + buffered across clear/finish")
    func historical_1a9d0de_ringStatsConservation() {
        var rngState: UInt64 = 0x1A9D0DE
        func nextInt(_ range: ClosedRange<Int>) -> Int {
            rngState &+= 0x9E3779B97F4A7C15
            var z = rngState
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            let r = z ^ (z >> 31)
            return range.lowerBound + Int(r % UInt64(range.upperBound - range.lowerBound + 1))
        }
        for _ in 0..<30 {
            let cap = nextInt(2...8)
            let ring = ScrollingCaptureFrameRing(capacity: cap)
            var seq: UInt64 = 1
            for _ in 0..<40 {
                let op = nextInt(0...9)
                if op < 5 {
                    ring.push(ScrollingCapturedFrame(
                        sequence: seq, timestampSeconds: Double(seq) * 0.016,
                        width: 4, height: 4, bytesPerRow: 16, scale: 2.0, bgraPixels: Data(count: 64)
                    ))
                    seq += 1
                } else if op < 8 {
                    _ = ring.popNext()
                } else if op == 8 {
                    ring.clear()
                } else {
                    ring.clearAndFinish()
                    break
                }
                let s = ring.stats
                #expect(s.pushedCount == s.poppedCount + s.droppedCount + UInt64(s.bufferedCount))
            }
            let finalStats = ring.stats
            #expect(finalStats.pushedCount == finalStats.poppedCount + finalStats.droppedCount + UInt64(finalStats.bufferedCount))
        }
    }
    // END_HISTORICAL_TEST:1a9d0de
}
