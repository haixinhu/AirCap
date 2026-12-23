import AppKit
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import OutputAndCloudKit
@preconcurrency import Translation
import TranslationKit
import UniformTypeIdentifiers
import VisionIntelKit

struct TranslationScorecardCaseResult: Sendable, Codable {
    let name: String
    let isReal: Bool
    let width: Int
    let height: Int
    let authoredItems: Int
    let observationCount: Int
    let renderedBlocks: Int
    let outsideOCRCollateralPx: Int
    let protectedElementDamagePx: Int
    let iconDamagePx: Int
    let siblingGroupFontSpreadPt: Double
    let buttonPolarityCorrect: Int
    let buttonPolarityTotal: Int
    let unexpectedFrostedBlocks: Int
    let frostedBlocks: Int
    let truncatedBlocks: Int
    let p3Required: Bool
    let p3Verified: Bool
    let ocrMs: Double
    let samplingMs: Double
    let patchBuildMs: Double
    let layoutMs: Double
    let compositeMs: Double
    let renderTotalMs: Double
    let retainedPatchBytes: Int
    let protoPNGPath: String
    let triptychPNGPath: String
}

struct TranslationStreamingMetrics: Sendable, Codable {
    let round: Int
    let state: String
    let method: String
    let baselineMs: Double
    let arrivalT1Ms: Double
    let arrivalT12Ms: Double
    let arrivalT48Ms: Double
    let arrivalT96Ms: Double
    let firstScreen12CompleteMs: Double
    let totalMs: Double
    let responses: Int
}

struct Translation4K96Metrics: Sendable, Codable {
    let blocks: Int
    let complexPatches: Int
    let retainedPatchBytes: Int
    let samplingMs: Double
    let patchBuildMs: Double
    let layoutMs: Double
    let compositeMs: Double
    let renderTotalMs: Double
    let p3Verified: Bool
    let outputPath: String
}

struct TranslationScorecardSummary: Sendable, Codable {
    let cases: [TranslationScorecardCaseResult]
    let totalOutsideOCRCollateralPx: Int
    let totalProtectedElementDamagePx: Int
    let totalIconDamagePx: Int
    let totalUnexpectedFrostedBlocks: Int
    let case02AuthoredItems: Int
    let case02RenderedBlocks: Int
    let case01PolarityCorrect: Int
    let case01PolarityTotal: Int
    let benchmark4K96: Translation4K96Metrics?
    let streaming: [TranslationStreamingMetrics]
}

private struct Stage50Masks {
    let width: Int
    let height: Int
    let textStrokeMask: [Bool]
    let iconMask: [Bool]
    let protectedMask: [Bool]
}

private struct Stage50Scene {
    let name: String
    let image: CGImage
    let backgroundOnlyImage: CGImage?
    let masks: Stage50Masks?
    let authoredTextItems: Int
    let siblingGroups: [[String]]
    let expectedLightTextRects: [CGRect] // Top-down pixel rects
    let translations: [String: String]
    let isReal: Bool
    let expectCleanBackground: Bool
}

private struct Stage50Raster {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bytes: [UInt8]
    let colorSpace: CGColorSpace
}

private struct Stage50VisualMetrics {
    let sampleCount: Int
    let baselineDeltaMean: Double
    let baselineDeltaMax: Double
    let prototypeDeltaMean: Double
    let prototypeDeltaMax: Double
    let originalGradient: Double
    let baselineGradient: Double
    let prototypeGradient: Double
}

private struct Stage50PreparedCase {
    let blocks: [TranslatedTextBlock]
    let ocrMs: Double
    let baselineSampleMs: Double
    let observationCount: Int
    let multiLineBlocks: Int
    let fallbackTranslations: Int
    let recognizedSources: [String]
}

@MainActor
private final class Stage50Log {
    var lines: [String] = []

    func write(_ line: String) {
        print(line)
        lines.append(line)
    }
}

private nonisolated func stage50Ms(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

private nonisolated func stage50Milliseconds(since start: ContinuousClock.Instant) -> Double {
    stage50Ms(start.duration(to: .now))
}

private func stage50Font(size: CGFloat, chinese: Bool = false, bold: Bool = false) -> NSFont {
    if chinese, let pingFang = NSFont(name: bold ? "PingFangSC-Semibold" : "PingFangSC-Regular", size: size) {
        return pingFang
    }
    return NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
}

private func stage50DrawText(
    _ context: CGContext,
    _ text: String,
    x: CGFloat,
    y: CGFloat,
    size: CGFloat,
    color: CGColor,
    bold: Bool = false
) {
    let chinese = text.unicodeScalars.contains { CharacterSet(charactersIn: "\u{4e00}"..."\u{9fff}").contains($0) }
    let attributes: [NSAttributedString.Key: Any] = [
        .font: stage50Font(size: size, chinese: chinese, bold: bold),
        .foregroundColor: color
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    context.textPosition = CGPoint(x: x, y: y)
    CTLineDraw(line, context)
}

private func stage50Context(width: Int, height: Int, p3: Bool = true) -> CGContext? {
    guard let space = CGColorSpace(name: p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB) else { return nil }
    return CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )
}

private func stage50Color(_ space: CGColorSpace, _ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [red, green, blue, alpha])!
}

private func stage50AlphaMask(width: Int, height: Int, painter: (CGContext, CGColorSpace) -> Void) -> [Bool] {
    guard let context = stage50Context(width: width, height: height),
          let space = context.colorSpace else {
        return [Bool](repeating: false, count: width * height)
    }
    context.clear(CGRect(x: 0, y: 0, width: width, height: height))
    painter(context, space)
    guard let image = context.makeImage(),
          let raster = stage50Raster(image: image, colorSpace: space) else {
        return [Bool](repeating: false, count: width * height)
    }
    var mask = [Bool](repeating: false, count: width * height)
    for y in 0..<height {
        let rowOffset = y * raster.bytesPerRow
        for x in 0..<width {
            if raster.bytes[rowOffset + x * 4 + 3] > 2 {
                mask[y * width + x] = true
            }
        }
    }
    return mask
}

private func stage50DilateMask(_ mask: [Bool], width: Int, height: Int, radius: Int) -> [Bool] {
    guard radius > 0 else { return mask }
    var horiz = [Bool](repeating: false, count: width * height)
    for y in 0..<height {
        let base = y * width
        for x in 0..<width where mask[base + x] {
            let minX = max(0, x - radius)
            let maxX = min(width - 1, x + radius)
            for nx in minX...maxX {
                horiz[base + nx] = true
            }
        }
    }
    var out = [Bool](repeating: false, count: width * height)
    for y in 0..<height {
        let base = y * width
        for x in 0..<width where horiz[base + x] {
            let minY = max(0, y - radius)
            let maxY = min(height - 1, y + radius)
            for ny in minY...maxY {
                out[ny * width + x] = true
            }
        }
    }
    return out
}

private func stage50DiffMask(base: CGImage, full: CGImage, threshold: Int = 2) -> [Bool] {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let baseRaster = stage50Raster(image: base, colorSpace: srgb),
          let fullRaster = stage50Raster(image: full, colorSpace: srgb),
          baseRaster.width == fullRaster.width,
          baseRaster.height == fullRaster.height else {
        return []
    }
    let width = baseRaster.width
    let height = baseRaster.height
    var mask = [Bool](repeating: false, count: width * height)
    for y in 0..<height {
        let rowOffset = y * baseRaster.bytesPerRow
        for x in 0..<width {
            let idx = rowOffset + x * 4
            let dR = abs(Int(fullRaster.bytes[idx]) - Int(baseRaster.bytes[idx]))
            let dG = abs(Int(fullRaster.bytes[idx + 1]) - Int(baseRaster.bytes[idx + 1]))
            let dB = abs(Int(fullRaster.bytes[idx + 2]) - Int(baseRaster.bytes[idx + 2]))
            let dA = abs(Int(fullRaster.bytes[idx + 3]) - Int(baseRaster.bytes[idx + 3]))
            if max(max(dR, dG), max(dB, dA)) > threshold {
                mask[y * width + x] = true
            }
        }
    }
    return mask
}

private enum Stage50ProtectedMaskMode {
    case none
    case iconsOnly
    case chromeOnly
    case outsideDilatedText(radius: Int)
    case outsideInteriorMask(painter: (CGContext, CGColorSpace) -> Void)
    case translucentShadowOrOutside(interiorPainter: (CGContext, CGColorSpace) -> Void)
}

