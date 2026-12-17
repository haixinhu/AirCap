import AnnotationEditorKit
import Combine
import CoreFoundationKit
import CoreGraphics
import ImageProcessingKit
import OutputAndCloudKit
import SwiftUI

import VisionIntelKit

@MainActor
public enum EditorTool: String, CaseIterable, Identifiable {
    case select, rectangle, ellipse, arrow, counter, text, freehand, highlighter, blur, magnifier, spotlight, crop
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
        case .highlighter: "高亮"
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
        case .highlighter: "highlighter"
        case .blur: "drop.halffull"
        case .magnifier: "plus.magnifyingglass"
        case .spotlight: "sun.max.circle"
        case .crop: "crop"
        }
    }
}

@MainActor
public final class EditorStore: ObservableObject {
    public enum ActiveMode { case backdrop, liveText, translation }

    @Published public var document: AnnotationDocument
    @Published public var selectedID: UUID?
    @Published public var tool: EditorTool = .select
    @Published public var color = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
    @Published public var lineWidth = 5.5
    @Published public var text = "文本标注"
    @Published public var textSize = 24.0
    @Published public var isEditingInlineText = false
    @Published public var isEditingHexField = false
    @Published public var zoom = 1.0
    @Published public var pendingCrop: CGRect?
    @Published public var errorMessage: String?
    @Published public var nextCounterValue = 1
    @Published public var blurIntensity = 1.0
    @Published public var magnification = 2.0
    @Published public var magnifierShape: EffectShape = .oval
    @Published public var spotlightShape: EffectShape = .roundedRect
    @Published public var shapeFillEnabled = false
    @Published public var spotlightDimOpacity = 0.55
    @Published public private(set) var renderRevision = 0
    @Published public var textBackgroundEnabled = false
    @Published public var backdropPreset: BackdropStylePreset = .adaptive
    @Published public var customBackdropColor = Color(.sRGB, red: 0.38, green: 0.48, blue: 0.92, opacity: 1)
    @Published public var backdropPadding = 40.0
    @Published public var counterDiameter = 32.0
    @Published public var isBackdropPanelActive = false
    @Published public var isLiveTextActive = false
    @Published public var liveTextSelectedText = ""
    @Published public var isLiveTextAnalyzing = false
    @Published public var isTranslationActive = false
    public let translationStore = ImageIntelligenceStore()

    private var translationObservation: AnyCancellable?
    var onCommitInlineText, onCancelInlineText: (() -> Void)?
    public var isEditingTextInput: Bool { isEditingInlineText || isEditingHexField }
    var shouldYieldCopyShortcut: Bool { isEditingTextInput || !liveTextSelectedText.isEmpty }

    private var history = AnnotationHistory()
    private var pendingNextCounterValue = 1
    private var pendingMagnifierShape: EffectShape = .oval
    private var pendingSpotlightShape: EffectShape = .roundedRect
    private var pendingShapeFillEnabled = false
    private var standardToolColor = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
    private var standardToolLineWidth = 5.5
    private var highlighterToolColor = Color(.sRGB, red: 1.0, green: 0.94, blue: 0.28, opacity: 1)
    private var highlighterToolLineWidth = 22.0
    private var cachedTextLineFingerprint: CGImageContentFingerprint?
    private var cachedRawTextLines: [TextLineLayout] = []
    private var textLineLoadTask: Task<Void, Never>?
    var cachedRawTextLineCountForTesting: Int {
        cachedRawTextLines.count
    }
    var detectedTextLines: [TextLineLayout] {
        let pad = document.backdrop?.padding ?? 0
        guard pad != 0 else { return cachedRawTextLines }
        return cachedRawTextLines.map { line in
            TextLineLayout(
                rect: line.rect.offsetBy(dx: pad, dy: pad),
                columnIndex: line.columnIndex,
                tokens: line.tokens.map { $0.offsetBy(dx: pad, dy: pad) }
            )
        }
    }
    private var gestureStart, styleEditStart, backdropEditStart, draftTextStart: AnnotationDocument?
    private var draftTextID: UUID?
    private var isSyncingSelection = false
    public private(set) var isAutoFitZoom = true
    private var lastViewportSize: CGSize = .zero
    private var lastZoomHapticTime: ContinuousClock.Instant?

