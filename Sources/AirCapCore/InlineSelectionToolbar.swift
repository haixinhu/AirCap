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
    @ObservedObject private var preferences = AppPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var saveFormatLabel: String { editor.exportFormatLabel(using: preferences) }
    var saveHelp: String { editor.saveHelp(using: preferences) }

    var onPin: () -> Void
    var onSave: () -> Void
    var onOpenDeepEditor: () -> Void
    var onCopyAndClose: () -> Void
    var onCancel: () -> Void
    var onStartScrolling: (() -> Void)? = nil

    private static let inlineTools: [EditorTool] = [.select, .rectangle, .ellipse, .arrow, .counter, .text, .freehand, .highlighter, .blur]

    private var motionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.22, bounce: 0.2)
    }

    private var panelTransition: AnyTransition {
        reduceMotion ? .opacity : .scale.combined(with: .opacity)
    }

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    FloatingToolbar(spacing: 4, horizontalPadding: 10, verticalPadding: 5, shape: .capsule) {
                        ForEach(Self.inlineTools) { tool in
                            FloatingToolbarButton(
                                symbol: tool.symbolName,
                                help: tool.title,
                                isSelected: !editor.isTranslationActive && editor.tool == tool,
                                width: 34,
                                height: 32,
                                iconSize: 15.5
                            ) {
                                withAnimation(motionAnimation) {
                                    editor.selectTool((!editor.isTranslationActive && editor.tool == tool) ? .select : tool)
                                }
                            }
                        }
                        FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                        FloatingToolbarButton(
                            symbol: "arrow.uturn.backward",
                            help: "撤销 (⌘Z)",
                            isDisabled: !editor.canUndo && !editor.isEditingInlineText,
                            width: 32,
                            height: 32,
                            iconSize: 14.5
                        ) {
                            editor.undo()
                        }
                        FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                        FloatingToolbarButton(
                            symbol: "translate",
                            help: editor.isTranslationActive ? "退出翻译" : "原图翻译",
                            isSelected: editor.isTranslationActive,
                            width: 32,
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
                                width: 32,
                                height: 32,
                                iconSize: 14.5,
                                action: onStartScrolling
                            )
                        }
                        FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                        FloatingToolbarButton(
                            symbol: "pin",
                            help: "置顶贴图",
                            width: 32,
                            height: 32,
                            iconSize: 14.5,
                            action: onPin
                        )
                        FloatingToolbarButton(
                            symbol: "square.and.arrow.down",
                            help: saveHelp,
                            width: 32,
                            height: 32,
                            iconSize: 14.5,
                            action: onSave
                        )
                        FloatingToolbarButton(
                            symbol: "slider.horizontal.3",
                            help: "编辑",
                            width: 32,
                            height: 32,
                            iconSize: 14.5,
                            action: onOpenDeepEditor
                        )
                        FloatingToolbarButton(
                            symbol: "xmark",
                            help: "取消 (Esc)",
                            width: 32,
                            height: 32,
                            iconSize: 14.5,
                            action: onCancel
                        )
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
