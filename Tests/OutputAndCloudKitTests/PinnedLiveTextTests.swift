import AppKit
import CoreGraphics
import Testing
@testable import OutputAndCloudKit

@Test @MainActor
func pinnedPanelTogglesLiveTextAndWindowDragState() throws {
    let ctx = try #require(CGContext(
        data: nil,
        width: 160,
        height: 100,
        bitsPerComponent: 8,
        bytesPerRow: 160 * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    let image = try #require(ctx.makeImage())

    let panel = PinnedImagePanel(image: image, scale: 1)
    #expect(!panel.isLiveTextActive)
    #expect(panel.contentView?.mouseDownCanMoveWindow == true)

    panel.toggleLiveText()
    #expect(panel.isLiveTextActive)
    #expect(panel.contentView?.mouseDownCanMoveWindow == false)

    panel.toggleLiveText()
    #expect(!panel.isLiveTextActive)
    #expect(panel.contentView?.mouseDownCanMoveWindow == true)
    panel.close()
}
