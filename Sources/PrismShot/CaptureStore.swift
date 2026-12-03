import AppKit
import AnnotationEditorKit
import Carbon.HIToolbox
import CaptureKitEngine
import CoreFoundationKit
import Foundation
import OutputAndCloudKit
import SwiftUI
import VisionIntelKit

@MainActor
final class CaptureStore: ObservableObject {
    static let shared = CaptureStore()

    @Published var previewImage: NSImage?
    @Published var editor: EditorStore?
    @Published var status = "选择一种真实截图方式开始"
    @Published var isCapturing = false
    @Published var canCopyOrSave = false
    @Published var delaySeconds = 3
    @Published var detectedBarcodes: [BarcodeResult] = []

    private var captured: CapturedImage?
    private let session = CaptureSessionController()
    let delayedCapture = DelayedCaptureCoordinator()
    let pinnedManager = PinnedWindowManager()
    let quickOCR = QuickOCRController()
    private let editorWindow = EditorWindowController()
    private let hotKeys = HotKeyManager()
    private(set) var hasCompletedCurrentSession = false

    var isEditorWindowVisible: Bool {
        editorWindow.allNonPanelWindow?.isVisible == true
    }

    var isVerificationRun: Bool {
        CommandLine.arguments.contains("--stage1-self-test")
            || CommandLine.arguments.contains("--area-self-test")
            || CommandLine.arguments.contains("--window-self-test")
            || CommandLine.arguments.contains("--repeat-self-test")
    }

    func registerHotKeys() {
        let areaStatus = hotKeys.register(
            action: .captureArea,
            keyCode: UInt32(kVK_ANSI_P),
            modifiers: UInt32(controlKey | optionKey | cmdKey)
        ) { [weak self] in
            Task { @MainActor in await self?.captureArea() }
        }
        if areaStatus != noErr {
            status = "区域截图热键注册失败，OSStatus \(areaStatus)"
        }

        let ocrStatus = hotKeys.register(
            action: .quickOCR,
            keyCode: UInt32(kVK_ANSI_O),
            modifiers: UInt32(controlKey | optionKey | cmdKey)
        ) { [weak self] in
            Task { @MainActor in await self?.captureQuickOCR() }
        }
        if ocrStatus != noErr {
            status = "截图识字热键注册失败，OSStatus \(ocrStatus)"
        }
    }

    func captureArea() async {
        if isVerificationRun {
            await performCapture(openEditorOnSuccess: false) { [session] in
                try await session.captureRegion()
            }
            return
        }

        guard !isCapturing else { return }
        isCapturing = true
        status = "正在准备区域截图…"
        do {
            try ensurePermission()
            hideMainWindow()
            try await Task.sleep(for: .milliseconds(180))
            let outcome = try await session.captureInteractiveSession()
            await handleInteractiveOutcome(outcome)
        } catch CaptureError.cancelled {
            status = "已取消截图"
        } catch {
            status = error.localizedDescription
        }
        isCapturing = false
    }

    func captureQuickOCR(autoTranslate: Bool = false) async {
        guard !isCapturing else { return }
        isCapturing = true
        status = autoTranslate ? "请框选需要翻译的区域…" : "请框选需要识别文字的区域…"
        do {
            try ensurePermission()
            hideMainWindow()
            try await Task.sleep(for: .milliseconds(180))
            let quick = try await session.captureQuickRegion()
            quickOCR.present(image: quick.captured.image, near: quick.screenRect, autoTranslate: autoTranslate)
            status = autoTranslate ? "正在识别并翻译选中区域" : "正在识别选中区域文字"
        } catch CaptureError.cancelled {
            status = "已取消截图识字"
        } catch {
            status = error.localizedDescription
        }
        isCapturing = false
    }

