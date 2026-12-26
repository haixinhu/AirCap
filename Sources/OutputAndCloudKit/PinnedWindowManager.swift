import AppKit
import CoreFoundationKit
import Foundation
import ImageProcessingKit
import QuartzCore
import SwiftUI

private final class PinnedPassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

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
    public private(set) var zoom = 1.0
    public private(set) var opacity = 1.0

    public init() {}

    public mutating func applyScrollZoom(delta: Double) {
        zoom = min(4.0, max(0.2, zoom * (1.0 - delta * 0.08)))
    }

    public mutating func applyScrollZoom(delta: Double, isPrecise: Bool) {
        if isPrecise {
            let clampedStep = max(-30.0, min(30.0, delta))
            zoom = min(4.0, max(0.2, zoom * (1.0 - clampedStep * 0.008)))
        } else {
            applyScrollZoom(delta: delta)
        }
    }

    public mutating func setZoom(_ value: Double) {
        zoom = min(4.0, max(0.2, value))
    }

    public mutating func applyMagnification(_ magnification: Double) {
        zoom = min(4.0, max(0.2, zoom * (1.0 + magnification)))
    }

    public mutating func applyOpacityKey(_ key: Int) {
        if (1...9).contains(key) {
            opacity = Double(key) / 10.0
        }
    }

    public mutating func resetZoom() {
        zoom = 1.0
    }

    public mutating func resetOpacity() {
        opacity = 1.0
    }

    public var shouldShowShadow: Bool {
        opacity >= 0.99
    }
}

@MainActor
final class PinnedHUDModel: ObservableObject {
    enum ActionFeedbackState: Equatable {
        case idle
        case copied
        case failed(title: String, message: String)
    }

    @Published var isCompactCloseOnly = false
    @Published var actionFeedback: ActionFeedbackState = .idle
}

struct PinnedOverlayHUDView: View {
    @ObservedObject var model: PinnedHUDModel
    let onClose: () -> Void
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