    public var isTallImage: Bool { document.image.height > 8192 || document.image.width > 8192 }
    func exportRoute(using preferences: AppPreferences) -> ImageExportRoute {
        let size = document.canvasSize
        return ImageExportRoutingPolicy.resolve(
            pixelWidth: max(1, Int((size.width * document.scale).rounded())),
            pixelHeight: max(1, Int((size.height * document.scale).rounded())),
            scale: document.scale,
            requestedFormat: preferences.exportFormat
        )
    }
    func exportFormatLabel(using preferences: AppPreferences) -> String {
        exportRoute(using: preferences).effectiveFormat.rawValue.uppercased()
    }
    func saveHelp(using preferences: AppPreferences) -> String {
        let savesDirectly = preferences.autoSaveEnabled && preferences.autoSaveDirectoryURL != nil
        return "\(savesDirectly ? "自动保存" : "保存") \(exportFormatLabel(using: preferences))\(savesDirectly ? "" : "…") (⌘S)"
    }
    var maxAutoFitZoom: Double { min(3.0, max(2.0, document.scale * 1.5)) }
    public var backdropPaddingRange: ClosedRange<Double> { BackdropPalette.paddingRange(for: document.baseCanvasSize) }
    public var canUndo: Bool { history.canUndo }
    public var canRedo: Bool { history.canRedo }
    var selectedAnnotation: Annotation? { selectedID.flatMap { id in document.annotations.first { $0.id == id } } }
    public var isFillableShapeContext: Bool {
        if let sel = selectedAnnotation { return sel.kind.supportsFill }
        return tool == .rectangle || tool == .ellipse
    }

    public init(document: AnnotationDocument) {
        self.document = document
        let sz = document.canvasSize, cap = min(3.0, max(2.0, document.scale * 1.5))
        if sz.height > sz.width * 2.2 {
            self.zoom = min(1.0, max(0.25, 860.0 / max(1.0, sz.width)))
        } else {
            self.zoom = min(cap, max(0.25, min(860.0 / max(1.0, sz.width), 380.0 / max(1.0, sz.height))))
        }
        self.nextCounterValue = document.nextCounterNumber()
        let r = BackdropPalette.paddingRange(for: document.baseCanvasSize)
        self.backdropPadding = (r.lowerBound + (r.upperBound - r.lowerBound) * 0.35).rounded()
        self.translationObservation = Publishers.Merge3(translationStore.$blocks.map { _ in () }, translationStore.$showingOriginal.map { _ in () }, translationStore.$isRunning.map { _ in () })
            .receive(on: RunLoop.main).sink { [weak self] in self?.bumpRevision() }
    }

    func bumpRevision() { renderRevision &+= 1 }

    func updateAutoFit(for viewportSize: CGSize) {
        guard viewportSize.width > 40, viewportSize.height > 40 else { return }
        lastViewportSize = viewportSize
        guard isAutoFitZoom else { return }
        let s = document.canvasSize
        let target: Double
        if s.height > s.width * 2.2 {
            target = min(1.0, max(0.25, max(120.0, viewportSize.width - 36) / max(1.0, s.width)))
        } else {
            target = min(maxAutoFitZoom, max(0.25, min(max(120.0, viewportSize.width - 24) / max(1.0, s.width), max(120.0, viewportSize.height - 24) / max(1.0, s.height))))
        }
        if abs(zoom - target) > 0.005 { zoom = target; bumpRevision() }
    }

    public func resetZoomToFit() {
        isAutoFitZoom = true
        if lastViewportSize.width > 40, lastViewportSize.height > 40 { updateAutoFit(for: lastViewportSize) }
        else { let s = document.canvasSize; zoom = min(maxAutoFitZoom, max(0.25, min(860.0 / max(1.0, s.width), 380.0 / max(1.0, s.height)))); bumpRevision() }
    }

    func stepZoom(by delta: Double) { setZoom(zoom + delta) }
    func setZoom(_ value: Double) {
        let prev = zoom
        let clamped = min(4.0, max(0.25, value))
        isAutoFitZoom = false
        zoom = clamped
        if (prev < 1.0 && clamped >= 1.0) || (prev > 1.0 && clamped <= 1.0) {
            let now = ContinuousClock.now
            if lastZoomHapticTime == nil || lastZoomHapticTime!.duration(to: now) >= .milliseconds(250) {
                lastZoomHapticTime = now
                HapticFeedback.alignment()
            }
        }
        bumpRevision()
    }
    public func setZoomPercentage(_ percent: Double) { setZoom(percent / 100.0) }
    public func multiplyZoom(by factor: Double) { setZoom(zoom * factor) }
    private func reapplyAutoFitIfNeeded() { if isAutoFitZoom, lastViewportSize.width > 40, lastViewportSize.height > 40 { updateAutoFit(for: lastViewportSize) } }

