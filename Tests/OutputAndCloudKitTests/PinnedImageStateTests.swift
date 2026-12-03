import Testing
@testable import OutputAndCloudKit

@Test
func pinnedZoomIsClampedToDocumentedLimits() {
    var state = PinnedImageState()
    state.applyScrollZoom(delta: -1000)
    #expect(state.zoom == 4.0)
    state.applyScrollZoom(delta: 1000)
    #expect(state.zoom == 0.2)
}

@Test
func pinnedOpacityKeysControlShadowAndRejectInvalidInput() {
    var state = PinnedImageState()
    #expect(state.shouldShowShadow)
    state.applyOpacityKey(5)
    #expect(state.opacity == 0.5)
    #expect(!state.shouldShowShadow)
    state.applyOpacityKey(0)
    #expect(state.opacity == 0.5)
    state.applyOpacityKey(9)
    #expect(state.opacity == 0.9)
    #expect(!state.shouldShowShadow)
}

@Test
func pinnedResetZoomAndOpacityRestoreDefaults() {
    var state = PinnedImageState()
    state.applyScrollZoom(delta: -5)
    state.applyOpacityKey(4)
    #expect(state.zoom > 1.0)
    #expect(state.opacity == 0.4)
    #expect(!state.shouldShowShadow)

    state.resetZoom()
    state.resetOpacity()
    #expect(state.zoom == 1.0)
    #expect(state.opacity == 1.0)
    #expect(state.shouldShowShadow)
}
