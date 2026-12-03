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
public final class CaptureStore: ObservableObject {
    public static let shared = CaptureStore()

    @Published public var previewImage: NSImage?
    @Published public var editor: EditorStore?
    @Published public var status = "选择一种真实截图方式开始"
    @Published public var isCapturing = false
    @Published public var canCopyOrSave = false
    @Published public var delaySeconds = 3
    @Published public var detectedBarcodes: [BarcodeResult] = []

    private var captured: CapturedImage?
    private let session = CaptureSessionController()
    public let delayedCapture = DelayedCaptureCoordinator()
    public let pinnedManager = PinnedWindowManager()
    let quickOCR = QuickOCRController()
    private let editorWindow = EditorWindowController()
    private let hotKeys = HotKeyManager()
    private(set) var hasCompletedCurrentSession = false

    private init() {
        pinnedManager.onTranslateText = { [weak self] text, anchorRect in
            self?.translateText(text, near: anchorRect)
        }
        pinnedManager.onTranslateImage = { [weak self] image, anchorRect in
            self?.quickOCR.present(image: image, near: anchorRect, autoTranslate: true, preferSideAnchor: true)
            self?.status = "正在离线翻译置顶图片"
        }
    }

    var isEditorWindowVisible: Bool {
        editorWindow.allNonPanelWindow?.isVisible == true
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

        let translateStatus = hotKeys.register(
            action: .quickTranslate,
            keyCode: UInt32(kVK_ANSI_T),
            modifiers: UInt32(controlKey | optionKey | cmdKey)
        ) { [weak self] in
            Task { @MainActor in await self?.captureQuickOCR(autoTranslate: true) }
        }
        if translateStatus != noErr {
            status = "截图翻译热键注册失败，OSStatus \(translateStatus)"
        }
    }

    func captureArea() async {
        guard !isCapturing else { return }
        isCapturing = true
        status = "正在准备区域截图…"
        do {
            try ensurePermission()
            hideMainWindow()
            try await Task.sleep(for: .milliseconds(35))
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
            try await Task.sleep(for: .milliseconds(35))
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
        let anchorRect = editorWindow.allNonPanelWindow?.frame ?? .zero
        if autoTranslate {
            let selected = editor.liveTextSelectedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !selected.isEmpty {
                translateText(selected, near: anchorRect)
                return
            }
        }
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
        quickOCR.present(
            image: targetImage,
            near: anchorRect,
            autoTranslate: autoTranslate,
            preferSideAnchor: true
        )
    }

    public func translateText(_ text: String, near anchorRect: NSRect = .zero) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            status = "选中内容中没有可翻译的文字"
            return
        }
        quickOCR.presentText(trimmed, near: anchorRect)
        status = "正在离线翻译文字"
    }

    func captureFullScreen() async {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main,
              let displayID = Self.displayID(for: screen) else {
            status = "无法确定光标所在显示器"
            return
        }
        await performCapture(openEditorOnSuccess: true) {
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
        await performCapture(openEditorOnSuccess: true) { [delayedCapture] in
            try await delayedCapture.capture(after: targetSeconds, screen: screen)
        }
    }

    func captureWindow() async {
        await performCapture(openEditorOnSuccess: true) { [session] in
            try await session.captureWindowSelection()
        }
    }

    func repeatPreviousRegion() async {
        await performCapture(openEditorOnSuccess: true) {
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
        case .quickOCR(let capturedImage, let screenRect, let autoTranslate):
            quickOCR.present(image: capturedImage.image, near: screenRect, autoTranslate: autoTranslate)
            status = autoTranslate ? "正在识别并翻译选中区域" : "正在识别选中区域文字"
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
            hideMainWindow()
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
            hideMainWindow()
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
            hideMainWindow()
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

    public func copyBarcode(_ result: BarcodeResult) {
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

    public func showMainWindow() {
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
            try await Task.sleep(for: .milliseconds(35))
            let result = try await operation()
            present(result)
            succeeded = true
        } catch CaptureError.cancelled {
            status = "已取消截图"
        } catch {
            status = error.localizedDescription
        }
        isCapturing = false
        if openEditorOnSuccess || !succeeded {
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
        editor?.onTranslateLiveText = { [weak self] text in
            guard let self else { return }
            let anchor = self.editorWindow.allNonPanelWindow?.frame ?? .zero
            self.translateText(text, near: anchor)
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
    }

    private func ensurePermission() throws {
        guard CaptureService.preflight() else {
            _ = CaptureService.requestPermission()
            showMainWindow()
            status = "请在系统设置中允许 AirCap 屏幕录制，授权后重新启动再截图"
            throw CaptureError.screenRecordingPermissionMissing
        }
    }

    private func hideMainWindow() {
        editorWindow.hide()
        for window in NSApp.windows where !(window is NSPanel) {
            window.orderOut(nil)
        }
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

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
