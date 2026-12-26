import AnnotationEditorKit
import Combine
import CoreFoundationKit
import CoreGraphics
import ImageProcessingKit
import IntelligenceOverlayKit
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
        case .blur: "打码"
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
    public var shortcutKey: String {
        switch self {
        case .select: "V"
        case .arrow: "A"
        case .rectangle: "R"
        case .ellipse: "O"
        case .text: "T"
        case .counter: "N"
        case .highlighter: "H"
        case .freehand: "D"
        case .blur: "B"
        case .magnifier: "M"
        case .spotlight: "S"
        case .crop: "C"
        }
    }
    public var aliasShortcutKeys: [String] {
        switch self {
        case .ellipse: ["E"]
        case .blur: ["P"]
        default: []
        }
    }
    public var isDeepEditorOnly: Bool {
        switch self {
        case .magnifier, .spotlight, .crop: true
        default: false
        }
    }
    public var helpTitle: String {
        "\(title) (\(shortcutKey))"
    }
    public static func tool(forShortcutKey key: String, supportsCropAndEffects: Bool) -> EditorTool? {
        let normalized = key.lowercased()
        guard let matched = Self.allCases.first(where: {
            $0.shortcutKey.lowercased() == normalized
                || $0.aliasShortcutKeys.contains { $0.lowercased() == normalized }
        }) else {
            return nil
        }
        return (supportsCropAndEffects || !matched.isDeepEditorOnly) ? matched : nil
    }
}

@MainActor
public enum EditorOverlayMode: Equatable, Sendable {
    case none
    case backdrop
    case liveText
    case translation
}

@MainActor
public final class EditorStore: ObservableObject {
    public enum ActiveMode { case backdrop, liveText, translation }

    public let overlayState = EditorOverlayState()
    public let viewportState: EditorViewportState
    public let inspectorState: EditorToolInspectorState
    public let revisionState = EditorDocumentRevisionState()

    private var interactiveDragDepth = 0
    var isInteractiveDragActive: Bool { interactiveDragDepth > 0 }

    public var document: AnnotationDocument {
        willSet {
            if interactiveDragDepth == 0 {
                notifyLegacyObserverIfNeeded()
            }
        }
        didSet {
            if interactiveDragDepth == 0 {
                syncViewportDocumentMetrics()
            }
        }
    }

    public private(set) var sdrReferenceImage: CGImage?
    public private(set) var hdrMetadata: HDRSurfaceMetadata
    public let isHDRDisplayEnabled: Bool