    func beginGesture() { gestureStart = document }
    func endGesture(changed: Bool, intermediateUndoSnapshot: AnnotationDocument? = nil) {
        if changed, let gestureStart {
            history.push(gestureStart)
            if let intermediate = intermediateUndoSnapshot, intermediate.annotations != document.annotations {
                history.push(intermediate)
            }
        }
        gestureStart = nil
        bumpRevision()
    }
    public func straightenArrow(id: UUID) {
        guard let i = document.annotations.firstIndex(where: { $0.id == id && $0.kind == .arrow && $0.controlPoint != nil }) else { return }
        commit { document.annotations[i].controlPoint = nil }
    }
    public func commitPendingInlineTextIfNeeded() { if isEditingInlineText { onCommitInlineText?() } }
    func cancelPendingInlineTextIfNeeded() { if isEditingInlineText { onCancelInlineText?() } }

    private func deactivateModes(except keeper: ActiveMode? = nil) {
        if keeper != .backdrop { isBackdropPanelActive = false }
        if keeper != .liveText { isLiveTextActive = false; liveTextSelectedText = ""; isLiveTextAnalyzing = false }
        if keeper != .translation { isTranslationActive = false }
    }

    private func restoreToolPresets() {
        nextCounterValue = pendingNextCounterValue
        magnifierShape = pendingMagnifierShape
        spotlightShape = pendingSpotlightShape
        shapeFillEnabled = pendingShapeFillEnabled
        if tool == .highlighter {
            color = highlighterToolColor
            lineWidth = highlighterToolLineWidth
        } else {
            color = standardToolColor
            lineWidth = standardToolLineWidth
        }
    }

    func deselectAfterCancelledDraft() {
        selectedID = nil
        restoreToolPresets()
        bumpRevision()
    }

    public func selectTool(_ newTool: EditorTool) {
        if isEditingInlineText && newTool != .text { commitPendingInlineTextIfNeeded() }
        let oldTool = tool
        if selectedID == nil {
            if oldTool == .highlighter {
                highlighterToolColor = color
                highlighterToolLineWidth = lineWidth
            } else if oldTool != .select && oldTool != .crop {
                standardToolColor = color
                standardToolLineWidth = lineWidth
            }
        }
        deactivateModes()
        tool = newTool
        if newTool != .select, !(newTool == .text && isEditingInlineText), selectedID != nil {
            selectedID = nil
        }
        if selectedID == nil && ((oldTool == .highlighter) != (newTool == .highlighter)) {
            isSyncingSelection = true
            restoreToolPresets()
            isSyncingSelection = false
        }
        if newTool == .highlighter {
            preloadTextLayoutIfNeeded()
        }
        if newTool != .crop { pendingCrop = nil }
        bumpRevision()
    }

    private func invalidateTextLineCache(reloadIfHighlighter: Bool = true) {
        textLineLoadTask?.cancel()
        textLineLoadTask = nil
        cachedTextLineFingerprint = nil
        cachedRawTextLines = []
        if reloadIfHighlighter && tool == .highlighter {
            preloadTextLayoutIfNeeded()
        }
    }

