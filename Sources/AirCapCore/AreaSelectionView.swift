import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import CoreFoundationKit
import CoreImage
import Foundation
import ImageProcessingKit
import IntelligenceOverlayKit
import OutputAndCloudKit
import QuartzCore
import SwiftUI
import VisionIntelKit

@MainActor
final class AreaSelectionView: NSView {
    enum Mode: Equatable { case quickArea, quickTranslate, interactiveArea, window, delayedArea(seconds: Int) }

    private var isDelayedMode: Bool { if case .delayedArea = mode { true } else { false } }
    private var canAdjustSelection: Bool { isAnnotating && editor?.isIntelligenceActive == false && editor?.inspectorState.tool == .select && editor?.document.annotations.isEmpty == true && !isInlineTextActive }
    private var isDragNone: Bool { if case .none = dragMode { true } else { false } }

    let snapshot: DisplaySnapshot?
    private let snapshotImage: CGImage
    private let snapshotScale: Double
    let snapshotCGFrame: ScreenRect
    private let snapshotDisplayID: CGDirectDisplayID
    private let mode: Mode
    private let preferences: AppPreferences
    var onQuickFinish: ((NSRect) -> Void)?, onHoverSelecting: (() -> Void)?, onEnterInlineEdit: ((NSRect) -> Void)?
    var onBeginQuickTranslate: ((NSRect) -> Void)?
    var onFinishQuickTranslate: ((QuickTranslateOutcome) -> Void)? { get { quickTranslateController.onFinish } set { quickTranslateController.onFinish = newValue } }
    var onCopyQuickTranslateText: ((String) -> Void)? { get { quickTranslateController.onCopyText } set { quickTranslateController.onCopyText = newValue } }
    var onCopyQuickTranslateImage: ((CGImage, Double) async throws -> Void)? { get { quickTranslateController.onCopyImage } set { quickTranslateController.onCopyImage = newValue } }
    var onCopyQuickTranslateError: ((String) -> Void)? { get { quickTranslateController.onCopyError } set { quickTranslateController.onCopyError = newValue } }
    var onCompleteOutcome: ((InteractiveCaptureOutcome) -> Void)?
    var onWindowSelect: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTextInputFocusChanged: (() -> Void)?
    var hoveredWindowRect: NSRect?
    private let quickTranslateController = QuickTranslateOverlayController()
    private let hudController = CaptureOverlayHUDController()
    var hasQuickTranslateOverlay: Bool { quickTranslateController.isActive }
    var useRGBFormat = false {
        didSet { if oldValue != useRGBFormat { updateLoupeOverlay() } }
    }

    private var tracking: NSTrackingArea?
    private var start: NSPoint?
    private var cursorPoint: NSPoint?
    private var selection: NSRect?
    private(set) var isAnnotating = false
    var canSampleColorShortcut: Bool {
        CaptureSessionController.shouldAllowColorCopyShortcut(
            isAnnotating: isAnnotating,
            isQuickTranslating: quickTranslateController.isActive,
            isWindowMode: mode == .window,
            hasSelection: selection != nil
        )
    }
    private var capturedResult: CapturedImage?
    private(set) var editor: EditorStore?
    private var toolbarModel = InlineSelectionToolbarModel()
    private var toolbarHost: NSHostingView<InlineToolbarRootView>?
    private enum DragMode { case none, move(NSPoint, NSRect), resize(SelectionEdgeHandle, NSPoint, NSRect) }
    private var dragMode: DragMode = .none
    private var hoveredHandle: SelectionEdgeHandle?
    private var isInsideSelection = false
    private var _annotationController: UnifiedAnnotationCanvasController?

