import AppKit
import CoreFoundationKit
import CoreGraphics
import SwiftUI
import TranslationKit
import VisionIntelKit
import VisionKit

public enum FloatingToolbarShape: Sendable, Equatable {
    case capsule
    case roundedCard(CGFloat)
}

public struct FloatingToolbar<Content: View>: View {
    private let spacing: CGFloat
    private let horizontalPadding: CGFloat
    private let verticalPadding: CGFloat
    private let shape: FloatingToolbarShape
    private let content: Content

    public init(
        spacing: CGFloat = 4,
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 5,
        shape: FloatingToolbarShape = .capsule,
        @ViewBuilder content: () -> Content
    ) {
        self.spacing = spacing
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.shape = shape
        self.content = content()
    }

    public var body: some View {
        let base = HStack(spacing: spacing) {
            content
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)

        switch shape {
        case .capsule:
            base.glassEffect(.regular, in: .capsule)
        case .roundedCard(let radius):
            base.glassEffect(.regular, in: .rect(cornerRadius: radius))
        }
    }
}

public struct FloatingToolbarButton: View {
    private let symbol: String?
    private let title: String?
    private let help: String
    private let isSelected: Bool
    private let isProminent: Bool
    private let useGlassBackground: Bool
    private let isDisabled: Bool
    private let tint: Color?
    private let width: CGFloat?
    private let height: CGFloat?
    private let horizontalPadding: CGFloat
    private let iconSize: CGFloat
    private let fontSize: CGFloat
    private let iconWeight: Font.Weight?
    private let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        symbol: String? = nil,
        title: String? = nil,
        help: String,
        isSelected: Bool = false,
        isProminent: Bool = false,
        useGlassBackground: Bool = true,
        isDisabled: Bool = false,
        tint: Color? = nil,
        width: CGFloat? = nil,
        height: CGFloat? = 24,
        horizontalPadding: CGFloat = 9,
        iconSize: CGFloat = 13,
        fontSize: CGFloat = 11.5,
        iconWeight: Font.Weight? = nil,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.title = title
        self.help = help
        self.isSelected = isSelected
        self.isProminent = isProminent
        self.useGlassBackground = useGlassBackground
        self.isDisabled = isDisabled
        self.tint = tint
        self.width = width
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.iconSize = iconSize
        self.fontSize = fontSize
        self.iconWeight = iconWeight
        self.action = action
    }

    public var body: some View {
        let labelView = HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: iconSize, weight: resolvedWeight))
            }
            if let title {
                Text(title)
                    .font(.system(size: fontSize, weight: (isSelected || isProminent) ? .semibold : .medium))
            }
        }
        .foregroundStyle(foregroundStyle)
        .padding(.horizontal, width == nil ? horizontalPadding : 0)
        .frame(width: width, height: height)
        .background {
            if isProminent && !useGlassBackground {
                Capsule().fill(tint ?? Color.accentColor)
            } else if isSelected && !isProminent {
                Capsule().fill((tint ?? Color.accentColor).opacity(0.90))
            }
        }
        .contentShape(Capsule())

        let baseButton = Button(action: action) {
            labelView
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(
            reduceMotion ? .easeInOut(duration: 0.2) : .easeInOut(duration: 0.16),
            value: isSelected || isProminent
        )

        if isProminent && useGlassBackground {
            baseButton.glassEffect(.regular.tint(tint ?? .accentColor).interactive(), in: .capsule)
        } else {
            baseButton
        }
    }

    private var resolvedWeight: Font.Weight {
        if let iconWeight {
            return iconWeight
        }
        return (isSelected || isProminent) ? .semibold : .medium
    }

    private var foregroundStyle: AnyShapeStyle {
        if isDisabled {
            return AnyShapeStyle(.primary.opacity(0.28))
        }
        if isProminent || isSelected {
            return AnyShapeStyle(.white)
        }
        if let tint {
            return AnyShapeStyle(tint)
        }
        return AnyShapeStyle(.primary)
    }
}

public struct FloatingToolbarMenu<MenuContent: View>: View {
    private let title: String
    private let help: String
    @ViewBuilder private let menuContent: () -> MenuContent

    public init(title: String, help: String, @ViewBuilder content: @escaping () -> MenuContent) {
        self.title = title
        self.help = help
        self.menuContent = content
    }

    public var body: some View {
        Menu {
            menuContent()
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
        .accessibilityLabel(help)
    }
}

public struct FloatingToolbarDivider: View {
    private let height: CGFloat
    private let horizontalPadding: CGFloat

