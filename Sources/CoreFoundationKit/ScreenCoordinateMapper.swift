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

public enum SelectionEdgeHandle: Sendable, CaseIterable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
}

public struct LoupeSampleLayout: Sendable, Equatable {
    public let cropX: Int
    public let cropY: Int
    public let sampleWidth: Int
    public let sampleHeight: Int
    public let crosshairCol: Int
    public let crosshairRowFromBottom: Int
}

public enum SelectionRectGeometry {
    public static func snapToPixels(_ rect: CGRect, scale: CGFloat, in bounds: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let safeScale = max(1.0, scale)
        let step = 1.0 / safeScale
        let rawMinX = (rect.minX * safeScale).rounded() / safeScale
        let rawMinY = (rect.minY * safeScale).rounded() / safeScale
        let rawMaxX = (rect.maxX * safeScale).rounded() / safeScale
        let rawMaxY = (rect.maxY * safeScale).rounded() / safeScale
        let minX = max(bounds.minX, min(bounds.maxX - step, rawMinX))
        let minY = max(bounds.minY, min(bounds.maxY - step, rawMinY))
        let maxX = min(bounds.maxX, max(minX + step, rawMaxX))
        let maxY = min(bounds.maxY, max(minY + step, rawMaxY))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public static func move(_ rect: CGRect, delta: CGPoint, in bounds: CGRect) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let w = min(max(1, rect.width), bounds.width)
        let h = min(max(1, rect.height), bounds.height)
        let x = max(bounds.minX, min(bounds.maxX - w, rect.origin.x + delta.x))
        let y = max(bounds.minY, min(bounds.maxY - h, rect.origin.y + delta.y))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public static func resize(
        _ startRect: CGRect,
        handle: SelectionEdgeHandle,
        delta: CGPoint,
        in bounds: CGRect,
        minSize: CGFloat = 16
    ) -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let minW = min(minSize, bounds.width)
        let minH = min(minSize, bounds.height)
        var minX = max(bounds.minX, min(bounds.maxX, startRect.minX))
        var maxX = max(bounds.minX, min(bounds.maxX, startRect.maxX))
        var minY = max(bounds.minY, min(bounds.maxY, startRect.minY))
        var maxY = max(bounds.minY, min(bounds.maxY, startRect.maxY))
        if maxX - minX < minW {
            maxX = min(bounds.maxX, minX + minW)
            minX = max(bounds.minX, maxX - minW)
        }
        if maxY - minY < minH {
            maxY = min(bounds.maxY, minY + minH)
            minY = max(bounds.minY, maxY - minH)
        }

        switch handle {
        case .topLeft:
            minX = min(maxX - minW, max(bounds.minX, minX + delta.x))
            maxY = max(minY + minH, min(bounds.maxY, maxY + delta.y))
        case .top:
            maxY = max(minY + minH, min(bounds.maxY, maxY + delta.y))
        case .topRight:
            maxX = max(minX + minW, min(bounds.maxX, maxX + delta.x))
            maxY = max(minY + minH, min(bounds.maxY, maxY + delta.y))
        case .right:
            maxX = max(minX + minW, min(bounds.maxX, maxX + delta.x))
        case .bottomRight:
            maxX = max(minX + minW, min(bounds.maxX, maxX + delta.x))
            minY = min(maxY - minH, max(bounds.minY, minY + delta.y))
        case .bottom:
            minY = min(maxY - minH, max(bounds.minY, minY + delta.y))
        case .bottomLeft:
            minX = min(maxX - minW, max(bounds.minX, minX + delta.x))
            minY = min(maxY - minH, max(bounds.minY, minY + delta.y))
        case .left:
            minX = min(maxX - minW, max(bounds.minX, minX + delta.x))
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public static func loupeSample(
        pixelX: Int,
        pixelY: Int,
        imageWidth: Int,
        imageHeight: Int,
        radius: Int = 5
    ) -> LoupeSampleLayout? {
        guard imageWidth > 0, imageHeight > 0, radius >= 0 else { return nil }
        let clampedX = max(0, min(imageWidth - 1, pixelX))
        let clampedY = max(0, min(imageHeight - 1, pixelY))
        let targetSide = radius * 2 + 1
        let sampleW = min(imageWidth, targetSide)
        let sampleH = min(imageHeight, targetSide)
        let cropX = max(0, min(imageWidth - sampleW, clampedX - sampleW / 2))
        let cropY = max(0, min(imageHeight - sampleH, clampedY - sampleH / 2))
        let col = clampedX - cropX
        let rowFromTop = clampedY - cropY
        return LoupeSampleLayout(
            cropX: cropX,
            cropY: cropY,
            sampleWidth: sampleW,
            sampleHeight: sampleH,
            crosshairCol: col,
            crosshairRowFromBottom: (sampleH - 1) - rowFromTop
        )
    }
}
