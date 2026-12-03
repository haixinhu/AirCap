import AnnotationEditorKit
import SwiftUI
import VisionIntelKit

@MainActor
final class InlineSelectionToolbarModel: ObservableObject {
    @Published var qrResults: [BarcodeResult] = []
}

struct InlineSelectionToolbar: View {
    @ObservedObject var editor: EditorStore
    @ObservedObject var model: InlineSelectionToolbarModel

    var onPin: () -> Void
    var onSave: () -> Void
    var onOpenDeepEditor: () -> Void
    var onCopyAndClose: () -> Void
    var onCancel: () -> Void
    var onCopyQR: (BarcodeResult) -> Void
    var onOpenQR: (BarcodeResult) -> Void

    @Namespace private var inlineNamespace

    private static let inlineTools: [(tool: EditorTool, symbol: String, title: String)] = [
        (.select, "cursorarrow", "选择"),
        (.rectangle, "rectangle", "矩形"),
        (.ellipse, "circle", "椭圆"),
        (.arrow, "arrow.up.right", "箭头"),
        (.counter, "1.circle", "编号"),
        (.text, "character.textbox", "文字"),
        (.freehand, "scribble.variable", "画笔"),
        (.blur, "drop.halffull", "模糊")
    ]

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                if let firstQR = model.qrResults.first {
                    qrCapsule(for: firstQR)
                }

                // Primary Liquid Glass capsule bar + sibling Copy CTA
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        ForEach(Self.inlineTools, id: \.tool) { item in
                            LiquidGlassIconButton(
                                symbol: item.symbol,
                                help: item.title,
                                isSelected: editor.tool == item.tool,
                                size: 34,
                                height: 32,
                                iconSize: 15.5,
                                namespace: inlineNamespace,
                                id: "inline-tool"
                            ) {
                                withAnimation(.spring(duration: 0.22, bounce: 0.2)) {
                                    editor.selectTool((editor.tool == item.tool) ? .select : item.tool)
                                }
                            }
                        }

                        LiquidGlassDivider()

                        LiquidGlassIconButton(
                            symbol: "arrow.uturn.backward",
                            help: "撤销 (⌘Z)",
                            isDisabled: !editor.canUndo && !editor.isEditingInlineText,
                            size: 32,
                            height: 32,
                            iconSize: 14.5
                        ) {
                            editor.undo()
                        }

                        LiquidGlassDivider()

                        LiquidGlassIconButton(
                            symbol: "pin",
                            help: "置顶贴图",
                            size: 32,
                            height: 32,
                            iconSize: 14.5,
                            action: onPin
                        )

                        LiquidGlassIconButton(
                            symbol: "square.and.arrow.down",
                            help: "保存 PNG (⌘S)",
                            size: 32,
                            height: 32,
                            iconSize: 14.5,
                            action: onSave
                        )

                        LiquidGlassIconButton(
                            symbol: "slider.horizontal.3",
                            help: "进入深度编辑器（背景美化、放大镜、聚光灯、裁剪旋转）",
                            size: 32,
                            height: 32,
                            iconSize: 14.5,
                            action: onOpenDeepEditor
                        )

                        LiquidGlassIconButton(
                            symbol: "xmark",
                            help: "取消 (Esc)",
                            size: 32,
                            height: 32,
                            iconSize: 14.5,
                            action: onCancel
                        )
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)

                    Button(action: onCopyAndClose) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 42)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
                    .help("复制并完成 (Enter / 双击)")
                }

                // Secondary context attributes capsule
                if let kind = activeContextKind {
                    HStack(spacing: 10) {
                        if kind != .blur {
                            InlineAnnotationColorPicker(
                                selectedColor: $editor.color,
                                usePopover: true,
                                onHexFocusChange: { editor.isEditingHexField = $0 }
                            ) { isEditing in
                                editor.applyLiveColor(isEditing: isEditing)
                            }
                        }

                        switch kind {
                        case .counter:
                            LiquidGlassDivider()
                            Stepper(
                                "编号 \(editor.nextCounterValue)",
                                value: Binding(
                                    get: { editor.nextCounterValue },
                                    set: { editor.updateSelectedCounterNumber($0) }
                                ),
                                in: 1...99
                            )
                            .controlSize(.small)
                            LiquidGlassDivider()
                            LiquidGlassCounterSizePicker(diameter: $editor.counterDiameter) {
                                editor.applyLiveCounterDiameter()
                            }
                        case .blur:
                            LiquidGlassBlurStrengthPicker(intensity: $editor.blurIntensity) { editing in
                                editor.applyLiveBlurIntensity(isEditing: editing)
                            }
                        case .text:
                            LiquidGlassDivider()
                            LiquidGlassTextSizePicker(textSize: $editor.textSize) {
                                editor.applyLiveTextSize()
                            }
                            LiquidGlassDivider()
                            LiquidGlassTextBackgroundToggle(isEnabled: $editor.textBackgroundEnabled) {
                                editor.applyLiveTextBackground()
                            }
                        case .shape:
                            LiquidGlassDivider()
                            LiquidGlassStrokeSizePicker(lineWidth: $editor.lineWidth) { editing in
                                editor.applyLiveLineWidth(isEditing: editing)
                            }
                        }

                        if editor.selectedID != nil {
                            LiquidGlassDivider()
                            LiquidGlassIconButton(
                                symbol: "trash",
                                help: "删除选中 (Delete)",
                                tint: .red,
                                size: 28,
                                height: 26,
                                iconSize: 13.5
                            ) {
                                editor.deleteSelected()
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .padding(10)
    }

    private enum InlineContextKind {
        case shape, counter, text, blur
    }

    private var activeContextKind: InlineContextKind? {
        if let selected = editor.selectedAnnotation {
            switch selected.kind {
            case .counter: return .counter
            case .text: return .text
            case .blur: return .blur
            default: return .shape
            }
        }
        switch editor.tool {
        case .select, .crop: return nil
        case .counter: return .counter
        case .text: return .text
        case .blur: return .blur
        default: return .shape
        }
    }

    @ViewBuilder
    private func qrCapsule(for result: BarcodeResult) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 15))
                .foregroundStyle(Color.accentColor)
            Text(BarcodeLinkPolicy.displaySummary(for: result.payload))
                .font(.callout)
                .lineLimit(1)
            Button("复制") {
                onCopyQR(result)
            }
            .buttonStyle(.glass)
            .controlSize(.small)

            if BarcodeLinkPolicy.validatedWebURL(from: result.payload) != nil {
                Button("打开") {
                    onOpenQR(result)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
    }
}
