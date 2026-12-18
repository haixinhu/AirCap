import Accelerate
import AppKit
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import OutputAndCloudKit
@preconcurrency import Translation
import TranslationKit
import UniformTypeIdentifiers
import VisionIntelKit

private struct Stage50Scene {
    let name: String
    let image: CGImage
    let authoredTextItems: Int
    let translations: [String: String]
    let isReal: Bool
}

private struct Stage50Raster {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let bytes: [UInt8]
    let colorSpace: CGColorSpace
}

private struct Stage50Surface {
    let red: Double
    let green: Double
    let blue: Double
    let isComplex: Bool

    var isDark: Bool {
        (red * 0.2126 + green * 0.7152 + blue * 0.0722) < 0.46
    }
}

private struct Stage50Patch {
    let image: CGImage?
    let drawRect: CGRect
    let retainedBytes: Int
    let fullRGBABytes: Int
    let radius: Int
}

private struct Stage50Layout {
    let block: TranslatedTextBlock
    let surface: Stage50Surface
    let eraseRect: CGRect
    let cardRect: CGRect
    var textRect: CGRect
    var font: NSFont
    var patch: Stage50Patch?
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

private func stage50SceneImage(
    name: String,
    width: Int = 1440,
    height: Int = 960,
    authoredTextItems: Int,
    translations: [String: String],
    painter: (CGContext, CGColorSpace) -> Void
) -> Stage50Scene? {
    guard let context = stage50Context(width: width, height: height) else { return nil }
    painter(context, context.colorSpace ?? CGColorSpaceCreateDeviceRGB())
    guard let image = context.makeImage() else { return nil }
    return Stage50Scene(
        name: name,
        image: image,
        authoredTextItems: authoredTextItems,
        translations: translations,
        isReal: false
    )
}

private func stage50SyntheticScenes() -> [Stage50Scene] {
    var scenes: [Stage50Scene] = []
    let light = CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1)
    let ink = CGColor(srgbRed: 0.06, green: 0.07, blue: 0.09, alpha: 1)