private func stage50SceneImage(
    name: String,
    width: Int = 1440,
    height: Int = 960,
    authoredTextItems: Int,
    siblingGroups: [[String]] = [],
    expectedLightTextRects: [CGRect] = [],
    expectCleanBackground: Bool = true,
    protectedMode: Stage50ProtectedMaskMode = .none,
    translations: [String: String],
    backgroundPainter: (CGContext, CGColorSpace) -> Void,
    iconPainter: ((CGContext, CGColorSpace) -> Void)? = nil,
    chromePainter: ((CGContext, CGColorSpace) -> Void)? = nil,
    textPainter: (CGContext, CGColorSpace) -> Void
) -> Stage50Scene? {
    guard let bgContext = stage50Context(width: width, height: height) else { return nil }
    let bgSpace = bgContext.colorSpace ?? CGColorSpaceCreateDeviceRGB()
    backgroundPainter(bgContext, bgSpace)
    iconPainter?(bgContext, bgSpace)
    chromePainter?(bgContext, bgSpace)
    guard let backgroundOnly = bgContext.makeImage() else { return nil }

    guard let fullContext = stage50Context(width: width, height: height) else { return nil }
    let fullSpace = fullContext.colorSpace ?? CGColorSpaceCreateDeviceRGB()
    fullContext.draw(backgroundOnly, in: CGRect(x: 0, y: 0, width: width, height: height))
    textPainter(fullContext, fullSpace)
    guard let fullImage = fullContext.makeImage() else { return nil }

    let textMask = stage50DiffMask(base: backgroundOnly, full: fullImage, threshold: 2)
    let iconMask: [Bool] = iconPainter.map { stage50AlphaMask(width: width, height: height, painter: $0) }
        ?? [Bool](repeating: false, count: width * height)

    let protectedMask: [Bool]
    switch protectedMode {
    case .none:
        protectedMask = [Bool](repeating: false, count: width * height)
    case .iconsOnly:
        protectedMask = iconMask
    case .chromeOnly:
        protectedMask = chromePainter.map { stage50AlphaMask(width: width, height: height, painter: $0) }
            ?? [Bool](repeating: false, count: width * height)
    case .outsideDilatedText(let radius):
        let dilated = stage50DilateMask(textMask, width: width, height: height, radius: radius)
        protectedMask = dilated.map { !$0 }
    case .outsideInteriorMask(let painter):
        let interior = stage50AlphaMask(width: width, height: height, painter: painter)
        protectedMask = interior.map { !$0 }
    case .translucentShadowOrOutside(let interiorPainter):
        let interior = stage50AlphaMask(width: width, height: height, painter: interiorPainter)
        let bgRaster = stage50Raster(image: backgroundOnly, colorSpace: bgSpace)
        var mask = [Bool](repeating: false, count: width * height)
        if let bgRaster {
            for y in 0..<height {
                let rowOffset = y * bgRaster.bytesPerRow
                for x in 0..<width {
                    let idx = y * width + x
                    let alpha = bgRaster.bytes[rowOffset + x * 4 + 3]
                    if !interior[idx] || (alpha > 0 && alpha < 250) {
                        mask[idx] = true
                    }
                }
            }
        }
        protectedMask = mask
    }

    return Stage50Scene(
        name: name,
        image: fullImage,
        backgroundOnlyImage: backgroundOnly,
        masks: Stage50Masks(
            width: width,
            height: height,
            textStrokeMask: textMask,
            iconMask: iconMask,
            protectedMask: protectedMask
        ),
        authoredTextItems: authoredTextItems,
        siblingGroups: siblingGroups,
        expectedLightTextRects: expectedLightTextRects,
        translations: translations,
        isReal: false,
        expectCleanBackground: expectCleanBackground
    )
}

