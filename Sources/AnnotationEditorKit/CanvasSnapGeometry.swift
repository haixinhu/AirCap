import CoreGraphics
import Foundation

public enum SnapGuideAxis: Sendable, Equatable {
    case vertical
    case horizontal
}

public struct SnapGuideLine: Sendable, Equatable {
    public let axis: SnapGuideAxis
    public let position: Double
    public let start: Double
    public let end: Double
    public let isCanvasCenter: Bool

    public init(axis: SnapGuideAxis, position: Double, start: Double, end: Double, isCanvasCenter: Bool) {
        self.axis = axis
        self.position = position
        self.start = start
        self.end = end
        self.isCanvasCenter = isCanvasCenter
    }
}

public struct SnapResult: Sendable, Equatable {
    public let delta: CGVector
    public let guides: [SnapGuideLine]

    public init(delta: CGVector, guides: [SnapGuideLine]) {
        self.delta = delta
        self.guides = guides
    }
}

public enum CanvasSnapGeometry {
    public static let defaultMaxSnapSpeed: Double = 220.0

    public static func shouldSuppressSnap(
        speedPointsPerSecond: Double,
        maxSnapSpeed: Double = defaultMaxSnapSpeed
    ) -> Bool {
        speedPointsPerSecond > maxSnapSpeed
    }

    public static func snapTranslation(
        for movingBounds: CGRect,
        contentRect: CGRect,
        otherBounds: [CGRect],
        threshold: Double,
        maxSiblingCandidates: Int = 2
    ) -> SnapResult {
        guard threshold > 0 else { return SnapResult(delta: .zero, guides: []) }

        let candidateBounds: [CGRect]
        if maxSiblingCandidates <= 0 {
            candidateBounds = []
        } else if otherBounds.count <= maxSiblingCandidates {
            candidateBounds = otherBounds
        } else {
            let mx = movingBounds.midX
            let my = movingBounds.midY
            candidateBounds = otherBounds.enumerated().sorted { a, b in
                let da = (a.element.midX - mx) * (a.element.midX - mx) + (a.element.midY - my) * (a.element.midY - my)
                let db = (b.element.midX - mx) * (b.element.midX - mx) + (b.element.midY - my) * (b.element.midY - my)
                if abs(da - db) > 1e-6 { return da < db }
                return a.offset < b.offset
            }.prefix(maxSiblingCandidates).map(\.element)
        }

        var bestDX = 0.0
        var bestXDist = threshold + 0.0001
        var bestXGuide: SnapGuideLine?

        let centerDX = contentRect.midX - movingBounds.midX
        let centerXDist = abs(centerDX)
        if centerXDist <= threshold {
            bestXDist = centerXDist
            bestDX = centerDX
            bestXGuide = SnapGuideLine(
                axis: .vertical,
                position: contentRect.midX,
                start: contentRect.minY,
                end: contentRect.maxY,
                isCanvasCenter: true
            )
        }

        let movingXs = [movingBounds.minX, movingBounds.midX, movingBounds.maxX]
        for other in candidateBounds {
            let targetXs = [other.minX, other.midX, other.maxX]
            for mX in movingXs {
                for tX in targetXs {
                    let dx = tX - mX
                    let dist = abs(dx)
                    let beats = bestXGuide?.isCanvasCenter == true
                        ? (dist + 0.5 < bestXDist)
                        : (dist < bestXDist)
                    if dist <= threshold && beats {
                        bestXDist = dist
                        bestDX = dx
                        bestXGuide = SnapGuideLine(
                            axis: .vertical,
                            position: tX,
                            start: min(movingBounds.minY, other.minY),
                            end: max(movingBounds.maxY, other.maxY),
                            isCanvasCenter: false
                        )
                    }
                }
            }
        }

        var bestDY = 0.0
        var bestYDist = threshold + 0.0001
        var bestYGuide: SnapGuideLine?

        let centerDY = contentRect.midY - movingBounds.midY
        let centerYDist = abs(centerDY)
        if centerYDist <= threshold {
            bestYDist = centerYDist
            bestDY = centerDY
            bestYGuide = SnapGuideLine(
                axis: .horizontal,
                position: contentRect.midY,
                start: contentRect.minX,
                end: contentRect.maxX,
                isCanvasCenter: true
            )
        }

        let movingYs = [movingBounds.minY, movingBounds.midY, movingBounds.maxY]
        for other in candidateBounds {
            let targetYs = [other.minY, other.midY, other.maxY]
            for mY in movingYs {
                for tY in targetYs {
                    let dy = tY - mY
                    let dist = abs(dy)
                    let beats = bestYGuide?.isCanvasCenter == true
                        ? (dist + 0.5 < bestYDist)
                        : (dist < bestYDist)
                    if dist <= threshold && beats {
                        bestYDist = dist
                        bestDY = dy
                        bestYGuide = SnapGuideLine(
                            axis: .horizontal,
                            position: tY,
                            start: min(movingBounds.minX, other.minX),
                            end: max(movingBounds.maxX, other.maxX),
                            isCanvasCenter: false
                        )
                    }
                }
            }
        }

        var guides: [SnapGuideLine] = []
        if let bestXGuide { guides.append(bestXGuide) }
        if let bestYGuide { guides.append(bestYGuide) }
        return SnapResult(delta: CGVector(dx: bestDX, dy: bestDY), guides: guides)
    }
}