    if let scene = stage50SceneImage(
        name: "display_p3_saturation",
        authoredTextItems: 4,
        translations: ["Create Project": "创建项目", "Upgrade Now": "立即升级", "Cancel": "取消", "Save": "保存"],
        painter: { context, space in
        context.setFillColor(stage50Color(space, 0.96, 0.97, 1))
        context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        let colors = [
            stage50Color(space, 1.0, 0.05, 0.2),
            stage50Color(space, 0.0, 0.95, 0.35),
            stage50Color(space, 0.05, 0.25, 1.0),
            stage50Color(space, 1.0, 0.72, 0.0)
        ]
        let labels = ["Create Project", "Upgrade Now", "Cancel", "Save"]
        for index in 0..<4 {
            let rect = CGRect(x: 90 + (index % 2) * 650, y: 560 - (index / 2) * 310, width: 570, height: 210)
            context.setFillColor(colors[index])
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 42, cornerHeight: 42, transform: nil))
            context.fillPath()
            stage50DrawText(context, labels[index], x: rect.minX + 55, y: rect.midY - 18, size: 42, color: light, bold: true)
        }
    }) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "dark_ide",
        authoredTextItems: 6,
        translations: [
            "Open Terminal": "打开终端", "Run swift test": "运行 Swift 测试",
            "Run swift test Build succeeded Git status Inspector Debug navigator": "运行 Swift 测试\n构建成功\nGit 状态\n检查器\n调试导航器",
            "Build succeeded": "构建成功", "Git status": "Git 状态",
            "Inspector": "检查器", "Debug navigator": "调试导航器"
        ],
        painter: { context, space in
        context.setFillColor(stage50Color(space, 0.055, 0.065, 0.085))
        context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        context.setFillColor(stage50Color(space, 0.085, 0.10, 0.13))
        context.fill(CGRect(x: 48, y: 90, width: 1344, height: 780))
        let labels = ["Open Terminal", "Run swift test", "Build succeeded", "Git status", "Inspector", "Debug navigator"]
        for (index, label) in labels.enumerated() {
            stage50DrawText(context, label, x: 105, y: 770 - CGFloat(index) * 112, size: 34, color: stage50Color(space, 0.89, 0.93, 0.98))
        }
    }) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "window_shadow_alpha",
        authoredTextItems: 3,
        translations: ["Privacy & Security": "隐私与安全性", "Continue": "继续", "Not Now": "暂不"],
        painter: { context, space in
        context.clear(CGRect(x: 0, y: 0, width: 1440, height: 960))
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -24), blur: 38, color: stage50Color(space, 0.05, 0.06, 0.08, 0.28))
        context.setFillColor(stage50Color(space, 0.94, 0.95, 0.98))
        let window = CGRect(x: 170, y: 150, width: 1100, height: 680)
        context.addPath(CGPath(roundedRect: window, cornerWidth: 34, cornerHeight: 34, transform: nil))
        context.fillPath()
        context.restoreGState()
        stage50DrawText(context, "Privacy & Security", x: 275, y: 635, size: 43, color: ink, bold: true)
        stage50DrawText(context, "Continue", x: 315, y: 370, size: 34, color: ink)
        stage50DrawText(context, "Not Now", x: 810, y: 370, size: 34, color: ink)
    }) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "hairline_table",
        authoredTextItems: 8,
        translations: [
            "Name": "名称", "Kind": "种类", "Size": "大小", "Modified": "修改时间",
            "Document": "文稿", "Image": "图像", "24 MB": "24 MB", "Today": "今天"
        ],
        painter: { context, space in
        context.setFillColor(stage50Color(space, 0.97, 0.975, 0.985))
        context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        context.setStrokeColor(stage50Color(space, 0.12, 0.15, 0.2))
        context.setLineWidth(1)
        for y in [180, 340, 500, 660, 820] {
            context.stroke(CGRect(x: 55, y: CGFloat(y), width: 1330, height: 1))
        }
        for x in [55, 390, 760, 1040, 1385] {
            context.stroke(CGRect(x: CGFloat(x), y: 180, width: 1, height: 640))
        }
        let labels = ["Name", "Kind", "Size", "Modified", "Document", "Image", "24 MB", "Today"]
        let positions = [(90, 720), (430, 720), (800, 720), (1080, 720), (90, 560), (430, 560), (800, 560), (1080, 560)]
        for (label, position) in zip(labels, positions) {
            stage50DrawText(context, label, x: CGFloat(position.0), y: CGFloat(position.1), size: 31, color: ink)
        }
    }) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "icon_labels",
        authoredTextItems: 4,
        translations: ["Favorites": "收藏", "Downloads": "下载", "Documents": "文稿", "Applications": "应用程序"],
        painter: { context, space in
        context.setFillColor(stage50Color(space, 0.94, 0.95, 0.98))
        context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        let labels = ["Favorites", "Downloads", "Documents", "Applications"]
        let colors = [
            stage50Color(space, 1.0, 0.1, 0.25), stage50Color(space, 0.05, 0.4, 1.0),
            stage50Color(space, 0.05, 0.85, 0.35), stage50Color(space, 0.95, 0.6, 0.05)
        ]
        for (index, label) in labels.enumerated() {
            let y = CGFloat(740 - index * 180)
            context.setFillColor(colors[index])
            context.fillEllipse(in: CGRect(x: 100, y: y - 8, width: 68, height: 68))
            stage50DrawText(context, label, x: 205, y: y + 5, size: 38, color: ink)
        }
    }) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "complex_poster_blur",
        authoredTextItems: 3,
        translations: [
            "Design without limits": "无拘无束的设计",
            "Design withoutlimits": "无拘无束的设计",
            "Create something extraordinary": "创造非凡作品",
            "Summer 2027": "2027 夏季"
        ],
        painter: { context, space in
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
        stage50DrawText(context, "Design without limits", x: 125, y: 680, size: 52, color: light, bold: true)
        stage50DrawText(context, "Create something extraordinary", x: 125, y: 475, size: 40, color: light)
        stage50DrawText(context, "Summer 2027", x: 125, y: 285, size: 34, color: light)
    }) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "zh_en_expansion",
        authoredTextItems: 3,
        translations: [
            "隐私保护": "Privacy protection",
            "我们只在你的设备上处理截图内容，不会上传个人数据。": "We process screenshots only on your device and never upload personal data.",
            "你可以随时更改这些设置。": "You can change these settings at any time."
        ],
        painter: { context, space in
        context.setFillColor(stage50Color(space, 0.95, 0.96, 0.98))
        context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        stage50DrawText(context, "隐私保护", x: 100, y: 760, size: 42, color: ink, bold: true)
        stage50DrawText(context, "我们只在你的设备上处理截图内容，不会上传个人数据。", x: 100, y: 595, size: 31, color: ink)
        stage50DrawText(context, "你可以随时更改这些设置。", x: 100, y: 430, size: 31, color: ink)
    }) { scenes.append(scene) }

    if let scene = stage50SceneImage(
        name: "multi_column_settings",
        authoredTextItems: 12,
        translations: [
            "通用": "General", "显示器": "Displays", "网络": "Network", "声音": "Sound",
            "隐私": "Privacy", "安全性": "Security", "通知": "Notifications", "专注模式": "Focus",
            "控制中心": "Control Center", "桌面": "Desktop", "程序坞": "Dock", "屏幕使用时间": "Screen Time"
        ],
        painter: { context, space in
        context.setFillColor(stage50Color(space, 0.94, 0.95, 0.98))
        context.fill(CGRect(x: 0, y: 0, width: 1440, height: 960))
        let labels = ["通用", "显示器", "网络", "声音", "隐私", "安全性", "通知", "专注模式", "控制中心", "桌面", "程序坞", "屏幕使用时间"]
        for (index, label) in labels.enumerated() {
            let column = index / 4
            let row = index % 4
            let x = CGFloat(80 + column * 460)
            let y = CGFloat(750 - row * 185)
            context.setFillColor(stage50Color(space, 0.89, 0.90, 0.93))
            context.addPath(CGPath(roundedRect: CGRect(x: x - 20, y: y - 32, width: 400, height: 112), cornerWidth: 20, cornerHeight: 20, transform: nil))
            context.fillPath()
            stage50DrawText(context, label, x: x + 18, y: y + 4, size: 34, color: ink)
        }
    }) { scenes.append(scene) }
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

