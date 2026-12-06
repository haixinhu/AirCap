import AppKit
import Combine
import Foundation
import SwiftUI
import TranslationKit
import VisionIntelKit
import VisionKit

public enum PinnedInitialMode: Sendable, Equatable { case standard, liveText, translation }

public struct PinnedImageState: Sendable, Equatable {
    public private(set) var zoom = 1.0, opacity = 1.0
    public init() {}
    public mutating func applyScrollZoom(delta: Double) { zoom = min(4, max(0.2, zoom * (1 - delta * 0.08))) }
    public mutating func applyOpacityKey(_ key: Int) { if (1...9).contains(key) { opacity = Double(key) / 10.0 } }
    public mutating func resetZoom() { zoom = 1.0 }
    public mutating func resetOpacity() { opacity = 1.0 }
    public var shouldShowShadow: Bool { opacity >= 0.99 }
}

private final class PinnedImageContentView: NSView, ImageAnalysisOverlayViewDelegate {
    enum Action { case copy, save, resetZoom, resetOpacity, toggleIntelligence, toggleLiveText, toggleTranslation, openEditor, close, closeAll }

    private let image: NSImage
    private let cgImage: CGImage
    private let intelligenceStore: ImageIntelligenceStore
    private let hasOpenEditor: () -> Bool
    private let onAction: (Action) -> Void
    private let overlayGlass = NSGlassEffectView()
    private let intelligenceButton = NSButton(), copyButton = NSButton(), closeButton = NSButton()
    private let liveTextController = LiveTextOverlayController()
    private var hoverTrackingArea: NSTrackingArea?, hoveredBlockID: UUID?
    private(set) var isLiveTextActive = false, isTranslationActive = false

    init(image: NSImage, cgImage: CGImage, intelligenceStore: ImageIntelligenceStore, hasOpenEditor: @escaping () -> Bool, onAction: @escaping (Action) -> Void) {
        self.image = image; self.cgImage = cgImage; self.intelligenceStore = intelligenceStore; self.hasOpenEditor = hasOpenEditor; self.onAction = onAction
        super.init(frame: .zero)
        overlayGlass.style = .regular; overlayGlass.cornerRadius = 14; overlayGlass.alphaValue = 0; overlayGlass.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView(); container.translatesAutoresizingMaskIntoConstraints = false; overlayGlass.contentView = container
        let specs: [(NSButton, String, String, Selector)] = [
            (intelligenceButton, "text.viewfinder", "文字识别与翻译 (T)", #selector(toggleIntelligenceTapped)),
            (copyButton, "doc.on.doc", "复制图片 (⌘C)", #selector(copyTapped)),
            (closeButton, "xmark", "取消置顶 (Esc / 双击)", #selector(closeTapped))
        ]
        for (i, (btn, sym, tip, sel)) in specs.enumerated() {
            btn.isBordered = true; btn.bezelStyle = .accessoryBarAction; btn.image = NSImage(systemSymbolName: sym, accessibilityDescription: tip)
            btn.symbolConfiguration = .init(pointSize: 11.5, weight: .semibold); btn.contentTintColor = .labelColor
            btn.toolTip = tip; btn.target = self; btn.action = sel; btn.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(btn)
            NSLayoutConstraint.activate([btn.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: CGFloat(4 + i * 28)), btn.centerYAnchor.constraint(equalTo: container.centerYAnchor), btn.widthAnchor.constraint(equalToConstant: 24), btn.heightAnchor.constraint(equalToConstant: 24)])
        }
        addSubview(overlayGlass)
        NSLayoutConstraint.activate([overlayGlass.topAnchor.constraint(equalTo: topAnchor, constant: 8), overlayGlass.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), overlayGlass.heightAnchor.constraint(equalToConstant: 28), overlayGlass.widthAnchor.constraint(equalToConstant: 88)])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { !isLiveTextActive }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas(); if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard bounds.width >= 80, bounds.height >= 40 else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.14; overlayGlass.animator().alphaValue = 1 }
    }

