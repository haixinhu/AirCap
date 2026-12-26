import AnnotationEditorKit
import CoreFoundationKit
import ImageProcessingKit
import IntelligenceOverlayKit
import SwiftUI
import TranslationKit

struct EditorView: View {
    let store: EditorStore
    @ObservedObject var captureStore: CaptureStore
    @ObservedObject var preferences: AppPreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(store: EditorStore, captureStore: CaptureStore, preferences: AppPreferences? = nil) {
        self.store = store
        self._captureStore = ObservedObject(wrappedValue: captureStore)
        self._preferences = ObservedObject(wrappedValue: preferences ?? captureStore.appPreferences)
    }

    private var motionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.25, bounce: 0.2)
    }

    var saveFormatLabel: String { store.exportFormatLabel(using: preferences) }
    var saveHelp: String { store.saveHelp(using: preferences) }

    @State private var copyFeedback = false
    @State private var feedbackTask: Task<Void, Never>?

    private static let coreAnnotateTools: [EditorTool] = [.select, .arrow, .rectangle, .ellipse, .text, .counter]
    private static let emphasisAndPrivacyTools: [EditorTool] = [.highlighter, .freehand, .blur, .spotlight, .magnifier]

    var body: some View {
        ZStack {
            StudioWorkbenchBackground().ignoresSafeArea()
            VStack(spacing: 0) {
                dockedAccessoryBar
                ZStack(alignment: .top) {
                    EditorCanvasAreaView(
                        store: store,
                        revisionState: store.revisionState,
                        viewportState: store.viewportState,
                        overlayState: store.overlayState,
                        inspectorState: store.inspectorState
                    )
                    EditorSecondaryPillsView(
                        store: store,
                        inspectorState: store.inspectorState,
                        viewportState: store.viewportState,
                        copyFeedback: copyFeedback
                    )
                    .padding(.top, 10)
                    .padding(.horizontal, 16)
                }
            }
            .background { zoomShortcutButtons }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { store.undo() } label: { Label("撤销", systemImage: "arrow.uturn.backward") }
                    .disabled(!store.revisionState.canUndo && !store.overlayState.isEditingInlineText).help("撤销 (⌘Z)")
                    .modifier(ConditionalShortcut(active: !store.overlayState.isEditingTextInput, key: "z", modifiers: .command))
                Button { store.redo() } label: { Label("重做", systemImage: "arrow.uturn.forward") }
                    .disabled(!store.revisionState.canRedo).help("重做 (⇧⌘Z)")
                    .modifier(ConditionalShortcut(active: !store.overlayState.isEditingTextInput, key: "z", modifiers: [.command, .shift]))
            }
            ToolbarItemGroup(placement: .principal) { ForEach(Self.coreAnnotateTools) { toolToggle(for: $0) } }
            ToolbarSpacer(.fixed, placement: .principal)
            ToolbarItemGroup(placement: .principal) { ForEach(Self.emphasisAndPrivacyTools) { toolToggle(for: $0) } }
            ToolbarSpacer(.fixed, placement: .principal)
            ToolbarItemGroup(placement: .principal) {
                toolToggle(for: .crop)
                Button { store.rotate() } label: { Label("顺时针旋转 90°", systemImage: "rotate.right") }.help("顺时针旋转 90°")
                Toggle(isOn: Binding(get: { store.overlayState.isBackdropPanelActive }, set: { _ in withAnimation(motionAnimation) { store.toggleBackdropPanel() } })) {
                    Label("背景美化", systemImage: store.viewportState.hasBackdrop ? "sparkles.rectangle.stack.fill" : "sparkles.rectangle.stack")
                }
                .disabled(store.isTallImage)
                .help(store.isTallImage ? "超长图不支持背景" : "背景美化")
                Toggle(isOn: Binding(
                    get: { store.overlayState.isTranslationActive },
                    set: { v in withAnimation(motionAnimation) { store.setTranslationActive(v) } }
                )) {
                    Label("翻译", systemImage: "translate")
                }
                .help(store.overlayState.isTranslationActive ? "退出翻译" : "原图翻译")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { Task { await captureStore.pinCurrentImage() } } label: { Label("置顶贴图", systemImage: "pin") }.disabled(!captureStore.canPerformOutput).help("置顶贴图")
                Button { Task { await captureStore.saveImage() } } label: { Label("保存 \(saveFormatLabel)", systemImage: "square.and.arrow.down") }
                    .disabled(!captureStore.canPerformOutput).help(saveHelp)
                    .modifier(ConditionalShortcut(active: !store.overlayState.isEditingTextInput, key: "s", modifiers: .command))
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task {
                        if await captureStore.copyImage() {
                            triggerCopyFeedback()
                        }
                    }
                } label: {
                    Label("复制", systemImage: copyFeedback ? "checkmark.circle.fill" : "checkmark")
                }
                .buttonStyle(.glassProminent).tint(copyFeedback ? .green : .accentColor)
                .disabled(!captureStore.canPerformOutput).help("复制 (⌘C)")
                .modifier(ConditionalShortcut(active: !store.overlayState.isEditingTextInput && store.overlayState.liveTextSelectedText.isEmpty, key: "c", modifiers: .command))
            }
        }
        .alert("编辑操作失败", isPresented: Binding(get: { store.inspectorState.errorMessage != nil }, set: { if !$0 { store.inspectorState.errorMessage = nil } })) {
            Button("知道了") { store.inspectorState.errorMessage = nil }
        } message: { Text(store.inspectorState.errorMessage ?? "未知错误") }
    }

    @ViewBuilder
    private func toolToggle(for tool: EditorTool) -> some View {
        Toggle(isOn: Binding(
            get: { !store.overlayState.isBackdropPanelActive && !store.overlayState.isTranslationActive && store.inspectorState.tool == tool },
            set: { if $0 { withAnimation(motionAnimation) { store.selectTool(tool) } } }
        )) { Label(tool.title, systemImage: tool.symbolName) }.help(tool.helpTitle)
    }

    private func triggerCopyFeedback() {
        feedbackTask?.cancel()
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.2)) { copyFeedback = true }
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.3))
            if !Task.isCancelled {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .easeOut(duration: 0.25)) { copyFeedback = false }
            }
        }
    }

    private var dockedAccessoryBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                EditorDimensionsAndHDRBadgeView(store: store, viewportState: store.viewportState)
                Spacer(minLength: 8)
                EditorAccessoryCenterView(
                    store: store,
                    overlayState: store.overlayState,
                    viewportState: store.viewportState,
                    inspectorState: store.inspectorState,
                    motionAnimation: motionAnimation
                )
                .layoutPriority(1)
                Spacer(minLength: 8)
                EditorZoomMenuView(store: store, viewportState: store.viewportState)
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .frame(maxWidth: .infinity)
            .background(.bar)
            Divider()
        }
    }

    private var zoomShortcutButtons: some View {
        let bindings: [(String, KeyEquivalent, () -> Void)] = [("0", "0", { store.resetZoomToFit() }), ("1", "1", { store.setZoom(1.0) }), ("=", "=", { store.stepZoom(by: 0.15) }), ("-", "-", { store.stepZoom(by: -0.15) })]
        return ForEach(bindings, id: \.0) { item in
            Button("", action: item.2).modifier(ConditionalShortcut(active: !store.overlayState.isEditingTextInput, key: item.1, modifiers: .command))
        }.opacity(0).frame(width: 0, height: 0).allowsHitTesting(false)
    }
}