private func stage50SyntheticScenes() -> [Stage50Scene] {
    var scenes: [Stage50Scene] = []
    let light = CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1)
    let ink = CGColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1)

    let buttonRects: [CGRect] = (0..<4).map { index in
        CGRect(x: 90 + (index % 2) * 650, y: 560 - (index / 2) * 310, width: 570, height: 210)
    }
    let buttonTopDownRects: [CGRect] = buttonRects.map { rect in
        CGRect(x: rect.minX, y: 960 - rect.maxY, width: rect.width, height: rect.height)
    }
    if let scene = stage50SceneImage(
        name: "display_p3_saturation",
        authoredTextItems: 4,
        expectedLightTextRects: buttonTopDownRects,
        protectedMode: .outsideInteriorMask(painter: { context, space in
            context.setFillColor(stage50Color(space, 1, 1, 1, 1))
            for rect in buttonRects {
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 42, cornerHeight: 42, transform: nil))
                context.fillPath()
            }
        }),
        translations: ["Create Project": "创建项目", "Upgrade Now": "立即升级", "Cancel": "取消", "Save": "保存"],
        backgroundPainter: { context, space in
            context.setFillColor(stage50Color(space, 0.96, 0.97, 1))
            context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
            let colors = [
                stage50Color(space, 1.0, 0.05, 0.2),
                stage50Color(space, 0.0, 0.95, 0.35),
                stage50Color(space, 0.05, 0.25, 1.0),
                stage50Color(space, 1.0, 0.72, 0.0)
            ]
            for index in 0..<4 {
                context.setFillColor(colors[index])
                context.addPath(CGPath(roundedRect: buttonRects[index], cornerWidth: 42, cornerHeight: 42, transform: nil))
                context.fillPath()
            }
        },
        textPainter: { context, _ in
            let labels = ["Create Project", "Upgrade Now", "Cancel", "Save"]
            for index in 0..<4 {
                let rect = buttonRects[index]
                stage50DrawText(context, labels[index], x: rect.minX + 55, y: rect.midY - 18, size: 42, color: light, bold: true)
            }
        }
    ) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "dark_ide",
        authoredTextItems: 6,
        protectedMode: .outsideDilatedText(radius: 10),
        translations: [
            "Open Terminal": "打开终端", "Run swift test": "运行 Swift 测试",
            "Run swift test Build succeeded Git status Inspector Debug navigator": "运行 Swift 测试\n构建成功\nGit 状态\n检查器\n调试导航器",
            "Build succeeded": "构建成功", "Git status": "Git 状态",
            "Inspector": "检查器", "Debug navigator": "调试导航器"
        ],
        backgroundPainter: { context, space in
            context.setFillColor(stage50Color(space, 0.055, 0.065, 0.085))
            context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
            context.setFillColor(stage50Color(space, 0.085, 0.10, 0.13))
            context.fill(CGRect(x: 48, y: 90, width: 1344, height: 780))
        },
        textPainter: { context, space in
            let labels = ["Open Terminal", "Run swift test", "Build succeeded", "Git status", "Inspector", "Debug navigator"]
            for (index, label) in labels.enumerated() {
                stage50DrawText(context, label, x: 105, y: 770 - CGFloat(index) * 112, size: 34, color: stage50Color(space, 0.89, 0.93, 0.98))
            }
        }
    ) { scenes.append(scene) }

    let shadowWindow = CGRect(x: 170, y: 150, width: 1100, height: 680)
    if let scene = stage50SceneImage(
        name: "window_shadow_alpha",
        authoredTextItems: 3,
        protectedMode: .translucentShadowOrOutside(interiorPainter: { context, space in
            context.setFillColor(stage50Color(space, 1, 1, 1, 1))
            context.addPath(CGPath(roundedRect: shadowWindow, cornerWidth: 34, cornerHeight: 34, transform: nil))
            context.fillPath()
        }),
        translations: ["Privacy & Security": "隐私与安全性", "Continue": "继续", "Not Now": "暂不"],
        backgroundPainter: { context, space in
            context.clear(CGRect(x: 0, y: 0, width: 1440, height: 960))
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -24), blur: 38, color: stage50Color(space, 0.05, 0.06, 0.08, 0.28))
            context.setFillColor(stage50Color(space, 0.94, 0.95, 0.98))
            context.addPath(CGPath(roundedRect: shadowWindow, cornerWidth: 34, cornerHeight: 34, transform: nil))
            context.fillPath()
            context.restoreGState()
        },
        textPainter: { context, _ in
            stage50DrawText(context, "Privacy & Security", x: 275, y: 635, size: 43, color: ink, bold: true)
            stage50DrawText(context, "Continue", x: 315, y: 370, size: 34, color: ink)
            stage50DrawText(context, "Not Now", x: 810, y: 370, size: 34, color: ink)
        }
    ) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "hairline_table",
        authoredTextItems: 8,
        protectedMode: .chromeOnly,
        translations: [
            "Name": "名称", "Kind": "种类", "Size": "大小", "Modified": "修改时间",
            "Document": "文稿", "Image": "图像", "24 MB": "24 MB", "Today": "今天"
        ],
        backgroundPainter: { context, space in
            context.setFillColor(stage50Color(space, 0.97, 0.975, 0.985))
            context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        },
        chromePainter: { context, space in
            context.setStrokeColor(stage50Color(space, 0.12, 0.15, 0.2))
            context.setLineWidth(1)
            for y in [180, 340, 500, 660, 820] {
                context.stroke(CGRect(x: 55, y: CGFloat(y), width: 1330, height: 1))
            }
            for x in [55, 390, 760, 1040, 1385] {
                context.stroke(CGRect(x: CGFloat(x), y: 180, width: 1, height: 640))
            }
        },
        textPainter: { context, _ in
            let labels = ["Name", "Kind", "Size", "Modified", "Document", "Image", "24 MB", "Today"]
            let positions = [(90, 720), (430, 720), (800, 720), (1080, 720), (90, 560), (430, 560), (800, 560), (1080, 560)]
            for (label, position) in zip(labels, positions) {
                stage50DrawText(context, label, x: CGFloat(position.0), y: CGFloat(position.1), size: 31, color: ink)
            }
        }
    ) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "icon_labels",
        authoredTextItems: 4,
        siblingGroups: [["Favorites", "Downloads", "Documents", "Applications"]],
        protectedMode: .iconsOnly,
        translations: ["Favorites": "收藏", "Downloads": "下载", "Documents": "文稿", "Applications": "应用程序"],
        backgroundPainter: { context, space in
            context.setFillColor(stage50Color(space, 0.94, 0.95, 0.98))
            context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        },
        iconPainter: { context, space in
            let colors = [
                stage50Color(space, 1.0, 0.1, 0.25), stage50Color(space, 0.05, 0.4, 1.0),
                stage50Color(space, 0.05, 0.85, 0.35), stage50Color(space, 0.95, 0.6, 0.05)
            ]
            for index in 0..<4 {
                let y = CGFloat(740 - index * 180)
                context.setFillColor(colors[index])
                context.fillEllipse(in: CGRect(x: 100, y: y - 8, width: 68, height: 68))
            }
        },
        textPainter: { context, _ in
            let labels = ["Favorites", "Downloads", "Documents", "Applications"]
            for (index, label) in labels.enumerated() {
                let y = CGFloat(740 - index * 180)
                stage50DrawText(context, label, x: 205, y: y + 5, size: 38, color: ink)
            }
        }
    ) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "complex_poster_blur",
        authoredTextItems: 3,
        siblingGroups: [["Design without limits", "Create something extraordinary", "Summer 2027"]],
        expectCleanBackground: false,
        protectedMode: .outsideDilatedText(radius: 6),
        translations: [
            "Design without limits": "无拘无束的设计",
            "Design withoutlimits": "无拘无束的设计",
            "Create something extraordinary": "创造非凡作品",
            "Summer 2027": "2027 夏季"
        ],
        backgroundPainter: { context, space in
            context.setFillColor(stage50Color(space, 0.08, 0.10, 0.20))
            context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
            for index in 0..<90 {
                let x = CGFloat((index * 173) % 1440)
                let y = CGFloat((index * 97) % 960)
                let size = CGFloat(45 + (index % 7) * 24)
                context.setFillColor(stage50Color(
                    space,
                    CGFloat((index % 5) + 1) / 5,
                    CGFloat((index % 3) + 1) / 3,
                    CGFloat((index % 7) + 1) / 7,
                    0.76
                ))
                context.fillEllipse(in: CGRect(x: x, y: y, width: size, height: size))
            }
            context.setStrokeColor(stage50Color(space, 0.95, 0.96, 1.0, 0.55))
            context.setLineWidth(5)
            for index in 0..<18 {
                context.stroke(CGRect(x: CGFloat(index * 79), y: 0, width: 240, height: 960))
            }
        },
        textPainter: { context, _ in
            stage50DrawText(context, "Design without limits", x: 125, y: 680, size: 52, color: light, bold: true)
            stage50DrawText(context, "Create something extraordinary", x: 125, y: 475, size: 40, color: light)
            stage50DrawText(context, "Summer 2027", x: 125, y: 285, size: 34, color: light)
        }
    ) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "zh_en_expansion",
        authoredTextItems: 3,
        protectedMode: .outsideDilatedText(radius: 10),
        translations: [
            "隐私保护": "Privacy protection",
            "我们只在你的设备上处理截图内容，不会上传个人数据。": "We process screenshots only on your device and never upload personal data.",
            "你可以随时更改这些设置。": "You can change these settings at any time."
        ],
        backgroundPainter: { context, space in
            context.setFillColor(stage50Color(space, 0.95, 0.96, 0.98))
            context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        },
        textPainter: { context, _ in
            stage50DrawText(context, "隐私保护", x: 100, y: 760, size: 42, color: ink, bold: true)
            stage50DrawText(context, "我们只在你的设备上处理截图内容，不会上传个人数据。", x: 100, y: 595, size: 31, color: ink)
            stage50DrawText(context, "你可以随时更改这些设置。", x: 100, y: 430, size: 31, color: ink)
        }
    ) { scenes.append(scene) }

    let settingLabels = ["通用", "显示器", "网络", "声音", "隐私", "安全性", "通知", "专注模式", "控制中心", "桌面", "程序坞", "屏幕使用时间"]
    let pillRects: [CGRect] = (0..<settingLabels.count).map { index in
        let column = index / 4
        let row = index % 4
        let x = CGFloat(80 + column * 460)
        let y = CGFloat(750 - row * 185)
        return CGRect(x: x - 20, y: y - 32, width: 400, height: 112)
    }
    if let scene = stage50SceneImage(
        name: "multi_column_settings",
        authoredTextItems: 12,
        siblingGroups: [settingLabels],
        protectedMode: .outsideInteriorMask(painter: { context, space in
            context.setFillColor(stage50Color(space, 1, 1, 1, 1))
            for rect in pillRects {
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 20, cornerHeight: 20, transform: nil))
                context.fillPath()
            }
        }),
        translations: [
            "通用": "General", "显示器": "Displays", "网络": "Network", "声音": "Sound",
            "隐私": "Privacy", "安全性": "Security", "通知": "Notifications", "专注模式": "Focus",
            "控制中心": "Control Center", "桌面": "Desktop", "程序坞": "Dock", "屏幕使用时间": "Screen Time"
        ],
        backgroundPainter: { context, space in
            context.setFillColor(stage50Color(space, 0.94, 0.95, 0.98))
            context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
            context.setFillColor(stage50Color(space, 0.89, 0.90, 0.93))
            for rect in pillRects {
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 20, cornerHeight: 20, transform: nil))
                context.fillPath()
            }
        },
        textPainter: { context, _ in
            for (index, label) in settingLabels.enumerated() {
                let column = index / 4
                let row = index % 4
                let x = CGFloat(80 + column * 460)
                let y = CGFloat(750 - row * 185)
                stage50DrawText(context, label, x: x + 18, y: y + 4, size: 34, color: ink)
            }
        }
    ) { scenes.append(scene) }
    return scenes
}

private func stage50Raster(image: CGImage, colorSpace: CGColorSpace? = nil) -> Stage50Raster? {
    let width = image.width
    let height = image.height
    guard width > 0, height > 0 else { return nil }
    let space = colorSpace ?? image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let succeeded = bytes.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress,
              let context = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return succeeded ? Stage50Raster(width: width, height: height, bytesPerRow: width * 4, bytes: bytes, colorSpace: space) : nil
}

@inline(__always)
private func stage50Pixel(_ raster: Stage50Raster, _ x: Int, _ y: Int) -> (Double, Double, Double, Double) {
    let cx = max(0, min(raster.width - 1, x))
    let cy = max(0, min(raster.height - 1, y))
    let offset = cy * raster.bytesPerRow + cx * 4
    return (
        Double(raster.bytes[offset]) / 255,
        Double(raster.bytes[offset + 1]) / 255,
        Double(raster.bytes[offset + 2]) / 255,
        Double(raster.bytes[offset + 3]) / 255
    )
}

private func stage50PixelRect(_ normalized: CGRect, width: Int, height: Int, padding: Int = 0) -> CGRect {
    let minX = max(0, Int((normalized.minX * Double(width)).rounded(.down)) - padding)
    let maxX = min(width, Int((normalized.maxX * Double(width)).rounded(.up)) + padding)
    let minY = max(0, Int((normalized.minY * Double(height)).rounded(.down)) - padding)
    let maxY = min(height, Int((normalized.maxY * Double(height)).rounded(.up)) + padding)
    return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
}

private func stage50ExportPNG(_ image: CGImage, to url: URL) throws -> Bool {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination),
          let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
    return decoded.colorSpace?.name == image.colorSpace?.name
}

