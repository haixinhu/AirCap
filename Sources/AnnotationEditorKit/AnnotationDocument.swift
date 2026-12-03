import CoreFoundationKit
import CoreGraphics
import CoreImage
import Foundation
import ImageProcessingKit

public enum AnnotationDocumentError: LocalizedError {
    case invalidCrop
    case renderingFailed

    public var errorDescription: String? {
        switch self {
        case .invalidCrop: "裁剪区域无效"
        case .renderingFailed: "图像变换失败"
        }
    }
}

public struct AnnotationDocument: Sendable {
    public var image: CGImage
    public let scale: Double
    public var annotations: [Annotation]
    public var backdrop: BackdropConfig?

    public init(
        image: CGImage,
        scale: Double,
        annotations: [Annotation] = [],
        backdrop: BackdropConfig? = nil
    ) {
        self.image = image
        self.scale = scale
        self.annotations = annotations
        self.backdrop = backdrop
    }

    public var baseCanvasSize: CGSize {
        CGSize(
            width: Double(image.width) / scale,
            height: Double(image.height) / scale
        )
    }

    public var canvasSize: CGSize {
        let padding = backdrop?.padding ?? 0
        return CGSize(
            width: baseCanvasSize.width + padding * 2,
            height: baseCanvasSize.height + padding * 2
        )
    }

    public var contentBounds: CGRect {
        let inset = backdrop?.padding ?? 0
        return CGRect(origin: CGPoint(x: inset, y: inset), size: baseCanvasSize)
    }

    public func hitTestAnnotation(at point: CGPoint, matching kind: AnnotationKind? = nil) -> Annotation? {
        if backdrop != nil, !contentBounds.contains(point) {
            return nil
        }
        if let kind {
            return annotations.reversed().first { $0.kind == kind && $0.hitTest(point) }
        }
        if let foreground = annotations.reversed().first(where: { $0.kind != .spotlight && $0.hitTest(point) }) {
            return foreground
        }
        return annotations.reversed().first(where: { $0.kind == .spotlight && $0.hitTest(point) })
    }

    public func nextCounterNumber() -> Int {
        (annotations.filter { $0.kind == .counter }.map(\.counterNumber).max() ?? 0) + 1
    }

    public mutating func rotateClockwise() throws {
        let oldSize = canvasSize
        let oriented = CIImage(cgImage: image).oriented(forExifOrientation: 6)
        let extent = oriented.extent
        let normalized = oriented.transformed(by: CGAffineTransform(
            translationX: -extent.origin.x,
            y: -extent.origin.y
        ))
        guard let rotated = SharedRenderResources.ciContext.createCGImage(
            normalized,
            from: normalized.extent
        ) else {
            throw AnnotationDocumentError.renderingFailed
        }
        annotations = annotations.map { annotation in
            var copy = annotation
            if annotation.kind == .text {
                let oldBounds = annotation.bounds
                let newCenter = CGPoint(x: oldSize.height - oldBounds.midY, y: oldBounds.midX)
                copy.start = CGPoint(x: newCenter.x - oldBounds.width / 2, y: newCenter.y - oldBounds.height / 2)
                copy.end = CGPoint(x: newCenter.x + oldBounds.width / 2, y: newCenter.y + oldBounds.height / 2)
            } else {
                copy.start = CGPoint(x: oldSize.height - annotation.start.y, y: annotation.start.x)
                copy.end = CGPoint(x: oldSize.height - annotation.end.y, y: annotation.end.x)
            }
            copy.points = annotation.points.map { CGPoint(x: oldSize.height - $0.y, y: $0.x) }
            return copy
        }
        image = rotated
    }

