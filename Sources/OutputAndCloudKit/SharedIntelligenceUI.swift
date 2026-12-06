import AppKit
import CoreGraphics
import SwiftUI
import TranslationKit
import VisionIntelKit
import VisionKit

public struct GlassIconButton: View {
    let symbol, help: String
    var isSelected = false, isTintedActive = false, isDisabled = false
    var tint: Color?
    var size: CGFloat = 34, height: CGFloat = 32, iconSize: CGFloat = 15.5
    var namespace: Namespace.ID?
    var id: String?
    let action: () -> Void
    @State private var isHovering = false

    public init(symbol: String, help: String, isSelected: Bool = false, isTintedActive: Bool = false, isDisabled: Bool = false, tint: Color? = nil, size: CGFloat = 34, height: CGFloat = 32, iconSize: CGFloat = 15.5, namespace: Namespace.ID? = nil, id: String? = nil, action: @escaping () -> Void) {
        self.symbol = symbol; self.help = help; self.isSelected = isSelected; self.isTintedActive = isTintedActive
        self.isDisabled = isDisabled; self.tint = tint; self.size = size; self.height = height
        self.iconSize = iconSize; self.namespace = namespace; self.id = id; self.action = action
    }

    public var body: some View {
        Button(action: action) {
            ZStack {
                if isSelected {
                    let fill = (tint ?? Color.accentColor).opacity(0.92)
                    if let namespace, let id {
                        Capsule().fill(fill).matchedGeometryEffect(id: "liquid-glass-selection-\(id)", in: namespace)
                    } else { Capsule().fill(fill) }
                } else if isTintedActive {
                    Capsule().fill((tint ?? Color.accentColor).opacity(isHovering ? 0.22 : 0.15))
                } else if isHovering && !isDisabled {
                    Capsule().fill(Color.primary.opacity(0.08))
                }
                Image(systemName: symbol)
                    .font(.system(size: iconSize, weight: (isSelected || isTintedActive) ? .semibold : .medium))
                    .foregroundStyle(iconForegroundStyle)
            }
            .frame(width: size, height: height).contentShape(Capsule())
        }
        .buttonStyle(.plain).disabled(isDisabled).onHover { isHovering = $0 }.help(help)
    }

    private var iconForegroundStyle: AnyShapeStyle {
        if isDisabled { return AnyShapeStyle(.primary.opacity(0.28)) }
        if isSelected { return AnyShapeStyle(.white) }
        if isTintedActive { return AnyShapeStyle(tint ?? Color.accentColor) }
        if let tint { return AnyShapeStyle(tint) }
        return AnyShapeStyle(.primary)
    }
}

public struct GlassValueMenu<MenuContent: View>: View {
    let title: String
    let help: String
    @ViewBuilder let menuContent: () -> MenuContent
    @State private var isHovering = false

    public init(title: String, help: String, @ViewBuilder content: @escaping () -> MenuContent) {
        self.title = title; self.help = help; self.menuContent = content
    }

    public var body: some View {
        Menu {
            menuContent()
        } label: {
            Text("\(Text(title).font(.system(size: 11.5, weight: .medium).monospacedDigit())) \(Text(Image(systemName: "chevron.down")).font(.system(size: 8.5, weight: .semibold)))")
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(Color.primary.opacity(isHovering ? 0.10 : 0.055)))
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovering = $0 }
        .help(help)
    }
}

public struct GlassActionPillButton: View {
    let symbol: String
    let title: String
    let help: String
    var isLit = false
    var isDisabled = false
    var tint: Color?
    let action: () -> Void
    @State private var isHovering = false

