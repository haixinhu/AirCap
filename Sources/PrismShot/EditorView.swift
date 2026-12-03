import AnnotationEditorKit
import ImageProcessingKit
import SwiftUI
import VisionIntelKit

private enum EditorContextKind {
    case shape
    case counter
    case text
    case blur
    case magnifier
    case spotlight
}

struct EditorView: View {
    @ObservedObject var store: EditorStore
    @ObservedObject var captureStore: CaptureStore

    @Namespace private var toolNamespace
    @State private var isDraggingBackdropSlider = false
    @State private var copyFeedback = false
    @State private var feedbackTask: Task<Void, Never>?
    @State private var showZoomPopover = false
    @State private var zoomInputText = ""
    @FocusState private var isZoomFieldFocused: Bool

    private static let primaryDrawTools: [EditorTool] = [
        .select, .rectangle, .ellipse, .arrow, .counter, .text, .freehand
    ]
    private static let effectTools: [EditorTool] = [
        .blur, .magnifier, .spotlight
    ]

    var body: some View {
        ZStack {
            StudioWorkbenchBackground()
                .ignoresSafeArea()

            VStack(spacing: 0) {
                dockedAccessoryBar

                ZStack(alignment: .top) {
                    GeometryReader { geo in
                        EditorCanvasRepresentable(
                            store: store,
                            renderRevision: store.renderRevision
                        )
                        .onAppear {
                            Task { @MainActor in
                                store.updateAutoFit(for: geo.size)
                            }
                        }
                        .onChange(of: geo.size) { _, newSize in
                            Task { @MainActor in
                                store.updateAutoFit(for: newSize)
                            }
                        }
                        .onChange(of: store.document.canvasSize) { _, _ in
                            Task { @MainActor in
                                store.updateAutoFit(for: geo.size)
                            }
                        }
                    }

                    secondaryTopPills
                        .padding(.top, 10)
                        .padding(.horizontal, 16)
                }
            }
            .background {
                zoomShortcutButtons
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    store.undo()
                } label: {
                    Label("撤销", systemImage: "arrow.uturn.backward")
                }
                .disabled(!store.canUndo && !store.isEditingInlineText)
                .help("撤销 (⌘Z)")
                .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "z", modifiers: .command))

