import AppKit
import AnnotationEditorKit
import Carbon.HIToolbox
import CaptureKitEngine
import CoreFoundationKit
import Foundation
import OutputAndCloudKit
import SwiftUI
import TranslationKit
import VisionIntelKit

@MainActor
public final class CaptureStore: ObservableObject {
    public static let shared = CaptureStore()

    @Published public var editor: EditorStore?
    @Published public var status = "选择一种真实截图方式开始"
    @Published public var isCapturing = false
    @Published public var canCopyOrSave = false
    @Published public var delaySeconds = 3
    @Published public var detectedBarcodes: [BarcodeResult] = []

    typealias DocumentRenderHandler = @Sendable (AnnotationDocument) async throws -> CGImage
    typealias TranslationCompositeHandler = @Sendable (CGImage, [TranslatedTextBlock], Double, Double) async throws -> CGImage
    typealias PasteboardCopyHandler = @MainActor (CGImage, Double) async throws -> Void

    private var captured: CapturedImage?
    private let session = CaptureSessionController()
    public let delayedCapture = DelayedCaptureCoordinator()
    public let scrollingCoordinator = ScrollingCaptureCoordinator()
    public let pinnedManager = PinnedWindowManager()
    private let editorWindow = EditorWindowController()
    private let hotKeys = HotKeyManager()
    private var barcodeScanTask: Task<Void, Never>?
    private(set) var hasCompletedCurrentSession = false

    var documentRenderHandler: DocumentRenderHandler = { doc in
        try await AnnotationRenderer.renderOffscreen(document: doc)
    }
    var translationCompositeHandler: TranslationCompositeHandler = { base, blocks, inset, scale in
        try await CaptureStore.compositeTranslationOffscreen(base: base, blocks: blocks, inset: inset, scale: scale)
    }
    var pasteboardCopyHandler: PasteboardCopyHandler = { image, scale in
        try await ImageOutputService.copyToPasteboard(image: image, scale: scale)
    }

    @concurrent
    private static func compositeTranslationOffscreen(
        base: CGImage,
        blocks: [TranslatedTextBlock],
        inset: Double,
        scale: Double
    ) async throws -> CGImage {
        try TranslationOverlayRenderer.renderCompositeImage(base: base, blocks: blocks, imageInset: inset, scale: scale)
    }

    func resetOutputHandlersToDefault() {
        documentRenderHandler = { doc in
            try await AnnotationRenderer.renderOffscreen(document: doc)
        }
        translationCompositeHandler = { base, blocks, inset, scale in
            try await CaptureStore.compositeTranslationOffscreen(base: base, blocks: blocks, inset: inset, scale: scale)
        }
        pasteboardCopyHandler = { image, scale in
            try await ImageOutputService.copyToPasteboard(image: image, scale: scale)
        }
    }

    func resetSessionFlagForTesting() {
        hasCompletedCurrentSession = false
    }

    private init() {
        pinnedManager.onOpenInEditor = { [weak self] image, scale in
            guard let self else { return }
            self.present(CapturedImage(image: image, scale: scale, displayID: nil, sourceName: "贴图编辑", elapsed: nil))
            self.showMainWindow()
        }
        editorWindow.onWindowWillClose = { [weak self] in self?.handleEditorSessionEnded() }
        pinnedManager.onAllPanelsClosed = { [weak self] in self?.handleAllPinnedClosed() }
    }
    var isEditorWindowVisible: Bool { editorWindow.allNonPanelWindow?.isVisible == true }
    var pinnedCount: Int { pinnedManager.panelCount }

