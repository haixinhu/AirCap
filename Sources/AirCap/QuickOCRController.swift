import AppKit
import CoreGraphics
import Foundation
import TranslationKit
import VisionIntelKit

enum QuickResultMode: Equatable {
    case ocr
    case translation
}

@MainActor
final class QuickOCRStore: ObservableObject {
    @Published var isTranslationExpanded = false {
        didSet {
            if oldValue != isTranslationExpanded {
                onExpansionChanged?(isTranslationExpanded)
            }
        }
    }
    @Published var recognizedText = ""
    @Published var translatedText = ""
    @Published var direction: TranslationDirection = .automatic
    @Published var isPinned = false
    @Published var isOCRRunning = false
    @Published var isTranslationRunning = false
    @Published var status = "准备识别"
    @Published var errorMessage: String?
    @Published var downloadSource: Locale.Language?
    @Published var downloadTarget: Locale.Language?
    @Published var copiedSourceFeedback = false
    @Published var copiedTranslationFeedback = false

    var onExpansionChanged: ((Bool) -> Void)?
    private var debouncedRetranslateTask: Task<Void, Never>?

    var mode: QuickResultMode {
        isTranslationExpanded ? .translation : .ocr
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

    func runOCR(on image: CGImage, autoTranslate: Bool = false) async {
        reset(autoTranslate: autoTranslate)
        isOCRRunning = true
        defer { isOCRRunning = false }

        do {
            let result = try await OCRService.recognize(image: image)
            recognizedText = result.lines.joined(separator: "\n")
            status = recognizedText.isEmpty
                ? "未识别到可提取的文字"
                : "识别完成 · 共 \(result.lines.count) 行"
            if result.accurateTimedOut {
                status += "（已超时降级）"
            }
            if autoTranslate && !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await runTranslation()
            }
        } catch {
            errorMessage = error.localizedDescription
            status = "识别失败"
        }
    }

    func mergeNewlines() {
        let lines = recognizedText.components(separatedBy: .newlines)
        var paragraphs: [String] = []
        var current = ""

        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                if !current.isEmpty {
                    paragraphs.append(current)
                    current = ""
                }
                continue
            }
            if isListItemStart(line) {
                if !current.isEmpty {
                    paragraphs.append(current)
                }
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
        if !current.isEmpty {
            paragraphs.append(current)
        }
        recognizedText = paragraphs.joined(separator: "\n\n")
        status = "已合并多余换行"
    }

    private func isListItemStart(_ line: String) -> Bool {
        let prefixes = ["•", "·", "●", "◦", "▪", "- ", "* "]
        if prefixes.contains(where: { line.hasPrefix($0) }) {
            return true
        }
        return line.range(of: #"^\d+[\.、\)]\s*"#, options: .regularExpression) != nil
    }

    func toggleTranslation() async {
        if isTranslationExpanded {
            isTranslationExpanded = false
            errorMessage = nil
        } else {
            isTranslationExpanded = true
            if translatedText.isEmpty || errorMessage != nil {
                await runTranslation()
            }
        }
    }

    func retranslate() async {
        isTranslationExpanded = true
        await runTranslation()
    }

    func switchToTranslation() async {
        isTranslationExpanded = true
        await runTranslation()
    }

    func switchBackToSource() {
        debouncedRetranslateTask?.cancel()
        debouncedRetranslateTask = nil
        isTranslationExpanded = false
        errorMessage = nil
        status = "可编辑原文后重新翻译"
    }

    func scheduleDebouncedRetranslate() {
        debouncedRetranslateTask?.cancel()
        debouncedRetranslateTask = nil
        guard isTranslationExpanded,
              !isOCRRunning,
              !recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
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
        guard !source.isEmpty else {
            errorMessage = "没有可翻译的文字"
            return
        }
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

    func prepareTranslationDownload() async {
        guard let source = downloadSource, let target = downloadTarget else { return }
        isTranslationRunning = true
        errorMessage = nil
        status = "正在调用系统界面准备语言包…"
        let coordinator = TranslationDownloadCoordinator()
        let prepared = await coordinator.prepare(source: source, target: target)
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

    func copySourceText() {
        copy(recognizedText, successStatus: "已复制识别原文", isTranslation: false)
    }

    func copyTranslatedText() {
        copy(translatedText, successStatus: "已复制译文", isTranslation: true)
    }

    func copyCurrentText() {
        if isTranslationExpanded {
            copyTranslatedText()
        } else {
            copySourceText()
        }
    }

    private func copy(_ text: String, successStatus: String, isTranslation: Bool) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            errorMessage = "系统剪贴板拒绝写入"
            return
        }
        status = successStatus
        if isTranslation {
            copiedTranslationFeedback = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.0))
                self?.copiedTranslationFeedback = false
            }
        } else {
            copiedSourceFeedback = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.0))
                self?.copiedSourceFeedback = false
            }
        }
    }
}

@MainActor
final class QuickOCRController {
    let store = QuickOCRStore()
    private var panel: QuickResultPanel?

    func present(
        image: CGImage,
        near anchorRect: NSRect,
        autoTranslate: Bool = false,
        preferSideAnchor: Bool = false
    ) {
        if panel == nil {
            let newPanel = QuickResultPanel(store: store)
            store.onExpansionChanged = { [weak newPanel] expanded in
                newPanel?.updateHeight(expanded: expanded, animated: true)
            }
            panel = newPanel
        }
        panel?.updateHeight(expanded: autoTranslate, animated: false)
        panel?.show(near: anchorRect, preferSideAnchor: preferSideAnchor)
        Task {
            await store.runOCR(on: image, autoTranslate: autoTranslate)
        }
    }

    func close() {
        panel?.close()
    }
}
