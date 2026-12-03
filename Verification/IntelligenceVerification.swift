import AirCapCore
import AppKit
import CoreImage
import Foundation
import TranslationKit
import VisionIntelKit

extension CaptureStore {
    func runIntelligenceSelfTest() async {
        do {
            NSApp.activate(ignoringOtherApps: true)
            let image = try makeIntelligenceVerificationImage()
            let quickStore = QuickOCRStore()

            let start = ContinuousClock.now
            await quickStore.runOCR(on: image)
            let ocrElapsed = start.duration(to: .now)
            guard quickStore.errorMessage == nil,
                  quickStore.mode == .ocr,
                  quickStore.recognizedText.contains("PrismShot"),
                  quickStore.recognizedText.contains("真实识别测试"),
                  quickStore.recognizedText.contains("12345") else {
                throw IntelligenceVerificationError.unexpectedOCRResult
            }

            await quickStore.switchToTranslation()
            if quickStore.downloadSource != nil, quickStore.downloadTarget != nil {
                await quickStore.prepareTranslationDownload()
            }
            guard quickStore.errorMessage == nil,
                  quickStore.mode == .translation,
                  !quickStore.translatedText.isEmpty,
                  quickStore.translatedText != "PrismShot OCR 真实识别测试 12345",
                  quickStore.translatedText.contains("PrismShot"),
                  quickStore.translatedText.contains("12345") else {
                throw IntelligenceVerificationError.translationUnavailable(quickStore.errorMessage ?? quickStore.status)
            }
            let firstTranslation = quickStore.translatedText
            quickStore.copyCurrentText()
            guard NSPasteboard.general.string(forType: .string) == firstTranslation else {
                throw IntelligenceVerificationError.clipboardMismatch
            }

            // Test switching back to source, editing, and re-translating
            quickStore.switchBackToSource()
            guard quickStore.mode == .ocr else {
                throw IntelligenceVerificationError.modeSwitchFailed
            }
            quickStore.recognizedText = "截图已经准备好了。"
            await quickStore.switchToTranslation()
            if quickStore.downloadSource != nil, quickStore.downloadTarget != nil {
                await quickStore.prepareTranslationDownload()
            }
            guard quickStore.errorMessage == nil,
                  !quickStore.translatedText.isEmpty,
                  quickStore.translatedText != "截图已经准备好了。",
                  quickStore.translatedText != firstTranslation else {
                throw IntelligenceVerificationError.translationUnavailable(quickStore.errorMessage ?? quickStore.status)
            }

            // Test barcode detection & link policy
            let qrImage = try makeVerificationQRCode()
            let barcodes = try await BarcodeService.detect(image: qrImage)
            guard barcodes.count == 1,
                  barcodes[0].payload == "https://example.com/prismshot?id=12345",
                  BarcodeLinkPolicy.validatedWebURL(from: barcodes[0].payload) != nil else {
                throw IntelligenceVerificationError.barcodeMismatch
            }
            copyBarcode(barcodes[0])
            guard NSPasteboard.general.string(forType: .string) == barcodes[0].payload else {
                throw IntelligenceVerificationError.clipboardMismatch
            }
            guard BarcodeLinkPolicy.validatedWebURL(from: "javascript:alert(1)") == nil else {
                throw IntelligenceVerificationError.unsafeBarcodeWasNotRejected
            }

            let message = "OCR 自动验证通过；Translation 双向翻译与复制通过；二维码识别与复制通过；OCR 耗时 \(ocrElapsed)\n"
            try message.write(
                to: URL(fileURLWithPath: "/tmp/prismshot-intelligence-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            try? "智能能力自动验证失败：\(error.localizedDescription)\n".write(
                to: URL(fileURLWithPath: "/tmp/prismshot-intelligence-verification.log"),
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

    private func makeVerificationQRCode() throws -> CGImage {
        let payload = "https://example.com/prismshot?id=12345"
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            throw IntelligenceVerificationError.imageCreationFailed
        }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else {
            throw IntelligenceVerificationError.imageCreationFailed
        }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let quietZone = CIImage(color: .white).cropped(to: scaled.extent.insetBy(dx: -32, dy: -32))
        let centered = scaled.transformed(by: CGAffineTransform(translationX: 32, y: 32))
        guard let image = CIContext(options: nil).createCGImage(
            centered.composited(over: quietZone),
            from: quietZone.extent
        ) else {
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
    case barcodeMismatch
    case unsafeBarcodeWasNotRejected

    var errorDescription: String? {
        switch self {
        case .imageCreationFailed: "无法生成 OCR 自动测试图"
        case .unexpectedOCRResult: "Vision 未返回预期的中英文及数字内容"
        case .modeSwitchFailed: "未成功切换回 OCR 原文模式"
        case .translationUnavailable(let reason): "Translation 未返回有效译文：\(reason)"
        case .clipboardMismatch: "剪贴板内容与预期不一致"
        case .barcodeMismatch: "Vision 二维码内容或复制结果与测试输入不一致"
        case .unsafeBarcodeWasNotRejected: "非 HTTP/HTTPS 二维码内容未被执行安全拦截"
        }
    }
}