private func stage50SampleSurface(raster: Stage50Raster, normalizedRect: CGRect) -> Stage50Surface {
    let rect = stage50PixelRect(normalizedRect, width: raster.width, height: raster.height, padding: 5)
    var samples: [(Double, Double, Double)] = []
    let columns = max(2, Int(rect.width) / 8)
    let rows = max(2, Int(rect.height) / 8)
    for index in 0...columns {
        let x = Int(rect.minX) + Int(rect.width) * index / columns
        for y in [Int(rect.minY), Int(rect.maxY)] {
            let pixel = stage50Pixel(raster, x, y)
            if pixel.3 >= 0.92 { samples.append((pixel.0, pixel.1, pixel.2)) }
        }
    }
    for index in 0...rows {
        let y = Int(rect.minY) + Int(rect.height) * index / rows
        for x in [Int(rect.minX), Int(rect.maxX)] {
            let pixel = stage50Pixel(raster, x, y)
            if pixel.3 >= 0.92 { samples.append((pixel.0, pixel.1, pixel.2)) }
        }
    }
    if samples.isEmpty {
        let pixel = stage50Pixel(raster, Int(rect.midX), Int(rect.midY))
        return Stage50Surface(red: pixel.0, green: pixel.1, blue: pixel.2, isComplex: true)
    }
    func median(_ values: [Double]) -> Double {
        values.sorted()[values.count / 2]
    }
    let red = median(samples.map(\.0))
    let green = median(samples.map(\.1))
    let blue = median(samples.map(\.2))
    let distances = samples.map { abs($0.0 - red) + abs($0.1 - green) + abs($0.2 - blue) }.sorted()
    let trim = min(samples.count / 5, max(0, samples.count - 3))
    let retained = Array(samples.sorted {
        abs($0.0 - red) + abs($0.1 - green) + abs($0.2 - blue) <
            abs($1.0 - red) + abs($1.1 - green) + abs($1.2 - blue)
    }.prefix(samples.count - trim))
    let trimmedRed = median(retained.map(\.0))
    let trimmedGreen = median(retained.map(\.1))
    let trimmedBlue = median(retained.map(\.2))
    let variance = samples.reduce(0.0) { partial, sample in
        let distance = abs(sample.0 - trimmedRed) + abs(sample.1 - trimmedGreen) + abs(sample.2 - trimmedBlue)
        return partial + distance * distance
    } / Double(samples.count)
    let outlierP90 = distances[min(distances.count - 1, Int(Double(distances.count) * 0.9))]
    return Stage50Surface(
        red: trimmedRed,
        green: trimmedGreen,
        blue: trimmedBlue,
        isComplex: variance > 0.014 || outlierP90 > 0.32
    )
}

private func stage50GaussianKernel(radius: Int) -> [Int16] {
    let sigma = max(1.0, Double(radius) / 3.0)
    let weights = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
    let scaled = weights.map { Int16(max(1, ($0 * 1024).rounded())) }
    return scaled
}

private func stage50GaussianRGBA(_ source: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8]? {
    guard radius > 0, width > 0, height > 0 else { return source }
    var input = source
    var temporary = [UInt8](repeating: 0, count: source.count)
    var output = [UInt8](repeating: 0, count: source.count)
    let kernel = stage50GaussianKernel(radius: radius)
    let divisor = Int32(kernel.reduce(0) { $0 + Int32($1) })
    let background: [UInt8] = [0, 0, 0, 0]
    let result = input.withUnsafeMutableBytes { inputRaw in
        temporary.withUnsafeMutableBytes { temporaryRaw in
            output.withUnsafeMutableBytes { outputRaw in
                kernel.withUnsafeBufferPointer { kernelPointer in
                    background.withUnsafeBufferPointer { backgroundPointer in
                        var sourceBuffer = vImage_Buffer(
                            data: inputRaw.baseAddress,
                            height: vImagePixelCount(height),
                            width: vImagePixelCount(width),
                            rowBytes: width * 4
                        )
                        var temporaryBuffer = vImage_Buffer(
                            data: temporaryRaw.baseAddress,
                            height: vImagePixelCount(height),
                            width: vImagePixelCount(width),
                            rowBytes: width * 4
                        )
                        var outputBuffer = vImage_Buffer(
                            data: outputRaw.baseAddress,
                            height: vImagePixelCount(height),
                            width: vImagePixelCount(width),
                            rowBytes: width * 4
                        )
                        let horizontal = vImageConvolve_ARGB8888(
                            &sourceBuffer, &temporaryBuffer, nil, 0, 0,
                            kernelPointer.baseAddress, 1, UInt32(kernel.count), divisor,
                            backgroundPointer.baseAddress, vImage_Flags(kvImageEdgeExtend)
                        )
                        guard horizontal == kvImageNoError else { return horizontal }
                        return vImageConvolve_ARGB8888(
                            &temporaryBuffer, &outputBuffer, nil, 0, 0,
                            kernelPointer.baseAddress, UInt32(kernel.count), 1, divisor,
                            backgroundPointer.baseAddress, vImage_Flags(kvImageEdgeExtend)
                        )
                    }
                }
            }
        }
    }
    return result == kvImageNoError ? output : nil
}

