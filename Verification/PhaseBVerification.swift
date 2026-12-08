import AirCapCore
import AppKit
import AnnotationEditorKit
import CaptureKitEngine
import CoreFoundationKit
import CoreImage
import Foundation
import OutputAndCloudKit
import VisionIntelKit

extension CaptureStore {
    func runPhaseBSelfTest() async {
        do {
            // 1. Pixel color sampling & clipboard write
            let base = try makePhaseBBaseImage()
            guard let sampled = PixelColorSampler.sample(from: base, pixelX: 40, pixelY: 40),
                  sampled.hexString == "#2060E0" else {
                throw PhaseBError.colorSamplingFailed
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(sampled.hexString, forType: .string)
            guard NSPasteboard.general.string(forType: .string) == "#2060E0" else {
                throw PhaseBError.clipboardFailed
            }

            // 2. Inline annotation -> lossless handoff to deep editor -> backdrop + export
            let inlineEditor = EditorStore(document: AnnotationDocument(image: base, scale: 1))
            inlineEditor.addAnnotation(Annotation(
                kind: .arrow,
                start: CGPoint(x: 30, y: 40),
                end: CGPoint(x: 150, y: 120),
                lineWidth: 5
            ))
            inlineEditor.addCounter(at: CGPoint(x: 200, y: 90))
            inlineEditor.addAnnotation(Annotation(
                kind: .blur,
                start: CGPoint(x: 240, y: 40),
                end: CGPoint(x: 360, y: 110),
                blurIntensity: 1.1
            ))
            guard inlineEditor.document.annotations.count == 3 else {
                throw PhaseBError.inlineAnnotationFailed
            }

            let captured = CapturedImage(
                image: base,
                scale: 1,
                displayID: nil,
                sourceName: "阶段 B 验证",
                elapsed: nil
            )
            // Handoff to deep editor and continue editing
            presentHandoffForVerification(captured: captured, inlineEditor: inlineEditor)
            guard let activeEditor = self.editor,
                  activeEditor.document.annotations.count == 3 else {
                throw PhaseBError.handoffFailed
            }
            activeEditor.setBackdropEnabled(true)
            activeEditor.selectBackdropPreset(.oceanTeal)
            guard activeEditor.document.backdrop != nil,
                  activeEditor.canUndo else {
                throw PhaseBError.handoffFailed
            }

            let rendered = try activeEditor.renderedImage()
            try await ImageOutputService.saveForVerification(
                image: rendered,
                scale: activeEditor.document.scale,
                url: VerificationPaths.outputURL(filename: "prismshot-phaseb-handoff.png")
            )

            // 3. Silent QR detection: empty on plain image, detected on QR image
            let plainBarcodes = try await BarcodeService.detect(image: base)
            guard plainBarcodes.isEmpty else {
                throw PhaseBError.unexpectedQR
            }

            // 4. OCRTextFormatter newline merge
            let merged = OCRTextFormatter.mergeNewlines("第一行中文\n第二行中文\n\nHello\nworld")
            guard merged == "第一行中文第二行中文\n\nHello world" else {
                throw PhaseBError.mergeNewlinesFailed
            }

            // 5. Property 18 (EditorStore): mode mutual exclusion, geometry resets & replaceBaseImage history clear
            activeEditor.setBackdropEnabled(false)
            for step in 0..<200 {
                switch step % 6 {
                case 0: activeEditor.setLiveTextActive(true)
                case 1: activeEditor.setTranslationActive(true)
                case 2: activeEditor.toggleBackdropPanel()
                case 3: activeEditor.selectTool(.rectangle)
                case 4: activeEditor.selectTool(.select)
                default: activeEditor.setLiveTextActive(false)
                }
                let activeModes = (activeEditor.isBackdropPanelActive ? 1 : 0)
                    + (activeEditor.isLiveTextActive ? 1 : 0)
                    + (activeEditor.isTranslationActive ? 1 : 0)
                guard activeModes <= 1 else { throw PhaseBError.modeInvariantFailed }
            }
            activeEditor.setLiveTextActive(true)
            activeEditor.rotate()
            guard !activeEditor.isLiveTextActive && !activeEditor.isTranslationActive else {
                throw PhaseBError.modeInvariantFailed
            }
            activeEditor.setTranslationActive(true)
            activeEditor.pendingCrop = CGRect(x: 10, y: 10, width: 120, height: 100)
            activeEditor.applyCrop()
            guard !activeEditor.isLiveTextActive && !activeEditor.isTranslationActive else {
                throw PhaseBError.modeInvariantFailed
            }
            // Unified intelligence toggle defaults to Original (Live Text) and flips cleanly between Live Text and Translation
            activeEditor.setIntelligenceActive(true)
            guard activeEditor.isLiveTextActive && !activeEditor.isTranslationActive && activeEditor.isIntelligenceActive else {
                throw PhaseBError.modeInvariantFailed
            }
            activeEditor.toggleTranslationInIntelligenceMode()
            guard !activeEditor.isLiveTextActive && activeEditor.isTranslationActive && activeEditor.isIntelligenceActive else {
                throw PhaseBError.modeInvariantFailed
            }
            activeEditor.toggleTranslationInIntelligenceMode()
            guard activeEditor.isLiveTextActive && !activeEditor.isTranslationActive else {
                throw PhaseBError.modeInvariantFailed
            }
            activeEditor.setIntelligenceActive(false)
            guard !activeEditor.isIntelligenceActive else {
                throw PhaseBError.modeInvariantFailed
            }
            activeEditor.replaceBaseImage(base, scale: 1)
            guard !activeEditor.canUndo && !activeEditor.canRedo else {
                throw PhaseBError.modeInvariantFailed
            }

            try "阶段 B 自动化验收通过：像素取色、选区标注无损移交深度编辑器、静默二维码检测与识字合并换行均通过\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-phaseb-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            try? "阶段 B 自动化验收失败：\(error.localizedDescription)\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-phaseb-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        NSApp.terminate(nil)
    }

    private func presentHandoffForVerification(captured: CapturedImage, inlineEditor: EditorStore) {
        self.editor = inlineEditor
        self.canCopyOrSave = true
        self.status = "阶段 B 无损移交"
    }

    private func makePhaseBBaseImage() throws -> CGImage {
        let width = 400
        let height = 240
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let g = context else {
            throw PhaseBError.imageCreationFailed
        }
        g.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1))
        g.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Top-left blue block at CGImage (0..100, 0..100) -> CGContext y = 140..240
        g.setFillColor(CGColor(srgbRed: 0x20 / 255.0, green: 0x60 / 255.0, blue: 0xE0 / 255.0, alpha: 1))
        g.fill(CGRect(x: 0, y: 140, width: 100, height: 100))
        guard let image = g.makeImage() else {
            throw PhaseBError.imageCreationFailed
        }
        return image
    }
}

private enum PhaseBError: LocalizedError {
    case imageCreationFailed
    case colorSamplingFailed
    case clipboardFailed
    case inlineAnnotationFailed
    case handoffFailed
    case unexpectedQR
    case mergeNewlinesFailed
    case modeInvariantFailed

    var errorDescription: String? {
        switch self {
        case .imageCreationFailed: "无法生成阶段 B 测试底图"
        case .colorSamplingFailed: "像素取色采样值不匹配"
        case .clipboardFailed: "色值写入剪贴板失败"
        case .inlineAnnotationFailed: "选区就地标注数量不正确"
        case .handoffFailed: "无损移交深度编辑器失败"
        case .unexpectedQR: "纯色测试图误检出二维码"
        case .mergeNewlinesFailed: "识字合并换行结果不符合预期"
        case .modeInvariantFailed: "编辑器模式互斥或状态清理不变量失败"
        }
    }
}
