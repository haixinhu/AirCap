import AppKit
import AnnotationEditorKit
import CaptureKitEngine
import CoreGraphics
import OutputAndCloudKit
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
        #expect(CaptureStore.shared.editor?.errorMessage?.contains("保存失败") == true)
        #expect(CaptureStore.shared.editor?.errorMessage?.contains("无法合成图像") == true)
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
        #expect(editor.errorMessage?.contains("保存失败") == true)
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
        #expect(editor.errorMessage?.contains("置顶失败") == true)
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
        #expect(editor.errorMessage == message)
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
        #expect(editor.errorMessage == message)
        #expect(message.contains("置顶失败"))
        #expect(CaptureStore.shared.editor === editor)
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

        for format in [ImageExportFormat.png, .jpeg, .heic] {
            preferences.exportFormat = format
            #expect(editorView.saveFormatLabel == format.rawValue.uppercased())
            #expect(inlineView.saveFormatLabel == format.rawValue.uppercased())
        }
    }
}
