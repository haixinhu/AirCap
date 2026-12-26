import AppKit
import AnnotationEditorKit
import CaptureKitEngine
import CoreGraphics
import IntelligenceOverlayKit
import OutputAndCloudKit
import os
import Testing
@testable import AirCapCore

extension UIInvariantTests {
    private func makeOutputResultImage(width: Int = 240, height: Int = 180) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    private func makeResult() throws -> CapturedImage {
        CapturedImage(image: try makeOutputResultImage(), scale: 2, displayID: nil, sourceName: "滚动长截图", elapsed: nil)
    }

    private func cleanUp() {
        NSApp?.windows.filter { !($0 is NSPanel) }.forEach { $0.close() }
        CaptureStore.shared.resetOutputHandlersToDefault()
        CaptureStore.shared.handleEditorSessionEnded()
        AnnotationRenderer.clearRenderCaches()
    }

    @Test
    func captureWindowHidingUsesTransactionAndPreservesAuxiliaryWindows() async {
        let settingsWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 450, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.toolbarStyle = .preference
        settingsWindow.identifier = NSUserInterfaceItemIdentifier("com_apple_SwiftUI_Settings_window")
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.orderFront(nil)

        PermissionOnboardingWindowController.shared.show()
        let ordinary = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.borderless], backing: .buffered, defer: false)
        ordinary.isReleasedWhenClosed = false
        panel.isReleasedWhenClosed = false
        defer {
            ordinary.close()
            panel.close()
            settingsWindow.close()
            PermissionOnboardingWindowController.shared.close()
        }
        ordinary.orderFront(nil)
        panel.orderFront(nil)

        await CaptureStore.shared.hideWindowsBeforeCapture()

        #expect(settingsWindow.isVisible)
        #expect(PermissionOnboardingWindowController.shared.captureExemptWindow?.isVisible == true)
        #expect(!ordinary.isVisible)
        #expect(panel.isVisible)
    }

    @Test
    func scrollingSaveFailurePreservesEditorAndShowsMainWindow() async throws {
        defer { cleanUp() }
        CaptureStore.shared.resetSessionFlagForTesting()
        CaptureStore.shared.saveImageHandler = { _, _ in
            throw ImageOutputError.compositionFailed
        }

        await CaptureStore.shared.handleScrollingOutcome(.save(try makeResult()))

        #expect(CaptureStore.shared.editor != nil)
        #expect(CaptureStore.shared.canCopyOrSave)
        #expect(!CaptureStore.shared.hasCompletedCurrentSession)
        #expect(CaptureStore.shared.isEditorWindowVisible)
        #expect(CaptureStore.shared.editor?.inspectorState.errorMessage?.contains("保存失败") == true)
        #expect(CaptureStore.shared.editor?.inspectorState.errorMessage?.contains("无法合成图像") == true)
    }

    @Test
    func scrollingSaveCancelledReleasesSessionWithoutErrorAlert() async throws {
        defer { cleanUp() }
        NSApp?.windows.filter { !($0 is NSPanel) }.forEach { $0.close() }
        try await Task.sleep(for: .milliseconds(50))
        CaptureStore.shared.resetSessionFlagForTesting()
        CaptureStore.shared.saveImageHandler = { _, _ in
            throw ImageOutputError.saveCancelled
        }

        await CaptureStore.shared.handleScrollingOutcome(.save(try makeResult()))

        #expect(CaptureStore.shared.editor == nil)
        #expect(!CaptureStore.shared.canCopyOrSave)
        #expect(!CaptureStore.shared.isEditorWindowVisible)
        #expect(CaptureStore.shared.status.contains("取消保存"))
    }

    @Test
    func interactiveSaveFailurePreservesAnnotationsAndShowsMainWindow() async throws {
        defer { cleanUp() }
        let image = try makeOutputResultImage()
        let editor = EditorStore(document: AnnotationDocument(
            image: image,
            scale: 2,
            annotations: [Annotation(kind: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 60, y: 50))]
        ))
        CaptureStore.shared.resetSessionFlagForTesting()
        CaptureStore.shared.saveImageHandler = { _, _ in
            throw ImageOutputError.compositionFailed
        }

        let captured = CapturedImage(image: image, scale: 2, displayID: nil, sourceName: "选区截图", elapsed: nil)
        await CaptureStore.shared.handleInteractiveOutcome(.save(captured, editor))

        #expect(CaptureStore.shared.editor === editor)
        #expect(editor.document.annotations.count == 1)
        #expect(CaptureStore.shared.canCopyOrSave)
        #expect(CaptureStore.shared.isEditorWindowVisible)
        #expect(editor.inspectorState.errorMessage?.contains("保存失败") == true)
    }

    @Test
    func interactivePinFailurePreservesEditorAndShowsMainWindow() async throws {
        defer { cleanUp() }
        let image = try makeOutputResultImage()
        let editor = EditorStore(document: AnnotationDocument(image: image, scale: 2))
        CaptureStore.shared.resetSessionFlagForTesting()
        CaptureStore.shared.pinImageHandler = { _, _ in
            throw ImageOutputError.compositionFailed
        }

        let captured = CapturedImage(image: image, scale: 2, displayID: nil, sourceName: "选区截图", elapsed: nil)
        await CaptureStore.shared.handleInteractiveOutcome(.pin(captured, editor, .zero))

        #expect(CaptureStore.shared.editor === editor)
        #expect(CaptureStore.shared.canCopyOrSave)
        #expect(CaptureStore.shared.isEditorWindowVisible)
        #expect(editor.inspectorState.errorMessage?.contains("置顶失败") == true)
    }

    @Test
    func directEditorSaveFailureUpdatesStatusAndAlert() async throws {
        defer { cleanUp() }
        let editor = EditorStore(document: AnnotationDocument(image: try makeOutputResultImage(), scale: 2))
        CaptureStore.shared.editor = editor
        CaptureStore.shared.canCopyOrSave = true
        CaptureStore.shared.saveImageHandler = { _, _ in
            throw ImageOutputError.compositionFailed
        }

        guard case .failed(let message) = await CaptureStore.shared.saveImage() else {
            Issue.record("保存失败没有返回 .failed")
            return
        }
        #expect(CaptureStore.shared.status == message)
        #expect(editor.inspectorState.errorMessage == message)
        #expect(message.contains("保存失败"))
        #expect(CaptureStore.shared.editor === editor)
    }

    @Test
    func directEditorPinFailureUpdatesStatusAndAlert() async throws {
        defer { cleanUp() }
        let editor = EditorStore(document: AnnotationDocument(image: try makeOutputResultImage(), scale: 2))
        CaptureStore.shared.editor = editor
        CaptureStore.shared.canCopyOrSave = true
        CaptureStore.shared.pinImageHandler = { _, _ in
            throw ImageOutputError.compositionFailed
        }

        guard case .failed(let message) = await CaptureStore.shared.pinCurrentImage() else {
            Issue.record("置顶失败没有返回 .failed")
            return
        }
        #expect(CaptureStore.shared.status == message)
        #expect(editor.inspectorState.errorMessage == message)
        #expect(message.contains("置顶失败"))
        #expect(CaptureStore.shared.editor === editor)
    }

    @Test
    func outputOperationsRejectReentryWithoutClearingEditor() async throws {
        let continuationBox = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: nil)
        defer {
            let pending = continuationBox.withLock { continuation -> CheckedContinuation<Void, Error>? in
                let current = continuation
                continuation = nil
                return current
            }
            pending?.resume()
            cleanUp()
        }

        let editor = EditorStore(document: AnnotationDocument(image: try makeOutputResultImage(), scale: 2))
        CaptureStore.shared.editor = editor
        CaptureStore.shared.canCopyOrSave = true
        let started = OSAllocatedUnfairLock(initialState: false)
        CaptureStore.shared.saveImageHandler = { _, _ in
            try await withCheckedThrowingContinuation { continuation in
                continuationBox.withLock { $0 = continuation }
                started.withLock { $0 = true }
            }
        }

        let firstSave = Task { @MainActor in
            await CaptureStore.shared.saveImage()
        }
        for _ in 0..<100 where !started.withLock({ $0 }) {
            await Task.yield()
        }
        #expect(started.withLock { $0 })
        #expect(CaptureStore.shared.isExporting)
        #expect(!CaptureStore.shared.canPerformOutput)

        func isSkipped(_ result: CaptureOutputResult) -> Bool {
            if case .skipped = result { return true }
            return false
        }
        #expect(isSkipped(await CaptureStore.shared.saveImage()))
        #expect(isSkipped(await CaptureStore.shared.pinCurrentImage()))
        #expect(await CaptureStore.shared.copyImage() == false)
        #expect(CaptureStore.shared.editor === editor)
        #expect(CaptureStore.shared.canCopyOrSave)

        let continuation = continuationBox.withLock { current -> CheckedContinuation<Void, Error>? in
            let value = current
            current = nil
            return value
        }
        continuation?.resume()
        let firstResult = await firstSave.value
        #expect(isSkipped(firstResult) == false)
        #expect(!CaptureStore.shared.isExporting)
        #expect(CaptureStore.shared.editor == nil)
    }

    @Test
    func captureStoresUseInjectedPreferenceInstances() throws {
        let suiteA = "AirCapTests.Preferences.A.\(UUID().uuidString)"
        let suiteB = "AirCapTests.Preferences.B.\(UUID().uuidString)"
        let defaultsA = try #require(UserDefaults(suiteName: suiteA))
        let defaultsB = try #require(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let preferencesA = AppPreferences(defaults: defaultsA, manageSystemServices: false)
        let preferencesB = AppPreferences(defaults: defaultsB, manageSystemServices: false)
        preferencesA.exportFormat = .jpeg
        preferencesB.exportFormat = .png
        let storeA = CaptureStore(preferences: preferencesA)
        let storeB = CaptureStore(preferences: preferencesB)

        #expect(storeA.pinnedManager.exportPreferencesProvider().format == .jpeg)
        #expect(storeB.pinnedManager.exportPreferencesProvider().format == .png)
        preferencesA.exportFormat = .png
        #expect(storeA.pinnedManager.exportPreferencesProvider().format == .png)
        #expect(storeB.pinnedManager.exportPreferencesProvider().format == .png)
    }

    @Test
    func saveFormatLabelsTrackPreferences() throws {
        let preferences = AppPreferences.shared
        let original = preferences.exportFormat
        defer { preferences.exportFormat = original }

        let editor = EditorStore(document: AnnotationDocument(image: try makeOutputResultImage(), scale: 1))
        let editorView = EditorView(store: editor, captureStore: CaptureStore.shared)
        let inlineView = InlineSelectionToolbar(
            editor: editor,
            model: InlineSelectionToolbarModel(),
            onPin: {},
            onSave: {},
            onOpenDeepEditor: {},
            onCopyAndClose: {},
            onCancel: {}
        )

        for format in [ImageExportFormat.png, .jpeg] {
            preferences.exportFormat = format
            #expect(editorView.saveFormatLabel == format.rawValue.uppercased())
            #expect(inlineView.saveFormatLabel == format.rawValue.uppercased())
        }
    }

    @Test
    func savePresentationUsesEffectiveRouteAndAutoSaveBehavior() throws {
        let preferences = AppPreferences.shared
        let originalFormat = preferences.exportFormat
        let originalAutoSave = preferences.autoSaveEnabled
        let originalDirectory = preferences.autoSaveDirectoryPath
        defer {
            preferences.exportFormat = originalFormat
            preferences.autoSaveEnabled = originalAutoSave
            preferences.autoSaveDirectoryPath = originalDirectory
        }

        let tallEditor = EditorStore(document: AnnotationDocument(
            image: try makeOutputResultImage(width: 320, height: 18_000),
            scale: 2
        ))
        let editorView = EditorView(store: tallEditor, captureStore: CaptureStore.shared)
        let inlineView = InlineSelectionToolbar(
            editor: tallEditor,
            model: InlineSelectionToolbarModel(),
            onPin: {},
            onSave: {},
            onOpenDeepEditor: {},
            onCopyAndClose: {},
            onCancel: {}
        )

        preferences.exportFormat = .jpeg
        #expect(tallEditor.exportFormatLabel(using: preferences) == "JPEG")
        #expect(editorView.saveFormatLabel == "JPEG")
        #expect(inlineView.saveFormatLabel == "JPEG")

        preferences.exportFormat = .png
        preferences.autoSaveEnabled = true
        preferences.autoSaveDirectoryPath = FileManager.default.temporaryDirectory.path
        #expect(editorView.saveHelp == "自动保存 PNG (⌘S)")
        #expect(inlineView.saveHelp == "自动保存 PNG (⌘S)")

        preferences.autoSaveDirectoryPath = "   "
        #expect(editorView.saveHelp == "保存 PNG… (⌘S)")
        preferences.autoSaveEnabled = false
        #expect(editorView.saveHelp == "保存 PNG… (⌘S)")
    }

    @Test
    func interactiveCopyCompositesActiveTranslationBlocks() async throws {
        defer { cleanUp() }
        let image = try makeOutputResultImage()
        let editor = EditorStore(document: AnnotationDocument(image: image, scale: 2))
        editor.setTranslationActive(true)
        editor.translationStore.blocks = [
            TranslatedTextBlock(
                sourceText: "Overview",
                translatedText: "概览",
                normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.15),
                lineCount: 1,
                backgroundRed: 1,
                backgroundGreen: 1,
                backgroundBlue: 1,
                isDarkBackground: false
            )
        ]

        let compositedCount = OSAllocatedUnfairLock(initialState: 0)
        CaptureStore.shared.resetSessionFlagForTesting()
        CaptureStore.shared.translationCompositeHandler = { base, blocks, _, _ in
            compositedCount.withLock { $0 = blocks.count }
            return base
        }
        CaptureStore.shared.pasteboardCopyHandler = { _, _ in }

        let captured = CapturedImage(image: image, scale: 2, displayID: nil, sourceName: "选区截图", elapsed: nil)
        await CaptureStore.shared.handleInteractiveOutcome(.copy(captured, editor))
        #expect(compositedCount.withLock { $0 } == 1)
    }
}
