import AnnotationEditorKit
import CoreGraphics
import ImageProcessingKit
import OutputAndCloudKit
import SwiftUI

@MainActor
public enum EditorTool: String, CaseIterable, Identifiable {
    case select, rectangle, ellipse, arrow, counter, text, freehand, blur, magnifier, spotlight, crop
    public var id: String { rawValue }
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
public final class EditorStore: ObservableObject {
    @Published public var document: AnnotationDocument
    @Published public var selectedID: UUID?
    @Published public var tool: EditorTool = .select
    @Published public var color = Color(.sRGB, red: 1.0, green: 0.231, blue: 0.188, opacity: 1)
    @Published public var lineWidth = 4.0
    @Published public var text = "文本标注"
    @Published public var textSize = 24.0
    @Published public var isEditingInlineText = false
    @Published public var isEditingHexField = false
    @Published public var isEditingZoomField = false
    @Published public var zoom = 1.0
    @Published public var pendingCrop: CGRect?
    @Published public var errorMessage: String?
    @Published public var editorStatus = ""
    @Published public var nextCounterValue = 1
    @Published public var blurIntensity = 1.0
    @Published public var magnification = 2.0
    @Published public var spotlightDimOpacity = 0.55
    @Published public private(set) var renderRevision = 0
    @Published public var textBackgroundEnabled = false
    @Published public var backdropPreset: BackdropStylePreset = .adaptive
    @Published public var customBackdropColor = Color(.sRGB, red: 0.38, green: 0.48, blue: 0.92, opacity: 1)
    @Published public var backdropPadding = 40.0
    @Published public var counterDiameter = 32.0
    @Published public var isBackdropPanelActive = false
    @Published public var isLiveTextActive = false
    @Published public var isInspectorVisible = false
    @Published public var liveTextSelectedText = ""
    @Published public var isLiveTextAnalyzing = false
    @Published var isEditingInspectorText = false

    public let inspectorOCR = QuickOCRStore()

    var onCommitInlineText: (() -> Void)?
    var onCancelInlineText: (() -> Void)?

    public var isEditingTextInput: Bool {
        isEditingInlineText || isEditingHexField || isEditingZoomField || isEditingInspectorText
    }

    var shouldYieldCopyShortcut: Bool {
        isEditingTextInput || (isLiveTextActive && !liveTextSelectedText.isEmpty)
    }

    private var lastInspectorImageID: ObjectIdentifier?

    private var history = AnnotationHistory()
    private var gestureStart: AnnotationDocument?
    private var styleEditStart: AnnotationDocument?
    private var backdropEditStart: AnnotationDocument?
    private var draftTextStart: AnnotationDocument?
    private var draftTextID: UUID?
    private var isSyncingSelection = false
    public private(set) var isAutoFitZoom = true
    private var lastViewportSize: CGSize = .zero

    var maxAutoFitZoom: Double {
        min(3.0, max(2.0, document.scale * 1.5))
    }

