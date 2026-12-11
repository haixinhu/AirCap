import AnnotationEditorKit
import OutputAndCloudKit
import SwiftUI

@MainActor
final class InlineSelectionToolbarModel: ObservableObject {
    @Published var isAnalyzingLiveText = false
}

struct InlineSelectionToolbar: View {
    @ObservedObject var editor: EditorStore
    @ObservedObject var model: InlineSelectionToolbarModel
    @ObservedObject private var preferences = AppPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var motionAnimation: Animation { reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.22, bounce: 0.2) }
    private var panelTransition: AnyTransition { reduceMotion ? .opacity : .scale.combined(with: .opacity) }

    var saveFormatLabel: String { editor.exportFormatLabel(using: preferences) }
    var saveHelp: String { editor.saveHelp(using: preferences) }

    var onPin, onSave, onOpenDeepEditor, onCopyAndClose, onCancel: () -> Void
    var onStartScrolling: (() -> Void)? = nil

    @Namespace private var inlineNamespace
    private static let inlineTools: [EditorTool] = [.select, .rectangle, .ellipse, .arrow, .counter, .text, .freehand, .blur]

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    FloatingToolbar {
                        ForEach(Self.inlineTools) { tool in
                            LiquidGlassIconButton(symbol: tool.symbolName, help: tool.title, isSelected: !editor.isIntelligenceActive && editor.tool == tool, size: 34, height: 32, iconSize: 15.5, namespace: inlineNamespace, id: "inline-tool") {
                                withAnimation(motionAnimation) {
                                    editor.selectTool(editor.tool == tool ? .select : tool)
                                }
                            }
                        }
                        LiquidGlassDivider()
                        LiquidGlassIconButton(symbol: "arrow.uturn.backward", help: "撤销 (⌘Z)", isDisabled: !editor.canUndo && !editor.isEditingInlineText, size: 32, height: 32, iconSize: 14.5) { editor.undo() }
                        LiquidGlassDivider()
                        LiquidGlassIconButton(symbol: "text.viewfinder", help: "实况选字与原图翻译", isSelected: editor.isIntelligenceActive, size: 32, height: 32, iconSize: 14.5) {
                            withAnimation(motionAnimation) {
                                editor.setIntelligenceActive(!editor.isIntelligenceActive)
                            }
                        }
                        if let onStartScrolling {
                            LiquidGlassIconButton(symbol: "arrow.up.and.down.text.horizontal", help: "滚动长截图", size: 32, height: 32, iconSize: 14.5, action: onStartScrolling)
                        }
                        LiquidGlassDivider()
                        LiquidGlassIconButton(symbol: "pin", help: "置顶贴图", size: 32, height: 32, iconSize: 14.5, action: onPin)
                        LiquidGlassIconButton(symbol: "square.and.arrow.down", help: saveHelp, size: 32, height: 32, iconSize: 14.5, action: onSave)
                        LiquidGlassIconButton(symbol: "slider.horizontal.3", help: "进入深度编辑器（背景美化、放大镜、聚光灯、裁剪旋转）", size: 32, height: 32, iconSize: 14.5, action: onOpenDeepEditor)
                        LiquidGlassIconButton(symbol: "xmark", help: "取消 (Esc)", size: 32, height: 32, iconSize: 14.5, action: onCancel)
                    }

                    Button(action: onCopyAndClose) {
                        Image(systemName: "checkmark").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 44, height: 42).contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
                    .help("复制并完成 (Enter / 双击)")
                }

                if editor.isIntelligenceActive {
                    FloatingToolbar {
                        ImageIntelligenceActionBar(
                            store: editor.translationStore, isTranslationMode: editor.isTranslationActive, isAnalyzingLiveText: model.isAnalyzingLiveText,
                            onToggleTranslation: { withAnimation(motionAnimation) { editor.toggleTranslationInIntelligenceMode() } },
                            onCopyFullText: { Task { await editor.translationStore.copyFullSourceText(from: editor.document.image) } },
                            onSelectDirection: { dir in Task { await editor.translationStore.setDirection(dir, image: editor.document.image) } },
                            onDownloadLanguagePack: { Task { await editor.translationStore.prepareTranslationDownload(image: editor.document.image) } }
                        )
                    }
                    .transition(panelTransition)
                } else if let kind = AnnotationContextKind.resolve(for: editor) {
                    FloatingToolbar {
                        AnnotationAttributesBar(store: editor, kind: kind, compact: true)
                    }
                    .transition(panelTransition)
                }
            }
        }
        .padding(10)
    }
}
