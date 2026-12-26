import AppKit
import AnnotationEditorKit
import Carbon.HIToolbox
import CaptureKitEngine
import CoreFoundationKit
import Foundation
import IntelligenceOverlayKit
import OutputAndCloudKit
import QuartzCore
import SwiftUI
import TranslationKit
import VisionIntelKit

enum CaptureOutputResult {
    case saved
    case pinned
    case cancelled
    case failed(String)
    case skipped
}

@MainActor
public final class CaptureStore: ObservableObject {
    public static let shared = CaptureStore()

    @Published public var editor: EditorStore?
    @Published public var status = "选择截图方式开始"
    @Published public var isCapturing = false
    @Published public var canCopyOrSave = false
    @Published public private(set) var isExporting = false
    @Published public var delaySeconds = 3

    var canPerformOutput: Bool { canCopyOrSave && !isExporting }

    typealias DocumentRenderHandler = @Sendable (AnnotationDocument) async throws -> CGImage
    typealias TranslationCompositeHandler = @Sendable (CGImage, [TranslatedTextBlock], Double, Double) async throws -> CGImage
    typealias PasteboardCopyHandler = @MainActor (CGImage, Double) async throws -> Void
    typealias SaveImageHandler = @MainActor (CGImage, Double) async throws -> Void
    typealias PinImageHandler = @MainActor (CGImage, Double) async throws -> Void
    typealias QuickRegionHandler = @MainActor () async throws -> CapturedImage
    typealias QuickOCRHandler = @Sendable (CGImage) async throws -> String
    typealias QuickTranslateSessionHandler = @MainActor (@escaping @MainActor (CGImage) async throws -> QuickTranslateOverlayResult) async throws -> QuickTranslateOutcome
    typealias PasteboardTextCopyHandler = @MainActor (String) -> Void
    typealias QuickToastHandler = @MainActor (String, Bool) -> Void
    typealias WindowCaptureHandler = @MainActor () async throws -> CapturedImage

    private var captured: CapturedImage?
    private let preferences: AppPreferences
    private let onboarding: PermissionOnboardingWindowController
    private let session: CaptureSessionController
    public let delayedCapture = DelayedCaptureCoordinator()
    public let scrollingCoordinator = ScrollingCaptureCoordinator()
    public let pinnedManager = PinnedWindowManager()
    private let editorWindow = EditorWindowController()
    private let hotKeys = HotKeyManager()
    private var isHotKeysSuspended = false
    #if DEBUG
    var isHotKeysSuspendedForTesting: Bool { isHotKeysSuspended }
    #endif
    private(set) var hasCompletedCurrentSession = false
    public private(set) var activeSessionContext: CaptureSessionContext?

    public var appPreferences: AppPreferences { preferences }

    var documentRenderHandler: DocumentRenderHandler = { doc in
        try await AnnotationRenderer.renderOffscreen(document: doc)
    }
    var translationCompositeHandler: TranslationCompositeHandler = { base, blocks, inset, scale in
        try await CaptureStore.compositeTranslationOffscreen(base: base, blocks: blocks, inset: inset, scale: scale)
    }
    var pasteboardCopyHandler: PasteboardCopyHandler = { image, scale in
        try await ImageOutputService.copyToPasteboard(image: image, scale: scale)
    }
    var saveImageHandler: SaveImageHandler?
    var pinImageHandler: PinImageHandler?
    var quickRegionHandler: QuickRegionHandler?
    var quickOCRHandler: QuickOCRHandler?
    var quickTranslateSessionHandler: QuickTranslateSessionHandler?
    var windowCaptureHandler: WindowCaptureHandler?
    var pasteboardTextCopyHandler: PasteboardTextCopyHandler = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    var quickToastHandler: QuickToastHandler = { message, isError in
        QuickFeedbackToastPanel.show(
            message: message,
            symbol: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
            isError: isError
        )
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
        saveImageHandler = nil
        pinImageHandler = nil
        quickRegionHandler = nil
        quickOCRHandler = nil
        quickTranslateSessionHandler = nil
        windowCaptureHandler = nil
        pasteboardTextCopyHandler = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        quickToastHandler = { message, isError in
            QuickFeedbackToastPanel.show(
                message: message,
                symbol: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                isError: isError
            )
        }
    }

    #if DEBUG
    func resetSessionFlagForTesting() {
        hasCompletedCurrentSession = false
    }
    #endif

