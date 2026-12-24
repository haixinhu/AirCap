import AppKit
import Combine
import CoreFoundationKit
import CoreGraphics
import CoreText
import Foundation
import os
import TranslationKit
import VisionIntelKit
@MainActor
public final class ImageIntelligenceStore: ObservableObject {
    public enum CopiedKind: Equatable { case fullSource, fullTranslation, translatedImage, block }

    @Published public var blocks: [TranslatedTextBlock] = []
    @Published public var recognizedText = ""
    @Published public var translatedText = ""
    @Published public var direction: TranslationDirection = .automatic
    @Published public var showingOriginal = false
    @Published public var isRunning = false
    @Published public var status = ""
    @Published public var errorMessage: String?
    @Published public var downloadSource: Locale.Language?
    @Published public var downloadTarget: Locale.Language?
    @Published public var lastCopiedKind: CopiedKind?

    internal private(set) var lastTranslatedImageFingerprint: CGImageContentFingerprint?
    private var lastTranslatedDirection: TranslationDirection?
    private var toastTask: Task<Void, Never>?
    private var activeTask: Task<Void, Never>?
    private var activeDownloadTask: Task<Void, Never>?
    private var latestProgressBlocks: [TranslatedTextBlock]?
    private var progressFlushTask: Task<Void, Never>?
    private var hasPublishedProgress = false
    private var runGeneration: UInt64 = 0
    private let downloadCoordinator: TranslationDownloadCoordinator
    internal var translationAfterDownloadHandler: (() async -> Void)?

    public init() {
        downloadCoordinator = TranslationDownloadCoordinator()
    }

    internal init(downloadCoordinator: TranslationDownloadCoordinator) {
        self.downloadCoordinator = downloadCoordinator
    }

    public func reset() {
        TranslationOverlayRenderer.clearLayoutCache()
        clearPendingProgress()
        runGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        toastTask?.cancel()
        blocks = []
        recognizedText = ""
        translatedText = ""
        showingOriginal = false
        isRunning = false
        status = ""
        errorMessage = nil
        downloadSource = nil
        downloadTarget = nil
        lastCopiedKind = nil
        lastTranslatedImageFingerprint = nil
        lastTranslatedDirection = nil
    }

    @discardableResult
    public func extractFullText(from image: CGImage) async -> String {
        let ocr = try? await OCRService.recognize(image: image)
        let ordered = ocr?.layout.orderedPlainText ?? ""
        let merged = ordered.isEmpty
            ? OCRTextFormatter.mergeNewlines((ocr?.lines ?? []).joined(separator: "\n"))
            : ordered
        recognizedText = merged
        return merged
    }

