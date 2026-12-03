import Foundation

public struct ScreenRect: Sendable, Equatable, Codable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct LogicalSize: Sendable, Equatable {
    public var width: Double
    public var height: Double
}

public enum ScreenCoordinateMapper {
    public static func appKitToCG(_ rect: ScreenRect, primaryHeight: Double) -> ScreenRect {
        ScreenRect(
            x: rect.x,
            y: primaryHeight - rect.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    public static func cgToAppKit(_ rect: ScreenRect, primaryHeight: Double) -> ScreenRect {
        appKitToCG(rect, primaryHeight: primaryHeight)
    }

    public static func cgToDisplayLocal(_ rect: ScreenRect, displayOrigin: ScreenRect) -> ScreenRect {
        ScreenRect(
            x: rect.x - displayOrigin.x,
            y: rect.y - displayOrigin.y,
            width: rect.width,
            height: rect.height
        )
    }

    public static func logicalSize(pixelWidth: Int, pixelHeight: Int, scale: Double) -> LogicalSize {
        precondition(pixelWidth >= 0 && pixelHeight >= 0 && scale > 0)
        return LogicalSize(
            width: Double(pixelWidth) / scale,
            height: Double(pixelHeight) / scale
        )
    }
}

public enum ViewportCenteringGeometry {
    public static func constrainOrigin(
        proposed: Double,
        documentLength: Double,
        visibleLength: Double,
        leadingInset: Double = 12,
        trailingInset: Double = 12
    ) -> Double {
        let innerVisible = visibleLength - leadingInset - trailingInset
        if documentLength <= innerVisible + 0.5 {
            return -(leadingInset + (innerVisible - documentLength) / 2.0)
        }
        let minOrigin = -leadingInset
        let maxOrigin = documentLength - visibleLength + trailingInset
        return min(max(proposed, minOrigin), maxOrigin)
    }
}