private func stage50Triptych(original: CGImage, baseline: CGImage, prototype: CGImage) -> CGImage? {
    let gap = 20
    let header = 88
    let width = original.width * 3 + gap * 4
    let height = original.height + header + gap
    guard let context = stage50Context(width: width, height: height), let space = context.colorSpace else { return nil }
    context.setFillColor(stage50Color(space, 0.055, 0.065, 0.085))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let labels = ["原图 / Original", "5.0 旧版 / Legacy",
                  (FeatureFlags.shared.isEnabled(.translationSceneV2)
                    || FeatureFlags.shared.isEnabled(.translationPatchInpainting)
                    || FeatureFlags.shared.isEnabled(.translationUnifiedStreaming))
                    ? "Phase 2 v2"
                    : "5.1 生产 / Production"]
    let images = [original, baseline, prototype]
    for index in 0..<3 {
        let x = gap + index * (original.width + gap)
        context.draw(images[index], in: CGRect(x: x, y: gap, width: original.width, height: original.height))
        stage50DrawText(context, labels[index], x: CGFloat(x + 8), y: CGFloat(original.height + gap + 26), size: 30, color: stage50Color(space, 0.96, 0.97, 1), bold: true)
    }
    return context.makeImage()
}

private func stage50MeanGradient(raster: Stage50Raster, rect: CGRect) -> Double {
    let bounds = stage50PixelRect(rect, width: raster.width, height: raster.height)
    guard bounds.width > 2, bounds.height > 2 else { return 0 }
    var total = 0.0
    var count = 0
    let stepX = max(1, Int(bounds.width) / 120)
    let stepY = max(1, Int(bounds.height) / 48)
    var y = Int(bounds.minY) + 1
    while y < Int(bounds.maxY) - 1 {
        var x = Int(bounds.minX) + 1
        while x < Int(bounds.maxX) - 1 {
            let left = stage50Pixel(raster, x - stepX, y)
            let right = stage50Pixel(raster, min(raster.width - 1, x + stepX), y)
            let top = stage50Pixel(raster, x, y - stepY)
            let bottom = stage50Pixel(raster, x, min(raster.height - 1, y + stepY))
            let gx = abs(right.0 - left.0) * 0.2126 + abs(right.1 - left.1) * 0.7152 + abs(right.2 - left.2) * 0.0722
            let gy = abs(bottom.0 - top.0) * 0.2126 + abs(bottom.1 - top.1) * 0.7152 + abs(bottom.2 - top.2) * 0.0722
            total += (gx + gy) * 0.5 * 255
            count += 1
            x += stepX
        }
        y += stepY
    }
    return count == 0 ? 0 : total / Double(count)
}

private func stage50Metrics(
    blocks: [TranslatedTextBlock],
    original: CGImage,
    baseline: CGImage,
    prototype: CGImage
) -> Stage50VisualMetrics? {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let source = stage50Raster(image: original, colorSpace: srgb),
          let current = stage50Raster(image: baseline, colorSpace: srgb),
          let proposed = stage50Raster(image: prototype, colorSpace: srgb) else { return nil }
    var baselineDeltas: [Double] = []
    var prototypeDeltas: [Double] = []
    for block in blocks {
        let rect = stage50PixelRect(block.normalizedRect, width: source.width, height: source.height)
        var candidates: [(x: Int, y: Int, color: (Double, Double, Double, Double), distance: Double)] = []
        var all: [(Double, Double, Double, Double)] = []
        for row in 0...8 {
            for column in 0...20 {
                let x = Int(rect.minX) + Int(rect.width) * column / 20
                let y = Int(rect.minY) + Int(rect.height) * row / 8
                let pixel = stage50Pixel(source, x, y)
                if pixel.3 > 0.92 { all.append(pixel) }
            }
        }
        guard !all.isEmpty else { continue }
        let median = (
            all.map(\.0).sorted()[all.count / 2],
            all.map(\.1).sorted()[all.count / 2],
            all.map(\.2).sorted()[all.count / 2]
        )
        for row in 0...8 {
            for column in 0...20 {
                let x = Int(rect.minX) + Int(rect.width) * column / 20
                let y = Int(rect.minY) + Int(rect.height) * row / 8
                let pixel = stage50Pixel(source, x, y)
                guard pixel.3 > 0.92 else { continue }
                let distance = abs(pixel.0 - median.0) + abs(pixel.1 - median.1) + abs(pixel.2 - median.2)
                candidates.append((x, y, pixel, distance))
            }
        }
        candidates.sort { $0.distance < $1.distance }
        for candidate in candidates.prefix(max(4, candidates.count / 2)) {
            let a = candidate.color
            let b = stage50Pixel(current, candidate.x, candidate.y)
            let c = stage50Pixel(proposed, candidate.x, candidate.y)
            baselineDeltas.append(max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2)) * 255)
            prototypeDeltas.append(max(abs(a.0 - c.0), abs(a.1 - c.1), abs(a.2 - c.2)) * 255)
        }
    }
    let originalGradient = blocks.isEmpty ? 0 : blocks.map {
        stage50MeanGradient(raster: source, rect: $0.tightInkRectNormalized ?? $0.normalizedRect)
    }.reduce(0, +) / Double(blocks.count)
    let baselineGradient = blocks.isEmpty ? 0 : blocks.map {
        stage50MeanGradient(raster: current, rect: $0.tightInkRectNormalized ?? $0.normalizedRect)
    }.reduce(0, +) / Double(blocks.count)
    let prototypeGradient = blocks.isEmpty ? 0 : blocks.map {
        stage50MeanGradient(raster: proposed, rect: $0.tightInkRectNormalized ?? $0.normalizedRect)
    }.reduce(0, +) / Double(blocks.count)
    return Stage50VisualMetrics(
        sampleCount: baselineDeltas.count,
        baselineDeltaMean: baselineDeltas.isEmpty ? -1 : baselineDeltas.reduce(0, +) / Double(baselineDeltas.count),
        baselineDeltaMax: baselineDeltas.max() ?? -1,
        prototypeDeltaMean: prototypeDeltas.isEmpty ? -1 : prototypeDeltas.reduce(0, +) / Double(prototypeDeltas.count),
        prototypeDeltaMax: prototypeDeltas.max() ?? -1,
        originalGradient: originalGradient,
        baselineGradient: baselineGradient,
        prototypeGradient: prototypeGradient
    )
}

private func stage50Translation(for source: String, scene: Stage50Scene, index: Int) -> (String, Bool) {
    if let exact = scene.translations[source] { return (exact, false) }
    let withoutBullet = source.drop(while: { $0 == "●" || $0 == "•" || $0 == "·" || $0.isWhitespace })
    if let bulletMatch = scene.translations[String(withoutBullet)] { return (bulletMatch, false) }
    let normalized = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if let normalizedMatch = scene.translations.first(where: {
        $0.key.split(whereSeparator: \.isWhitespace).joined(separator: " ") == normalized
    }) { return (normalizedMatch.value, false) }
    if source.contains("我们只在你的设备上") {
        return ("We process screenshots only on your device and never upload personal data.", false)
    }
    let isChinese = source.unicodeScalars.contains { CharacterSet(charactersIn: "\u{4e00}"..."\u{9fff}").contains($0) }
    return (isChinese ? "Settings option \(index + 1)" : "界面文本 \(index + 1)", true)
}

private func stage50Prepare(scene: Stage50Scene) async throws -> Stage50PreparedCase {
    OCRService.clearCache()
    let ocrStart = ContinuousClock.now
    let ocr = try await OCRService.recognize(image: scene.image)
    let ocrMs = stage50Milliseconds(since: ocrStart)
    let rawBlocks = ocr.blocks.isEmpty
        ? ocr.observations.map { OCRTextBlock(sourceText: $0.text, normalizedRect: $0.normalizedRect, lineCount: 1) }
        : ocr.blocks
    let sampleStart = ContinuousClock.now
    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: scene.image, rects: rawBlocks.map(\.normalizedRect))
    let baselineSampleMs = stage50Milliseconds(since: sampleStart)
    var translations = rawBlocks.map(\.sourceText)
    var fallbacks = 0
    if scene.isReal {
        TranslationService.clearCache()
        translations = try await TranslationService.translateBlocks(translations, direction: .automatic).translatedTexts
    } else {
        for index in translations.indices {
            let translated = stage50Translation(for: translations[index], scene: scene, index: index)
            translations[index] = translated.0
            if translated.1 { fallbacks += 1 }
        }
    }
    let blocks = rawBlocks.enumerated().map { index, source in
        let profile = profiles.indices.contains(index) ? profiles[index] : .defaultLight
        return TranslatedTextBlock(
            id: source.id,
            sourceText: source.sourceText,
            translatedText: translations.indices.contains(index) ? translations[index] : source.sourceText,
            normalizedRect: source.normalizedRect,
            lineCount: source.lineCount,
            backgroundRed: profile.startR,
            backgroundGreen: profile.startG,
            backgroundBlue: profile.startB,
            gradientEndRed: profile.endR,
            gradientEndGreen: profile.endG,
            gradientEndBlue: profile.endB,
            gradientIsHorizontal: profile.isHorizontal,
            isDarkBackground: profile.isDark,
            isComplexBackground: profile.isComplex,
            columnNormalizedMinX: source.columnNormalizedMinX,
            columnNormalizedMaxX: source.columnNormalizedMaxX,
            freeLeftNormalized: profile.freeLeftNormalized,
            freeRightNormalized: profile.freeRightNormalized,
            freeBottomNormalized: profile.freeBottomNormalized,
            hasMeasuredFreeSpace: profile.hasMeasuredFreeSpace,
            bottomBlockedByPixelBorder: profile.bottomBlockedByPixelBorder,
            lineRects: source.lineRects,
            foregroundRed: profile.fgR,
            foregroundGreen: profile.fgG,
            foregroundBlue: profile.fgB,
            isBoldSource: profile.isBoldSource,
            role: source.role,
            sourceAlignment: profile.sourceAlignment,
            tightInkRectNormalized: profile.tightInkRectNormalized,
            isDisplayP3: profile.isDisplayP3,
            protectedBoxesNormalized: profile.protectedBoxesNormalized,
            measuredContainerMinX: profile.measuredContainerMinX,
            measuredContainerMaxX: profile.measuredContainerMaxX,
            isCleanUniformSurface: profile.isCleanUniformSurface,
            strokeInkConfidence: profile.strokeInkConfidence
        )
    }
    return Stage50PreparedCase(
        blocks: blocks,
        ocrMs: ocrMs,
        baselineSampleMs: baselineSampleMs,
        observationCount: ocr.observations.count,
        multiLineBlocks: rawBlocks.filter { $0.lineCount > 1 }.count,
        fallbackTranslations: fallbacks,
        recognizedSources: rawBlocks.map(\.sourceText)
    )
}

