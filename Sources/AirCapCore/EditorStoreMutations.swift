import AnnotationEditorKit
import Combine
import CoreFoundationKit
import CoreGraphics
import ImageProcessingKit
import OutputAndCloudKit
import SwiftUI

private func editorMutatePayload(_ annotation: inout Annotation, _ mutation: (inout AnnotationPayload) -> Void) {
    var payload = annotation.payload
    mutation(&payload)
    annotation.payload = payload
}

@MainActor
extension EditorStore {
    public func addAnnotation(_ annotation: Annotation) { commit { document.annotations.append(annotation); inspectorState.selectedID = annotation.id } }

    @discardableResult
    public func addCounter(at point: CGPoint) -> Annotation {
        let rawNumber = (selectedAnnotation?.kind == .counter) ? pendingNextCounterValue : inspectorState.nextCounterValue
        let number = min(99, max(1, rawNumber))
        let r = max(12.0, inspectorState.counterDiameter / 2.0)
        let ann = Annotation(kind: .counter, start: CGPoint(x: point.x - r, y: point.y - r), end: CGPoint(x: point.x + r, y: point.y + r), color: rgbaColor(), counterNumber: number)
        let hadSelection = inspectorState.selectedID != nil
        commit {
            document.annotations.append(ann)
            inspectorState.selectedID = nil
        }
        let next = min(99, number + 1)
        pendingNextCounterValue = next
        if hadSelection {
            clearSelectionAndRestorePresets(forceRestore: true)
        } else {
            inspectorState.nextCounterValue = next
        }
        return ann
    }

