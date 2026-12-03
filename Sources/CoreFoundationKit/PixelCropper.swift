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
        guard scale > 0,
              localRect.width > 0,
              localRect.height > 0,
              imageWidth > 0,
              imageHeight > 0 else {
            return nil
        }

        let minX = max(0, Int((localRect.x * scale).clampFloor()))
        let minY = max(0, Int((localRect.y * scale).clampFloor()))
        let maxX = min(imageWidth, Int(((localRect.x + localRect.width) * scale).clampCeil()))
        let maxY = min(imageHeight, Int(((localRect.y + localRect.height) * scale).clampCeil()))
        guard maxX > minX && maxY > minY else { return nil }
        return PixelCropRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

private extension Double {
    func clampFloor() -> Double {
        Foundation.floor(self)
    }

    func clampCeil() -> Double {
        Foundation.ceil(self)
    }
}
