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

@Test
func cropSafelyRejectsNaNAndInfinityInputs() {
    let invalidValues: [Double] = [.nan, .infinity, -.infinity]
    for v in invalidValues {
        #expect(PixelCropper.cropRect(localRect: ScreenRect(x: v, y: 0, width: 10, height: 10), scale: 2, imageWidth: 800, imageHeight: 600) == nil)
        #expect(PixelCropper.cropRect(localRect: ScreenRect(x: 0, y: v, width: 10, height: 10), scale: 2, imageWidth: 800, imageHeight: 600) == nil)
        #expect(PixelCropper.cropRect(localRect: ScreenRect(x: 0, y: 0, width: v, height: 10), scale: 2, imageWidth: 800, imageHeight: 600) == nil)
        #expect(PixelCropper.cropRect(localRect: ScreenRect(x: 0, y: 0, width: 10, height: v), scale: 2, imageWidth: 800, imageHeight: 600) == nil)
        #expect(PixelCropper.cropRect(localRect: ScreenRect(x: 0, y: 0, width: 10, height: 10), scale: v, imageWidth: 800, imageHeight: 600) == nil)
    }
}

@Test
func cropSafelyHandlesExtremeOverflowCoordinatesWithoutTrapping() {
    #expect(PixelCropper.cropRect(
        localRect: ScreenRect(x: 1e300, y: 0, width: 10, height: 10),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ) == nil)

    #expect(PixelCropper.cropRect(
        localRect: ScreenRect(x: -1e300, y: 0, width: 10, height: 10),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ) == nil)

    #expect(PixelCropper.cropRect(
        localRect: ScreenRect(x: -1e300, y: -1e300, width: 2e300, height: 2e300),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ) == PixelCropRect(x: 0, y: 0, width: 800, height: 600))

    #expect(PixelCropper.cropRect(
        localRect: ScreenRect(x: 10, y: 20, width: Double.greatestFiniteMagnitude, height: Double.greatestFiniteMagnitude),
        scale: 2,
        imageWidth: 800,
        imageHeight: 600
    ) == PixelCropRect(x: 20, y: 40, width: 780, height: 560))

    #expect(PixelCropper.cropRect(
        localRect: ScreenRect(x: 0, y: 0, width: Double(Int.max), height: Double(Int.max)),
        scale: 1,
        imageWidth: Int.max,
        imageHeight: Int.max
    ) == PixelCropRect(x: 0, y: 0, width: Int.max, height: Int.max))
}