    public func applyLiveCounterDiameter() {
        let clamped = max(24.0, min(64.0, inspectorState.counterDiameter)); inspectorState.counterDiameter = clamped
        guard let selectedID = inspectorState.selectedID, let i = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .counter }) else { return }
        let b = document.annotations[i].bounds, r = clamped / 2.0
        commit { document.annotations[i].start = CGPoint(x: b.midX - r, y: b.midY - r); document.annotations[i].end = CGPoint(x: b.midX + r, y: b.midY + r) }
    }

    public func updateSelectedCounterNumber(_ value: Int) {
        let clamped = min(99, max(1, value)); inspectorState.nextCounterValue = clamped
        guard let selectedID = inspectorState.selectedID, let i = document.annotations.firstIndex(where: { $0.id == selectedID && $0.kind == .counter }) else {
            pendingNextCounterValue = clamped
            return
        }
        if case .counter(let current, _) = document.annotations[i].payload, current == clamped { return }
        commit {
            editorMutatePayload(&document.annotations[i]) { payload in
                if case .counter(_, let diameter) = payload {
                    payload = .counter(number: clamped, customDiameter: diameter)
                }
            }
        }
    }

    func deleteSelected() {
        guard let selectedID = inspectorState.selectedID else { return }
        if let session = inlineEditSession, session.id == inspectorState.selectedID {
            if session.isDraft {
                cancelPendingInlineTextIfNeeded()
                discardDraftTextAnnotation(id: selectedID)
                return
            } else {
                cancelPendingInlineTextIfNeeded()
                cancelInlineTextEdit(id: selectedID)
            }
        } else if overlayState.isEditingInlineText {
            cancelPendingInlineTextIfNeeded()
        }
        let prevKind = selectedAnnotation?.kind
        let wasCounter = prevKind == .counter
        commit {
            document.removeAnnotationAndCompactCounters(id: selectedID)
            self.inspectorState.selectedID = nil
        }
        if wasCounter {
            let next = min(99, max(1, document.nextCounterNumber()))
            pendingNextCounterValue = next
        }
        clearSelectionAndRestorePresets(forceRestore: true)
    }

    func mutateSelectedStyle(matching predicate: (Annotation) -> Bool = { _ in true }, isEditing: Bool = false, _ mutation: (inout Annotation) -> Bool) {
        guard let selectedID = inspectorState.selectedID, let idx = document.annotations.firstIndex(where: { $0.id == selectedID && predicate($0) }) else { return }
        let isInlineSession = inlineEditSession?.id == inspectorState.selectedID
        if !isInlineSession && styleEditStart == nil {
            styleEditStart = document
        }
        if mutation(&document.annotations[idx]) {
            bumpRevision()
        }
        if isInlineSession {
            styleEditStart = nil
            return
        }
        if !isEditing, let start = styleEditStart {
            styleEditStart = nil
            if start.annotations != document.annotations {
                history.push(start)
                lastNudge = nil
            }
            bumpRevision()
        }
    }

    func mutateStyleIndices(_ indices: [Int], isEditing: Bool, _ mutation: (inout Annotation) -> Bool) {
        guard !indices.isEmpty else { return }
        if styleEditStart == nil { styleEditStart = document }
        var changed = false
        for i in indices where mutation(&document.annotations[i]) { changed = true }
        if changed { bumpRevision() }
        if !isEditing, let start = styleEditStart {
            styleEditStart = nil
            if start.annotations != document.annotations {
                history.push(start)
                lastNudge = nil
            }
            bumpRevision()
        }
    }

    public func applyLiveColor(isEditing: Bool = false) {
        let rgba = rgbaColor()
        if inspectorState.selectedID == nil {
            if inspectorState.tool == .highlighter {
                highlighterToolColor = inspectorState.color
            } else {
                standardToolColor = inspectorState.color
            }
        }
        mutateSelectedStyle(isEditing: isEditing) {
            guard $0.color != rgba else { return false }
            $0.color = rgba
            if case .text(let text, let size, let background, let boxWidth) = $0.payload, background != nil {
                editorMutatePayload(&$0) { payload in
                    payload = .text(text: text, size: size, background: rgba, boxWidth: boxWidth)
                }
            }
            return true
        }
    }
    func applyLiveLineWidth(isEditing: Bool) {
        let v = inspectorState.lineWidth
        if inspectorState.selectedID == nil {
            if inspectorState.tool == .highlighter {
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
        let filled = inspectorState.shapeFillEnabled
        guard selectedAnnotation?.kind.supportsFill == true else {
            pendingShapeFillEnabled = filled
            return
        }
        mutateSelectedStyle(matching: { $0.kind.supportsFill }) {
            let current = switch $0.payload {
            case .rectangle(let isFilled), .ellipse(let isFilled): isFilled
            default: false
            }
            guard current != filled else { return false }
            editorMutatePayload(&$0) { payload in
                switch payload {
                case .rectangle: payload = .rectangle(isFilled: filled)
                case .ellipse: payload = .ellipse(isFilled: filled)
                default: break
                }
            }
            return true
        }
    }

    public func applyLiveBlurStyle() {
        let style = inspectorState.blurStyle
        guard selectedAnnotation?.kind == .blur else {
            pendingBlurStyle = style
            return
        }
        mutateSelectedStyle(matching: { $0.kind == .blur }) {
            let current = if case .blur(let currentStyle, _) = $0.payload { currentStyle } else { BlurStyle.cleanMatte }
            guard current != style else { return false }
            editorMutatePayload(&$0) { payload in
                if case .blur(_, let nonce) = payload {
                    payload = .blur(style: style, redactionNonce: nonce)
                }
            }
            return true
        }
    }

    func applyLiveMagnification(isEditing: Bool = false) {
        let v = inspectorState.magnification
        mutateSelectedStyle(matching: { $0.kind == .magnifier }, isEditing: isEditing) {
            let current = if case .magnifier(let currentMagnification, _) = $0.payload { currentMagnification } else { 2.0 }
            guard current != v else { return false }
            editorMutatePayload(&$0) { payload in
                if case .magnifier(_, let shape) = payload {
                    payload = .magnifier(magnification: v, shape: shape)
                }
            }
            return true
        }
    }

    public func applyLiveMagnifierShape() {
        let shape = inspectorState.magnifierShape
        guard selectedAnnotation?.kind == .magnifier else {
            pendingMagnifierShape = shape
            return
        }
        mutateSelectedStyle(matching: { $0.kind == .magnifier }) {
            let current = if case .magnifier(_, let currentShape) = $0.payload { currentShape } else { EffectShape.roundedRect }
            guard current != shape else { return false }
            editorMutatePayload(&$0) { payload in
                if case .magnifier(let magnification, _) = payload {
                    payload = .magnifier(magnification: magnification, shape: shape)
                }
            }
            return true
        }
    }

    public func applyLiveSpotlightShape() {
        let shape = inspectorState.spotlightShape
        guard selectedAnnotation?.kind == .spotlight else {
            pendingSpotlightShape = shape
            return
        }
        mutateSelectedStyle(matching: { $0.kind == .spotlight }) {
            let current = if case .spotlight(_, let currentShape) = $0.payload { currentShape } else { EffectShape.roundedRect }
            guard current != shape else { return false }
            editorMutatePayload(&$0) { payload in
                if case .spotlight(let opacity, _) = payload {
                    payload = .spotlight(dimOpacity: opacity, shape: shape)
                }
            }
            return true
        }
    }
    func applyLiveSpotlightOpacity(isEditing: Bool) {
        let indices = document.annotations.indices.filter { document.annotations[$0].kind == .spotlight }
        let v = inspectorState.spotlightDimOpacity
        mutateStyleIndices(indices, isEditing: isEditing) {
            let current = if case .spotlight(let opacity, _) = $0.payload { opacity } else { 0.55 }
            guard current != v else { return false }
            editorMutatePayload(&$0) { payload in
                if case .spotlight(_, let shape) = payload {
                    payload = .spotlight(dimOpacity: v, shape: shape)
                }
            }
            return true
        }
    }
    public func applyLiveTextBackground() {
        if inspectorState.selectedID == nil {
            pendingTextBackgroundEnabled = inspectorState.textBackgroundEnabled
        }
        let bg = defaultTextBackground()
        mutateSelectedStyle(matching: { $0.kind == .text }) {
            let current: RGBAColor? = if case .text(_, _, let background, _) = $0.payload { background } else { nil }
            guard current != bg else { return false }
            editorMutatePayload(&$0) { payload in
                if case .text(let text, let size, _, let boxWidth) = payload {
                    payload = .text(text: text, size: size, background: bg, boxWidth: boxWidth)
                }
            }
            return true
        }
    }

    public func applyLiveTextSize() {
        let clamped = min(144, max(8, inspectorState.textSize))
        let editingInline = overlayState.isEditingInlineText
        if inspectorState.selectedID == nil {
            pendingTextSize = clamped
        }
        let canvasBounds = document.contentBounds
        mutateSelectedStyle(matching: { $0.kind == .text }) { ann in
            guard case .text(let currentText, let currentSize, _, _) = ann.payload,
                  abs(currentSize - clamped) > 0.01 else { return false }
            editorMutatePayload(&ann) { payload in
                if case .text(let text, _, let background, let boxWidth) = payload {
                    payload = .text(text: text, size: clamped, background: background, boxWidth: boxWidth)
                }
            }
            if !editingInline {
                let f = fittedClampedTextBounds(text: currentText, textSize: clamped, origin: ann.bounds.origin, canvasBounds: canvasBounds)
                ann.start = f.origin
                ann.end = CGPoint(x: f.maxX, y: f.maxY)
            }
            return true
        }
    }

    public func beginDraftTextAnnotation(at point: CGPoint) -> Annotation {
        let startDoc = document
        let f = fittedClampedTextBounds(text: "", textSize: inspectorState.textSize, origin: point, canvasBounds: document.contentBounds)
        let ann = Annotation(
            kind: .text,
            start: f.origin,
            end: CGPoint(x: f.maxX, y: f.maxY),
            color: rgbaColor(),
            lineWidth: inspectorState.lineWidth,
            text: "",
            textSize: inspectorState.textSize,
            textBackground: defaultTextBackground()
        )
        inlineEditSession = (startDoc: startDoc, id: ann.id, isDraft: true)
        document.annotations.append(ann)
        inspectorState.selectedID = ann.id
        bumpRevision()
        return ann
    }

    func beginExistingTextEdit(id: UUID) {
        guard document.annotations.contains(where: { $0.id == id && $0.kind == .text }) else { return }
        if inlineEditSession?.id == id { return }
        inlineEditSession = (startDoc: document, id: id, isDraft: false)
    }

    func commitInlineTextEdit(id: UUID, text rawText: String) {
        let session = inlineEditSession?.id == id ? inlineEditSession : nil
        inlineEditSession = nil
        styleEditStart = nil
        let isDraft = session?.isDraft ?? false
        let isEmpty = rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isEmpty {
            if let session {
                if isDraft {
                    document = session.startDoc
                    clearSelectionAndRestorePresets(forceRestore: true)
                    bumpRevision()
                } else {
                    let startDoc = session.startDoc
                    document.annotations.removeAll { $0.id == id }
                    clearSelectionAndRestorePresets(forceRestore: true)
                    history.push(startDoc)
                    bumpRevision()
                }
            } else {
                commit {
                    document.annotations.removeAll { $0.id == id }
                    if inspectorState.selectedID == id {
                        inspectorState.selectedID = nil
                    }
                }
                clearSelectionAndRestorePresets(forceRestore: true)
            }
            return
        }

        guard let i = document.annotations.firstIndex(where: { $0.id == id && $0.kind == .text }) else { return }
        let cur = document.annotations[i]
        guard case .text(let currentText, let currentSize, _, _) = cur.payload else { return }
        let fitted = fittedClampedTextBounds(text: rawText, textSize: currentSize, origin: cur.bounds.origin, canvasBounds: document.contentBounds)
        if let session {
            if !isDraft,
               document.annotations == session.startDoc.annotations,
               currentText == rawText,
               abs(cur.bounds.width - fitted.width) <= 0.5,
               abs(cur.bounds.height - fitted.height) <= 0.5 {
                inspectorState.selectedID = id
                bumpRevision()
                return
            }
            editorMutatePayload(&document.annotations[i]) { payload in
                if case .text(_, let size, let background, let boxWidth) = payload {
                    payload = .text(text: rawText, size: size, background: background, boxWidth: boxWidth)
                }
            }
            document.annotations[i].start = fitted.origin
            document.annotations[i].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
            inspectorState.selectedID = id
            inspectorState.text = rawText
            if document.annotations != session.startDoc.annotations {
                history.push(session.startDoc)
                lastNudge = nil
            }
            bumpRevision()
        } else {
            if currentText == rawText,
               abs(cur.bounds.width - fitted.width) <= 0.5,
               abs(cur.bounds.height - fitted.height) <= 0.5 {
                inspectorState.selectedID = id
                bumpRevision()
                return
            }
            commit {
                editorMutatePayload(&self.document.annotations[i]) { payload in
                    if case .text(_, let size, let background, let boxWidth) = payload {
                        payload = .text(text: rawText, size: size, background: background, boxWidth: boxWidth)
                    }
                }
                self.document.annotations[i].start = fitted.origin
                self.document.annotations[i].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
                self.inspectorState.selectedID = id
                self.inspectorState.text = rawText
            }
        }
    }

    func cancelInlineTextEdit(id: UUID) {
        guard let session = inlineEditSession, session.id == id else { return }
        inlineEditSession = nil
        styleEditStart = nil
        document = session.startDoc
        if session.isDraft {
            clearSelectionAndRestorePresets(forceRestore: true)
        } else {
            selectAnnotation(id: id)
        }
        bumpRevision()
    }

    public func discardDraftTextAnnotation(id: UUID) {
        guard let session = inlineEditSession, session.id == id, session.isDraft else { return }
        cancelInlineTextEdit(id: id)
    }

    func fittedClampedTextBounds(text: String, textSize: Double, origin: CGPoint, canvasBounds: CGRect) -> CGRect {
        let bounds = canvasBounds
        let m = min(10.0, min(bounds.width, bounds.height) * 0.1)
        let maxOriginX = max(bounds.minX + m, bounds.maxX - 72)
        let maxOriginY = max(bounds.minY + m, bounds.maxY - max(32, textSize * 1.45) - m)
        let sx = min(max(bounds.minX + m, origin.x), maxOriginX)
        let sy = min(max(bounds.minY + m, origin.y), maxOriginY)
        var f = AnnotationRenderer.fittedTextBounds(text: text, textSize: textSize, origin: CGPoint(x: sx, y: sy), maxWidth: max(120, bounds.maxX - sx - m))
        if f.maxX > bounds.maxX - m { f.origin.x = max(bounds.minX + m, bounds.maxX - m - f.width) }
        if f.maxY > bounds.maxY - m { f.origin.y = max(bounds.minY + m, bounds.maxY - m - f.height) }
        f.size.width = min(f.width, max(40, bounds.maxX - f.minX))
        f.size.height = min(f.height, max(20, bounds.maxY - f.minY))
        return f
    }

    func defaultTextBackground() -> RGBAColor? { inspectorState.textBackgroundEnabled ? rgbaColor() : nil }

    public var canResetCrop: Bool { document.canResetCrop }

    public func rotate() { performGeometryMutation { try document.rotateClockwise() } }
    public func applyCrop() {
        guard let rect = inspectorState.pendingCrop else { return }
        performGeometryMutation {
            try document.crop(to: rect); inspectorState.tool = .select
            if let backdrop = document.backdrop { inspectorState.backdropPadding = backdrop.padding }
        }
    }
    public func resetCrop() {
        guard document.canResetCrop else { return }
        performGeometryMutation {
            document.resetCrop()
            if isTallImage, let cfg = document.backdrop {
                translateAll(dx: -cfg.padding, dy: -cfg.padding)
                document.backdrop = nil
                isBackdropPanelActive = false
            } else if let backdrop = document.backdrop {
                inspectorState.backdropPadding = backdrop.padding
            }
        }
    }

    func performGeometryMutation(_ work: () throws -> Void) {
        commitPendingInlineTextIfNeeded()
        deactivateModes()
        translationStore.reset()
        let hadSelection = inspectorState.selectedID != nil
        var didMutate = false
        commit {
            try work()
            inspectorState.pendingCrop = nil
            inspectorState.selectedID = nil
            didMutate = true
        }
        if didMutate {
            let next = min(99, max(1, document.nextCounterNumber()))
            pendingNextCounterValue = next
            if hadSelection {
                clearSelectionAndRestorePresets(forceRestore: true)
            } else {
                inspectorState.nextCounterValue = next
            }
            refreshHDRMetadataAfterBaseImageMutation()
            invalidateTextLineCache()
        }
        reapplyAutoFitIfNeeded()
    }


    public func duplicateSelectedAnnotation(offset: CGVector = CGVector(dx: 16, dy: 16)) -> Annotation? {
        commitPendingInlineTextIfNeeded()
        guard let sel = selectedAnnotation, !sel.isPositionLocked else {
            return nil
        }
        let nextNum: Int? = if case .counter = sel.payload { document.nextCounterNumber() } else { nil }
        var clone = sel.duplicated(counterNumber: nextNum)
        let canvas = document.contentBounds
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
              let id = inspectorState.selectedID,
              let i = document.annotations.firstIndex(where: { $0.id == id }),
              !document.annotations[i].isPositionLocked else {
            return
        }
        let canvas = document.contentBounds
        let b = document.annotations[i].bounds
        let clampedDX = max(canvas.minX - b.minX, min(canvas.maxX - b.maxX, dx))
        let clampedDY = max(canvas.minY - b.minY, min(canvas.maxY - b.maxY, dy))
        guard clampedDX != 0 || clampedDY != 0 else { return }

        let now = ContinuousClock.now
        if let prev = lastNudge,
           prev.id == id,
           prev.dx == dx,
           prev.dy == dy,
           prev.time.duration(to: now) <= .milliseconds(600) {
            document.annotations[i].translate(by: CGVector(dx: clampedDX, dy: clampedDY))
            lastNudge = (id: id, dx: dx, dy: dy, time: now)
            bumpRevision()
            return
        }

        commit {
            document.annotations[i].translate(by: CGVector(dx: clampedDX, dy: clampedDY))
        }
        lastNudge = (id: id, dx: dx, dy: dy, time: now)
    }


    public func applySpotlightOpacity(_ key: Int) {
        guard (1...9).contains(key) else { return }
        inspectorState.spotlightDimOpacity = Double(key) / 10
        let indices = document.annotations.indices.filter { document.annotations[$0].kind == .spotlight }
        guard !indices.isEmpty else { return }
        commit {
            for i in indices {
                if case .spotlight(_, let shape) = document.annotations[i].payload {
                    editorMutatePayload(&document.annotations[i]) { payload in
                        payload = .spotlight(dimOpacity: inspectorState.spotlightDimOpacity, shape: shape)
                    }
                }
            }
        }
    }

    func makeBackdropConfig() -> BackdropConfig {
        let c = srgbComponents(of: inspectorState.customBackdropColor, fallback: .white)
        return SessionCacheScope.withSession(sessionContext) {
            BackdropPalette.config(for: inspectorState.backdropPreset, image: document.image, customColor: BackdropColor(red: c.red, green: c.green, blue: c.blue, alpha: c.alpha), padding: inspectorState.backdropPadding, logicalSize: document.baseCanvasSize, outerRounded: true)
        }
    }

    public func setBackdropEnabled(_ enabled: Bool) {
        commit {
            if enabled, document.backdrop == nil {
                let r = backdropPaddingRange; inspectorState.backdropPadding = min(r.upperBound, max(r.lowerBound, inspectorState.backdropPadding))
                let cfg = makeBackdropConfig(); translateAll(dx: cfg.padding, dy: cfg.padding); document.backdrop = cfg
            } else if !enabled, let cfg = document.backdrop {
                translateAll(dx: -cfg.padding, dy: -cfg.padding); document.backdrop = nil
            }
        }
        reapplyAutoFitIfNeeded()
    }

    public func selectBackdropPreset(_ preset: BackdropStylePreset) { inspectorState.backdropPreset = preset; updateBackdropStyle() }
    func selectCustomBackdropColor(isEditing: Bool = false) { inspectorState.backdropPreset = .custom; mutateBackdropLive(isEditing: isEditing) }
    func updateBackdropPaddingLive(isEditing: Bool) { mutateBackdropLive(isEditing: isEditing, syncPadding: true) }

    public func updateBackdropStyle() {
        commit {
            guard let cur = document.backdrop else { return }
            let d = inspectorState.backdropPadding - cur.padding; if abs(d) > 0.001 { translateAll(dx: d, dy: d) }
            document.backdrop = makeBackdropConfig()
        }
        reapplyAutoFitIfNeeded()
    }

    func mutateBackdropLive(isEditing: Bool, syncPadding: Bool = false) {
        guard let cur = document.backdrop else { return }
        if backdropEditStart == nil { backdropEditStart = document }
        if syncPadding { let d = inspectorState.backdropPadding - cur.padding; if abs(d) > 0.001 { translateAll(dx: d, dy: d) } }
        document.backdrop = makeBackdropConfig()
        if syncPadding { reapplyAutoFitIfNeeded() }
        if !isEditing, let start = backdropEditStart { backdropEditStart = nil; if start.backdrop != document.backdrop { history.push(start) } }
        bumpRevision()
    }

}