    internal var annotationController: UnifiedAnnotationCanvasController {
        if let existing = _annotationController { return existing }
        let created = UnifiedAnnotationCanvasController(
            hostView: self,
            config: .inlineCapture,
            storeProvider: { [weak self] in self?.editor },
            geometryProvider: { [weak self] in
                guard let self, let selection = self.selection else { return nil }
                return .inlineSelection(selection: selection)
            },
            onInvalidateCanvas: { [weak self] _ in self?.invalidateAnnotationOverlay() },
            onInvalidateOverlay: { [weak self] _ in self?.invalidateAnnotationOverlay() },
            onCursorStateChanged: { [weak self] in guard let self else { return }; self.window?.invalidateCursorRects(for: self) }
        )
        _annotationController = created
        return created
    }
    private let snapshotLayerView = PassthroughLayerView()
    private let selectionChromeView = PassthroughLayerView()
    private let dimMaskLayer = CAShapeLayer()
    private let selectionBorderLayer = CAShapeLayer()
    private let handlesLayer = CAShapeLayer()
    private lazy var blurOverlayView = InlineAnnotationOverlayView { [weak self] in self?.drawInlineBlurAndSpotlight() }
    private lazy var highlighterMultiplyView = InlineAnnotationOverlayView { [weak self] in self?.drawInlineHighlighters(layers: [.lightHighlighters]) }
    private lazy var highlighterScreenView = InlineAnnotationOverlayView { [weak self] in self?.drawInlineHighlighters(layers: [.darkHighlighters]) }
    private lazy var annotationOverlayView = InlineAnnotationOverlayView { [weak self] in self?.drawInlineAnnotations() }
    private var cachedToolbarSize: NSSize = .zero

    var isInlineTextActive: Bool { _annotationController?.isInlineTextActive == true }
    var hasActiveMarkedText: Bool { _annotationController?.hasMarkedText == true }
    var isEditingHexField: Bool { editor?.overlayState.isEditingHexField == true }
    #if DEBUG
    internal var snapshotLayerDynamicRangeForTesting: CALayer.DynamicRange? { snapshotLayerView.layer?.preferredDynamicRange }
    internal var snapshotLayerHeadroomForTesting: CGFloat? { snapshotLayerView.layer?.contentsHeadroom }
    #endif

    convenience init(snapshot: DisplaySnapshot, mode: Mode, preferences: AppPreferences = .shared) {
        self.init(snapshot: snapshot, image: snapshot.image, scale: snapshot.scale, cgFrame: snapshot.cgFrame, displayID: snapshot.displayID, mode: mode, preferences: preferences)
    }