    public init(
        preferences: AppPreferences = .shared,
        onboarding: PermissionOnboardingWindowController = .shared
    ) {
        self.preferences = preferences
        self.onboarding = onboarding
        self.session = CaptureSessionController(preferences: preferences)
        pinnedManager.onOpenInEditor = { [weak self] image, scale in
            guard let self else { return }
            self.present(CapturedImage(image: image, scale: scale, displayID: nil, sourceName: "贴图编辑", elapsed: nil))
            self.showMainWindow()
        }
        editorWindow.onWindowWillClose = { [weak self] in self?.handleEditorSessionEnded() }
        pinnedManager.onAllPanelsClosed = { [weak self] in self?.handleAllPinnedClosed() }
        pinnedManager.onPanelCountChanged = { [weak self] count in self?.pinnedCount = count }
        pinnedManager.exportPreferencesProvider = { [preferences] in
            PinnedExportPreferences(
                format: preferences.exportFormat,
                quality: preferences.exportQuality,
                filenameTemplate: preferences.filenameTemplate,
                directoryURL: preferences.autoSaveDirectoryURL,
                usesAutoSaveDirectory: preferences.autoSaveEnabled
            )
        }
        preferences.onHotKeyRecordingChanged = { [weak self] active in
            self?.setHotKeysSuspended(active)
        }
        preferences.onRevalidateHotKeys = { [weak self] in
            self?.registerHotKeys()
        }
        preferences.hotKeyConflictProbe = { [weak self] action, binding in
            guard let self else {
                return noErr
            }
            if !self.isHotKeysSuspended,
               let current = self.hotKeys.registeredBinding(for: action),
               current.keyCode == binding.keyCode,
               current.modifiers == binding.carbonModifiers {
                return noErr
            }
            return HotKeyManager.probeAvailable(keyCode: binding.keyCode, modifiers: binding.carbonModifiers)
        }
    }
    var isEditorWindowVisible: Bool { editorWindow.allNonPanelWindow?.isVisible == true }
    @Published public private(set) var pinnedCount: Int = 0

    #if DEBUG
    func registeredHotKeyBindingForTesting(_ action: HotKeyAction) -> (keyCode: UInt32, modifiers: UInt32)? {
        hotKeys.registeredBinding(for: action)
    }
    #endif

    func setHotKeysSuspended(_ suspended: Bool) {
        isHotKeysSuspended = suspended
        if suspended {
            hotKeys.unregisterAll()
        } else {
            registerHotKeys()
        }
    }