    public var isHDRPreviewEnabled: Bool {
        get { viewportState.isHDRPreviewEnabled }
        set {
            guard viewportState.isHDRPreviewEnabled != newValue else { return }
            viewportState.isHDRPreviewEnabled = newValue
            bumpRevision()
        }
    }
    public var screenCurrentEDR: Double {
        get { viewportState.screenCurrentEDR }
        set {
            guard viewportState.screenCurrentEDR != newValue else { return }
            viewportState.screenCurrentEDR = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var screenPotentialEDR: Double {
        get { viewportState.screenPotentialEDR }
        set {
            guard viewportState.screenPotentialEDR != newValue else { return }
            viewportState.screenPotentialEDR = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var intelligenceImage: CGImage { sdrReferenceImage ?? document.image }
    public var isHDRDocument: Bool { hdrMetadata.isHDR }
    public var effectiveHDRHeadroom: Float {
        hdrMetadata.isHDR ? max(hdrMetadata.contentHeadroom, hdrMetadata.peakLinear) : 1.0
    }
    public var displayBaseImage: CGImage {
        (isHDRDocument && !isHDRPreviewEnabled) ? intelligenceImage : document.image
    }

    public var selectedID: UUID? {
        get { inspectorState.selectedID }
        set {
            guard inspectorState.selectedID != newValue else { return }
            inspectorState.selectedID = newValue
            notifyLegacyObserverIfNeeded()
            onInteractionModeChanged?()
        }
    }
    public var tool: EditorTool {
        get { inspectorState.tool }
        set {
            guard inspectorState.tool != newValue else { return }
            inspectorState.tool = newValue
            notifyLegacyObserverIfNeeded()
            onInteractionModeChanged?()
        }
    }
    public var color: Color {
        get { inspectorState.color }
        set {
            guard inspectorState.color != newValue else { return }
            inspectorState.color = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var lineWidth: Double {
        get { inspectorState.lineWidth }
        set {
            guard inspectorState.lineWidth != newValue else { return }
            inspectorState.lineWidth = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var text: String {
        get { inspectorState.text }
        set {
            guard inspectorState.text != newValue else { return }
            inspectorState.text = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var textSize: Double {
        get { inspectorState.textSize }
        set {
            guard inspectorState.textSize != newValue else { return }
            inspectorState.textSize = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var isEditingInlineText: Bool {
        get { overlayState.isEditingInlineText }
        set {
            guard overlayState.isEditingInlineText != newValue else { return }
            overlayState.isEditingInlineText = newValue
            notifyLegacyObserverIfNeeded()
            onTextInputFocusChanged?()
        }
    }
    public var isEditingHexField: Bool {
        get { overlayState.isEditingHexField }
        set {
            guard overlayState.isEditingHexField != newValue else { return }
            overlayState.isEditingHexField = newValue
            notifyLegacyObserverIfNeeded()
            onTextInputFocusChanged?()
        }
    }
    public var zoom: Double {
        get { viewportState.zoom }
        set {
            guard viewportState.zoom != newValue else { return }
            viewportState.zoom = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var pendingCrop: CGRect? {
        get { inspectorState.pendingCrop }
        set {
            guard inspectorState.pendingCrop != newValue else { return }
            inspectorState.pendingCrop = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var errorMessage: String? {
        get { inspectorState.errorMessage }
        set {
            guard inspectorState.errorMessage != newValue else { return }
            inspectorState.errorMessage = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var nextCounterValue: Int {
        get { inspectorState.nextCounterValue }
        set {
            guard inspectorState.nextCounterValue != newValue else { return }
            inspectorState.nextCounterValue = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var blurStyle: BlurStyle {
        get { inspectorState.blurStyle }
        set {
            guard inspectorState.blurStyle != newValue else { return }
            inspectorState.blurStyle = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var magnification: Double {
        get { inspectorState.magnification }
        set {
            guard inspectorState.magnification != newValue else { return }
            inspectorState.magnification = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var magnifierShape: EffectShape {
        get { inspectorState.magnifierShape }
        set {
            guard inspectorState.magnifierShape != newValue else { return }
            inspectorState.magnifierShape = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var spotlightShape: EffectShape {
        get { inspectorState.spotlightShape }
        set {
            guard inspectorState.spotlightShape != newValue else { return }
            inspectorState.spotlightShape = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var shapeFillEnabled: Bool {
        get { inspectorState.shapeFillEnabled }
        set {
            guard inspectorState.shapeFillEnabled != newValue else { return }
            inspectorState.shapeFillEnabled = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var spotlightDimOpacity: Double {
        get { inspectorState.spotlightDimOpacity }
        set {
            guard inspectorState.spotlightDimOpacity != newValue else { return }
            inspectorState.spotlightDimOpacity = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var renderRevision: Int {
        revisionState.renderRevision
    }
    public var textBackgroundEnabled: Bool {
        get { inspectorState.textBackgroundEnabled }
        set {
            guard inspectorState.textBackgroundEnabled != newValue else { return }
            inspectorState.textBackgroundEnabled = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var backdropPreset: BackdropStylePreset {
        get { inspectorState.backdropPreset }
        set {
            guard inspectorState.backdropPreset != newValue else { return }
            inspectorState.backdropPreset = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var customBackdropColor: Color {
        get { inspectorState.customBackdropColor }
        set {
            guard inspectorState.customBackdropColor != newValue else { return }
            inspectorState.customBackdropColor = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var backdropPadding: Double {
        get { inspectorState.backdropPadding }
        set {
            guard inspectorState.backdropPadding != newValue else { return }
            inspectorState.backdropPadding = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var counterDiameter: Double {
        get { inspectorState.counterDiameter }
        set {
            guard inspectorState.counterDiameter != newValue else { return }
            inspectorState.counterDiameter = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var overlayMode: EditorOverlayMode {
        overlayState.mode
    }
    public var isBackdropPanelActive: Bool {
        get { overlayState.isBackdropPanelActive }
        set {
            if newValue {
                setOverlayMode(.backdrop)
            } else if overlayState.mode == .backdrop {
                setOverlayMode(.none)
            }
        }
    }
    public var isLiveTextActive: Bool {
        get { overlayState.isLiveTextActive }
        set {
            if newValue {
                setOverlayMode(.liveText)
            } else if overlayState.mode == .liveText {
                setOverlayMode(.none)
            }
        }
    }
    public var liveTextSelectedText: String {
        get { overlayState.liveTextSelectedText }
        set {
            guard overlayState.liveTextSelectedText != newValue else { return }
            overlayState.liveTextSelectedText = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var isLiveTextAnalyzing: Bool {
        get { overlayState.isLiveTextAnalyzing }
        set {
            guard overlayState.isLiveTextAnalyzing != newValue else { return }
            overlayState.isLiveTextAnalyzing = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    public var isTranslationActive: Bool {
        get { overlayState.isTranslationActive }
        set {
            if newValue {
                setOverlayMode(.translation)
            } else if overlayState.mode == .translation {
                setOverlayMode(.none)
            }
        }
    }

    public let translationStore = ImageIntelligenceStore()
    public private(set) var sessionContext = CaptureSessionContext()

    var translationObservation: AnyCancellable?
    var onCommitInlineText: (() -> Void)?
    var onCancelInlineText: (() -> Void)?
    var onUndoInlineText: (() -> Bool)?
    var onRevisionChanged: (() -> Void)?
    var onInteractionModeChanged: (() -> Void)?
    var onTextInputFocusChanged: (() -> Void)?

    public var isEditingTextInput: Bool { overlayState.isEditingTextInput }
    var shouldYieldCopyShortcut: Bool { isEditingTextInput || !liveTextSelectedText.isEmpty }

    var history = AnnotationHistory()
    #if DEBUG
    var undoCountForTesting: Int {
        history.undoCount
    }
    #endif
    var pendingNextCounterValue = 1
    var pendingBlurStyle: BlurStyle
    var pendingMagnifierShape: EffectShape = .oval
    var pendingSpotlightShape: EffectShape = .roundedRect
    var pendingShapeFillEnabled = false
    var pendingTextSize = 24.0
    var pendingTextBackgroundEnabled = false
    var standardToolColor = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
    var standardToolLineWidth = 3.5
    var highlighterToolColor = InlineAnnotationColorPicker.defaultHighlighterColor
    var highlighterToolLineWidth = 22.0
    var cachedTextLineFingerprint: CGImageContentFingerprint?
    var cachedRawTextLines: [TextLineLayout] = []
    var textLineLoadTask: Task<Void, Never>?
    #if DEBUG
    var cachedRawTextLineCountForTesting: Int {
        cachedRawTextLines.count
    }
    #endif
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
    var gestureStart: AnnotationDocument?
    var styleEditStart: AnnotationDocument?
    var backdropEditStart: AnnotationDocument?
    var inlineEditSession: (startDoc: AnnotationDocument, id: UUID, isDraft: Bool)?
    var lastNudge: (id: UUID, dx: Double, dy: Double, time: ContinuousClock.Instant)?
    public var isAutoFitZoom: Bool {
        get { viewportState.isAutoFitZoom }
        set {
            guard viewportState.isAutoFitZoom != newValue else { return }
            viewportState.isAutoFitZoom = newValue
            notifyLegacyObserverIfNeeded()
        }
    }
    var lastViewportSize: CGSize = .zero
    var lastZoomHapticTime: ContinuousClock.Instant?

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
    var selectedAnnotation: Annotation? { inspectorState.selectedID.flatMap { id in document.annotations.first { $0.id == id } } }
    public var activeFillableShapeKind: AnnotationKind? {
        if let sel = selectedAnnotation {
            return sel.kind.supportsFill ? sel.kind : nil
        }
        switch inspectorState.tool {
        case .rectangle: return .rectangle
        case .ellipse: return .ellipse
        default: return nil
        }
    }
    public var isFillableShapeContext: Bool { activeFillableShapeKind != nil }

    public init(
        document: AnnotationDocument,
        sdrReferenceImage: CGImage? = nil,
        hdrMetadata: HDRSurfaceMetadata = .sdr
    ) {
        self.document = document
        let sz = document.canvasSize, cap = min(3.0, max(2.0, document.scale * 1.5))
        let initialZoom: Double = if sz.height > sz.width * 2.2 {
            min(1.0, max(0.25, 860.0 / max(1.0, sz.width)))
        } else {
            min(cap, max(0.25, min(860.0 / max(1.0, sz.width), 380.0 / max(1.0, sz.height))))
        }
        self.viewportState = EditorViewportState(document: document, zoom: initialZoom)
        let defaultBlurStyle: BlurStyle = .cleanMatte
        self.inspectorState = EditorToolInspectorState(blurStyle: defaultBlurStyle)
        self.pendingBlurStyle = defaultBlurStyle
        let displayEnabled = HDRPolicy.current.allowsDisplay
        self.isHDRDisplayEnabled = displayEnabled
        if !hdrMetadata.isHDR,
           displayEnabled,
           BitmapContextFactory.isHDRCandidate(document.image) {
            let inspected = HDRImageInspector.inspect(document.image)
            if inspected.isHDR {
                self.hdrMetadata = inspected
                self.sdrReferenceImage = sdrReferenceImage
                    ?? HDRToneMapper.toneMapToSDRDisplayP3(document.image, sourceHeadroom: inspected.contentHeadroom)
            } else {
                self.sdrReferenceImage = sdrReferenceImage
                self.hdrMetadata = hdrMetadata
            }
        } else {
            self.sdrReferenceImage = sdrReferenceImage
            self.hdrMetadata = hdrMetadata
        }
        self.inspectorState.nextCounterValue = document.nextCounterNumber()
        let r = BackdropPalette.paddingRange(for: document.baseCanvasSize)
        self.inspectorState.backdropPadding = (r.lowerBound + (r.upperBound - r.lowerBound) * 0.35).rounded()
        self.translationObservation = Publishers.Merge3(
            translationStore.$blocks.map { _ in () },
            translationStore.$showingOriginal.map { _ in () },
            translationStore.$isRunning.map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in self?.bumpRevision() }
    }

    private func notifyLegacyObserverIfNeeded() {
        if !ArchitectureFlags.observableEditorEnabled && interactiveDragDepth == 0 {
            objectWillChange.send()
        }
    }

    private func syncViewportDocumentMetrics() {
        let nextSize = document.canvasSize
        if viewportState.canvasSize != nextSize { viewportState.canvasSize = nextSize }
        let nextScale = document.scale
        if viewportState.canvasScale != nextScale { viewportState.canvasScale = nextScale }
        let nextBackdrop = document.backdrop != nil
        if viewportState.hasBackdrop != nextBackdrop { viewportState.hasBackdrop = nextBackdrop }
        let nextCanReset = document.canResetCrop
        if viewportState.canResetCrop != nextCanReset { viewportState.canResetCrop = nextCanReset }
    }

    public func setOverlayMode(_ mode: EditorOverlayMode) {
        guard overlayState.mode != mode else { return }
        overlayState.mode = mode
        notifyLegacyObserverIfNeeded()
        onInteractionModeChanged?()
    }

    func bumpRevision() {
        let nextCanUndo = history.canUndo
        if revisionState.canUndo != nextCanUndo { revisionState.canUndo = nextCanUndo }
        let nextCanRedo = history.canRedo
        if revisionState.canRedo != nextCanRedo { revisionState.canRedo = nextCanRedo }
        syncViewportDocumentMetrics()
        revisionState.renderRevision &+= 1
        notifyLegacyObserverIfNeeded()
        onRevisionChanged?()
    }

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
    func reapplyAutoFitIfNeeded() { if isAutoFitZoom, lastViewportSize.width > 40, lastViewportSize.height > 40 { updateAutoFit(for: lastViewportSize) } }

    func beginInteractiveDrag() { interactiveDragDepth += 1 }
    func endInteractiveDrag() {
        if interactiveDragDepth > 0 { interactiveDragDepth -= 1 }
    }
    func resetInteractiveDrag() { interactiveDragDepth = 0 }

    func beginGesture() {
        gestureStart = document
        interactiveDragDepth += 1
    }
    func endGesture(changed: Bool, intermediateUndoSnapshot: AnnotationDocument? = nil) {
        if changed, let gestureStart {
            history.push(gestureStart)
            if let intermediate = intermediateUndoSnapshot, intermediate.annotations != document.annotations {
                history.push(intermediate)
            }
        }
        lastNudge = nil
        gestureStart = nil
        interactiveDragDepth = 0
        bumpRevision()
    }
    public func straightenArrow(id: UUID) {
        guard let i = document.annotations.firstIndex(where: { $0.id == id && $0.kind == .arrow && $0.controlPoint != nil }) else { return }
        commit { document.annotations[i].controlPoint = nil }
    }
    public func commitPendingInlineTextIfNeeded() { if isEditingInlineText { onCommitInlineText?() } }
    func cancelPendingInlineTextIfNeeded() { if isEditingInlineText { onCancelInlineText?() } }

    func deactivateModes(except keeper: ActiveMode? = nil) {
        let nextMode: EditorOverlayMode = switch keeper {
        case .backdrop: .backdrop
        case .liveText: .liveText
        case .translation: .translation
        case nil: .none
        }
        setOverlayMode(nextMode)
    }

    func restoreToolPresets() {
        nextCounterValue = pendingNextCounterValue
        blurStyle = pendingBlurStyle
        magnifierShape = pendingMagnifierShape
        spotlightShape = pendingSpotlightShape
        shapeFillEnabled = pendingShapeFillEnabled
        textSize = pendingTextSize
        textBackgroundEnabled = pendingTextBackgroundEnabled
        if tool == .highlighter {
            color = highlighterToolColor
            lineWidth = highlighterToolLineWidth
        } else {
            color = standardToolColor
            lineWidth = standardToolLineWidth
        }
    }

    func clearSelectionAndRestorePresets(forceRestore: Bool = false) {
        let hadSelection = selectedID != nil
        if hadSelection { selectedID = nil }
        styleEditStart = nil
        lastNudge = nil
        if hadSelection || forceRestore {
            restoreToolPresets()
        }
    }

    func deselectAfterCancelledDraft() {
        resetInteractiveDrag()
        clearSelectionAndRestorePresets(forceRestore: true)
        bumpRevision()
    }

    public func selectTool(_ newTool: EditorTool) {
        resetInteractiveDrag()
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
            if oldTool == .text {
                pendingTextSize = textSize
                pendingTextBackgroundEnabled = textBackgroundEnabled
            }
        }
        deactivateModes()
        if tool != newTool { tool = newTool }
        if !(newTool == .text && isEditingInlineText) {
            let needsHighlighterSync = selectedID == nil && ((oldTool == .highlighter) != (newTool == .highlighter))
            clearSelectionAndRestorePresets(forceRestore: needsHighlighterSync)
        }
        if newTool == .highlighter {
            preloadTextLayoutIfNeeded()
        }
        if newTool != .crop, pendingCrop != nil { pendingCrop = nil }
        bumpRevision()
    }

    func invalidateTextLineCache(reloadIfHighlighter: Bool = true) {
        textLineLoadTask?.cancel()
        textLineLoadTask = nil
        cachedTextLineFingerprint = nil
        cachedRawTextLines = []
        if reloadIfHighlighter && tool == .highlighter {
            preloadTextLayoutIfNeeded()
        }
    }

    #if DEBUG
    internal func setDetectedTextLinesForTesting(_ lines: [TextLineLayout]) {
        textLineLoadTask?.cancel()
        textLineLoadTask = nil
        cachedTextLineFingerprint = CGImageContentFingerprint.forSession(intelligenceImage)
        cachedRawTextLines = lines
    }
    #endif

    func preloadTextLayoutIfNeeded() {
        let image = intelligenceImage
        let fp = CGImageContentFingerprint.forSession(image)
        if cachedTextLineFingerprint == fp {
            return
        }
        let logicalSize = document.baseCanvasSize
        let ctx = sessionContext
        textLineLoadTask?.cancel()
        textLineLoadTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let result = try? await SessionCacheScope.withSession(ctx, operation: {
                try await OCRService.recognize(image: image)
            }),
                  !Task.isCancelled,
                  let self,
                  CGImageContentFingerprint.forSession(self.intelligenceImage) == fp else {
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
        if !isBackdropPanelActive {
            deactivateModes(except: .backdrop)
            isBackdropPanelActive = true
            clearSelectionAndRestorePresets()
            pendingCrop = nil
        } else {
            isBackdropPanelActive = false
        }
        bumpRevision()
    }

    public var isIntelligenceActive: Bool { overlayState.isIntelligenceActive }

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
        if active {
            commitPendingInlineTextIfNeeded()
            clearSelectionAndRestorePresets()
            pendingCrop = nil
            deactivateModes(except: .liveText)
            isLiveTextActive = true
        } else {
            deactivateModes(except: isTranslationActive ? .translation : (isBackdropPanelActive ? .backdrop : nil))
        }
        bumpRevision()
    }

    public func setTranslationActive(_ active: Bool) {
        if active {
            commitPendingInlineTextIfNeeded()
            clearSelectionAndRestorePresets()
            pendingCrop = nil
            deactivateModes(except: .translation)
            isTranslationActive = true
            let img = intelligenceImage
            let ctx = sessionContext
            Task { [weak self] in
                await CaptureSessionContext.$current.withValue(ctx) {
                    await self?.translationStore.translateImage(img)
                }
            }
        } else {
            isTranslationActive = false
        }
        bumpRevision()
    }

    public func replaceBaseImage(
        _ image: CGImage,
        scale: Double,
        sdrReferenceImage: CGImage? = nil,
        hdrMetadata: HDRSurfaceMetadata = .sdr
    ) {
        resetInteractiveDrag()
        history.clear()
        backdropEditStart = nil
        inlineEditSession = nil
        gestureStart = nil
        document = AnnotationDocument(image: image, scale: scale)
        self.sdrReferenceImage = sdrReferenceImage
        self.hdrMetadata = hdrMetadata
        self.isHDRPreviewEnabled = true
        sessionContext.purge()
        sessionContext = CaptureSessionContext()
        invalidateTextLineCache()
        pendingCrop = nil
        nextCounterValue = 1
        pendingNextCounterValue = 1
        clearSelectionAndRestorePresets(forceRestore: true)
        pendingBlurStyle = blurStyle
        pendingMagnifierShape = magnifierShape
        pendingSpotlightShape = spotlightShape
        pendingShapeFillEnabled = shapeFillEnabled
        deactivateModes()
        translationStore.reset()
        bumpRevision()
    }

    public func removeBackdrop() { setBackdropEnabled(false); isBackdropPanelActive = false }

    public func selectAnnotation(id: UUID?) {
        let prevKind = selectedAnnotation?.kind
        let wasBlur = prevKind == .blur
        let wasCounter = prevKind == .counter
        let wasMagnifier = prevKind == .magnifier
        let wasSpotlight = prevKind == .spotlight
        let wasFillable = prevKind?.supportsFill == true
        if id != nil { isBackdropPanelActive = false }
        styleEditStart = nil
        lastNudge = nil
        selectedID = id
        if let id, let ann = document.annotations.first(where: { $0.id == id }) {
            color = Color(.sRGB, red: ann.color.red, green: ann.color.green, blue: ann.color.blue, opacity: ann.color.alpha)
            lineWidth = ann.lineWidth
            magnification = ann.magnification
            spotlightDimOpacity = ann.dimOpacity
            if ann.kind == .blur {
                if !wasBlur { pendingBlurStyle = blurStyle }
                blurStyle = ann.blurStyle
            } else if wasBlur {
                blurStyle = pendingBlurStyle
            }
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
            if ann.kind == .text {
                textSize = ann.textSize
                text = ann.text
                textBackgroundEnabled = ann.textBackground != nil
            } else {
                textSize = pendingTextSize
                textBackgroundEnabled = pendingTextBackgroundEnabled
            }
            if ann.kind == .counter {
                if !wasCounter { pendingNextCounterValue = nextCounterValue }
                nextCounterValue = min(99, max(1, ann.counterNumber))
                counterDiameter = max(24, min(64, min(ann.bounds.width, ann.bounds.height)))
            } else if wasCounter {
                nextCounterValue = pendingNextCounterValue
            }
        } else {
            restoreToolPresets()
        }
        bumpRevision()
    }

    public func undo() {
        resetInteractiveDrag()
        lastNudge = nil
        if isEditingInlineText {
            if onUndoInlineText?() == true {
                return
            }
            cancelPendingInlineTextIfNeeded()
            return
        }
        if let prev = history.undo(current: document) {
            let baseImageChanged = prev.image !== document.image
            document = prev
            syncAfterHistoryChange(baseImageChanged: baseImageChanged)
        }
    }

    func redo() {
        resetInteractiveDrag()
        lastNudge = nil
        if isEditingInlineText { commitPendingInlineTextIfNeeded() }
        if let next = history.redo(current: document) {
            let baseImageChanged = next.image !== document.image
            document = next
            syncAfterHistoryChange(baseImageChanged: baseImageChanged)
        }
    }

    func refreshHDRMetadataAfterBaseImageMutation() {
        guard hdrMetadata.isHDR || sdrReferenceImage != nil || BitmapContextFactory.isHDRCandidate(document.image) else {
            return
        }
        let nextMeta = HDRImageInspector.inspect(document.image)
        hdrMetadata = nextMeta
        sdrReferenceImage = nextMeta.isHDR
            ? HDRToneMapper.toneMapToSDRDisplayP3(document.image, sourceHeadroom: nextMeta.contentHeadroom)
            : nil
    }

    func syncAfterHistoryChange(baseImageChanged: Bool) {
        pendingCrop = nil
        backdropEditStart = nil
        inlineEditSession = nil
        let next = min(99, max(1, document.nextCounterNumber()))
        pendingNextCounterValue = next
        clearSelectionAndRestorePresets(forceRestore: true)
        if let b = document.backdrop {
            backdropPadding = b.padding
        } else {
            isBackdropPanelActive = false
        }
        if baseImageChanged {
            if isTranslationActive {
                setTranslationActive(false)
            }
            translationStore.reset()
            refreshHDRMetadataAfterBaseImageMutation()
            invalidateTextLineCache()
        }
        reapplyAutoFitIfNeeded()
        bumpRevision()
    }

    @discardableResult
    public func renderedImage() throws -> CGImage {
        try SessionCacheScope.withSession(sessionContext) {
            guard let image = AnnotationRenderer.render(document: document) else { throw AnnotationRenderError.renderingFailed }
            return image
        }
    }

    func translateAll(dx: Double, dy: Double) { document.annotations = document.annotations.map { var c = $0; c.translate(by: CGVector(dx: dx, dy: dy)); return c } }
    func srgbComponents(of color: Color, fallback: NSColor) -> (red: Double, green: Double, blue: Double, alpha: Double) {
        let c = NSColor(color).usingColorSpace(.sRGB) ?? fallback
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent))
    }
    func rgbaColor() -> RGBAColor { let c = srgbComponents(of: color, fallback: .red); return RGBAColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha) }
    func commit(_ mutation: () throws -> Void) {
        resetInteractiveDrag()
        lastNudge = nil
        let prev = document
        do {
            try mutation()
            history.push(prev)
            bumpRevision()
        } catch {
            document = prev
            errorMessage = error.localizedDescription
        }
    }
}
