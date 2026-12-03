import Testing
@testable import VisionIntelKit

@Test
func barcodeLinkPolicyAllowsOnlyWebURLs() {
    #expect(BarcodeLinkPolicy.validatedWebURL(from: "https://example.com/path?a=1")?.absoluteString == "https://example.com/path?a=1")
    #expect(BarcodeLinkPolicy.validatedWebURL(from: "  http://localhost:8080/test ")?.host == "localhost")
    #expect(BarcodeLinkPolicy.validatedWebURL(from: "javascript:alert(1)") == nil)
    #expect(BarcodeLinkPolicy.validatedWebURL(from: "file:///etc/passwd") == nil)
    #expect(BarcodeLinkPolicy.validatedWebURL(from: "tel:+8613800138000") == nil)
    #expect(BarcodeLinkPolicy.validatedWebURL(from: "plain text payload") == nil)
}

@Test
func barcodeLinkPolicySummarizesLongPayloads() {
    let longText = String(repeating: "a", count: 60)
    let summary = BarcodeLinkPolicy.displaySummary(for: longText, maxLength: 20)
    #expect(summary.count == 20)
    #expect(summary.hasSuffix("…"))
}