    private func hudButton(
        symbol: String,
        help: String,
        tint: Color? = nil,
        width: CGFloat,
        height: CGFloat,
        iconSize: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
                .frame(width: width, height: height)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    var body: some View {
        if model.isCompactCloseOnly {
            HStack(spacing: 0) {
                hudButton(
                    symbol: "xmark",
                    help: "关闭 (Esc / 双击)",
                    width: 18,
                    height: 18,
                    iconSize: 9.5,
                    action: onClose
                )
            }
            .padding(.horizontal, 2)
            .padding(.vertical, 1)
            .glassEffect(.regular, in: .capsule)
            .fixedSize()
        } else {
            HStack(spacing: 2) {
                hudButton(
                    symbol: "xmark",
                    help: "关闭 (Esc / 双击)",
                    width: 24,
                    height: 24,
                    iconSize: 10.5,
                    action: onClose
                )
                Divider()
                    .frame(height: 14)
                    .padding(.horizontal, 2)
                hudButton(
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
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
            .glassEffect(.regular, in: .capsule)
            .padding(4)
            .fixedSize()
        }
    }
}

final class PinnedImageContentView: NSView {
    enum Action { case copy, save, openEditor, resetTransform, close, closeAll }
    enum ResizeEdge { case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left }

    var actionFeedbackTitle: String? {
        if case .failed(let title, _) = hudModel.actionFeedback {
            return title
        }
        return nil
    }

    private let image: NSImage
    private let edrImageHostView: PinnedPassthroughView?
    var isEDRActive: Bool { edrImageHostView?.layer?.preferredDynamicRange == .high }
    var edrHeadroom: CGFloat { edrImageHostView?.layer?.contentsHeadroom ?? 0 }
    private let hasOpenEditor: () -> Bool
    private let needsReset: () -> Bool
    private let hasMultiplePanels: () -> Bool
    private let onAction: (Action) -> Void
    var onResizeDrag: ((ResizeEdge, NSPoint, NSPoint, NSRect) -> Void)?
    var onPinchZoom: ((Double) -> Void)?
    let hudModel = PinnedHUDModel()
    let overlayHUDHost: NSHostingView<PinnedOverlayHUDView>
    private var hudTopConstraint: NSLayoutConstraint?
    private var hudLeadingConstraint: NSLayoutConstraint?
    private var hoverTrackingArea: NSTrackingArea?
    private var hoveredResizeEdge: ResizeEdge?
    private var activeResizeEdge: ResizeEdge?
    private var resizeStartMouse: NSPoint = .zero
    private var resizeStartFrame: NSRect = .zero
    private var isPointerInside = false
    private var actionFeedbackTask: Task<Void, Never>?

    init(
        image: NSImage,
        cgImage: CGImage,
        hasOpenEditor: @escaping () -> Bool,
        needsReset: @escaping () -> Bool,
        hasMultiplePanels: @escaping () -> Bool,
        onAction: @escaping (Action) -> Void
    ) {
        self.image = image
        let isHDR = HDRPolicy.current.allowsDisplay && BitmapContextFactory.isHDRCandidate(cgImage)
        let headroom = isHDR ? HDRDisplaySurfaceConfig.effectiveHeadroom(for: cgImage) : 1.0
        if isHDR && headroom > HDRSurfaceMetadata.hdrPeakThreshold {
            let hostView = PinnedPassthroughView(frame: .zero)
            hostView.wantsLayer = true
            hostView.autoresizingMask = [.width, .height]
            if let layer = hostView.layer {
                layer.contents = BitmapContextFactory.attachingHeadroom(headroom, to: cgImage)
                layer.contentsGravity = .resize
                HDRDisplaySurfaceConfig.apply(
                    to: layer,
                    isHDR: true,
                    headroom: headroom,
                    previewAsSDR: false
                )
            }
            self.edrImageHostView = hostView
        } else {
            self.edrImageHostView = nil
        }
        self.hasOpenEditor = hasOpenEditor
        self.needsReset = needsReset
        self.hasMultiplePanels = hasMultiplePanels
        self.onAction = onAction
        let model = self.hudModel
        var pendingCopy: (() -> Void)?
        let hudView = PinnedOverlayHUDView(
            model: model,
            onClose: { onAction(.close) },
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
        if let edrImageHostView {
            addSubview(edrImageHostView)
        }
        addSubview(overlayHUDHost)
        let topConstraint = overlayHUDHost.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        let leadingConstraint = overlayHUDHost.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6)
        self.hudTopConstraint = topConstraint
        self.hudLeadingConstraint = leadingConstraint
        NSLayoutConstraint.activate([topConstraint, leadingConstraint])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { hoveredResizeEdge == nil && activeResizeEdge == nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func hitTestResizeEdge(at pt: NSPoint) -> ResizeEdge? {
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
        edrImageHostView?.frame = bounds
        updateHUDLayoutMode()
        super.layout()
    }

    private func updateHUDLayoutMode() {
        let compact = bounds.width < 86 || bounds.height < 44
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
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        if hoveredResizeEdge != nil {
            hoveredResizeEdge = nil
            window?.invalidateCursorRects(for: self)
        }
        needsDisplay = true
        fadeOutOverlayHUD()
    }

    override func draw(_ dirtyRect: NSRect) {
        if edrImageHostView == nil {
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: bounds)
        }
        if isPointerInside && bounds.width >= 60 && bounds.height >= 40 {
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
        let local = convert(event.locationInWindow, from: nil)
        if let edge = hitTestResizeEdge(at: local), let win = window {
            activeResizeEdge = edge
            resizeStartMouse = NSEvent.mouseLocation
            resizeStartFrame = win.frame
            win.makeKeyAndOrderFront(nil)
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
        addCursorRect(bounds, cursor: .openHand)
    }

    func tearDown() {
        actionFeedbackTask?.cancel()
        actionFeedbackTask = nil
        overlayHUDHost.removeFromSuperview()
        onResizeDrag = nil
        onPinchZoom = nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        var items: [(String?, String?, Selector?)] = [
            ("复制图片", "doc.on.doc", #selector(copyTapped)),
            ("保存图片…", "square.and.arrow.down", #selector(saveTapped))
        ]
        if hasOpenEditor() {
            items.append(("标注…", "slider.horizontal.3", #selector(openEditorTapped)))
        }
        if needsReset() {
            items.append((nil, nil, nil))
            items.append(("还原 100%", "arrow.up.left.and.arrow.down.right", #selector(resetTransformTapped)))
        }
        items.append((nil, nil, nil))
        items.append(("关闭", "xmark.circle", #selector(closeTapped)))
        if hasMultiplePanels() {
            items.append(("关闭全部", "pin.slash", #selector(closeAllTapped)))
        }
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
            if !self.isPointerInside {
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

    @objc private func saveTapped() { onAction(.save) }
    @objc private func openEditorTapped() { onAction(.openEditor) }
    @objc private func resetTransformTapped() { onAction(.resetTransform) }
    @objc private func closeTapped() { onAction(.close) }
    @objc private func closeAllTapped() { onAction(.closeAll) }
}

public final class PinnedImagePanel: NSPanel {
    public private(set) var state = PinnedImageState()
    private var isSaving = false

    #if DEBUG
    public var isEDRActiveForTesting: Bool {
        (contentView as? PinnedImageContentView)?.isEDRActive ?? false
    }
    public var edrHeadroomForTesting: CGFloat {
        (contentView as? PinnedImageContentView)?.edrHeadroom ?? 0
    }
    #endif

    private let baseContentSize: NSSize
    private let sourceImage: CGImage
    private let imageScale: Double
    public private(set) var lastActionErrorMessage: String?
    var copyHandler: @MainActor (CGImage, Double) async throws -> Void = { image, scale in
        try await ImageOutputService.copyToPasteboard(image: image, scale: scale)
    }
    public var exportPreferencesProvider: (() -> PinnedExportPreferences)?
    public var saveHandler: ((CGImage, Double, PinnedExportPreferences) async throws -> Void)?
    public var panelCountProvider: (() -> Int)?
    public var onCloseAll: (() -> Void)?
    public var onOpenEditor: ((CGImage, Double) -> Void)?

    public convenience init(image: CGImage, scale: Double) {
        self.init(image: image, scale: scale, anchorRect: nil)
    }

    public init(image: CGImage, scale: Double, anchorRect: NSRect?) {
        self.sourceImage = image
        self.imageScale = scale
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

        let content = PinnedImageContentView(
            image: NSImage(cgImage: image, size: logical),
            cgImage: image,
            hasOpenEditor: { [weak self] in self?.onOpenEditor != nil },
            needsReset: { [weak self] in
                guard let self else { return false }
                return abs(self.state.zoom - 1.0) > 0.01 || self.state.opacity < 0.99
            },
            hasMultiplePanels: { [weak self] in
                (self?.panelCountProvider?() ?? 1) > 1
            }
        ) { [weak self] action in
            switch action {
            case .copy: self?.copyImage()
            case .save: self?.saveImage()
            case .openEditor: self?.handoffToEditor()
            case .resetTransform:
                self?.resetZoom()
                self?.resetOpacity()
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
            let rawX = fit < 0.999 ? (anchorRect.midX - baseContentSize.width / 2) : anchorRect.minX
            let rawY = fit < 0.999 ? (anchorRect.midY - baseContentSize.height / 2) : anchorRect.minY
            setFrameOrigin(NSPoint(
                x: max(sv.minX + 4, min(sv.maxX - baseContentSize.width - 4, rawX)),
                y: max(sv.minY + 4, min(sv.maxY - baseContentSize.height - 4, rawY))
            ))
        } else {
            center()
        }
    }

    private func handoffToEditor() {
        guard let handler = onOpenEditor else { return }
        handler(sourceImage, imageScale)
        close()
    }

    public override var canBecomeKey: Bool { true }

    public override func close() {
        (contentView as? PinnedImageContentView)?.tearDown()
        panelCountProvider = nil
        onCloseAll = nil
        onOpenEditor = nil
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

    public override func magnify(with event: NSEvent) {
        applyPinchZoom(magnification: Double(event.magnification))
    }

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
            let zW = Double(proposedW / baseW)
            let zH = Double(proposedH / baseH)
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

    @discardableResult
    public func copyImageAsync() async -> Bool {
        do {
            try await copyHandler(sourceImage, imageScale)
            lastActionErrorMessage = nil
            (contentView as? PinnedImageContentView)?.showCopySucceeded()
            return true
        } catch {
            let message = "复制失败：\(error.localizedDescription)"
            lastActionErrorMessage = message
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
        guard !isSaving else { return }
        isSaving = true
        let image = sourceImage
        let scale = imageScale
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSaving = false }
            let preferences = self.exportPreferencesProvider?() ?? .fallback
            do {
                if let saveHandler = self.saveHandler {
                    try await saveHandler(image, scale, preferences)
                } else if preferences.usesAutoSaveDirectory, let directory = preferences.directoryURL {
                    _ = try await SecurityScopedBookmarkStore.withScopedAccess(to: directory) { scopedDir in
                        try await ImageOutputService.saveDirectly(
                            image: image,
                            scale: scale,
                            format: preferences.format,
                            quality: preferences.quality,
                            filenameTemplate: preferences.filenameTemplate,
                            directory: scopedDir
                        )
                    }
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
            close()
            return true
        }
        if handleCommandShortcut(with: event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        close()
    }

    public override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 {
            close()
            return
        }
        if flags.contains(.command) {
            _ = handleCommandShortcut(with: event)
            return
        }
        if let chars = event.charactersIgnoringModifiers, chars.count == 1, let key = Int(chars) {
            applyOpacityKey(key)
        }
    }
}

@MainActor
public final class PinnedWindowManager: NSObject, NSWindowDelegate {
    private var panels: [PinnedImagePanel] = []
    public var exportPreferencesProvider: () -> PinnedExportPreferences = { .fallback }
    public var onOpenInEditor: ((CGImage, Double) -> Void)?
    public var onAllPanelsClosed: (() -> Void)?
    public var onPanelCountChanged: ((Int) -> Void)?

    public override init() {}

    @discardableResult
    public func pin(image: CGImage, scale: Double) -> PinnedImagePanel {
        present(image: image, scale: scale, anchorRect: nil)
    }

    @discardableResult
    public func present(image: CGImage, scale: Double, anchorRect: NSRect? = nil) -> PinnedImagePanel {
        panels.removeAll { !$0.isVisible }
        let panel = PinnedImagePanel(image: image, scale: scale, anchorRect: anchorRect)
        panel.exportPreferencesProvider = exportPreferencesProvider
        panel.delegate = self
        panel.panelCountProvider = { [weak self] in self?.panels.count ?? 1 }
        panel.onCloseAll = { [weak self] in self?.closeAll() }
        panel.onOpenEditor = { [weak self] img, sc in self?.onOpenInEditor?(img, sc) }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        panels.append(panel)
        onPanelCountChanged?(panels.count)
        return panel
    }

    public var panelCount: Int { panels.count }

    public func closeAll() {
        let hadPanels = !panels.isEmpty
        let current = panels
        panels.removeAll()
        onPanelCountChanged?(0)
        current.forEach { $0.close() }
        if hadPanels { onAllPanelsClosed?() }
    }

    public func windowWillClose(_ notification: Notification) {
        let hadPanels = !panels.isEmpty
        let closing = notification.object as? PinnedImagePanel
        panels.removeAll { $0 === closing || !$0.isVisible }
        onPanelCountChanged?(panels.count)
        if hadPanels && panels.isEmpty { onAllPanelsClosed?() }
    }
}
