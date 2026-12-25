import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import Combine
import CoreFoundationKit
import CoreImage
import Foundation
import ImageProcessingKit
import OutputAndCloudKit
import QuartzCore
import SwiftUI
import VisionIntelKit
import VisionKit

@MainActor
final class AreaSelectionView: NSView, ImageAnalysisOverlayViewDelegate {
    enum Mode: Equatable { case quickArea, quickTranslate, interactiveArea, window, delayedArea(seconds: Int) }

    private var isDelayedMode: Bool {
        if case .delayedArea = mode { return true }
        return false
    }

    let snapshot: DisplaySnapshot?
    private let snapshotImage: CGImage
    private let snapshotScale: Double
    let snapshotCGFrame: ScreenRect
    private let snapshotDisplayID: CGDirectDisplayID
    private let mode: Mode
    var onQuickFinish: ((NSRect) -> Void)?, onHoverSelecting: (() -> Void)?, onEnterInlineEdit: ((NSRect) -> Void)?
    var onBeginQuickTranslate: ((NSRect) -> Void)?
    var onFinishQuickTranslate: ((QuickTranslateOutcome) -> Void)?
    var onCopyQuickTranslateText: ((String) -> Void)?
    var onCopyQuickTranslateImage: ((CGImage, Double) async throws -> Void)?
    var onCopyQuickTranslateError: ((String) -> Void)?
    var onCompleteOutcome: ((InteractiveCaptureOutcome) -> Void)?
    var onWindowSelect: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTextInputFocusChanged: (() -> Void)?
    var hoveredWindowRect: NSRect?
    private var isQuickTranslating = false
    private var quickTranslateCaptured: CapturedImage?
    private var quickTranslateResult: QuickTranslateOverlayResult?
    private let quickTranslatePillModel = QuickTranslatePillModel()
    private var quickTranslatePillHost: NSHostingView<QuickTranslateStatusPillView>?
    private var quickTranslateCopyFeedbackTask: Task<Void, Never>?
    private var quickTranslateCopyImageTask: Task<Void, Never>?
    private var isCopyingQuickTranslateImage = false
    var hasQuickTranslateOverlay: Bool { isQuickTranslating }
    var useRGBFormat = false {
        didSet {
            if oldValue != useRGBFormat { updateLoupeOverlay() }
        }
    }

    private var tracking: NSTrackingArea?
    private var start: NSPoint?
    private var cursorPoint: NSPoint?
    private var selection: NSRect?
    private(set) var isAnnotating = false
    var canSampleColorShortcut: Bool {
        CaptureSessionController.shouldAllowColorCopyShortcut(
            isAnnotating: isAnnotating,
            isQuickTranslating: isQuickTranslating,
            isWindowMode: mode == .window,
            hasSelection: selection != nil
        )
    }
    private var capturedResult: CapturedImage?
    private(set) var editor: EditorStore?
    private var toolbarModel = InlineSelectionToolbarModel()
    private var toolbarHost: NSHostingView<InlineSelectionToolbar>?
    private var cancellables: Set<AnyCancellable> = []
    private let loupeModel = LoupeCardModel()
    private var loupeHost: PassthroughLoupeHost?
    private let sizeBadgeModel = SizeBadgeModel()
    private var sizeBadgeHost: PassthroughSizeBadgeHost?
    private var delayedHintHost: PassthroughDelayedBadgeHost?
    private let liveTextController = LiveTextOverlayController()
    private let translationInspector = TranslationInspectorPanelController()
    private var hoveredTranslationBlockID: UUID?
    private enum DragMode { case none, move(NSPoint, NSRect), resize(SelectionEdgeHandle, NSPoint, NSRect) }
    private var dragMode: DragMode = .none
    private var hoveredHandle: SelectionEdgeHandle?
    private var hoveredAnnotationHandleCursor: NSCursor?
    private var isInsideSelection = false

    private var canAdjustSelection: Bool { isAnnotating && editor?.isIntelligenceActive == false && editor?.tool == .select && editor?.document.annotations.isEmpty == true && !textSession.isActive }
    private var isDragNone: Bool {
        if case .none = dragMode { return true }
        return false
    }
    private let snapshotLayerView = PassthroughLayerView()
    private let selectionChromeView = PassthroughLayerView()
    private let dimMaskLayer = CAShapeLayer()
    private let selectionBorderLayer = CAShapeLayer()
    private let handlesLayer = CAShapeLayer()
    private lazy var blurOverlayView = InlineAnnotationOverlayView { [weak self] in
        self?.drawInlineBlurAndSpotlight()
    }
    private lazy var highlighterMultiplyView = InlineAnnotationOverlayView { [weak self] in
        self?.drawInlineHighlighters(layers: [.lightHighlighters])
    }
    private lazy var highlighterScreenView = InlineAnnotationOverlayView { [weak self] in
        self?.drawInlineHighlighters(layers: [.darkHighlighters])
    }
    private lazy var annotationOverlayView = InlineAnnotationOverlayView { [weak self] in
        self?.drawInlineAnnotations()
    }
    private var cachedToolbarSize: NSSize = .zero
    private var lastSizeBadgeLabel = ""
    private var cachedSizeBadgeSize: NSSize = .zero
    private lazy var interactionEngine = CanvasInteractionEngine(
        supportsCropAndEffects: false,
        docToView: { [weak self] p in guard let self, let s = self.selection else { return .zero }; return NSPoint(x: s.minX + p.x, y: s.maxY - p.y) },
        docRectToView: { [weak self] r in guard let self, let s = self.selection else { return .zero }; return NSRect(x: s.minX + r.minX, y: s.maxY - r.maxY, width: r.width, height: r.height) },
        zoomProvider: { 1.0 },
        onCanvasNeedsDisplay: { [weak self] in self?.invalidateAnnotationOverlay() }
    )
    private lazy var textSession = InlineTextSession(
        hostView: self, storeProvider: { [weak self] in self?.editor },
        docToView: { [weak self] p in guard let self, let s = self.selection else { return .zero }; return NSPoint(x: s.minX + p.x, y: s.maxY - p.y) },
        containerBounds: { [weak self] in self?.selection ?? .zero }, zoomProvider: { 1.0 },
        onNeedsDisplay: { [weak self] in self?.invalidateAnnotationOverlay() }
    )

