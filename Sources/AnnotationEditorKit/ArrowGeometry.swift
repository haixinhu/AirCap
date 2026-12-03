import CoreGraphics
import Foundation

public enum ArrowGeometry {
    public static func head(
        start: CGPoint,
        end: CGPoint,
        length: Double = 18,
        angle: Double = Double.pi / 6
    ) -> (left: CGPoint, right: CGPoint)? {
        let dx = end.x - start.x
        let dy = end.y - start.y
        guard hypot(dx, dy) > 0.001 else { return nil }
        let theta = atan2(dy, dx)
        return (
            CGPoint(
                x: end.x - length * cos(theta - angle),
                y: end.y - length * sin(theta - angle)
            ),
            CGPoint(
                x: end.x - length * cos(theta + angle),
                y: end.y - length * sin(theta + angle)
            )
        )
    }
}