private func stage50LegacyRender(base: CGImage, blocks: [TranslatedTextBlock], scale: CGFloat) throws -> CGImage {
    let logicalRect = CGRect(x: 0, y: 0, width: CGFloat(base.width) / scale, height: CGFloat(base.height) / scale)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(
        data: nil, width: base.width, height: base.height, bitsPerComponent: 8, bytesPerRow: base.width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { throw CocoaError(.fileWriteUnknown) }
    context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
    context.scaleBy(x: scale, y: scale)
    let items = TranslationOverlayRenderer.layoutBlocks(blocks, in: logicalRect)
    for item in items {
        let radius = min(item.isFrosted ? 6 : 3, min(item.cardRect.width, item.cardRect.height) * 0.35)
        let path = CGPath(roundedRect: item.cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        if !item.isFrosted, item.startColor != item.endColor,
           let gradient = CGGradient(colorsSpace: space, colors: [item.startColor.cgColor, item.endColor.cgColor] as CFArray, locations: nil) {
            context.saveGState()
            for line in item.lineAppRects {
                context.addPath(CGPath(roundedRect: line, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
            }
            context.addPath(path)
            context.clip()
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: item.isHorizontalGradient ? item.cardRect.minX : item.cardRect.midX, y: item.isHorizontalGradient ? item.cardRect.midY : item.cardRect.maxY),
                end: CGPoint(x: item.isHorizontalGradient ? item.cardRect.maxX : item.cardRect.midX, y: item.isHorizontalGradient ? item.cardRect.midY : item.cardRect.minY),
                options: []
            )
            context.restoreGState()
        } else {
            context.setFillColor(item.startColor.withAlphaComponent(item.isFrosted ? 0.82 : 1).cgColor)
            for line in item.lineAppRects {
                context.addPath(CGPath(roundedRect: line, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                context.fillPath()
            }
            context.addPath(path)
            context.fillPath()
        }
    }
    for item in items {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: item.font,
            .foregroundColor: item.textColor,
            .kern: item.kern
        ]
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: item.block.translatedText, attributes: attributes))
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: item.textRect, transform: nil), nil)
        CTFrameDraw(frame, context)
    }
    guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
    return image
}

private func stage50ScorecardMetrics(
    scene: Stage50Scene,
    blocks: [TranslatedTextBlock],
    layouts: [RenderedTranslationBlock],
    original: CGImage,
    rendered: CGImage
) -> (
    outsideOCRCollateralPx: Int,
    protectedElementDamagePx: Int,
    iconDamagePx: Int,
    siblingGroupFontSpreadPt: Double,
    buttonPolarityCorrect: Int,
    buttonPolarityTotal: Int,
    unexpectedFrostedBlocks: Int,
    frostedBlocks: Int
) {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let srcRaster = stage50Raster(image: original, colorSpace: srgb),
          let outRaster = stage50Raster(image: rendered, colorSpace: srgb),
          srcRaster.width == outRaster.width,
          srcRaster.height == outRaster.height else {
        return (0, 0, 0, 0, 0, scene.expectedLightTextRects.count, 0, 0)
    }
    let width = srcRaster.width
    let height = srcRaster.height

    // Build union mask of all OCR block rects (+2px padding).
    // TranslatedTextBlock.normalizedRect is already top-down normalized [0,1].
    var insideOCR = [Bool](repeating: false, count: width * height)
    for block in blocks {
        let r = stage50PixelRect(block.normalizedRect, width: width, height: height, padding: 2)
        let minY = Int(r.minY)
        let maxY = min(height, Int(r.maxY))
        let minX = Int(r.minX)
        let maxX = min(width, Int(r.maxX))
        guard minY < maxY, minX < maxX else { continue }
        for y in minY..<maxY {
            let base = y * width
            for x in minX..<maxX {
                insideOCR[base + x] = true
            }
        }
    }

    var outsideOCRCollateralPx = 0
    var protectedElementDamagePx = 0
    var iconDamagePx = 0
    let masks = scene.masks
    let hasMasks = masks != nil && masks!.width == width && masks!.height == height
    for y in 0..<height {
        let rowOffset = y * srcRaster.bytesPerRow
        let base = y * width
        for x in 0..<width {
            let off = rowOffset + x * 4
            let dR = abs(Int(outRaster.bytes[off]) - Int(srcRaster.bytes[off]))
            let dG = abs(Int(outRaster.bytes[off + 1]) - Int(srcRaster.bytes[off + 1]))
            let dB = abs(Int(outRaster.bytes[off + 2]) - Int(srcRaster.bytes[off + 2]))
            let dA = abs(Int(outRaster.bytes[off + 3]) - Int(srcRaster.bytes[off + 3]))
            if max(max(dR, dG), max(dB, dA)) > 8 {
                let idx = base + x
                if !insideOCR[idx] {
                    outsideOCRCollateralPx += 1
                }
                if hasMasks {
                    if masks!.protectedMask[idx] {
                        protectedElementDamagePx += 1
                    }
                    if masks!.iconMask[idx] {
                        iconDamagePx += 1
                    }
                }
            }
        }
    }

    // Sibling group font spread across authored logical groups.
    var siblingSpread = 0.0
    for group in scene.siblingGroups {
        let groupSet = Set(group)
        let matchingSizes = layouts.compactMap { item -> CGFloat? in
            let trimmed = item.block.sourceText
                .drop(while: { $0 == "●" || $0 == "•" || $0 == "·" || $0.isWhitespace })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if groupSet.contains(item.block.sourceText) || groupSet.contains(trimmed) {
                return item.font.pointSize
            }
            return nil
        }
        if matchingSizes.count >= 2, let lo = matchingSizes.min(), let hi = matchingSizes.max() {
            siblingSpread = max(siblingSpread, Double(hi - lo))
        }
    }

    // Button polarity fidelity (case_01: light text expected on all 4 colored buttons).
    var polarityCorrect = 0
    let bgRaster = scene.backgroundOnlyImage.flatMap { stage50Raster(image: $0, colorSpace: srgb) }
    for rect in scene.expectedLightTextRects {
        let minX = max(0, Int(rect.minX) + 8)
        let maxX = min(width, Int(rect.maxX) - 8)
        let minY = max(0, Int(rect.minY) + 8)
        let maxY = min(height, Int(rect.maxY) - 8)
        guard minX < maxX, minY < maxY else { continue }
        let refX = (minX + maxX) / 2
        let refY = min(height - 1, minY + 12)
        let refColor = stage50Pixel(bgRaster ?? srcRaster, refX, refY)
        var strokeLumas: [Double] = []
        for y in minY..<maxY {
            let rowOffset = y * outRaster.bytesPerRow
            for x in minX..<maxX {
                let off = rowOffset + x * 4
                let r = Double(outRaster.bytes[off]) / 255.0
                let g = Double(outRaster.bytes[off + 1]) / 255.0
                let b = Double(outRaster.bytes[off + 2]) / 255.0
                let diff = max(abs(r - refColor.0), max(abs(g - refColor.1), abs(b - refColor.2)))
                if diff > 20.0 / 255.0 {
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    strokeLumas.append(luma)
                }
            }
        }
        if !strokeLumas.isEmpty {
            let meanLuma = strokeLumas.reduce(0, +) / Double(strokeLumas.count)
            if meanLuma > 0.65 {
                polarityCorrect += 1
            }
        }
    }

    let frostedBlocks = layouts.filter { $0.isFrosted || $0.block.isComplexBackground }.count
    let unexpectedFrosted = scene.expectCleanBackground ? frostedBlocks : 0
    return (
        outsideOCRCollateralPx,
        protectedElementDamagePx,
        iconDamagePx,
        siblingSpread,
        polarityCorrect,
        scene.expectedLightTextRects.count,
        unexpectedFrosted,
        frostedBlocks
    )
}