    public init(symbol: String, title: String, help: String, isLit: Bool = false, isDisabled: Bool = false, tint: Color? = nil, action: @escaping () -> Void) {
        self.symbol = symbol; self.title = title; self.help = help
        self.isLit = isLit; self.isDisabled = isDisabled; self.tint = tint; self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 12, weight: isLit ? .semibold : .medium))
                Text(title).font(.system(size: 11.5, weight: isLit ? .semibold : .medium))
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(Capsule().fill(backgroundColor))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovering = $0 }
        .help(help)
    }

    private var foreground: AnyShapeStyle {
        if isDisabled { return AnyShapeStyle(.primary.opacity(0.28)) }
        if isLit || tint != nil { return AnyShapeStyle(tint ?? Color.accentColor) }
        return AnyShapeStyle(.primary)
    }

    private var backgroundColor: Color {
        if isLit { return (tint ?? Color.accentColor).opacity(isHovering ? 0.22 : 0.16) }
        if isHovering && !isDisabled { return Color.primary.opacity(0.08) }
        return .clear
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

    public init(store: ImageIntelligenceStore, isTranslationMode: Bool, isAnalyzingLiveText: Bool = false, onToggleTranslation: @escaping () -> Void, onCopyFullText: @escaping () -> Void, onSelectDirection: @escaping (TranslationDirection) -> Void, onDownloadLanguagePack: @escaping () -> Void, onOpenEditor: (() -> Void)? = nil, onClose: (() -> Void)? = nil) {
        self.store = store; self.isTranslationMode = isTranslationMode; self.isAnalyzingLiveText = isAnalyzingLiveText
        self.onToggleTranslation = onToggleTranslation; self.onCopyFullText = onCopyFullText
        self.onSelectDirection = onSelectDirection; self.onDownloadLanguagePack = onDownloadLanguagePack
        self.onOpenEditor = onOpenEditor; self.onClose = onClose
    }

    public var body: some View {
        HStack(spacing: 6) {
            GlassActionPillButton(
                symbol: "translate",
                title: "翻译",
                help: isTranslationMode ? "切换回原文（实况选字）" : "将图中文字就地翻译（再点切换回原文）",
                isLit: isTranslationMode,
                action: onToggleTranslation
            )
            barDivider

            if isTranslationMode {
                if store.isRunning {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("翻译中…").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }.padding(.horizontal, 4)
                } else if store.downloadSource != nil && store.downloadTarget != nil {
                    GlassActionPillButton(symbol: "arrow.down.circle", title: "下载语言包", help: store.errorMessage ?? "下载系统离线语言包", isLit: true, tint: .accentColor, action: onDownloadLanguagePack)
                } else if let error = store.errorMessage, store.blocks.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 12))
                        Text("暂无可译文字").font(.system(size: 11.5))
                    }.foregroundStyle(.secondary).padding(.horizontal, 4).help(error)
                } else {
                    GlassValueMenu(title: directionLabel, help: "切换翻译方向") {
                        directionOption("自动识别", dir: .automatic)
                        directionOption("英 → 中", dir: .englishToChinese)
                        directionOption("中 → 英", dir: .chineseToEnglish)
                    }
                    if !store.blocks.isEmpty {
                        barDivider
                        GlassActionPillButton(
                            symbol: "eye",
                            title: "原图",
                            help: store.showingOriginal ? "切回译文叠加" : "对比原图",
                            isLit: store.showingOriginal
                        ) {
                            store.showingOriginal.toggle()
                        }
                    }
                    barDivider
                    let copiedText = store.lastCopiedKind == .fullTranslation || store.lastCopiedKind == .block
                    GlassActionPillButton(
                        symbol: copiedText ? "checkmark" : "doc.on.doc",
                        title: copiedText ? "已复制" : "复制译文",
                        help: "复制全部译文（也可直接点击图上某一段单段复制）",
                        isDisabled: store.translatedText.isEmpty,
                        tint: copiedText ? .green : nil
                    ) { store.copyFullTranslatedText() }
                }
            } else {
                if isAnalyzingLiveText {
                    ProgressView().controlSize(.mini).help("正在识别图中文字…")
                }
                let copied = store.lastCopiedKind == .fullSource
                GlassActionPillButton(
                    symbol: copied ? "checkmark" : "doc.on.doc",
                    title: copied ? "已复制" : "复制全文",
                    help: "复制图中全部文字（也可直接在图上拖选）",
                    tint: copied ? .green : nil,
                    action: onCopyFullText
                )
            }

            if onOpenEditor != nil || onClose != nil {
                barDivider
                if let onOpenEditor {
                    GlassIconButton(symbol: "slider.horizontal.3", help: "在编辑器中标注", size: 26, height: 24, iconSize: 12.5, action: onOpenEditor)
                }
                if let onClose {
                    GlassIconButton(symbol: "xmark", help: "关闭 (Esc)", size: 26, height: 24, iconSize: 12.5, action: onClose)
                }
            }
        }
    }

    private var directionLabel: String {
        switch store.direction { case .automatic: "自动"; case .englishToChinese: "英→中"; case .chineseToEnglish: "中→英" }
    }

    @ViewBuilder
    private func directionOption(_ title: String, dir: TranslationDirection) -> some View {
        Button { onSelectDirection(dir) } label: { if store.direction == dir { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }

    private var barDivider: some View { Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 16) }
}

@MainActor
public final class LiveTextOverlayController {
    private var overlayView: ImageAnalysisOverlayView?
    private var analyzedImageID: ObjectIdentifier?
    private var analyzeTask: Task<Void, Never>?
    public init() {}

    public func sync(in hostView: NSView, below anchorView: NSView? = nil, frame: NSRect? = nil, active: Bool, image: CGImage, delegate: ImageAnalysisOverlayViewDelegate, onAnalyzingChange: ((Bool) -> Void)? = nil) {
        guard active, LiveTextService.isSupported else {
            analyzeTask?.cancel(); analyzeTask = nil; overlayView?.resetSelection(); overlayView?.isHidden = true; onAnalyzingChange?(false); return
        }
        let overlay: ImageAnalysisOverlayView
        if let existing = overlayView { overlay = existing }
        else {
            let created = ImageAnalysisOverlayView(frame: frame ?? hostView.bounds)
            created.delegate = delegate; created.preferredInteractionTypes = [.textSelection]
            if let anchorView { hostView.addSubview(created, positioned: .below, relativeTo: anchorView) } else { hostView.addSubview(created) }
            overlayView = created; overlay = created
        }
        if let frame {
            overlay.autoresizingMask = []
            overlay.frame = frame
        } else {
            overlay.autoresizingMask = [.width, .height]
            overlay.frame = hostView.bounds
        }
        overlay.isHidden = false
        let imageID = ObjectIdentifier(image)
        guard analyzedImageID != imageID else { return }
        analyzedImageID = imageID; analyzeTask?.cancel(); onAnalyzingChange?(true)
        analyzeTask = Task { @MainActor [weak self, weak overlay] in
            defer { onAnalyzingChange?(false) }
            guard let analysis = try? await LiveTextService.analyze(image: image), !Task.isCancelled, self?.analyzedImageID == imageID else { return }
            overlay?.analysis = analysis
        }
    }

    public func tearDown() { analyzeTask?.cancel(); analyzeTask = nil; overlayView?.removeFromSuperview(); overlayView = nil }
}
