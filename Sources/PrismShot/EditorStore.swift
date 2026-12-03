import AnnotationEditorKit
import CoreGraphics
import ImageProcessingKit
import OutputAndCloudKit
import SwiftUI

@MainActor
enum EditorTool: String, CaseIterable, Identifiable {
    case select, rectangle, ellipse, arrow, counter, text, freehand, blur, magnifier, spotlight, crop
    var id: String { rawValue }
    var title: String {
        switch self {
        case .select: "选择"
        case .rectangle: "矩形"
        case .ellipse: "椭圆"
        case .arrow: "箭头"
        case .counter: "编号"
        case .text: "文字"
        case .freehand: "画笔"
        case .blur: "模糊"
        case .magnifier: "放大镜"
        case .spotlight: "聚光灯"
        case .crop: "裁剪"
        }
    }
    var symbolName: String {
        switch self {
        case .select: "cursorarrow"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        case .arrow: "arrow.up.right"
        case .counter: "1.circle"
        case .text: "character.textbox"
        case .freehand: "scribble.variable"
        case .blur: "drop.halffull"
        case .magnifier: "plus.magnifyingglass"
        case .spotlight: "sun.max.circle"
        case .crop: "crop"
        }
    }
}

@MainActor
final class EditorStore: ObservableObject {
    @Published var document: AnnotationDocument
    @Published var selectedID: UUID?
    @Published var tool: EditorTool = .select
    @Published var color = Color(.sRGB, red: 1.0, green: 0.231, blue: 0.188, opacity: 1)
    @Published var lineWidth = 4.0
    @Published var text = "文本标注"
    @Published var textSize = 24.0
    @Published var isEditingInlineText = false
    @Published var isEditingHexField = false
    @Published var isEditingZoomField = false
    @Published var zoom = 1.0
    @Published var pendingCrop: CGRect?
    @Published var errorMessage: String?
    @Published var editorStatus = ""
    @Published var nextCounterValue = 1
    @Published var blurIntensity = 1.0
    @Published var magnification = 2.0
    @Published var spotlightDimOpacity = 0.55
    @Published var textBackgroundEnabled = false
    @Published private(set) var renderRevision = 0
    @Published var backdropPreset: BackdropStylePreset = .adaptive
    @Published var customBackdropColor = Color(.sRGB, red: 0.38, green: 0.48, blue: 0.92, opacity: 1)
    @Published var backdropPadding = 40.0
    @Published var counterDiameter = 32.0
    @Published var isBackdropPanelActive = false

    var onCommitInlineText: (() -> Void)?
    var onCancelInlineText: (() -> Void)?

    var isEditingTextInput: Bool {
        isEditingInlineText || isEditingHexField || isEditingZoomField
    }

    private var history = AnnotationHistory()
    private var gestureStart: AnnotationDocument?
    private var styleEditStart: AnnotationDocument?
    private var backdropEditStart: AnnotationDocument?
    private var draftTextStart: AnnotationDocument?
    private var draftTextID: UUID?
    private var isSyncingSelection = false
    private(set) var isAutoFitZoom = true
    private var lastViewportSize: CGSize = .zero

    var maxAutoFitZoom: Double {
        min(3.0, max(2.0, document.scale * 1.5))
    }

    init(document: AnnotationDocument) {
        self.document = document
        let size = document.canvasSize
        let fitW = 860.0 / max(1.0, size.width)
        let fitH = 380.0 / max(1.0, size.height)
        let cap = min(3.0, max(2.0, document.scale * 1.5))
        self.zoom = min(cap, max(0.25, min(fitW, fitH)))
        self.nextCounterValue = document.nextCounterNumber()
        let shortSide = min(document.baseCanvasSize.width, document.baseCanvasSize.height)
        let minPad = max(6.0, min(14.0, (shortSide * 0.04).rounded()))
        let maxPad = max(64.0, min(120.0, (shortSide * 0.24).rounded()))
        self.backdropPadding = (minPad + (maxPad - minPad) * 0.35).rounded()
    }