    init(snapshot: DisplaySnapshot?, image: CGImage, scale: Double, cgFrame: ScreenRect, displayID: CGDirectDisplayID, mode: Mode, preferences: AppPreferences = .shared) {
        self.snapshot = snapshot
        self.snapshotImage = image
        self.snapshotScale = scale
        self.snapshotCGFrame = cgFrame
        self.snapshotDisplayID = displayID
        self.mode = mode
        self.preferences = preferences
        super.init(frame: .zero)
        wantsLayer = true
        layerUsesCoreImageFilters = true

        snapshotLayerView.wantsLayer = true
        snapshotLayerView.layer?.contents = image
        snapshotLayerView.layer?.contentsScale = CGFloat(max(1.0, scale))
        snapshotLayerView.layer?.contentsGravity = .resize
        if HDRPolicy.current.allowsDisplay, let layer = snapshotLayerView.layer {
            let headroom = HDRDisplaySurfaceConfig.effectiveHeadroom(for: image, metadata: snapshot?.hdrMetadata)
            HDRDisplaySurfaceConfig.apply(to: layer, isHDR: headroom > HDRSurfaceMetadata.hdrPeakThreshold, headroom: headroom, previewAsSDR: false)
        }
        snapshotLayerView.autoresizingMask = [.width, .height]
        addSubview(snapshotLayerView)

        blurOverlayView.autoresizingMask = [.width, .height]; blurOverlayView.isHidden = true; addSubview(blurOverlayView)
        for (overlay, filterName) in [(highlighterMultiplyView, "CIMultiplyBlendMode"), (highlighterScreenView, "CIScreenBlendMode")] {
            overlay.wantsLayer = true
            overlay.layerUsesCoreImageFilters = true
            overlay.layer?.compositingFilter = CIFilter(name: filterName)
            overlay.autoresizingMask = [.width, .height]
            overlay.isHidden = true
            addSubview(overlay)
        }
        annotationOverlayView.autoresizingMask = [.width, .height]; annotationOverlayView.isHidden = true; addSubview(annotationOverlayView)

        selectionChromeView.wantsLayer = true
        selectionChromeView.autoresizingMask = [.width, .height]
        dimMaskLayer.fillRule = .evenOdd
        selectionBorderLayer.fillColor = nil
        handlesLayer.fillColor = NSColor.white.cgColor
        handlesLayer.strokeColor = NSColor.black.withAlphaComponent(0.35).cgColor
        handlesLayer.lineWidth = 0.8
        [dimMaskLayer, selectionBorderLayer, handlesLayer].forEach { selectionChromeView.layer?.addSublayer($0) }
        addSubview(selectionChromeView)
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        [snapshotLayerView, blurOverlayView, highlighterMultiplyView, highlighterScreenView, annotationOverlayView, selectionChromeView].forEach { $0.frame = bounds }
        syncSelectionLayers(redrawAnnotations: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas(); if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }

    override func resetCursorRects() {
        if quickTranslateController.isActive {
            addCursorRect(bounds, cursor: .arrow)
            return
        }
        if editor?.isTranslationActive == true && _annotationController?.hoveredTranslationBlockID != nil {
            addCursorRect(bounds, cursor: .pointingHand)
            return
        }
        if canAdjustSelection {
            let cur: NSCursor = hoveredHandle.map { ($0 == .left || $0 == .right) ? .resizeLeftRight : (($0 == .top || $0 == .bottom) ? .resizeUpDown : .crosshair) } ?? (isInsideSelection ? .openHand : .arrow)
            addCursorRect(bounds, cursor: cur)
            return
        }
        let fallback: NSCursor = (isAnnotating || mode == .window) ? .arrow : .crosshair
        addCursorRect(bounds, cursor: _annotationController?.resolvedCursor(fallback: fallback) ?? fallback)
    }

    private func invalidateAnnotationOverlay() { syncSelectionLayers(redrawAnnotations: true) }

    private func setAnnotationOverlaysHidden(_ hidden: Bool) {
        [blurOverlayView, highlighterMultiplyView, highlighterScreenView, annotationOverlayView].forEach { $0.isHidden = hidden }
    }

    private func syncSelectionLayers(redrawAnnotations: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimMaskLayer.frame = bounds; selectionBorderLayer.frame = bounds; handlesLayer.frame = bounds

        if mode == .window {
            dimMaskLayer.path = CGPath(rect: bounds, transform: nil)
            dimMaskLayer.fillColor = NSColor.black.withAlphaComponent(0.12).cgColor
            if let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds) {
                selectionBorderLayer.path = CGPath(rect: h, transform: nil)
                selectionBorderLayer.fillColor = NSColor.systemBlue.withAlphaComponent(0.18).cgColor
                selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor
                selectionBorderLayer.lineWidth = 3; selectionBorderLayer.shadowColor = NSColor.black.cgColor
                selectionBorderLayer.shadowOpacity = 0; selectionBorderLayer.shadowRadius = 12; selectionBorderLayer.shadowOffset = CGSize(width: 0, height: -4)
            } else {
                selectionBorderLayer.path = nil; selectionBorderLayer.fillColor = nil; selectionBorderLayer.shadowOpacity = 0
            }
            handlesLayer.path = nil; setAnnotationOverlaysHidden(true); CATransaction.commit(); return
        }

        let shade = CGMutablePath(); shade.addRect(bounds)
        let activeCutout: NSRect? = quickTranslateController.isActive
            ? selection
            : (selection ?? ((start == nil && (mode == .interactiveArea || isDelayedMode)) ? CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds) : nil))
        if let activeCutout { shade.addRect(activeCutout) }
        dimMaskLayer.path = shade
        dimMaskLayer.fillColor = NSColor.black.withAlphaComponent(isAnnotating || quickTranslateController.isActive ? 0.42 : 0.28).cgColor

        if quickTranslateController.isActive, let selection {
            let showOverlay = quickTranslateController.hasBlocksToDisplay
            let nextColor = (quickTranslateController.result == nil ? NSColor.controlAccentColor.withAlphaComponent(0.9) : NSColor.white.withAlphaComponent(0.55)).cgColor
            let nextWidth: CGFloat = quickTranslateController.result == nil ? 2 : 1
            selectionBorderLayer.fillColor = nil
            selectionBorderLayer.path = CGPath(rect: selection, transform: nil)
            if selectionBorderLayer.lineWidth != nextWidth {
                let dur: CFTimeInterval = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.14 : 0.20
                let ca = CABasicAnimation(keyPath: "strokeColor"); ca.fromValue = selectionBorderLayer.strokeColor; ca.toValue = nextColor; ca.duration = dur; ca.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                let wa = CABasicAnimation(keyPath: "lineWidth"); wa.fromValue = selectionBorderLayer.lineWidth; wa.toValue = nextWidth; wa.duration = dur; wa.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                selectionBorderLayer.add(ca, forKey: "qtStroke"); selectionBorderLayer.add(wa, forKey: "qtWidth")
            }
            selectionBorderLayer.strokeColor = nextColor; selectionBorderLayer.lineWidth = nextWidth
            handlesLayer.path = nil
            blurOverlayView.isHidden = true; highlighterMultiplyView.isHidden = true; highlighterScreenView.isHidden = true; annotationOverlayView.isHidden = !showOverlay
            CATransaction.commit()
            if showOverlay && redrawAnnotations { annotationOverlayView.needsDisplay = true }
            return
        }