private func stage50RunVisualCase(
    scene: Stage50Scene,
    outputDirectory: URL,
    log: Stage50Log
) async -> TranslationScorecardCaseResult? {
    do {
        let prepared = try await stage50Prepare(scene: scene)
        guard !prepared.blocks.isEmpty else {
            log.write("A case=\(scene.name) ERROR=no_ocr_blocks observations=\(prepared.observationCount)")
            return nil
        }
        log.write("A OCR case=\(scene.name) authored_text_items=\(scene.authoredTextItems) observations=\(prepared.observationCount) blocks=\(prepared.blocks.count) multiline_blocks=\(prepared.multiLineBlocks) translation_fallbacks=\(prepared.fallbackTranslations) ocr_ms=\(prepared.ocrMs) sources=\(prepared.recognizedSources)")
        TranslationOverlayRenderer.clearLayoutCache()
        let baselineStart = ContinuousClock.now
        let baseline = try stage50LegacyRender(base: scene.image, blocks: prepared.blocks, scale: 2.0)
        let baselineMs = stage50Milliseconds(since: baselineStart)

        TranslationOverlayRenderer.clearLayoutCache()
        let samplingMs = prepared.baselineSampleMs
        let patchStart = ContinuousClock.now
        TranslationOverlayRenderer.prewarmSurfacePatches(image: scene.image, blocks: prepared.blocks, scale: 2.0)
        let patchMs = stage50Milliseconds(since: patchStart)
        let layoutStart = ContinuousClock.now
        let layouts = TranslationOverlayRenderer.layoutBlocks(
            prepared.blocks,
            in: CGRect(x: 0, y: 0, width: scene.image.width / 2, height: scene.image.height / 2)
        )
        let layoutMs = stage50Milliseconds(since: layoutStart)
        let compositeStart = ContinuousClock.now
        let prototype = try TranslationOverlayRenderer.renderCompositeImage(base: scene.image, blocks: prepared.blocks, scale: 2.0)
        let compositeMs = stage50Milliseconds(since: compositeStart)
        let renderMs = samplingMs + layoutMs + patchMs + compositeMs
        let retainedBytes = TranslationOverlayRenderer.surfacePatchCacheRetainedBytes(for: prepared.blocks)
        let complexCount = prepared.blocks.filter(\.isComplexBackground).count
        let fontSizes = layouts.map { $0.font.pointSize }
        var columnGroupFontSpread: CGFloat = 0
        var rowBaselineSpread: CGFloat = 0
        for first in layouts.indices {
            for second in layouts.indices.dropFirst(first + 1) {
                let a = layouts[first]
                let b = layouts[second]
                if abs(a.block.columnNormalizedMinX - b.block.columnNormalizedMinX) < 0.04,
                   abs(a.block.columnNormalizedMaxX - b.block.columnNormalizedMaxX) < 0.04 {
                    columnGroupFontSpread = max(columnGroupFontSpread, abs(a.font.pointSize - b.font.pointSize))
                }
                if abs(a.cardRect.maxY - b.cardRect.maxY) < 5 {
                    rowBaselineSpread = max(rowBaselineSpread, abs(a.textRect.maxY - b.textRect.maxY))
                }
            }
        }
        let truncationCount = layouts.filter(\.needsTailTruncation).count

        let exportStart = ContinuousClock.now
        let prototypeURL = outputDirectory.appendingPathComponent("\(scene.name)_proto.png")
        let prototypeColorOK = try stage50ExportPNG(prototype, to: prototypeURL)
        guard let triptych = stage50Triptych(original: scene.image, baseline: baseline, prototype: prototype) else {
            log.write("A case=\(scene.name) ERROR=triptych_creation_failed")
            return nil
        }
        let triptychURL = outputDirectory.appendingPathComponent("\(scene.name).png")
        let triptychColorOK = try stage50ExportPNG(triptych, to: triptychURL)
        let exportMs = stage50Milliseconds(since: exportStart)
        let p3Required = scene.image.colorSpace?.name == CGColorSpace.displayP3
        let p3OK = !p3Required || (prototype.colorSpace?.name == CGColorSpace.displayP3 && prototypeColorOK && triptychColorOK && triptych.colorSpace?.name == CGColorSpace.displayP3)
        let metrics = stage50Metrics(blocks: prepared.blocks, original: scene.image, baseline: baseline, prototype: prototype)
        let scorecard = stage50ScorecardMetrics(
            scene: scene,
            blocks: prepared.blocks,
            layouts: layouts,
            original: scene.image,
            rendered: prototype
        )
        log.write("A METRIC engine=stage51_production case=\(scene.name) source=\(scene.isReal ? "real" : "synthetic") pixels=\(scene.image.width)x\(scene.image.height) blocks=\(prepared.blocks.count) baseline_sample_ms=\(prepared.baselineSampleMs) baseline_render_ms=\(baselineMs) sampling_ms=\(samplingMs) patch_build_ms=\(patchMs) layout_ms=\(layoutMs) composite_ms=\(compositeMs) render_total_ms=\(renderMs) composite_export_ms=\(exportMs) background_samples=\(metrics?.sampleCount ?? 0) baseline_bg_max_channel_mean=\(metrics?.baselineDeltaMean ?? -1) baseline_bg_max_channel_peak=\(metrics?.baselineDeltaMax ?? -1) proto_bg_max_channel_mean=\(metrics?.prototypeDeltaMean ?? -1) proto_bg_max_channel_peak=\(metrics?.prototypeDeltaMax ?? -1) original_edge_gradient=\(metrics?.originalGradient ?? -1) baseline_edge_gradient=\(metrics?.baselineGradient ?? -1) proto_edge_gradient=\(metrics?.prototypeGradient ?? -1) complex_blocks=\(complexCount) retained_patch_bytes=\(retainedBytes) font_min=\(fontSizes.min() ?? 0) font_max=\(fontSizes.max() ?? 0) column_group_font_spread=\(columnGroupFontSpread) row_baseline_spread=\(rowBaselineSpread) truncated=\(truncationCount) p3_required=\(p3Required) p3_verified=\(p3OK) proto_png=\(prototypeURL.path) triptych=\(triptychURL.path)")
        log.write("A SCORECARD case=\(scene.name) authored=\(scene.authoredTextItems) blocks=\(prepared.blocks.count) outside_ocr_collateral_px=\(scorecard.outsideOCRCollateralPx) protected_damage_px=\(scorecard.protectedElementDamagePx) icon_damage_px=\(scorecard.iconDamagePx) sibling_font_spread_pt=\(scorecard.siblingGroupFontSpreadPt) polarity=\(scorecard.buttonPolarityCorrect)/\(scorecard.buttonPolarityTotal) unexpected_frosted=\(scorecard.unexpectedFrostedBlocks) frosted=\(scorecard.frostedBlocks)")
        return TranslationScorecardCaseResult(
            name: scene.name,
            isReal: scene.isReal,
            width: scene.image.width,
            height: scene.image.height,
            authoredItems: scene.authoredTextItems,
            observationCount: prepared.observationCount,
            renderedBlocks: prepared.blocks.count,
            outsideOCRCollateralPx: scorecard.outsideOCRCollateralPx,
            protectedElementDamagePx: scorecard.protectedElementDamagePx,
            iconDamagePx: scorecard.iconDamagePx,
            siblingGroupFontSpreadPt: scorecard.siblingGroupFontSpreadPt,
            buttonPolarityCorrect: scorecard.buttonPolarityCorrect,
            buttonPolarityTotal: scorecard.buttonPolarityTotal,
            unexpectedFrostedBlocks: scorecard.unexpectedFrostedBlocks,
            frostedBlocks: scorecard.frostedBlocks,
            truncatedBlocks: truncationCount,
            p3Required: p3Required,
            p3Verified: p3OK,
            ocrMs: prepared.ocrMs,
            samplingMs: samplingMs,
            patchBuildMs: patchMs,
            layoutMs: layoutMs,
            compositeMs: compositeMs,
            renderTotalMs: renderMs,
            retainedPatchBytes: retainedBytes,
            protoPNGPath: prototypeURL.path,
            triptychPNGPath: triptychURL.path
        )
    } catch {
        log.write("A case=\(scene.name) ERROR=\(error)")
        return nil
    }
}

