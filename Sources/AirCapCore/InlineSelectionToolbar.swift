import AnnotationEditorKit
import CoreFoundationKit
import IntelligenceOverlayKit
import SwiftUI

@MainActor
final class InlineSelectionToolbarModel: ObservableObject {
    @Published var isAnalyzingLiveText = false
}

struct InlineToolbarRootView: View {
    let editor: EditorStore
    let toolbar: InlineSelectionToolbar

    var body: some View {
        if ArchitectureFlags.observableEditorEnabled {
            toolbar
        } else {
            LegacyObservedEditorBridge(store: editor) {
                toolbar
            }
        }
    }
}

struct InlineSelectionToolbar: View {
    let editor: EditorStore
    @ObservedObject var model: InlineSelectionToolbarModel
    @ObservedObject var preferences: AppPreferences = .shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var saveFormatLabel: String { editor.exportFormatLabel(using: preferences) }
    var saveHelp: String { editor.saveHelp(using: preferences) }

    var onPin: () -> Void
    var onSave: () -> Void
    var onOpenDeepEditor: () -> Void
    var onCopyAndClose: () -> Void
    var onCancel: () -> Void
    var onStartScrolling: (() -> Void)? = nil

    private static let shapeTools: [EditorTool] = [.arrow, .rectangle, .ellipse, .text, .counter]
    private static let inkAndRedactTools: [EditorTool] = [.highlighter, .freehand, .blur]

    private var motionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.22, bounce: 0.2)
    }

    private var panelTransition: AnyTransition {
        reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity)
    }

    @ViewBuilder
    private func toolButton(_ tool: EditorTool) -> some View {
        FloatingToolbarButton(
            symbol: tool.symbolName,
            help: tool.helpTitle,
            isSelected: !editor.isTranslationActive && editor.tool == tool,
            width: 32,
            height: 32,
            iconSize: 15
        ) {
            withAnimation(motionAnimation) {
                editor.selectTool((!editor.isTranslationActive && editor.tool == tool) ? .select : tool)
            }
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(alignment: .center, spacing: 8) {
                HStack(spacing: 8) {
                    // Capsule 1: Semantic annotation tools + undo
                    FloatingToolbar(spacing: 3, horizontalPadding: 9, verticalPadding: 5, shape: .capsule) {
                        toolButton(.select)
                        FloatingToolbarDivider(height: 18, horizontalPadding: 2)
                        ForEach(Self.shapeTools) { toolButton($0) }
                        FloatingToolbarDivider(height: 18, horizontalPadding: 2)
                        ForEach(Self.inkAndRedactTools) { toolButton($0) }
                        FloatingToolbarDivider(height: 18, horizontalPadding: 2)
                        FloatingToolbarButton(
                            symbol: "arrow.uturn.backward",
                            help: "撤销 (⌘Z)",
                            isDisabled: !editor.canUndo && !editor.isEditingInlineText,
                            width: 30,
                            height: 32,
                            iconSize: 14
                        ) {
                            editor.undo()
                        }
                    }

                    // Capsule 2: Smart actions & outputs (isolated from destructive Cancel)
                    FloatingToolbar(spacing: 3, horizontalPadding: 8, verticalPadding: 5, shape: .capsule) {
                        FloatingToolbarButton(
                            symbol: "translate",
                            help: editor.isTranslationActive ? "退出翻译" : "原图翻译",
                            isSelected: editor.isTranslationActive,
                            width: 30,
                            height: 32,
                            iconSize: 14.5
                        ) {
                            withAnimation(motionAnimation) {
                                editor.setTranslationActive(!editor.isTranslationActive)
                            }
                        }
                        if let onStartScrolling {
                            FloatingToolbarButton(
                                symbol: "arrow.up.and.down.text.horizontal",
                                help: "滚动长截图",
                                width: 30,
                                height: 32,
                                iconSize: 14.5,
                                action: onStartScrolling
                            )
                        }
                        FloatingToolbarDivider(height: 18, horizontalPadding: 2)
                        FloatingToolbarButton(symbol: "pin", help: "置顶贴图", width: 30, height: 32, iconSize: 14.5, action: onPin)
                        FloatingToolbarButton(symbol: "square.and.arrow.down", help: saveHelp, width: 30, height: 32, iconSize: 14.5, action: onSave)
                        FloatingToolbarButton(symbol: "slider.horizontal.3", help: "打开编辑器", width: 30, height: 32, iconSize: 14.5, action: onOpenDeepEditor)
                    }

                    // Isolated Cancel & Prominent Confirm Copy
                    FloatingToolbar(spacing: 0, horizontalPadding: 5, verticalPadding: 5, shape: .capsule) {
                        FloatingToolbarButton(symbol: "xmark", help: "取消 (Esc)", width: 32, height: 32, iconSize: 14.5, action: onCancel)
                    }

                    FloatingToolbarButton(
                        symbol: "checkmark",
                        help: "复制 (Enter)",
                        isProminent: true,
                        width: 44,
                        height: 42,
                        iconSize: 15,
                        iconWeight: .bold,
                        action: onCopyAndClose
                    )
                }

                if editor.isTranslationActive {
                    FloatingToolbar(spacing: 4, horizontalPadding: 12, verticalPadding: 6, shape: .capsule) {
                        ImageIntelligenceActionBar(
                            store: editor.translationStore,
                            onSelectDirection: { dir in
                                let image = editor.intelligenceImage
                                let ctx = editor.sessionContext
                                Task {
                                    await CaptureSessionContext.$current.withValue(ctx) {
                                        await editor.translationStore.setDirection(dir, image: image)
                                    }
                                }
                            },
                            onDownloadLanguagePack: {
                                let image = editor.intelligenceImage
                                let ctx = editor.sessionContext
                                Task {
                                    await CaptureSessionContext.$current.withValue(ctx) {
                                        await editor.translationStore.prepareTranslationDownload(image: image)
                                    }
                                }
                            },
                            onClose: {
                                withAnimation(motionAnimation) {
                                    editor.setTranslationActive(false)
                                }
                            }
                        )
                    }
                    .transition(panelTransition)
                } else if let kind = AnnotationContextKind.resolve(for: editor) {
                    FloatingToolbar(spacing: 4, horizontalPadding: 14, verticalPadding: 6, shape: .capsule) {
                        AnnotationAttributesBar(store: editor, kind: kind, compact: true)
                    }
                    .transition(panelTransition)
                }
            }
        }
        .padding(8)
        .fixedSize()
    }
}