    var isInlineTextActive: Bool { textSession.isActive }
    var hasActiveMarkedText: Bool { textSession.hasMarkedText }
    var isEditingHexField: Bool { editor?.isEditingHexField == true }
    convenience init(snapshot: DisplaySnapshot, mode: Mode) {
        self.init(
            snapshot: snapshot,
            image: snapshot.image,
            scale: snapshot.scale,
            cgFrame: snapshot.cgFrame,
            displayID: snapshot.displayID,
            mode: mode
        )
    }

    init(
        snapshot: DisplaySnapshot?,
        image: CGImage,
        scale: Double,
        cgFrame: ScreenRect,
        displayID: CGDirectDisplayID,
        mode: Mode
    ) {
        self.snapshot = snapshot
        self.snapshotImage = image
        self.snapshotScale = scale
        self.snapshotCGFrame = cgFrame
        self.snapshotDisplayID = displayID
        self.mode = mode
        super.init(frame: .zero)
        wantsLayer = true
        layerUsesCoreImageFilters = true

        snapshotLayerView.wantsLayer = true
        snapshotLayerView.layer?.contents = image
        snapshotLayerView.layer?.contentsScale = CGFloat(max(1.0, scale))
        snapshotLayerView.layer?.contentsGravity = .resize
        if HDRFeatureFlags.displayEnabled, let layer = snapshotLayerView.layer {
            let headroom = HDRDisplaySurfaceConfig.effectiveHeadroom(for: image, metadata: snapshot?.hdrMetadata)
            HDRDisplaySurfaceConfig.apply(
                to: layer,
                isHDR: headroom > HDRSurfaceMetadata.hdrPeakThreshold,
                headroom: headroom,
                previewAsSDR: false
            )
        }
        snapshotLayerView.autoresizingMask = [.width, .height]
        addSubview(snapshotLayerView)

        blurOverlayView.autoresizingMask = [.width, .height]
        blurOverlayView.isHidden = true
        addSubview(blurOverlayView)

        highlighterMultiplyView.wantsLayer = true
        highlighterMultiplyView.layerUsesCoreImageFilters = true
        highlighterMultiplyView.layer?.compositingFilter = CIFilter(name: "CIMultiplyBlendMode")
        highlighterMultiplyView.autoresizingMask = [.width, .height]
        highlighterMultiplyView.isHidden = true
        addSubview(highlighterMultiplyView)

        highlighterScreenView.wantsLayer = true
        highlighterScreenView.layerUsesCoreImageFilters = true
        highlighterScreenView.layer?.compositingFilter = CIFilter(name: "CIScreenBlendMode")
        highlighterScreenView.autoresizingMask = [.width, .height]
        highlighterScreenView.isHidden = true
        addSubview(highlighterScreenView)

        annotationOverlayView.autoresizingMask = [.width, .height]
        annotationOverlayView.isHidden = true
        addSubview(annotationOverlayView)

        selectionChromeView.wantsLayer = true
        selectionChromeView.autoresizingMask = [.width, .height]
        dimMaskLayer.fillRule = .evenOdd
        selectionBorderLayer.fillColor = nil
        handlesLayer.fillColor = NSColor.white.cgColor
        handlesLayer.strokeColor = NSColor.black.withAlphaComponent(0.35).cgColor
        handlesLayer.lineWidth = 0.8
        selectionChromeView.layer?.addSublayer(dimMaskLayer)
        selectionChromeView.layer?.addSublayer(selectionBorderLayer)
        selectionChromeView.layer?.addSublayer(handlesLayer)
        addSubview(selectionChromeView)
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        snapshotLayerView.frame = bounds
        blurOverlayView.frame = bounds
        highlighterMultiplyView.frame = bounds
        highlighterScreenView.frame = bounds
        annotationOverlayView.frame = bounds
        selectionChromeView.frame = bounds
        syncSelectionLayers(redrawAnnotations: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas(); if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }

    override func resetCursorRects() {
        if isQuickTranslating {
            addCursorRect(bounds, cursor: .arrow)
            return
        }
        if editor?.isTranslationActive == true && hoveredTranslationBlockID != nil { addCursorRect(bounds, cursor: .pointingHand); return }
        if canAdjustSelection {
            let cur: NSCursor = hoveredHandle.map { ($0 == .left || $0 == .right) ? .resizeLeftRight : (($0 == .top || $0 == .bottom) ? .resizeUpDown : .crosshair) } ?? (isInsideSelection ? .openHand : .arrow)
            addCursorRect(bounds, cursor: cur); return
        }
        if let hoveredAnnotationHandleCursor {
            addCursorRect(bounds, cursor: hoveredAnnotationHandleCursor)
            return
        }
        addCursorRect(bounds, cursor: (isAnnotating || mode == .window) ? .arrow : .crosshair)
    }

    private func invalidateAnnotationOverlay() {
        syncSelectionLayers(redrawAnnotations: true)
    }

    private func syncSelectionLayers(redrawAnnotations: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimMaskLayer.frame = bounds
        selectionBorderLayer.frame = bounds
        handlesLayer.frame = bounds

        if mode == .window {
            dimMaskLayer.path = CGPath(rect: bounds, transform: nil)
            dimMaskLayer.fillColor = NSColor.black.withAlphaComponent(0.12).cgColor
            if let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds) {
                selectionBorderLayer.path = CGPath(rect: h, transform: nil)
                selectionBorderLayer.fillColor = NSColor.systemBlue.withAlphaComponent(0.18).cgColor
                selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor
                selectionBorderLayer.lineWidth = 3
                selectionBorderLayer.shadowColor = NSColor.black.cgColor
                selectionBorderLayer.shadowOpacity = 0
                selectionBorderLayer.shadowRadius = 12
                selectionBorderLayer.shadowOffset = CGSize(width: 0, height: -4)
            } else {
                selectionBorderLayer.path = nil
                selectionBorderLayer.fillColor = nil
                selectionBorderLayer.shadowOpacity = 0
            }
            handlesLayer.path = nil
            blurOverlayView.isHidden = true
            highlighterMultiplyView.isHidden = true
            highlighterScreenView.isHidden = true
            annotationOverlayView.isHidden = true
            CATransaction.commit()
            return
        }

        let shade = CGMutablePath()
        shade.addRect(bounds)
        let activeCutout: NSRect?
        if isQuickTranslating {
            activeCutout = selection
        } else {
            let hovered = (start == nil && (mode == .interactiveArea || isDelayedMode))
                ? CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds)
                : nil
            activeCutout = selection ?? hovered
        }
        if let active = activeCutout {
            shade.addRect(active)
        }
        dimMaskLayer.path = shade
        dimMaskLayer.fillColor = NSColor.black.withAlphaComponent(isAnnotating || isQuickTranslating ? 0.42 : 0.28).cgColor