    internal func receiveStreamingProgress(_ snapshot: [TranslatedTextBlock], generation: UInt64) {
        guard runGeneration == generation, !Task.isCancelled else { return }
        if !hasPublishedProgress {
            blocks = snapshot
            hasPublishedProgress = true
            return
        }
        latestProgressBlocks = snapshot
        guard progressFlushTask == nil else { return }
        progressFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            self?.flushStreamingProgress(generation: generation)
        }
    }

    private func flushStreamingProgress(generation: UInt64) {
        guard runGeneration == generation, !Task.isCancelled else { return }
        if let latestProgressBlocks {
            blocks = latestProgressBlocks
        }
        latestProgressBlocks = nil
        progressFlushTask = nil
    }

    internal func finishStreamingProgress(_ finalBlocks: [TranslatedTextBlock]) {
        progressFlushTask?.cancel()
        progressFlushTask = nil
        latestProgressBlocks = nil
        if blocks != finalBlocks {
            blocks = finalBlocks
        }
        hasPublishedProgress = false
    }

    private func clearPendingProgress() {
        progressFlushTask?.cancel()
        progressFlushTask = nil
        latestProgressBlocks = nil
        hasPublishedProgress = false
        if blocks.contains(where: { $0.isPendingTranslation }) {
            blocks = []
            translatedText = ""
        }
    }

    public func translateImage(_ image: CGImage, force: Bool = false) async {
        let imageFingerprint = CGImageContentFingerprint.forSession(image)
        if !force, !blocks.isEmpty, blocks.allSatisfy({ !$0.isPendingTranslation }),
           lastTranslatedImageFingerprint == imageFingerprint, lastTranslatedDirection == direction {
            showingOriginal = false
            return
        }
        if !force, isRunning, lastTranslatedImageFingerprint == imageFingerprint, lastTranslatedDirection == direction { return }

        if lastTranslatedImageFingerprint != imageFingerprint {
            TranslationOverlayRenderer.clearLayoutCache()
        }
        activeTask?.cancel()
        progressFlushTask?.cancel()
        progressFlushTask = nil
        latestProgressBlocks = nil
        hasPublishedProgress = false
        runGeneration &+= 1
        let gen = runGeneration
        lastTranslatedImageFingerprint = imageFingerprint
        lastTranslatedDirection = direction
        isRunning = true
        errorMessage = nil
        downloadSource = nil
        downloadTarget = nil
        showingOriginal = false
        status = "正在识别并翻译图中文字…"

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.runGeneration == gen { self.isRunning = false } }
            do {
                let output = try await TranslationOverlayRenderer.translateImageBlocksStreaming(
                    image: image,
                    direction: self.direction,
                    onProgress: { snapshot in
                        await self.receiveStreamingProgress(snapshot, generation: gen)
                    }
                )
                guard self.runGeneration == gen else { return }
                if Task.isCancelled {
                    self.lastTranslatedImageFingerprint = nil
                    self.clearPendingProgress()
                    return
                }
                self.recognizedText = output.recognizedText
                if output.requiresDownload {
                    self.lastTranslatedImageFingerprint = nil
                    self.clearPendingProgress()
                    self.downloadSource = output.sourceLanguage
                    self.downloadTarget = output.targetLanguage
                    self.errorMessage = output.downloadStatus
                    self.status = "需要下载离线语言包"
                    return
                }
                guard !output.blocks.isEmpty else {
                    self.clearPendingProgress()
                    self.blocks = []
                    self.translatedText = ""
                    self.status = "图中未检测到可翻译的文字"
                    self.errorMessage = "图中未检测到可翻译的文字"
                    return
                }
                self.finishStreamingProgress(output.blocks)
                self.translatedText = output.translatedText
                self.status = "已完成原图离线翻译 · 共 \(output.blocks.count) 段"
            } catch {
                guard self.runGeneration == gen else { return }
                self.lastTranslatedImageFingerprint = nil
                self.clearPendingProgress()
                guard !(error is CancellationError), !Task.isCancelled else { return }
                if case TranslationServiceError.unavailable(_, let src, let dst) = error {
                    self.downloadSource = src
                    self.downloadTarget = dst
                }
                self.errorMessage = error.localizedDescription
                self.status = "翻译失败"
            }
        }
        activeTask = task
        await task.value
    }

    public func setDirection(_ newDirection: TranslationDirection, image: CGImage) async {
        direction = newDirection
        await translateImage(image, force: true)
    }

    public func prepareTranslationDownload(image: CGImage) async {
        if let activeDownloadTask {
            await activeDownloadTask.value
            return
        }
        guard let source = downloadSource, let target = downloadTarget else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeDownloadTask = nil }
            self.isRunning = true
            self.errorMessage = nil
            self.status = "正在调用系统界面准备语言包…"
            let prepared = await self.downloadCoordinator.prepare(source: source, target: target)
            self.isRunning = false
            guard prepared else {
                self.errorMessage = "语言包准备未完成，请重试或前往系统设置下载"
                self.status = "翻译未完成"
                return
            }
            self.downloadSource = nil
            self.downloadTarget = nil
            if let translationAfterDownloadHandler = self.translationAfterDownloadHandler {
                await translationAfterDownloadHandler()
            } else {
                await self.translateImage(image, force: true)
            }
        }
        activeDownloadTask = task
        await task.value
    }

    public func copyFullSourceText(from image: CGImage) async {
        let text = recognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? await extractFullText(from: image) : recognizedText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = "未识别到文字"
            return
        }
        copyToPasteboard(text, kind: .fullSource)
    }

    public func copyFullTranslatedText() { copyToPasteboard(translatedText, kind: .fullTranslation) }
    public func copyBlock(_ block: TranslatedTextBlock) { copyToPasteboard(block.translatedText, kind: .block) }
    public func markTranslatedImageCopied() { showCopiedFeedback(.translatedImage) }

    private func copyToPasteboard(_ text: String, kind: CopiedKind) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            errorMessage = "系统剪贴板拒绝写入"
            return
        }
        showCopiedFeedback(kind)
    }

    private func showCopiedFeedback(_ kind: CopiedKind) {
        lastCopiedKind = kind
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { self?.lastCopiedKind = nil }
        }
    }
}