    public mutating func crop(to rect: CGRect) throws {
        let oldInset = backdrop?.padding ?? 0
        let baseRect = rect.offsetBy(dx: -oldInset, dy: -oldInset)
        guard baseRect.width > 1, baseRect.height > 1,
              baseRect.minX >= 0, baseRect.minY >= 0,
              baseRect.maxX <= baseCanvasSize.width + 0.5,
              baseRect.maxY <= baseCanvasSize.height + 0.5,
              let crop = PixelCropper.cropRect(
                localRect: ScreenRect(x: baseRect.minX, y: baseRect.minY, width: baseRect.width, height: baseRect.height),
                scale: scale,
                imageWidth: image.width,
                imageHeight: image.height
              ),
              let cropped = image.cropping(to: CGRect(
                x: crop.x,
                y: crop.y,
                width: crop.width,
                height: crop.height
              )) else {
            throw AnnotationDocumentError.invalidCrop
        }
        let newBaseSize = CGSize(
            width: Double(cropped.width) / scale,
            height: Double(cropped.height) / scale
        )
        let adaptedBackdrop = backdrop?.adapted(for: newBaseSize)
        let newInset = adaptedBackdrop?.padding ?? 0
        let delta = CGVector(
            dx: newInset - oldInset - Double(crop.x) / scale,
            dy: newInset - oldInset - Double(crop.y) / scale
        )
        annotations = annotations.flatMap { annotation -> [Annotation] in
            switch annotation.kind {
            case .freehand:
                guard !annotation.points.isEmpty else { return [] }
                if annotation.points.count == 1 {
                    guard rect.contains(annotation.points[0]) else { return [] }
                    var copy = annotation
                    copy.translate(by: delta)
                    return [copy]
                }
                var segments: [[CGPoint]] = []
                var currentRun: [CGPoint] = []
                for idx in 0..<(annotation.points.count - 1) {
                    let p0 = annotation.points[idx]
                    let p1 = annotation.points[idx + 1]
                    if let clipped = Self.clipSegment(p0, p1, to: rect) {
                        if let last = currentRun.last,
                           hypot(last.x - clipped.0.x, last.y - clipped.0.y) < 0.001 {
                            currentRun.append(clipped.1)
                        } else {
                            if currentRun.count >= 2 {
                                segments.append(currentRun)
                            }
                            currentRun = [clipped.0, clipped.1]
                        }
                    } else if currentRun.count >= 2 {
                        segments.append(currentRun)
                        currentRun = []
                    } else {
                        currentRun = []
                    }
                }
                if currentRun.count >= 2 {
                    segments.append(currentRun)
                }
                return segments.enumerated().map { idx, pts in
                    let translated = pts.map { CGPoint(x: $0.x + delta.dx, y: $0.y + delta.dy) }
                    return Annotation(
                        id: idx == 0 ? annotation.id : UUID(),
                        kind: .freehand,
                        start: translated[0],
                        end: translated[translated.count - 1],
                        color: annotation.color,
                        lineWidth: annotation.lineWidth,
                        text: annotation.text,
                        textSize: annotation.textSize,
                        points: translated,
                        dimOpacity: annotation.dimOpacity,
                        counterNumber: annotation.counterNumber,
                        blurIntensity: annotation.blurIntensity,
                        magnification: annotation.magnification,
                        textBackground: annotation.textBackground
                    )
                }

            case .arrow:
                guard let clipped = Self.clipSegment(annotation.start, annotation.end, to: rect),
                      hypot(clipped.1.x - clipped.0.x, clipped.1.y - clipped.0.y) >= 1.0 else {
                    return []
                }
                var copy = annotation
                copy.start = CGPoint(x: clipped.0.x + delta.dx, y: clipped.0.y + delta.dy)
                copy.end = CGPoint(x: clipped.1.x + delta.dx, y: clipped.1.y + delta.dy)
                return [copy]

            case .blur, .spotlight:
                let clipped = annotation.bounds.intersection(rect)
                guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else {
                    return []
                }
                var copy = annotation
                copy.start = CGPoint(x: clipped.minX + delta.dx, y: clipped.minY + delta.dy)
                copy.end = CGPoint(x: clipped.maxX + delta.dx, y: clipped.maxY + delta.dy)
                return [copy]

            case .counter, .magnifier:
                let bounds = annotation.bounds
                let center = CGPoint(x: bounds.midX, y: bounds.midY)
                let radius = min(bounds.width, bounds.height) / 2
                guard Self.circleIntersectsRect(center: center, radius: radius, rect: rect) else {
                    return []
                }
                var copy = annotation
                copy.translate(by: delta)
                return [copy]

            case .rectangle, .ellipse, .text:
                guard annotation.bounds.intersects(rect) else { return [] }
                var copy = annotation
                copy.translate(by: delta)
                return [copy]
            }
        }
        image = cropped
        backdrop = adaptedBackdrop
    }

    private static func clipSegment(_ p0: CGPoint, _ p1: CGPoint, to rect: CGRect) -> (CGPoint, CGPoint)? {
        let dx = p1.x - p0.x
        let dy = p1.y - p0.y
        var t0 = 0.0
        var t1 = 1.0
        let checks: [(Double, Double)] = [
            (-dx, p0.x - rect.minX),
            (dx, rect.maxX - p0.x),
            (-dy, p0.y - rect.minY),
            (dy, rect.maxY - p0.y)
        ]
        for (p, q) in checks {
            if abs(p) < 1e-12 {
                if q < 0 { return nil }
            } else {
                let r = q / p
                if p < 0 {
                    if r > t1 { return nil }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return nil }
                    if r < t1 { t1 = r }
                }
            }
        }
        let c0 = CGPoint(x: p0.x + t0 * dx, y: p0.y + t0 * dy)
        let c1 = CGPoint(x: p0.x + t1 * dx, y: p0.y + t1 * dy)
        return (c0, c1)
    }

    private static func circleIntersectsRect(center: CGPoint, radius: Double, rect: CGRect) -> Bool {
        let closestX = max(rect.minX, min(center.x, rect.maxX))
        let closestY = max(rect.minY, min(center.y, rect.maxY))
        let dx = center.x - closestX
        let dy = center.y - closestY
        return (dx * dx + dy * dy) <= (radius * radius)
    }
}