private func stage50Run4KMemoryProbe(outputDirectory: URL, log: Stage50Log) async -> Translation4K96Metrics? {
    guard let context = stage50Context(width: 3840, height: 2160), let space = context.colorSpace else { return nil }
    context.setFillColor(stage50Color(space, 0.94, 0.95, 0.98))
    context.fill(CGRect(x: 0, y: 0, width: 3840, height: 2160))
    for index in 0..<96 {
        let column = index % 8
        let row = index / 8
        if index % 12 == 0 {
            for dot in 0..<8 {
                context.setFillColor(stage50Color(space, CGFloat(dot + 1) / 8, 0.35, 0.7))
                context.fillEllipse(in: CGRect(x: 30 + column * 475 + dot * 38, y: 2160 - (70 + row * 170) - 55, width: 55, height: 55))
            }
        }
        stage50DrawText(context, "Settings \(index)", x: CGFloat(45 + column * 475), y: CGFloat(2160 - (80 + row * 170) - 34), size: 28, color: stage50Color(space, 0.05, 0.06, 0.08))
    }
    guard let base = context.makeImage() else { return nil }
    TranslationOverlayRenderer.clearLayoutCache()
    let rects = (0..<96).map {
        CGRect(x: 0.012 + Double($0 % 8) * 0.123, y: 0.037 + Double($0 / 8) * 0.078, width: 0.095, height: 0.032)
    }
    let samplingStart = ContinuousClock.now
    let profiles = await TranslationOverlayRenderer.sampleBlockSurfaceProfiles(image: base, rects: rects)
    let samplingMs = stage50Milliseconds(since: samplingStart)
    let blocks = rects.indices.map { index -> TranslatedTextBlock in
        let rect = rects[index], profile = profiles[index]
        return TranslatedTextBlock(
            sourceText: "Settings \(index)", translatedText: "设置选项 \(index)", normalizedRect: rect, lineCount: 1,
            backgroundRed: profile.startR, backgroundGreen: profile.startG, backgroundBlue: profile.startB,
            gradientEndRed: profile.endR, gradientEndGreen: profile.endG, gradientEndBlue: profile.endB,
            gradientIsHorizontal: profile.isHorizontal, isDarkBackground: profile.isDark, isComplexBackground: profile.isComplex,
            columnNormalizedMinX: rect.minX, columnNormalizedMaxX: min(1, rect.maxX + 0.015),
            freeLeftNormalized: profile.freeLeftNormalized, freeRightNormalized: profile.freeRightNormalized,
            freeBottomNormalized: profile.freeBottomNormalized, hasMeasuredFreeSpace: profile.hasMeasuredFreeSpace,
            bottomBlockedByPixelBorder: profile.bottomBlockedByPixelBorder,
            foregroundRed: profile.fgR, foregroundGreen: profile.fgG, foregroundBlue: profile.fgB,
            isBoldSource: profile.isBoldSource, sourceAlignment: profile.sourceAlignment,
            tightInkRectNormalized: profile.tightInkRectNormalized, isDisplayP3: profile.isDisplayP3,
            protectedBoxesNormalized: profile.protectedBoxesNormalized,
            measuredContainerMinX: profile.measuredContainerMinX,
            measuredContainerMaxX: profile.measuredContainerMaxX,
            isCleanUniformSurface: profile.isCleanUniformSurface,
            strokeInkConfidence: profile.strokeInkConfidence
        )
    }
    let patchStart = ContinuousClock.now
    TranslationOverlayRenderer.prewarmSurfacePatches(image: base, blocks: blocks, scale: 2.0)
    let patchMs = stage50Milliseconds(since: patchStart)
    let layoutStart = ContinuousClock.now
    _ = TranslationOverlayRenderer.layoutBlocks(blocks, in: CGRect(x: 0, y: 0, width: 1920, height: 1080))
    let layoutMs = stage50Milliseconds(since: layoutStart)
    do {
        let compositeStart = ContinuousClock.now
        let output = try TranslationOverlayRenderer.renderCompositeImage(base: base, blocks: blocks, scale: 2.0)
        let compositeMs = stage50Milliseconds(since: compositeStart)
        let renderTotalMs = samplingMs + patchMs + layoutMs + compositeMs
        let retained = TranslationOverlayRenderer.surfacePatchCacheRetainedBytes(for: blocks)
        let complex = blocks.filter(\.isComplexBackground).count
        let url = outputDirectory.appendingPathComponent("estimate_4k_96_proto.png")
        let colorOK = try stage50ExportPNG(output, to: url)
        log.write("A 4K96 engine=stage51_production fixture=authored_no_ocr blocks=96 complex_patches=\(complex) retained_patch_bytes=\(retained) retained_patch_MB=\(Double(retained) / 1_000_000) retained_patch_MiB=\(Double(retained) / 1_048_576) sampling_ms=\(samplingMs) patch_build_ms=\(patchMs) layout_ms=\(layoutMs) composite_ms=\(compositeMs) patch_plus_composite_ms=\(patchMs + compositeMs) render_total_ms=\(renderTotalMs) p3_verified=\(colorOK) output=\(url.path) memory_basis=half_resolution_RGBA8_masked_CGImage_excludes_layout_objects")
        return Translation4K96Metrics(
            blocks: 96,
            complexPatches: complex,
            retainedPatchBytes: retained,
            samplingMs: samplingMs,
            patchBuildMs: patchMs,
            layoutMs: layoutMs,
            compositeMs: compositeMs,
            renderTotalMs: renderTotalMs,
            p3Verified: colorOK,
            outputPath: url.path
        )
    } catch {
        log.write("A 4K96 ERROR=\(error)")
        return nil
    }
}

private actor Stage50ArrivalRecorder {
    let start: ContinuousClock.Instant
    var arrivals: [(id: String, ms: Double)] = []

    init(start: ContinuousClock.Instant) {
        self.start = start
    }

    func record(id: String) {
        arrivals.append((id, stage50Milliseconds(since: start)))
    }

    func snapshot() -> [(id: String, ms: Double)] {
        arrivals
    }
}

private nonisolated func stage50ConsumeStream(
    session: TranslationSession,
    requests: [TranslationSession.Request],
    recorder: Stage50ArrivalRecorder
) async throws {
    for try await response in session.translate(batch: requests) {
        await recorder.record(id: response.clientIdentifier ?? "<none>")
    }
}

private nonisolated func stage50Requests() -> [TranslationSession.Request] {
    (0..<96).map { index in
        let text = "Open Settings panel \(index) and inspect CaptureStore.swift"
        switch TranslationTerminology.prepareTranslationSource(text, targetIsChinese: true) {
        case .attributed(let source):
            return TranslationSession.Request(sourceText: source.attributedText, clientIdentifier: String(index))
        case .plain, .skip:
            return TranslationSession.Request(sourceText: text, clientIdentifier: String(index))
        }
    }
}

private nonisolated func stage50ConsumeRange(
    session: TranslationSession,
    range: Range<Int>,
    recorder: Stage50ArrivalRecorder
) async throws {
    let requests = Array(stage50Requests()[range])
    try await stage50ConsumeStream(session: session, requests: requests, recorder: recorder)
}

private nonisolated func stage50Session() -> TranslationSession {
    TranslationSession(
        installedSource: Locale.Language(identifier: "en-US"),
        target: Locale.Language(identifier: "zh-Hans"),
        preferredStrategy: .highFidelity
    )
}

private nonisolated func stage50ArrivalSummary(
    _ arrivals: [(id: String, ms: Double)]
) -> (timings: [Int: Double], clientTimings: [Int: Double], firstScreen: Double, total: Double, span: Double) {
    let ranks = [1, 12, 48, 96]
    var timings: [Int: Double] = [:]
    for rank in ranks where arrivals.count >= rank {
        timings[rank] = arrivals[rank - 1].ms
    }
    var clientTimings: [Int: Double] = [:]
    for id in [0, 11, 47, 95] {
        clientTimings[id + 1] = arrivals.first(where: { $0.id == String(id) })?.ms
    }
    let firstScreen = arrivals.filter { Int($0.id).map({ $0 < 12 }) == true }.map(\.ms).max() ?? -1
    let total = arrivals.map(\.ms).max() ?? -1
    let span = (timings[96] ?? -1) - (timings[1] ?? -1)
    return (timings, clientTimings, firstScreen, total, span)
}

