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

    private var containsHan: Bool {
        recognizedText.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        }
    }

    var sourceLanguageLabel: String {
        let trimmed = recognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "原文" }
        return containsHan ? "中文（简体）" : "英语"
    }

    var targetLanguageLabel: String {
        switch direction {
        case .automatic:
            return containsHan ? "英语（美国）" : "中文（简体）"
        case .englishToChinese:
            return "中文（简体）"
        case .chineseToEnglish:
            return "英语（美国）"
        }
    }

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
            self.debouncedRetranslateTask = nil
            await self.runTranslation(cancelPendingDebounce: false)
        }
    }

    func runTranslation(cancelPendingDebounce: Bool = true) async {
        if cancelPendingDebounce {
            debouncedRetranslateTask?.cancel()
            debouncedRetranslateTask = nil
        }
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
            if error is CancellationError { return }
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
        panel?.show(near: anchorRect, expanded: autoTranslate, preferSideAnchor: preferSideAnchor)
        Task { await store.runOCR(on: image, autoTranslate: autoTranslate) }
    }

    func presentText(_ text: String, near anchorRect: NSRect = .zero) {
        ensurePanel()
        panel?.show(near: anchorRect, expanded: true, preferSideAnchor: false)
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
            contentRect: NSRect(x: 0, y: 0, width: 368, height: 236),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        minSize = NSSize(width: 320, height: 204)
        delegate = self
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true

        let effectView = NSVisualEffectView()
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.autoresizingMask = [.width, .height]

        let hosting = NSHostingView(rootView: QuickResultView(store: store))
        hosting.safeAreaRegions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        effectView.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: effectView.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            hosting.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effectView.trailingAnchor)
        ])
        contentView = effectView
    }

    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53 {
            close()
            return
        }
        super.sendEvent(event)
    }

    func updateHeight(expanded: Bool, animated: Bool) {
        let targetHeight: CGFloat = expanded ? 384 : 236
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

    func show(near anchorRect: NSRect, expanded: Bool, preferSideAnchor: Bool = false) {
        let size = NSSize(width: 368, height: expanded ? 384 : 236)
        let centerPt = NSPoint(x: anchorRect.midX, y: anchorRect.midY)
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(centerPt) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(anchorRect) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        if let screen = targetScreen {
            let visible = screen.visibleFrame
            let origin: NSPoint
            if anchorRect == .zero {
                origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
            } else {
                origin = anchoredOrigin(for: anchorRect, size: size, in: visible, sideFirst: preferSideAnchor)
            }
            setFrame(NSRect(origin: origin, size: size), display: true, animate: false)
        } else {
            setContentSize(size)
            center()
        }
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }

    private func anchoredOrigin(for anchorRect: NSRect, size: NSSize, in visible: NSRect, sideFirst: Bool) -> NSPoint {
        let centeredX = max(visible.minX + 12, min(visible.maxX - size.width - 12, anchorRect.midX - size.width / 2))
        let centeredY = max(visible.minY + 12, min(visible.maxY - size.height - 12, anchorRect.midY - size.height / 2))
        let candidates: [NSPoint] = sideFirst
            ? [
                NSPoint(x: anchorRect.maxX + 12, y: centeredY),
                NSPoint(x: anchorRect.minX - size.width - 12, y: centeredY)
            ]
            : [
                NSPoint(x: centeredX, y: anchorRect.minY - size.height - 10),
                NSPoint(x: anchorRect.maxX + 12, y: centeredY),
                NSPoint(x: anchorRect.minX - size.width - 12, y: centeredY),
                NSPoint(x: centeredX, y: anchorRect.maxY + 10)
            ]
        for pt in candidates {
            if pt.x >= visible.minX + 8, pt.x + size.width <= visible.maxX - 8,
               pt.y >= visible.minY + 8, pt.y + size.height <= visible.maxY - 8 {
                return pt
            }
        }
        return NSPoint(x: centeredX, y: centeredY)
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
            topBar

            VStack(alignment: .leading, spacing: 0) {
                sourceHeader
                ScrollView {
                    TextField("", text: $store.recognizedText, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5, weight: .regular))
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onChange(of: store.recognizedText) { _, _ in
                            store.scheduleDebouncedRetranslate()
                        }
                }
                .frame(
                    minHeight: store.isTranslationExpanded ? 54 : 96,
                    maxHeight: store.isTranslationExpanded ? 88 : .infinity
                )
                .padding(.top, 5)

                if store.isTranslationExpanded {
                    Divider()
                        .opacity(0.28)
                        .padding(.vertical, 10)
                    translationSection
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                footerBar
                    .padding(.top, 12)
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            hiddenShortcuts
        }
    }

    private var topBar: some View {
        ZStack {
            Picker("模式", selection: $store.isTranslationExpanded) {
                Text("识字").tag(false)
                Text("翻译").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 112)
            .onChange(of: store.isTranslationExpanded) { _, expanded in
                if expanded {
                    if store.translatedText.isEmpty || store.errorMessage != nil {
                        Task { await store.runTranslation() }
                    }
                } else {
                    store.errorMessage = nil
                }
            }

            HStack(spacing: 4) {
                Spacer(minLength: 0)
                Button {
                    store.isPinned.toggle()
                } label: {
                    Image(systemName: store.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(store.isPinned ? Color.accentColor : .secondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(store.isPinned ? Color.accentColor.opacity(0.14) : Color.clear))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(store.isPinned ? "取消钉住（失焦自动关闭）" : "钉住浮窗")
            }
        }
        .frame(height: 38)
        .padding(.leading, 36)
        .padding(.trailing, 14)
    }

    private var sourceHeader: some View {
        HStack(spacing: 4) {
            Text(store.sourceLanguageLabel)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            if store.isOCRRunning {
                ProgressView().controlSize(.mini)
            }
            Spacer(minLength: 4)
            Button {
                store.mergeNewlines()
            } label: {
                Image(systemName: "text.alignleft")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(store.recognizedText.isEmpty)
            .help("合并换行")
        }
    }

    private var translationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                DirectionMenuButton(
                    title: store.targetLanguageLabel,
                    currentDirection: store.direction
                ) { dir in
                    updateDirection(dir)
                }
                .fixedSize()

                if store.isTranslationRunning {
                    ProgressView().controlSize(.mini)
                }
                Spacer(minLength: 4)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let error = store.errorMessage {
                        Text(error)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.red)
                    } else {
                        Text(store.translatedText.isEmpty ? (store.isTranslationRunning ? "正在翻译…" : "暂无译文") : store.translatedText)
                            .font(.system(size: 14.5, weight: .regular))
                            .lineSpacing(3.5)
                            .foregroundStyle(store.translatedText.isEmpty ? Color.secondary : Color.accentColor)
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
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if store.isTranslationExpanded {
                pillCopyButton(
                    title: store.copiedTranslationFeedback ? "已拷贝" : "拷贝译文",
                    copied: store.copiedTranslationFeedback,
                    disabled: store.translatedText.isEmpty
                ) {
                    store.copyTranslatedText()
                }

                Button {
                    store.copySourceText()
                } label: {
                    Text(store.copiedSourceFeedback ? "✓ 已拷贝原文" : "拷贝原文")
                        .font(.system(size: 11.5))
                        .foregroundStyle(store.copiedSourceFeedback ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .disabled(store.recognizedText.isEmpty)

                Spacer(minLength: 4)
            } else {
                pillCopyButton(
                    title: store.copiedSourceFeedback ? "已拷贝" : "拷贝原文",
                    copied: store.copiedSourceFeedback,
                    disabled: store.recognizedText.isEmpty
                ) {
                    store.copySourceText()
                }
                Spacer(minLength: 4)
            }
        }
    }

    private func pillCopyButton(title: String, copied: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if copied {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(copied ? .green : .primary)
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .disabled(disabled)
    }

    private var hiddenShortcuts: some View {
        Group {
            Button("") { Task { await store.toggleTranslation() } }
                .keyboardShortcut("t", modifiers: .command)
            if store.isTranslationExpanded {
                Button("") { Task { await store.retranslate() } }
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
    }

    private func updateDirection(_ dir: TranslationDirection) {
        store.direction = dir
        Task { await store.runTranslation() }
    }
}

private struct DirectionMenuButton: NSViewRepresentable {
    let title: String
    let currentDirection: TranslationDirection
    let onSelect: (TranslationDirection) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: title, target: context.coordinator, action: #selector(Coordinator.openMenu(_:)))
        button.isBordered = false
        button.bezelStyle = .inline
        button.alignment = .left
        button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        button.contentTintColor = .controlAccentColor
        button.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold))
        button.imagePosition = .imageTrailing
        button.toolTip = "切换目标翻译方向"
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .vertical)
        button.sizeToFit()
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.currentDirection = currentDirection
        button.title = title
        button.sizeToFit()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        nsView.sizeToFit()
        return nsView.fittingSize
    }

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: (TranslationDirection) -> Void
        var currentDirection: TranslationDirection = .automatic

        init(onSelect: @escaping (TranslationDirection) -> Void) {
            self.onSelect = onSelect
        }

        @objc func openMenu(_ sender: NSButton) {
            let menu = NSMenu()
            let options: [(String, TranslationDirection)] = [
                ("自动识别", .automatic),
                ("英 → 中", .englishToChinese),
                ("中 → 英", .chineseToEnglish)
            ]
            for (index, option) in options.enumerated() {
                let item = NSMenuItem(title: option.0, action: #selector(pick(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.state = option.1 == currentDirection ? .on : .off
                menu.addItem(item)
            }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }

        @objc func pick(_ sender: NSMenuItem) {
            let dirs: [TranslationDirection] = [.automatic, .englishToChinese, .chineseToEnglish]
            guard dirs.indices.contains(sender.tag) else { return }
            onSelect(dirs[sender.tag])
        }
    }
}