                Button {
                    store.redo()
                } label: {
                    Label("重做", systemImage: "arrow.uturn.forward")
                }
                .disabled(!store.canRedo)
                .help("重做 (⇧⌘Z)")
                .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "z", modifiers: [.command, .shift]))
            }

            ToolbarItem(placement: .principal) {
                HStack(spacing: 2) {
                    ForEach(Self.primaryDrawTools) { tool in
                        toolButton(for: tool)
                    }

                    LiquidGlassDivider()

                    ForEach(Self.effectTools) { tool in
                        toolButton(for: tool)
                    }

                    LiquidGlassDivider()

                    toolButton(for: .crop)

                    LiquidGlassDivider()

                    LiquidGlassIconButton(
                        symbol: "rotate.right",
                        help: "顺时针旋转 90°",
                        size: 28,
                        height: 28,
                        iconSize: 14
                    ) {
                        store.rotate()
                    }

                    LiquidGlassIconButton(
                        symbol: "sparkles.rectangle.stack",
                        help: store.document.backdrop == nil
                            ? "开启背景美化"
                            : (store.isBackdropPanelActive ? "收起背景设置" : "调整背景美化"),
                        isSelected: store.isBackdropPanelActive,
                        isTintedActive: !store.isBackdropPanelActive && store.document.backdrop != nil,
                        size: 28,
                        height: 28,
                        iconSize: 14,
                        namespace: toolNamespace,
                        id: "editor-tool"
                    ) {
                        withAnimation(.spring(duration: 0.25, bounce: 0.2)) {
                            store.toggleBackdropPanel()
                        }
                    }

                    LiquidGlassDivider()

                    LiquidGlassIconButton(
                        symbol: "text.viewfinder",
                        help: "识别图中文字 (OCR)",
                        size: 28,
                        height: 28,
                        iconSize: 14
                    ) {
                        captureStore.runEditorOCR(autoTranslate: false)
                    }

                    LiquidGlassIconButton(
                        symbol: "translate",
                        help: "翻译图中文字",
                        size: 28,
                        height: 28,
                        iconSize: 14
                    ) {
                        captureStore.runEditorOCR(autoTranslate: true)
                    }
                }
                .padding(.horizontal, 4)
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await captureStore.pinCurrentImage() }
                } label: {
                    Label("置顶贴图", systemImage: "pin")
                }
                .disabled(!captureStore.canCopyOrSave)
                .help("置顶贴图")

                Button {
                    Task { await captureStore.saveImage() }
                } label: {
                    Label("保存 PNG", systemImage: "square.and.arrow.down")
                }
                .disabled(!captureStore.canCopyOrSave)
                .help("保存 PNG… (⌘S)")
                .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "s", modifiers: .command))
            }

            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task {
                        await captureStore.copyImage()
                        triggerCopyFeedback()
                    }
                } label: {
                    Label("复制", systemImage: copyFeedback ? "checkmark.circle.fill" : "checkmark")
                }
                .buttonStyle(.glassProminent)
                .tint(copyFeedback ? .green : .accentColor)
                .disabled(!captureStore.canCopyOrSave)
                .help("复制图片到剪贴板 (⌘C)")
                .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "c", modifiers: .command))
            }
        }
        .alert("编辑操作失败", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("知道了") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "未知错误")
        }
    }

    private func toolButton(for tool: EditorTool) -> some View {
        LiquidGlassIconButton(
            symbol: tool.symbolName,
            help: tool.title,
            isSelected: !store.isBackdropPanelActive && store.tool == tool,
            size: 28,
            height: 28,
            iconSize: 14,
            namespace: toolNamespace,
            id: "editor-tool"
        ) {
            withAnimation(.spring(duration: 0.25, bounce: 0.2)) {
                store.selectTool(tool)
            }
        }
    }

    private func triggerCopyFeedback() {
        feedbackTask?.cancel()
        withAnimation(.spring(duration: 0.2)) {
            copyFeedback = true
        }
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                copyFeedback = false
            }
        }
    }

    @ViewBuilder
    private var secondaryTopPills: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 6) {
                if copyFeedback {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("已复制到剪贴板")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
                }

                if store.pendingCrop != nil {
                    HStack(spacing: 10) {
                        Image(systemName: "crop")
                            .foregroundStyle(Color.accentColor)
                        Text("已框选裁剪区域")
                            .font(.caption.weight(.medium))
                        Button("取消") {
                            store.pendingCrop = nil
                        }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        Button("应用裁剪") {
                            store.applyCrop()
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
                }

                if let firstQR = captureStore.detectedBarcodes.first {
                    HStack(spacing: 8) {
                        Image(systemName: "qrcode.viewfinder")
                            .foregroundStyle(Color.accentColor)
                        Text(BarcodeLinkPolicy.displaySummary(for: firstQR.payload))
                            .font(.caption)
                            .lineLimit(1)
                        Button("复制") {
                            captureStore.copyBarcode(firstQR)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)

                        if BarcodeLinkPolicy.validatedWebURL(from: firstQR.payload) != nil {
                            Button("打开") {
                                captureStore.openBarcodeLink(firstQR)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.mini)
                        }

                        Button {
                            captureStore.detectedBarcodes = []
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
                }
            }
        }
    }

    // MARK: - Docked Full-Width Accessory Bar

    private var dockedAccessoryBar: some View {
        VStack(spacing: 0) {
            ZStack {
                HStack(spacing: 0) {
                    Text("\(String(outputPixelSize.width)) × \(String(outputPixelSize.height)) px")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: true)
                        .help(store.document.backdrop != nil ? "含背景美化的导出像素尺寸" : "导出像素尺寸")

                    Spacer(minLength: 0)

                    Button {
                        zoomInputText = "\(Int((store.zoom * 100).rounded()))"
                        showZoomPopover.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Text("\(Int((store.zoom * 100).rounded()))%")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("自定义缩放比例（支持双指捏合 / ⌘+ / ⌘- / ⌘0）")
                    .popover(isPresented: $showZoomPopover, arrowEdge: .bottom) {
                        zoomPopoverContent
                    }
                }
                .padding(.horizontal, 14)

                Group {
                    if store.isBackdropPanelActive && store.document.backdrop != nil {
                        backdropControls
                    } else if let kind = activeContextKind {
                        contextControls(for: kind)
                    } else {
                        Text("点击标注编辑样式，或选择上方工具开始标注")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(height: 38)
            .frame(maxWidth: .infinity)
            .background(.bar)

            Divider()
        }
    }

    private var outputPixelSize: (width: Int, height: Int) {
        (
            max(1, Int((store.document.canvasSize.width * store.document.scale).rounded())),
            max(1, Int((store.document.canvasSize.height * store.document.scale).rounded()))
        )
    }

    private var activeContextKind: EditorContextKind? {
        if let selected = store.selectedAnnotation {
            switch selected.kind {
            case .counter: return .counter
            case .text: return .text
            case .blur: return .blur
            case .magnifier: return .magnifier
            case .spotlight: return .spotlight
            case .rectangle, .ellipse, .arrow, .freehand: return .shape
            }
        }
        switch store.tool {
        case .select, .crop: return nil
        case .counter: return .counter
        case .text: return .text
        case .blur: return .blur
        case .magnifier: return .magnifier
        case .spotlight: return .spotlight
        case .rectangle, .ellipse, .arrow, .freehand: return .shape
        }
    }

    private func contextControls(for kind: EditorContextKind) -> some View {
        HStack(spacing: 10) {
            if kind == .shape || kind == .counter || kind == .text {
                InlineAnnotationColorPicker(
                    selectedColor: $store.color,
                    usePopover: true,
                    onHexFocusChange: { store.isEditingHexField = $0 }
                ) { isEditing in
                    store.applyLiveColor(isEditing: isEditing)
                }
            }

            switch kind {
            case .counter:
                LiquidGlassDivider()
                Stepper(
                    "编号 \(store.nextCounterValue)",
                    value: Binding(
                        get: { store.nextCounterValue },
                        set: { store.updateSelectedCounterNumber($0) }
                    ),
                    in: 1...99
                )
                .controlSize(.small)
                .frame(width: 112)
                LiquidGlassDivider()
                LiquidGlassCounterSizePicker(diameter: $store.counterDiameter) {
                    store.applyLiveCounterDiameter()
                }

            case .text:
                LiquidGlassDivider()
                LiquidGlassTextSizePicker(textSize: $store.textSize) {
                    store.applyLiveTextSize()
                }
                LiquidGlassDivider()
                LiquidGlassTextBackgroundToggle(isEnabled: $store.textBackgroundEnabled) {
                    store.applyLiveTextBackground()
                }

            case .blur:
                LiquidGlassBlurStrengthPicker(intensity: $store.blurIntensity) { editing in
                    store.applyLiveBlurIntensity(isEditing: editing)
                }

            case .magnifier:
                LiquidGlassMagnifierPicker(magnification: $store.magnification) { editing in
                    store.applyLiveMagnification(isEditing: editing)
                }

            case .spotlight:
                LiquidGlassSpotlightDimPicker(dimOpacity: $store.spotlightDimOpacity) { editing in
                    store.applyLiveSpotlightOpacity(isEditing: editing)
                }

            case .shape:
                LiquidGlassDivider()
                LiquidGlassStrokeSizePicker(lineWidth: $store.lineWidth) { editing in
                    store.applyLiveLineWidth(isEditing: editing)
                }
            }

            if store.selectedID != nil {
                LiquidGlassDivider()
                LiquidGlassIconButton(
                    symbol: "trash",
                    help: "删除选中 (Delete)",
                    tint: .red,
                    size: 26,
                    height: 24,
                    iconSize: 13
                ) {
                    store.deleteSelected()
                }
            }
        }
    }

    private var backdropControls: some View {
        HStack(spacing: 8) {
            ForEach(BackdropStylePreset.builtInPresets) { preset in
                let swatch = preset.swatchColors
                Button {
                    store.selectBackdropPreset(preset)
                } label: {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(
                                colors: [
                                    Color(red: swatch.top.red, green: swatch.top.green, blue: swatch.top.blue),
                                    Color(red: swatch.bottom.red, green: swatch.bottom.green, blue: swatch.bottom.blue)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ))
                        if preset == .adaptive {
                            Image(systemName: "sparkles")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 20, height: 20)
                    .overlay(
                        Circle().stroke(
                            store.backdropPreset == preset ? Color.accentColor : Color.primary.opacity(0.22),
                            lineWidth: store.backdropPreset == preset ? 2.2 : 0.8
                        )
                    )
                }
                .buttonStyle(.plain)
                .help(preset.title)
            }

            LiquidGlassDivider()

            InlineBackdropCustomColorButton(
                selectedColor: $store.customBackdropColor,
                isSelected: store.backdropPreset == .custom,
                onHexFocusChange: { store.isEditingHexField = $0 }
            ) { isEditing in
                store.selectCustomBackdropColor(isEditing: isEditing)
            }

            LiquidGlassDivider()

            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Slider(value: $store.backdropPadding, in: store.backdropPaddingRange) { editing in
                isDraggingBackdropSlider = editing
                store.updateBackdropPaddingLive(isEditing: editing)
            }
            .onChange(of: store.backdropPadding) { _, _ in
                if isDraggingBackdropSlider {
                    store.updateBackdropPaddingLive(isEditing: true)
                }
            }
            .frame(width: 96)
            .help("背景留白边距")

            LiquidGlassDivider()

            LiquidGlassIconButton(
                symbol: "trash",
                help: "移除背景美化",
                tint: .red,
                size: 26,
                height: 24,
                iconSize: 13
            ) {
                withAnimation(.spring(duration: 0.25)) {
                    store.removeBackdrop()
                }
            }
        }
    }

    private var zoomPopoverContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                TextField("100", text: $zoomInputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .focused($isZoomFieldFocused)
                    .frame(width: 56)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.primary.opacity(isZoomFieldFocused ? 0.35 : 0.14), lineWidth: 0.8)
                    )
                    .onSubmit {
                        commitZoomInput()
                    }
                    .onChange(of: isZoomFieldFocused) { _, focused in
                        store.isEditingZoomField = focused
                    }

                Text("%")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .onDisappear {
                store.isEditingZoomField = false
            }

            Divider()

            zoomPresetRow("适合窗口", shortcut: "⌘0") {
                store.resetZoomToFit()
                showZoomPopover = false
            }
            zoomPresetRow("实际大小 (100%)", shortcut: "⌘1") {
                store.setZoom(1.0)
                showZoomPopover = false
            }
            zoomPresetRow("50%", shortcut: nil) {
                store.setZoom(0.5)
                showZoomPopover = false
            }
            zoomPresetRow("150%", shortcut: nil) {
                store.setZoom(1.5)
                showZoomPopover = false
            }
            zoomPresetRow("200%", shortcut: nil) {
                store.setZoom(2.0)
                showZoomPopover = false
            }
        }
        .padding(10)
        .frame(width: 158)
    }

    private func zoomPresetRow(_ title: String, shortcut: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                Spacer(minLength: 8)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func commitZoomInput() {
        let cleaned = zoomInputText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "%", with: "")
        if let value = Double(cleaned), value.isFinite {
            let clamped = min(400.0, max(25.0, value))
            store.setZoomPercentage(clamped)
        }
        showZoomPopover = false
    }

    private var zoomShortcutButtons: some View {
        Group {
            Button("") { store.resetZoomToFit() }
                .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "0", modifiers: .command))
            Button("") { store.setZoom(1.0) }
                .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "1", modifiers: .command))
            Button("") { store.stepZoom(by: 0.15) }
                .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "=", modifiers: .command))
            Button("") { store.stepZoom(by: -0.15) }
                .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "-", modifiers: .command))
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
    }
}

private struct ConditionalShortcut: ViewModifier {
    let active: Bool
    let key: KeyEquivalent
    let modifiers: EventModifiers

    func body(content: Content) -> some View {
        if active {
            content.keyboardShortcut(key, modifiers: modifiers)
        } else {
            content
        }
    }
}
