import AirCapCore
import AppKit
import CoreImage
import Foundation
import IntelligenceOverlayKit
import TranslationKit
import VisionIntelKit

extension CaptureStore {
    func runIntelligenceSelfTest() async {
        do {
            NSApp.activate(ignoringOtherApps: true)
            let image = try makeIntelligenceVerificationImage()
            let intelStore = ImageIntelligenceStore()

            let start = ContinuousClock.now
            let extracted = await intelStore.extractFullText(from: image)
            let ocrElapsed = start.duration(to: .now)
            guard extracted.contains("PrismShot"),
                  extracted.contains("真实识别测试"),
                  extracted.contains("12345") else {
                throw IntelligenceVerificationError.unexpectedOCRResult
            }

            await intelStore.translateImage(image)
            if intelStore.downloadSource != nil, intelStore.downloadTarget != nil {
                await intelStore.prepareTranslationDownload(image: image)
            }
            guard intelStore.errorMessage == nil,
                  !intelStore.blocks.isEmpty,
                  !intelStore.translatedText.isEmpty,
                  intelStore.translatedText != "PrismShot OCR 真实识别测试 12345",
                  intelStore.translatedText.contains("PrismShot"),
                  intelStore.translatedText.contains("12345") else {
                throw IntelligenceVerificationError.translationUnavailable(intelStore.errorMessage ?? intelStore.status)
            }
            let firstTranslation = intelStore.translatedText
            intelStore.copyFullTranslatedText()
            guard NSPasteboard.general.string(forType: .string) == firstTranslation else {
                throw IntelligenceVerificationError.clipboardMismatch
            }

            // Test in-place composite image rendering
            let composited = try TranslationOverlayRenderer.renderCompositeImage(
                base: image,
                blocks: intelStore.blocks
            )
            guard composited.width == image.width, composited.height == image.height else {
                throw IntelligenceVerificationError.imageCreationFailed
            }

            // Test direction switch (Zh -> En)
            await intelStore.setDirection(.chineseToEnglish, image: image)
            if intelStore.downloadSource != nil, intelStore.downloadTarget != nil {
                await intelStore.prepareTranslationDownload(image: image)
            }
            guard intelStore.errorMessage == nil,
                  !intelStore.translatedText.isEmpty else {
                throw IntelligenceVerificationError.translationUnavailable(intelStore.errorMessage ?? intelStore.status)
            }

            let message = "OCR 自动验证通过；Translation 双向翻译与复制通过；OCR 耗时 \(ocrElapsed)\n"
            try message.write(
                to: VerificationPaths.outputURL(filename: "prismshot-intelligence-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            try? "智能能力自动验证失败：\(error.localizedDescription)\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-intelligence-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        NSApp.terminate(nil)
    }

    private func makeIntelligenceVerificationImage() throws -> CGImage {
        let width = 1600
        let height = 320
        guard let representation = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: representation) else {
            throw IntelligenceVerificationError.imageCreationFailed
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        "PrismShot OCR 真实识别测试 12345".draw(
            at: NSPoint(x: 50, y: 125),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 52, weight: .medium),
                .foregroundColor: NSColor.black
            ]
        )
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        guard let image = representation.cgImage else {
            throw IntelligenceVerificationError.imageCreationFailed
        }
        return image
    }
}

private enum IntelligenceVerificationError: LocalizedError {
    case imageCreationFailed
    case unexpectedOCRResult
    case modeSwitchFailed
    case translationUnavailable(String)
    case clipboardMismatch

    var errorDescription: String? {
        switch self {
        case .imageCreationFailed: "无法生成 OCR 自动测试图"
        case .unexpectedOCRResult: "Vision 未返回预期的中英文及数字内容"
        case .modeSwitchFailed: "未成功切换回 OCR 原文模式"
        case .translationUnavailable(let reason): "Translation 未返回有效译文：\(reason)"
        case .clipboardMismatch: "剪贴板内容与预期不一致"
        }
    }
}