private struct EditorCanvasAreaView: View {
    let store: EditorStore
    let revisionState: EditorDocumentRevisionState
    let viewportState: EditorViewportState
    let overlayState: EditorOverlayState
    let inspectorState: EditorToolInspectorState

    var body: some View {
        GeometryReader { geo in
            EditorCanvasRepresentable(
                store: store,
                renderRevision: revisionState.renderRevision,
                zoom: viewportState.zoom,
                canvasSize: viewportState.canvasSize,
                isHDRPreviewEnabled: viewportState.isHDRPreviewEnabled,
                overlayMode: overlayState.mode,
                tool: inspectorState.tool,
                isEditingInlineText: overlayState.isEditingInlineText
            )
            .onAppear { scheduleAutoFit(geo.size) }
            .onChange(of: geo.size) { _, s in scheduleAutoFit(s) }
            .onChange(of: viewportState.canvasSize) { _, _ in scheduleAutoFit(geo.size) }
        }
    }

    private func scheduleAutoFit(_ size: CGSize) { Task { @MainActor in store.updateAutoFit(for: size) } }
}

private struct EditorDimensionsAndHDRBadgeView: View {
    let store: EditorStore
    let viewportState: EditorViewportState

    var body: some View {
        let pw = max(1, Int((viewportState.canvasSize.width * viewportState.canvasScale).rounded()))
        let ph = max(1, Int((viewportState.canvasSize.height * viewportState.canvasScale).rounded()))
        HStack(spacing: 8) {
            Text("\(pw) × \(ph) px").font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                .help(viewportState.hasBackdrop ? "导出尺寸（含背景）" : "导出尺寸")
            if store.isHDRDisplayEnabled && store.isHDRDocument {
                let peak = store.hdrMetadata.peakLinear
                let labelText = viewportState.isHDRPreviewEnabled
                    ? String(format: "HDR %.1f×", peak)
                    : "SDR 预览"
                Button {
                    store.viewportState.isHDRPreviewEnabled.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: viewportState.isHDRPreviewEnabled ? "sun.max.fill" : "sun.min")
                            .font(.system(size: 10, weight: .semibold))
                        Text(labelText)
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(viewportState.isHDRPreviewEnabled ? Color.orange : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (viewportState.isHDRPreviewEnabled ? Color.orange.opacity(0.14) : Color.primary.opacity(0.07)),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(viewportState.isHDRPreviewEnabled
                    ? String(format: "HDR 峰值 %.1f× · 点击切换 SDR 预览", peak)
                    : String(format: "当前为 SDR 预览 · 点击恢复 HDR 显示（峰值 %.1f×）", peak))
            }
        }
    }
}

private struct EditorZoomMenuView: View {
    let store: EditorStore
    let viewportState: EditorViewportState
    private static let zoomPresets: [Double] = [0.5, 1.0, 1.5, 2.0, 3.0]