        if isQuickTranslating, let selection {
            selectionBorderLayer.fillColor = nil
            selectionBorderLayer.path = CGPath(rect: selection, transform: nil)
            selectionBorderLayer.strokeColor = (quickTranslateResult == nil
                ? NSColor.controlAccentColor.withAlphaComponent(0.9)
                : NSColor.white.withAlphaComponent(0.55)).cgColor
            selectionBorderLayer.lineWidth = quickTranslateResult == nil ? 2 : 1
            handlesLayer.path = nil
            let showOverlay = quickTranslateResult != nil
            blurOverlayView.isHidden = true
            highlighterMultiplyView.isHidden = true
            highlighterScreenView.isHidden = true
            annotationOverlayView.isHidden = !showOverlay
            CATransaction.commit()
            if showOverlay && redrawAnnotations {
                annotationOverlayView.needsDisplay = true
            }
            return
        }

        if isAnnotating, let selection, let editor {
            selectionBorderLayer.fillColor = nil
            selectionBorderLayer.path = CGPath(rect: selection, transform: nil)
            selectionBorderLayer.strokeColor = (editor.isIntelligenceActive ? NSColor.controlAccentColor.withAlphaComponent(0.9) : NSColor.white.withAlphaComponent(0.9)).cgColor
            selectionBorderLayer.lineWidth = editor.isIntelligenceActive ? 2 : 1.5

            if canAdjustSelection {
                let hp = CGMutablePath()
                for (_, c) in selectionHandlePoints(for: selection) {
                    hp.addEllipse(in: CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7))
                }
                handlesLayer.path = hp
            } else {
                handlesLayer.path = nil
            }
            let showOverlay = isDragNone
            blurOverlayView.isHidden = !showOverlay
            highlighterMultiplyView.isHidden = !showOverlay
            highlighterScreenView.isHidden = !showOverlay
            annotationOverlayView.isHidden = !showOverlay
            CATransaction.commit()
            if showOverlay && redrawAnnotations {
                blurOverlayView.needsDisplay = true
                highlighterMultiplyView.needsDisplay = true
                highlighterScreenView.needsDisplay = true
                annotationOverlayView.needsDisplay = true
            }
            return
        }

        blurOverlayView.isHidden = true
        highlighterMultiplyView.isHidden = true
        highlighterScreenView.isHidden = true
        annotationOverlayView.isHidden = true
        handlesLayer.path = nil
        selectionBorderLayer.fillColor = nil
        if let selection {
            selectionBorderLayer.path = CGPath(rect: selection, transform: nil)
            selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor
            selectionBorderLayer.lineWidth = 2
        } else if (mode == .interactiveArea || isDelayedMode),
                  start == nil,
                  let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds) {
            selectionBorderLayer.path = CGPath(rect: h, transform: nil)
            selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor
            selectionBorderLayer.lineWidth = 2.5
        } else {
            selectionBorderLayer.path = nil
        }
        CATransaction.commit()
    }

    private func drawInlineBlurAndSpotlight() {
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: selection).addClip()
        AnnotationRenderer.drawVectorOverlay(
            document: editor.document,
            in: selection,
            zoom: 1.0,
            selectedID: nil,
            hiddenID: textSession.activeAnnotationID,
            layers: [.blurs, .spotlights]
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawInlineHighlighters(layers: RenderLayerMask) {
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: selection).addClip()
        AnnotationRenderer.drawVectorOverlay(
            document: editor.document,
            in: selection,
            zoom: 1.0,
            selectedID: nil,
            hiddenID: textSession.activeAnnotationID,
            layers: layers,
            rawHighlighterFill: true
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawInlineAnnotations() {
        if isQuickTranslating, let selection, let result = quickTranslateResult, !result.blocks.isEmpty {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: selection).addClip()
            TranslationOverlayRenderer.draw(
                blocks: result.blocks,
                in: selection,
                hoveredID: nil
            )
            NSGraphicsContext.restoreGraphicsState()
            return
        }
        guard isAnnotating, isDragNone, let selection, let editor else { return }
        NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: selection).addClip()
        AnnotationRenderer.drawVectorOverlay(
            document: editor.document,
            in: selection,
            zoom: 1.0,
            selectedID: nil,
            hiddenID: textSession.activeAnnotationID,
            layers: [.foreground]
        )
        if editor.isTranslationActive && !editor.translationStore.showingOriginal && !editor.translationStore.blocks.isEmpty {
            TranslationOverlayRenderer.draw(blocks: editor.translationStore.blocks, in: selection, hoveredID: hoveredTranslationBlockID)
        } else if !textSession.isActive && !editor.isIntelligenceActive {
            interactionEngine.drawHandles(for: editor)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseExited(with event: NSEvent) {
        if !isAnnotating && !isQuickTranslating { loupeHost?.isHidden = true }
        if hoveredAnnotationHandleCursor != nil {
            hoveredAnnotationHandleCursor = nil
            window?.invalidateCursorRects(for: self)
        }
    }

    override func mouseMoved(with event: NSEvent) { handleHover(event) }
    override func mouseEntered(with event: NSEvent) { handleHover(event) }
    private func handleHover(_ event: NSEvent) {
        if isQuickTranslating {
            loupeHost?.isHidden = true
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        if isAnnotating {
            if let editor, let selection, editor.isTranslationActive, !editor.translationStore.showingOriginal, !editor.translationStore.blocks.isEmpty {
                let res = TranslationHoverHelper.updateHover(
                    at: local,
                    blocks: editor.translationStore.blocks,
                    imageRect: selection,
                    in: self,
                    inspector: translationInspector,
                    level: CapturePanel.inspectorLevel,
                    currentHoveredID: hoveredTranslationBlockID
                )
                if res.changed {
                    hoveredTranslationBlockID = res.hoveredID
                    invalidateAnnotationOverlay()
                }
                return
            }
            translationInspector.hide()
            if hoveredTranslationBlockID != nil { hoveredTranslationBlockID = nil; window?.invalidateCursorRects(for: self); invalidateAnnotationOverlay() }
            guard canAdjustSelection, let selection else {
                if hoveredHandle != nil || isInsideSelection { hoveredHandle = nil; isInsideSelection = false; window?.invalidateCursorRects(for: self) }
                let handleCursor: NSCursor? = if let editor, !textSession.isActive, !editor.isLiveTextActive, !editor.isTranslationActive {
                    editor.selectedAnnotation.flatMap { interactionEngine.cursorForSelectedHandle(at: local, for: $0) }
                } else {
                    nil
                }
                if handleCursor !== hoveredAnnotationHandleCursor {
                    hoveredAnnotationHandleCursor = handleCursor
                    window?.invalidateCursorRects(for: self)
                }
                return
            }
            if hoveredAnnotationHandleCursor != nil {
                hoveredAnnotationHandleCursor = nil
                window?.invalidateCursorRects(for: self)
            }
            let h = selectionHandlePoints(for: selection).first { hypot(local.x - $0.1.x, local.y - $0.1.y) <= 8.0 }?.0
            let inside = h == nil && selection.contains(local)
            if h != hoveredHandle || inside != isInsideSelection { hoveredHandle = h; isInsideSelection = inside; window?.invalidateCursorRects(for: self) }
            return
        }
        cursorPoint = local; onHoverSelecting?(); updateLoupeOverlay(); syncSelectionLayers()
    }

    override func rightMouseDown(with event: NSEvent) {
        if isQuickTranslating {
            onFinishQuickTranslate?(.dismissed)
            return
        }
        if isAnnotating {
            if textSession.isActive {
                textSession.cancel()
                return
            }
            let local = convert(event.locationInWindow, from: nil)
            if let selection, !selection.contains(local) {
                onCancel?()
            }
            return
        }
        onCancel?()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKeyAndOrderFront(nil)
        if mode == .window { onWindowSelect?(); return }
        if isQuickTranslating {
            let local = convert(event.locationInWindow, from: nil)
            if let pillFrame = quickTranslatePillHost?.frame, pillFrame.contains(local) {
                return
            }
            if let selection, !selection.contains(local) {
                onFinishQuickTranslate?(.dismissed)
            }
            return
        }
        if isAnnotating { handleAnnotatingMouseDown(event); return }
        start = convert(event.locationInWindow, from: nil); cursorPoint = start; selection = nil; updateLoupeOverlay(); syncSelectionLayers()
    }

    override func mouseDragged(with event: NSEvent) {
        guard mode != .window, !isQuickTranslating else { return }
        if isAnnotating { handleAnnotatingMouseDragged(event); return }
        guard let start else { return }
        let cur = convert(event.locationInWindow, from: nil); cursorPoint = cur
        var w = abs(cur.x - start.x), h = abs(cur.y - start.y)
        if event.modifierFlags.contains(.shift) { w = max(w, h); h = w }
        let rawRect = NSRect(
            x: cur.x >= start.x ? start.x : start.x - w,
            y: cur.y >= start.y ? start.y : start.y - h,
            width: w,
            height: h
        )
        if let raw = CaptureSessionController.validIntersection(rawRect, with: bounds) {
            selection = SelectionRectGeometry.snapToPixels(raw, scale: CGFloat(snapshotScale), in: bounds)
        } else {
            selection = nil
        }
        updateLoupeOverlay()
        syncSelectionLayers()
    }

    override func mouseUp(with event: NSEvent) {
        guard mode != .window, !isQuickTranslating else { return }
        if isAnnotating { handleAnnotatingMouseUp(); return }
        if let selection, selection.width >= 4, selection.height >= 4 {
            let snapped = SelectionRectGeometry.snapToPixels(selection, scale: CGFloat(snapshotScale), in: bounds)
            self.selection = snapped
            if mode == .interactiveArea {
                onEnterInlineEdit?(snapped)
            } else if mode == .quickTranslate {
                onBeginQuickTranslate?(snapped)
            } else {
                onQuickFinish?(snapped)
            }
            return
        }
        if (mode == .interactiveArea || isDelayedMode),
           let h = CaptureSessionController.validIntersection(hoveredWindowRect, with: bounds),
           h.width >= 8,
           h.height >= 8 {
            let snapped = SelectionRectGeometry.snapToPixels(h, scale: CGFloat(snapshotScale), in: bounds)
            selection = snapped
            if mode == .interactiveArea { onEnterInlineEdit?(snapped) } else { onQuickFinish?(snapped) }
            return
        }
        start = nil; selection = nil; syncSelectionLayers()
    }

    func beginQuickTranslate(captured: CapturedImage, rect: NSRect) {
        isQuickTranslating = true
        quickTranslateCaptured = captured
        selection = rect
        loupeHost?.isHidden = true
        quickTranslatePillModel.copiedTarget = nil
        quickTranslatePillModel.phase = .translating
        layoutQuickTranslatePill(for: rect)
        syncSelectionLayers(redrawAnnotations: false)
    }

    func applyQuickTranslateResult(_ result: QuickTranslateOverlayResult) {
        quickTranslateResult = result
        quickTranslatePillModel.copiedTarget = nil
        quickTranslatePillModel.phase = .ready
        if let selection {
            layoutQuickTranslatePill(for: selection)
        }
        syncSelectionLayers(redrawAnnotations: true)
    }

    func handleQuickTranslateKeyDown(event: NSEvent) -> Bool {
        guard isQuickTranslating, quickTranslatePillModel.phase == .ready else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command),
           let chars = event.charactersIgnoringModifiers?.lowercased(),
           chars == "c" {
            if mods.contains(.shift) {
                if !isCopyingQuickTranslateImage {
                    triggerQuickTranslateCopyImage()
                }
            } else {
                triggerQuickTranslateCopy()
            }
            return true
        }
        return false
    }

    private func scheduleQuickTranslateCopiedReset(target: QuickTranslatePillModel.CopiedTarget) {
        quickTranslatePillModel.copiedTarget = target
        quickTranslateCopyFeedbackTask?.cancel()
        quickTranslateCopyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            if self.quickTranslatePillModel.copiedTarget == target {
                self.quickTranslatePillModel.copiedTarget = nil
            }
        }
    }

    private func triggerQuickTranslateCopy() {
        guard let text = quickTranslateResult?.translatedText, !text.isEmpty else { return }
        if let onCopyQuickTranslateText {
            onCopyQuickTranslateText(text)
        } else {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        scheduleQuickTranslateCopiedReset(target: .text)
    }

    private func triggerQuickTranslateCopyImage() {
        guard !isCopyingQuickTranslateImage,
              let captured = quickTranslateCaptured,
              let result = quickTranslateResult,
              !result.blocks.isEmpty else { return }
        isCopyingQuickTranslateImage = true
        let composited: CGImage
        do {
            composited = try TranslationOverlayRenderer.renderCompositeImage(
                base: captured.sdrImage,
                blocks: result.blocks,
                imageInset: 0,
                scale: captured.scale
            )
        } catch {
            isCopyingQuickTranslateImage = false
            onCopyQuickTranslateError?(error.localizedDescription)
            return
        }
        quickTranslateCopyImageTask?.cancel()
        quickTranslateCopyImageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isCopyingQuickTranslateImage = false }
            do {
                if let onCopyQuickTranslateImage = self.onCopyQuickTranslateImage {
                    try await onCopyQuickTranslateImage(composited, captured.scale)
                } else {
                    let payload = try await ImageOutputService.encodePasteboardPayload(image: composited, scale: captured.scale)
                    try ImageOutputService.writeToPasteboard(payload: payload)
                }
                guard !Task.isCancelled else { return }
                self.scheduleQuickTranslateCopiedReset(target: .image)
            } catch is CancellationError {
                return
            } catch {
                self.onCopyQuickTranslateError?(error.localizedDescription)
            }
        }
    }

    private func layoutQuickTranslatePill(for rect: NSRect) {
        let host: NSHostingView<QuickTranslateStatusPillView>
        if let existing = quickTranslatePillHost {
            host = existing
        } else {
            let view = QuickTranslateStatusPillView(
                model: quickTranslatePillModel,
                onCopyText: { [weak self] in self?.triggerQuickTranslateCopy() },
                onCopyImage: { [weak self] in self?.triggerQuickTranslateCopyImage() }
            )
            let created = NSHostingView(rootView: view)
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(created)
            quickTranslatePillHost = created
            host = created
        }
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let w = max(76, fit.width)
        let h = max(34, fit.height)
        let x = max(12, min(bounds.width - w - 12, rect.midX - w / 2))
        var y = rect.minY - h - 10
        if y < 12 {
            y = rect.maxY + 10
            if y + h > bounds.height - 12 {
                y = max(12, rect.minY + 12)
            }
        }
        host.frame = NSRect(x: x, y: y, width: w, height: h)
        host.isHidden = false
    }

    func nudgeSelection(dx: CGFloat, dy: CGFloat) -> Bool {
        guard !isAnnotating, !isQuickTranslating, let rect = selection else { return false }
        selection = SelectionRectGeometry.move(rect, delta: CGPoint(x: dx, y: dy), in: bounds); syncSelectionLayers(); return true
    }

    func sampleColorAtCursor() -> SampledPixelColor? {
        guard let pt = cursorPoint ?? (window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }) else { return nil }
        return PixelColorSampler.sample(
            from: snapshotImage,
            pixelX: Int((pt.x * snapshotScale).rounded(.down)),
            pixelY: Int(((snapshotCGFrame.height - pt.y) * snapshotScale).rounded(.down))
        )
    }

    func beginInlineAnnotation(captured: CapturedImage, rect: NSRect) {
        isAnnotating = true; capturedResult = captured; selection = rect
        loupeHost?.isHidden = true
        let store = EditorStore(
            document: AnnotationDocument(image: captured.image, scale: captured.scale),
            sdrReferenceImage: captured.sdrReferenceImage,
            hdrMetadata: captured.hdrMetadata
        )
        store.zoom = 1.0
        store.onCommitInlineText = { [weak self] in
            self?.textSession.commit()
        }
        store.onCancelInlineText = { [weak self] in
            self?.textSession.cancel()
        }
        store.onUndoInlineText = { [weak self] in
            self?.textSession.undoTyping() ?? false
        }
        editor = store
        let toolbar = InlineSelectionToolbar(
            editor: store, model: toolbarModel,
            onPin: { [weak self] in
                self?.finishInline { img, ed in
                    let screenRect: NSRect
                    if let rect = self?.selection, let scr = self?.window?.screen ?? NSScreen.main {
                        screenRect = NSRect(x: scr.frame.origin.x + rect.origin.x, y: scr.frame.origin.y + rect.origin.y, width: rect.width, height: rect.height)
                    } else {
                        screenRect = .zero
                    }
                    return .pin(img, ed, screenRect)
                }
            }, onSave: { [weak self] in self?.finishInline { .save($0, $1) } },
            onOpenDeepEditor: { [weak self] in guard let self else { return }; self.finishInline { .deepEdit($0, $1) } },
            onCopyAndClose: { [weak self] in self?.finishInline { .copy($0, $1) } }, onCancel: { [weak self] in self?.textSession.cancel(); self?.onCancel?() },
            onStartScrolling: { [weak self] in
                guard let self, let rect = self.selection, let scr = self.window?.screen ?? NSScreen.main else { return }
                let local = ScreenRect(
                    x: rect.origin.x,
                    y: self.snapshotCGFrame.height - rect.origin.y - rect.height,
                    width: rect.width,
                    height: rect.height
                )
                let global = NSRect(x: scr.frame.origin.x + rect.origin.x, y: scr.frame.origin.y + rect.origin.y, width: rect.width, height: rect.height)
                self.onCompleteOutcome?(.startScrolling(ScrollingCaptureTarget(displayID: self.snapshotDisplayID, localCGRect: local, screenRect: global, scale: self.snapshotScale)))
            }
        )
        let host = NSHostingView(rootView: toolbar); host.wantsLayer = true; host.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(host); toolbarHost = host; layoutToolbar(for: rect, recomputeSize: true); window?.invalidateCursorRects(for: self); invalidateAnnotationOverlay()

        cancellables.removeAll()
        store.$renderRevision.sink { [weak self] _ in
            self?.textSession.syncLifecycle(); self?.syncLiveTextOverlay(); self?.invalidateAnnotationOverlay()
        }.store(in: &cancellables)
        Publishers.Merge4(store.$tool.map { _ in () }, store.$selectedID.map { _ in () }, store.$isLiveTextActive.map { _ in () }, store.$isTranslationActive.map { _ in () })
            .sink { [weak self] in
                guard let self else { return }
                if self.editor?.isTranslationActive != true { self.hoveredTranslationBlockID = nil }
                self.textSession.syncLifecycle()
                self.syncLiveTextOverlay()
                self.window?.invalidateCursorRects(for: self)
                self.invalidateAnnotationOverlay()
                if let sel = self.selection {
                    DispatchQueue.main.async { [weak self] in
                        self?.layoutToolbar(for: sel, recomputeSize: true)
                    }
                }
            }.store(in: &cancellables)
        Publishers.Merge(
            store.$isEditingInlineText.removeDuplicates().map { _ in () },
            store.$isEditingHexField.removeDuplicates().map { _ in () }
        )
        .sink { [weak self] in
            self?.onTextInputFocusChanged?()
        }
        .store(in: &cancellables)
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        editor?.liveTextSelectedText = overlayView.selectedText
    }

    func cancelInlineTextOrHexForEscape() -> Bool {
        if isEditingHexField {
            editor?.isEditingHexField = false
            window?.makeFirstResponder(self)
            textSession.syncLifecycle()
            return true
        }
        if textSession.isActive {
            textSession.cancel()
            return true
        }
        return false
    }

    func exitIntelligenceModeIfActive() -> Bool {
        guard let editor, editor.isIntelligenceActive || editor.isTranslationActive else { return false }
        translationInspector.hide()
        editor.setTranslationActive(false)
        editor.setIntelligenceActive(false)
        syncLiveTextOverlay()
        window?.invalidateCursorRects(for: self)
        invalidateAnnotationOverlay()
        return true
    }

    private func syncLiveTextOverlay() {
        guard let editor, let selection else { return }
        if !editor.isLiveTextActive && !editor.liveTextSelectedText.isEmpty {
            editor.liveTextSelectedText = ""
        }
        liveTextController.sync(in: self, below: toolbarHost, frame: selection, active: editor.isLiveTextActive, image: editor.intelligenceImage, delegate: self) { [weak self] analyzing in
            self?.toolbarModel.isAnalyzingLiveText = analyzing
        }
    }

    private func finishInline(_ make: (CapturedImage, EditorStore) -> InteractiveCaptureOutcome) {
        guard let captured = capturedResult, let editor else { return }; textSession.commit(); onCompleteOutcome?(make(captured, editor))
    }
    func setEditorForTesting(_ editor: EditorStore) {
        self.editor = editor
    }

    func teardownInlineAnnotation(preserveTranslation: Bool = false) {
        cancellables.removeAll()
        liveTextController.tearDown()
        translationInspector.close()
        if !preserveTranslation {
            editor?.translationStore.reset()
        }
        textSession.close()
        interactionEngine.reset(clearFreehandMemory: true)
        editor?.resetInteractiveDrag()
        editor?.onCommitInlineText = nil
        editor?.onCancelInlineText = nil
        editor?.onUndoInlineText = nil
        toolbarHost?.removeFromSuperview()
        toolbarHost = nil
        sizeBadgeHost?.removeFromSuperview()
        sizeBadgeHost = nil
        editor = nil
        capturedResult = nil
    }
    func teardownForDealloc() {
        teardownInlineAnnotation(preserveTranslation: false)
        quickTranslateCaptured = nil
        quickTranslateResult = nil
        quickTranslateCopyFeedbackTask?.cancel()
        quickTranslateCopyFeedbackTask = nil
        quickTranslateCopyImageTask?.cancel()
        quickTranslateCopyImageTask = nil
        isCopyingQuickTranslateImage = false
        quickTranslatePillHost?.removeFromSuperview()
        quickTranslatePillHost = nil
        snapshotLayerView.layer?.contents = nil
        loupeModel.patchImage = nil
        loupeHost?.removeFromSuperview()
        loupeHost = nil
        delayedHintHost?.removeFromSuperview()
        delayedHintHost = nil
        editor = nil
        capturedResult = nil
    }

    func handleKeyboardShortcut(event: NSEvent) -> Bool {
        if textSession.isActive || isEditingHexField { return false }
        guard let editor, let capturedResult else { return false }
        if event.keyCode == 36 || event.keyCode == 76 { onCompleteOutcome?(.copy(capturedResult, editor)); return true }
        let baseMods = event.modifierFlags.intersection([.command, .control, .option])
        if let chars = event.charactersIgnoringModifiers?.lowercased() {
            if baseMods == .command, chars == "c" {
                guard !editor.shouldYieldCopyShortcut else {
                    return false
                }
                finishInline { .copy($0, $1) }
                return true
            }
            if event.modifierFlags.contains(.command) {
                if chars == "z" {
                    if event.modifierFlags.contains(.shift) {
                        editor.redo()
                    } else {
                        editor.undo()
                    }
                    invalidateAnnotationOverlay()
                    return true
                }
                if chars == "d" {
                    _ = editor.duplicateSelectedAnnotation()
                    invalidateAnnotationOverlay()
                    return true
                }
                if chars == "s" {
                    onCompleteOutcome?(.save(capturedResult, editor))
                    return true
                }
            }
        }
        if event.keyCode == 51 || event.keyCode == 117 { editor.deleteSelected(); invalidateAnnotationOverlay(); return true }
        if editor.selectedID != nil,
           let delta = CanvasNudgeKeyHelper.nudgeDelta(for: event.keyCode, shift: event.modifierFlags.contains(.shift)) {
            editor.nudgeSelectedAnnotation(dx: delta.0, dy: delta.1)
            invalidateAnnotationOverlay()
            return true
        }
        if canAdjustSelection, let selection {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta: CGPoint? = switch event.keyCode { case 123, 0: CGPoint(x: -step, y: 0); case 124, 2: CGPoint(x: step, y: 0); case 125, 1: CGPoint(x: 0, y: -step); case 126, 13: CGPoint(x: 0, y: step); default: nil }
            if let delta {
                let moved = SelectionRectGeometry.snapToPixels(
                    SelectionRectGeometry.move(selection, delta: delta, in: bounds),
                    scale: CGFloat(snapshotScale),
                    in: bounds
                )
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
            cachedToolbarSize = NSSize(width: max(480, f.width), height: max(56, f.height))
        }
        let w = cachedToolbarSize.width, h = cachedToolbarSize.height
        let x = max(12, min(bounds.width - w - 12, rect.midX - w / 2))
        var y = rect.minY - h - 10; if y < 12 { y = rect.maxY + 10; if y + h > bounds.height - 12 { y = max(12, rect.minY + 12) } }
        toolbarHost.frame = NSRect(x: x, y: y, width: w, height: h)
    }

    private func handleAnnotatingMouseDown(_ event: NSEvent) {
        if textSession.isActive { textSession.commit() }
        guard let selection, let editor, let capturedResult else { return }
        if editor.isLiveTextActive { return }
        let local = convert(event.locationInWindow, from: nil)
        if TranslationHoverHelper.handleClickCopy(at: local, store: editor, imageRect: selection) {
            return
        }
        if canAdjustSelection {
            if let h = selectionHandlePoints(for: selection).first(where: { hypot(local.x - $0.1.x, local.y - $0.1.y) <= 8.0 })?.0 {
                dragMode = .resize(h, local, selection)
                toolbarHost?.isHidden = true
                return
            }
            if selection.contains(local) {
                if event.clickCount == 2 {
                    onCompleteOutcome?(.copy(capturedResult, editor))
                    return
                }
                dragMode = .move(local, selection)
                toolbarHost?.isHidden = true
                return
            }
        }
        guard selection.contains(local) else { return }
        let pt = docPoint(local, in: selection, docSize: editor.document.canvasSize)
        if event.clickCount == 2 {
            if let textAnn = editor.document.hitTestAnnotation(at: pt, matching: .text) { editor.selectAnnotation(id: textAnn.id); textSession.begin(textAnn, isDraft: false); return }
            if interactionEngine.handleDoubleClick(at: pt, in: editor) { invalidateAnnotationOverlay(); return }
            if editor.tool == .select { onCompleteOutcome?(.copy(capturedResult, editor)); return }
        }
        interactionEngine.begin(at: pt, in: editor, optionClone: event.modifierFlags.contains(.option)) { [weak self] in self?.textSession.begin($0, isDraft: true) }
        layoutToolbar(for: selection, recomputeSize: true); invalidateAnnotationOverlay()
    }

    private func handleAnnotatingMouseDragged(_ event: NSEvent) {
        guard let selection, let editor, !editor.isIntelligenceActive else { return }
        let local = convert(event.locationInWindow, from: nil)
        switch dragMode {
        case .move(let sm, let sr):
            let moved = SelectionRectGeometry.move(sr, delta: CGPoint(x: local.x - sm.x, y: local.y - sm.y), in: bounds)
            let next = SelectionRectGeometry.snapToPixels(moved, scale: CGFloat(snapshotScale), in: bounds)
            self.selection = next
            updateSizeBadgeOverlay(for: next)
            syncSelectionLayers(redrawAnnotations: false)
            return
        case .resize(let h, let sm, let sr):
            let resized = SelectionRectGeometry.resize(sr, handle: h, delta: CGPoint(x: local.x - sm.x, y: local.y - sm.y), in: bounds)
            let next = SelectionRectGeometry.snapToPixels(resized, scale: CGFloat(snapshotScale), in: bounds)
            self.selection = next
            updateSizeBadgeOverlay(for: next)
            syncSelectionLayers(redrawAnnotations: false)
            return
        case .none: break
        }
        interactionEngine.update(
            to: docPoint(local, in: selection, docSize: editor.document.canvasSize),
            square: event.modifierFlags.contains(.shift),
            fromCenter: event.modifierFlags.contains(.option),
            bypassSnap: event.modifierFlags.contains(.command),
            in: editor
        )
        invalidateAnnotationOverlay()
    }

    private func handleAnnotatingMouseUp() {
        guard let editor, let selection, !editor.isIntelligenceActive else { return }
        if case .none = dragMode { interactionEngine.finish(in: editor, isInlineTextActive: textSession.isActive); layoutToolbar(for: selection, recomputeSize: true); invalidateAnnotationOverlay(); return }
        dragMode = .none
        updateSizeBadgeOverlay(for: nil)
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
        editor.replaceBaseImage(
            recropped.image,
            scale: recropped.scale,
            sdrReferenceImage: recropped.sdrReferenceImage,
            hdrMetadata: recropped.hdrMetadata
        )
    }

    private func selectionHandlePoints(for r: NSRect) -> [(SelectionEdgeHandle, NSPoint)] {
        [(.topLeft, .init(x: r.minX, y: r.maxY)), (.top, .init(x: r.midX, y: r.maxY)), (.topRight, .init(x: r.maxX, y: r.maxY)), (.right, .init(x: r.maxX, y: r.midY)),
         (.bottomRight, .init(x: r.maxX, y: r.minY)), (.bottom, .init(x: r.midX, y: r.minY)), (.bottomLeft, .init(x: r.minX, y: r.minY)), (.left, .init(x: r.minX, y: r.midY))]
    }

    private func updateSizeBadgeOverlay(for rect: NSRect?) {
        guard isAnnotating, let rect, !isDragNone else {
            sizeBadgeHost?.isHidden = true
            return
        }
        let nextLabel = "\(Int((rect.width * snapshotScale).rounded())) × \(Int((rect.height * snapshotScale).rounded())) px"
        let host: PassthroughSizeBadgeHost
        if let existing = sizeBadgeHost {
            host = existing
        } else {
            let created = PassthroughSizeBadgeHost(rootView: SelectionSizeBadgeGlassView(model: sizeBadgeModel))
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(created)
            sizeBadgeHost = created
            host = created
        }
        if nextLabel != lastSizeBadgeLabel || cachedSizeBadgeSize == .zero {
            lastSizeBadgeLabel = nextLabel
            sizeBadgeModel.label = nextLabel
            host.layoutSubtreeIfNeeded()
            let fit = host.fittingSize
            cachedSizeBadgeSize = NSSize(width: max(72, fit.width), height: max(24, fit.height))
        }
        let bw = cachedSizeBadgeSize.width, bh = cachedSizeBadgeSize.height
        var y = rect.maxY + 6
        if y + bh > bounds.height - 6 { y = max(6, rect.maxY - bh - 6) }
        let x = max(6, min(bounds.width - bw - 6, rect.minX))
        host.frame = NSRect(x: x, y: y, width: bw, height: bh)
        host.isHidden = false
    }

    internal var snapshotLayerDynamicRangeForTesting: CALayer.DynamicRange? {
        snapshotLayerView.layer?.preferredDynamicRange
    }
    internal var snapshotLayerHeadroomForTesting: CGFloat? {
        snapshotLayerView.layer?.contentsHeadroom
    }

    private func updateLoupeOverlay() {
        guard CaptureSessionController.shouldShowLoupe(
            isAnnotating: isAnnotating,
            isQuickTranslating: isQuickTranslating,
            isWindowMode: mode == .window
        ), let point = cursorPoint,
              window?.frame.contains(NSEvent.mouseLocation) == true else {
            loupeHost?.isHidden = true
            return
        }
        let sampled = sampleColorAtCursor() ?? SampledPixelColor(red: 0, green: 0, blue: 0)
        let isDragging = selection != nil
        let label = selection.map { "\(Int(($0.width * snapshotScale).rounded())) × \(Int(($0.height * snapshotScale).rounded())) px" }
            ?? (useRGBFormat ? sampled.rgbString : sampled.hexString)
        let px = Int((point.x * snapshotScale).rounded(.down))
        let py = Int(((snapshotCGFrame.height - point.y) * snapshotScale).rounded(.down))
        var patchImage: CGImage?
        let loupeSource = snapshot?.sdrImage ?? snapshotImage
        if let loupe = SelectionRectGeometry.loupeSample(pixelX: px, pixelY: py, imageWidth: loupeSource.width, imageHeight: loupeSource.height, radius: 5) {
            patchImage = loupeSource.cropping(to: CGRect(x: loupe.cropX, y: loupe.cropY, width: loupe.sampleWidth, height: loupe.sampleHeight))
        }

        loupeModel.patchImage = patchImage
        loupeModel.swatchColor = Color(.sRGB, red: Double(sampled.red) / 255, green: Double(sampled.green) / 255, blue: Double(sampled.blue) / 255, opacity: 1)
        loupeModel.label = label
        loupeModel.showHint = !isDragging

        let host: PassthroughLoupeHost
        if let existing = loupeHost {
            host = existing
        } else {
            let created = PassthroughLoupeHost(rootView: LoupeGlassCardView(model: loupeModel))
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            addSubview(created)
            loupeHost = created
            host = created
        }
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let cardW = max(132, fit.width), cardH = max(140, fit.height)
        var ox = point.x + 18, oy = point.y - cardH - 18
        if ox + cardW > bounds.width - 8 { ox = point.x - cardW - 18 }
        if oy < 8 { oy = point.y + 18 }
        host.frame = NSRect(x: ox, y: oy, width: cardW, height: cardH)
        host.isHidden = false
    }

    private func docPoint(_ pt: NSPoint, in selection: NSRect, docSize: CGSize) -> CGPoint {
        CGPoint(x: max(0, min(docSize.width, pt.x - selection.minX)), y: max(0, min(docSize.height, selection.maxY - pt.y)))
    }

    func showDelayedModeHint(seconds: Int) {
        delayedHintHost?.removeFromSuperview()
        let host = PassthroughDelayedBadgeHost(rootView: DelayedModeBadgeView(seconds: seconds))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(host)
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let w = max(130, fit.width)
        let h = max(28, fit.height)
        let x = max(12, (bounds.width - w) / 2)
        let y = max(12, bounds.height - h - 48)
        host.frame = NSRect(x: x, y: y, width: w, height: h)
        delayedHintHost = host
    }
}