    func runEditorOCR(autoTranslate: Bool) {
        guard let editor else { return }
        let baseImage = editor.document.image
        let targetImage: CGImage
        if let pendingCrop = editor.pendingCrop {
            let inset = editor.document.backdrop?.padding ?? 0
            let baseRect = pendingCrop.offsetBy(dx: -inset, dy: -inset)
            if let crop = PixelCropper.cropRect(
                localRect: ScreenRect(x: baseRect.minX, y: baseRect.minY, width: baseRect.width, height: baseRect.height),
                scale: editor.document.scale,
                imageWidth: baseImage.width,
                imageHeight: baseImage.height
            ),
               let cropped = baseImage.cropping(to: CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)) {
                targetImage = cropped
            } else {
                targetImage = baseImage
            }
        } else {
            targetImage = baseImage
        }
        let anchorRect = editorWindow.allNonPanelWindow?.frame ?? .zero
        quickOCR.present(
            image: targetImage,
            near: anchorRect,
            autoTranslate: autoTranslate,
            preferSideAnchor: true
        )
    }

    func captureFullScreen() async {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main,
              let displayID = Self.displayID(for: screen) else {
            status = "无法确定光标所在显示器"
            return
        }
        await performCapture(openEditorOnSuccess: !isVerificationRun) {
            try await CaptureService.captureDisplay(id: displayID)
        }
    }

    func captureDelayed(seconds: Int? = nil) async {
        let targetSeconds = seconds ?? delaySeconds
        delaySeconds = targetSeconds
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else {
            status = "无法确定延时截图的目标显示器"
            return
        }
        await performCapture(openEditorOnSuccess: !isVerificationRun) { [delayedCapture] in
            try await delayedCapture.capture(after: targetSeconds, screen: screen)
        }
    }

    func captureWindow() async {
        await performCapture(openEditorOnSuccess: !isVerificationRun) { [session] in
            try await session.captureWindowSelection()
        }
    }

    func repeatPreviousRegion() async {
        await performCapture(openEditorOnSuccess: !isVerificationRun) {
            try await CaptureService.repeatPreviousRegion()
        }
    }

    private func handleInteractiveOutcome(_ outcome: InteractiveCaptureOutcome) async {
        switch outcome {
        case .cancelled:
            status = "已取消截图"
        case .copiedColor(let colorText):
            status = "已复制色值 \(colorText) 到剪贴板"
        case .copy(let capturedImage, let inlineEditor):
            present(capturedImage, existingEditor: inlineEditor)
            await copyImage()
        case .save(let capturedImage, let inlineEditor):
            present(capturedImage, existingEditor: inlineEditor)
            await saveImage()
        case .pin(let capturedImage, let inlineEditor):
            present(capturedImage, existingEditor: inlineEditor)
            await pinCurrentImage()
        case .deepEdit(let capturedImage, let inlineEditor, let qrResults):
            present(capturedImage, existingEditor: inlineEditor, barcodes: qrResults)
            showMainWindow()
        }
    }

    func copyImage() async {
        status = "正在后台合成并复制图片"
        do {
            guard let output = try await outputImage() else { return }
            try await ImageOutputService.copyToPasteboard(image: output.image, scale: output.scale)
            hasCompletedCurrentSession = true
            status = "已复制编辑后的真实图片到剪贴板"
        } catch {
            status = "复制失败：\(error.localizedDescription)"
        }
    }

    func saveImage() async {
        status = "正在准备保存图片"
        do {
            guard let output = try await outputImage() else { return }
            let url = try await ImageOutputService.saveWithPanel(
                image: output.image,
                scale: output.scale
            )
            hasCompletedCurrentSession = true
            status = "已保存：\(url.lastPathComponent)"
        } catch ImageOutputError.saveCancelled {
            status = "已取消保存"
        } catch {
            status = "保存失败：\(error.localizedDescription)"
        }
    }

    func pinCurrentImage() async {
        status = "正在后台合成并置顶图片"
        do {
            guard let output = try await outputImage() else { return }
            pinnedManager.pin(image: output.image, scale: output.scale)
            hasCompletedCurrentSession = true
            status = "已置顶编辑后的图片；双击或点右上角 × 关闭，右键更多操作"
        } catch {
            status = "置顶失败：\(error.localizedDescription)"
        }
    }

    var pinnedCount: Int {
        pinnedManager.panelCount
    }

    func closeAllPinned() {
        pinnedManager.closeAll()
        status = "已关闭全部置顶贴图"
    }

    func copyBarcode(_ result: BarcodeResult) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(result.payload, forType: .string) {
            status = "已复制二维码内容"
        }
    }

    func openBarcodeLink(_ result: BarcodeResult) {
        guard let url = BarcodeLinkPolicy.validatedWebURL(from: result.payload) else {
            status = "该内容不是有效的 HTTP/HTTPS 链接"
            return
        }
        NSWorkspace.shared.open(url)
        status = "已交给系统浏览器打开链接"
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func showMainWindow() {
        hasCompletedCurrentSession = false
        editorWindow.show(store: self)
    }

    private func performCapture(
        openEditorOnSuccess: Bool,
        _ operation: @MainActor () async throws -> CapturedImage
    ) async {
        guard !isCapturing else { return }
        isCapturing = true
        status = "正在准备真实截图"
        var succeeded = false
        do {
            try ensurePermission()
            hideMainWindow()
            try await Task.sleep(for: .milliseconds(180))
            let result = try await operation()
            present(result)
            succeeded = true
        } catch CaptureError.cancelled {
            status = "已取消截图"
            finishVerificationIfNeeded(success: false)
        } catch {
            status = error.localizedDescription
            finishVerificationIfNeeded(success: false)
        }
        isCapturing = false
        if !isVerificationRun && (openEditorOnSuccess || !succeeded) {
            showMainWindow()
        }
    }

    private func present(
        _ result: CapturedImage,
        existingEditor: EditorStore? = nil,
        barcodes: [BarcodeResult]? = nil
    ) {
        hasCompletedCurrentSession = false
        captured = result
        if let existingEditor {
            existingEditor.resetZoomToFit()
            editor = existingEditor
        } else {
            editor = EditorStore(document: AnnotationDocument(
                image: result.image,
                scale: result.scale
            ))
        }
        let logical = ScreenCoordinateMapper.logicalSize(
            pixelWidth: result.image.width,
            pixelHeight: result.image.height,
            scale: result.scale
        )
        previewImage = NSImage(
            cgImage: result.image,
            size: NSSize(width: logical.width, height: logical.height)
        )
        canCopyOrSave = true
        status = "\(result.sourceName)：\(result.image.width)×\(result.image.height) px"

        if let barcodes {
            detectedBarcodes = barcodes
        } else {
            detectedBarcodes = []
            let imageToScan = result.image
            Task { @MainActor [weak self] in
                let found = (try? await BarcodeService.detect(image: imageToScan)) ?? []
                if self?.captured?.image === imageToScan {
                    self?.detectedBarcodes = found
                }
            }
        }
        finishVerificationIfNeeded(success: true)
    }

    private func ensurePermission() throws {
        guard CaptureService.preflight() else {
            _ = CaptureService.requestPermission()
            showMainWindow()
            status = "请在系统设置中允许 PrismShot 屏幕录制，授权后重新启动再截图"
            throw CaptureError.screenRecordingPermissionMissing
        }
    }

    private func hideMainWindow() {
        editorWindow.hide()
        for window in NSApp.windows where !(window is NSPanel) {
            window.orderOut(nil)
        }
    }

    func loadEditorUIVerification() {
        let url = URL(fileURLWithPath: "/tmp/prismshot-stage1-fullscreen.png")
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            status = "缺少由真实全屏截图生成的编辑器验证输入"
            return
        }
        present(CapturedImage(
            image: image,
            scale: 2,
            displayID: nil,
            sourceName: "真实截图编辑器验证",
            elapsed: nil
        ))
        editor?.tool = .arrow
        status = "编辑器 UI 自动验证：正在执行画布手势"
        showMainWindow()
        Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(1))
                guard let editor, let canvas = EditorCanvasView.verificationCanvas else {
                    throw VerificationError.canvasUnavailable
                }
                let size = editor.document.canvasSize
                canvas.performVerificationDrag(
                    from: CGPoint(x: size.width * 0.2, y: size.height * 0.2),
                    to: CGPoint(x: size.width * 0.6, y: size.height * 0.55)
                )
                let count = editor.document.annotations.count
                editor.undo()
                let undoCount = editor.document.annotations.count
                editor.redo()
                let redoCount = editor.document.annotations.count
                let rendered = try await AnnotationRenderer.renderOffscreen(document: editor.document)
                try await ImageOutputService.saveForVerification(
                    image: rendered,
                    scale: editor.document.scale,
                    url: URL(fileURLWithPath: "/tmp/prismshot-stage2-ui-editor.png")
                )
                try await ImageOutputService.copyToPasteboard(
                    image: rendered,
                    scale: editor.document.scale
                )
                let message = "画布手势驱动标注数：\(count)，撤销后：\(undoCount)，重做后：\(redoCount)\n"
                try message.write(
                    to: URL(fileURLWithPath: "/tmp/prismshot-stage2-ui-verification.log"),
                    atomically: true,
                    encoding: .utf8
                )
            } catch {
                try? "编辑器 UI 验证失败：\(error.localizedDescription)\n".write(
                    to: URL(fileURLWithPath: "/tmp/prismshot-stage2-ui-verification.log"),
                    atomically: true,
                    encoding: .utf8
                )
            }
            NSApp.terminate(nil)
        }
    }

    func runEditorSelfTest() async {
        await captureFullScreen()
        do {
            guard let editor else {
                throw VerificationError.invalidState("编辑器未获得真实截图")
            }
            let size = editor.document.canvasSize
            editor.addAnnotation(Annotation(
                kind: .arrow,
                start: CGPoint(x: size.width * 0.1, y: size.height * 0.1),
                end: CGPoint(x: size.width * 0.42, y: size.height * 0.32),
                lineWidth: 6
            ))
            editor.addAnnotation(Annotation(
                kind: .rectangle,
                start: CGPoint(x: size.width * 0.52, y: size.height * 0.12),
                end: CGPoint(x: size.width * 0.78, y: size.height * 0.34),
                color: RGBAColor(red: 0.1, green: 0.5, blue: 0.95),
                lineWidth: 5
            ))
            editor.addAnnotation(Annotation(
                kind: .ellipse,
                start: CGPoint(x: size.width * 0.78, y: size.height * 0.36),
                end: CGPoint(x: size.width * 0.92, y: size.height * 0.54),
                color: RGBAColor(red: 0.1, green: 0.75, blue: 0.35),
                lineWidth: 4
            ))
            editor.addAnnotation(Annotation(
                kind: .text,
                start: CGPoint(x: size.width * 0.1, y: size.height * 0.48),
                end: CGPoint(x: size.width * 0.48, y: size.height * 0.48 + 42),
                text: "PrismShot 真实编辑器",
                textSize: 32
            ))
            editor.addAnnotation(Annotation(
                kind: .blur,
                start: CGPoint(x: size.width * 0.58, y: size.height * 0.48),
                end: CGPoint(x: size.width * 0.82, y: size.height * 0.66),
                blurIntensity: 1.0
            ))
            guard editor.document.annotations.count == 5 else {
                throw VerificationError.invalidState("标注数量不是预期的 5")
            }

            let originalSize = editor.document.canvasSize
            try await saveRendered(editor, path: "/tmp/prismshot-stage2-annotated.png")

            editor.rotate()
            if let errorMessage = editor.errorMessage {
                throw VerificationError.invalidState(errorMessage)
            }
            let rotatedSize = editor.document.canvasSize
            guard rotatedSize.width == originalSize.height,
                  rotatedSize.height == originalSize.width else {
                throw VerificationError.invalidState("旋转尺寸不符合预期")
            }
            try await saveRendered(editor, path: "/tmp/prismshot-stage2-rotated.png")

            editor.undo()
            let undoSize = editor.document.canvasSize
            guard undoSize == originalSize else {
                throw VerificationError.invalidState("撤销没有恢复原尺寸")
            }
            editor.redo()
            editor.pendingCrop = CGRect(
                x: 10,
                y: 10,
                width: max(2, editor.document.canvasSize.width - 20),
                height: max(2, editor.document.canvasSize.height - 20)
            )
            editor.applyCrop()
            if let errorMessage = editor.errorMessage {
                throw VerificationError.invalidState(errorMessage)
            }
            let final = try await AnnotationRenderer.renderOffscreen(document: editor.document)
            try await ImageOutputService.saveForVerification(
                image: final,
                scale: editor.document.scale,
                url: URL(fileURLWithPath: "/tmp/prismshot-stage2-editor.png")
            )
            try await ImageOutputService.copyToPasteboard(
                image: final,
                scale: editor.document.scale
            )
            status = "编辑器自动验证：原图 \(Int(originalSize.width))×\(Int(originalSize.height))，旋转 \(Int(rotatedSize.width))×\(Int(rotatedSize.height))，撤销 \(Int(undoSize.width))×\(Int(undoSize.height))，最终 \(final.width)×\(final.height) px"
            try (status + "\n").write(
                to: URL(fileURLWithPath: "/tmp/prismshot-stage2-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            status = "编辑器自动验证失败：\(error.localizedDescription)"
            try? (status + "\n").write(
                to: URL(fileURLWithPath: "/tmp/prismshot-stage2-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            NSApp.terminate(nil)
        }
    }

    private func saveRendered(_ editor: EditorStore, path: String) async throws {
        let rendered = try await AnnotationRenderer.renderOffscreen(document: editor.document)
        try await ImageOutputService.saveForVerification(
            image: rendered,
            scale: editor.document.scale,
            url: URL(fileURLWithPath: path)
        )
    }

    private func outputImage() async throws -> (image: CGImage, scale: Double)? {
        if let editor {
            editor.commitPendingInlineTextIfNeeded()
            let document = editor.document
            return (
                try await AnnotationRenderer.renderOffscreen(document: document),
                document.scale
            )
        }
        if let captured {
            return (captured.image, captured.scale)
        }
        return nil
    }

    private func finishVerificationIfNeeded(success: Bool) {
        guard isVerificationRun else { return }
        Task { @MainActor in
            await finishVerification(success: success)
        }
    }

    private func finishVerification(success: Bool) async {
        var message = success ? status : "验证失败或取消：\(status)"
        if success, let captured {
            do {
                let tag: String
                if CommandLine.arguments.contains("--area-self-test") {
                    tag = "area"
                } else if CommandLine.arguments.contains("--window-self-test") {
                    tag = "window"
                } else if CommandLine.arguments.contains("--repeat-self-test") {
                    tag = "repeat"
                } else {
                    tag = "fullscreen"
                }
                try await ImageOutputService.saveForVerification(
                    image: captured.image,
                    scale: captured.scale,
                    url: URL(fileURLWithPath: "/tmp/prismshot-stage1-\(tag).png")
                )
                try await ImageOutputService.copyToPasteboard(
                    image: captured.image,
                    scale: captured.scale
                )
            } catch {
                message = "输出验证失败：\(error.localizedDescription)"
            }
        }
        try? (message + "\n").write(
            to: URL(fileURLWithPath: "/tmp/prismshot-stage1-verification.log"),
            atomically: true,
            encoding: .utf8
        )
        try? await Task.sleep(for: .milliseconds(300))
        NSApp.terminate(nil)
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

private enum VerificationError: LocalizedError {
    case canvasUnavailable
    case invalidState(String)

    var errorDescription: String? {
        switch self {
        case .canvasUnavailable: "未找到真实编辑器画布"
        case .invalidState(let message): message
        }
    }
}
