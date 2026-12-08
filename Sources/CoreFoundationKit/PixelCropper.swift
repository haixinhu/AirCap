import Foundation

public struct PixelCropRect: Sendable, Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
}

public enum PixelCropper {
    public static func cropRect(
        localRect: ScreenRect,
        scale: Double,
        imageWidth: Int,
        imageHeight: Int
    ) -> PixelCropRect? {
        guard scale.isFinite && scale > 0,
              localRect.x.isFinite,
              localRect.y.isFinite,
              localRect.width.isFinite && localRect.width > 0,
              localRect.height.isFinite && localRect.height > 0,
              imageWidth > 0,
              imageHeight > 0 else {
            return nil
        }

        guard let xRange = clampedPixelRange(
            origin: localRect.x,
            length: localRect.width,
            scale: scale,
            limit: imageWidth
        ),
              let yRange = clampedPixelRange(
                origin: localRect.y,
                length: localRect.height,
                scale: scale,
                limit: imageHeight
              ) else {
            return nil
        }

        return PixelCropRect(
            x: xRange.min,
            y: yRange.min,
            width: xRange.max - xRange.min,
            height: yRange.max - yRange.min
        )
    }

    private static func clampedPixelRange(
        origin: Double,
        length: Double,
        scale: Double,
        limit: Int
    ) -> (min: Int, max: Int)? {
        let limitDouble = Double(limit)
        let rawMin = origin * scale
        let rawMax = (origin + length) * scale
        guard !rawMin.isNaN, !rawMax.isNaN, rawMin < limitDouble, rawMax > 0 else {
            return nil
        }

        let minPx: Int
        if rawMin <= 0 {
            minPx = 0
        } else {
            let floored = Foundation.floor(rawMin)
            minPx = floored >= limitDouble ? limit : Int(floored)
        }

        let maxPx: Int
        if rawMax >= limitDouble {
            maxPx = limit
        } else {
            let ceiled = Foundation.ceil(rawMax)
            maxPx = ceiled >= limitDouble ? limit : Int(ceiled)
        }

        guard maxPx > minPx else {
            return nil
        }
        return (minPx, maxPx)
    }
}