    var body: some View {
        FloatingToolbarMenu(title: "\(Int((viewportState.zoom * 100).rounded()))%", help: "缩放比例") {
            Button { store.resetZoomToFit() } label: {
                if viewportState.isAutoFitZoom { Label("适合窗口 (⌘0)", systemImage: "checkmark") } else { Text("适合窗口 (⌘0)") }
            }
            Divider()
            ForEach(Self.zoomPresets, id: \.self) { level in
                let isCurrent = !viewportState.isAutoFitZoom && abs(viewportState.zoom - level) < 0.015
                let labelText = level == 1.0 ? "100% (⌘1)" : "\(Int((level * 100).rounded()))%"
                Button { store.setZoom(level) } label: {
                    if isCurrent { Label(labelText, systemImage: "checkmark") } else { Text(labelText) }
                }
            }
        }
    }
}

private struct EditorAccessoryCenterView: View {
    let store: EditorStore
    let overlayState: EditorOverlayState
    let viewportState: EditorViewportState
    @Bindable var inspectorState: EditorToolInspectorState
    let motionAnimation: Animation

    var body: some View {
        Group {
            if overlayState.isTranslationActive {
                ImageIntelligenceActionBar(
                    store: store.translationStore,
                    onSelectDirection: { dir in
                        let ctx = store.sessionContext
                        let image = store.intelligenceImage
                        Task {
                            await SessionCacheScope.withSession(ctx) {
                                await store.translationStore.setDirection(dir, image: image)
                            }
                        }
                    },
                    onDownloadLanguagePack: {
                        let ctx = store.sessionContext
                        let image = store.intelligenceImage
                        Task {
                            await SessionCacheScope.withSession(ctx) {
                                await store.translationStore.prepareTranslationDownload(image: image)
                            }
                        }
                    },
                    onClose: { withAnimation(motionAnimation) { store.setTranslationActive(false) } }
                )
            } else if overlayState.isBackdropPanelActive && viewportState.hasBackdrop {
                EditorBackdropControlsView(
                    store: store,
                    inspectorState: inspectorState,
                    motionAnimation: motionAnimation
                )
            } else if let kind = AnnotationContextKind.resolve(for: store) {
                AnnotationAttributesBar(store: store, kind: kind, compact: false)
            }
        }
    }
}

private struct EditorBackdropControlsView: View {
    let store: EditorStore
    @Bindable var inspectorState: EditorToolInspectorState
    let motionAnimation: Animation