    public init(height: CGFloat = 16, horizontalPadding: CGFloat = 2) {
        self.height = height
        self.horizontalPadding = horizontalPadding
    }

    public var body: some View {
        Divider()
            .frame(height: height)
            .padding(.horizontal, horizontalPadding)
    }
}

public struct ImageIntelligenceActionBar: View {
    @ObservedObject var store: ImageIntelligenceStore
    let isTranslationMode: Bool
    var isAnalyzingLiveText = false
    let onToggleTranslation: () -> Void
    let onCopyFullText: () -> Void
    let onSelectDirection: (TranslationDirection) -> Void
    let onDownloadLanguagePack: () -> Void
    var onOpenEditor: (() -> Void)?
    var onClose: (() -> Void)?

    public init(
        store: ImageIntelligenceStore,
        isTranslationMode: Bool,
        isAnalyzingLiveText: Bool = false,
        onToggleTranslation: @escaping () -> Void,
        onCopyFullText: @escaping () -> Void,
        onSelectDirection: @escaping (TranslationDirection) -> Void,
        onDownloadLanguagePack: @escaping () -> Void,
        onOpenEditor: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.store = store
        self.isTranslationMode = isTranslationMode
        self.isAnalyzingLiveText = isAnalyzingLiveText
        self.onToggleTranslation = onToggleTranslation
        self.onCopyFullText = onCopyFullText
        self.onSelectDirection = onSelectDirection
        self.onDownloadLanguagePack = onDownloadLanguagePack
        self.onOpenEditor = onOpenEditor
        self.onClose = onClose
    }

    public var body: some View {
        HStack(spacing: 6) {
            if isTranslationMode {
                if store.isRunning {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("翻译中…").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                } else if store.downloadSource != nil && store.downloadTarget != nil {
                    FloatingToolbarButton(
                        symbol: "arrow.down.circle",
                        title: "下载语言包",
                        help: store.errorMessage ?? "下载系统离线语言包",
                        isSelected: true,
                        tint: .accentColor,
                        iconSize: 12,
                        action: onDownloadLanguagePack
                    )
                } else if let error = store.errorMessage, store.blocks.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 12))
                        Text("暂无可译文字").font(.system(size: 11.5))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .help(error)
                } else {
                    FloatingToolbarMenu(title: directionLabel, help: "切换翻译方向") {
                        directionOption("自动识别", dir: .automatic)
                        directionOption("英 → 中", dir: .englishToChinese)
                        directionOption("中 → 英", dir: .chineseToEnglish)
                    }
                    FloatingToolbarDivider(height: 16, horizontalPadding: 0)
                    let copiedText = store.lastCopiedKind == .fullTranslation || store.lastCopiedKind == .block
                    FloatingToolbarButton(
                        symbol: copiedText ? "checkmark" : "doc.on.doc",
                        title: copiedText ? "已复制" : "复制译文",
                        help: "复制全部译文（也可直接点击图上某一段单段复制）",
                        isDisabled: store.translatedText.isEmpty,
                        tint: copiedText ? .green : nil,
                        iconSize: 12
                    ) {
                        store.copyFullTranslatedText()
                    }
                    FloatingToolbarDivider(height: 16, horizontalPadding: 0)
                    FloatingToolbarButton(
                        symbol: "eye",
                        title: "原文",
                        help: store.showingOriginal ? "切回译文视图" : "按住/点按对照原文",
                        isSelected: store.showingOriginal,
                        iconSize: 12
                    ) {
                        store.showingOriginal.toggle()
                    }
                }
            } else {
                if isAnalyzingLiveText {
                    ProgressView().controlSize(.mini).help("正在识别图中文字…")
                }
                FloatingToolbarButton(
                    symbol: "translate",
                    title: "翻译",
                    help: "将图中文字就地翻译",
                    isSelected: false,
                    iconSize: 12,
                    action: onToggleTranslation
                )
                FloatingToolbarDivider(height: 16, horizontalPadding: 0)
                let copied = store.lastCopiedKind == .fullSource
                FloatingToolbarButton(
                    symbol: copied ? "checkmark" : "doc.on.doc",
                    title: copied ? "已复制" : "复制全文",
                    help: "复制图中全部文字（也可直接在图上拖选）",
                    tint: copied ? .green : nil,
                    iconSize: 12,
                    action: onCopyFullText
                )
            }

