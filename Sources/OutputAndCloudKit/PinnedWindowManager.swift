import AppKit
import Foundation
import VisionIntelKit
import VisionKit

public struct PinnedImageState: Sendable, Equatable {
    public private(set) var zoom = 1.0
    public private(set) var opacity = 1.0

    public init() {}

    public mutating func applyScrollZoom(delta: Double) {
        zoom = min(4, max(0.2, zoom * (1 - delta * 0.08)))
    }

    public mutating func applyOpacityKey(_ key: Int) {
        guard (1...9).contains(key) else { return }
        opacity = Double(key) / 10.0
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

private final class PinnedImageContentView: NSView, ImageAnalysisOverlayViewDelegate {
    private let image: NSImage
    private let cgImage: CGImage
    private let onCopy: () -> Void
    private let onSave: () -> Void
    private let onResetZoom: () -> Void
    private let onResetOpacity: () -> Void
    private let onToggleLiveText: () -> Void
    private let onTranslateText: (String) -> Void
    private let onTranslateImage: () -> Void
    private let onClose: () -> Void
    private let onCloseAll: () -> Void

    private let overlayGlass = NSGlassEffectView()
    private let liveTextButton = NSButton()
    private let copyButton = NSButton()
    private let closeButton = NSButton()
    private var hoverTrackingArea: NSTrackingArea?
    private var liveTextOverlay: ImageAnalysisOverlayView?
    private var liveTextTask: Task<Void, Never>?
    private var hasAnalyzed = false
    private(set) var isLiveTextActive = false

    init(
        image: NSImage,
        cgImage: CGImage,
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onResetZoom: @escaping () -> Void,
        onResetOpacity: @escaping () -> Void,
        onToggleLiveText: @escaping () -> Void,
        onTranslateText: @escaping (String) -> Void,
        onTranslateImage: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onCloseAll: @escaping () -> Void
    ) {
        self.image = image
        self.cgImage = cgImage
        self.onCopy = onCopy
        self.onSave = onSave
        self.onResetZoom = onResetZoom
        self.onResetOpacity = onResetOpacity
        self.onToggleLiveText = onToggleLiveText
        self.onTranslateText = onTranslateText
        self.onTranslateImage = onTranslateImage
        self.onClose = onClose
        self.onCloseAll = onCloseAll
        super.init(frame: .zero)
        configureOverlay()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var mouseDownCanMoveWindow: Bool { !isLiveTextActive }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func configureOverlay() {
        overlayGlass.style = .regular
        overlayGlass.cornerRadius = 14
        overlayGlass.alphaValue = 0
        overlayGlass.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        overlayGlass.contentView = container

        configureIconButton(liveTextButton, symbol: "text.viewfinder", tooltip: "实况选字 (T)", action: #selector(toggleLiveTextTapped))
        configureIconButton(copyButton, symbol: "doc.on.doc", tooltip: "复制图片 (⌘C)", action: #selector(copyTapped))
        configureIconButton(closeButton, symbol: "xmark", tooltip: "取消置顶 (Esc / 双击)", action: #selector(closeTapped))

        let buttons = [liveTextButton, copyButton, closeButton]
        for (index, button) in buttons.enumerated() {
            container.addSubview(button)
            NSLayoutConstraint.activate([
                button.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: CGFloat(4 + index * 28)),
                button.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 24),
                button.heightAnchor.constraint(equalToConstant: 24)
            ])
        }
        addSubview(overlayGlass)

        NSLayoutConstraint.activate([
            overlayGlass.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            overlayGlass.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            overlayGlass.heightAnchor.constraint(equalToConstant: 28),
            overlayGlass.widthAnchor.constraint(equalToConstant: 88)
        ])
    }

    private func configureIconButton(
        _ button: NSButton,
        symbol: String,
        tooltip: String,
        action: Selector
    ) {
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
        button.contentTintColor = .labelColor
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard bounds.width >= 76, bounds.height >= 40 else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            overlayGlass.animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard !isLiveTextActive else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            overlayGlass.animator().alphaValue = 0
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: bounds)
        if isLiveTextActive {
            NSColor.controlAccentColor.withAlphaComponent(0.9).setStroke()
            let border = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            border.lineWidth = 2
            border.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isLiveTextActive else { return }
        if event.clickCount == 2 {
            onClose()
            return
        }
        window?.makeKeyAndOrderFront(nil)
        window?.performDrag(with: event)
    }

    override func resetCursorRects() {
        if !isLiveTextActive {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    func setLiveTextActive(_ active: Bool) {
        isLiveTextActive = active
        liveTextButton.contentTintColor = active ? .controlAccentColor : .labelColor
        window?.invalidateCursorRects(for: self)
        needsDisplay = true

        guard active, LiveTextService.isSupported else {
            liveTextTask?.cancel()
            liveTextTask = nil
            liveTextOverlay?.resetSelection()
            liveTextOverlay?.isHidden = true
            return
        }

        overlayGlass.alphaValue = 1

        let overlay: ImageAnalysisOverlayView
        if let existing = liveTextOverlay {
            overlay = existing
        } else {
            let created = ImageAnalysisOverlayView(frame: bounds)
            created.delegate = self
            created.autoresizingMask = [.width, .height]
            created.preferredInteractionTypes = [.textSelection]
            addSubview(created, positioned: .below, relativeTo: overlayGlass)
            liveTextOverlay = created
            overlay = created
        }
        overlay.frame = bounds
        overlay.isHidden = false

        guard !hasAnalyzed else { return }
        hasAnalyzed = true
        let targetImage = cgImage
        liveTextTask?.cancel()
        liveTextTask = Task { @MainActor [weak overlay] in
            guard let analysis = try? await LiveTextService.analyze(image: targetImage),
                  !Task.isCancelled else { return }
            overlay?.analysis = analysis
        }
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func overlayView(
        _ overlayView: ImageAnalysisOverlayView,
        updatedMenuFor menu: NSMenu,
        for event: NSEvent,
        at point: CGPoint
    ) -> NSMenu {
        guard overlayView.hasActiveTextSelection else { return menu }
        let item = NSMenuItem(
            title: "用轻截翻译",
            action: #selector(translateSelectedTapped),
            keyEquivalent: ""
        )
        item.target = self
        item.image = NSImage(systemSymbolName: "translate", accessibilityDescription: nil)
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let items: [(title: String?, symbol: String?, action: Selector?)] = [
            (isLiveTextActive ? "退出实况选字 (T)" : "实况选字 (T)", "text.viewfinder", #selector(toggleLiveTextTapped)),
            ("翻译图片", "translate", #selector(translateImageTapped)),
            (nil, nil, nil),
            ("复制图片", "doc.on.doc", #selector(copyTapped)),
            ("保存 PNG…", "square.and.arrow.down", #selector(saveTapped)),
            (nil, nil, nil),
            ("重置尺寸 (100%)", "arrow.up.left.and.arrow.down.right", #selector(resetZoomTapped)),
            ("恢复不透明 (100%)", "circle.lefthalf.filled", #selector(resetOpacityTapped)),
            (nil, nil, nil),
            ("取消置顶 (Esc)", "xmark.circle", #selector(closeTapped)),
            ("关闭全部置顶", "pin.slash", #selector(closeAllTapped))
        ]
        for spec in items {
            guard let title = spec.title, let symbol = spec.symbol, let action = spec.action else {
                menu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.preferredImageVisibility = .visible
            menu.addItem(item)
        }
        return menu
    }

    @objc private func copyTapped() {
        onCopy()
        copyButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已复制")
        copyButton.contentTintColor = .systemGreen
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制图片")
            self?.copyButton.contentTintColor = .labelColor
        }
    }

    @objc private func toggleLiveTextTapped() { onToggleLiveText() }
    @objc private func translateImageTapped() { onTranslateImage() }
    @objc private func translateSelectedTapped() {
        if let text = liveTextOverlay?.selectedText, !text.isEmpty {
            onTranslateText(text)
        }
    }
    @objc private func saveTapped() { onSave() }
    @objc private func resetZoomTapped() { onResetZoom() }
    @objc private func resetOpacityTapped() { onResetOpacity() }
    @objc private func closeTapped() { onClose() }
    @objc private func closeAllTapped() { onCloseAll() }
}

public final class PinnedImagePanel: NSPanel {
    public private(set) var state = PinnedImageState()
    public private(set) var isLiveTextActive = false
    private let baseContentSize: NSSize
    private let sourceImage: CGImage
    private let imageScale: Double
    public var onCloseAll: (() -> Void)?
    public var onTranslateText: ((String, NSRect) -> Void)?
    public var onTranslateImage: ((CGImage, NSRect) -> Void)?

    public init(image: CGImage, scale: Double) {
        self.sourceImage = image
        self.imageScale = scale
        let logical = NSSize(
            width: Double(image.width) / max(scale, 0.01),
            height: Double(image.height) / max(scale, 0.01)
        )
        let fit = min(1, 720 / max(logical.width, 1), 480 / max(logical.height, 1))
        baseContentSize = NSSize(width: logical.width * fit, height: logical.height * fit)
        super.init(
            contentRect: NSRect(origin: .zero, size: baseContentSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        isMovable = true
        isMovableByWindowBackground = true
        acceptsMouseMovedEvents = true
        hasShadow = true

        contentView = PinnedImageContentView(
            image: NSImage(cgImage: image, size: logical),
            cgImage: image,
            onCopy: { [weak self] in self?.copyImage() },
            onSave: { [weak self] in self?.saveImage() },
            onResetZoom: { [weak self] in self?.resetZoom() },
            onResetOpacity: { [weak self] in self?.resetOpacity() },
            onToggleLiveText: { [weak self] in self?.toggleLiveText() },
            onTranslateText: { [weak self] text in
                guard let self else { return }
                self.onTranslateText?(text, self.frame)
            },
            onTranslateImage: { [weak self] in
                guard let self else { return }
                self.onTranslateImage?(self.sourceImage, self.frame)
            },
            onClose: { [weak self] in self?.close() },
            onCloseAll: { [weak self] in self?.onCloseAll?() }
        )
        center()
    }

    public func toggleLiveText() {
        isLiveTextActive.toggle()
        (contentView as? PinnedImageContentView)?.setLiveTextActive(isLiveTextActive)
    }

    public override var canBecomeKey: Bool { true }

    public override func scrollWheel(with event: NSEvent) {
        applyScrollZoom(delta: event.scrollingDeltaY)
    }

    public func applyScrollZoom(delta: Double) {
        state.applyScrollZoom(delta: delta)
        let size = NSSize(
            width: baseContentSize.width * state.zoom,
            height: baseContentSize.height * state.zoom
        )
        let origin = NSPoint(x: frame.origin.x, y: frame.maxY - size.height)
        setFrame(NSRect(origin: origin, size: size), display: true, animate: false)
    }

    public func resetZoom() {
        state.resetZoom()
        let origin = NSPoint(x: frame.origin.x, y: frame.maxY - baseContentSize.height)
        setFrame(NSRect(origin: origin, size: baseContentSize), display: true, animate: false)
    }

    public func resetOpacity() {
        state.resetOpacity()
        alphaValue = state.opacity
        hasShadow = state.shouldShowShadow
    }

    public func copyImage() {
        let image = sourceImage
        let scale = imageScale
        Task { @MainActor in
            try? await ImageOutputService.copyToPasteboard(image: image, scale: scale)
        }
    }

    public func saveImage() {
        let image = sourceImage
        let scale = imageScale
        Task { @MainActor in
            _ = try? await ImageOutputService.saveWithPanel(image: image, scale: scale)
        }
    }

    public override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 {
            if isLiveTextActive {
                toggleLiveText()
            } else {
                close()
            }
            return
        }
        if !flags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "t" {
            toggleLiveText()
            return
        }
        if flags.contains(.command),
           let keyChar = event.charactersIgnoringModifiers?.lowercased() {
            switch keyChar {
            case "w":
                close()
                return
            case "c":
                copyImage()
                return
            case "s":
                saveImage()
                return
            default:
                break
            }
        }
        guard !flags.contains(.command),
              let characters = event.charactersIgnoringModifiers,
              characters.count == 1,
              let key = Int(characters) else { return }
        applyOpacityKey(key)
    }

    public func applyOpacityKey(_ key: Int) {
        state.applyOpacityKey(key)
        alphaValue = state.opacity
        hasShadow = state.shouldShowShadow
    }
}

@MainActor
public final class PinnedWindowManager: NSObject, NSWindowDelegate {
    private var panels: [PinnedImagePanel] = []
    public var onTranslateText: ((String, NSRect) -> Void)?
    public var onTranslateImage: ((CGImage, NSRect) -> Void)?

    public override init() {}

    @discardableResult
    public func pin(image: CGImage, scale: Double) -> PinnedImagePanel {
        panels.removeAll { !$0.isVisible }
        let panel = PinnedImagePanel(image: image, scale: scale)
        panel.delegate = self
        panel.onCloseAll = { [weak self] in
            self?.closeAll()
        }
        panel.onTranslateText = { [weak self] text, rect in
            self?.onTranslateText?(text, rect)
        }
        panel.onTranslateImage = { [weak self] img, rect in
            self?.onTranslateImage?(img, rect)
        }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        panels.append(panel)
        return panel
    }

    public var panelCount: Int {
        panels.count
    }

    public func closeAll() {
        panels.forEach { $0.close() }
        panels.removeAll()
    }

    public func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? PinnedImagePanel
        panels.removeAll { $0 === closing || !$0.isVisible }
    }
}
