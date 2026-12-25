import AnnotationEditorKit
import Combine
import CoreFoundationKit
import CoreGraphics
import ImageProcessingKit
import OutputAndCloudKit
import SwiftUI

@MainActor
extension EditorStore {
    public func addAnnotation(_ annotation: Annotation) { commit { document.annotations.append(annotation); selectedID = annotation.id } }

    @discardableResult
    public func addCounter(at point: CGPoint) -> Annotation {
        let rawNumber = (selectedAnnotation?.kind == .counter) ? pendingNextCounterValue : nextCounterValue
        let number = min(99, max(1, rawNumber))
        let r = max(12.0, counterDiameter / 2.0)
        let ann = Annotation(kind: .counter, start: CGPoint(x: point.x - r, y: point.y - r), end: CGPoint(x: point.x + r, y: point.y + r), color: rgbaColor(), counterNumber: number)
        let hadSelection = selectedID != nil
        commit {
            document.annotations.append(ann)
            selectedID = nil
        }
        let next = min(99, number + 1)
        pendingNextCounterValue = next
        if hadSelection {
            clearSelectionAndRestorePresets(forceRestore: true)
        } else {
            nextCounterValue = next
        }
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
        if let session = inlineEditSession, session.id == selectedID {
            if session.isDraft {
                cancelPendingInlineTextIfNeeded()
                discardDraftTextAnnotation(id: selectedID)
                return
            } else {
                cancelPendingInlineTextIfNeeded()
                cancelInlineTextEdit(id: selectedID)
            }
        } else if isEditingInlineText {
            cancelPendingInlineTextIfNeeded()
        }
        let prevKind = selectedAnnotation?.kind
        let wasCounter = prevKind == .counter
        commit {
            document.removeAnnotationAndCompactCounters(id: selectedID)
            self.selectedID = nil
        }
        if wasCounter {
            let next = min(99, max(1, document.nextCounterNumber()))
            pendingNextCounterValue = next
        }
        clearSelectionAndRestorePresets(forceRestore: true)
    }

