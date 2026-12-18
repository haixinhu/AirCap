import CoreGraphics
import Testing
@testable import VisionIntelKit

@Test
func observationEqualityIgnoresInternalMergedSourceCount() {
    var lhs = OCRTextObservation(
        text: "Same semantic observation",
        normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.05),
        tokens: [],
        confidence: 0.75
    )
    var rhs = lhs
    lhs.mergedSourceCount = 1
    rhs.mergedSourceCount = 9
    #expect(lhs == rhs)
}