    var backdropPaddingRange: ClosedRange<Double> {
        BackdropPalette.paddingRange(for: document.baseCanvasSize)
    }

    func defaultBackdropPadding() -> Double {
        let range = backdropPaddingRange
        return (range.lowerBound + (range.upperBound - range.lowerBound) * 0.35).rounded()
    }

    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }

    var selectedAnnotation: Annotation? {
        guard let selectedID else { return nil }
        return document.annotations.first { $0.id == selectedID }
    }

    func bumpRevision() {
        renderRevision &+= 1
    }

    func updateAutoFit(for viewportSize: CGSize) {
        guard viewportSize.width > 40, viewportSize.height > 40 else { return }
        lastViewportSize = viewportSize
        guard isAutoFitZoom else { return }
        let size = document.canvasSize
        let availableW = max(120.0, viewportSize.width - 24)
        let availableH = max(120.0, viewportSize.height - 24)
        let fitW = availableW / max(1.0, size.width)
        let fitH = availableH / max(1.0, size.height)
        let target = min(maxAutoFitZoom, max(0.25, min(fitW, fitH)))
        if abs(zoom - target) > 0.005 {
            zoom = target
            bumpRevision()
        }
    }

    func resetZoomToFit() {
        isAutoFitZoom = true
        if lastViewportSize.width > 40, lastViewportSize.height > 40 {
            updateAutoFit(for: lastViewportSize)
        } else {
            let size = document.canvasSize
            let fitW = 860.0 / max(1.0, size.width)
            let fitH = 380.0 / max(1.0, size.height)
            zoom = min(maxAutoFitZoom, max(0.25, min(fitW, fitH)))
            bumpRevision()
        }
    }

    func stepZoom(by delta: Double) {
        setZoom(zoom + delta)
    }

    func setZoom(_ value: Double) {
        isAutoFitZoom = false
        zoom = min(4.0, max(0.25, value))
        bumpRevision()
    }

    func setZoomPercentage(_ percent: Double) {
        setZoom(percent / 100.0)
    }

    func multiplyZoom(by factor: Double) {
        setZoom(zoom * factor)
    }

    private func reapplyAutoFitIfNeeded() {
        guard isAutoFitZoom, lastViewportSize.width > 40, lastViewportSize.height > 40 else { return }
        updateAutoFit(for: lastViewportSize)
    }

    func beginGesture() {
        gestureStart = document
    }

    func endGesture(changed: Bool) {
        if changed, let gestureStart {
            history.push(gestureStart)
        }
        gestureStart = nil
        bumpRevision()
    }

    func commitPendingInlineTextIfNeeded() {
        if isEditingInlineText {
            onCommitInlineText?()
        }
    }

    func cancelPendingInlineTextIfNeeded() {
        if isEditingInlineText {
            onCancelInlineText?()
        }
    }

    private func isActiveDraft(_ id: UUID) -> Bool {
        draftTextStart != nil && draftTextID == id
    }

    func selectTool(_ newTool: EditorTool) {
        if isEditingInlineText && newTool != .text {
            commitPendingInlineTextIfNeeded()
        }
        isBackdropPanelActive = false
        tool = newTool
        if newTool != .select {
            if !(newTool == .text && isEditingInlineText) {
                selectedID = nil
            }
        }
        if newTool != .crop {
            pendingCrop = nil
        }
        bumpRevision()
    }

    func toggleBackdropPanel() {
        commitPendingInlineTextIfNeeded()
        if document.backdrop == nil {
            setBackdropEnabled(true)
            isBackdropPanelActive = true
            selectedID = nil
            pendingCrop = nil
        } else if !isBackdropPanelActive {
            isBackdropPanelActive = true
            selectedID = nil
            pendingCrop = nil
        } else {
            isBackdropPanelActive = false
        }
        bumpRevision()
    }

    func removeBackdrop() {
        setBackdropEnabled(false)
        isBackdropPanelActive = false
    }

    func selectAnnotation(id: UUID?) {
        let wasCounterSelected = selectedAnnotation?.kind == .counter
        if id != nil {
            isBackdropPanelActive = false
        }
        styleEditStart = nil
        selectedID = id
        if let id, let annotation = document.annotations.first(where: { $0.id == id }) {
            isSyncingSelection = true
            color = Color(
                .sRGB,
                red: annotation.color.red,
                green: annotation.color.green,
                blue: annotation.color.blue,
                opacity: annotation.color.alpha
            )
            lineWidth = annotation.lineWidth
            blurIntensity = annotation.blurIntensity
            magnification = annotation.magnification
            spotlightDimOpacity = annotation.dimOpacity
            textBackgroundEnabled = annotation.textBackground != nil
            if annotation.kind == .text {
                textSize = annotation.textSize
                text = annotation.text
            }
            if annotation.kind == .counter {
                nextCounterValue = min(99, max(1, annotation.counterNumber))
                counterDiameter = max(24, min(64, min(annotation.bounds.width, annotation.bounds.height)))
            } else if wasCounterSelected {
                nextCounterValue = min(99, max(1, document.nextCounterNumber()))
            }
            isSyncingSelection = false
        } else if wasCounterSelected {
            nextCounterValue = min(99, max(1, document.nextCounterNumber()))
        }
        bumpRevision()
    }

    func addAnnotation(_ annotation: Annotation) {
        commit {
            document.annotations.append(annotation)
            selectedID = annotation.id
        }
    }

    @discardableResult
    func addCounter(at point: CGPoint) -> Annotation {
        var number = min(99, max(1, nextCounterValue))
        if let selected = selectedAnnotation, selected.kind == .counter, selected.counterNumber == number {
            number = min(99, max(1, document.nextCounterNumber()))
        }
        let radius = max(12.0, counterDiameter / 2.0)
        let annotation = Annotation(
            kind: .counter,
            start: CGPoint(x: point.x - radius, y: point.y - radius),
            end: CGPoint(x: point.x + radius, y: point.y + radius),
            color: rgbaColor(),
            counterNumber: number
        )
        addAnnotation(annotation)
        nextCounterValue = min(99, max(number + 1, document.nextCounterNumber()))
        editorStatus = "已添加步骤编号 \(number)"
        return annotation
    }

    func applyLiveCounterDiameter() {
        let clamped = max(24.0, min(64.0, counterDiameter))
        counterDiameter = clamped
        guard !isSyncingSelection,
              let selectedID,
              let index = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .counter }) else { return }
        let bounds = document.annotations[index].bounds
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = clamped / 2.0
        commit {
            document.annotations[index].start = CGPoint(x: center.x - radius, y: center.y - radius)
            document.annotations[index].end = CGPoint(x: center.x + radius, y: center.y + radius)
            editorStatus = "已调整步骤编号大小"
        }
    }

    func updateSelectedCounterNumber(_ value: Int) {
        let clamped = min(99, max(1, value))
        nextCounterValue = clamped
        guard !isSyncingSelection,
              let selectedID,
              let index = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .counter }),
              document.annotations[index].counterNumber != clamped else { return }
        commit {
            document.annotations[index].counterNumber = clamped
            editorStatus = "已将选中编号修改为 \(clamped)"
        }
    }

    func deleteSelected() {
        guard let selectedID else { return }
        if isActiveDraft(selectedID) {
            cancelPendingInlineTextIfNeeded()
            discardDraftTextAnnotation(id: selectedID)
            return
        }
        if isEditingInlineText {
            cancelPendingInlineTextIfNeeded()
        }
        let wasCounter = selectedAnnotation?.kind == .counter
        commit {
            document.annotations.removeAll { $0.id == selectedID }
            self.selectedID = nil
        }
        if wasCounter {
            nextCounterValue = min(99, max(1, document.nextCounterNumber()))
        }
    }

    func applyLiveColor(isEditing: Bool = false) {
        guard !isSyncingSelection,
              let selectedID,
              let index = document.annotations.firstIndex(where: { $0.id == selectedID }) else { return }
        let rgba = rgbaColor()
        if isActiveDraft(selectedID) {
            if document.annotations[index].color != rgba {
                document.annotations[index].color = rgba
                if document.annotations[index].kind == .text,
                   document.annotations[index].textBackground != nil {
                    document.annotations[index].textBackground = rgba
                }
                bumpRevision()
            }
            return
        }
        if styleEditStart == nil {
            styleEditStart = document
        }
        if document.annotations[index].color != rgba {
            document.annotations[index].color = rgba
            if document.annotations[index].kind == .text,
               document.annotations[index].textBackground != nil {
                document.annotations[index].textBackground = rgba
            }
            bumpRevision()
        }
        if !isEditing {
            commitStyleEditIfChanged()
        }
    }

    func applyLiveLineWidth(isEditing: Bool) {
        guard !isSyncingSelection,
              let selectedID,
              let index = document.annotations.firstIndex(where: { $0.id == selectedID }) else { return }
        if styleEditStart == nil {
            styleEditStart = document
        }
        document.annotations[index].lineWidth = lineWidth
        bumpRevision()
        if !isEditing {
            commitStyleEditIfChanged()
        }
    }

    func applyLiveBlurIntensity(isEditing: Bool) {
        guard !isSyncingSelection,
              let selectedID,
              let index = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .blur }) else { return }
        if styleEditStart == nil {
            styleEditStart = document
        }
        document.annotations[index].blurIntensity = blurIntensity
        bumpRevision()
        if !isEditing {
            commitStyleEditIfChanged()
        }
    }

    func applyLiveMagnification(isEditing: Bool = false) {
        guard !isSyncingSelection else { return }
        let targetIndex: Int?
        if let selectedID,
           let idx = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .magnifier }) {
            targetIndex = idx
        } else if tool == .magnifier,
                  let idx = document.annotations.lastIndex(where: { $0.kind == .magnifier }) {
            targetIndex = idx
        } else {
            targetIndex = nil
        }
        guard let index = targetIndex else { return }
        if styleEditStart == nil {
            styleEditStart = document
        }
        document.annotations[index].magnification = magnification
        bumpRevision()
        if !isEditing {
            commitStyleEditIfChanged()
        }
    }

    func applyLiveSpotlightOpacity(isEditing: Bool) {
        guard !isSyncingSelection else { return }
        let indices: [Int]
        if let selectedID,
           let idx = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .spotlight }) {
            indices = [idx]
        } else {
            indices = document.annotations.indices.filter { document.annotations[$0].kind == .spotlight }
        }
        guard !indices.isEmpty else { return }
        if styleEditStart == nil {
            styleEditStart = document
        }
        for idx in indices {
            document.annotations[idx].dimOpacity = spotlightDimOpacity
        }
        bumpRevision()
        if !isEditing {
            commitStyleEditIfChanged()
        }
    }

    func applyLiveTextBackground() {
        guard !isSyncingSelection,
              let selectedID,
              let index = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .text }) else { return }
        let bg = defaultTextBackground()
        guard document.annotations[index].textBackground != bg else { return }
        if isActiveDraft(selectedID) {
            document.annotations[index].textBackground = bg
            bumpRevision()
            return
        }
        commit {
            document.annotations[index].textBackground = bg
        }
    }

    func applyLiveTextSize() {
        guard !isSyncingSelection,
              let selectedID,
              let index = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .text }) else { return }
        let clampedSize = min(144, max(8, textSize))
        guard abs(document.annotations[index].textSize - clampedSize) > 0.01 else { return }
        if isActiveDraft(selectedID) {
            document.annotations[index].textSize = clampedSize
            if !isEditingInlineText {
                let current = document.annotations[index]
                let fitted = fittedClampedTextBounds(
                    text: current.text,
                    textSize: clampedSize,
                    origin: current.bounds.origin
                )
                document.annotations[index].start = fitted.origin
                document.annotations[index].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
            }
            bumpRevision()
            return
        }
        commit {
            document.annotations[index].textSize = clampedSize
            if !isEditingInlineText {
                let current = document.annotations[index]
                let fitted = fittedClampedTextBounds(
                    text: current.text,
                    textSize: clampedSize,
                    origin: current.bounds.origin
                )
                document.annotations[index].start = fitted.origin
                document.annotations[index].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
            }
        }
    }

    func beginDraftTextAnnotation(at point: CGPoint) -> Annotation {
        draftTextStart = document
        let fitted = fittedClampedTextBounds(
            text: "",
            textSize: textSize,
            origin: point
        )
        let annotation = Annotation(
            kind: .text,
            start: fitted.origin,
            end: CGPoint(x: fitted.maxX, y: fitted.maxY),
            color: rgbaColor(),
            lineWidth: lineWidth,
            text: "",
            textSize: textSize,
            textBackground: defaultTextBackground()
        )
        draftTextID = annotation.id
        document.annotations.append(annotation)
        selectedID = annotation.id
        bumpRevision()
        return annotation
    }

    func commitDraftTextAnnotation(id: UUID, text rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let startDoc = draftTextStart, draftTextID == id else {
            updateText(id: id, text: rawText)
            return
        }
        draftTextStart = nil
        draftTextID = nil
        if trimmed.isEmpty {
            document.annotations.removeAll { $0.id == id }
            if selectedID == id { selectedID = nil }
            bumpRevision()
            return
        }
        guard let index = document.annotations.firstIndex(where: { $0.id == id && $0.kind == .text }) else {
            return
        }
        let current = document.annotations[index]
        let fitted = fittedClampedTextBounds(
            text: rawText,
            textSize: current.textSize,
            origin: current.bounds.origin
        )
        document.annotations[index].text = rawText
        document.annotations[index].start = fitted.origin
        document.annotations[index].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
        history.push(startDoc)
        selectedID = id
        self.text = rawText
        editorStatus = "已添加文字标注"
        bumpRevision()
    }

    func discardDraftTextAnnotation(id: UUID) {
        guard draftTextStart != nil, draftTextID == id else { return }
        draftTextStart = nil
        draftTextID = nil
        document.annotations.removeAll { $0.id == id }
        if selectedID == id { selectedID = nil }
        bumpRevision()
    }

    func fittedClampedTextBounds(text: String, textSize: Double, origin: CGPoint) -> CGRect {
        let canvas = document.canvasSize
        let margin = 10.0
        let safeX = min(max(margin, origin.x), max(margin, canvas.width - 72))
        let safeY = min(max(margin, origin.y), max(margin, canvas.height - max(32, textSize * 1.45) - margin))
        let maxWidth = max(120, canvas.width - safeX - margin)
        var fitted = AnnotationRenderer.fittedTextBounds(
            text: text,
            textSize: textSize,
            origin: CGPoint(x: safeX, y: safeY),
            maxWidth: maxWidth
        )
        if fitted.maxX > canvas.width - margin {
            fitted.origin.x = max(margin, canvas.width - margin - fitted.width)
        }
        if fitted.maxY > canvas.height - margin {
            fitted.origin.y = max(margin, canvas.height - margin - fitted.height)
        }
        fitted.size.width = min(fitted.width, max(40, canvas.width - fitted.minX))
        fitted.size.height = min(fitted.height, max(20, canvas.height - fitted.minY))
        return fitted
    }

    private func commitStyleEditIfChanged() {
        guard let styleEditStart else { return }
        self.styleEditStart = nil
        if styleEditStart.annotations != document.annotations {
            history.push(styleEditStart)
        }
        bumpRevision()
    }

    func applyStyleToSelected() {
        guard let selectedID else { return }
        let rgba = rgbaColor()
        commit {
            guard let index = document.annotations.firstIndex(where: { $0.id == selectedID }) else { return }
            document.annotations[index].color = rgba
            document.annotations[index].lineWidth = lineWidth
            switch document.annotations[index].kind {
            case .blur:
                document.annotations[index].blurIntensity = blurIntensity
            case .magnifier:
                document.annotations[index].magnification = magnification
            case .text:
                document.annotations[index].textBackground = defaultTextBackground()
            case .counter:
                document.annotations[index].counterNumber = min(99, max(1, nextCounterValue))
            default:
                break
            }
        }
    }

    func defaultTextBackground() -> RGBAColor? {
        textBackgroundEnabled ? rgbaColor() : nil
    }

    func rotate() {
        commitPendingInlineTextIfNeeded()
        commit {
            try document.rotateClockwise()
            pendingCrop = nil
            selectedID = nil
        }
        reapplyAutoFitIfNeeded()
    }

    func applyCrop() {
        commitPendingInlineTextIfNeeded()
        guard let pendingCrop else { return }
        commit {
            try document.crop(to: pendingCrop)
            self.pendingCrop = nil
            selectedID = nil
            tool = .select
            if let backdrop = document.backdrop {
                backdropPadding = backdrop.padding
            }
        }
        reapplyAutoFitIfNeeded()
    }

    func undo() {
        if isEditingInlineText {
            cancelPendingInlineTextIfNeeded()
            return
        }
        guard let previous = history.undo(current: document) else { return }
        document = previous
        syncAfterHistoryChange()
    }

    func redo() {
        if isEditingInlineText {
            commitPendingInlineTextIfNeeded()
        }
        guard let next = history.redo(current: document) else { return }
        document = next
        syncAfterHistoryChange()
    }

    private func syncAfterHistoryChange() {
        selectedID = nil
        pendingCrop = nil
        styleEditStart = nil
        backdropEditStart = nil
        draftTextStart = nil
        draftTextID = nil
        nextCounterValue = min(99, max(1, document.nextCounterNumber()))
        if let backdrop = document.backdrop {
            backdropPadding = backdrop.padding
        } else {
            isBackdropPanelActive = false
        }
        reapplyAutoFitIfNeeded()
        bumpRevision()
    }

    func renderedImage() throws -> CGImage {
        guard let image = AnnotationRenderer.render(document: document) else {
            throw AnnotationRenderError.renderingFailed
        }
        return image
    }

    func updateText(id: UUID, text rawText: String) {
        guard let index = document.annotations.firstIndex(where: { $0.id == id && $0.kind == .text }) else { return }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            commit {
                document.annotations.removeAll { $0.id == id }
                if selectedID == id { selectedID = nil }
                editorStatus = "已移除空白文字标注"
            }
            return
        }
        let current = document.annotations[index]
        let fitted = fittedClampedTextBounds(
            text: rawText,
            textSize: current.textSize,
            origin: current.bounds.origin
        )
        guard current.text != rawText || abs(current.bounds.width - fitted.width) > 0.5 || abs(current.bounds.height - fitted.height) > 0.5 else {
            selectedID = id
            bumpRevision()
            return
        }
        commit {
            document.annotations[index].text = rawText
            document.annotations[index].start = fitted.origin
            document.annotations[index].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
            selectedID = id
            self.text = rawText
            editorStatus = "已更新文字标注"
        }
    }

    func applySpotlightOpacity(_ key: Int) {
        guard (1...9).contains(key) else { return }
        spotlightDimOpacity = Double(key) / 10
        commit {
            let index = document.annotations.lastIndex(where: {
                $0.kind == .spotlight && (selectedID == nil || $0.id == selectedID)
            })
            guard let index else { return }
            document.annotations[index].dimOpacity = spotlightDimOpacity
            editorStatus = "聚光灯暗度 \(key * 10)%"
        }
    }

    func setBackdropEnabled(_ enabled: Bool) {
        commit {
            if enabled, document.backdrop == nil {
                let range = backdropPaddingRange
                backdropPadding = min(range.upperBound, max(range.lowerBound, backdropPadding))
                let config = BackdropPalette.config(
                    for: backdropPreset,
                    image: document.image,
                    customColor: backdropColor(from: customBackdropColor),
                    padding: backdropPadding,
                    logicalSize: document.baseCanvasSize,
                    outerRounded: true
                )
                translateAll(dx: config.padding, dy: config.padding)
                document.backdrop = config
                editorStatus = "已启用背景美化：\(backdropPreset.title)"
            } else if !enabled, let config = document.backdrop {
                translateAll(dx: -config.padding, dy: -config.padding)
                document.backdrop = nil
                editorStatus = "已移除背景美化"
            }
        }
        reapplyAutoFitIfNeeded()
    }

    func selectBackdropPreset(_ preset: BackdropStylePreset) {
        backdropPreset = preset
        updateBackdropStyle()
        editorStatus = "背景配色：\(preset.title)"
    }

    func selectCustomBackdropColor(isEditing: Bool = false) {
        backdropPreset = .custom
        guard document.backdrop != nil else { return }
        if backdropEditStart == nil {
            backdropEditStart = document
        }
        document.backdrop = BackdropPalette.config(
            for: .custom,
            image: document.image,
            customColor: backdropColor(from: customBackdropColor),
            padding: backdropPadding,
            logicalSize: document.baseCanvasSize,
            outerRounded: true
        )
        bumpRevision()
        if !isEditing, let start = backdropEditStart {
            backdropEditStart = nil
            if start.backdrop != document.backdrop {
                history.push(start)
            }
            editorStatus = "背景配色：自选配色"
        }
    }

    func updateBackdropPaddingLive(isEditing: Bool) {
        guard let current = document.backdrop else { return }
        if backdropEditStart == nil {
            backdropEditStart = document
        }
        let delta = backdropPadding - current.padding
        if abs(delta) > 0.001 {
            translateAll(dx: delta, dy: delta)
        }
        document.backdrop = BackdropPalette.config(
            for: backdropPreset,
            image: document.image,
            customColor: backdropColor(from: customBackdropColor),
            padding: backdropPadding,
            logicalSize: document.baseCanvasSize,
            outerRounded: true
        )
        reapplyAutoFitIfNeeded()
        bumpRevision()
        if !isEditing, let start = backdropEditStart {
            backdropEditStart = nil
            if abs((start.backdrop?.padding ?? 0) - backdropPadding) > 0.001 {
                history.push(start)
            }
        }
    }

    func updateBackdropStyle() {
        commit {
            guard let current = document.backdrop else { return }
            let delta = backdropPadding - current.padding
            if abs(delta) > 0.001 {
                translateAll(dx: delta, dy: delta)
            }
            document.backdrop = BackdropPalette.config(
                for: backdropPreset,
                image: document.image,
                customColor: backdropColor(from: customBackdropColor),
                padding: backdropPadding,
                logicalSize: document.baseCanvasSize,
                outerRounded: true
            )
        }
        reapplyAutoFitIfNeeded()
    }

    private func translateAll(dx: Double, dy: Double) {
        document.annotations = document.annotations.map { annotation in
            var copy = annotation
            copy.translate(by: CGVector(dx: dx, dy: dy))
            return copy
        }
    }

    private func backdropColor(from color: Color) -> BackdropColor {
        let converted = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.white
        return BackdropColor(
            red: converted.redComponent,
            green: converted.greenComponent,
            blue: converted.blueComponent,
            alpha: converted.alphaComponent
        )
    }

    func rgbaColor() -> RGBAColor {
        let converted = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.red
        return RGBAColor(
            red: converted.redComponent,
            green: converted.greenComponent,
            blue: converted.blueComponent,
            alpha: converted.alphaComponent
        )
    }

    private func commit(_ mutation: () throws -> Void) {
        let previous = document
        do {
            try mutation()
            history.push(previous)
            bumpRevision()
        } catch {
            document = previous
            errorMessage = error.localizedDescription
        }
    }
}