private func stage50GaussianGray(_ source: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8]? {
    var input = source
    var temporary = [UInt8](repeating: 0, count: source.count)
    var output = [UInt8](repeating: 0, count: source.count)
    let kernel = stage50GaussianKernel(radius: radius)
    let divisor = Int32(kernel.reduce(0) { $0 + Int32($1) })
    let result = input.withUnsafeMutableBytes { inputRaw in
        temporary.withUnsafeMutableBytes { temporaryRaw in
            output.withUnsafeMutableBytes { outputRaw in
                kernel.withUnsafeBufferPointer { kernelPointer in
                    var sourceBuffer = vImage_Buffer(data: inputRaw.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                    var temporaryBuffer = vImage_Buffer(data: temporaryRaw.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                    var outputBuffer = vImage_Buffer(data: outputRaw.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                    let horizontal = vImageConvolve_Planar8(
                        &sourceBuffer, &temporaryBuffer, nil, 0, 0,
                        kernelPointer.baseAddress, 1, UInt32(kernel.count), divisor, 0,
                        vImage_Flags(kvImageEdgeExtend)
                    )
                    guard horizontal == kvImageNoError else { return horizontal }
                    return vImageConvolve_Planar8(
                        &temporaryBuffer, &outputBuffer, nil, 0, 0,
                        kernelPointer.baseAddress, UInt32(kernel.count), 1, divisor, 0,
                        vImage_Flags(kvImageEdgeExtend)
                    )
                }
            }
        }
    }
    return result == kvImageNoError ? output : nil
}

private func stage50Image(bytes: [UInt8], width: Int, height: Int, bytesPerRow: Int, space: CGColorSpace) -> CGImage? {
    let data = Data(bytes) as CFData
    guard let provider = CGDataProvider(data: data) else { return nil }
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: bytesPerRow,
        space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )
}

private func stage50Mask(width: Int, height: Int, radius: Int) -> CGImage? {
    var bytes = [UInt8](repeating: 0, count: width * height)
    let inset = max(2, radius * 2)
    let drew = bytes.withUnsafeMutableBytes { raw -> Bool in
        guard let context = CGContext(
            data: raw.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return false }
        context.setFillColor(gray: 1, alpha: 1)
        let rect = CGRect(x: inset, y: inset, width: max(1, width - inset * 2), height: max(1, height - inset * 2))
        context.addPath(CGPath(roundedRect: rect, cornerWidth: CGFloat(max(2, radius)), cornerHeight: CGFloat(max(2, radius)), transform: nil))
        context.fillPath()
        return true
    }
    guard drew, let blurred = stage50GaussianGray(bytes, width: width, height: height, radius: max(1, radius)) else { return nil }
    guard let provider = CGDataProvider(data: Data(blurred) as CFData) else { return nil }
    let decode: [CGFloat] = [1, 0]
    return decode.withUnsafeBufferPointer { pointer in
        CGImage(maskWidth: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, provider: provider, decode: pointer.baseAddress, shouldInterpolate: false)
    }
}

private func stage50BuildPatch(
    raster: Stage50Raster,
    cardRect: CGRect,
    logicalSize: CGSize,
    surface: Stage50Surface
) -> Stage50Patch {
    let drawRect = cardRect.insetBy(dx: -16, dy: -16).intersection(CGRect(origin: .zero, size: logicalSize))
    let normalized = CGRect(
        x: drawRect.minX / logicalSize.width,
        y: 1 - drawRect.maxY / logicalSize.height,
        width: drawRect.width / logicalSize.width,
        height: drawRect.height / logicalSize.height
    )
    let rect = stage50PixelRect(normalized, width: raster.width, height: raster.height).integral
    let width = max(1, Int(rect.width))
    let height = max(1, Int(rect.height))
    let fullBytes = width * height * 4
    guard surface.isComplex else {
        return Stage50Patch(image: nil, drawRect: drawRect, retainedBytes: 32, fullRGBABytes: fullBytes, radius: 0)
    }
    var crop = [UInt8](repeating: 0, count: fullBytes)
    for row in 0..<height {
        let sourceY = min(raster.height - 1, Int(rect.minY) + row)
        let sourceStart = sourceY * raster.bytesPerRow + Int(rect.minX) * 4
        crop.replaceSubrange(row * width * 4..<(row + 1) * width * 4, with: raster.bytes[sourceStart..<(sourceStart + width * 4)])
    }
    let radius = max(8, min(32, Int((Double(min(width, height)) * 0.34).rounded())))
    guard var blurred = stage50GaussianRGBA(crop, width: width, height: height, radius: radius) else {
        return Stage50Patch(image: nil, drawRect: drawRect, retainedBytes: 32, fullRGBABytes: fullBytes, radius: radius)
    }
    for offset in stride(from: 0, to: blurred.count, by: 4) {
        blurred[offset] = UInt8(max(0, min(255, (Double(blurred[offset]) * 0.76 + surface.red * 255 * 0.24).rounded())))
        blurred[offset + 1] = UInt8(max(0, min(255, (Double(blurred[offset + 1]) * 0.76 + surface.green * 255 * 0.24).rounded())))
        blurred[offset + 2] = UInt8(max(0, min(255, (Double(blurred[offset + 2]) * 0.76 + surface.blue * 255 * 0.24).rounded())))
        blurred[offset + 3] = 255
    }
    guard let image = stage50Image(bytes: blurred, width: width, height: height, bytesPerRow: width * 4, space: raster.colorSpace),
          let mask = stage50Mask(width: width, height: height, radius: max(2, radius / 4)),
          let masked = image.masking(mask) else {
        return Stage50Patch(image: nil, drawRect: drawRect, retainedBytes: 32, fullRGBABytes: fullBytes, radius: radius)
    }
    return Stage50Patch(image: masked, drawRect: drawRect, retainedBytes: width * height * 5, fullRGBABytes: fullBytes, radius: radius)
}

private func stage50Measure(_ text: String, font: NSFont, width: CGFloat, height: CGFloat) -> (size: CGSize, fits: Bool) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font]
    let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
        setter,
        CFRange(location: 0, length: 0),
        nil,
        CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
        nil
    )
    let path = CGPath(rect: CGRect(x: 0, y: 0, width: max(1, width), height: max(1, height)), transform: nil)
    let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
    let visible = CTFrameGetVisibleStringRange(frame)
    return (CGSize(width: ceil(suggested.width), height: ceil(suggested.height)), visible.location + visible.length >= (text as NSString).length)
}

private func stage50LeadingIconTextMinX(block: TranslatedTextBlock, raster: Stage50Raster?, logicalSize: CGSize) -> CGFloat? {
    guard let raster else { return nil }
    let bounds = stage50PixelRect(block.normalizedRect, width: raster.width, height: raster.height)
    var rightmost = -1
    for x in Int(bounds.minX)..<Int(bounds.maxX) {
        var hits = 0
        for row in 1...5 {
            let y = Int(bounds.minY) + Int(bounds.height) * row / 6
            let pixel = stage50Pixel(raster, x, y)
            let maximum = max(pixel.0, pixel.1, pixel.2)
            let minimum = min(pixel.0, pixel.1, pixel.2)
            if pixel.3 > 0.92, maximum > 0.25, maximum - minimum > 0.16 { hits += 1 }
        }
        if hits >= 2 { rightmost = x }
    }
    guard rightmost >= 0 else { return nil }
    return CGFloat(rightmost + 8) / (CGFloat(raster.width) / logicalSize.width)
}