    func mutateSelectedStyle(matching predicate: (Annotation) -> Bool = { _ in true }, isEditing: Bool = false, _ mutation: (inout Annotation) -> Bool) {
        guard !isSyncingSelection, let selectedID, let idx = document.annotations.firstIndex(where: { $0.id == selectedID && predicate($0) }) else { return }
        let isInlineSession = inlineEditSession?.id == selectedID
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
        guard !isSyncingSelection, !indices.isEmpty else { return }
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
        if selectedID == nil {
            if tool == .highlighter {
                highlighterToolColor = color
            } else {
                standardToolColor = color
            }
        }
        mutateSelectedStyle(isEditing: isEditing) {
            guard $0.color != rgba else { return false }
            $0.color = rgba
            if $0.kind == .text, $0.textBackground != nil {
                $0.textBackground = rgba
            }
            return true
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

    public func applyLiveBlurStyle() {
        let style = blurStyle
        guard selectedAnnotation?.kind == .blur else {
            pendingBlurStyle = style
            return
        }
        mutateSelectedStyle(matching: { $0.kind == .blur }) {
            guard $0.blurStyle != style else { return false }
            $0.blurStyle = style
            return true
        }
    }

    public func applyLiveBlurIntensity(isEditing: Bool = false) {
        let v = blurIntensity
        guard selectedAnnotation?.kind == .blur else {
            pendingBlurIntensity = v
            return
        }
        mutateSelectedStyle(matching: { $0.kind == .blur }, isEditing: isEditing) {
            guard $0.blurIntensity != v else { return false }
            $0.blurIntensity = v
            return true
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
        if selectedID == nil {
            pendingTextBackgroundEnabled = textBackgroundEnabled
        }
        let bg = defaultTextBackground()
        mutateSelectedStyle(matching: { $0.kind == .text }) {
            guard $0.textBackground != bg else { return false }
            $0.textBackground = bg
            return true
        }
    }

    public func applyLiveTextSize() {
        let clamped = min(144, max(8, textSize))
        let editingInline = isEditingInlineText
        if selectedID == nil {
            pendingTextSize = clamped
        }
        mutateSelectedStyle(matching: { $0.kind == .text }) { ann in
            guard abs(ann.textSize - clamped) > 0.01 else { return false }
            ann.textSize = clamped
            if !editingInline {
                let f = fittedClampedTextBounds(text: ann.text, textSize: clamped, origin: ann.bounds.origin)
                ann.start = f.origin
                ann.end = CGPoint(x: f.maxX, y: f.maxY)
            }
            return true
        }
    }

    public func beginDraftTextAnnotation(at point: CGPoint) -> Annotation {
        let startDoc = document
        let f = fittedClampedTextBounds(text: "", textSize: textSize, origin: point)
        let ann = Annotation(
            kind: .text,
            start: f.origin,
            end: CGPoint(x: f.maxX, y: f.maxY),
            color: rgbaColor(),
            lineWidth: lineWidth,
            text: "",
            textSize: textSize,
            textBackground: defaultTextBackground()
        )
        inlineEditSession = (startDoc: startDoc, id: ann.id, isDraft: true)
        document.annotations.append(ann)
        selectedID = ann.id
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
                    if selectedID == id {
                        selectedID = nil
                    }
                }
                clearSelectionAndRestorePresets(forceRestore: true)
            }
            return
        }

        guard let i = document.annotations.firstIndex(where: { $0.id == id && $0.kind == .text }) else { return }
        let cur = document.annotations[i]
        let fitted = fittedClampedTextBounds(text: rawText, textSize: cur.textSize, origin: cur.bounds.origin)
        if let session {
            if !isDraft,
               document.annotations == session.startDoc.annotations,
               cur.text == rawText,
               abs(cur.bounds.width - fitted.width) <= 0.5,
               abs(cur.bounds.height - fitted.height) <= 0.5 {
                selectedID = id
                bumpRevision()
                return
            }
            document.annotations[i].text = rawText
            document.annotations[i].start = fitted.origin
            document.annotations[i].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
            selectedID = id
            text = rawText
            if document.annotations != session.startDoc.annotations {
                history.push(session.startDoc)
                lastNudge = nil
            }
            bumpRevision()
        } else {
            if cur.text == rawText,
               abs(cur.bounds.width - fitted.width) <= 0.5,
               abs(cur.bounds.height - fitted.height) <= 0.5 {
                selectedID = id
                bumpRevision()
                return
            }
            commit {
                self.document.annotations[i].text = rawText
                self.document.annotations[i].start = fitted.origin
                self.document.annotations[i].end = CGPoint(x: fitted.maxX, y: fitted.maxY)
                self.selectedID = id
                self.text = rawText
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

    func performGeometryMutation(_ work: () throws -> Void) {
        commitPendingInlineTextIfNeeded()
        deactivateModes()
        translationStore.reset()
        let hadSelection = selectedID != nil
        var didMutate = false
        commit {
            try work()
            pendingCrop = nil
            selectedID = nil
            didMutate = true
        }
        if didMutate {
            let next = min(99, max(1, document.nextCounterNumber()))
            pendingNextCounterValue = next
            if hadSelection {
                clearSelectionAndRestorePresets(forceRestore: true)
            } else {
                nextCounterValue = next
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
        guard (1...9).contains(key) else { return }; spotlightDimOpacity = Double(key) / 10
        commit {
            if let i = document.annotations.lastIndex(where: { $0.kind == .spotlight && (selectedID == nil || $0.id == selectedID) }) {
                document.annotations[i].dimOpacity = spotlightDimOpacity
            }
        }
    }

    func makeBackdropConfig() -> BackdropConfig {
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

    func mutateBackdropLive(isEditing: Bool, syncPadding: Bool = false) {
        guard let cur = document.backdrop else { return }
        if backdropEditStart == nil { backdropEditStart = document }
        if syncPadding { let d = backdropPadding - cur.padding; if abs(d) > 0.001 { translateAll(dx: d, dy: d) } }
        document.backdrop = makeBackdropConfig()
        if syncPadding { reapplyAutoFitIfNeeded() }
        bumpRevision()
        if !isEditing, let start = backdropEditStart { backdropEditStart = nil; if start.backdrop != document.backdrop { history.push(start) } }
    }

}