    func registerHotKeys() {
        guard !isHotKeysSuspended else {
            return
        }
        for action in HotKeyAction.configurableActions {
            hotKeys.unregister(action: action)
        }
        var statuses: [HotKeyAction: OSStatus] = [:]
        for action in HotKeyAction.configurableActions {
            guard let binding = preferences.hotKeys[action] else { continue }
            let st = hotKeys.register(action: action, keyCode: binding.keyCode, modifiers: binding.carbonModifiers) { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.performHotKeyAction(action)
                }
            }
            statuses[action] = st
            if st != noErr {
                status = "\(action.displayTitle)快捷键已被占用"
            }
        }
        preferences.hotKeyStatuses = statuses
    }

    private func performHotKeyAction(_ action: HotKeyAction) async {
        switch action {
        case .captureArea: await captureArea()
        case .quickOCR: await captureQuickOCR()
        case .quickTranslate: await captureQuickTranslate()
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

    func captureQuickOCR() async {
        let customRegion = quickRegionHandler
        await runCaptureSession(
            prepareStatus: "请框选需要识别文字的区域…",
            cancelStatus: "已取消截图识字",
            showMainWindowAfter: false,
            requiresSystemCapture: customRegion == nil
        ) {
            let image: CGImage
            if let customRegion {
                do {
                    image = try await customRegion().sdrImage
                } catch CaptureError.cancelled {
                    throw CaptureError.cancelled
                } catch {
                    quickToastHandler("识字失败：\(error.localizedDescription)", true)
                    throw error
                }
            } else {
                image = try await session.captureQuickRegion().captured.sdrImage
            }
            await completeSilentQuickOCR(for: image)
        }
    }

    private func completeSilentQuickOCR(for image: CGImage) async {
        let quickContext = CaptureSessionContext()
        defer { quickContext.purge() }
        status = "正在识别图中文字…"
        do {
            let merged: String = try await SessionCacheScope.withSession(quickContext) {
                if let quickOCRHandler {
                    let rawText = try await quickOCRHandler(image)
                    return OCRTextFormatter.mergeNewlines(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    let result = try await OCRService.recognize(image: image)
                    let ordered = result.layout.orderedPlainText
                    let rawText = ordered.isEmpty ? OCRTextFormatter.mergeNewlines(result.lines.joined(separator: "\n")) : ordered
                    return rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            guard !merged.isEmpty else {
                status = "未识别到文字"
                quickToastHandler("未识别到文字", true)
                return
            }
            pasteboardTextCopyHandler(merged)
            let count = merged.count
            status = "已复制 \(count) 字到剪贴板"
            if preferences.showQuickOCRToast {
                quickToastHandler("已复制 \(count) 字", false)
            }
        } catch {
            let message = "识字失败：\(error.localizedDescription)"
            status = message
            quickToastHandler(message, true)
        }
    }

    func captureQuickTranslate() async {
        let customSession = quickTranslateSessionHandler
        await runCaptureSession(
            prepareStatus: "请框选需要翻译的区域…",
            cancelStatus: "已取消截图翻译",
            showMainWindowAfter: false,
            requiresSystemCapture: customSession == nil
        ) {
            let quickContext = CaptureSessionContext()
            defer { quickContext.purge() }
            let outcome: QuickTranslateOutcome = try await SessionCacheScope.withSession(quickContext) {
                if let customSession {
                    return try await customSession { image in
                        try await Self.buildQuickTranslateOverlay(for: image)
                    }
                }
                return try await session.captureQuickTranslateSession(
                    translator: { image in
                        try await Self.buildQuickTranslateOverlay(for: image)
                    },
                    onCopyText: { [weak self] text in
                        guard let self else { return }
                        self.pasteboardTextCopyHandler(text)
                        self.status = "已复制译文到剪贴板"
                    },
                    onCopyImage: { [weak self] image, scale in
                        guard let self else { return }
                        try await self.pasteboardCopyHandler(image, scale)
                        self.status = "已复制翻译图片到剪贴板"
                    },
                    onCopyError: { [weak self] message in
                        guard let self else { return }
                        let full = "复制翻译图片失败：\(message)"
                        self.status = full
                        self.quickToastHandler(full, true)
                    }
                )
            }
            switch outcome {
            case .dismissed:
                status = "已退出截图翻译"
            case .copied(let text):
                pasteboardTextCopyHandler(text)
                status = "已复制译文到剪贴板"
            case .copiedImage(let image, let scale):
                do {
                    try await pasteboardCopyHandler(image, scale)
                    status = "已复制翻译图片到剪贴板"
                } catch {
                    let message = "复制翻译图片失败：\(error.localizedDescription)"
                    status = message
                    quickToastHandler(message, true)
                }
            case .empty:
                status = "图中未检测到可翻译的文字"
                quickToastHandler("图中未检测到可翻译的文字", true)
            case .failed(let message):
                let full = "翻译失败：\(message)"
                status = full
                quickToastHandler(full, true)
            }
        }
    }

    private static func buildQuickTranslateOverlay(for image: CGImage) async throws -> QuickTranslateOverlayResult {
        let output = try await TranslationOverlayRenderer.translateImageBlocks(image: image, direction: .automatic)
        if output.requiresDownload {
            throw NSError(domain: "AirCap.QuickTranslate", code: 1, userInfo: [NSLocalizedDescriptionKey: output.downloadStatus])
        }
        return QuickTranslateOverlayResult(blocks: output.blocks, translatedText: output.translatedText)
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
        let customWindowCapture = windowCaptureHandler
        await performCapture(requiresSystemCapture: customWindowCapture == nil) { [session] in
            if let customWindowCapture {
                return try await customWindowCapture()
            }
            return try await session.captureWindowSelection(ignoreShadows: true)
        }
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

    private func runCaptureSession(
        prepareStatus: String,
        cancelStatus: String,
        showMainWindowAfter: Bool,
        requiresSystemCapture: Bool = true,
        _ body: () async throws -> Void
    ) async {
        guard !isCapturing, !isExporting else { return }
        let previousEditor = isEditorWindowVisible ? editor : nil
        isCapturing = true
        status = prepareStatus
        defer {
            isCapturing = false
            purgeSensitiveCachesIfIdle()
        }
        do {
            if requiresSystemCapture {
                try ensurePermission()
                await hideWindowsBeforeCapture()
            }
            try await body()
        } catch CaptureError.cancelled {
            status = cancelStatus
        } catch {
            status = error.localizedDescription
        }
        isCapturing = false
        purgeSensitiveCachesIfIdle()
        if (showMainWindowAfter && editor != nil)
            || (previousEditor != nil && editor === previousEditor && !hasCompletedCurrentSession && !isEditorWindowVisible) {
            showMainWindow()
        }
    }

    private func performCapture(
        requiresSystemCapture: Bool = true,
        _ operation: @MainActor () async throws -> CapturedImage
    ) async {
        await runCaptureSession(
            prepareStatus: "正在准备截图…",
            cancelStatus: "已取消截图",
            showMainWindowAfter: true,
            requiresSystemCapture: requiresSystemCapture
        ) {
            present(try await operation())
        }
    }

    func handleScrollingOutcome(_ outcome: ScrollingCaptureOutcome) async {
        switch outcome {
        case .copy(let result):
            present(result)
            let copied = await copyImage()
            if !copied {
                showMainWindow()
            }
        case .save(let result):
            present(result)
            let outcome = await saveImage()
            handleOutputResult(outcome)
        case .edit(let result):
            present(result)
            showMainWindow()
        case .streamedSave(let tempFileURL, let width, let height, _):
            defer { try? FileManager.default.removeItem(at: tempFileURL) }
            let filename = ImageFilenameFormatter.format(
                template: preferences.filenameTemplate,
                width: width,
                height: height,
                format: .png
            )
            func moveOrCopyUnique(to target: URL, allowCollisionNumbering: Bool) throws -> URL {
                let fm = FileManager.default
                if allowCollisionNumbering {
                    let ext = target.pathExtension
                    let stem = target.deletingPathExtension().lastPathComponent
                    let dir = target.deletingLastPathComponent()
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    var candidate = target
                    var idx = 2
                    while fm.fileExists(atPath: candidate.path), idx <= 999 {
                        candidate = dir.appendingPathComponent("\(stem)-\(idx).\(ext)")
                        idx += 1
                    }
                    if fm.fileExists(atPath: candidate.path) {
                        candidate = dir.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(8)).\(ext)")
                    }
                    do {
                        try fm.moveItem(at: tempFileURL, to: candidate)
                    } catch {
                        try fm.copyItem(at: tempFileURL, to: candidate)
                    }
                    return candidate
                }
                if fm.fileExists(atPath: target.path) {
                    do {
                        _ = try fm.replaceItemAt(target, withItemAt: tempFileURL)
                    } catch {
                        let tmpSibling = target.deletingLastPathComponent()
                            .appendingPathComponent(".\(target.lastPathComponent).tmp-\(UUID().uuidString)")
                        defer { try? fm.removeItem(at: tmpSibling) }
                        try fm.copyItem(at: tempFileURL, to: tmpSibling)
                        _ = try fm.replaceItemAt(target, withItemAt: tmpSibling)
                    }
                } else {
                    do {
                        try fm.moveItem(at: tempFileURL, to: target)
                    } catch {
                        try fm.copyItem(at: tempFileURL, to: target)
                    }
                }
                return target
            }
            if preferences.autoSaveEnabled, let dir = preferences.autoSaveDirectoryURL {
                do {
                    let savedURL = try SecurityScopedBookmarkStore.withScopedAccess(to: dir) { scopedDir in
                        try moveOrCopyUnique(to: scopedDir.appendingPathComponent(filename), allowCollisionNumbering: true)
                    }
                    hasCompletedCurrentSession = true
                    status = "已保存超长截图：\(savedURL.lastPathComponent)"
                } catch {
                    let msg = "保存失败：\(error.localizedDescription)"
                    status = msg
                    quickToastHandler(msg, true)
                }
            } else {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.png]
                panel.nameFieldStringValue = filename
                panel.directoryURL = preferences.autoSaveDirectoryURL
                NSApp.activate(ignoringOtherApps: true)
                if panel.runModal() == .OK, let url = panel.url {
                    do {
                        let savedURL = try moveOrCopyUnique(to: url, allowCollisionNumbering: false)
                        hasCompletedCurrentSession = true
                        status = "已保存超长截图：\(savedURL.lastPathComponent)"
                    } catch {
                        let msg = "保存失败：\(error.localizedDescription)"
                        status = msg
                        quickToastHandler(msg, true)
                    }
                } else {
                    status = "已取消保存"
                }
            }
            purgeSensitiveCachesIfIdle()
        case .streamedCopy(let pngData, _, _, _):
            let pb = NSPasteboard.general
            pb.clearContents()
            if pb.setData(pngData, forType: .png) {
                hasCompletedCurrentSession = true
                status = "已复制超长截图到剪贴板"
            } else {
                let msg = "复制失败：系统剪贴板拒绝写入"
                status = msg
                quickToastHandler(msg, true)
            }
            purgeSensitiveCachesIfIdle()
        }
    }

    func handleInteractiveOutcome(_ outcome: InteractiveCaptureOutcome) async {
        switch outcome {
        case .cancelled:
            status = "已取消截图"
            purgeSensitiveCachesIfIdle()
        case .copiedColor(let text):
            status = "已复制色值 \(text) 到剪贴板"
            purgeSensitiveCachesIfIdle()
        case .copy(let img, let ed):
            present(img, existingEditor: ed)
            let copied = await copyImage()
            if !copied {
                showMainWindow()
            }
        case .save(let img, let ed):
            present(img, existingEditor: ed)
            let outcome = await saveImage()
            handleOutputResult(outcome)
        case .pin(let img, let ed, let screenRect):
            present(img, existingEditor: ed)
            let result = await pinCurrentImage(anchorRect: screenRect.isEmpty ? nil : screenRect)
            handleOutputResult(result)
        case .deepEdit(let img, let ed):
            present(img, existingEditor: ed)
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

    private func beginOutput() -> Bool {
        guard !isExporting else { return false }
        isExporting = true
        return true
    }

    @discardableResult
    func copyImage() async -> Bool {
        guard beginOutput() else { return false }
        defer { isExporting = false }
        let startingEditorID = editor.map(ObjectIdentifier.init)
        status = "正在后台合成并复制图片"
        do {
            guard let out = try await outputImage() else { return false }
            try await pasteboardCopyHandler(out.image, out.scale)
            if editor.map(ObjectIdentifier.init) == startingEditorID {
                hasCompletedCurrentSession = true
                hideMainWindow()
                handleEditorSessionEnded()
            }
            status = "已复制到剪贴板"
            return true
        } catch {
            let message = "复制失败：\(error.localizedDescription)"
            status = message
            editor?.inspectorState.errorMessage = message
            return false
        }
    }
    private func failedOutput(_ message: String) -> CaptureOutputResult {
        status = message
        editor?.inspectorState.errorMessage = message
        return .failed(message)
    }

    @discardableResult
    func saveImage() async -> CaptureOutputResult {
        guard beginOutput() else { return .skipped }
        defer { isExporting = false }
        let startingEditorID = editor.map(ObjectIdentifier.init)
        status = "正在准备保存图片"
        do {
            guard let out = try await outputImage() else {
                return failedOutput("保存失败：没有可导出的图片")
            }
            if let saveImageHandler {
                try await saveImageHandler(out.image, out.scale)
                if editor.map(ObjectIdentifier.init) == startingEditorID {
                    hasCompletedCurrentSession = true
                    hideMainWindow()
                    handleEditorSessionEnded()
                }
                status = "已保存图片"
                return .saved
            }

            let prefs = preferences
            let url: URL
            if prefs.autoSaveEnabled, let dir = prefs.autoSaveDirectoryURL {
                url = try await SecurityScopedBookmarkStore.withScopedAccess(to: dir) { scopedDir in
                    try await ImageOutputService.saveDirectly(
                        image: out.image,
                        scale: out.scale,
                        format: prefs.exportFormat,
                        quality: prefs.exportQuality,
                        filenameTemplate: prefs.filenameTemplate,
                        directory: scopedDir
                    )
                }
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
            if editor.map(ObjectIdentifier.init) == startingEditorID {
                hasCompletedCurrentSession = true
                hideMainWindow()
                handleEditorSessionEnded()
            }
            status = "已保存：\(url.lastPathComponent)"
            return .saved
        } catch ImageOutputError.saveCancelled {
            status = "已取消保存"
            return .cancelled
        } catch {
            return failedOutput("保存失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    func pinCurrentImage(anchorRect: NSRect? = nil) async -> CaptureOutputResult {
        guard beginOutput() else { return .skipped }
        defer { isExporting = false }
        let startingEditorID = editor.map(ObjectIdentifier.init)
        status = "正在后台合成并置顶图片"
        do {
            guard let out = try await outputImage() else {
                return failedOutput("置顶失败：没有可导出的图片")
            }
            if let pinImageHandler {
                try await pinImageHandler(out.image, out.scale)
            } else {
                pinnedManager.present(image: out.image, scale: out.scale, anchorRect: anchorRect)
            }
            if editor.map(ObjectIdentifier.init) == startingEditorID {
                hasCompletedCurrentSession = true
                hideMainWindow()
                handleEditorSessionEnded()
            }
            status = "已置顶贴图（双击关闭，右键更多操作）"
            return .pinned
        } catch {
            return failedOutput("置顶失败：\(error.localizedDescription)")
        }
    }

    private func handleOutputResult(_ result: CaptureOutputResult) {
        switch result {
        case .saved, .pinned, .skipped:
            break
        case .cancelled:
            status = "已取消保存"
            if !isEditorWindowVisible {
                handleEditorSessionEnded()
            }
        case .failed(let message):
            status = message
            editor?.inspectorState.errorMessage = message
            if !isEditorWindowVisible {
                showMainWindow()
            }
        }
    }

    func closeAllPinned() {
        pinnedManager.closeAll()
        status = "已关闭全部置顶贴图"
    }
    func openScreenRecordingSettings() { if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) } }
    public func showMainWindow() {
        hasCompletedCurrentSession = false
        editorWindow.show(store: self)
    }

    private func present(_ result: CapturedImage, existingEditor: EditorStore? = nil) {
        hasCompletedCurrentSession = false
        captured = result
        let nextEditor: EditorStore
        if let existingEditor {
            existingEditor.resetZoomToFit()
            nextEditor = existingEditor
        } else {
            nextEditor = EditorStore(
                document: AnnotationDocument(image: result.image, scale: result.scale),
                sdrReferenceImage: result.sdrReferenceImage,
                hdrMetadata: result.hdrMetadata
            )
        }
        if activeSessionContext?.id != nextEditor.sessionContext.id {
            activeSessionContext?.purge()
            activeSessionContext = nextEditor.sessionContext
        }
        editor = nextEditor
        canCopyOrSave = true
        status = "\(result.sourceName)：\(result.image.width)×\(result.image.height) px"
    }

    private func ensurePermission() throws {
        guard CaptureService.preflight() else {
            onboarding.show()
            status = "请在引导窗口中开启屏幕录制权限"
            throw CaptureError.screenRecordingPermissionMissing
        }
    }
    func hideWindowsBeforeCapture() async {
        await withCheckedContinuation { continuation in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { continuation.resume() }
            hideMainWindow()
            CATransaction.flush()
            CATransaction.commit()
        }
    }

    func hideMainWindow() {
        editorWindow.hide()
        let preserved = Set([
            onboarding.captureExemptWindow
        ].compactMap { $0 }.map(ObjectIdentifier.init))
        NSApp?.windows
            .filter { window in
                let isSwiftUISettings = window.toolbarStyle == .preference
                    || window.identifier?.rawValue == "com_apple_SwiftUI_Settings_window"
                return !(window is NSPanel)
                    && !isSwiftUISettings
                    && !preserved.contains(ObjectIdentifier(window))
            }
            .forEach { $0.orderOut(nil) }
    }

    func handleEditorSessionEnded() {
        let endedEditor = editor
        editor = nil
        captured = nil
        canCopyOrSave = false
        if let ctx = activeSessionContext {
            activeSessionContext = nil
            ctx.purge()
        }
        if let editorCtx = endedEditor?.sessionContext, !editorCtx.isPurged {
            editorCtx.purge()
        }
        purgeAllSensitiveCaches()
    }

    private func handleAllPinnedClosed() {
        purgeSensitiveCachesIfIdle()
    }

    private func purgeSensitiveCachesIfIdle() {
        guard editor == nil, !isEditorWindowVisible, pinnedCount == 0 else { return }
        purgeAllSensitiveCaches()
    }

    private func purgeRenderAndSamplingCaches() {
        AnnotationRenderer.clearRenderCaches()
        PixelColorSampler.clearCache()
    }

    private func purgeAllSensitiveCaches() {
        SessionCacheScope.clearProcessFallback()
        purgeRenderAndSamplingCaches()
        OCRService.clearCache()
        TranslationService.clearCache()
        LiveTextService.clearCache()
        TranslationOverlayRenderer.clearLayoutCache()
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
            let ctx = editor.sessionContext
            let rendered = try await SessionCacheScope.withSession(ctx) {
                var img = try await documentRenderHandler(doc)
                if !translationBlocks.isEmpty {
                    img = try await translationCompositeHandler(img, translationBlocks, translationInset, scale)
                }
                return img
            }
            return (rendered, scale)
        }
        return captured.map { ($0.image, $0.scale) }
    }
}