private func stage50LayoutBlocks(blocks: [TranslatedTextBlock], surfaces: [Stage50Surface], logicalSize: CGSize, raster: Stage50Raster? = nil) -> [Stage50Layout] {
    var layouts = blocks.indices.map { index -> Stage50Layout in
        let block = blocks[index]
        let source = CGRect(
            x: block.normalizedRect.minX * logicalSize.width,
            y: (1 - block.normalizedRect.maxY) * logicalSize.height,
            width: block.normalizedRect.width * logicalSize.width,
            height: block.normalizedRect.height * logicalSize.height
        )
        let hasLeadingIconGlyph = block.sourceText.first == "●" || block.sourceText.first == "•" || block.sourceText.first == "·"
        let textMinX = hasLeadingIconGlyph
            ? min(source.maxX - 8, stage50LeadingIconTextMinX(block: block, raster: raster, logicalSize: logicalSize) ?? source.minX + source.height * 0.9)
            : source.minX
        var tight = block.tightInkRectNormalized.map {
            CGRect(x: $0.minX * logicalSize.width, y: (1 - $0.maxY) * logicalSize.height, width: $0.width * logicalSize.width, height: $0.height * logicalSize.height)
        } ?? source
        if hasLeadingIconGlyph {
            tight = CGRect(x: max(tight.minX, textMinX), y: tight.minY, width: max(1, tight.maxX - max(tight.minX, textMinX)), height: tight.height)
        }
        let textSource = hasLeadingIconGlyph
            ? CGRect(x: textMinX - 2, y: source.minY - 2, width: source.maxX - textMinX + 4, height: source.height + 4)
            : source.insetBy(dx: -2, dy: -2)
        let erase = tight.insetBy(dx: -4, dy: -3).union(textSource).intersection(CGRect(origin: .zero, size: logicalSize))
        let corridorMinX = max(textMinX - 2, max(block.freeLeftNormalized, block.columnNormalizedMinX) * logicalSize.width)
        let corridorMaxX = max(source.maxX + 2, min(block.freeRightNormalized, block.columnNormalizedMaxX) * logicalSize.width)
        let floorY = (1 - min(1, max(block.normalizedRect.maxY, block.freeBottomNormalized))) * logicalSize.height
        let allowed = CGRect(
            x: corridorMinX,
            y: min(source.minY, floorY),
            width: max(source.maxX + 2, corridorMaxX) - corridorMinX,
            height: source.maxY + 2 - min(source.minY, floorY)
        ).intersection(CGRect(origin: .zero, size: logicalSize))
        let card = CGRect(x: allowed.minX, y: allowed.minY, width: max(source.width + 4, allowed.width), height: max(source.height + 4, allowed.height))
            .intersection(CGRect(origin: .zero, size: logicalSize))
        let textWidth = max(8, card.width - 8)
        let textHeight = max(8, card.height - 4)
        let maximum = max(8, min(30, source.height / max(1, CGFloat(block.lineCount)) * 0.96))
        var low: CGFloat = 6
        var high = max(low, maximum)
        for _ in 0..<7 where high - low > 0.15 {
            let middle = (low + high) / 2
            let candidate = stage50Font(size: middle, bold: block.isBoldSource)
            if stage50Measure(block.translatedText, font: candidate, width: textWidth, height: textHeight).fits {
                low = middle
            } else {
                high = middle
            }
        }
        let font = stage50Font(size: low, bold: block.isBoldSource)
        let measured = stage50Measure(block.translatedText, font: font, width: textWidth, height: textHeight).size
        let resolvedTextHeight = min(textHeight, max(font.pointSize + 2, measured.height + 2))
        let text = CGRect(x: card.minX + 4, y: card.maxY - resolvedTextHeight - 2, width: textWidth, height: resolvedTextHeight)
        return Stage50Layout(block: block, surface: surfaces[index], eraseRect: erase, cardRect: card, textRect: text, font: font)
    }
    var groups: [(minX: Double, maxX: Double, indices: [Int])] = []
    for index in layouts.indices {
        let block = layouts[index].block
        if let group = groups.firstIndex(where: { abs($0.minX - block.columnNormalizedMinX) < 0.04 && abs($0.maxX - block.columnNormalizedMaxX) < 0.04 }) {
            groups[group].indices.append(index)
        } else {
            groups.append((block.columnNormalizedMinX, block.columnNormalizedMaxX, [index]))
        }
    }
    for group in groups where group.indices.count > 1 {
        let commonSize = group.indices.map { layouts[$0].font.pointSize }.min() ?? 12
        for index in group.indices {
            let old = layouts[index]
            let font = stage50Font(size: commonSize, bold: old.block.isBoldSource)
            let measured = stage50Measure(old.block.translatedText, font: font, width: old.textRect.width, height: old.cardRect.height - 4).size
            let height = min(old.cardRect.height - 4, max(commonSize + 2, measured.height + 2))
            layouts[index].font = font
            layouts[index].textRect = CGRect(x: old.cardRect.minX + 4, y: old.cardRect.maxY - height - 2, width: old.textRect.width, height: height)
        }
    }
    var rows: [[Int]] = []
    for index in layouts.indices {
        if let row = rows.firstIndex(where: { abs(layouts[$0[0]].cardRect.maxY - layouts[index].cardRect.maxY) < 5 }) {
            rows[row].append(index)
        } else {
            rows.append([index])
        }
    }
    for row in rows where row.count > 1 {
        let baselineTop = row.map { layouts[$0].textRect.maxY }.min() ?? 0
        for index in row {
            layouts[index].textRect.origin.y = baselineTop - layouts[index].textRect.height
        }
    }
    return layouts
}

