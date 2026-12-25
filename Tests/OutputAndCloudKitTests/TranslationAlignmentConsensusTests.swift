import CoreGraphics
import Foundation
import Testing
@testable import IntelligenceOverlayKit

@Suite("TranslationAlignmentConsensusTests")
struct TranslationAlignmentConsensusTests {
    private static func makeCanvas(width: Int, height: Int, draw: (CGContext, CGColorSpace) -> Void) throws -> CGImage {
        let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        draw(ctx, cs)
        return try #require(ctx.makeImage())
    }

    @Test("Left-aligned 11-row list with trailing chevrons never drifts right")
    func leftAlignedListWithTrailingChevronsNeverDriftsRight() async throws {
        defer { TranslationOverlayRenderer.clearLayoutCache() }
        let width = 1200, height = 780
        let leftPx: CGFloat = 102 // 8.5%
        let rows: [(topY: CGFloat, textW: CGFloat, hasChevron: Bool, zh: String)] = [
            (48, 960, true, "在 macOS 27.3 SDK 中检查精确 API"),
            (116, 650, false, "运行检查模块布局和工具链"),
            (184, 480, false, "分析 lint-ui-invariants.sh"),
            (252, 600, true, "运行定位 perf-benchmark 套件"),
            (320, 580, false, "分析 PerfBenchmarkRunner.swift"),
            (388, 860, true, "运行测试 macOS 运行时 Metal 编译"),
            (456, 510, false, "分析 PerfBenchmarkRunner.swift"),
            (524, 840, true, "运行基准 HDR 峰值检测对比"),
            (592, 540, false, "分析 PerfBenchmarkRunner.swift"),
            (660, 555, false, "分析 PerfBenchmarkRunner.swift"),
            (728, 825, true, "在 SDK 中检查精确 API 声明")
        ]

        let image = try Self.makeCanvas(width: width, height: height) { ctx, cs in
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let ink = CGColor(colorSpace: cs, components: [0.22, 0.24, 0.27, 1])!
            ctx.setFillColor(ink)
            for row in rows {
                // Draw top-down bar in CG Y-up coordinates
                let cgY = CGFloat(height) - row.topY - 24
                ctx.fill(CGRect(x: leftPx, y: cgY, width: row.textW, height: 18))
                if row.hasChevron {
                    // Trailing '>' chevron 10px to the right of text
                    let cx = leftPx + row.textW + 10
                    ctx.fill(CGRect(x: cx, y: cgY + 3, width: 10, height: 12))
                }
            }
        }

        let normRects = rows.map { row in
            CGRect(
                x: row.hasChevron ? leftPx / CGFloat(width) : leftPx / CGFloat(width),
                y: row.topY / CGFloat(height),
                width: (row.textW + (row.hasChevron ? 20 : 0)) / CGFloat(width),
                height: 24.0 / CGFloat(height)
            )
        }
        let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: normRects)
        #expect(profiles.count == rows.count)
        for (idx, p) in profiles.enumerated() {
            #expect(p.sourceAlignment == .left, "Row \(idx + 1) misclassified as \(p.sourceAlignment)")
        }

        let blocks = rows.indices.map { i in
            let p = profiles[i]
            return TranslatedTextBlock(
                sourceText: "Row \(i + 1) long English source tool summary label",
                translatedText: rows[i].zh,
                normalizedRect: normRects[i],
                lineCount: 1,
                backgroundRed: p.startR, backgroundGreen: p.startG, backgroundBlue: p.startB,
                isDarkBackground: p.isDark,
                freeLeftNormalized: p.freeLeftNormalized,
                freeRightNormalized: p.freeRightNormalized,
                freeBottomNormalized: p.freeBottomNormalized,
                hasMeasuredFreeSpace: p.hasMeasuredFreeSpace,
                bottomBlockedByPixelBorder: p.bottomBlockedByPixelBorder,
                foregroundRed: p.fgR, foregroundGreen: p.fgG, foregroundBlue: p.fgB,
                role: .body,
                sourceAlignment: p.sourceAlignment,
                tightInkRectNormalized: p.tightInkRectNormalized,
                measuredContainerMinX: p.measuredContainerMinX,
                measuredContainerMaxX: p.measuredContainerMaxX,
                isCleanUniformSurface: p.isCleanUniformSurface
            )
        }