    func registerHotKeys() {
        for action in HotKeyAction.configurableActions {
            hotKeys.unregister(action: action)
        }
        var statuses: [HotKeyAction: OSStatus] = [:]
        for action in HotKeyAction.configurableActions {
            guard let binding = AppPreferences.shared.hotKeys[action] else { continue }
            let st = hotKeys.register(action: action, keyCode: binding.keyCode, modifiers: binding.carbonModifiers) { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.performHotKeyAction(action)
                }
            }
            statuses[action] = st
            if st != noErr {
                status = "\(action.displayTitle)热键注册失败，OSStatus \(st)"
            }
        }
        AppPreferences.shared.hotKeyStatuses = statuses
    }

    private func performHotKeyAction(_ action: HotKeyAction) async {
        switch action {
        case .captureArea: await captureArea()
        case .quickOCR: await captureQuickOCR(autoTranslate: false)
        case .captureFullScreen: await captureFullScreen()
        case .captureWindow: await captureWindow()
        case .captureScrolling: await captureScrolling()
        case .cancelScrolling: break
        }
    }

    func captureArea() async {
        await runCaptureSession(prepareStatus: "正在准备区域截图…", cancelStatus: "已取消截图", showMainWindowAfter: false) {
            await handleInteractiveOutcome(try await session.captureInteractiveSession())
        }
    }

    func captureQuickOCR(autoTranslate: Bool = false) async {
        await runCaptureSession(prepareStatus: autoTranslate ? "请框选需要翻译的区域…" : "请框选需要识别文字的区域…", cancelStatus: "已取消截图识字", showMainWindowAfter: false) {
            let quick = try await session.captureQuickRegion()
            pinnedManager.present(image: quick.captured.image, scale: quick.captured.scale, anchorRect: quick.screenRect, mode: autoTranslate ? .translation : .liveText)
            status = autoTranslate ? "正在原图离线翻译选中区域" : "已在原图启用实况选字"
        }
    }

    func captureFullScreen() async {
        guard let scr = activeCursorScreen(), let id = (scr.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
            status = "无法确定光标所在显示器"
            return
        }
        await performCapture { try await CaptureService.captureDisplay(id: id) }
    }

    func captureDelayed(seconds: Int? = nil) async {
        let targetSec = seconds ?? delaySeconds
        delaySeconds = targetSec
        await runCaptureSession(prepareStatus: "请框选延时截图区域（按空格全屏）…", cancelStatus: "已取消延时截图", showMainWindowAfter: false) {
            let target = try await session.captureDelayedTarget(seconds: targetSec)
            let scr = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == target.displayID
            }) ?? activeCursorScreen()
            guard let scr else { throw CaptureError.noDisplay }
            status = target.localCGRect != nil ? "\(targetSec) 秒后截取选中区域…" : "\(targetSec) 秒后截取全屏…"
            let result = try await delayedCapture.capture(
                after: targetSec,
                screen: scr,
                displayID: target.displayID,
                localRect: target.localCGRect,
                selectionScreenRect: target.screenRect
            )
            present(result)
            showMainWindow()
        }
    }

    func captureWindow() async {
        let ignoreShadows = AppPreferences.shared.removeWindowShadow
        await performCapture { [session] in try await session.captureWindowSelection(ignoreShadows: ignoreShadows) }
    }

    func captureScrolling() async {
        await runCaptureSession(prepareStatus: "请框选需要滚动长截图的区域…", cancelStatus: "已取消滚动长截图", showMainWindowAfter: false) {
            let target = try await session.captureScrollingRegion()
            let outcome = try await scrollingCoordinator.capture(target: target, hotKeyManager: hotKeys)
            await handleScrollingOutcome(outcome)
        }
    }

    private func activeCursorScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
    }

    private func runCaptureSession(prepareStatus: String, cancelStatus: String, showMainWindowAfter: Bool, _ body: () async throws -> Void) async {
        guard !isCapturing else { return }
        isCapturing = true
        status = prepareStatus
        var succeeded = false
        do {
            try ensurePermission()
            hideMainWindow()
            try await Task.sleep(for: .milliseconds(35))
            try await body()
            succeeded = true
        }
        catch CaptureError.cancelled { status = cancelStatus }
        catch { status = error.localizedDescription }
        isCapturing = false
        if showMainWindowAfter && (!succeeded || editor != nil) { showMainWindow() }
    }

    private func performCapture(_ operation: @MainActor () async throws -> CapturedImage) async {
        await runCaptureSession(prepareStatus: "正在准备真实截图", cancelStatus: "已取消截图", showMainWindowAfter: true) {
            present(try await operation())
        }
    }

    func handleScrollingOutcome(_ outcome: ScrollingCaptureOutcome) async {
        switch outcome {
        case .copy(let result):
            present(result, scanBarcodes: false)
            let copied = await copyImage()
            if !copied {
                showMainWindow()
            }
        case .save(let result):
            present(result, scanBarcodes: false)
            await saveImage()
            if !isEditorWindowVisible && !hasCompletedCurrentSession {
                handleEditorSessionEnded()
            }
        case .edit(let result):
            present(result)
            showMainWindow()
        }
    }

    func handleInteractiveOutcome(_ outcome: InteractiveCaptureOutcome) async {
        switch outcome {
        case .cancelled:
            status = "已取消截图"
            if !isEditorWindowVisible && pinnedCount == 0 { PixelColorSampler.clearCache() }
        case .copiedColor(let text):
            status = "已复制色值 \(text) 到剪贴板"
            if !isEditorWindowVisible && pinnedCount == 0 { PixelColorSampler.clearCache() }
        case .copy(let img, let ed):
            present(img, existingEditor: ed, scanBarcodes: false)
            let copied = await copyImage()
            if !copied {
                showMainWindow()
            }
        case .save(let img, let ed):
            present(img, existingEditor: ed, scanBarcodes: false)
            await saveImage()
        case .pin(let img, let ed, let screenRect):
            present(img, existingEditor: ed, scanBarcodes: false)
            await pinCurrentImage(anchorRect: screenRect.isEmpty ? nil : screenRect)
        case .deepEdit(let img, let ed, let qr):
            present(img, existingEditor: ed, barcodes: qr)
            showMainWindow()
        case .startScrolling(let target):
            do {
                let outcome = try await scrollingCoordinator.capture(target: target, hotKeyManager: hotKeys)
                await handleScrollingOutcome(outcome)
            } catch CaptureError.cancelled {
                status = "已取消滚动长截图"
            } catch {
                status = error.localizedDescription
            }
        }
    }

    @discardableResult
    func copyImage() async -> Bool {
        status = "正在后台合成并复制图片"
        do {
            guard let out = try await outputImage() else { return false }
            try await pasteboardCopyHandler(out.image, out.scale)
            hasCompletedCurrentSession = true
            hideMainWindow()
            handleEditorSessionEnded()
            status = "已复制到剪贴板"
            return true
        } catch {
            let message = "复制失败：\(error.localizedDescription)"
            status = message
            editor?.errorMessage = message
            return false
        }
    }
    func saveImage() async {
        do {
            status = "正在准备保存图片"
            guard let out = try await outputImage() else { return }
            let prefs = AppPreferences.shared
            let url: URL
            if prefs.autoSaveEnabled, let dir = prefs.autoSaveDirectoryURL {
                url = try await ImageOutputService.saveDirectly(
                    image: out.image,
                    scale: out.scale,
                    format: prefs.exportFormat,
                    quality: prefs.exportQuality,
                    filenameTemplate: prefs.filenameTemplate,
                    directory: dir
                )
            } else {
                url = try await ImageOutputService.saveWithPanel(
                    image: out.image,
                    scale: out.scale,
                    format: prefs.exportFormat,
                    quality: prefs.exportQuality,
                    filenameTemplate: prefs.filenameTemplate,
                    initialDirectory: prefs.autoSaveDirectoryURL
                )
            }
            hasCompletedCurrentSession = true
            hideMainWindow()
            handleEditorSessionEnded()
            status = "已保存：\(url.lastPathComponent)"
        } catch ImageOutputError.saveCancelled { status = "已取消保存" }
        catch { status = "保存失败：\(error.localizedDescription)" }
    }
    func pinCurrentImage(anchorRect: NSRect? = nil) async {
        await performOutput(prepareStatus: "正在后台合成并置顶图片", errorPrefix: "置顶失败") { img, scale in
            pinnedManager.present(image: img, scale: scale, anchorRect: anchorRect, mode: .standard)
            return "已置顶编辑后的图片；双击或点左上角 × 关闭，右键更多操作"
        }
    }

    private func performOutput(prepareStatus: String, errorPrefix: String, deliver: (CGImage, Double) async throws -> String) async {
        status = prepareStatus
        do {
            guard let out = try await outputImage() else { return }
            let done = try await deliver(out.image, out.scale)
            hasCompletedCurrentSession = true
            hideMainWindow()
            handleEditorSessionEnded()
            status = done
        } catch { status = "\(errorPrefix)：\(error.localizedDescription)" }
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
    func openScreenRecordingSettings() { if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) } }
    public func showMainWindow() {
        hasCompletedCurrentSession = false
        editorWindow.show(store: self)
    }

    private func present(_ result: CapturedImage, existingEditor: EditorStore? = nil, barcodes: [BarcodeResult]? = nil, scanBarcodes: Bool = true) {
        barcodeScanTask?.cancel()
        barcodeScanTask = nil
        hasCompletedCurrentSession = false
        captured = result
        if let existingEditor {
            existingEditor.resetZoomToFit()
            editor = existingEditor
        } else {
            editor = EditorStore(document: AnnotationDocument(image: result.image, scale: result.scale))
        }
        canCopyOrSave = true
        status = "\(result.sourceName)：\(result.image.width)×\(result.image.height) px"
        if let barcodes {
            detectedBarcodes = barcodes
            return
        }
        detectedBarcodes = []
        guard scanBarcodes else { return }
        let img = result.image
        barcodeScanTask = Task { @MainActor [weak self] in
            let found = (try? await BarcodeService.detect(image: img)) ?? []
            guard !Task.isCancelled else { return }
            if self?.captured?.image === img { self?.detectedBarcodes = found }
        }
    }

    private func ensurePermission() throws {
        guard CaptureService.preflight() else {
            PermissionOnboardingWindowController.shared.show()
            status = "请在引导窗口中开启屏幕录制权限"
            throw CaptureError.screenRecordingPermissionMissing
        }
    }
    private func hideMainWindow() {
        editorWindow.hide()
        NSApp?.windows.filter { !($0 is NSPanel) }.forEach { $0.orderOut(nil) }
    }

    func handleEditorSessionEnded() {
        barcodeScanTask?.cancel()
        barcodeScanTask = nil
        editor = nil
        captured = nil
        detectedBarcodes = []
        canCopyOrSave = false
        if pinnedCount == 0 {
            purgeAllSensitiveCaches()
        } else {
            purgeRenderAndSamplingCaches()
        }
    }

    private func handleAllPinnedClosed() {
        guard !isEditorWindowVisible else { return }
        editor = nil
        captured = nil
        detectedBarcodes = []
        canCopyOrSave = false
        purgeAllSensitiveCaches()
    }

    private func purgeRenderAndSamplingCaches() {
        AnnotationRenderer.clearRenderCaches()
        PixelColorSampler.clearCache()
    }

    private func purgeAllSensitiveCaches() {
        purgeRenderAndSamplingCaches()
        OCRService.clearCache()
        TranslationService.clearCache()
        LiveTextService.clearCache()
    }

    private func outputImage() async throws -> (image: CGImage, scale: Double)? {
        if let editor {
            editor.commitPendingInlineTextIfNeeded()
            let doc = editor.document
            let scale = doc.scale
            let translationInset = doc.backdrop?.padding ?? 0
            let translationBlocks: [TranslatedTextBlock] = (editor.isTranslationActive && !editor.translationStore.showingOriginal)
                ? editor.translationStore.blocks
                : []
            var rendered = try await documentRenderHandler(doc)
            if !translationBlocks.isEmpty {
                rendered = try await translationCompositeHandler(rendered, translationBlocks, translationInset, scale)
            }
            return (rendered, scale)
        }
        return captured.map { ($0.image, $0.scale) }
    }
}