private nonisolated func stage50LogArrivals(
    method: String,
    round: Int,
    baselineMs: Double,
    arrivals: [(id: String, ms: Double)],
    log: Stage50Log
) async -> TranslationStreamingMetrics {
    let summary = stage50ArrivalSummary(arrivals)
    let t1 = summary.timings[1] ?? -1
    let t12 = summary.timings[12] ?? -1
    let t48 = summary.timings[48] ?? -1
    let t96 = summary.timings[96] ?? -1
    let speedup = baselineMs > 0 && summary.firstScreen >= 0 ? (baselineMs - summary.firstScreen) / baselineMs : -1
    let arrivalSpeedup = baselineMs > 0 && t12 >= 0 ? (baselineMs - t12) / baselineMs : -1
    let state = round == 1 ? "cold" : "warm"
    await log.write("B RESULT round=\(round) state=\(state) method=\(method) baseline_ms=\(baselineMs) arrival_t1_ms=\(t1) arrival_t12_ms=\(t12) arrival_t48_ms=\(t48) arrival_t96_ms=\(t96) client_id0_ms=\(summary.clientTimings[1] ?? -1) client_id11_ms=\(summary.clientTimings[12] ?? -1) client_id47_ms=\(summary.clientTimings[48] ?? -1) client_id95_ms=\(summary.clientTimings[96] ?? -1) first_screen_12_complete_ms=\(summary.firstScreen) total_ms=\(summary.total) span_t96_minus_t1_ms=\(summary.span) first12_speedup_vs_baseline=\(speedup) arrival12_speedup_vs_baseline=\(arrivalSpeedup) responses=\(arrivals.count)")
    await log.write("B ORDER round=\(round) method=\(method) arrivals=\(arrivals)")
    return TranslationStreamingMetrics(
        round: round,
        state: state,
        method: method,
        baselineMs: baselineMs,
        arrivalT1Ms: t1,
        arrivalT12Ms: t12,
        arrivalT48Ms: t48,
        arrivalT96Ms: t96,
        firstScreen12CompleteMs: summary.firstScreen,
        totalMs: summary.total,
        responses: arrivals.count
    )
}

private nonisolated func stage50RunStreaming(log: Stage50Log) async -> [TranslationStreamingMetrics] {
    var collected: [TranslationStreamingMetrics] = []
    let source = Locale.Language(identifier: "en-US")
    let target = Locale.Language(identifier: "zh-Hans")
    let availability = await LanguageAvailability(preferredStrategy: .highFidelity).status(from: source, to: target)
    let defaultAvailability = await LanguageAvailability().status(from: source, to: target)
    let lowLatencyAvailability = await LanguageAvailability(preferredStrategy: .lowLatency).status(from: source, to: target)
    await log.write("B availability_en_zh_default=\(defaultAvailability) availability_en_zh_lowLatency=\(lowLatencyAvailability)")
    await log.write("B availability_en_zh_highFidelity=\(availability) corpus=Stage3_96_same_source_strings strategy=highFidelity business_cache=cleared_each_round system_cache=no_public_clear_API new_session_per_method=true round1=process_cold_no_translation_warmup rounds2_3=system_warm")
    guard availability == .installed else {
        await log.write("B SKIPPED=language_pack_not_installed")
        return collected
    }
    let requests = stage50Requests()
    for round in 1...3 {
        TranslationService.clearCache()
        do {
            let baselineStart = ContinuousClock.now
            let baselineSession = stage50Session()
            let baselineResponses = try await baselineSession.translations(from: requests)
            let baselineMs = stage50Milliseconds(since: baselineStart)
            await log.write("B BASELINE round=\(round) state=\(round == 1 ? "cold" : "warm") method=translations_from_96 total_ms=\(baselineMs) responses=\(baselineResponses.count)")

            let streamRecorder = Stage50ArrivalRecorder(start: .now)
            try await stage50ConsumeStream(session: stage50Session(), requests: requests, recorder: streamRecorder)
            collected.append(await stage50LogArrivals(method: "native_translate_batch", round: round, baselineMs: baselineMs, arrivals: await streamRecorder.snapshot(), log: log))

            let serialRecorder = Stage50ArrivalRecorder(start: .now)
            let serialSession = stage50Session()
            try await stage50ConsumeStream(session: serialSession, requests: Array(requests.prefix(12)), recorder: serialRecorder)
            try await stage50ConsumeStream(session: serialSession, requests: Array(requests.suffix(84)), recorder: serialRecorder)
            collected.append(await stage50LogArrivals(method: "client_serial_12_plus_84", round: round, baselineMs: baselineMs, arrivals: await serialRecorder.snapshot(), log: log))

            let concurrentRecorder = Stage50ArrivalRecorder(start: .now)
            let concurrentSession = stage50Session()
            async let high = stage50ConsumeRange(session: concurrentSession, range: 0..<12, recorder: concurrentRecorder)
            async let low = stage50ConsumeRange(session: concurrentSession, range: 12..<96, recorder: concurrentRecorder)
            _ = try await (high, low)
            collected.append(await stage50LogArrivals(method: "client_concurrent_12_plus_84", round: round, baselineMs: baselineMs, arrivals: await concurrentRecorder.snapshot(), log: log))
        } catch {
            await log.write("B round=\(round) ERROR=\(error)")
        }
    }
    return collected
}

private func stage50RealScenes(inputDirectory: URL) -> [Stage50Scene] {
    guard let urls = try? FileManager.default.contentsOfDirectory(
        at: inputDirectory,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
    ) else { return [] }
    return urls.filter { $0.pathExtension.lowercased() == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let name = "real_" + url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        return Stage50Scene(
            name: name,
            image: image,
            backgroundOnlyImage: nil,
            masks: nil,
            authoredTextItems: 0,
            siblingGroups: [],
            expectedLightTextRects: [],
            translations: [:],
            isReal: true,
            expectCleanBackground: false
        )
    }
}

@MainActor
func runTranslationScorecard(
    includeStreaming: Bool,
    includeRealInputs: Bool = false,
    outputDirectory: URL
) async -> TranslationScorecardSummary {
    let inputDirectory = outputDirectory.appendingPathComponent("inputs", isDirectory: true)
    let log = Stage50Log()
    try? FileManager.default.createDirectory(at: inputDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    log.write("Stage50 probe macOS=\(ProcessInfo.processInfo.operatingSystemVersionString) model=Mac17,3 output=\(outputDirectory.path)")

    let streamingMetrics = includeStreaming ? await stage50RunStreaming(log: log) : []
    var scenes = stage50SyntheticScenes()
    if includeRealInputs {
        scenes += stage50RealScenes(inputDirectory: inputDirectory)
    }
    var results: [TranslationScorecardCaseResult] = []
    for (offset, scene) in scenes.enumerated() {
        let prefix = scene.isReal ? "real_\(String(format: "%02d", offset - 7))" : "case_\(String(format: "%02d", offset + 1))"
        let renamed = Stage50Scene(
            name: "\(prefix)_\(scene.name)",
            image: scene.image,
            backgroundOnlyImage: scene.backgroundOnlyImage,
            masks: scene.masks,
            authoredTextItems: scene.authoredTextItems,
            siblingGroups: scene.siblingGroups,
            expectedLightTextRects: scene.expectedLightTextRects,
            translations: scene.translations,
            isReal: scene.isReal,
            expectCleanBackground: scene.expectCleanBackground
        )
        if let result = await stage50RunVisualCase(scene: renamed, outputDirectory: outputDirectory, log: log) {
            results.append(result)
        }
    }
    let benchmark4K96 = await stage50Run4KMemoryProbe(outputDirectory: outputDirectory, log: log)
    let logURL = outputDirectory.appendingPathComponent("Stage50VisualProbe.log")
    do {
        try log.lines.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8)
        print("Stage50 probe log=\(logURL.path)")
    } catch {
        print("Stage50 probe log write ERROR=\(error)")
    }

    let case01 = results.first { $0.name.contains("display_p3_saturation") }
    let case02 = results.first { $0.name.contains("dark_ide") }
    return TranslationScorecardSummary(
        cases: results,
        totalOutsideOCRCollateralPx: results.reduce(0) { $0 + $1.outsideOCRCollateralPx },
        totalProtectedElementDamagePx: results.reduce(0) { $0 + $1.protectedElementDamagePx },
        totalIconDamagePx: results.reduce(0) { $0 + $1.iconDamagePx },
        totalUnexpectedFrostedBlocks: results.reduce(0) { $0 + $1.unexpectedFrostedBlocks },
        case02AuthoredItems: case02?.authoredItems ?? 0,
        case02RenderedBlocks: case02?.renderedBlocks ?? 0,
        case01PolarityCorrect: case01?.buttonPolarityCorrect ?? 0,
        case01PolarityTotal: case01?.buttonPolarityTotal ?? 0,
        benchmark4K96: benchmark4K96,
        streaming: streamingMetrics
    )
}

@MainActor
func runStage50VisualProbe() async {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let outputDirectory = root.appendingPathComponent("Build/Stage50VisualProbe", isDirectory: true)
    _ = await runTranslationScorecard(includeStreaming: true, includeRealInputs: true, outputDirectory: outputDirectory)
    NSApp.terminate(nil)
}