    var body: some View {
        HStack(spacing: 8) {
            ForEach(BackdropStylePreset.builtInPresets) { preset in
                let sw = preset.swatchColors
                Button { store.selectBackdropPreset(preset) } label: {
                    ZStack {
                        Circle().fill(LinearGradient(colors: [Color(red: sw.top.red, green: sw.top.green, blue: sw.top.blue), Color(red: sw.bottom.red, green: sw.bottom.green, blue: sw.bottom.blue)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        if preset == .adaptive { Image(systemName: "sparkles").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) }
                    }.frame(width: 18, height: 18).overlay(Circle().stroke(inspectorState.backdropPreset == preset ? Color.accentColor : Color.primary.opacity(0.22), lineWidth: inspectorState.backdropPreset == preset ? 2.2 : 0.8))
                }.buttonStyle(.plain).help(preset.title)
            }
            FloatingToolbarDivider(height: 20, horizontalPadding: 3)
            InlineBackdropCustomColorButton(selectedColor: $inspectorState.customBackdropColor, isSelected: inspectorState.backdropPreset == .custom, onHexFocusChange: { store.overlayState.isEditingHexField = $0 }) { store.selectCustomBackdropColor(isEditing: $0) }
            FloatingToolbarDivider(height: 20, horizontalPadding: 3)
            LiquidGlassCompactSlider(
                value: $inspectorState.backdropPadding, range: store.backdropPaddingRange,
                symbol: "arrow.up.left.and.arrow.down.right", sliderWidth: 96, help: "背景边距",
                readoutText: "\(Int(inspectorState.backdropPadding.rounded()))"
            ) { store.updateBackdropPaddingLive(isEditing: $0) }
            FloatingToolbarDivider(height: 20, horizontalPadding: 3)
            FloatingToolbarButton(
                symbol: "trash",
                help: "移除背景",
                tint: .red,
                width: 26,
                height: 24,
                iconSize: 13
            ) {
                withAnimation(motionAnimation) {
                    store.removeBackdrop()
                }
            }
        }
    }
}

struct EditorSecondaryPillsView: View {
    let store: EditorStore
    let inspectorState: EditorToolInspectorState
    let viewportState: EditorViewportState
    let copyFeedback: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var pillTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity)
    }

    private var motionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.22, bounce: 0.18)
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 6) {
                if copyFeedback {
                    FloatingToolbar(spacing: 8, horizontalPadding: 14, verticalPadding: 8, shape: .capsule) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.green)
                        Text("已复制到剪贴板")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary)
                    }
                    .transition(pillTransition)
                }
                if let crop = inspectorState.pendingCrop {
                    let cropW = max(1, Int((crop.width * viewportState.canvasScale).rounded()))
                    let cropH = max(1, Int((crop.height * viewportState.canvasScale).rounded()))
                    FloatingToolbar(spacing: 6, horizontalPadding: 12, verticalPadding: 6, shape: .capsule) {
                        HStack(spacing: 6) {
                            Image(systemName: "crop")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                            Text("\(cropW) × \(cropH) px")
                                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.primary)
                        }
                        FloatingToolbarDivider(height: 18, horizontalPadding: 2)
                        FloatingToolbarButton(
                            title: "取消",
                            help: "取消裁剪 (Esc)",
                            height: 28,
                            horizontalPadding: 11,
                            fontSize: 12.5
                        ) {
                            store.inspectorState.pendingCrop = nil
                        }
                        if viewportState.canResetCrop {
                            FloatingToolbarButton(
                                symbol: "arrow.counterclockwise",
                                title: "恢复原图",
                                help: "恢复裁剪前的原图",
                                height: 28,
                                horizontalPadding: 11,
                                iconSize: 11.5,
                                fontSize: 12.5
                            ) {
                                store.resetCrop()
                            }
                        }
                        FloatingToolbarButton(
                            symbol: "checkmark",
                            title: "应用裁剪",
                            help: "应用裁剪 (Enter)",
                            isProminent: true,
                            useGlassBackground: false,
                            height: 28,
                            horizontalPadding: 12,
                            iconSize: 11.5,
                            fontSize: 12.5,
                            iconWeight: .semibold
                        ) {
                            store.applyCrop()
                        }
                    }
                    .fixedSize()
                    .transition(pillTransition)
                } else if inspectorState.tool == .crop && viewportState.canResetCrop {
                    FloatingToolbar(spacing: 8, horizontalPadding: 12, verticalPadding: 6, shape: .capsule) {
                        Image(systemName: "crop")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("已裁剪图像")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary)
                        FloatingToolbarDivider(height: 18, horizontalPadding: 2)
                        FloatingToolbarButton(
                            symbol: "arrow.counterclockwise",
                            title: "恢复原图",
                            help: "恢复裁剪前的原图",
                            height: 28,
                            horizontalPadding: 11,
                            iconSize: 11.5,
                            fontSize: 12.5
                        ) {
                            store.resetCrop()
                        }
                    }
                    .fixedSize()
                    .transition(pillTransition)
                }
            }
        }
        .animation(motionAnimation, value: inspectorState.pendingCrop != nil)
        .animation(motionAnimation, value: copyFeedback)
    }
}

private struct ConditionalShortcut: ViewModifier {
    let active: Bool
    let key: KeyEquivalent
    let modifiers: EventModifiers
    func body(content: Content) -> some View { if active { content.keyboardShortcut(key, modifiers: modifiers) } else { content } }
}