private func stage50RenderPrototype(
    base: CGImage,
    layouts: [Stage50Layout],
    scale: CGFloat
) throws -> CGImage {
    let space = base.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
    guard let context = CGContext(
        data: nil,
        width: base.width,
        height: base.height,
        bitsPerComponent: 8,
        bytesPerRow: base.width * 4,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { throw CocoaError(.fileWriteUnknown) }
    context.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
    context.scaleBy(x: scale, y: scale)
    for item in layouts {
        if let patchData = item.patch, let patch = patchData.image {
            context.saveGState()
            context.draw(patch, in: patchData.drawRect)
            context.restoreGState()
        } else {
            let color = stage50Color(space, item.surface.red, item.surface.green, item.surface.blue)
            context.setFillColor(color)
            let radius = min(5, min(item.eraseRect.width, item.eraseRect.height) * 0.25)
            context.addPath(CGPath(roundedRect: item.eraseRect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        }
    }
    for item in layouts {
        let ink = item.surface.isDark
            ? stage50Color(space, 0.97, 0.98, 1.0)
            : stage50Color(space, 0.035, 0.04, 0.055)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): item.font as CTFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink
        ]
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: item.block.translatedText, attributes: attributes))
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: item.textRect, transform: nil), nil)
        CTFrameDraw(frame, context)
    }
    guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
    return image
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
    let labels = ["原图 / Original", "现网基线 / Current", "5.0 原型 / Prototype"]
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
            tightInkRectNormalized: profile.tightInkRectNormalized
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

private func stage50RunVisualCase(scene: Stage50Scene, outputDirectory: URL, log: Stage50Log) async {
    do {
        let prepared = try await stage50Prepare(scene: scene)
        guard !prepared.blocks.isEmpty else {
            log.write("A case=\(scene.name) ERROR=no_ocr_blocks observations=\(prepared.observationCount)")
            return
        }
        log.write("A OCR case=\(scene.name) authored_text_items=\(scene.authoredTextItems) observations=\(prepared.observationCount) blocks=\(prepared.blocks.count) multiline_blocks=\(prepared.multiLineBlocks) translation_fallbacks=\(prepared.fallbackTranslations) ocr_ms=\(prepared.ocrMs) sources=\(prepared.recognizedSources)")
        let baselineStart = ContinuousClock.now
        let baseline = try TranslationOverlayRenderer.renderCompositeImage(base: scene.image, blocks: prepared.blocks, scale: 2.0)
        let baselineMs = stage50Milliseconds(since: baselineStart)

        let samplingStart = ContinuousClock.now
        guard let raster = stage50Raster(image: scene.image) else {
            log.write("A case=\(scene.name) ERROR=raster_creation_failed")
            return
        }
        let surfaces = prepared.blocks.map { stage50SampleSurface(raster: raster, normalizedRect: $0.normalizedRect) }
        let samplingMs = stage50Milliseconds(since: samplingStart)
        let layoutStart = ContinuousClock.now
        var layouts = stage50LayoutBlocks(
            blocks: prepared.blocks,
            surfaces: surfaces,
            logicalSize: CGSize(width: scene.image.width / 2, height: scene.image.height / 2),
            raster: raster
        )
        let layoutMs = stage50Milliseconds(since: layoutStart)
        let patchStart = ContinuousClock.now
        for index in layouts.indices {
            layouts[index].patch = stage50BuildPatch(
                raster: raster,
                cardRect: layouts[index].cardRect,
                logicalSize: CGSize(width: scene.image.width / 2, height: scene.image.height / 2),
                surface: layouts[index].surface
            )
        }
        let patchMs = stage50Milliseconds(since: patchStart)
        let compositeStart = ContinuousClock.now
        let prototype = try stage50RenderPrototype(base: scene.image, layouts: layouts, scale: 2.0)
        let compositeMs = stage50Milliseconds(since: compositeStart)
        let renderMs = samplingMs + layoutMs + patchMs + compositeMs
        let retainedBytes = layouts.reduce(0) { $0 + ($1.patch?.retainedBytes ?? 0) }
        let fullBytes = layouts.reduce(0) { $0 + ($1.patch?.fullRGBABytes ?? 0) }
        let complexCount = surfaces.filter(\.isComplex).count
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
        let truncationCount = layouts.filter {
            !stage50Measure($0.block.translatedText, font: $0.font, width: $0.textRect.width, height: $0.textRect.height).fits
        }.count

        let exportStart = ContinuousClock.now
        let prototypeURL = outputDirectory.appendingPathComponent("\(scene.name)_proto.png")
        let prototypeColorOK = try stage50ExportPNG(prototype, to: prototypeURL)
        guard let triptych = stage50Triptych(original: scene.image, baseline: baseline, prototype: prototype) else {
            log.write("A case=\(scene.name) ERROR=triptych_creation_failed")
            return
        }
        let triptychURL = outputDirectory.appendingPathComponent("\(scene.name).png")
        let triptychColorOK = try stage50ExportPNG(triptych, to: triptychURL)
        let exportMs = stage50Milliseconds(since: exportStart)
        let p3Required = scene.image.colorSpace?.name == CGColorSpace.displayP3
        let p3OK = !p3Required || (prototype.colorSpace?.name == CGColorSpace.displayP3 && prototypeColorOK && triptychColorOK && triptych.colorSpace?.name == CGColorSpace.displayP3)
        let metrics = stage50Metrics(blocks: prepared.blocks, original: scene.image, baseline: baseline, prototype: prototype)
        log.write("A METRIC case=\(scene.name) source=\(scene.isReal ? "real" : "synthetic") pixels=\(scene.image.width)x\(scene.image.height) blocks=\(prepared.blocks.count) baseline_sample_ms=\(prepared.baselineSampleMs) baseline_render_ms=\(baselineMs) sampling_ms=\(samplingMs) patch_build_ms=\(patchMs) layout_ms=\(layoutMs) composite_ms=\(compositeMs) render_total_ms=\(renderMs) composite_export_ms=\(exportMs) background_samples=\(metrics?.sampleCount ?? 0) baseline_bg_max_channel_mean=\(metrics?.baselineDeltaMean ?? -1) baseline_bg_max_channel_peak=\(metrics?.baselineDeltaMax ?? -1) proto_bg_max_channel_mean=\(metrics?.prototypeDeltaMean ?? -1) proto_bg_max_channel_peak=\(metrics?.prototypeDeltaMax ?? -1) original_edge_gradient=\(metrics?.originalGradient ?? -1) baseline_edge_gradient=\(metrics?.baselineGradient ?? -1) proto_edge_gradient=\(metrics?.prototypeGradient ?? -1) complex_blocks=\(complexCount) retained_patch_bytes=\(retainedBytes) full_rgba_equivalent_bytes=\(fullBytes) font_min=\(fontSizes.min() ?? 0) font_max=\(fontSizes.max() ?? 0) column_group_font_spread=\(columnGroupFontSpread) row_baseline_spread=\(rowBaselineSpread) truncated=\(truncationCount) p3_required=\(p3Required) p3_verified=\(p3OK) proto_png=\(prototypeURL.path) triptych=\(triptychURL.path)")
    } catch {
        log.write("A case=\(scene.name) ERROR=\(error)")
    }
}

