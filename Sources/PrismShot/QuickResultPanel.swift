import AppKit
import SwiftUI
import TranslationKit

@MainActor
final class QuickResultPanel: NSPanel, NSWindowDelegate {
    private let store: QuickOCRStore

    init(store: QuickOCRStore) {
        self.store = store
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 268),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        hasShadow = true
        isMovableByWindowBackground = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        minSize = NSSize(width: 340, height: 220)
        delegate = self

        let rootView = QuickResultView(store: store)
        contentView = NSHostingView(rootView: rootView)
    }

    func updateHeight(expanded: Bool, animated: Bool) {
        let targetHeight: CGFloat = expanded ? 442 : 268
        guard abs(frame.height - targetHeight) > 4 else { return }
        var nextFrame = frame
        let topY = frame.maxY
        nextFrame.size.height = targetHeight
        nextFrame.origin.y = topY - targetHeight
        if let screen = screen ?? NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            if nextFrame.origin.y < visible.minY + 8 {
                nextFrame.origin.y = visible.minY + 8
            }
        }
        setFrame(nextFrame, display: true, animate: animated)
    }

    func show(near anchorRect: NSRect, preferSideAnchor: Bool = false) {
        let targetScreen = NSScreen.screens.first { $0.frame.intersects(anchorRect) }
            ?? NSScreen.main
            ?? NSScreen.screens.first

        if let screen = targetScreen {
            let visible = screen.visibleFrame
            let size = frame.size
            let origin: NSPoint
            if anchorRect == .zero {
                origin = NSPoint(
                    x: visible.midX - size.width / 2,
                    y: visible.midY - size.height / 2
                )
            } else if preferSideAnchor {
                origin = sideAnchoredOrigin(for: anchorRect, size: size, in: visible)
            } else {
                origin = regionAnchoredOrigin(for: anchorRect, size: size, in: visible)
            }
            setFrameOrigin(origin)
        } else {
            center()
        }

        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    private func regionAnchoredOrigin(for anchorRect: NSRect, size: NSSize, in visible: NSRect) -> NSPoint {
        let clampedX = max(visible.minX + 8, min(visible.maxX - size.width - 8, anchorRect.minX))
        let clampedY = max(visible.minY + 8, min(visible.maxY - size.height - 8, anchorRect.maxY - size.height))

        // 1. Directly below selection
        let belowY = anchorRect.minY - size.height - 10
        if belowY >= visible.minY + 8 {
            return NSPoint(x: clampedX, y: belowY)
        }
        // 2. Directly above selection
        let aboveY = anchorRect.maxY + 10
        if aboveY + size.height <= visible.maxY - 8 {
            return NSPoint(x: clampedX, y: aboveY)
        }
        // 3. Right of selection
        let rightX = anchorRect.maxX + 12
        if rightX + size.width <= visible.maxX - 8 {
            return NSPoint(x: rightX, y: clampedY)
        }
        // 4. Left of selection
        let leftX = anchorRect.minX - size.width - 12
        if leftX >= visible.minX + 8 {
            return NSPoint(x: leftX, y: clampedY)
        }
        // 5. Fallback for huge selections
        return NSPoint(
            x: max(visible.minX + 8, min(visible.maxX - size.width - 8, visible.midX - size.width / 2)),
            y: max(visible.minY + 8, min(visible.maxY - size.height - 8, visible.midY - size.height / 2))
        )
    }

    private func sideAnchoredOrigin(for anchorRect: NSRect, size: NSSize, in visible: NSRect) -> NSPoint {
        let clampedY = max(visible.minY + 8, min(visible.maxY - size.height - 8, anchorRect.maxY - size.height))

        // 1. Right of editor window
        let rightX = anchorRect.maxX + 12
        if rightX + size.width <= visible.maxX - 8 {
            return NSPoint(x: rightX, y: clampedY)
        }
        // 2. Left of editor window
        let leftX = anchorRect.minX - size.width - 12
        if leftX >= visible.minX + 8 {
            return NSPoint(x: leftX, y: clampedY)
        }
        // 3. Overlap right edge inside editor
        return NSPoint(
            x: max(visible.minX + 8, visible.maxX - size.width - 16),
            y: max(visible.minY + 8, min(visible.maxY - size.height - 8, anchorRect.maxY - size.height - 56))
        )
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    func windowDidResignKey(_ notification: Notification) {
        if !store.isPinned && !store.isTranslationRunning {
            close()
        }
    }
}

private struct QuickResultView: View {
    @ObservedObject var store: QuickOCRStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                sourceCard

                if store.isTranslationExpanded {
                    translationCard
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
        .ignoresSafeArea(.all)
    }

    // MARK: - Native Header Clearing Traffic Lights

    private var headerBar: some View {
        HStack(spacing: 8) {
            if store.isTranslationExpanded {
                Picker("翻译方向", selection: $store.direction) {
                    Text("自动").tag(TranslationDirection.automatic)
                    Text("英 → 中").tag(TranslationDirection.englishToChinese)
                    Text("中 → 英").tag(TranslationDirection.chineseToEnglish)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 92)
                .onChange(of: store.direction) { _, _ in
                    Task { await store.runTranslation() }
                }
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "text.viewfinder")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("文字识别")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }

            if store.isOCRRunning || store.isTranslationRunning {
                ProgressView()
                    .controlSize(.mini)
            }

            Spacer(minLength: 0)

            Button {
                store.isPinned.toggle()
            } label: {
                Image(systemName: store.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(store.isPinned ? Color.accentColor : .secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle().fill(store.isPinned ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(store.isPinned ? "取消钉住（点击空白自动关闭）" : "钉住浮窗")

            Button {
                Task { await store.toggleTranslation() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "translate")
                        .font(.system(size: 11, weight: .semibold))
                    Text("翻译")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(store.isTranslationExpanded ? .white : .primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(store.isTranslationExpanded ? Color.accentColor : Color.primary.opacity(0.08))
                )
            }
            .buttonStyle(.plain)
            .keyboardShortcut("t", modifiers: .command)
            .disabled(store.recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !store.isTranslationExpanded)
            .help("展开/收起翻译 (⌘T)")
        }
        .frame(height: 36)
        .padding(.leading, 72)
        .padding(.trailing, 12)
    }

    // MARK: - Upper Source Card

    private var sourceCard: some View {
        VStack(spacing: 0) {
            TextEditor(text: $store.recognizedText)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 4)

            Divider()
                .opacity(0.45)

            HStack(spacing: 8) {
                Text(store.status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button {
                    store.mergeNewlines()
                } label: {
                    Label("合并换行", systemImage: "text.alignleft")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.recognizedText.isEmpty)
                .help("合并多余换行（保留列表项）")

                Button {
                    store.copySourceText()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: store.copiedSourceFeedback ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(store.copiedSourceFeedback ? .green : .secondary)
                        Text(store.copiedSourceFeedback ? "已复制" : "复制")
                            .foregroundStyle(store.copiedSourceFeedback ? .green : .secondary)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.recognizedText.isEmpty)
                .help("复制识别文本")

                if store.isTranslationExpanded {
                    Button {
                        Task { await store.retranslate() }
                    } label: {
                        Label("重译", systemImage: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(store.recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isTranslationRunning)
                    .help("重新翻译 (⌘↩)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(
            Color.primary.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
        )
    }

    // MARK: - Lower Translation Card

    private var translationCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "apple.logo")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text("Apple 本地翻译")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                Button {
                    store.copyTranslatedText()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: store.copiedTranslationFeedback ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(store.copiedTranslationFeedback ? .green : .secondary)
                        Text(store.copiedTranslationFeedback ? "已复制" : "复制译文")
                            .foregroundStyle(store.copiedTranslationFeedback ? .green : .secondary)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.translatedText.isEmpty)
                .help("复制译文")
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)

            Divider()
                .opacity(0.45)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let error = store.errorMessage {
                        Text(error)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.red)
                    } else {
                        Text(store.translatedText.isEmpty ? (store.isTranslationRunning ? "正在翻译…" : "暂无译文") : store.translatedText)
                            .font(.system(size: 13.5))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }

                    if store.downloadSource != nil, store.downloadTarget != nil, store.errorMessage != nil {
                        Button("下载系统语言包并重试") {
                            Task { await store.prepareTranslationDownload() }
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                    }
                }
                .padding(10)
            }
        }
        .background(
            Color.primary.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.8)
        )
    }
}