    public init(document: AnnotationDocument) {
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

    public var backdropPaddingRange: ClosedRange<Double> {
        BackdropPalette.paddingRange(for: document.baseCanvasSize)
    }

    func defaultBackdropPadding() -> Double {
        let range = backdropPaddingRange
        return (range.lowerBound + (range.upperBound - range.lowerBound) * 0.35).rounded()
    }

    public var canUndo: Bool { history.canUndo }
    public var canRedo: Bool { history.canRedo }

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

    public func resetZoomToFit() {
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

    public func setZoomPercentage(_ percent: Double) {
        setZoom(percent / 100.0)
    }

    public func multiplyZoom(by factor: Double) {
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

    public func commitPendingInlineTextIfNeeded() {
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

    public func selectTool(_ newTool: EditorTool) {
        if isEditingInlineText && newTool != .text {
            commitPendingInlineTextIfNeeded()
        }
        isBackdropPanelActive = false
        setLiveTextActive(false)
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

    public func toggleBackdropPanel() {
        commitPendingInlineTextIfNeeded()
        if document.backdrop == nil {
            setBackdropEnabled(true)
            setLiveTextActive(false)
            isBackdropPanelActive = true
            selectedID = nil
            pendingCrop = nil
        } else if !isBackdropPanelActive {
            setLiveTextActive(false)
            isBackdropPanelActive = true
            selectedID = nil
            pendingCrop = nil
        } else {
            isBackdropPanelActive = false
        }
        bumpRevision()
    }

    public func setLiveTextActive(_ active: Bool) {
        if active {
            commitPendingInlineTextIfNeeded()
            selectedID = nil
            isBackdropPanelActive = false
            isLiveTextActive = true
        } else {
            isLiveTextActive = false
            liveTextSelectedText = ""
            isLiveTextAnalyzing = false
        }
        bumpRevision()
    }

    public func openInspector(
        autoTranslate: Bool,
        activateLiveText: Bool = false,
        imageOverride: CGImage? = nil,
        selectedTextOverride: String? = nil
    ) {
        isInspectorVisible = true
        if activateLiveText {
            setLiveTextActive(true)
        }
        if let text = selectedTextOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            Task { await inspectorOCR.loadAndTranslate(text: text, autoTranslate: autoTranslate) }
            return
        }
        if autoTranslate {
            let selected = liveTextSelectedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !selected.isEmpty {
                Task { await inspectorOCR.loadAndTranslate(text: selected, autoTranslate: true) }
                return
            }
        }
        let targetImage = imageOverride ?? document.image
        let imageID = ObjectIdentifier(targetImage)
        if lastInspectorImageID != imageID || inspectorOCR.recognizedText.isEmpty {
            lastInspectorImageID = imageID
            Task { await inspectorOCR.runOCR(on: targetImage, autoTranslate: autoTranslate) }
        } else {
            inspectorOCR.isTranslationExpanded = autoTranslate
            if autoTranslate && (inspectorOCR.translatedText.isEmpty || inspectorOCR.errorMessage != nil) {
                Task { await inspectorOCR.runTranslation() }
            }
        }
    }

    public func closeInspector() {
        isInspectorVisible = false
        isEditingInspectorText = false
        setLiveTextActive(false)
    }

    public func removeBackdrop() {
        setBackdropEnabled(false)
        isBackdropPanelActive = false
    }

    public func selectAnnotation(id: UUID?) {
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

    public func addAnnotation(_ annotation: Annotation) {
        commit {
            document.annotations.append(annotation)
            selectedID = annotation.id
        }
    }

    @discardableResult
    public func addCounter(at point: CGPoint) -> Annotation {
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

    public func applyLiveCounterDiameter() {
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

    public func updateSelectedCounterNumber(_ value: Int) {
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

    private func mutateSelectedStyle(
        matching predicate: (Annotation) -> Bool = { _ in true },
        allowDraft: Bool = false,
        isEditing: Bool = false,
        _ mutation: (inout Annotation) -> Bool
    ) {
        guard !isSyncingSelection,
              let selectedID,
              let index = document.annotations.firstIndex(where: { $0.id == selectedID && predicate($0) }) else {
            return
        }
        let isDraft = isActiveDraft(selectedID)
        if !isDraft && styleEditStart == nil {
            styleEditStart = document
        }
        if mutation(&document.annotations[index]) {
            bumpRevision()
        }
        if isDraft {
            if allowDraft { return }
            styleEditStart = nil
            return
        }
        if !isEditing {
            commitStyleEditIfChanged()
        }
    }

    public func applyLiveColor(isEditing: Bool = false) {
        let rgba = rgbaColor()
        mutateSelectedStyle(allowDraft: true, isEditing: isEditing) { annotation in
            guard annotation.color != rgba else { return false }
            annotation.color = rgba
            if annotation.kind == .text, annotation.textBackground != nil {
                annotation.textBackground = rgba
            }
            return true
        }
    }

    func applyLiveLineWidth(isEditing: Bool) {
        let targetWidth = lineWidth
        mutateSelectedStyle(isEditing: isEditing) { annotation in
            guard annotation.lineWidth != targetWidth else { return false }
            annotation.lineWidth = targetWidth
            return true
        }
    }

    func applyLiveBlurIntensity(isEditing: Bool) {
        let targetIntensity = blurIntensity
        mutateSelectedStyle(matching: { $0.kind == .blur }, isEditing: isEditing) { annotation in
            guard annotation.blurIntensity != targetIntensity else { return false }
            annotation.blurIntensity = targetIntensity
            return true
        }
    }

    private func mutateStyleIndices(
        _ indices: [Int],
        isEditing: Bool,
        _ mutation: (inout Annotation) -> Bool
    ) {
        guard !isSyncingSelection, !indices.isEmpty else { return }
        if styleEditStart == nil {
            styleEditStart = document
        }
        var changed = false
        for idx in indices where mutation(&document.annotations[idx]) {
            changed = true
        }
        if changed {
            bumpRevision()
        }
        if !isEditing {
            commitStyleEditIfChanged()
        }
    }

    func applyLiveMagnification(isEditing: Bool = false) {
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
        let targetScale = magnification
        mutateStyleIndices([index], isEditing: isEditing) { annotation in
            guard annotation.magnification != targetScale else { return false }
            annotation.magnification = targetScale
            return true
        }
    }

    func applyLiveSpotlightOpacity(isEditing: Bool) {
        let indices: [Int]
        if let selectedID,
           let idx = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .spotlight }) {
            indices = [idx]
        } else {
            indices = document.annotations.indices.filter { document.annotations[$0].kind == .spotlight }
        }
        let targetOpacity = spotlightDimOpacity
        mutateStyleIndices(indices, isEditing: isEditing) { annotation in
            guard annotation.dimOpacity != targetOpacity else { return false }
            annotation.dimOpacity = targetOpacity
            return true
        }
    }

    public func applyLiveTextBackground() {
        let bg = defaultTextBackground()
        mutateSelectedStyle(matching: { $0.kind == .text }, allowDraft: true) { annotation in
            guard annotation.textBackground != bg else { return false }
            annotation.textBackground = bg
            return true
        }
    }

    public func applyLiveTextSize() {
        let clampedSize = min(144, max(8, textSize))
        let editingInline = isEditingInlineText
        mutateSelectedStyle(matching: { $0.kind == .text }, allowDraft: true) { annotation in
            guard abs(annotation.textSize - clampedSize) > 0.01 else { return false }
            annotation.textSize = clampedSize
            if !editingInline {
                let fitted = fittedClampedTextBounds(
                    text: annotation.text,
                    textSize: clampedSize,
                    origin: annotation.bounds.origin
                )
                annotation.start = fitted.origin
                annotation.end = CGPoint(x: fitted.maxX, y: fitted.maxY)
            }
            return true
        }
    }

    public func beginDraftTextAnnotation(at point: CGPoint) -> Annotation {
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

    public func discardDraftTextAnnotation(id: UUID) {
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

    func defaultTextBackground() -> RGBAColor? {
        textBackgroundEnabled ? rgbaColor() : nil
    }

    func rotate() {
        commitPendingInlineTextIfNeeded()
        lastInspectorImageID = nil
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
        lastInspectorImageID = nil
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

    public func undo() {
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

    public func renderedImage() throws -> CGImage {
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

    public func applySpotlightOpacity(_ key: Int) {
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

    private func makeBackdropConfig() -> BackdropConfig {
        let custom = srgbComponents(of: customBackdropColor, fallback: .white)
        return BackdropPalette.config(
            for: backdropPreset,
            image: document.image,
            customColor: BackdropColor(red: custom.red, green: custom.green, blue: custom.blue, alpha: custom.alpha),
            padding: backdropPadding,
            logicalSize: document.baseCanvasSize,
            outerRounded: true
        )
    }

    public func setBackdropEnabled(_ enabled: Bool) {
        commit {
            if enabled, document.backdrop == nil {
                let range = backdropPaddingRange
                backdropPadding = min(range.upperBound, max(range.lowerBound, backdropPadding))
                let config = makeBackdropConfig()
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

    public func selectBackdropPreset(_ preset: BackdropStylePreset) {
        backdropPreset = preset
        updateBackdropStyle()
        editorStatus = "背景配色：\(preset.title)"
    }

    private func syncBackdropPadding(from currentPadding: Double) {
        let delta = backdropPadding - currentPadding
        if abs(delta) > 0.001 {
            translateAll(dx: delta, dy: delta)
        }
    }

    private func mutateBackdropLive(
        isEditing: Bool,
        commitStatus: String? = nil,
        syncPadding: Bool = false
    ) {
        guard let current = document.backdrop else { return }
        if backdropEditStart == nil {
            backdropEditStart = document
        }
        if syncPadding {
            syncBackdropPadding(from: current.padding)
        }
        document.backdrop = makeBackdropConfig()
        if syncPadding {
            reapplyAutoFitIfNeeded()
        }
        bumpRevision()
        if !isEditing, let start = backdropEditStart {
            backdropEditStart = nil
            if start.backdrop != document.backdrop {
                history.push(start)
            }
            if let commitStatus {
                editorStatus = commitStatus
            }
        }
    }

    func selectCustomBackdropColor(isEditing: Bool = false) {
        backdropPreset = .custom
        mutateBackdropLive(isEditing: isEditing, commitStatus: "背景配色：自选配色")
    }

    func updateBackdropPaddingLive(isEditing: Bool) {
        mutateBackdropLive(isEditing: isEditing, syncPadding: true)
    }

    public func updateBackdropStyle() {
        commit {
            guard let current = document.backdrop else { return }
            syncBackdropPadding(from: current.padding)
            document.backdrop = makeBackdropConfig()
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

    private func srgbComponents(of color: Color, fallback: NSColor) -> (red: Double, green: Double, blue: Double, alpha: Double) {
        let c = NSColor(color).usingColorSpace(.sRGB) ?? fallback
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent))
    }

    func rgbaColor() -> RGBAColor {
        let c = srgbComponents(of: color, fallback: .red)
        return RGBAColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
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
