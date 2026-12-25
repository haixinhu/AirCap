import AnnotationEditorKit
import CoreFoundationKit
import ImageProcessingKit
import OutputAndCloudKit
import SwiftUI
import TranslationKit

struct EditorView: View {
    @ObservedObject var store: EditorStore
    @ObservedObject var captureStore: CaptureStore
    @ObservedObject private var preferences = AppPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var motionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.25, bounce: 0.2)
    }

    private var pillTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity)
    }

    var saveFormatLabel: String { store.exportFormatLabel(using: preferences) }
    var saveHelp: String { store.saveHelp(using: preferences) }

    @State private var copyFeedback = false
    @State private var feedbackTask: Task<Void, Never>?

    private static let primaryDrawTools: [EditorTool] = [.select, .rectangle, .ellipse, .arrow, .counter, .text, .freehand, .highlighter]
    private static let effectTools: [EditorTool] = [.blur, .magnifier, .spotlight]
    private static let zoomPresets: [Double] = [0.5, 1.0, 1.5, 2.0, 3.0]

    var body: some View {
        ZStack {
            StudioWorkbenchBackground().ignoresSafeArea()
            VStack(spacing: 0) {
                dockedAccessoryBar
                ZStack(alignment: .top) {
                    GeometryReader { geo in
                        EditorCanvasRepresentable(store: store, renderRevision: store.renderRevision)
                            .onAppear { scheduleAutoFit(geo.size) }
                            .onChange(of: geo.size) { _, s in scheduleAutoFit(s) }
                            .onChange(of: store.document.canvasSize) { _, _ in scheduleAutoFit(geo.size) }
                    }
                    secondaryTopPills.padding(.top, 10).padding(.horizontal, 16)
                }
            }
            .background { zoomShortcutButtons }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { store.undo() } label: { Label("撤销", systemImage: "arrow.uturn.backward") }
                    .disabled(!store.canUndo && !store.isEditingInlineText).help("撤销 (⌘Z)")
                    .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "z", modifiers: .command))
                Button { store.redo() } label: { Label("重做", systemImage: "arrow.uturn.forward") }
                    .disabled(!store.canRedo).help("重做 (⇧⌘Z)")
                    .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "z", modifiers: [.command, .shift]))
            }
            ToolbarItemGroup(placement: .principal) { ForEach(Self.primaryDrawTools) { toolToggle(for: $0) } }
            ToolbarSpacer(.fixed, placement: .principal)
            ToolbarItemGroup(placement: .principal) { ForEach(Self.effectTools) { toolToggle(for: $0) } }
            ToolbarSpacer(.fixed, placement: .principal)
            ToolbarItemGroup(placement: .principal) {
                toolToggle(for: .crop)
                Button { store.rotate() } label: { Label("顺时针旋转 90°", systemImage: "rotate.right") }.help("顺时针旋转 90°")
                Toggle(isOn: Binding(get: { store.isBackdropPanelActive }, set: { _ in withAnimation(motionAnimation) { store.toggleBackdropPanel() } })) {
                    Label("背景美化", systemImage: store.document.backdrop != nil ? "sparkles.rectangle.stack.fill" : "sparkles.rectangle.stack")
                }
                .disabled(store.isTallImage)
                .help(store.isTallImage ? "超长图不支持背景" : "背景美化")
            }
            ToolbarSpacer(.fixed, placement: .principal)
            ToolbarItemGroup(placement: .principal) {
                Toggle(isOn: Binding(
                    get: { store.isTranslationActive },
                    set: { v in withAnimation(motionAnimation) { store.setTranslationActive(v) } }
                )) {
                    Label("翻译", systemImage: "translate")
                }
                .help("原图翻译")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { Task { await captureStore.pinCurrentImage() } } label: { Label("置顶贴图", systemImage: "pin") }.disabled(!captureStore.canPerformOutput).help("置顶贴图")
                Button { Task { await captureStore.saveImage() } } label: { Label("保存 \(saveFormatLabel)", systemImage: "square.and.arrow.down") }
                    .disabled(!captureStore.canPerformOutput).help(saveHelp)
                    .modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: "s", modifiers: .command))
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
                .modifier(ConditionalShortcut(active: !store.shouldYieldCopyShortcut, key: "c", modifiers: .command))
            }
        }
        .alert("编辑操作失败", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("知道了") { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "未知错误") }
    }

    private func scheduleAutoFit(_ size: CGSize) { Task { @MainActor in store.updateAutoFit(for: size) } }

    @ViewBuilder
    private func toolToggle(for tool: EditorTool) -> some View {
        Toggle(isOn: Binding(
            get: { !store.isBackdropPanelActive && !store.isTranslationActive && store.tool == tool },
            set: { if $0 { withAnimation(motionAnimation) { store.selectTool(tool) } } }
        )) { Label(tool.title, systemImage: tool.symbolName) }.help(tool.title)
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

    @ViewBuilder
    private func floatingPill<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        FloatingToolbar(spacing: 10, horizontalPadding: 12, verticalPadding: 6, shape: .capsule) {
            content()
        }
        .transition(pillTransition)
    }

    @ViewBuilder
    private var secondaryTopPills: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 6) {
                if copyFeedback {
                    floatingPill {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("已复制到剪贴板").font(.caption.weight(.medium))
                    }
                }
                if store.pendingCrop != nil {
                    floatingPill {
                        Image(systemName: "crop").foregroundStyle(Color.accentColor)
                        Text("已框选裁剪区域").font(.caption.weight(.medium))
                        Button("取消") { store.pendingCrop = nil }
                            .buttonStyle(.plain)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(Color.primary.opacity(0.09), in: Capsule())
                        Button("应用裁剪") { store.applyCrop() }
                            .buttonStyle(.plain)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3.5)
                            .background(Color.accentColor, in: Capsule())
                        if store.canResetCrop {
                            Button("恢复原图") { store.resetCrop() }
                                .buttonStyle(.plain)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(Color.primary.opacity(0.09), in: Capsule())
                        }
                    }
                } else if store.tool == .crop && store.canResetCrop {
                    floatingPill {
                        Image(systemName: "crop").foregroundStyle(Color.accentColor)
                        Text("已裁剪图像").font(.caption.weight(.medium))
                        Button("恢复原图") { store.resetCrop() }
                            .buttonStyle(.plain)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(Color.primary.opacity(0.09), in: Capsule())
                    }
                }
            }
        }
    }

    private var dockedAccessoryBar: some View {
        VStack(spacing: 0) {
            ZStack {
                HStack(spacing: 0) {
                    let pw = max(1, Int((store.document.canvasSize.width * store.document.scale).rounded())), ph = max(1, Int((store.document.canvasSize.height * store.document.scale).rounded()))
                    HStack(spacing: 8) {
                        Text("\(pw) × \(ph) px").font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                            .help(store.document.backdrop != nil ? "含背景美化的导出像素尺寸" : "导出像素尺寸")
                        if store.isHDRDisplayEnabled && store.isHDRDocument {
                            let peak = store.hdrMetadata.peakLinear
                            let ev = store.hdrMetadata.peakEV
                            let labelText = store.isHDRPreviewEnabled
                                ? String(format: "HDR %.1f×", peak)
                                : "SDR 预览"
                            Button {
                                store.isHDRPreviewEnabled.toggle()
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: store.isHDRPreviewEnabled ? "sun.max.fill" : "sun.min")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text(labelText)
                                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                }
                                .foregroundStyle(store.isHDRPreviewEnabled ? Color.orange : Color.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    (store.isHDRPreviewEnabled ? Color.orange.opacity(0.14) : Color.primary.opacity(0.07)),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .help(String(
                                format: "峰值亮度 %.2f× (+%.1f EV) · 当前屏幕最大 EDR %.1f× · 点击切换 HDR/SDR 预览",
                                peak, ev, store.screenPotentialEDR
                            ))
                        }
                    }
                    Spacer(minLength: 0)
                    FloatingToolbarMenu(title: "\(Int((store.zoom * 100).rounded()))%", help: "缩放比例") {
                        Button { store.resetZoomToFit() } label: {
                            if store.isAutoFitZoom { Label("适合窗口 (⌘0)", systemImage: "checkmark") } else { Text("适合窗口 (⌘0)") }
                        }
                        Divider()
                        ForEach(Self.zoomPresets, id: \.self) { level in
                            let isCurrent = !store.isAutoFitZoom && abs(store.zoom - level) < 0.015
                            let labelText = level == 1.0 ? "100% (⌘1)" : "\(Int((level * 100).rounded()))%"
                            Button { store.setZoom(level) } label: {
                                if isCurrent { Label(labelText, systemImage: "checkmark") } else { Text(labelText) }
                            }
                        }
                    }
                }.padding(.horizontal, 14)

                Group {
                    if store.isTranslationActive {
                        ImageIntelligenceActionBar(
                            store: store.translationStore,
                            onSelectDirection: { dir in Task { await store.translationStore.setDirection(dir, image: store.intelligenceImage) } },
                            onDownloadLanguagePack: { Task { await store.translationStore.prepareTranslationDownload(image: store.intelligenceImage) } },
                            onClose: { withAnimation(motionAnimation) { store.setTranslationActive(false) } }
                        )
                    } else if store.isBackdropPanelActive && store.document.backdrop != nil { backdropControls }
                    else if let kind = AnnotationContextKind.resolve(for: store) { AnnotationAttributesBar(store: store, kind: kind, compact: false) }
                }
            }.frame(height: 38).frame(maxWidth: .infinity).background(.bar)
            Divider()
        }
    }

    private var backdropControls: some View {
        HStack(spacing: 8) {
            ForEach(BackdropStylePreset.builtInPresets) { preset in
                let sw = preset.swatchColors
                Button { store.selectBackdropPreset(preset) } label: {
                    ZStack {
                        Circle().fill(LinearGradient(colors: [Color(red: sw.top.red, green: sw.top.green, blue: sw.top.blue), Color(red: sw.bottom.red, green: sw.bottom.green, blue: sw.bottom.blue)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        if preset == .adaptive { Image(systemName: "sparkles").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) }
                    }.frame(width: 18, height: 18).overlay(Circle().stroke(store.backdropPreset == preset ? Color.accentColor : Color.primary.opacity(0.22), lineWidth: store.backdropPreset == preset ? 2.2 : 0.8))
                }.buttonStyle(.plain).help(preset.title)
            }
            FloatingToolbarDivider(height: 20, horizontalPadding: 3)
            InlineBackdropCustomColorButton(selectedColor: $store.customBackdropColor, isSelected: store.backdropPreset == .custom, onHexFocusChange: { store.isEditingHexField = $0 }) { store.selectCustomBackdropColor(isEditing: $0) }
            FloatingToolbarDivider(height: 20, horizontalPadding: 3)
            LiquidGlassCompactSlider(
                value: $store.backdropPadding, range: store.backdropPaddingRange,
                symbol: "arrow.up.left.and.arrow.down.right", sliderWidth: 96, help: "背景留白边距",
                readoutText: "\(Int(store.backdropPadding.rounded()))"
            ) { store.updateBackdropPaddingLive(isEditing: $0) }
            FloatingToolbarDivider(height: 20, horizontalPadding: 3)
            FloatingToolbarButton(
                symbol: "trash",
                help: "移除背景美化",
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

    private var zoomShortcutButtons: some View {
        let bindings: [(String, KeyEquivalent, () -> Void)] = [("0", "0", { store.resetZoomToFit() }), ("1", "1", { store.setZoom(1.0) }), ("=", "=", { store.stepZoom(by: 0.15) }), ("-", "-", { store.stepZoom(by: -0.15) })]
        return ForEach(bindings, id: \.0) { item in
            Button("", action: item.2).modifier(ConditionalShortcut(active: !store.isEditingTextInput, key: item.1, modifiers: .command))
        }.opacity(0).frame(width: 0, height: 0).allowsHitTesting(false)
    }
}

private struct ConditionalShortcut: ViewModifier {
    let active: Bool
    let key: KeyEquivalent
    let modifiers: EventModifiers
    func body(content: Content) -> some View { if active { content.keyboardShortcut(key, modifiers: modifiers) } else { content } }
}
