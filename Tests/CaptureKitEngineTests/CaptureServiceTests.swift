import CoreFoundationKit
import CoreGraphics
import Foundation
import Testing
@testable import CaptureKitEngine

private struct CaptureSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }
}

@Suite
struct CaptureServiceTests {
    // W1-T2-6: Immediate vs delayed capture source names must not mislabel full-screen captures as delayed
    @Test
    func captureSourceNamesDistinguishImmediateAndDelayedCaptures() {
        #expect(CaptureService.resolvedCaptureSourceName(isDelayed: false, hasLocalRect: false) == "全屏截图")
        #expect(CaptureService.resolvedCaptureSourceName(isDelayed: false, hasLocalRect: true) == "区域截图")
        #expect(CaptureService.resolvedCaptureSourceName(isDelayed: true, hasLocalRect: false) == "延时全屏截图")
        #expect(CaptureService.resolvedCaptureSourceName(isDelayed: true, hasLocalRect: true) == "延时区域截图")
    }

    @Test
    func onScreenWindowMapParsesOrderAndDefaultAlpha() throws {
        let rawInfo: [[String: Any]] = [
            [kCGWindowNumber as String: NSNumber(value: 101), kCGWindowAlpha as String: NSNumber(value: 0.75)],
            [kCGWindowNumber as String: NSNumber(value: 202)],
            [kCGWindowNumber as String: NSNumber(value: 303), kCGWindowAlpha as String: NSNumber(value: 0.0)],
            ["invalid": "skip"]
        ]
        let map = CaptureService.onScreenWindowMap(from: rawInfo)
        #expect(map.count == 3)
        let first = try #require(map[101])
        #expect(first.order == 0)
        #expect(abs(first.alpha - 0.75) < 1e-6)
        let second = try #require(map[202])
        #expect(second.order == 1)
        #expect(abs(second.alpha - 1.0) < 1e-6)
        let third = try #require(map[303])
        #expect(third.order == 2)
        #expect(abs(third.alpha - 0.0) < 1e-6)
    }

    @Test
    func emptyTitleFallsBackToOwnerNameOrUnknown() throws {
        let candidates = [
            WindowEnumerationCandidate(
                id: 1,
                layer: 0,
                isOnScreen: true,
                ownerPID: 999,
                ownerName: "Notes",
                title: "   ",
                frame: CGRect(x: 10, y: 10, width: 200, height: 150)
            ),
            WindowEnumerationCandidate(
                id: 2,
                layer: 0,
                isOnScreen: true,
                ownerPID: 998,
                ownerName: nil,
                title: "",
                frame: CGRect(x: 30, y: 30, width: 200, height: 150)
            )
        ]
        let onScreen: [CGWindowID: (order: Int, alpha: Double)] = [
            1: (order: 0, alpha: 1.0),
            2: (order: 1, alpha: 0.8)
        ]
        let result = CaptureService.filterAndOrderWindows(candidates, ownPID: 100, onScreenInfo: onScreen)
        #expect(result.count == 2)
        #expect(result[0].title == "Notes")
        #expect(result[0].ownerName == "Notes")
        #expect(result[1].title == "未知应用")
        #expect(result[1].ownerName == "未知应用")
    }

    // W1-T2-6 Property: 200 randomized boundary trials enforcing window enumeration invariants & strict z-order
    @Test
    func property_filterAndOrderWindowsEnforcesAllBoundariesAndStrictZOrder() {
        var rng = CaptureSplitMix64(seed: 0x1206_0006)
        let ownPID: pid_t = 4242

        for trial in 0..<200 {
            let count = rng.nextInt(in: 4...24)
            var candidates: [WindowEnumerationCandidate] = []
            var orderedRawPairs: [(Int, [String: Any])] = []
            var shuffledIndices = Array(0..<count)
            for i in stride(from: count - 1, through: 1, by: -1) {
                let j = rng.nextInt(in: 0...i)
                shuffledIndices.swapAt(i, j)
            }

            var expectedOrders: [CGWindowID: Int] = [:]
            var expectedValidIDs = Set<CGWindowID>()

            for idx in 0..<count {
                let wid = CGWindowID(1000 + trial * 100 + idx)
                let defect = rng.nextInt(in: 0...11)

                var layer = 0
                var isOnScreen = true
                var ownerPID: pid_t? = pid_t(5000 + idx)
                let ownerName: String? = rng.nextBool() ? "App\(idx)" : nil
                let title: String? = rng.pick([nil, "", "   ", "Window \(idx)"])
                var frame = CGRect(
                    x: rng.nextDouble(in: 0...1200),
                    y: rng.nextDouble(in: 0...800),
                    width: rng.nextDouble(in: 40...800),
                    height: rng.nextDouble(in: 40...600)
                )
                var includeInOnScreenInfo = true
                var alpha = rng.nextDouble(in: 0.05...1.0)

                switch defect {
                case 0:
                    ownerPID = ownPID
                case 1:
                    ownerPID = nil
                case 2:
                    layer = rng.pick([-1, 1, 3, 25])
                case 3:
                    isOnScreen = false
                case 4:
                    frame.size.width = rng.nextDouble(in: 0...39.99)
                case 5:
                    frame.size.height = rng.nextDouble(in: 0...39.99)
                case 6:
                    frame = .null
                case 7:
                    frame = CGRect(x: CGFloat.nan, y: 10, width: 200, height: 200)
                case 8:
                    frame = .infinite
                case 9:
                    includeInOnScreenInfo = false
                case 10:
                    alpha = rng.pick([0.0, -0.25])
                default:
                    break
                }

                let isValid = defect >= 11
                if isValid {
                    expectedValidIDs.insert(wid)
                }

                candidates.append(WindowEnumerationCandidate(
                    id: wid,
                    layer: layer,
                    isOnScreen: isOnScreen,
                    ownerPID: ownerPID,
                    ownerName: ownerName,
                    title: title,
                    frame: frame
                ))

                if includeInOnScreenInfo {
                    var entry: [String: Any] = [
                        kCGWindowNumber as String: NSNumber(value: wid)
                    ]
                    if defect == 10 || rng.nextBool() {
                        entry[kCGWindowAlpha as String] = NSNumber(value: alpha)
                    }
                    orderedRawPairs.append((shuffledIndices[idx], entry))
                }
            }

            orderedRawPairs.sort { $0.0 < $1.0 }
            let sortedRaw = orderedRawPairs.map(\.1)
            let onScreenMap = CaptureService.onScreenWindowMap(from: sortedRaw)
            for (wid, info) in onScreenMap {
                expectedOrders[wid] = info.order
            }

            let result = CaptureService.filterAndOrderWindows(
                candidates,
                ownPID: ownPID,
                onScreenInfo: onScreenMap
            )

            let resultIDs = Set(result.map(\.id))
            #expect(resultIDs == expectedValidIDs)

            var prevOrder = -1
            for desc in result {
                #expect(desc.frame.width >= 40)
                #expect(desc.frame.height >= 40)
                #expect(desc.frame.x.isFinite && desc.frame.y.isFinite)
                #expect(!desc.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                let order = expectedOrders[desc.id] ?? -1
                #expect(order > prevOrder)
                prevOrder = order
            }
        }
    }
}
