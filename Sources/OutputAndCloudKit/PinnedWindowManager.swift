import AppKit
import Combine
import Foundation
import SwiftUI
import TranslationKit
import VisionIntelKit
import VisionKit

public enum PinnedInitialMode: Sendable, Equatable { case standard, liveText, translation }

public struct PinnedExportPreferences: Sendable {
    public let format: ImageExportFormat
    public let quality: Double
    public let filenameTemplate: String
    public let directoryURL: URL?
    public let usesAutoSaveDirectory: Bool

    public init(
        format: ImageExportFormat,
        quality: Double,
        filenameTemplate: String,
        directoryURL: URL?,
        usesAutoSaveDirectory: Bool
    ) {
        self.format = format
        self.quality = quality
        self.filenameTemplate = filenameTemplate
        self.directoryURL = directoryURL
        self.usesAutoSaveDirectory = usesAutoSaveDirectory
    }

    public static let fallback = PinnedExportPreferences(
        format: .png,
        quality: 0.9,
        filenameTemplate: "截图 {date} {time}",
        directoryURL: nil,
        usesAutoSaveDirectory: false
    )
}

public struct PinnedImageState: Sendable, Equatable {
    public private(set) var zoom = 1.0, opacity = 1.0
    public init() {}
    public mutating func applyScrollZoom(delta: Double) { zoom = min(4, max(0.2, zoom * (1 - delta * 0.08))) }
    public mutating func applyScrollZoom(delta: Double, isPrecise: Bool) {
        if isPrecise {
            let clampedStep = max(-30.0, min(30.0, delta))
            zoom = min(4.0, max(0.2, zoom * (1.0 - clampedStep * 0.008)))
        } else {
            applyScrollZoom(delta: delta)
        }
    }
    public mutating func setZoom(_ value: Double) { zoom = min(4.0, max(0.2, value)) }
    public mutating func applyMagnification(_ magnification: Double) { zoom = min(4.0, max(0.2, zoom * (1.0 + magnification))) }
    public mutating func applyOpacityKey(_ key: Int) { if (1...9).contains(key) { opacity = Double(key) / 10.0 } }
    public mutating func resetZoom() { zoom = 1.0 }
    public mutating func resetOpacity() { opacity = 1.0 }
    public var shouldShowShadow: Bool { opacity >= 0.99 }
}

@MainActor
final class PinnedHUDModel: ObservableObject {
    enum ActionFeedbackState: Equatable {
        case idle
        case copied
        case failed(title: String, message: String)
    }

    @Published var isIntelligenceActive = false
    @Published var isCompactCloseOnly = false
    @Published var actionFeedback: ActionFeedbackState = .idle
}

struct PinnedOverlayHUDView: View {
    @ObservedObject var model: PinnedHUDModel
    let onClose: () -> Void
    let onToggleIntelligence: () -> Void
    let onCopy: () -> Void

    private var copySymbol: String {
        switch model.actionFeedback {
        case .idle: "doc.on.doc"
        case .copied: "checkmark"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var copyHelp: String {
        switch model.actionFeedback {
        case .idle: "复制图片 (⌘C)"
        case .copied: "已复制"
        case .failed(_, let message): message
        }
    }

    private var copyTint: Color? {
        switch model.actionFeedback {
        case .idle: nil
        case .copied: .green
        case .failed: .red
        }
    }

    var body: some View {
        if model.isCompactCloseOnly {
            FloatingToolbar(spacing: 0, horizontalPadding: 2, verticalPadding: 1) {
                FloatingToolbarButton(
                    symbol: "xmark",
                    help: "取消置顶 (Esc / 双击)",
                    width: 18,
                    height: 18,
                    iconSize: 9.5,
                    action: onClose
                )
            }
            .fixedSize()
        } else {
            FloatingToolbar(spacing: 2, horizontalPadding: 4, verticalPadding: 3) {
                FloatingToolbarButton(
                    symbol: "xmark",
                    help: "取消置顶 (Esc / 双击)",
                    width: 24,
                    height: 24,
                    iconSize: 10.5,
                    action: onClose
                )
                FloatingToolbarDivider(height: 14, horizontalPadding: 2)
                FloatingToolbarButton(
                    symbol: "text.viewfinder",
                    help: "文字识别与翻译 (T)",
                    isSelected: model.isIntelligenceActive,
                    width: 24,
                    height: 24,
                    iconSize: 11.5,
                    action: onToggleIntelligence
                )
                FloatingToolbarButton(
                    symbol: copySymbol,
                    help: copyHelp,
                    tint: copyTint,
                    width: 24,
                    height: 24,
                    iconSize: 11.5,
                    action: onCopy
                )
                if case .failed(let title, _) = model.actionFeedback {
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 5)
                }
            }
            .padding(4)
            .fixedSize()
        }
    }
}

final class PinnedImageContentView: NSView, ImageAnalysisOverlayViewDelegate {
    enum Action { case copy, save, resetZoom, resetOpacity, toggleIntelligence, toggleLiveText, toggleTranslation, openEditor, close, closeAll }
    enum ResizeEdge { case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left }