private func stage50Run4KMemoryProbe(outputDirectory: URL, log: Stage50Log) {
    guard let context = stage50Context(width: 3840, height: 2160), let space = context.colorSpace else { return }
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
    guard let base = context.makeImage() else { return }
    let renderStart = ContinuousClock.now
    guard let raster = stage50Raster(image: base) else { return }
    let rasterMs = stage50Milliseconds(since: renderStart)
    let blocks = (0..<96).map { index -> TranslatedTextBlock in
        let rect = CGRect(x: 0.012 + Double(index % 8) * 0.123, y: 0.037 + Double(index / 8) * 0.078, width: 0.095, height: 0.032)
        return TranslatedTextBlock(
            sourceText: "Settings \(index)",
            translatedText: "设置选项 \(index)",
            normalizedRect: rect,
            lineCount: 1,
            backgroundRed: 0.94,
            backgroundGreen: 0.95,
            backgroundBlue: 0.98,
            isDarkBackground: false,
            isComplexBackground: index % 12 == 0,
            columnNormalizedMinX: rect.minX,
            columnNormalizedMaxX: min(1, rect.maxX + 0.015),
            freeLeftNormalized: rect.minX,
            freeRightNormalized: min(1, rect.maxX + 0.015),
            freeBottomNormalized: min(1, rect.maxY + 0.035),
            hasMeasuredFreeSpace: true,
            tightInkRectNormalized: rect
        )
    }
    let samplingStart = ContinuousClock.now
    let surfaces = blocks.map { stage50SampleSurface(raster: raster, normalizedRect: $0.normalizedRect) }
    let samplingMs = stage50Milliseconds(since: samplingStart)
    let layoutStart = ContinuousClock.now
    var layouts = stage50LayoutBlocks(blocks: blocks, surfaces: surfaces, logicalSize: CGSize(width: 1920, height: 1080))
    let layoutMs = stage50Milliseconds(since: layoutStart)
    let start = ContinuousClock.now
    for index in layouts.indices {
        layouts[index].patch = stage50BuildPatch(raster: raster, cardRect: layouts[index].cardRect, logicalSize: CGSize(width: 1920, height: 1080), surface: layouts[index].surface)
    }
    do {
        let output = try stage50RenderPrototype(base: base, layouts: layouts, scale: 2.0)
        let elapsed = stage50Milliseconds(since: start)
        let renderTotalMs = stage50Milliseconds(since: renderStart)
        let retained = layouts.reduce(0) { $0 + ($1.patch?.retainedBytes ?? 0) }
        let full = layouts.reduce(0) { $0 + ($1.patch?.fullRGBABytes ?? 0) }
        let complex = layouts.filter { $0.patch?.image != nil }.count
        let url = outputDirectory.appendingPathComponent("estimate_4k_96_proto.png")
        let colorOK = try stage50ExportPNG(output, to: url)
        log.write("A 4K96 fixture=authored_no_ocr blocks=96 complex_patches=\(complex) retained_patch_bytes=\(retained) retained_patch_MB=\(Double(retained) / 1_000_000) retained_patch_MiB=\(Double(retained) / 1_048_576) full_rgba_equivalent_bytes=\(full) full_rgba_equivalent_MB=\(Double(full) / 1_000_000) rasterize_ms=\(rasterMs) sampling_ms=\(samplingMs) layout_ms=\(layoutMs) patch_plus_composite_ms=\(elapsed) render_total_ms=\(renderTotalMs) p3_verified=\(colorOK) output=\(url.path) memory_basis=RGBA8_plus_8bit_mask_for_complex_and_32_byte_descriptor_for_solid_excludes_layout_objects")
    } catch {
        log.write("A 4K96 ERROR=\(error)")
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
) async {
    let summary = stage50ArrivalSummary(arrivals)
    let t1 = summary.timings[1] ?? -1
    let t12 = summary.timings[12] ?? -1
    let t48 = summary.timings[48] ?? -1
    let t96 = summary.timings[96] ?? -1
    let speedup = baselineMs > 0 && summary.firstScreen >= 0 ? (baselineMs - summary.firstScreen) / baselineMs : -1
    let arrivalSpeedup = baselineMs > 0 && t12 >= 0 ? (baselineMs - t12) / baselineMs : -1
    await log.write("B RESULT round=\(round) state=\(round == 1 ? "cold" : "warm") method=\(method) baseline_ms=\(baselineMs) arrival_t1_ms=\(t1) arrival_t12_ms=\(t12) arrival_t48_ms=\(t48) arrival_t96_ms=\(t96) client_id0_ms=\(summary.clientTimings[1] ?? -1) client_id11_ms=\(summary.clientTimings[12] ?? -1) client_id47_ms=\(summary.clientTimings[48] ?? -1) client_id95_ms=\(summary.clientTimings[96] ?? -1) first_screen_12_complete_ms=\(summary.firstScreen) total_ms=\(summary.total) span_t96_minus_t1_ms=\(summary.span) first12_speedup_vs_baseline=\(speedup) arrival12_speedup_vs_baseline=\(arrivalSpeedup) responses=\(arrivals.count)")
    await log.write("B ORDER round=\(round) method=\(method) arrivals=\(arrivals)")
}

private nonisolated func stage50RunStreaming(log: Stage50Log) async {
    let source = Locale.Language(identifier: "en-US")
    let target = Locale.Language(identifier: "zh-Hans")
    let availability = await LanguageAvailability(preferredStrategy: .highFidelity).status(from: source, to: target)
    let defaultAvailability = await LanguageAvailability().status(from: source, to: target)
    let lowLatencyAvailability = await LanguageAvailability(preferredStrategy: .lowLatency).status(from: source, to: target)
    await log.write("B availability_en_zh_default=\(defaultAvailability) availability_en_zh_lowLatency=\(lowLatencyAvailability)")
    await log.write("B availability_en_zh_highFidelity=\(availability) corpus=Stage3_96_same_source_strings strategy=highFidelity business_cache=cleared_each_round system_cache=no_public_clear_API new_session_per_method=true round1=process_cold_no_translation_warmup rounds2_3=system_warm")
    guard availability == .installed else {
        await log.write("B SKIPPED=language_pack_not_installed")
        return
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
            await stage50LogArrivals(method: "native_translate_batch", round: round, baselineMs: baselineMs, arrivals: await streamRecorder.snapshot(), log: log)

            let serialRecorder = Stage50ArrivalRecorder(start: .now)
            let serialSession = stage50Session()
            try await stage50ConsumeStream(session: serialSession, requests: Array(requests.prefix(12)), recorder: serialRecorder)
            try await stage50ConsumeStream(session: serialSession, requests: Array(requests.suffix(84)), recorder: serialRecorder)
            await stage50LogArrivals(method: "client_serial_12_plus_84", round: round, baselineMs: baselineMs, arrivals: await serialRecorder.snapshot(), log: log)

            let concurrentRecorder = Stage50ArrivalRecorder(start: .now)
            let concurrentSession = stage50Session()
            async let high = stage50ConsumeRange(session: concurrentSession, range: 0..<12, recorder: concurrentRecorder)
            async let low = stage50ConsumeRange(session: concurrentSession, range: 12..<96, recorder: concurrentRecorder)
            _ = try await (high, low)
            await stage50LogArrivals(method: "client_concurrent_12_plus_84", round: round, baselineMs: baselineMs, arrivals: await concurrentRecorder.snapshot(), log: log)
        } catch {
            await log.write("B round=\(round) ERROR=\(error)")
        }
    }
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
        return Stage50Scene(name: name, image: image, authoredTextItems: 0, translations: [:], isReal: true)
    }
}

