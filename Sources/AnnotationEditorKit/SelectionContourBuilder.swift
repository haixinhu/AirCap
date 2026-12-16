import CoreGraphics
import Foundation

/// Builds Apple Books / Preview-style continuous selection contours from line highlight rectangles.
/// Adjacent bands that touch (gap <= 1.5pt) are fused into a single rectilinear union polygon with
/// adaptive convex and concave rounded corners, eliminating ragged per-line gaps and jagged seams.
public enum SelectionContourBuilder {
    public static func clusterCount(for rects: [CGRect], cornerRadius: CGFloat = 4.0) -> Int {
        partitionTouchingClusters(rects, cornerRadius: cornerRadius).count
    }

    public static func buildPath(rects: [CGRect], cornerRadius: CGFloat = 4.0) -> CGPath {
        let clusters = partitionTouchingClusters(rects, cornerRadius: cornerRadius)
        let combined = CGMutablePath()
        for cluster in clusters {
            if cluster.count == 1 {
                let r = cluster[0]
                let cr = min(cornerRadius, min(r.width, r.height) * 0.28)
                combined.addPath(CGPath(roundedRect: r, cornerWidth: cr, cornerHeight: cr, transform: nil))
            } else {
                addFusedClusterPath(cluster, cornerRadius: cornerRadius, into: combined)
            }
        }
        return combined
    }

    private static func partitionTouchingClusters(_ rects: [CGRect], cornerRadius: CGFloat) -> [[CGRect]] {
        let valid = rects
            .filter { $0.width > 0.5 && $0.height > 0.5 }
            .sorted {
                if abs($0.minY - $1.minY) > 0.25 {
                    return $0.minY < $1.minY
                }
                return $0.minX < $1.minX
            }
        guard !valid.isEmpty else { return [] }

        let minMergeOverlap = max(cornerRadius * 2.5, 10.0)
        var clusters: [[CGRect]] = [[valid[0]]]
        for rect in valid.dropFirst() {
            let lastIdx = clusters.count - 1
            let prev = clusters[lastIdx][clusters[lastIdx].count - 1]
            let horizOverlap = min(prev.maxX, rect.maxX) - max(prev.minX, rect.minX)
            let vGap = rect.minY - prev.maxY
            if horizOverlap >= minMergeOverlap && vGap <= 1.5 {
                clusters[lastIdx].append(rect)
            } else {
                clusters.append([rect])
            }
        }
        return clusters
    }

    private static func addFusedClusterPath(
        _ bands: [CGRect],
        cornerRadius: CGFloat,
        into path: CGMutablePath
    ) {
        let count = bands.count
        var yEdges = [CGFloat](repeating: 0, count: count + 1)
        yEdges[0] = bands[0].minY
        for idx in 1..<count {
            yEdges[idx] = (bands[idx - 1].maxY + bands[idx].minY) * 0.5
        }
        yEdges[count] = bands[count - 1].maxY

        var rawVertices: [CGPoint] = []
        rawVertices.reserveCapacity(count * 4)
        for idx in 0..<count {
            rawVertices.append(CGPoint(x: bands[idx].maxX, y: yEdges[idx]))
            rawVertices.append(CGPoint(x: bands[idx].maxX, y: yEdges[idx + 1]))
        }
        for idx in (0..<count).reversed() {
            rawVertices.append(CGPoint(x: bands[idx].minX, y: yEdges[idx + 1]))
            rawVertices.append(CGPoint(x: bands[idx].minX, y: yEdges[idx]))
        }

        let simplified = simplifyPolygonVertices(rawVertices)
        guard simplified.count >= 3 else {
            for band in bands {
                let cr = min(cornerRadius, min(band.width, band.height) * 0.25)
                path.addPath(CGPath(roundedRect: band, cornerWidth: cr, cornerHeight: cr, transform: nil))
            }
            return
        }

        let n = simplified.count
        let startMid = CGPoint(
            x: (simplified[n - 1].x + simplified[0].x) * 0.5,
            y: (simplified[n - 1].y + simplified[0].y) * 0.5
        )
        let sub = CGMutablePath()
        sub.move(to: startMid)
        for idx in 0..<n {
            let prev = simplified[(idx - 1 + n) % n]
            let cur = simplified[idx]
            let next = simplified[(idx + 1) % n]
            let dIn = hypot(cur.x - prev.x, cur.y - prev.y)
            let dOut = hypot(next.x - cur.x, next.y - cur.y)
            let r = min(cornerRadius, dIn * 0.45, dOut * 0.45)
            if r > 0.25 {
                sub.addArc(tangent1End: cur, tangent2End: next, radius: r)
            } else {
                sub.addLine(to: cur)
            }
        }
        sub.closeSubpath()
        path.addPath(sub)
    }

    private static func simplifyPolygonVertices(_ input: [CGPoint]) -> [CGPoint] {
        var deduped: [CGPoint] = []
        deduped.reserveCapacity(input.count)
        for pt in input {
            if let last = deduped.last, hypot(pt.x - last.x, pt.y - last.y) < 0.25 {
                continue
            }
            deduped.append(pt)
        }
        if deduped.count > 1, let first = deduped.first, let last = deduped.last,
           hypot(first.x - last.x, first.y - last.y) < 0.25 {
            deduped.removeLast()
        }
        guard deduped.count >= 4 else { return deduped }

        var pts = deduped
        var changed = true
        while changed && pts.count >= 4 {
            changed = false
            var next: [CGPoint] = []
            next.reserveCapacity(pts.count)
            let n = pts.count
            for idx in 0..<n {
                let prev = pts[(idx - 1 + n) % n]
                let cur = pts[idx]
                let after = pts[(idx + 1) % n]
                let sameX = abs(prev.x - cur.x) < 0.25 && abs(cur.x - after.x) < 0.25
                let sameY = abs(prev.y - cur.y) < 0.25 && abs(cur.y - after.y) < 0.25
                if sameX || sameY {
                    changed = true
                    continue
                }
                next.append(cur)
            }
            pts = next
        }
        return pts
    }
}