    override func mouseMoved(with event: NSEvent) {
        guard isTranslationActive, !intelligenceStore.showingOriginal, !intelligenceStore.blocks.isEmpty else {
            if hoveredBlockID != nil { hoveredBlockID = nil; window?.invalidateCursorRects(for: self); needsDisplay = true }; return
        }
        let hit = TranslationOverlayRenderer.hitTest(at: convert(event.locationInWindow, from: nil), blocks: intelligenceStore.blocks, in: bounds)
        if hit?.id != hoveredBlockID { hoveredBlockID = hit?.id; window?.invalidateCursorRects(for: self); needsDisplay = true }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredBlockID != nil { hoveredBlockID = nil; needsDisplay = true }
        guard !isLiveTextActive && !isTranslationActive else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.16; overlayGlass.animator().alphaValue = 0 }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.imageInterpolation = .high; image.draw(in: bounds)
        if isTranslationActive, !intelligenceStore.showingOriginal, !intelligenceStore.blocks.isEmpty {
            TranslationOverlayRenderer.draw(blocks: intelligenceStore.blocks, in: bounds, hoveredID: hoveredBlockID)
        }
        if isLiveTextActive || isTranslationActive {
            NSColor.controlAccentColor.withAlphaComponent(0.9).setStroke()
            let b = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1)); b.lineWidth = 2; b.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isLiveTextActive else { return }
        if isTranslationActive, !intelligenceStore.showingOriginal, !intelligenceStore.blocks.isEmpty,
           let hit = TranslationOverlayRenderer.hitTest(at: convert(event.locationInWindow, from: nil), blocks: intelligenceStore.blocks, in: bounds) {
            intelligenceStore.copyBlock(hit); return
        }
        if event.clickCount == 2 { onAction(.close); return }
        window?.makeKeyAndOrderFront(nil); window?.performDrag(with: event)
    }

    override func resetCursorRects() {
        if isTranslationActive && hoveredBlockID != nil { addCursorRect(bounds, cursor: .pointingHand) }
        else if !isLiveTextActive { addCursorRect(bounds, cursor: .openHand) }
    }

    func setMode(liveText: Bool, translation: Bool) {
        isLiveTextActive = liveText; isTranslationActive = translation
        if !translation { hoveredBlockID = nil }
        let intelActive = liveText || translation
        intelligenceButton.contentTintColor = intelActive ? .controlAccentColor : .labelColor
        if intelActive { overlayGlass.alphaValue = (bounds.width >= 80 && bounds.height >= 40) ? 1 : 0 }
        liveTextController.sync(in: self, below: overlayGlass, active: liveText, image: cgImage, delegate: self)
        window?.invalidateCursorRects(for: self); needsDisplay = true
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        var items: [(String?, String?, Selector?)] = [
            ((isLiveTextActive || isTranslationActive) ? "关闭文字与翻译 (T)" : "文字识别与翻译 (T)", "text.viewfinder", #selector(toggleIntelligenceTapped)),
            (isTranslationActive ? "切换回原文（实况选字）" : "原图翻译", "translate", #selector(toggleTranslationTapped))
        ]
        if hasOpenEditor() { items.append(("在编辑器中标注", "slider.horizontal.3", #selector(openEditorTapped))) }
        items += [
            (nil, nil, nil), ("复制图片", "doc.on.doc", #selector(copyTapped)), ("保存 PNG…", "square.and.arrow.down", #selector(saveTapped)),
            (nil, nil, nil), ("重置尺寸 (100%)", "arrow.up.left.and.arrow.down.right", #selector(resetZoomTapped)), ("恢复不透明 (100%)", "circle.lefthalf.filled", #selector(resetOpacityTapped)),
            (nil, nil, nil), ("取消置顶 (Esc)", "xmark.circle", #selector(closeTapped)), ("关闭全部置顶", "pin.slash", #selector(closeAllTapped))
        ]
        for (title, sym, act) in items {
            guard let title, let sym, let act else { menu.addItem(.separator()); continue }
            let item = NSMenuItem(title: title, action: act, keyEquivalent: "")
            item.target = self; item.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil); item.preferredImageVisibility = .visible
            menu.addItem(item)
        }
        return menu
    }

    @objc private func copyTapped() {
        onAction(.copy); copyButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已复制"); copyButton.contentTintColor = .systemGreen
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制图片"); self?.copyButton.contentTintColor = .labelColor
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
    public var onCloseAll: (() -> Void)?
    public var onOpenEditor: ((CGImage, Double) -> Void)?

    public convenience init(image: CGImage, scale: Double) { self.init(image: image, scale: scale, anchorRect: nil, mode: .standard) }

    public init(image: CGImage, scale: Double, anchorRect: NSRect?, mode: PinnedInitialMode) {
        self.sourceImage = image; self.imageScale = scale; self.initialMode = mode
        let logical = NSSize(width: Double(image.width) / max(scale, 0.01), height: Double(image.height) / max(scale, 0.01))
        let sv = NSScreen.screens.first { scr in anchorRect.map { $0.intersects(scr.visibleFrame) } ?? false }?.visibleFrame
            ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let fit = min(1, (anchorRect != nil ? sv.width * 0.82 : 720) / max(logical.width, 1), (anchorRect != nil ? sv.height * 0.78 : 480) / max(logical.height, 1))
        baseContentSize = NSSize(width: logical.width * fit, height: logical.height * fit)

        super.init(contentRect: NSRect(origin: .zero, size: baseContentSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; hidesOnDeactivate = false
        isMovable = true; isMovableByWindowBackground = true; acceptsMouseMovedEvents = true; hasShadow = true

        contentView = PinnedImageContentView(image: NSImage(cgImage: image, size: logical), cgImage: image, intelligenceStore: intelligenceStore, hasOpenEditor: { [weak self] in self?.onOpenEditor != nil }) { [weak self] in
            switch $0 {
            case .copy: self?.copyImage(); case .save: self?.saveImage(); case .resetZoom: self?.resetZoom(); case .resetOpacity: self?.resetOpacity()
            case .toggleIntelligence: self?.toggleIntelligence()
            case .toggleLiveText: self?.toggleLiveText(); case .toggleTranslation: self?.toggleTranslation()
            case .openEditor: self?.handoffToEditor()
            case .close: self?.close(); case .closeAll: self?.onCloseAll?()
            }
        }
        if let anchorRect, !anchorRect.isEmpty {
            setFrameOrigin(NSPoint(x: max(sv.minX + 12, min(sv.maxX - baseContentSize.width - 12, anchorRect.midX - baseContentSize.width / 2)),
                                   y: max(sv.minY + 56, min(sv.maxY - baseContentSize.height - 12, anchorRect.midY - baseContentSize.height / 2))))
        } else { center() }

        Publishers.Merge3(intelligenceStore.$blocks.map { _ in () }, intelligenceStore.$showingOriginal.map { _ in () }, intelligenceStore.$isRunning.map { _ in () })
            .receive(on: RunLoop.main).sink { [weak self] in self?.contentView?.needsDisplay = true; self?.repositionChildBar() }.store(in: &cancellables)
        if mode == .liveText { setMode(liveText: true, translation: false) }
        else if mode == .translation { setMode(liveText: false, translation: true) }
    }

    public func toggleIntelligence() { setMode(liveText: !(isLiveTextActive || isTranslationActive), translation: false) }
    public func toggleLiveText() { setMode(liveText: !isLiveTextActive, translation: false) }
    public func toggleTranslation() { setMode(liveText: false, translation: !isTranslationActive) }
    private func handoffToEditor() {
        guard let handler = onOpenEditor else { return }
        let img = exportableImage(), scale = imageScale
        if initialMode != .standard { close() }
        handler(img, scale)
    }

    private func setMode(liveText: Bool, translation: Bool) {
        isLiveTextActive = liveText; isTranslationActive = translation && !liveText
        (contentView as? PinnedImageContentView)?.setMode(liveText: isLiveTextActive, translation: isTranslationActive)
        syncChildBar()
        if isTranslationActive { let img = sourceImage; Task { [weak self] in await self?.intelligenceStore.translateImage(img) } }
    }

    public override var canBecomeKey: Bool { true }
    public override func setFrame(_ frameRect: NSRect, display flag: Bool, animate animateFlag: Bool) { super.setFrame(frameRect, display: flag, animate: animateFlag); repositionChildBar() }
    public override func close() {
        if let child = childBarPanel { removeChildWindow(child); child.close(); childBarPanel = nil }
        super.close()
    }
    public override func scrollWheel(with event: NSEvent) { applyScrollZoom(delta: event.scrollingDeltaY) }

    public func applyScrollZoom(delta: Double) { state.applyScrollZoom(delta: delta); applyZoomFrame() }
    public func resetZoom() { state.resetZoom(); applyZoomFrame() }
    private func applyZoomFrame() {
        let size = NSSize(width: baseContentSize.width * state.zoom, height: baseContentSize.height * state.zoom)
        setFrame(NSRect(origin: NSPoint(x: frame.origin.x, y: frame.maxY - size.height), size: size), display: true, animate: false)
    }

    public func resetOpacity() { state.resetOpacity(); alphaValue = state.opacity; hasShadow = state.shouldShowShadow }
    public func applyOpacityKey(_ key: Int) { state.applyOpacityKey(key); alphaValue = state.opacity; hasShadow = state.shouldShowShadow }

    private func exportableImage() -> CGImage {
        (isTranslationActive && !intelligenceStore.showingOriginal && !intelligenceStore.blocks.isEmpty)
            ? ((try? TranslationOverlayRenderer.renderCompositeImage(base: sourceImage, blocks: intelligenceStore.blocks)) ?? sourceImage)
            : sourceImage
    }

    public func copyImage() {
        let image = exportableImage(), scale = imageScale
        if isTranslationActive && !intelligenceStore.showingOriginal && !intelligenceStore.blocks.isEmpty { intelligenceStore.markTranslatedImageCopied() }
        Task { @MainActor in try? await ImageOutputService.copyToPasteboard(image: image, scale: scale) }
    }

    public func saveImage() {
        let image = exportableImage(), scale = imageScale
        Task { @MainActor in _ = try? await ImageOutputService.saveWithPanel(image: image, scale: scale) }
    }

    public override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 {
            if initialMode == .standard && (isLiveTextActive || isTranslationActive) { setMode(liveText: false, translation: false) } else { close() }
            return
        }
        guard !flags.contains(.command) else {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w": close(); case "c": copyImage(); case "s": saveImage(); default: break
            }
            return
        }
        if event.charactersIgnoringModifiers?.lowercased() == "t" { toggleIntelligence(); return }
        if let chars = event.charactersIgnoringModifiers, chars.count == 1, let key = Int(chars) { applyOpacityKey(key) }
    }

    private func syncChildBar() {
        guard isLiveTextActive || isTranslationActive else {
            if let child = childBarPanel { removeChildWindow(child); child.close(); childBarPanel = nil }
            return
        }
        let barView = ImageIntelligenceActionBar(
            store: intelligenceStore, isTranslationMode: isTranslationActive,
            onToggleTranslation: { [weak self] in guard let self else { return }; self.setMode(liveText: self.isTranslationActive, translation: !self.isTranslationActive) },
            onCopyFullText: { [weak self] in guard let self else { return }; Task { await self.intelligenceStore.copyFullSourceText(from: self.sourceImage) } },
            onSelectDirection: { [weak self] dir in guard let self else { return }; Task { await self.intelligenceStore.setDirection(dir, image: self.sourceImage) } },
            onDownloadLanguagePack: { [weak self] in guard let self else { return }; Task { await self.intelligenceStore.prepareTranslationDownload(image: self.sourceImage) } },
            onOpenEditor: onOpenEditor == nil ? nil : { [weak self] in self?.handoffToEditor() },
            onClose: { [weak self] in guard let self else { return }; if self.initialMode == .standard { self.setMode(liveText: false, translation: false) } else { self.close() } }
        )
        .padding(.horizontal, 10).padding(.vertical, 5).glassEffect(.regular, in: .capsule).padding(4).fixedSize()

        if let child = childBarPanel, let hosting = child.contentView as? NSHostingView<AnyView> {
            hosting.rootView = AnyView(barView); repositionChildBar(); return
        }
        let hosting = NSHostingView(rootView: AnyView(barView)); hosting.wantsLayer = true; hosting.layer?.backgroundColor = NSColor.clear.cgColor
        let bar = NSPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        bar.isOpaque = false; bar.backgroundColor = .clear; bar.hasShadow = true; bar.level = .floating
        bar.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]; bar.contentView = hosting
        childBarPanel = bar; addChildWindow(bar, ordered: .above); repositionChildBar(); bar.orderFrontRegardless()
    }

    private func repositionChildBar() {
        guard let childBarPanel, let hosting = childBarPanel.contentView else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize, sv = (screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let x = max(sv.minX + 8, min(sv.maxX - size.width - 8, frame.midX - size.width / 2))
        var y = frame.minY - size.height - 8; if y < sv.minY + 8 { y = min(sv.maxY - size.height - 8, frame.maxY + 8) }
        childBarPanel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }
}

@MainActor
public final class PinnedWindowManager: NSObject, NSWindowDelegate {
    private var panels: [PinnedImagePanel] = []
    public var onOpenInEditor: ((CGImage, Double) -> Void)?
    public var onAllPanelsClosed: (() -> Void)?
    public override init() {}
    @discardableResult public func pin(image: CGImage, scale: Double) -> PinnedImagePanel { present(image: image, scale: scale, anchorRect: nil, mode: .standard) }
    @discardableResult public func present(image: CGImage, scale: Double, anchorRect: NSRect? = nil, mode: PinnedInitialMode = .standard) -> PinnedImagePanel {
        panels.removeAll { !$0.isVisible }
        let panel = PinnedImagePanel(image: image, scale: scale, anchorRect: anchorRect, mode: mode)
        panel.delegate = self; panel.onCloseAll = { [weak self] in self?.closeAll() }
        panel.onOpenEditor = { [weak self] img, sc in self?.onOpenInEditor?(img, sc) }
        panel.makeKeyAndOrderFront(nil); panel.orderFrontRegardless(); panels.append(panel); return panel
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
