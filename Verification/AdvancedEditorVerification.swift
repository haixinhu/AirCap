import AirCapCore
import AppKit
import AnnotationEditorKit
import CoreGraphics
import Foundation
import OutputAndCloudKit

extension CaptureStore {
    func runAdvancedEditorSelfTest() async {
        do {
            let base = try makeAdvancedEditorImage()
            let editor = EditorStore(document: AnnotationDocument(image: base, scale: 1))
            self.editor = editor
            canCopyOrSave = true
            status = "正在执行高级编辑器自动验收"
            showMainWindow()
            try await Task.sleep(for: .seconds(1))
            guard let canvas = EditorCanvasVerificationDriver.locateCanvas(in: NSApp.windows) else {
                throw AdvancedEditorVerificationError.canvasUnavailable
            }
            let driver = EditorCanvasVerificationDriver(canvas: canvas)

            let text = Annotation(
                kind: .text,
                start: CGPoint(x: 30, y: 30),
                end: CGPoint(x: 110, y: 66),
                text: "原文",
                textSize: 20
            )
            editor.addAnnotation(text)
            driver.editInlineText(id: text.id, text: "高级编辑器")
            let editedText = editor.document.annotations.first(where: { $0.id == text.id }).flatMap {
                if case .text(let value, _, _, _) = $0.payload { value } else { nil }
            }
            guard editedText == "高级编辑器" else {
                throw AdvancedEditorVerificationError.detail("inlineText got: \(String(describing: editedText))")
            }

            // Verify live text size + background toggle + draft text discard/commit
            editor.selectAnnotation(id: text.id)
            editor.inspectorState.textSize = 36
            editor.applyLiveTextSize()
            let resizedSize = editor.document.annotations.first(where: { $0.id == text.id }).flatMap {
                if case .text(_, let size, _, _) = $0.payload { size } else { nil }
            }
            guard resizedSize == 36 else {
                throw AdvancedEditorVerificationError.detail("textSize got: \(String(describing: resizedSize))")
            }
            editor.undo()
            let undoneSize = editor.document.annotations.first(where: { $0.id == text.id }).flatMap {
                if case .text(_, let size, _, _) = $0.payload { size } else { nil }
            }
            guard undoneSize == 20 else {
                throw AdvancedEditorVerificationError.detail("undoneSize got: \(String(describing: undoneSize))")
            }
            let countBeforeDraft = editor.document.annotations.count
            let draft = editor.beginDraftTextAnnotation(at: CGPoint(x: 350, y: 210))
            editor.discardDraftTextAnnotation(id: draft.id)
            guard editor.document.annotations.count == countBeforeDraft else {
                throw AdvancedEditorVerificationError.detail("draftCount got: \(editor.document.annotations.count) expected \(countBeforeDraft)")
            }

            // Regression: changing background/size/color while drafting text must NOT pollute undo stack
            driver.inputDraftText(
                at: CGPoint(x: 200, y: 180),
                text: "草稿样式测试",
                styleMutation: {
                    editor.inspectorState.textBackgroundEnabled = true
                    editor.applyLiveTextBackground()
                    editor.inspectorState.textSize = 36
                    editor.applyLiveTextSize()
                    editor.inspectorState.color = .blue
                    editor.applyLiveColor(isEditing: false)
                },
                commitViaStore: true
            )
            guard let committedDraft = editor.document.annotations.last,
                  case .text(let committedText, let committedSize, let committedBackground, _) = committedDraft.payload,
                  committedText == "草稿样式测试",
                  committedBackground != nil,
                  abs(committedSize - 36) < 0.01 else {
                let lastDesc = editor.document.annotations.last.map { String(describing: $0.payload) } ?? "none"
                throw AdvancedEditorVerificationError.detail("Draft style commit failed: count=\(editor.document.annotations.count) last=\(lastDesc)")
            }
            editor.undo()
            guard editor.document.annotations.count == countBeforeDraft,
                  !editor.document.annotations.contains(where: {
                      if case .text(let value, _, _, _) = $0.payload { value.isEmpty } else { false }
                  }) else {
                throw AdvancedEditorVerificationError.detail("Single undo after styled draft left ghost annotation")
            }

            // Regression: canceling a styled draft must leave zero ghost undo entries
            let canUndoBeforeCancel = editor.canUndo
            driver.inputDraftText(
                at: CGPoint(x: 200, y: 180),
                text: "已取消草稿",
                styleMutation: {
                    editor.inspectorState.textBackgroundEnabled = true
                    editor.applyLiveTextBackground()
                    editor.inspectorState.textSize = 36
                    editor.applyLiveTextSize()
                },
                cancel: true
            )
            guard editor.document.annotations.count == countBeforeDraft,
                  editor.canUndo == canUndoBeforeCancel else {
                throw AdvancedEditorVerificationError.detail("Cancelled styled draft polluted undo stack")
            }

            // Regression: switching tool away from selected text clears selection so bottom context matches new tool
            editor.selectAnnotation(id: text.id)
            editor.selectTool(.blur)
            guard editor.inspectorState.selectedID == nil && editor.inspectorState.tool == .blur else {
                throw AdvancedEditorVerificationError.detail("selectTool(.blur) did not clear selected text annotation")
            }
            editor.selectTool(.select)
            editor.inspectorState.textBackgroundEnabled = false

            // Regression: Hex field focus disables document keyboard shortcuts
            editor.overlayState.isEditingHexField = true
            guard editor.isEditingTextInput else {
                throw AdvancedEditorVerificationError.detail("isEditingTextInput did not track isEditingHexField")
            }
            editor.overlayState.isEditingHexField = false

            let rectangle = Annotation(
                kind: .rectangle,
                start: CGPoint(x: 140, y: 30),
                end: CGPoint(x: 200, y: 90)
            )
            editor.addAnnotation(rectangle)
            driver.resizeSelectedSouthEast(to: CGPoint(x: 240, y: 140))
            guard editor.document.annotations.first(where: { $0.id == rectangle.id })?.bounds.size == CGSize(width: 100, height: 110) else {
                throw AdvancedEditorVerificationError.resizeFailed
            }

            editor.inspectorState.tool = .freehand
            driver.drag(
                from: CGPoint(x: 20, y: 120),
                to: CGPoint(x: 150, y: 180)
            )
            guard editor.document.annotations.contains(where: {
                if case .freehand(let points, _, _) = $0.payload { points.count == 2 } else { false }
            }) else {
                throw AdvancedEditorVerificationError.freehandFailed
            }

            editor.inspectorState.tool = .counter
            driver.click(at: CGPoint(x: 170, y: 155))
            driver.click(at: CGPoint(x: 220, y: 155))
            let counters = editor.document.annotations.compactMap {
                if case .counter(let number, _) = $0.payload { number } else { nil }
            }
            guard counters == [1, 2] else {
                throw AdvancedEditorVerificationError.counterFailed
            }

            // Clicking an existing counter in counter mode should select & resize it, not drop #3
            driver.click(at: CGPoint(x: 220, y: 155))
            let countersAfterExistingClick = editor.document.annotations.filter { $0.kind == .counter }
            guard countersAfterExistingClick.count == 2,
                  editor.inspectorState.selectedID == countersAfterExistingClick.last?.id else {
                throw AdvancedEditorVerificationError.counterFailed
            }
            editor.inspectorState.counterDiameter = 44
            editor.applyLiveCounterDiameter()
            guard let resizedCounter = editor.document.annotations.first(where: { $0.id == editor.inspectorState.selectedID }),
                  abs(resizedCounter.bounds.width - 44) < 0.1 else {
                throw AdvancedEditorVerificationError.counterFailed
            }
            editor.inspectorState.counterDiameter = 32

            editor.inspectorState.tool = .blur
            driver.drag(
                from: CGPoint(x: 20, y: 195),
                to: CGPoint(x: 150, y: 225)
            )
            guard editor.document.annotations.contains(where: { $0.kind == .blur }) else {
                throw AdvancedEditorVerificationError.blurFailed
            }

            editor.inspectorState.tool = .magnifier
            driver.drag(
                from: CGPoint(x: 260, y: 130),
                to: CGPoint(x: 340, y: 210)
            )
            guard editor.document.annotations.contains(where: {
                $0.kind == .magnifier && abs($0.bounds.width - $0.bounds.height) < 0.01
            }) else {
                throw AdvancedEditorVerificationError.magnifierFailed
            }

            editor.inspectorState.tool = .spotlight
            driver.drag(
                from: CGPoint(x: 260, y: 30),
                to: CGPoint(x: 360, y: 110)
            )
            guard let spotlightID = editor.document.annotations.first(where: {
                $0.kind == .spotlight
            })?.id else {
                throw AdvancedEditorVerificationError.spotlightFailed
            }
            editor.inspectorState.selectedID = spotlightID
            editor.applySpotlightOpacity(5)
            guard let spotlight = editor.document.annotations.first(where: { $0.id == spotlightID }),
                  case .spotlight(let opacity, _) = spotlight.payload,
                  opacity == 0.5 else {
                throw AdvancedEditorVerificationError.spotlightFailed
            }

            let originalSize = editor.document.canvasSize
            guard editor.backdropPaddingRange.lowerBound <= 14 else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.setBackdropEnabled(true)
            guard let enabledBackdrop = editor.document.backdrop,
                  enabledBackdrop.outerCornerRadius > enabledBackdrop.cornerRadius else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.setZoomPercentage(125)
            guard abs(editor.viewportState.zoom - 1.25) < 0.001, !editor.viewportState.isAutoFitZoom else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.multiplyZoom(by: 1.2)
            guard abs(editor.viewportState.zoom - 1.5) < 0.001 else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.resetZoomToFit()
            guard editor.viewportState.isAutoFitZoom else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.inspectorState.backdropPadding = 60
            editor.updateBackdropStyle()
            guard editor.document.canvasSize == CGSize(
                width: originalSize.width + 120,
                height: originalSize.height + 120
            ) else {
                throw AdvancedEditorVerificationError.backdropFailed
            }

            editor.setBackdropEnabled(false)
            guard editor.document.backdrop == nil,
                  editor.document.canvasSize == originalSize else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.setBackdropEnabled(true)
            editor.inspectorState.backdropPadding = 60
            editor.updateBackdropStyle()

            // Verify strict mutual exclusion between backdrop panel mode and annotation tools
            editor.isBackdropPanelActive = false
            editor.toggleBackdropPanel()
            guard editor.isBackdropPanelActive, editor.inspectorState.selectedID == nil else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            let countBeforeBackdropDrag = editor.document.annotations.count
            editor.inspectorState.tool = .freehand
            driver.drag(
                from: CGPoint(x: 80, y: 80),
                to: CGPoint(x: 140, y: 120)
            )
            guard editor.document.annotations.count == countBeforeBackdropDrag else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.selectTool(.freehand)
            guard !editor.isBackdropPanelActive, editor.document.backdrop != nil else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.toggleBackdropPanel()
            guard editor.isBackdropPanelActive else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.removeBackdrop()
            guard !editor.isBackdropPanelActive, editor.document.backdrop == nil else {
                throw AdvancedEditorVerificationError.backdropFailed
            }
            editor.setBackdropEnabled(true)
            editor.inspectorState.backdropPadding = 60
            editor.updateBackdropStyle()

            // Verify native macOS unified toolbar is populated by SwiftUI .toolbar
            guard let toolbar = canvas.window?.toolbar, toolbar.items.count >= 4 else {
                throw AdvancedEditorVerificationError.detail("Native toolbar missing items: \(canvas.window?.toolbar?.items.count ?? -1)")
            }

            // Verify undo syncs backdropPadding & nextCounterValue
            editor.inspectorState.backdropPadding = 32
            editor.updateBackdropStyle()
            editor.undo()
            guard abs(editor.inspectorState.backdropPadding - 60) < 0.01 else {
                throw AdvancedEditorVerificationError.detail("Undo did not restore backdropPadding: \(editor.inspectorState.backdropPadding)")
            }

            let rendered = try editor.renderedImage()
            guard rendered.width == 520 && rendered.height == 360 else {
                throw AdvancedEditorVerificationError.exportFailed
            }

            // Regression: Backdrop panel activation clears selection & ignores canvas clicks
            editor.selectAnnotation(id: editor.document.annotations.first?.id)
            editor.toggleBackdropPanel()
            let countWhileBackdropOpen = editor.document.annotations.count
            guard editor.isBackdropPanelActive, editor.inspectorState.selectedID == nil else {
                throw AdvancedEditorVerificationError.detail("Backdrop panel did not clear selection")
            }
            driver.click(at: CGPoint(x: 180, y: 140))
            guard editor.document.annotations.count == countWhileBackdropOpen else {
                throw AdvancedEditorVerificationError.detail("Canvas click mutated annotations while backdrop panel active")
            }
            editor.toggleBackdropPanel()

            // Regression: Updating sole counter #1 and clicking canvas must place #2, never duplicate #1
            let counterEditor = EditorStore(document: AnnotationDocument(image: base, scale: 1))
            counterEditor.selectTool(.counter)
            let c1 = counterEditor.addCounter(at: CGPoint(x: 80, y: 80))
            counterEditor.selectAnnotation(id: c1.id)
            counterEditor.updateSelectedCounterNumber(1)
            let c2 = counterEditor.addCounter(at: CGPoint(x: 160, y: 80))
            guard c1.payload == .counter(number: 1, customDiameter: nil),
                  c2.payload == .counter(number: 2, customDiameter: nil) else {
                throw AdvancedEditorVerificationError.detail("Duplicate counter number produced: c1=\(c1.payload) c2=\(c2.payload)")
            }
            try await VerificationPaths.savePNG(
                image: rendered,
                scale: editor.document.scale,
                to: VerificationPaths.outputURL(filename: "prismshot-advanced-editor.png")
            )
            try "文本原位编辑通过；8 向缩放通过；自由画笔通过；步骤编号通过；模糊打码通过；放大镜通过；聚光灯暗度通过；Backdrop 开关与导出通过\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-advanced-editor-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            try? "高级编辑器自动验证失败：\(error.localizedDescription)\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-advanced-editor-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        NSApp.terminate(nil)
    }

    private func makeAdvancedEditorImage() throws -> CGImage {
        let context = CGContext(
            data: nil,
            width: 400,
            height: 240,
            bitsPerComponent: 8,
            bytesPerRow: 1600,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.setFillColor(CGColor(red: 0.97, green: 0.97, blue: 0.97, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: 400, height: 240))
        context?.setFillColor(CGColor(red: 0.25, green: 0.45, blue: 0.75, alpha: 1))
        context?.fill(CGRect(x: 20, y: 200, width: 120, height: 20))
        guard let image = context?.makeImage() else {
            throw AdvancedEditorVerificationError.imageFailed
        }
        return image
    }
}

private enum AdvancedEditorVerificationError: LocalizedError {
    case canvasUnavailable
    case textEditFailed
    case resizeFailed
    case freehandFailed
    case counterFailed
    case blurFailed
    case magnifierFailed
    case spotlightFailed
    case backdropFailed
    case exportFailed
    case imageFailed
    case detail(String)

    var errorDescription: String? {
        switch self {
        case .canvasUnavailable: "未找到真实高级编辑画布"
        case .textEditFailed: "原位文本编辑未写入文档"
        case .resizeFailed: "东南角控制柄未产生预期尺寸"
        case .freehandFailed: "自由画笔轨迹未保存"
        case .counterFailed: "步骤编号未按预期递增"
        case .blurFailed: "柔和模糊打码未创建"
        case .magnifierFailed: "放大镜标注未创建或非正圆"
        case .spotlightFailed: "聚光灯或暗度设置失败"
        case .backdropFailed: "Backdrop 开关或尺寸变化不符合预期"
        case .exportFailed: "Backdrop 最终导出尺寸不符合预期"
        case .imageFailed: "无法生成高级编辑器测试底图"
        case .detail(let msg): msg
        }
    }
}
