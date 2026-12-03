import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import TranslationKit
import VisionIntelKit

public enum QuickResultMode: Equatable {
    case ocr, translation
}

@MainActor
public final class QuickOCRStore: ObservableObject {
    @Published public var isTranslationExpanded = false {
        didSet {
            if oldValue != isTranslationExpanded { onExpansionChanged?(isTranslationExpanded) }
        }
    }
    @Published public var recognizedText = ""
    @Published public var translatedText = ""
    @Published public var direction: TranslationDirection = .automatic
    @Published public var isPinned = false
    @Published public var isOCRRunning = false
    @Published public var isTranslationRunning = false
    @Published public var status = "准备识别"
    @Published public var errorMessage: String?
    @Published public var downloadSource: Locale.Language?
    @Published public var downloadTarget: Locale.Language?
    @Published public var copiedSourceFeedback = false
    @Published public var copiedTranslationFeedback = false

    public var onExpansionChanged: ((Bool) -> Void)?
    private var debouncedRetranslateTask: Task<Void, Never>?

    public init() {}

    public var mode: QuickResultMode { isTranslationExpanded ? .translation : .ocr }

    func reset(autoTranslate: Bool = false) {
        debouncedRetranslateTask?.cancel()
        debouncedRetranslateTask = nil
        isTranslationExpanded = autoTranslate
        recognizedText = ""
        translatedText = ""
        isOCRRunning = false
        isTranslationRunning = false
        status = "正在识别文字…"
        errorMessage = nil
        downloadSource = nil
        downloadTarget = nil
        copiedSourceFeedback = false
        copiedTranslationFeedback = false
    }

    public func runOCR(on image: CGImage, autoTranslate: Bool = false) async {
        reset(autoTranslate: autoTranslate)
        isOCRRunning = true
        defer { isOCRRunning = false }

        do {
            let result = try await OCRService.recognize(image: image)
            recognizedText = result.lines.joined(separator: "\n")
            status = recognizedText.isEmpty ? "未识别到可提取的文字" : "识别完成 · 共 \(result.lines.count) 行"
            if result.accurateTimedOut { status += "（已超时降级）" }
            if autoTranslate && !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await runTranslation()
            }
        } catch {
            errorMessage = error.localizedDescription
            status = "识别失败"
        }
    }

    public func loadAndTranslate(text: String, autoTranslate: Bool = true) async {
        reset(autoTranslate: autoTranslate)
        recognizedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        status = recognizedText.isEmpty ? "没有可翻译的文字" : "已载入文字"
        if autoTranslate && !recognizedText.isEmpty {
            await runTranslation()
        }
    }

    public func mergeNewlines() {
        let lines = recognizedText.components(separatedBy: .newlines)
        var paragraphs: [String] = []
        var current = ""

        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if !current.isEmpty { paragraphs.append(current); current = "" }
                continue
            }
            if isListItemStart(line) {
                if !current.isEmpty { paragraphs.append(current) }
                current = line
                continue
            }
            if current.isEmpty {
                current = line
            } else {
                let lastIsHan = current.last.map { String($0).range(of: #"\p{Han}"#, options: .regularExpression) != nil } ?? false
                let nextIsHan = line.first.map { String($0).range(of: #"\p{Han}"#, options: .regularExpression) != nil } ?? false
                current += (lastIsHan && nextIsHan) ? line : " " + line
            }
        }
        if !current.isEmpty { paragraphs.append(current) }
        recognizedText = paragraphs.joined(separator: "\n\n")
        status = "已合并多余换行"
    }

    private func isListItemStart(_ line: String) -> Bool {
        ["•", "·", "●", "◦", "▪", "- ", "* "].contains(where: { line.hasPrefix($0) })
            || line.range(of: #"^\d+[\.、\)]\s*"#, options: .regularExpression) != nil
    }

    func toggleTranslation() async {
        if isTranslationExpanded {
            isTranslationExpanded = false
            errorMessage = nil
        } else {
            isTranslationExpanded = true
            if translatedText.isEmpty || errorMessage != nil { await runTranslation() }
        }
    }

    func retranslate() async {
        isTranslationExpanded = true
        await runTranslation()
    }

    public func switchToTranslation() async { await retranslate() }

    public func switchBackToSource() {
        debouncedRetranslateTask?.cancel()
        debouncedRetranslateTask = nil
        isTranslationExpanded = false
        errorMessage = nil
        status = "可编辑原文后重新翻译"
    }

    func scheduleDebouncedRetranslate() {
        debouncedRetranslateTask?.cancel()
        debouncedRetranslateTask = nil
        guard isTranslationExpanded, !isOCRRunning,
              !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        debouncedRetranslateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, self.isTranslationExpanded else { return }
            await self.runTranslation()
        }
    }

    func runTranslation() async {
        debouncedRetranslateTask?.cancel()
        debouncedRetranslateTask = nil
        guard !isTranslationRunning else { return }
        let source = recognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { errorMessage = "没有可翻译的文字"; return }
        isTranslationRunning = true
        errorMessage = nil
        downloadSource = nil
        downloadTarget = nil
        status = "正在本地翻译…"
        defer { isTranslationRunning = false }

        do {
            let result = try await TranslationService.translate(source, direction: direction)
            if let translated = result.translatedText {
                translatedText = translated
                status = result.status
            } else {
                translatedText = ""
                downloadSource = result.sourceLanguage
                downloadTarget = result.targetLanguage
                errorMessage = result.status
                status = "需要准备语言包"
            }
        } catch {
            if case TranslationServiceError.unavailable(_, let sourceLang, let targetLang) = error {
                downloadSource = sourceLang
                downloadTarget = targetLang
            }
            errorMessage = error.localizedDescription
            status = "翻译失败"
        }
    }

    public func prepareTranslationDownload() async {
        guard let source = downloadSource, let target = downloadTarget else { return }
        isTranslationRunning = true
        errorMessage = nil
        status = "正在调用系统界面准备语言包…"
        let prepared = await TranslationDownloadCoordinator().prepare(source: source, target: target)
        isTranslationRunning = false
        guard prepared else {
            errorMessage = "语言包准备未完成，请重试或前往系统设置下载"
            status = "翻译未完成"
            return
        }
        downloadSource = nil
        downloadTarget = nil
        await runTranslation()
    }

    func copySourceText() { copy(recognizedText, successStatus: "已复制识别原文", isTranslation: false) }
    func copyTranslatedText() { copy(translatedText, successStatus: "已复制译文", isTranslation: true) }
    public func copyCurrentText() { isTranslationExpanded ? copyTranslatedText() : copySourceText() }

    private func copy(_ text: String, successStatus: String, isTranslation: Bool) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            errorMessage = "系统剪贴板拒绝写入"
            return
        }
        status = successStatus
        if isTranslation { copiedTranslationFeedback = true } else { copiedSourceFeedback = true }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.0))
            if isTranslation { self?.copiedTranslationFeedback = false } else { self?.copiedSourceFeedback = false }
        }
    }
}