    var actionFeedbackTitle: String? {
        if case .failed(let title, _) = hudModel.actionFeedback {
            return title
        }
        return nil
    }

    private let image: NSImage
    private let cgImage: CGImage
    private let intelligenceStore: ImageIntelligenceStore
    private let hasOpenEditor: () -> Bool
    private let onAction: (Action) -> Void
    var onResizeDrag: ((ResizeEdge, NSPoint, NSPoint, NSRect) -> Void)?
    var onPinchZoom: ((Double) -> Void)?
    let hudModel = PinnedHUDModel()
    let overlayHUDHost: NSHostingView<PinnedOverlayHUDView>
    private var hudTopConstraint: NSLayoutConstraint?
    private var hudLeadingConstraint: NSLayoutConstraint?
    private let liveTextController = LiveTextOverlayController()
    private let translationInspector = TranslationInspectorPanelController()
    private var hoverTrackingArea: NSTrackingArea?, hoveredBlockID: UUID?
    private var hoveredResizeEdge: ResizeEdge?, activeResizeEdge: ResizeEdge?
    private var resizeStartMouse: NSPoint = .zero, resizeStartFrame: NSRect = .zero
    private var isPointerInside = false
    private var actionFeedbackTask: Task<Void, Never>?
    private(set) var isLiveTextActive = false
    private(set) var isTranslationActive = false
    internal private(set) var hasLiveTextSelection = false

