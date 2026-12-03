import Testing
@testable import CoreFoundationKit

@Test
func cropRejectsEmptyAndOutsideRegions() {
    #expect(PixelCropper.cropRect(
        localRect: ScreenRect(x: 10, y: 10, width: 0, height: 20),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ) == nil)

    #expect(PixelCropper.cropRect(
        localRect: ScreenRect(x: 500, y: 400, width: 30, height: 30),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ) == nil)
}

@Test
func cropRoundsOutwardWithoutLosingFractionalPixels() throws {
    let crop = try #require(PixelCropper.cropRect(
        localRect: ScreenRect(x: 0.25, y: 0.25, width: 100.26, height: 50.26),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ))
    #expect(crop == PixelCropRect(x: 0, y: 0, width: 202, height: 102))
}