        if isAnnotating, let selection, let editor {
            selectionBorderLayer.fillColor = nil; selectionBorderLayer.path = CGPath(rect: selection, transform: nil)
            selectionBorderLayer.strokeColor = (editor.isIntelligenceActive ? NSColor.controlAccentColor.withAlphaComponent(0.9) : NSColor.white.withAlphaComponent(0.9)).cgColor
            selectionBorderLayer.lineWidth = editor.isIntelligenceActive ? 2 : 1.5
            handlesLayer.path = canAdjustSelection ? {
                let hp = CGMutablePath()
                for (_, c) in selectionHandlePoints(for: selection) { hp.addEllipse(in: CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7)) }
                return hp
            }() : nil
            let showOverlay = isDragNone; setAnnotationOverlaysHidden(!showOverlay); CATransaction.commit()
            if showOverlay && redrawAnnotations { [blurOverlayView, highlighterMultiplyView, highlighterScreenView, annotationOverlayView].forEach { $0.needsDisplay = true } }
            return
        }

        setAnnotationOverlaysHidden(true)
        handlesLayer.path = nil
        selectionBorderLayer.fillColor = nil
        if let selection {
            selectionBorderLayer.path = CGPath(rect: selection, transform: nil); selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor; selectionBorderLayer.lineWidth = 2
        } else if (mode == .interactiveArea || isDelayedMode), start == nil, let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds) {
            selectionBorderLayer.path = CGPath(rect: h, transform: nil); selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor; selectionBorderLayer.lineWidth = 2.5
        } else { selectionBorderLayer.path = nil }
        CATransaction.commit()
    }

    private func drawInlineBlurAndSpotlight() {
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        SessionCacheScope.withSession(editor.sessionContext) {
            NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: selection).addClip()
            AnnotationRenderer.drawVectorOverlay(document: editor.document, in: selection, zoom: 1.0, selectedID: nil, hiddenID: _annotationController?.activeInlineTextAnnotationID, layers: [.blurs, .spotlights])
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawInlineHighlighters(layers: RenderLayerMask) {
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        SessionCacheScope.withSession(editor.sessionContext) {
            NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: selection).addClip()
            AnnotationRenderer.drawVectorOverlay(document: editor.document, in: selection, zoom: 1.0, selectedID: nil, hiddenID: _annotationController?.activeInlineTextAnnotationID, layers: layers, rawHighlighterFill: true)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func drawInlineAnnotations() {
        if quickTranslateController.isActive, let selection {
            quickTranslateController.drawOverlay(in: selection)
            return
        }
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        SessionCacheScope.withSession(editor.sessionContext) {
            NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: selection).addClip()
            AnnotationRenderer.drawVectorOverlay(document: editor.document, in: selection, zoom: 1.0, selectedID: nil, hiddenID: _annotationController?.activeInlineTextAnnotationID, layers: [.foreground])
            _annotationController?.drawOverlays()
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if !isAnnotating && !quickTranslateController.isActive { hudController.hideLoupe() }
        _annotationController?.handleMouseExited()
    }

    override func mouseMoved(with event: NSEvent) { handleHover(event) }
    override func mouseEntered(with event: NSEvent) { handleHover(event) }
    private func handleHover(_ event: NSEvent) {
        if quickTranslateController.isActive { hudController.hideLoupe(); return }
        let local = convert(event.locationInWindow, from: nil)
        if isAnnotating {
            annotationController.handleMouseMoved(at: local, suppressAnnotationHover: canAdjustSelection)
            guard canAdjustSelection, let selection else {
                if hoveredHandle != nil || isInsideSelection { hoveredHandle = nil; isInsideSelection = false; window?.invalidateCursorRects(for: self) }
                return
            }
            let h = selectionHandlePoints(for: selection).first { hypot(local.x - $0.1.x, local.y - $0.1.y) <= 8.0 }?.0
            let inside = h == nil && selection.contains(local)
            if h != hoveredHandle || inside != isInsideSelection { hoveredHandle = h; isInsideSelection = inside; window?.invalidateCursorRects(for: self) }
            return
        }
        cursorPoint = local; onHoverSelecting?(); updateLoupeOverlay(); syncSelectionLayers()
    }

    override func rightMouseDown(with event: NSEvent) {
        if quickTranslateController.isActive { quickTranslateController.handleRightMouseDown(); return }
        if isAnnotating {
            if isInlineTextActive { annotationController.cancelInlineText(); return }
            if let selection, !selection.contains(convert(event.locationInWindow, from: nil)) { onCancel?() }
            return
        }
        onCancel?()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        if mode == .window { onWindowSelect?(); return }
        if quickTranslateController.isActive {
            quickTranslateController.handleMouseDown(localPoint: convert(event.locationInWindow, from: nil), selection: selection)
            return
        }
        if isAnnotating { handleAnnotatingMouseDown(event); return }
        start = convert(event.locationInWindow, from: nil); cursorPoint = start; selection = nil; updateLoupeOverlay(); syncSelectionLayers()
    }

    override func mouseDragged(with event: NSEvent) {
        guard mode != .window, !quickTranslateController.isActive else { return }
        if isAnnotating { handleAnnotatingMouseDragged(event); return }
        guard let start else { return }
        let cur = convert(event.locationInWindow, from: nil); cursorPoint = cur
        var w = abs(cur.x - start.x), h = abs(cur.y - start.y)
        if event.modifierFlags.contains(.shift) { w = max(w, h); h = w }
        let rawRect = NSRect(x: cur.x >= start.x ? start.x : start.x - w, y: cur.y >= start.y ? start.y : start.y - h, width: w, height: h)
        selection = CaptureSessionController.validIntersection(rawRect, with: bounds).map { SelectionRectGeometry.snapToPixels($0, scale: CGFloat(snapshotScale), in: bounds) }
        updateLoupeOverlay()
        syncSelectionLayers()
    }

    override func mouseUp(with event: NSEvent) {
        guard mode != .window, !quickTranslateController.isActive else { return }
        if isAnnotating { handleAnnotatingMouseUp(); return }
        if let selection, selection.width >= 4, selection.height >= 4 {
            let snapped = SelectionRectGeometry.snapToPixels(selection, scale: CGFloat(snapshotScale), in: bounds)
            self.selection = snapped
            if mode == .interactiveArea { onEnterInlineEdit?(snapped) } else if mode == .quickTranslate { onBeginQuickTranslate?(snapped) } else { onQuickFinish?(snapped) }
            return
        }
        if (mode == .interactiveArea || isDelayedMode), let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds), h.width >= 8, h.height >= 8 {
            let snapped = SelectionRectGeometry.snapToPixels(h, scale: CGFloat(snapshotScale), in: bounds)
            selection = snapped
            if mode == .interactiveArea { onEnterInlineEdit?(snapped) } else { onQuickFinish?(snapped) }
            return
        }
        start = nil; selection = nil; syncSelectionLayers()
    }

    func beginQuickTranslate(captured: CapturedImage, rect: NSRect) {
        selection = rect; hudController.hideLoupe()
        quickTranslateController.begin(captured: captured, rect: rect, in: self)
        syncSelectionLayers(redrawAnnotations: false)
    }

    func applyQuickTranslateResult(_ result: QuickTranslateOverlayResult) {
        quickTranslateController.applyResult(result, selection: selection, in: self)
        syncSelectionLayers(redrawAnnotations: true)
    }

    func handleQuickTranslateKeyDown(event: NSEvent) -> Bool { quickTranslateController.handleKeyDown(event: event) }

    func nudgeSelection(dx: CGFloat, dy: CGFloat) -> Bool {
        guard !isAnnotating, !quickTranslateController.isActive, let rect = selection else { return false }
        selection = SelectionRectGeometry.move(rect, delta: CGPoint(x: dx, y: dy), in: bounds); syncSelectionLayers(); return true
    }

    func sampleColorAtCursor() -> SampledPixelColor? {
        guard let pt = cursorPoint ?? (window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }) else { return nil }
        return PixelColorSampler.sample(from: snapshotImage, pixelX: Int((pt.x * snapshotScale).rounded(.down)), pixelY: Int(((snapshotCGFrame.height - pt.y) * snapshotScale).rounded(.down)))
    }

    func beginInlineAnnotation(captured: CapturedImage, rect: NSRect) {
        isAnnotating = true; capturedResult = captured; selection = rect; hudController.hideLoupe()
        let store = EditorStore(document: AnnotationDocument(image: captured.image, scale: captured.scale), sdrReferenceImage: captured.sdrReferenceImage, hdrMetadata: captured.hdrMetadata)
        store.viewportState.zoom = 1.0; editor = store; annotationController.bindInlineTextCallbacks(to: store)
        let toolbar = InlineSelectionToolbar(
            editor: store, model: toolbarModel, preferences: preferences,
            onPin: { [weak self] in self?.finishInline { img, ed in
                let screenRect = (self?.selection).flatMap { r in (self?.window?.screen ?? NSScreen.main).map { NSRect(x: $0.frame.origin.x + r.origin.x, y: $0.frame.origin.y + r.origin.y, width: r.width, height: r.height) } } ?? .zero
                return .pin(img, ed, screenRect)
            } },
            onSave: { [weak self] in self?.finishInline { .save($0, $1) } },
            onOpenDeepEditor: { [weak self] in self?.finishInline { .deepEdit($0, $1) } },
            onCopyAndClose: { [weak self] in self?.finishInline { .copy($0, $1) } },
            onCancel: { [weak self] in self?.annotationController.cancelInlineText(); self?.onCancel?() },
            onStartScrolling: { [weak self] in
                guard let self, let rect = self.selection, let scr = self.window?.screen ?? NSScreen.main else { return }
                let local = ScreenRect(x: rect.origin.x, y: self.snapshotCGFrame.height - rect.origin.y - rect.height, width: rect.width, height: rect.height)
                self.onCompleteOutcome?(.startScrolling(ScrollingCaptureTarget(displayID: self.snapshotDisplayID, localCGRect: local, screenRect: NSRect(x: scr.frame.origin.x + rect.origin.x, y: scr.frame.origin.y + rect.origin.y, width: rect.width, height: rect.height), scale: self.snapshotScale)))
            }
        )
        let host = NSHostingView(rootView: InlineToolbarRootView(editor: store, toolbar: toolbar)); host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(host); toolbarHost = host; layoutToolbar(for: rect, recomputeSize: true); window?.invalidateCursorRects(for: self); invalidateAnnotationOverlay()
        store.onRevisionChanged = { [weak self] in self?.annotationController.syncInlineEditorLifecycle(); self?.syncLiveTextOverlay(); self?.invalidateAnnotationOverlay() }
        store.onInteractionModeChanged = { [weak self] in
            guard let self else { return }
            if self.editor?.isTranslationActive != true { self._annotationController?.clearHoveredTranslationBlock() }
            self.annotationController.syncInlineEditorLifecycle(); self.syncLiveTextOverlay(); self.window?.invalidateCursorRects(for: self); self.invalidateAnnotationOverlay()
            if let sel = self.selection { DispatchQueue.main.async { [weak self] in self?.layoutToolbar(for: sel, recomputeSize: true) } }
        }
        store.onTextInputFocusChanged = { [weak self] in self?.onTextInputFocusChanged?() }
    }

    func cancelInlineTextOrHexForEscape() -> Bool { annotationController.cancelInlineTextOrHexForEscape() }

    func exitIntelligenceModeIfActive() -> Bool {
        annotationController.exitIntelligenceModeIfActive(below: toolbarHost, frame: selection) { [weak self] analyzing in
            self?.toolbarModel.isAnalyzingLiveText = analyzing
        }
    }

    private func syncLiveTextOverlay() {
        guard let selection else { return }
        annotationController.syncLiveTextOverlay(below: toolbarHost, frame: selection) { [weak self] analyzing in
            self?.toolbarModel.isAnalyzingLiveText = analyzing
        }
    }

    private func finishInline(_ make: (CapturedImage, EditorStore) -> InteractiveCaptureOutcome) {
        guard let captured = capturedResult, let editor else { return }
        annotationController.commitInlineText()
        onCompleteOutcome?(make(captured, editor))
    }

    #if DEBUG
    func setEditorForTesting(_ editor: EditorStore) {
        self.editor = editor
        annotationController.bindInlineTextCallbacks(to: editor)
    }
    #endif

    func teardownInlineAnnotation(preserveTranslation: Bool = false) {
        if let ctrl = _annotationController {
            ctrl.tearDown(preserveTranslation: preserveTranslation)
        } else if !preserveTranslation {
            editor?.translationStore.reset()
        }
        editor?.onRevisionChanged = nil; editor?.onInteractionModeChanged = nil; editor?.onTextInputFocusChanged = nil
        toolbarHost?.removeFromSuperview(); toolbarHost = nil
        hudController.tearDownInline()
        editor = nil; capturedResult = nil
    }

    func teardownForDealloc() {
        teardownInlineAnnotation(preserveTranslation: false)
        quickTranslateController.tearDown()
        snapshotLayerView.layer?.contents = nil
        hudController.tearDownAll()
    }

    func handleKeyboardShortcut(event: NSEvent) -> Bool {
        if isInlineTextActive || isEditingHexField { return false }
        guard let editor, let capturedResult else { return false }
        if event.keyCode == 36 || event.keyCode == 76 { onCompleteOutcome?(.copy(capturedResult, editor)); return true }
        let baseMods = event.modifierFlags.intersection([.command, .control, .option])
        if let chars = event.charactersIgnoringModifiers?.lowercased() {
            if baseMods == .command, chars == "c" {
                guard !editor.shouldYieldCopyShortcut else { return false }
                finishInline { .copy($0, $1) }; return true
            }
            if event.modifierFlags.contains(.command) {
                if chars == "z" {
                    if event.modifierFlags.contains(.shift) { editor.redo() } else { editor.undo() }
                    invalidateAnnotationOverlay(); return true
                }
                if chars == "s" { onCompleteOutcome?(.save(capturedResult, editor)); return true }
            }
        }
        if annotationController.handleEditingKeyDown(event: event) { return true }
        if canAdjustSelection, let selection {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta: CGPoint? = switch event.keyCode { case 123: CGPoint(x: -step, y: 0); case 124: CGPoint(x: step, y: 0); case 125: CGPoint(x: 0, y: -step); case 126: CGPoint(x: 0, y: step); default: nil }
            if let delta {
                let moved = SelectionRectGeometry.snapToPixels(SelectionRectGeometry.move(selection, delta: delta, in: bounds), scale: CGFloat(snapshotScale), in: bounds)
                self.selection = moved; applyRecroppedSelection(moved); layoutToolbar(for: moved, recomputeSize: false); invalidateAnnotationOverlay(); return true
            }
        }
        return false
    }

    private func layoutToolbar(for rect: NSRect, recomputeSize: Bool = true) {
        guard let toolbarHost else { return }
        if recomputeSize || cachedToolbarSize == .zero {
            toolbarHost.layoutSubtreeIfNeeded()
            let f = toolbarHost.fittingSize
            cachedToolbarSize = NSSize(width: max(420, f.width), height: max(56, f.height))
        }
        let w = cachedToolbarSize.width, h = cachedToolbarSize.height
        let x = max(12, min(bounds.width - w - 12, rect.midX - w / 2))
        var y = rect.minY - h - 10; if y < 12 { y = rect.maxY + 10; if y + h > bounds.height - 12 { y = max(12, rect.minY + 12) } }
        toolbarHost.frame = NSRect(x: x, y: y, width: w, height: h)
    }

    private func handleAnnotatingMouseDown(_ event: NSEvent) {
        annotationController.commitInlineTextIfActive()
        guard let selection, let editor, let capturedResult, !editor.isLiveTextActive else { return }
        let local = convert(event.locationInWindow, from: nil)
        if annotationController.handleTranslationClickIfActive(at: local) { return }
        if canAdjustSelection {
            if let h = selectionHandlePoints(for: selection).first(where: { hypot(local.x - $0.1.x, local.y - $0.1.y) <= 8.0 })?.0 {
                dragMode = .resize(h, local, selection); toolbarHost?.isHidden = true; return
            }
            if selection.contains(local) {
                if event.clickCount == 2 { onCompleteOutcome?(.copy(capturedResult, editor)); return }
                dragMode = .move(local, selection); toolbarHost?.isHidden = true; return
            }
        }
        guard selection.contains(local) else { return }
        let outcome = annotationController.handleAnnotationMouseDown(localPoint: local, clickCount: event.clickCount, modifierFlags: event.modifierFlags)
        switch outcome {
        case .unhandledDoubleClickInSelectMode:
            onCompleteOutcome?(.copy(capturedResult, editor))
        case .beganInteraction:
            layoutToolbar(for: selection, recomputeSize: true)
            invalidateAnnotationOverlay()
        case .ignored, .handledWithoutDrag:
            break
        }
    }

    private func handleAnnotatingMouseDragged(_ event: NSEvent) {
        guard let editor, !editor.isIntelligenceActive else { return }
        let local = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .move(let sm, let sr):
            let next = SelectionRectGeometry.snapToPixels(SelectionRectGeometry.move(sr, delta: CGPoint(x: local.x - sm.x, y: local.y - sm.y), in: bounds), scale: CGFloat(snapshotScale), in: bounds)
            selection = next; hudController.updateSizeBadge(in: self, rect: next, snapshotScale: snapshotScale, visible: isAnnotating && !isDragNone); syncSelectionLayers(redrawAnnotations: false); return
        case .resize(let h, let sm, let sr):
            let next = SelectionRectGeometry.snapToPixels(SelectionRectGeometry.resize(sr, handle: h, delta: CGPoint(x: local.x - sm.x, y: local.y - sm.y), in: bounds), scale: CGFloat(snapshotScale), in: bounds)
            selection = next; hudController.updateSizeBadge(in: self, rect: next, snapshotScale: snapshotScale, visible: isAnnotating && !isDragNone); syncSelectionLayers(redrawAnnotations: false); return
        case .none:
            annotationController.handleMouseDragged(localPoint: local, modifierFlags: event.modifierFlags)
            invalidateAnnotationOverlay()
        }
    }

    private func handleAnnotatingMouseUp() {
        guard let editor, let selection, !editor.isIntelligenceActive else { return }
        if case .none = dragMode {
            if annotationController.handleMouseUp() { layoutToolbar(for: selection, recomputeSize: true); invalidateAnnotationOverlay() }
            return
        }
        dragMode = .none
        hudController.updateSizeBadge(in: self, rect: nil, snapshotScale: snapshotScale, visible: false)
        applyRecroppedSelection(selection)
        layoutToolbar(for: selection, recomputeSize: false)
        toolbarHost?.isHidden = false
        window?.invalidateCursorRects(for: self)
        invalidateAnnotationOverlay()
    }

    private func applyRecroppedSelection(_ rect: NSRect) {
        guard let editor, let snapshot else { return }
        let localCG = ScreenRect(x: rect.origin.x, y: snapshotCGFrame.height - rect.origin.y - rect.height, width: rect.width, height: rect.height)
        guard let recropped = try? CaptureService.crop(snapshot: snapshot, localRect: localCG) else { return }
        capturedResult = recropped
        editor.replaceBaseImage(recropped.image, scale: recropped.scale, sdrReferenceImage: recropped.sdrReferenceImage, hdrMetadata: recropped.hdrMetadata)
    }

    private func selectionHandlePoints(for r: NSRect) -> [(SelectionEdgeHandle, NSPoint)] {
        [(.topLeft, .init(x: r.minX, y: r.maxY)), (.top, .init(x: r.midX, y: r.maxY)), (.topRight, .init(x: r.maxX, y: r.maxY)), (.right, .init(x: r.maxX, y: r.midY)),
         (.bottomRight, .init(x: r.maxX, y: r.minY)), (.bottom, .init(x: r.midX, y: r.minY)), (.bottomLeft, .init(x: r.minX, y: r.minY)), (.left, .init(x: r.minX, y: r.midY))]
    }

    private func updateLoupeOverlay() {
        let shouldShow = CaptureSessionController.shouldShowLoupe(isAnnotating: isAnnotating, isQuickTranslating: quickTranslateController.isActive, isWindowMode: mode == .window)
        hudController.updateLoupe(in: self, cursorPoint: cursorPoint, selection: selection, snapshot: snapshot, snapshotImage: snapshotImage, snapshotScale: snapshotScale, snapshotCGFrame: snapshotCGFrame, useRGBFormat: useRGBFormat, shouldShow: shouldShow, sampledColor: sampleColorAtCursor())
    }

    func showDelayedModeHint(seconds: Int) { hudController.showDelayedModeHint(in: self, seconds: seconds) }
}