        let laidOut = TranslationOverlayRenderer.layoutBlocks(blocks, in: CGRect(x: 0, y: 0, width: width, height: height))
        #expect(laidOut.count == rows.count)
        var maxDrift: CGFloat = 0
        for (idx, item) in laidOut.enumerated() {
            #expect(item.alignment == .left, "Row \(idx + 1) laid out with alignment \(item.alignment)")
            let drift = abs(item.textRect.minX - leftPx)
            maxDrift = max(maxDrift, drift)
            #expect(drift <= 3.0, "Row \(idx + 1) drifted \(drift) pt from left rail (minX=\(item.textRect.minX))")
        }
        #expect(maxDrift <= 3.0)
    }

    @Test("Column left-rail consensus overrides stray misaligned blocks without clobbering centered button")
    func columnLeftRailConsensusOverridesStrayMisalignedBlockWithoutClobberingCenteredButton() {
        defer { TranslationOverlayRenderer.clearLayoutCache() }
        let width: CGFloat = 1000, height: CGFloat = 600
        let specs: [(y: Double, w: Double, align: TranslationTextAlignment, container: (Double, Double)?, zh: String)] = [
            (0.08, 0.78, .right, nil, "短中文标题一"),
            (0.20, 0.42, .left, nil, "短中文二"),
            (0.32, 0.65, .right, nil, "短中文三"),
            (0.44, 0.50, .left, nil, "短中文四"),
            (0.56, 0.72, .left, nil, "短中文五"),
            (0.74, 0.14, .center, (0.25, 0.55), "确定")
        ]

        let blocks = specs.enumerated().map { idx, s in
            let rect = CGRect(x: s.container != nil ? 0.33 : 0.085, y: s.y, width: s.w, height: 0.04)
            return TranslatedTextBlock(
                sourceText: "Source item \(idx)",
                translatedText: s.zh,
                normalizedRect: rect,
                lineCount: 1,
                backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
                isDarkBackground: false,
                columnNormalizedMinX: 0.0,
                columnNormalizedMaxX: 1.0,
                role: .body,
                sourceAlignment: s.align,
                measuredContainerMinX: s.container?.0,
                measuredContainerMaxX: s.container?.1,
                isCleanUniformSurface: true
            )
        }

        let laidOut = TranslationOverlayRenderer.layoutBlocks(blocks, in: CGRect(x: 0, y: 0, width: width, height: height))
        #expect(laidOut.count == 6)

        let leftRailRows = laidOut.prefix(5)
        for (idx, item) in leftRailRows.enumerated() {
            #expect(item.alignment == .left, "Left-rail row \(idx) should resolve to .left, got \(item.alignment)")
        }
        let minXs = leftRailRows.map(\.textRect.minX)
        let spread = (minXs.max() ?? 0) - (minXs.min() ?? 0)
        #expect(spread <= 2.0, "Expected left-rail spread <= 2.0 pt, got \(spread) (\(minXs))")

        #expect(laidOut[5].alignment == .center, "Bounded centered button must preserve .center alignment")
    }

    @Test("Genuine right-aligned labels and right-rail column preserve right alignment")
    func genuineRightAlignedLabelsAndTableColumnPreserveRightAlignment() async throws {
        defer { TranslationOverlayRenderer.clearLayoutCache() }
        let width = 1000, height = 220
        let image = try Self.makeCanvas(width: width, height: height) { ctx, cs in
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0.1, 0.1, 0.12, 1])!)
            // Right-edge barrier at x = 955
            ctx.fill(CGRect(x: 955, y: 0, width: 4, height: height))
            // Left sibling at x = 40..220
            ctx.fill(CGRect(x: 40, y: 120, width: 180, height: 22))
            // Right-aligned timestamp at x = 780..948 (CG Y-up y=120..142)
            ctx.fill(CGRect(x: 780, y: 120, width: 168, height: 22))
        }
        let leftRect = CGRect(x: 40.0 / 1000.0, y: 78.0 / 220.0, width: 180.0 / 1000.0, height: 22.0 / 220.0)
        let rightRect = CGRect(x: 780.0 / 1000.0, y: 78.0 / 220.0, width: 168.0 / 1000.0, height: 22.0 / 220.0)
        let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: image, rects: [leftRect, rightRect])
        #expect(profiles.count == 2)
        #expect(profiles[0].sourceAlignment == .left)
        #expect(profiles[1].sourceAlignment == .right)

        let colRects = [
            CGRect(x: 0.60, y: 0.10, width: 0.34, height: 0.08),
            CGRect(x: 0.72, y: 0.30, width: 0.22, height: 0.08),
            CGRect(x: 0.82, y: 0.50, width: 0.12, height: 0.08),
            CGRect(x: 0.66, y: 0.70, width: 0.28, height: 0.08)
        ]
        let colBlocks = colRects.enumerated().map { idx, r in
            TranslatedTextBlock(
                sourceText: "Right value \(idx)",
                translatedText: "右\(idx)",
                normalizedRect: r,
                lineCount: 1,
                backgroundRed: 1, backgroundGreen: 1, backgroundBlue: 1,
                isDarkBackground: false,
                columnNormalizedMinX: 0.55,
                columnNormalizedMaxX: 0.98,
                role: .body,
                sourceAlignment: idx == 0 ? .left : .right,
                isCleanUniformSurface: true
            )
        }
        let colOut = TranslationOverlayRenderer.layoutBlocks(colBlocks, in: CGRect(x: 0, y: 0, width: 1000, height: 400))
        #expect(colOut.count == 4)
        for (idx, item) in colOut.enumerated() {
            #expect(item.alignment == .right, "Right-rail row \(idx) should stay .right, got \(item.alignment)")
        }
    }
}
