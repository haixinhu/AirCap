import Testing
@testable import CoreFoundationKit

@Test
func mixedDisplayCoordinateRoundTrip() {
    let primaryHeight = 982.0
    let secondary = ScreenRect(x: -200, y: 982, width: 1920, height: 1080)
    let cg = ScreenCoordinateMapper.appKitToCG(secondary, primaryHeight: primaryHeight)

    #expect(cg == ScreenRect(x: -200, y: -1080, width: 1920, height: 1080))
    #expect(ScreenCoordinateMapper.cgToAppKit(cg, primaryHeight: primaryHeight) == secondary)

    let selection = ScreenRect(x: 100, y: 1182, width: 300, height: 200)
    let selectionCG = ScreenCoordinateMapper.appKitToCG(selection, primaryHeight: primaryHeight)
    let local = ScreenCoordinateMapper.cgToDisplayLocal(selectionCG, displayOrigin: cg)

    #expect(local == ScreenRect(x: 300, y: 680, width: 300, height: 200))
}

@Test
func oddPixelWidthKeepsFractionalLogicalSize() {
    let size = ScreenCoordinateMapper.logicalSize(pixelWidth: 801, pixelHeight: 601, scale: 2)
    #expect(size == LogicalSize(width: 400.5, height: 300.5))
}

@Test
func cropUsesPhysicalPixelsAndClampsToImage() throws {
    let crop = try #require(PixelCropper.cropRect(
        localRect: ScreenRect(x: 100.25, y: 50.25, width: 200.5, height: 100.5),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ))
    #expect(crop == PixelCropRect(x: 200, y: 100, width: 402, height: 202))

    let clamped = try #require(PixelCropper.cropRect(
        localRect: ScreenRect(x: 390, y: 290, width: 30, height: 30),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ))
    #expect(clamped == PixelCropRect(x: 780, y: 580, width: 20, height: 20))
}
