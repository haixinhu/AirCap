import AnnotationEditorKit
import OutputAndCloudKit
import SwiftUI
import VisionIntelKit

@MainActor
final class InlineSelectionToolbarModel: ObservableObject {
    @Published var qrResults: [BarcodeResult] = []
    @Published var isAnalyzingLiveText = false
}

struct InlineSelectionToolbar: View {
    @ObservedObject var editor: EditorStore
    @ObservedObject var model: InlineSelectionToolbarModel

    var onPin, onSave, onOpenDeepEditor, onCopyAndClose, onCancel: () -> Void
    var onStartScrolling: (() -> Void)? = nil
    var onCopyQR, onOpenQR: (BarcodeResult) -> Void

    @Namespace private var inlineNamespace
    private static let inlineTools: [EditorTool] = [.select, .rectangle, .ellipse, .arrow, .counter, .text, .freehand, .blur]

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                if let firstQR = model.qrResults.first { qrCapsule(for: firstQR) }

                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        ForEach(Self.inlineTools) { tool in
                            LiquidGlassIconButton(symbol: tool.symbolName, help: tool.title, isSelected: !editor.isIntelligenceActive && editor.tool == tool, size: 34, height: 32, iconSize: 15.5, namespace: inlineNamespace, id: "inline-tool") {
                                withAnimation(.spring(duration: 0.22, bounce: 0.2)) {
                                    editor.selectTool(editor.tool == tool ? .select : tool)
                                }
                            }
                        }
                        LiquidGlassDivider()
                        LiquidGlassIconButton(symbol: "arrow.uturn.backward", help: "撤销 (⌘Z)", isDisabled: !editor.canUndo && !editor.isEditingInlineText, size: 32, height: 32, iconSize: 14.5) { editor.undo() }
                        LiquidGlassDivider()
                        LiquidGlassIconButton(symbol: "text.viewfinder", help: "实况选字与原图翻译", isSelected: editor.isIntelligenceActive, size: 32, height: 32, iconSize: 14.5) {
                            withAnimation(.spring(duration: 0.22, bounce: 0.2)) {
                                editor.setIntelligenceActive(!editor.isIntelligenceActive)
                            }
                        }
                        if let onStartScrolling {
                            LiquidGlassIconButton(symbol: "arrow.up.and.down.text.horizontal", help: "滚动长截图", size: 32, height: 32, iconSize: 14.5, action: onStartScrolling)
                        }
                        LiquidGlassDivider()
                        LiquidGlassIconButton(symbol: "pin", help: "置顶贴图", size: 32, height: 32, iconSize: 14.5, action: onPin)
                        LiquidGlassIconButton(symbol: "square.and.arrow.down", help: "保存 PNG (⌘S)", size: 32, height: 32, iconSize: 14.5, action: onSave)
                        LiquidGlassIconButton(symbol: "slider.horizontal.3", help: "进入深度编辑器（背景美化、放大镜、聚光灯、裁剪旋转）", size: 32, height: 32, iconSize: 14.5, action: onOpenDeepEditor)
                        LiquidGlassIconButton(symbol: "xmark", help: "取消 (Esc)", size: 32, height: 32, iconSize: 14.5, action: onCancel)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5).glassEffect(.regular, in: .capsule)

                    Button(action: onCopyAndClose) {
                        Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 44, height: 42).contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
                    .help("复制并完成 (Enter / 双击)")
                }

                if editor.isIntelligenceActive {
                    ImageIntelligenceActionBar(
                        store: editor.translationStore, isTranslationMode: editor.isTranslationActive, isAnalyzingLiveText: model.isAnalyzingLiveText,
                        onToggleTranslation: { withAnimation(.spring(duration: 0.22, bounce: 0.2)) { editor.toggleTranslationInIntelligenceMode() } },
                        onCopyFullText: { Task { await editor.translationStore.copyFullSourceText(from: editor.document.image) } },
                        onSelectDirection: { dir in Task { await editor.translationStore.setDirection(dir, image: editor.document.image) } },
                        onDownloadLanguagePack: { Task { await editor.translationStore.prepareTranslationDownload(image: editor.document.image) } }
                    )
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.scale.combined(with: .opacity))
                } else if let kind = AnnotationContextKind.resolve(for: editor) {
                    AnnotationAttributesBar(store: editor, kind: kind, compact: true)
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .glassEffect(.regular, in: .capsule)
                        .transition(.scale.combined(with: .opacity))
                }
            }
        }
        .padding(10)
    }

    @ViewBuilder
    private func qrCapsule(for result: BarcodeResult) -> some View {
        BarcodeBannerPill(
            result: result,
            onCopy: { onCopyQR(result) },
            onOpen: BarcodeLinkPolicy.validatedWebURL(from: result.payload) != nil ? { onOpenQR(result) } : nil
        )
    }
}