@MainActor
func runStage50VisualProbe() async {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let outputDirectory = root.appendingPathComponent("Build/Stage50VisualProbe", isDirectory: true)
    let inputDirectory = outputDirectory.appendingPathComponent("inputs", isDirectory: true)
    let log = Stage50Log()
    do {
        try FileManager.default.createDirectory(at: inputDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    } catch {
        log.write("Stage50 output directory ERROR=\(error)")
        NSApp.terminate(nil)
        return
    }
    log.write("Stage50 probe macOS=\(ProcessInfo.processInfo.operatingSystemVersionString) model=Mac17,3 output=\(outputDirectory.path)")
    await stage50RunStreaming(log: log)
    let scenes = stage50SyntheticScenes() + stage50RealScenes(inputDirectory: inputDirectory)
    for (offset, scene) in scenes.enumerated() {
        let prefix = scene.isReal ? "real_\(String(format: "%02d", offset - 7))" : "case_\(String(format: "%02d", offset + 1))"
        let renamed = Stage50Scene(name: "\(prefix)_\(scene.name)", image: scene.image, authoredTextItems: scene.authoredTextItems, translations: scene.translations, isReal: scene.isReal)
        await stage50RunVisualCase(scene: renamed, outputDirectory: outputDirectory, log: log)
    }
    stage50Run4KMemoryProbe(outputDirectory: outputDirectory, log: log)
    let logURL = outputDirectory.appendingPathComponent("Stage50VisualProbe.log")
    do {
        try log.lines.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8)
        print("Stage50 probe log=\(logURL.path)")
    } catch {
        print("Stage50 probe log write ERROR=\(error)")
    }
    NSApp.terminate(nil)
}