            if onOpenEditor != nil || onClose != nil {
                FloatingToolbarDivider(height: 16, horizontalPadding: 0)
                if let onOpenEditor {
                    FloatingToolbarButton(
                        symbol: "slider.horizontal.3",
                        help: "在编辑器中标注",
                        width: 26,
                        height: 24,
                        iconSize: 12.5,
                        action: onOpenEditor
                    )
                }
                if let onClose {
                    FloatingToolbarButton(
                        symbol: "xmark",
                        help: "关闭 (Esc)",
                        width: 26,
                        height: 24,
                        iconSize: 12.5,
                        action: onClose
                    )
                }
            }
        }
    }

    private var directionLabel: String {
        switch store.direction {
        case .automatic: "自动"
        case .englishToChinese: "英→中"
        case .chineseToEnglish: "中→英"
        }
    }

    @ViewBuilder
    private func directionOption(_ title: String, dir: TranslationDirection) -> some View {
        Button {
            onSelectDirection(dir)
        } label: {
            if store.direction == dir {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

@MainActor
public enum QuickFeedbackToastPanel {
    private static var panel: NSPanel?
    private static var hideTask: Task<Void, Never>?

    public static func show(
        message: String,
        symbol: String = "checkmark.circle.fill",
        isError: Bool = false,
        duration: Duration = .seconds(1.4)
    ) {
        hideTask?.cancel()
        let content = QuickToastView(message: message, symbol: symbol, isError: isError)
        let hosting = NSHostingView(rootView: content)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize

        let win: NSPanel
        if let existing = panel {
            win = existing
        } else {
            let created = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.ignoresMouseEvents = true
            panel = created
            win = created
        }

        win.contentView = hosting
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = NSPoint(x: vf.midX - size.width / 2, y: vf.maxY - size.height - 28)
        win.setFrame(NSRect(origin: origin, size: size), display: true)
        win.alphaValue = 1
        win.orderFrontRegardless()

        hideTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            win.orderOut(nil)
        }
    }
}

private struct QuickToastView: View {
    let message: String
    let symbol: String
    let isError: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isError ? Color.orange : Color.green)
            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(6)
        .fixedSize()
    }
}

@MainActor
public final class LiveTextOverlayController {
    private var overlayView: ImageAnalysisOverlayView?
    private var analyzedImageFingerprint: CGImageContentFingerprint?
    private var analyzeTask: Task<Void, Never>?

    public init() {}

    public func sync(
        in hostView: NSView,
        below anchorView: NSView? = nil,
        frame: NSRect? = nil,
        active: Bool,
        image: CGImage,
        delegate: ImageAnalysisOverlayViewDelegate,
        onAnalyzingChange: ((Bool) -> Void)? = nil
    ) {
        guard active, LiveTextService.isSupported else {
            analyzeTask?.cancel()
            analyzeTask = nil
            overlayView?.resetSelection()
            overlayView?.isHidden = true
            onAnalyzingChange?(false)
            return
        }
        let overlay: ImageAnalysisOverlayView
        if let existing = overlayView {
            overlay = existing
        } else {
            let created = ImageAnalysisOverlayView(frame: frame ?? hostView.bounds)
            created.delegate = delegate
            created.preferredInteractionTypes = [.textSelection]
            if let anchorView {
                hostView.addSubview(created, positioned: .below, relativeTo: anchorView)
            } else {
                hostView.addSubview(created)
            }
            overlayView = created
            overlay = created
        }
        if let frame {
            overlay.autoresizingMask = []
            overlay.frame = frame
        } else {
            overlay.autoresizingMask = [.width, .height]
            overlay.frame = hostView.bounds
        }
        overlay.isHidden = false
        let imageFingerprint = CGImageContentFingerprint.forSession(image)
        guard analyzedImageFingerprint != imageFingerprint else { return }
        analyzedImageFingerprint = imageFingerprint
        analyzeTask?.cancel()
        onAnalyzingChange?(true)
        analyzeTask = Task { @MainActor [weak self, weak overlay] in
            defer { onAnalyzingChange?(false) }
            guard let analysis = try? await LiveTextService.analyze(image: image),
                  !Task.isCancelled,
                  self?.analyzedImageFingerprint == imageFingerprint else { return }
            overlay?.analysis = analysis
        }
    }

    public func tearDown() {
        analyzeTask?.cancel()
        analyzeTask = nil
        analyzedImageFingerprint = nil
        overlayView?.removeFromSuperview()
        overlayView = nil
    }
}