@MainActor
final class QuickOCRController {
    let store = QuickOCRStore()
    private var panel: QuickResultPanel?

    func present(image: CGImage, near anchorRect: NSRect, autoTranslate: Bool = false, preferSideAnchor: Bool = false) {
        ensurePanel()
        panel?.updateHeight(expanded: autoTranslate, animated: false)
        panel?.show(near: anchorRect, preferSideAnchor: preferSideAnchor)
        Task { await store.runOCR(on: image, autoTranslate: autoTranslate) }
    }

    func presentText(_ text: String, near anchorRect: NSRect = .zero) {
        ensurePanel()
        panel?.updateHeight(expanded: true, animated: false)
        panel?.show(near: anchorRect, preferSideAnchor: false)
        Task { await store.loadAndTranslate(text: text, autoTranslate: true) }
    }

    private func ensurePanel() {
        if panel == nil {
            let newPanel = QuickResultPanel(store: store)
            store.onExpansionChanged = { [weak newPanel] expanded in
                newPanel?.updateHeight(expanded: expanded, animated: true)
            }
            panel = newPanel
        }
    }

    func close() { panel?.close() }
}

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
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        contentView = NSHostingView(rootView: QuickResultView(store: store))
    }

    func updateHeight(expanded: Bool, animated: Bool) {
        let targetHeight: CGFloat = expanded ? 442 : 268
        guard abs(frame.height - targetHeight) > 4 else { return }
        var nextFrame = frame
        let topY = frame.maxY
        nextFrame.size.height = targetHeight
        nextFrame.origin.y = topY - targetHeight
        if let screen = screen ?? NSScreen.main ?? NSScreen.screens.first {
            nextFrame.origin.y = max(screen.visibleFrame.minY + 8, nextFrame.origin.y)
        }
        setFrame(nextFrame, display: true, animate: animated)
    }

    func show(near anchorRect: NSRect, preferSideAnchor: Bool = false) {
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchorRect) }) ?? NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let size = frame.size
            let origin: NSPoint
            if anchorRect == .zero {
                origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
            } else {
                origin = anchoredOrigin(for: anchorRect, size: size, in: visible, sideFirst: preferSideAnchor)
            }
            setFrameOrigin(origin)
        } else {
            center()
        }
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    private func anchoredOrigin(for anchorRect: NSRect, size: NSSize, in visible: NSRect, sideFirst: Bool) -> NSPoint {
        let clampedX = max(visible.minX + 8, min(visible.maxX - size.width - 8, anchorRect.minX))
        let clampedY = max(visible.minY + 8, min(visible.maxY - size.height - 8, anchorRect.maxY - size.height))
        let candidates: [NSPoint] = sideFirst
            ? [
                NSPoint(x: anchorRect.maxX + 12, y: clampedY),
                NSPoint(x: anchorRect.minX - size.width - 12, y: clampedY)
            ]
            : [
                NSPoint(x: clampedX, y: anchorRect.minY - size.height - 10),
                NSPoint(x: clampedX, y: anchorRect.maxY + 10),
                NSPoint(x: anchorRect.maxX + 12, y: clampedY),
                NSPoint(x: anchorRect.minX - size.width - 12, y: clampedY)
            ]
        for pt in candidates {
            if pt.x >= visible.minX + 8, pt.x + size.width <= visible.maxX - 8,
               pt.y >= visible.minY + 8, pt.y + size.height <= visible.maxY - 8 {
                return pt
            }
        }
        return NSPoint(
            x: max(visible.minX + 8, min(visible.maxX - size.width - 8, visible.midX - size.width / 2)),
            y: max(visible.minY + 8, min(visible.maxY - size.height - 8, visible.midY - size.height / 2))
        )
    }

    override func cancelOperation(_ sender: Any?) { close() }

    func windowDidResignKey(_ notification: Notification) {
        if !store.isPinned && !store.isTranslationRunning { close() }
    }
}