    private func preloadTextLayoutIfNeeded() {
        let image = document.image
        let fp = CGImageContentFingerprint.forSession(image)
        if cachedTextLineFingerprint == fp {
            return
        }
        let logicalSize = document.baseCanvasSize
        textLineLoadTask?.cancel()
        textLineLoadTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let result = try? await OCRService.recognize(image: image),
                  !Task.isCancelled,
                  let self,
                  CGImageContentFingerprint.forSession(self.document.image) == fp else {
                return
            }
            let docLayout = result.layout
            var lines: [TextLineLayout] = []
            for (colIdx, column) in docLayout.columns.enumerated() {
                for obs in column.observations {
                    let nr = obs.normalizedRect
                    guard nr.width > 0.002, nr.height > 0.002 else { continue }
                    let lineRect = CGRect(
                        x: nr.minX * logicalSize.width,
                        y: nr.minY * logicalSize.height,
                        width: nr.width * logicalSize.width,
                        height: nr.height * logicalSize.height
                    )
                    let tokenRects = obs.tokens.compactMap { token -> CGRect? in
                        let tr = token.normalizedRect
                        guard tr.width > 0.001, tr.height > 0.001 else { return nil }
                        return CGRect(
                            x: tr.minX * logicalSize.width,
                            y: tr.minY * logicalSize.height,
                            width: tr.width * logicalSize.width,
                            height: tr.height * logicalSize.height
                        )
                    }
                    lines.append(TextLineLayout(rect: lineRect, columnIndex: colIdx, tokens: tokenRects))
                }
            }
            self.cachedTextLineFingerprint = fp
            self.cachedRawTextLines = lines
        }
    }

    public func toggleBackdropPanel() {
        guard !isTallImage else { return }
        commitPendingInlineTextIfNeeded()
        if document.backdrop == nil { setBackdropEnabled(true) }
        if !isBackdropPanelActive { deactivateModes(except: .backdrop); isBackdropPanelActive = true; selectedID = nil; pendingCrop = nil }
        else { isBackdropPanelActive = false }
        bumpRevision()
    }

    public var isIntelligenceActive: Bool { isLiveTextActive || isTranslationActive }

    public func setIntelligenceActive(_ active: Bool) {
        if active {
            if !isIntelligenceActive { setLiveTextActive(true) }
        } else {
            deactivateModes(except: isBackdropPanelActive ? .backdrop : nil)
            bumpRevision()
        }
    }

    public func toggleTranslationInIntelligenceMode() {
        if isTranslationActive { setLiveTextActive(true) } else { setTranslationActive(true) }
    }

    public func setLiveTextActive(_ active: Bool) {
        if active { commitPendingInlineTextIfNeeded(); selectedID = nil; pendingCrop = nil; deactivateModes(except: .liveText); isLiveTextActive = true }
        else { deactivateModes(except: isTranslationActive ? .translation : (isBackdropPanelActive ? .backdrop : nil)) }
        bumpRevision()
    }

    public func setTranslationActive(_ active: Bool) {
        if active {
            commitPendingInlineTextIfNeeded(); selectedID = nil; pendingCrop = nil
            deactivateModes(except: .translation); isTranslationActive = true
            let img = document.image; Task { [weak self] in await self?.translationStore.translateImage(img) }
        } else { isTranslationActive = false }
        bumpRevision()
    }

    public func replaceBaseImage(_ image: CGImage, scale: Double) {
        history.clear(); styleEditStart = nil; backdropEditStart = nil; draftTextStart = nil; draftTextID = nil; gestureStart = nil
        document = AnnotationDocument(image: image, scale: scale)
        invalidateTextLineCache()
        selectedID = nil; pendingCrop = nil; nextCounterValue = 1; pendingNextCounterValue = 1
        pendingMagnifierShape = magnifierShape
        pendingSpotlightShape = spotlightShape
        pendingShapeFillEnabled = shapeFillEnabled
        deactivateModes(); translationStore.reset(); bumpRevision()
    }

    public func removeBackdrop() { setBackdropEnabled(false); isBackdropPanelActive = false }

    public func selectAnnotation(id: UUID?) {
        let prevKind = selectedAnnotation?.kind
        let wasCounter = prevKind == .counter
        let wasMagnifier = prevKind == .magnifier
        let wasSpotlight = prevKind == .spotlight
        let wasFillable = prevKind?.supportsFill == true
        if id != nil { isBackdropPanelActive = false }
        styleEditStart = nil; selectedID = id
        if let id, let ann = document.annotations.first(where: { $0.id == id }) {
            isSyncingSelection = true
            color = Color(.sRGB, red: ann.color.red, green: ann.color.green, blue: ann.color.blue, opacity: ann.color.alpha)
            lineWidth = ann.lineWidth; blurIntensity = ann.blurIntensity; magnification = ann.magnification
            spotlightDimOpacity = ann.dimOpacity; textBackgroundEnabled = ann.textBackground != nil
            if ann.kind.supportsFill {
                if !wasFillable { pendingShapeFillEnabled = shapeFillEnabled }
                shapeFillEnabled = ann.isFilled
            } else if wasFillable {
                shapeFillEnabled = pendingShapeFillEnabled
            }
            if ann.kind == .magnifier {
                if !wasMagnifier { pendingMagnifierShape = magnifierShape }
                magnifierShape = ann.effectShape
            } else if wasMagnifier {
                magnifierShape = pendingMagnifierShape
            }
            if ann.kind == .spotlight {
                if !wasSpotlight { pendingSpotlightShape = spotlightShape }
                spotlightShape = ann.effectShape
            } else if wasSpotlight {
                spotlightShape = pendingSpotlightShape
            }
            if ann.kind == .text { textSize = ann.textSize; text = ann.text }
            if ann.kind == .counter {
                if !wasCounter { pendingNextCounterValue = nextCounterValue }
                nextCounterValue = min(99, max(1, ann.counterNumber))
                counterDiameter = max(24, min(64, min(ann.bounds.width, ann.bounds.height)))
            } else if wasCounter { nextCounterValue = pendingNextCounterValue }
            isSyncingSelection = false
        } else {
            isSyncingSelection = true
            restoreToolPresets()
            isSyncingSelection = false
        }
        bumpRevision()
    }

    public func addAnnotation(_ annotation: Annotation) { commit { document.annotations.append(annotation); selectedID = annotation.id } }

    @discardableResult
    public func addCounter(at point: CGPoint) -> Annotation {
        let rawNumber = (selectedAnnotation?.kind == .counter) ? pendingNextCounterValue : nextCounterValue
        let number = min(99, max(1, rawNumber))
        let r = max(12.0, counterDiameter / 2.0)
        let ann = Annotation(kind: .counter, start: CGPoint(x: point.x - r, y: point.y - r), end: CGPoint(x: point.x + r, y: point.y + r), color: rgbaColor(), counterNumber: number)
        commit { document.annotations.append(ann); selectedID = nil }
        let next = min(99, number + 1)
        pendingNextCounterValue = next
        nextCounterValue = next
        return ann
    }

    public func applyLiveCounterDiameter() {
        let clamped = max(24.0, min(64.0, counterDiameter)); counterDiameter = clamped
        guard !isSyncingSelection, let selectedID, let i = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .counter }) else { return }
        let b = document.annotations[i].bounds, r = clamped / 2.0
        commit { document.annotations[i].start = CGPoint(x: b.midX - r, y: b.midY - r); document.annotations[i].end = CGPoint(x: b.midX + r, y: b.midY + r) }
    }

    public func updateSelectedCounterNumber(_ value: Int) {
        let clamped = min(99, max(1, value)); nextCounterValue = clamped
        guard !isSyncingSelection, let selectedID, let i = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .counter }) else {
            pendingNextCounterValue = clamped
            return
        }
        guard document.annotations[i].counterNumber != clamped else { return }
        commit { document.annotations[i].counterNumber = clamped }
    }

    func deleteSelected() {
        guard let selectedID else { return }
        if draftTextStart != nil && draftTextID == selectedID { cancelPendingInlineTextIfNeeded(); discardDraftTextAnnotation(id: selectedID); return }
        if isEditingInlineText { cancelPendingInlineTextIfNeeded() }
        let prevKind = selectedAnnotation?.kind
        let wasCounter = prevKind == .counter
        let wasMagnifier = prevKind == .magnifier
        let wasSpotlight = prevKind == .spotlight
        let wasFillable = prevKind?.supportsFill == true
        commit { document.removeAnnotationAndCompactCounters(id: selectedID); self.selectedID = nil }
        if wasCounter {
            let next = min(99, max(1, document.nextCounterNumber()))
            pendingNextCounterValue = next
            nextCounterValue = next
        }
        if wasMagnifier { magnifierShape = pendingMagnifierShape }
        if wasSpotlight { spotlightShape = pendingSpotlightShape }
        if wasFillable { shapeFillEnabled = pendingShapeFillEnabled }
    }

    private func mutateSelectedStyle(matching predicate: (Annotation) -> Bool = { _ in true }, allowDraft: Bool = false, isEditing: Bool = false, _ mutation: (inout Annotation) -> Bool) {
        guard !isSyncingSelection, let selectedID, let idx = document.annotations.firstIndex(where: { $0.id == selectedID && predicate($0) }) else { return }
        let isDraft = draftTextStart != nil && draftTextID == selectedID
        if !isDraft && styleEditStart == nil { styleEditStart = document }
        if mutation(&document.annotations[idx]) { bumpRevision() }
        if isDraft { if !allowDraft { styleEditStart = nil }; return }
        if !isEditing, let start = styleEditStart { styleEditStart = nil; if start.annotations != document.annotations { history.push(start) }; bumpRevision() }
    }

    private func mutateStyleIndices(_ indices: [Int], isEditing: Bool, _ mutation: (inout Annotation) -> Bool) {
        guard !isSyncingSelection, !indices.isEmpty else { return }
        if styleEditStart == nil { styleEditStart = document }
        var changed = false
        for i in indices where mutation(&document.annotations[i]) { changed = true }
        if changed { bumpRevision() }
        if !isEditing, let start = styleEditStart { styleEditStart = nil; if start.annotations != document.annotations { history.push(start) }; bumpRevision() }
    }

    public func applyLiveColor(isEditing: Bool = false) {
        let rgba = rgbaColor()
        if selectedID == nil {
            if tool == .highlighter {
                highlighterToolColor = color
            } else {
                standardToolColor = color
            }
        }
        mutateSelectedStyle(allowDraft: true, isEditing: isEditing) {
            guard $0.color != rgba else { return false }
            $0.color = rgba; if $0.kind == .text, $0.textBackground != nil { $0.textBackground = rgba }; return true
        }
    }
    func applyLiveLineWidth(isEditing: Bool) {
        let v = lineWidth
        if selectedID == nil {
            if tool == .highlighter {
                highlighterToolLineWidth = v
            } else {
                standardToolLineWidth = v
            }
        }
        mutateSelectedStyle(isEditing: isEditing) {
            guard $0.lineWidth != v else { return false }
            $0.lineWidth = v
            return true
        }
    }
    public func applyLiveShapeFill() {
        let filled = shapeFillEnabled
        guard selectedAnnotation?.kind.supportsFill == true else {
            pendingShapeFillEnabled = filled
            return
        }
        mutateSelectedStyle(matching: { $0.kind.supportsFill }) {
            guard $0.isFilled != filled else { return false }; $0.isFilled = filled; return true
        }
    }

    func applyLiveBlurIntensity(isEditing: Bool) {
        let v = blurIntensity
        mutateSelectedStyle(matching: { $0.kind == .blur }, isEditing: isEditing) {
            guard $0.blurIntensity != v else { return false }; $0.blurIntensity = v; return true
        }
    }

    func applyLiveMagnification(isEditing: Bool = false) {
        let v = magnification
        mutateSelectedStyle(matching: { $0.kind == .magnifier }, isEditing: isEditing) {
            guard $0.magnification != v else { return false }; $0.magnification = v; return true
        }
    }

    public func applyLiveMagnifierShape() {
        let shape = magnifierShape
        guard selectedAnnotation?.kind == .magnifier else {
            pendingMagnifierShape = shape
            return
        }
        mutateSelectedStyle(matching: { $0.kind == .magnifier }) {
            guard $0.effectShape != shape else { return false }; $0.effectShape = shape; return true
        }
    }

    public func applyLiveSpotlightShape() {
        let shape = spotlightShape
        guard selectedAnnotation?.kind == .spotlight else {
            pendingSpotlightShape = shape
            return
        }
        mutateSelectedStyle(matching: { $0.kind == .spotlight }) {
            guard $0.effectShape != shape else { return false }; $0.effectShape = shape; return true
        }
    }
    func applyLiveSpotlightOpacity(isEditing: Bool) {
        let indices = selectedID.flatMap { id in document.annotations.firstIndex { $0.id == id && $0.kind == .spotlight }.map { [$0] } } ?? document.annotations.indices.filter { document.annotations[$0].kind == .spotlight }
        let v = spotlightDimOpacity; mutateStyleIndices(indices, isEditing: isEditing) { guard $0.dimOpacity != v else { return false }; $0.dimOpacity = v; return true }
    }
    public func applyLiveTextBackground() {
        let bg = defaultTextBackground(); mutateSelectedStyle(matching: { $0.kind == .text }, allowDraft: true) { guard $0.textBackground != bg else { return false }; $0.textBackground = bg; return true }
    }
    public func applyLiveTextSize() {
        let clamped = min(144, max(8, textSize)), editingInline = isEditingInlineText
        mutateSelectedStyle(matching: { $0.kind == .text }, allowDraft: true) { ann in
            guard abs(ann.textSize - clamped) > 0.01 else { return false }
            ann.textSize = clamped
            if !editingInline { let f = fittedClampedTextBounds(text: ann.text, textSize: clamped, origin: ann.bounds.origin); ann.start = f.origin; ann.end = CGPoint(x: f.maxX, y: f.maxY) }
            return true
        }
    }

    public func beginDraftTextAnnotation(at point: CGPoint) -> Annotation {
        draftTextStart = document
        let f = fittedClampedTextBounds(text: "", textSize: textSize, origin: point)
        let ann = Annotation(kind: .text, start: f.origin, end: CGPoint(x: f.maxX, y: f.maxY), color: rgbaColor(), lineWidth: lineWidth, text: "", textSize: textSize, textBackground: defaultTextBackground())
        draftTextID = ann.id; document.annotations.append(ann); selectedID = ann.id; bumpRevision()
        return ann
    }

    func commitDraftTextAnnotation(id: UUID, text rawText: String) {
        guard let startDoc = draftTextStart, draftTextID == id else { updateText(id: id, text: rawText); return }
        draftTextStart = nil; draftTextID = nil
        applyFittedText(id: id, rawText: rawText, precomputedUndoDoc: startDoc)
    }

    func updateText(id: UUID, text rawText: String) { applyFittedText(id: id, rawText: rawText, precomputedUndoDoc: nil) }

    private func applyFittedText(id: UUID, rawText: String, precomputedUndoDoc: AnnotationDocument?) {
        let isEmpty = rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isEmpty {
            if precomputedUndoDoc != nil {
                document.annotations.removeAll { $0.id == id }; if selectedID == id { selectedID = nil }; bumpRevision()
            } else { commit { document.annotations.removeAll { $0.id == id }; if selectedID == id { selectedID = nil } } }
            return
        }
        guard let i = document.annotations.firstIndex(where: { $0.id == id && $0.kind == .text }) else { return }
        let cur = document.annotations[i], fitted = fittedClampedTextBounds(text: rawText, textSize: cur.textSize, origin: cur.bounds.origin)
        if precomputedUndoDoc == nil, cur.text == rawText, abs(cur.bounds.width - fitted.width) <= 0.5, abs(cur.bounds.height - fitted.height) <= 0.5 {
            selectedID = id; bumpRevision(); return
        }
        let apply = {
            self.document.annotations[i].text = rawText
            self.document.annotations[i].start = fitted.origin; self.document.annotations[i].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
            self.selectedID = id; self.text = rawText
        }
        if let startDoc = precomputedUndoDoc { apply(); history.push(startDoc); bumpRevision() } else { commit { apply() } }
    }

    public func discardDraftTextAnnotation(id: UUID) {
        guard draftTextStart != nil, draftTextID == id else { return }
        draftTextStart = nil; draftTextID = nil; document.annotations.removeAll { $0.id == id }
        if selectedID == id { selectedID = nil }; bumpRevision()
    }

    func fittedClampedTextBounds(text: String, textSize: Double, origin: CGPoint) -> CGRect {
        let c = document.canvasSize, m = 10.0
        let sx = min(max(m, origin.x), max(m, c.width - 72)), sy = min(max(m, origin.y), max(m, c.height - max(32, textSize * 1.45) - m))
        var f = AnnotationRenderer.fittedTextBounds(text: text, textSize: textSize, origin: CGPoint(x: sx, y: sy), maxWidth: max(120, c.width - sx - m))
        if f.maxX > c.width - m { f.origin.x = max(m, c.width - m - f.width) }
        if f.maxY > c.height - m { f.origin.y = max(m, c.height - m - f.height) }
        f.size.width = min(f.width, max(40, c.width - f.minX)); f.size.height = min(f.height, max(20, c.height - f.minY))
        return f
    }

    func defaultTextBackground() -> RGBAColor? { textBackgroundEnabled ? rgbaColor() : nil }

    public var canResetCrop: Bool { document.canResetCrop }

    public func rotate() { performGeometryMutation { try document.rotateClockwise() } }
    public func applyCrop() {
        guard let rect = pendingCrop else { return }
        performGeometryMutation {
            try document.crop(to: rect); tool = .select
            if let backdrop = document.backdrop { backdropPadding = backdrop.padding }
        }
    }
    public func resetCrop() {
        guard document.canResetCrop else { return }
        performGeometryMutation {
            document.resetCrop()
            if let backdrop = document.backdrop { backdropPadding = backdrop.padding }
        }
    }

    private func performGeometryMutation(_ work: () throws -> Void) {
        commitPendingInlineTextIfNeeded()
        deactivateModes()
        translationStore.reset()
        var didMutate = false
        commit {
            try work()
            pendingCrop = nil
            selectedID = nil
            didMutate = true
        }
        if didMutate {
            invalidateTextLineCache()
        }
        reapplyAutoFitIfNeeded()
    }

    public func undo() {
        if isEditingInlineText { cancelPendingInlineTextIfNeeded(); return }
        if let prev = history.undo(current: document) { document = prev; syncAfterHistoryChange() }
    }
    func redo() {
        if isEditingInlineText { commitPendingInlineTextIfNeeded() }
        if let next = history.redo(current: document) { document = next; syncAfterHistoryChange() }
    }
    private func syncAfterHistoryChange() {
        selectedID = nil
        pendingCrop = nil
        styleEditStart = nil
        backdropEditStart = nil
        draftTextStart = nil
        draftTextID = nil
        let next = min(99, max(1, document.nextCounterNumber()))
        pendingNextCounterValue = next
        nextCounterValue = next
        if let b = document.backdrop {
            backdropPadding = b.padding
        } else {
            isBackdropPanelActive = false
        }
        invalidateTextLineCache()
        reapplyAutoFitIfNeeded()
        bumpRevision()
    }

    @discardableResult
    public func duplicateSelectedAnnotation(offset: CGVector = CGVector(dx: 16, dy: 16)) -> Annotation? {
        commitPendingInlineTextIfNeeded()
        guard let sel = selectedAnnotation, !sel.isPositionLocked else {
            return nil
        }
        let nextNum = sel.kind == .counter ? document.nextCounterNumber() : sel.counterNumber
        var clone = sel.duplicated(counterNumber: nextNum)
        let canvas = CGRect(origin: .zero, size: document.canvasSize)
        let b = sel.bounds
        let dx = (b.maxX + offset.dx > canvas.maxX && b.minX - offset.dx >= canvas.minX) ? -offset.dx : offset.dx
        let dy = (b.maxY + offset.dy > canvas.maxY && b.minY - offset.dy >= canvas.minY) ? -offset.dy : offset.dy
        let clampedDX = max(canvas.minX - b.minX, min(canvas.maxX - b.maxX, dx))
        let clampedDY = max(canvas.minY - b.minY, min(canvas.maxY - b.maxY, dy))
        clone.translate(by: CGVector(dx: clampedDX, dy: clampedDY))

        commit {
            document.annotations.append(clone)
            if clone.kind == .counter {
                pendingNextCounterValue = document.nextCounterNumber()
            }
        }
        selectAnnotation(id: clone.id)
        return clone
    }

    public func nudgeSelectedAnnotation(dx: Double, dy: Double) {
        guard dx != 0 || dy != 0,
              let id = selectedID,
              let i = document.annotations.firstIndex(where: { $0.id == id }),
              !document.annotations[i].isPositionLocked else {
            return
        }
        let canvas = CGRect(origin: .zero, size: document.canvasSize)
        let b = document.annotations[i].bounds
        let clampedDX = max(canvas.minX - b.minX, min(canvas.maxX - b.maxX, dx))
        let clampedDY = max(canvas.minY - b.minY, min(canvas.maxY - b.maxY, dy))
        guard clampedDX != 0 || clampedDY != 0 else { return }
        commit {
            document.annotations[i].translate(by: CGVector(dx: clampedDX, dy: clampedDY))
        }
    }

    public func renderedImage() throws -> CGImage {
        guard let image = AnnotationRenderer.render(document: document) else { throw AnnotationRenderError.renderingFailed }
        return image
    }

    public func applySpotlightOpacity(_ key: Int) {
        guard (1...9).contains(key) else { return }; spotlightDimOpacity = Double(key) / 10
        commit {
            if let i = document.annotations.lastIndex(where: { $0.kind == .spotlight && (selectedID == nil || $0.id == selectedID) }) {
                document.annotations[i].dimOpacity = spotlightDimOpacity
            }
        }
    }

    private func makeBackdropConfig() -> BackdropConfig {
        let c = srgbComponents(of: customBackdropColor, fallback: .white)
        return BackdropPalette.config(for: backdropPreset, image: document.image, customColor: BackdropColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha), padding: backdropPadding, logicalSize: document.baseCanvasSize, outerRounded: true)
    }

    public func setBackdropEnabled(_ enabled: Bool) {
        commit {
            if enabled, document.backdrop == nil {
                let r = backdropPaddingRange; backdropPadding = min(r.upperBound, max(r.lowerBound, backdropPadding))
                let cfg = makeBackdropConfig(); translateAll(dx: cfg.padding, dy: cfg.padding); document.backdrop = cfg
            } else if !enabled, let cfg = document.backdrop {
                translateAll(dx: -cfg.padding, dy: -cfg.padding); document.backdrop = nil
            }
        }
        reapplyAutoFitIfNeeded()
    }

    public func selectBackdropPreset(_ preset: BackdropStylePreset) { backdropPreset = preset; updateBackdropStyle() }
    func selectCustomBackdropColor(isEditing: Bool = false) { backdropPreset = .custom; mutateBackdropLive(isEditing: isEditing) }
    func updateBackdropPaddingLive(isEditing: Bool) { mutateBackdropLive(isEditing: isEditing, syncPadding: true) }

    public func updateBackdropStyle() {
        commit {
            guard let cur = document.backdrop else { return }
            let d = backdropPadding - cur.padding; if abs(d) > 0.001 { translateAll(dx: d, dy: d) }
            document.backdrop = makeBackdropConfig()
        }
        reapplyAutoFitIfNeeded()
    }

    private func mutateBackdropLive(isEditing: Bool, syncPadding: Bool = false) {
        guard let cur = document.backdrop else { return }
        if backdropEditStart == nil { backdropEditStart = document }
        if syncPadding { let d = backdropPadding - cur.padding; if abs(d) > 0.001 { translateAll(dx: d, dy: d) } }
        document.backdrop = makeBackdropConfig()
        if syncPadding { reapplyAutoFitIfNeeded() }
        bumpRevision()
        if !isEditing, let start = backdropEditStart { backdropEditStart = nil; if start.backdrop != document.backdrop { history.push(start) } }
    }

    private func translateAll(dx: Double, dy: Double) { document.annotations = document.annotations.map { var c = $0; c.translate(by: CGVector(dx: dx, dy: dy)); return c } }
    private func srgbComponents(of color: Color, fallback: NSColor) -> (red: Double, green: Double, blue: Double, alpha: Double) {
        let c = NSColor(color).usingColorSpace(.sRGB) ?? fallback
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent))
    }
    func rgbaColor() -> RGBAColor { let c = srgbComponents(of: color, fallback: .red); return RGBAColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha) }
    private func commit(_ mutation: () throws -> Void) {
        let prev = document
        do { try mutation(); history.push(prev); bumpRevision() } catch { document = prev; errorMessage = error.localizedDescription }
    }
}