    init(image: NSImage, cgImage: CGImage, intelligenceStore: ImageIntelligenceStore, hasOpenEditor: @escaping () -> Bool, onAction: @escaping (Action) -> Void) {
        self.image = image
        self.cgImage = cgImage
        self.intelligenceStore = intelligenceStore
        self.hasOpenEditor = hasOpenEditor
        self.onAction = onAction
        let model = self.hudModel
        var pendingCopy: (() -> Void)?
        let hudView = PinnedOverlayHUDView(
            model: model,
            onClose: { onAction(.close) },
            onToggleIntelligence: { onAction(.toggleIntelligence) },
            onCopy: { pendingCopy?() }
        )
        let host = NSHostingView(rootView: hudView)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.alphaValue = 0
        host.translatesAutoresizingMaskIntoConstraints = false
        self.overlayHUDHost = host
        super.init(frame: .zero)
        pendingCopy = { [weak self] in self?.copyTapped() }
        addSubview(overlayHUDHost)
        let topConstraint = overlayHUDHost.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        let leadingConstraint = overlayHUDHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6)
        self.hudTopConstraint = topConstraint
        self.hudLeadingConstraint = leadingConstraint
        NSLayoutConstraint.activate([topConstraint, leadingConstraint])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { !isLiveTextActive && hoveredResizeEdge == nil && activeResizeEdge == nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func hitTestResizeEdge(at pt: NSPoint) -> ResizeEdge? {
        guard !isLiveTextActive else { return nil }
        if overlayHUDHost.alphaValue > 0.1 && overlayHUDHost.frame.insetBy(dx: -2, dy: -2).contains(pt) {
            return nil
        }
        let margin: CGFloat = 8.0
        let nearL = pt.x <= bounds.minX + margin
        let nearR = pt.x >= bounds.maxX - margin
        let nearB = pt.y <= bounds.minY + margin
        let nearT = pt.y >= bounds.maxY - margin
        switch (nearL, nearR, nearT, nearB) {
        case (true, _, true, _): return .topLeft
        case (_, true, true, _): return .topRight
        case (true, _, _, true): return .bottomLeft
        case (_, true, _, true): return .bottomRight
        case (true, _, _, _): return .left
        case (_, true, _, _): return .right
        case (_, _, true, _): return .top
        case (_, _, _, true): return .bottom
        default: return nil
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func layout() {
        updateHUDLayoutMode()
        super.layout()
    }

    private func updateHUDLayoutMode() {
        let compact = bounds.width < 114 || bounds.height < 44
        if hudModel.isCompactCloseOnly != compact {
            hudModel.isCompactCloseOnly = compact
        }
        let inset: CGFloat = compact ? 2 : 6
        if hudTopConstraint?.constant != inset {
            hudTopConstraint?.constant = inset
        }
        if hudLeadingConstraint?.constant != inset {
            hudLeadingConstraint?.constant = inset
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        needsDisplay = true
        updateHUDLayoutMode()
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.14
            overlayHUDHost.animator().alphaValue = 1
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let nextEdge = hitTestResizeEdge(at: local)
        if nextEdge != hoveredResizeEdge {
            hoveredResizeEdge = nextEdge
            window?.invalidateCursorRects(for: self)
        }
        guard isTranslationActive, !intelligenceStore.showingOriginal, !intelligenceStore.blocks.isEmpty else {
            if hoveredBlockID != nil {
                hoveredBlockID = nil
                window?.invalidateCursorRects(for: self)
                needsDisplay = true
            }
            translationInspector.hide()
            return
        }
        let hit = TranslationOverlayRenderer.hitTestRendered(at: local, blocks: intelligenceStore.blocks, in: bounds)
        if hit?.block.id != hoveredBlockID {
            hoveredBlockID = hit?.block.id
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
        if let hit, let window {
            let blockScreenRect = window.convertToScreen(convert(hit.cardRect, to: nil))
            translationInspector.update(
                block: hit.block,
                anchorScreenRect: blockScreenRect,
                avoidScreenRect: blockScreenRect,
                pointerScreenPoint: NSEvent.mouseLocation,
                level: .floating
            )
        } else {
            translationInspector.hide()
        }
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        if hoveredResizeEdge != nil {
            hoveredResizeEdge = nil
            window?.invalidateCursorRects(for: self)
        }
        if hoveredBlockID != nil { hoveredBlockID = nil }
        translationInspector.hide()
        needsDisplay = true
        guard !isLiveTextActive && !isTranslationActive else { return }
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.16
            overlayHUDHost.animator().alphaValue = 0
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: bounds)
        if isTranslationActive, !intelligenceStore.showingOriginal, !intelligenceStore.blocks.isEmpty {
            TranslationOverlayRenderer.draw(blocks: intelligenceStore.blocks, in: bounds, hoveredID: hoveredBlockID)
        }
        if isLiveTextActive || isTranslationActive {
            NSColor.controlAccentColor.withAlphaComponent(0.9).setStroke()
            let b = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            b.lineWidth = 2
            b.stroke()
        }
        if isPointerInside && !isLiveTextActive && bounds.width >= 60 && bounds.height >= 40 {
            for (passColor, widthOffset) in [(NSColor.black.withAlphaComponent(0.28), CGFloat(2.2)), (NSColor.white.withAlphaComponent(0.85), CGFloat(1.2))] {
                passColor.setStroke()
                let grip = NSBezierPath()
                grip.lineCapStyle = .round
                grip.lineWidth = widthOffset
                grip.move(to: NSPoint(x: bounds.maxX - 11, y: bounds.minY + 4))
                grip.line(to: NSPoint(x: bounds.maxX - 4, y: bounds.minY + 11))
                grip.move(to: NSPoint(x: bounds.maxX - 7, y: bounds.minY + 4))
                grip.line(to: NSPoint(x: bounds.maxX - 4, y: bounds.minY + 7))
                grip.stroke()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isLiveTextActive else { return }
        let local = convert(event.locationInWindow, from: nil)
        if let edge = hitTestResizeEdge(at: local), let win = window {
            activeResizeEdge = edge
            resizeStartMouse = NSEvent.mouseLocation
            resizeStartFrame = win.frame
            win.makeKeyAndOrderFront(nil)
            return
        }
        if isTranslationActive, !intelligenceStore.showingOriginal, !intelligenceStore.blocks.isEmpty,
           let hit = TranslationOverlayRenderer.hitTest(at: local, blocks: intelligenceStore.blocks, in: bounds) {
            intelligenceStore.copyBlock(hit)
            return
        }
        if event.clickCount == 2 {
            onAction(.close)
            return
        }
        window?.makeKeyAndOrderFront(nil)
        window?.performDrag(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let edge = activeResizeEdge {
            onResizeDrag?(edge, resizeStartMouse, NSEvent.mouseLocation, resizeStartFrame)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if activeResizeEdge != nil {
            activeResizeEdge = nil
            hoveredResizeEdge = hitTestResizeEdge(at: convert(event.locationInWindow, from: nil))
            window?.invalidateCursorRects(for: self)
            return
        }
        super.mouseUp(with: event)
    }

    override func magnify(with event: NSEvent) {
        onPinchZoom?(Double(event.magnification))
    }

    override func resetCursorRects() {
        if let edge = hoveredResizeEdge {
            let cur: NSCursor
            switch edge {
            case .left, .right: cur = .resizeLeftRight
            case .top, .bottom: cur = .resizeUpDown
            case .topLeft:
                if #available(macOS 15.0, *) { cur = .frameResize(position: .topLeft, directions: .all) } else { cur = .crosshair }
            case .topRight:
                if #available(macOS 15.0, *) { cur = .frameResize(position: .topRight, directions: .all) } else { cur = .crosshair }
            case .bottomLeft:
                if #available(macOS 15.0, *) { cur = .frameResize(position: .bottomLeft, directions: .all) } else { cur = .crosshair }
            case .bottomRight:
                if #available(macOS 15.0, *) { cur = .frameResize(position: .bottomRight, directions: .all) } else { cur = .crosshair }
            }
            addCursorRect(bounds, cursor: cur)
            return
        }
        if isTranslationActive && hoveredBlockID != nil { addCursorRect(bounds, cursor: .pointingHand) }
        else if !isLiveTextActive { addCursorRect(bounds, cursor: .openHand) }
    }

    func setMode(liveText: Bool, translation: Bool) {
        isLiveTextActive = liveText
        isTranslationActive = translation
        if !liveText {
            hasLiveTextSelection = false
        }
        if !translation {
            hoveredBlockID = nil
            translationInspector.hide()
        }
        let intelActive = liveText || translation
        hudModel.isIntelligenceActive = intelActive
        updateHUDLayoutMode()
        if intelActive {
            overlayHUDHost.alphaValue = (bounds.width >= 24 && bounds.height >= 20) ? 1 : 0
        }
        liveTextController.sync(in: self, below: overlayHUDHost, active: liveText, image: cgImage, delegate: self)
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    internal func setLiveTextSelectionForTesting(_ selected: Bool) {
        hasLiveTextSelection = selected
    }

    func hideTranslationInspector() {
        translationInspector.close()
    }

    func tearDown() {
        translationInspector.close()
        liveTextController.tearDown()
        overlayHUDHost.removeFromSuperview()
        onResizeDrag = nil
        onPinchZoom = nil
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        hasLiveTextSelection = isLiveTextActive && !overlayView.selectedText.isEmpty
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        var items: [(String?, String?, Selector?)] = [
            ((isLiveTextActive || isTranslationActive) ? "关闭文字与翻译 (T)" : "文字识别与翻译 (T)", "text.viewfinder", #selector(toggleIntelligenceTapped)),
            (isTranslationActive ? "切换回原文（实况选字）" : "原图翻译", "translate", #selector(toggleTranslationTapped))
        ]
        if hasOpenEditor() { items.append(("在编辑器中标注", "slider.horizontal.3", #selector(openEditorTapped))) }
        items += [
            (nil, nil, nil), ("复制图片", "doc.on.doc", #selector(copyTapped)), ("保存图片…", "square.and.arrow.down", #selector(saveTapped)),
            (nil, nil, nil), ("重置尺寸 (100%)", "arrow.up.left.and.arrow.down.right", #selector(resetZoomTapped)), ("恢复不透明 (100%)", "circle.lefthalf.filled", #selector(resetOpacityTapped)),
            (nil, nil, nil), ("取消置顶 (Esc)", "xmark.circle", #selector(closeTapped)), ("关闭全部置顶", "pin.slash", #selector(closeAllTapped))
        ]
        for (title, sym, act) in items {
            guard let title, let sym, let act else {
                menu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(title: title, action: act, keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            item.preferredImageVisibility = .visible
            menu.addItem(item)
        }
        return menu
    }

    @objc private func copyTapped() {
        onAction(.copy)
    }

    func showCopySucceeded() {
        scheduleActionFeedback(.copied, duration: .seconds(1.1))
    }

    func showCopyFailed(_ message: String) {
        showActionFailed(title: "复制失败", message: message)
    }

    func showSaveFailed(_ message: String) {
        showActionFailed(title: "保存失败", message: message)
    }

    private func showActionFailed(title: String, message: String) {
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.12
            overlayHUDHost.animator().alphaValue = 1
        }
        scheduleActionFeedback(.failed(title: title, message: message), duration: .seconds(2.2))
    }

    private func scheduleActionFeedback(_ state: PinnedHUDModel.ActionFeedbackState, duration: Duration) {
        actionFeedbackTask?.cancel()
        hudModel.actionFeedback = state
        actionFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            self.hudModel.actionFeedback = .idle
            if !self.isPointerInside && !self.isLiveTextActive && !self.isTranslationActive {
                self.fadeOutOverlayHUD()
            }
        }
    }

    private func fadeOutOverlayHUD() {
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.16
            overlayHUDHost.animator().alphaValue = 0
        }
    }
    @objc private func toggleIntelligenceTapped() { onAction(.toggleIntelligence) }
    @objc private func toggleTranslationTapped() { onAction(.toggleTranslation) }
    @objc private func openEditorTapped() { onAction(.openEditor) }
    @objc private func saveTapped() { onAction(.save) }
    @objc private func resetZoomTapped() { onAction(.resetZoom) }
    @objc private func resetOpacityTapped() { onAction(.resetOpacity) }
    @objc private func closeTapped() { onAction(.close) }
    @objc private func closeAllTapped() { onAction(.closeAll) }
}

public final class PinnedImagePanel: NSPanel {
    public private(set) var state = PinnedImageState()
    public private(set) var isLiveTextActive = false, isTranslationActive = false
    public let intelligenceStore = ImageIntelligenceStore()

    private let baseContentSize: NSSize
    private let sourceImage: CGImage
    private let imageScale: Double
    private let initialMode: PinnedInitialMode
    private var childBarPanel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []
    public private(set) var lastActionErrorMessage: String?
    var copyHandler: @MainActor (CGImage, Double) async throws -> Void = { image, scale in
        try await ImageOutputService.copyToPasteboard(image: image, scale: scale)
    }
    var compositeHandler: @Sendable (CGImage, [TranslatedTextBlock]) async throws -> CGImage = { image, blocks in
        try await PinnedImagePanel.compositeOffscreen(base: image, blocks: blocks)
    }
    public var exportPreferencesProvider: (() -> PinnedExportPreferences)?
    public var saveHandler: ((CGImage, Double, PinnedExportPreferences) async throws -> Void)?
    public var onCloseAll: (() -> Void)?
    public var onOpenEditor: ((CGImage, Double) -> Void)?

    public convenience init(image: CGImage, scale: Double) { self.init(image: image, scale: scale, anchorRect: nil, mode: .standard) }

    public init(image: CGImage, scale: Double, anchorRect: NSRect?, mode: PinnedInitialMode) {
        self.sourceImage = image
        self.imageScale = scale
        self.initialMode = mode
        let logical = NSSize(width: Double(image.width) / max(scale, 0.01), height: Double(image.height) / max(scale, 0.01))
        let sv = NSScreen.screens.first { scr in anchorRect.map { $0.intersects(scr.visibleFrame) } ?? false }?.visibleFrame
            ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let fit = anchorRect != nil
            ? min(1.0, (sv.width * 0.92) / max(logical.width, 1), (sv.height * 0.90) / max(logical.height, 1))
            : min(1.0, 720.0 / max(logical.width, 1), 480.0 / max(logical.height, 1))
        baseContentSize = NSSize(width: logical.width * fit, height: logical.height * fit)

        super.init(contentRect: NSRect(origin: .zero, size: baseContentSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isMovable = true
        isMovableByWindowBackground = true
        acceptsMouseMovedEvents = true
        hasShadow = true

        let content = PinnedImageContentView(image: NSImage(cgImage: image, size: logical), cgImage: image, intelligenceStore: intelligenceStore, hasOpenEditor: { [weak self] in self?.onOpenEditor != nil }) { [weak self] in
            switch $0 {
            case .copy: self?.copyImage()
            case .save: self?.saveImage()
            case .resetZoom: self?.resetZoom()
            case .resetOpacity: self?.resetOpacity()
            case .toggleIntelligence: self?.toggleIntelligence()
            case .toggleLiveText: self?.toggleLiveText()
            case .toggleTranslation: self?.toggleTranslation()
            case .openEditor: self?.handoffToEditor()
            case .close: self?.close()
            case .closeAll: self?.onCloseAll?()
            }
        }
        content.onResizeDrag = { [weak self] edge, startMouse, curMouse, startFrame in
            self?.applyInteractiveResize(edge: edge, startMouse: startMouse, currentMouse: curMouse, startFrame: startFrame)
        }
        content.onPinchZoom = { [weak self] mag in
            self?.applyPinchZoom(magnification: mag)
        }
        contentView = content
        if let anchorRect, !anchorRect.isEmpty {
            let bottomPad: CGFloat = mode == .standard ? 4 : 52
            let rawX = fit < 0.999 ? (anchorRect.midX - baseContentSize.width / 2) : anchorRect.minX
            let rawY = fit < 0.999 ? (anchorRect.midY - baseContentSize.height / 2) : anchorRect.minY
            setFrameOrigin(NSPoint(
                x: max(sv.minX + 4, min(sv.maxX - baseContentSize.width - 4, rawX)),
                y: max(sv.minY + bottomPad, min(sv.maxY - baseContentSize.height - 4, rawY))
            ))
        } else { center() }

        Publishers.Merge3(intelligenceStore.$blocks.map { _ in () }, intelligenceStore.$showingOriginal.map { _ in () }, intelligenceStore.$isRunning.map { _ in () })
            .receive(on: RunLoop.main).sink { [weak self] in
                self?.contentView?.needsDisplay = true
                self?.repositionChildBar()
                if self?.intelligenceStore.showingOriginal == true {
                    (self?.contentView as? PinnedImageContentView)?.hideTranslationInspector()
                }
            }.store(in: &cancellables)
        if mode == .liveText { setMode(liveText: true, translation: false) }
        else if mode == .translation { setMode(liveText: false, translation: true) }
    }

    public func toggleIntelligence() { setMode(liveText: !(isLiveTextActive || isTranslationActive), translation: false) }
    public func toggleLiveText() { setMode(liveText: !isLiveTextActive, translation: false) }
    public func toggleTranslation() { setMode(liveText: false, translation: !isTranslationActive) }
    private func handoffToEditor() {
        guard let handler = onOpenEditor else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let image = (try? await self.exportableImage()) ?? self.sourceImage
            handler(image, self.imageScale)
            self.close()
        }
    }

    private func setMode(liveText: Bool, translation: Bool) {
        isLiveTextActive = liveText
        isTranslationActive = translation && !liveText
        (contentView as? PinnedImageContentView)?.setMode(liveText: isLiveTextActive, translation: isTranslationActive)
        syncChildBar()
        if isTranslationActive {
            let img = sourceImage
            Task { [weak self] in await self?.intelligenceStore.translateImage(img) }
        }
    }

    public override var canBecomeKey: Bool { true }
    public override func setFrame(_ frameRect: NSRect, display flag: Bool, animate animateFlag: Bool) {
        super.setFrame(frameRect, display: flag, animate: animateFlag)
        repositionChildBar()
    }
    public override func close() {
        cancellables.removeAll()
        intelligenceStore.reset()
        (contentView as? PinnedImageContentView)?.tearDown()
        onCloseAll = nil
        onOpenEditor = nil
        if let child = childBarPanel {
            removeChildWindow(child)
            child.contentView = nil
            child.close()
            childBarPanel = nil
        }
        contentView = nil
        super.close()
    }
    public override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase.isEmpty else { return }
        applyScrollZoom(delta: event.scrollingDeltaY, isPrecise: event.hasPreciseScrollingDeltas)
    }

    public func applyScrollZoom(delta: Double) {
        applyScrollZoom(delta: delta, isPrecise: false)
    }

    public func applyScrollZoom(delta: Double, isPrecise: Bool) {
        state.applyScrollZoom(delta: delta, isPrecise: isPrecise)
        applyZoomFrame()
    }
    public func applyPinchZoom(magnification: Double) {
        state.applyMagnification(magnification)
        applyCenteredZoomFrame()
    }
    public func resetZoom() {
        state.resetZoom()
        applyZoomFrame()
    }
    public override func magnify(with event: NSEvent) { applyPinchZoom(magnification: Double(event.magnification)) }

    private func applyZoomFrame() {
        let size = NSSize(width: baseContentSize.width * state.zoom, height: baseContentSize.height * state.zoom)
        setFrame(NSRect(origin: NSPoint(x: frame.origin.x, y: frame.maxY - size.height), size: size), display: true, animate: false)
    }

    private func applyCenteredZoomFrame() {
        let size = NSSize(width: baseContentSize.width * state.zoom, height: baseContentSize.height * state.zoom)
        setFrame(NSRect(origin: NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2), size: size), display: true, animate: false)
    }

    private func applyInteractiveResize(edge: PinnedImageContentView.ResizeEdge, startMouse: NSPoint, currentMouse: NSPoint, startFrame: NSRect) {
        let dx = currentMouse.x - startMouse.x
        let dy = currentMouse.y - startMouse.y
        let baseW = max(1.0, baseContentSize.width)
        let baseH = max(1.0, baseContentSize.height)
        let startZoom = Double(startFrame.width / baseW)

        var proposedW = startFrame.width
        var proposedH = startFrame.height
        switch edge {
        case .left, .topLeft, .bottomLeft: proposedW = startFrame.width - dx
        case .right, .topRight, .bottomRight: proposedW = startFrame.width + dx
        case .top, .bottom: break
        }
        switch edge {
        case .bottom, .bottomLeft, .bottomRight: proposedH = startFrame.height - dy
        case .top, .topLeft, .topRight: proposedH = startFrame.height + dy
        case .left, .right: break
        }

        let targetZoom: Double
        switch edge {
        case .left, .right: targetZoom = Double(proposedW / baseW)
        case .top, .bottom: targetZoom = Double(proposedH / baseH)
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            let zW = Double(proposedW / baseW), zH = Double(proposedH / baseH)
            targetZoom = abs(zW - startZoom) >= abs(zH - startZoom) ? zW : zH
        }
        state.setZoom(targetZoom)
        let newSize = NSSize(width: baseW * state.zoom, height: baseH * state.zoom)

        let newX: CGFloat = switch edge {
        case .left, .topLeft, .bottomLeft: startFrame.maxX - newSize.width
        case .right, .topRight, .bottomRight: startFrame.minX
        case .top, .bottom: startFrame.midX - newSize.width / 2
        }
        let newY: CGFloat = switch edge {
        case .bottom, .bottomLeft, .bottomRight: startFrame.maxY - newSize.height
        case .top, .topLeft, .topRight: startFrame.minY
        case .left, .right: startFrame.midY - newSize.height / 2
        }
        setFrame(NSRect(origin: NSPoint(x: newX, y: newY), size: newSize), display: true, animate: false)
    }

    public func resetOpacity() {
        state.resetOpacity()
        alphaValue = state.opacity
        hasShadow = state.shouldShowShadow
    }
    public func applyOpacityKey(_ key: Int) {
        state.applyOpacityKey(key)
        alphaValue = state.opacity
        hasShadow = state.shouldShowShadow
    }

    @concurrent
    private static func compositeOffscreen(base: CGImage, blocks: [TranslatedTextBlock]) async throws -> CGImage {
        try TranslationOverlayRenderer.renderCompositeImage(base: base, blocks: blocks)
    }

    private func exportableImage() async throws -> CGImage {
        if isTranslationActive && !intelligenceStore.showingOriginal && !intelligenceStore.blocks.isEmpty {
            return try await compositeHandler(sourceImage, intelligenceStore.blocks)
        }
        return sourceImage
    }

    @discardableResult
    public func copyImageAsync() async -> Bool {
        let shouldMarkTranslation = isTranslationActive && !intelligenceStore.showingOriginal && !intelligenceStore.blocks.isEmpty
        do {
            let image = try await exportableImage()
            try await copyHandler(image, imageScale)
            lastActionErrorMessage = nil
            (contentView as? PinnedImageContentView)?.showCopySucceeded()
            if shouldMarkTranslation {
                intelligenceStore.markTranslatedImageCopied()
            }
            return true
        } catch {
            let message = "复制失败：\(error.localizedDescription)"
            lastActionErrorMessage = message
            intelligenceStore.errorMessage = message
            (contentView as? PinnedImageContentView)?.showCopyFailed(message)
            NSSound.beep()
            return false
        }
    }

    public func copyImage() {
        Task { @MainActor [weak self] in
            _ = await self?.copyImageAsync()
        }
    }

    public func saveImage() {
        let scale = imageScale
        Task { @MainActor [weak self] in
            guard let self else { return }
            let preferences = self.exportPreferencesProvider?() ?? .fallback
            do {
                let image = try await self.exportableImage()
                if let saveHandler = self.saveHandler {
                    try await saveHandler(image, scale, preferences)
                } else if preferences.usesAutoSaveDirectory, let directory = preferences.directoryURL {
                    _ = try await ImageOutputService.saveDirectly(
                        image: image,
                        scale: scale,
                        format: preferences.format,
                        quality: preferences.quality,
                        filenameTemplate: preferences.filenameTemplate,
                        directory: directory
                    )
                } else {
                    _ = try await ImageOutputService.saveWithPanel(
                        image: image,
                        scale: scale,
                        format: preferences.format,
                        quality: preferences.quality,
                        filenameTemplate: preferences.filenameTemplate,
                        initialDirectory: preferences.directoryURL
                    )
                }
                self.lastActionErrorMessage = nil
            } catch ImageOutputError.saveCancelled {
                return
            } catch {
                let message = "保存失败：\(error.localizedDescription)"
                self.lastActionErrorMessage = message
                self.intelligenceStore.errorMessage = message
                (self.contentView as? PinnedImageContentView)?.showSaveFailed(message)
                NSSound.beep()
            }
        }
    }

    private func handleCommandShortcut(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else {
            return false
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "w":
            close()
            return true
        case "c":
            if isLiveTextActive, (contentView as? PinnedImageContentView)?.hasLiveTextSelection == true {
                return false
            }
            copyImage()
            return true
        case "s":
            saveImage()
            return true
        case "=", "+":
            state.setZoom(state.zoom * 1.15)
            applyCenteredZoomFrame()
            return true
        case "-":
            state.setZoom(state.zoom / 1.15)
            applyCenteredZoomFrame()
            return true
        case "0":
            resetZoom()
            return true
        default:
            return false
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            handleEscapeKey()
            return true
        }
        if handleCommandShortcut(with: event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        handleEscapeKey()
    }

    public override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 {
            handleEscapeKey()
            return
        }
        if flags.contains(.command) {
            _ = handleCommandShortcut(with: event)
            return
        }
        if event.charactersIgnoringModifiers?.lowercased() == "t" {
            toggleIntelligence()
            return
        }
        if let chars = event.charactersIgnoringModifiers, chars.count == 1, let key = Int(chars) {
            applyOpacityKey(key)
        }
    }

    private func handleEscapeKey() {
        if initialMode == .standard && (isLiveTextActive || isTranslationActive) {
            setMode(liveText: false, translation: false)
        } else {
            close()
        }
    }

    private func syncChildBar() {
        guard isLiveTextActive || isTranslationActive else {
            if let child = childBarPanel {
                removeChildWindow(child)
                child.close()
                childBarPanel = nil
            }
            return
        }
        let barView = FloatingToolbar(spacing: 4, horizontalPadding: 10, verticalPadding: 5) {
            ImageIntelligenceActionBar(
                store: intelligenceStore,
                isTranslationMode: isTranslationActive,
                onToggleTranslation: { [weak self] in
                    guard let self else { return }
                    self.setMode(liveText: self.isTranslationActive, translation: !self.isTranslationActive)
                },
                onCopyFullText: { [weak self] in
                    guard let self else { return }
                    Task { await self.intelligenceStore.copyFullSourceText(from: self.sourceImage) }
                },
                onSelectDirection: { [weak self] dir in
                    guard let self else { return }
                    Task { await self.intelligenceStore.setDirection(dir, image: self.sourceImage) }
                },
                onDownloadLanguagePack: { [weak self] in
                    guard let self else { return }
                    Task { await self.intelligenceStore.prepareTranslationDownload(image: self.sourceImage) }
                },
                onOpenEditor: nil,
                onClose: { [weak self] in
                    guard let self else { return }
                    if self.initialMode == .standard {
                        self.setMode(liveText: false, translation: false)
                    } else {
                        self.close()
                    }
                }
            )
        }
        .padding(4)
        .fixedSize()

        if let child = childBarPanel, let hosting = child.contentView as? NSHostingView<AnyView> {
            hosting.rootView = AnyView(barView)
            repositionChildBar()
            return
        }
        let hosting = FirstMouseHostingView(rootView: AnyView(barView))
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        let bar = NSPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        bar.isOpaque = false
        bar.backgroundColor = .clear
        bar.hasShadow = true
        bar.level = .floating
        bar.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        bar.contentView = hosting
        childBarPanel = bar
        addChildWindow(bar, ordered: .above)
        repositionChildBar()
        bar.orderFrontRegardless()
    }

    private func repositionChildBar() {
        guard let childBarPanel, let hosting = childBarPanel.contentView else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize, sv = (screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let x = max(sv.minX + 8, min(sv.maxX - size.width - 8, frame.midX - size.width / 2))
        var y = frame.minY - size.height - 8
        if y < sv.minY + 8 {
            y = min(sv.maxY - size.height - 8, frame.maxY + 8)
        }
        childBarPanel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }
}

@MainActor
public final class PinnedWindowManager: NSObject, NSWindowDelegate {
    private var panels: [PinnedImagePanel] = []
    public var exportPreferencesProvider: () -> PinnedExportPreferences = { .fallback }
    public var onOpenInEditor: ((CGImage, Double) -> Void)?
    public var onAllPanelsClosed: (() -> Void)?
    public override init() {}
    @discardableResult public func pin(image: CGImage, scale: Double) -> PinnedImagePanel { present(image: image, scale: scale, anchorRect: nil, mode: .standard) }
    @discardableResult public func present(image: CGImage, scale: Double, anchorRect: NSRect? = nil, mode: PinnedInitialMode = .standard) -> PinnedImagePanel {
        panels.removeAll { !$0.isVisible }
        let panel = PinnedImagePanel(image: image, scale: scale, anchorRect: anchorRect, mode: mode)
        panel.exportPreferencesProvider = exportPreferencesProvider
        panel.delegate = self
        panel.onCloseAll = { [weak self] in self?.closeAll() }
        panel.onOpenEditor = { [weak self] img, sc in self?.onOpenInEditor?(img, sc) }
        if mode != .standard {
            NSApp?.activate(ignoringOtherApps: true)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        panels.append(panel)
        return panel
    }
    public var panelCount: Int { panels.count }
    public func closeAll() {
        let hadPanels = !panels.isEmpty
        let current = panels
        panels.removeAll()
        current.forEach { $0.close() }
        if hadPanels { onAllPanelsClosed?() }
    }
    public func windowWillClose(_ notification: Notification) {
        let hadPanels = !panels.isEmpty
        let closing = notification.object as? PinnedImagePanel
        panels.removeAll { $0 === closing || !$0.isVisible }
        if hadPanels && panels.isEmpty { onAllPanelsClosed?() }
    }
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