private struct QuickResultView: View {
    @ObservedObject var store: QuickOCRStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider()
            QuickResultCardsView(store: store)
                .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
        .ignoresSafeArea(.all)
    }

    private var headerBar: some View {
        ZStack {
            Picker("模式", selection: $store.isTranslationExpanded) {
                Text("识字").tag(false)
                Text("翻译").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 124)
            .onChange(of: store.isTranslationExpanded) { _, expanded in
                if expanded {
                    if store.translatedText.isEmpty || store.errorMessage != nil { Task { await store.runTranslation() } }
                } else {
                    store.errorMessage = nil
                }
            }

            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button("") { Task { await store.toggleTranslation() } }
                    .keyboardShortcut("t", modifiers: .command)
                    .frame(width: 0, height: 0).opacity(0)

                Button { store.isPinned.toggle() } label: {
                    Image(systemName: store.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(store.isPinned ? Color.accentColor : .secondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(store.isPinned ? Color.accentColor.opacity(0.14) : Color.clear))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(store.isPinned ? "取消钉住（点击空白自动关闭）" : "钉住浮窗")
            }
        }
        .frame(height: 36)
        .padding(.leading, 34)
        .padding(.trailing, 12)
    }
}

struct QuickResultCardsView: View {
    @ObservedObject var store: QuickOCRStore
    var onTextEditorFocusChange: ((Bool) -> Void)? = nil
    @FocusState private var isSourceFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            sourceCard
            if store.isTranslationExpanded {
                translationCard.transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: isSourceFocused) { _, focused in
            onTextEditorFocusChange?(focused)
        }
        .onDisappear {
            onTextEditorFocusChange?(false)
        }
    }

    private var sourceCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("原文").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                if store.isOCRRunning { ProgressView().controlSize(.mini) }
                Spacer(minLength: 4)
                Button { store.mergeNewlines() } label: {
                    Label("合并换行", systemImage: "text.alignleft")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 3).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.recognizedText.isEmpty)
                .help("合并多余换行（保留列表项）")

                copyButton(copied: store.copiedSourceFeedback, disabled: store.recognizedText.isEmpty, help: "复制识别原文") {
                    store.copySourceText()
                }
                if store.isTranslationExpanded {
                    Button("") { Task { await store.retranslate() } }
                        .keyboardShortcut(.return, modifiers: .command)
                        .frame(width: 0, height: 0).opacity(0)
                }
            }
            .padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 4)

            Divider().opacity(0.45)

            TextEditor(text: $store.recognizedText)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .focused($isSourceFocused)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .onChange(of: store.recognizedText) { _, _ in store.scheduleDebouncedRetranslate() }
        }
        .cardSurface()
    }

    private var translationCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("译文").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Picker("翻译方向", selection: $store.direction) {
                    Text("自动").tag(TranslationDirection.automatic)
                    Text("英 → 中").tag(TranslationDirection.englishToChinese)
                    Text("中 → 英").tag(TranslationDirection.chineseToEnglish)
                }
                .labelsHidden().controlSize(.mini).frame(width: 78)
                .onChange(of: store.direction) { _, _ in Task { await store.runTranslation() } }

                if store.isTranslationRunning { ProgressView().controlSize(.mini) }
                Spacer(minLength: 4)
                copyButton(copied: store.copiedTranslationFeedback, disabled: store.translatedText.isEmpty, help: "复制译文") {
                    store.copyTranslatedText()
                }
            }
            .padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 4)

            Divider().opacity(0.45)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let error = store.errorMessage {
                        Text(error).font(.system(size: 12.5)).foregroundStyle(.red)
                    } else {
                        Text(store.translatedText.isEmpty ? (store.isTranslationRunning ? "正在翻译…" : "暂无译文") : store.translatedText)
                            .font(.system(size: 13.5))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    if store.downloadSource != nil, store.downloadTarget != nil, store.errorMessage != nil {
                        Button("下载系统语言包并重试") { Task { await store.prepareTranslationDownload() } }
                            .buttonStyle(.glassProminent).controlSize(.small)
                    }
                }
                .padding(10)
            }
        }
        .cardSurface()
    }

    private func copyButton(copied: Bool, disabled: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                Text(copied ? "已复制" : "复制")
            }
            .foregroundStyle(copied ? .green : .secondary)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 6).padding(.vertical, 3).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }
}

private extension View {
    func cardSurface() -> some View {
        background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.8))
    }
}
