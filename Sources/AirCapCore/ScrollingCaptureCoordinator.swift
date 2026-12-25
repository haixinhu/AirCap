import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import CoreFoundationKit
import Foundation
import ImageProcessingKit
import IntelligenceOverlayKit
import SwiftUI

public enum ScrollingCaptureOutcome: Sendable {
    case copy(CapturedImage)
    case save(CapturedImage)
    case edit(CapturedImage)
    case streamedSave(tempFileURL: URL, width: Int, height: Int, scale: Double)
    case streamedCopy(pngData: Data, width: Int, height: Int, scale: Double)
}

public struct ScrollingCaptureTarget: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let localCGRect: ScreenRect
    public let screenRect: NSRect
    public let scale: Double

    public init(displayID: CGDirectDisplayID, localCGRect: ScreenRect, screenRect: NSRect, scale: Double) {
        self.displayID = displayID
        self.localCGRect = localCGRect
        self.screenRect = screenRect
        self.scale = scale
    }
}

public enum ScrollingCapturePhase: Sendable, Equatable {
    case idle
    case preparing
    case capturing
    case inCapturedRange
    case recovering
    case pausedTooFast
    case pausedRollback
    case lowTexture
    case heightLimitReached
    case finalizing
}

@MainActor
final class ScrollingHUDModel: ObservableObject {
    @Published var phase: ScrollingCapturePhase = .idle
    @Published var initialHeight: Int = 0
    @Published var totalHeight: Int = 0
    @Published var pixelWidth: Int = 0
    @Published var confidence: Double = 1.0
    @Published var stripCount: Int = 0
    @Published var spilledToDisk: Bool = false
    @Published var hasExtendedContent: Bool = false
    @Published var thumbnail: NSImage?
    @Published var previewIsCroppedTop: Bool = false
    @Published var previewIsCroppedBottom: Bool = false
    @Published var statusHint: String = "正在准备捕捉…"

    var canComplete: Bool {
        phase != .finalizing && totalHeight > 0
    }

    var confidencePercent: Int {
        Int((min(1.0, max(0.0, confidence)) * 100.0).rounded())
    }

    var isWarning: Bool {
        phase == .pausedTooFast || phase == .pausedRollback || phase == .heightLimitReached
    }

    var statusBadgeText: String {
        switch phase {
        case .idle, .preparing: "准备中"
        case .capturing: "拼接中"
        case .inCapturedRange: "已覆盖"
        case .recovering: "对齐中"
        case .lowTexture: "纯色区"
        case .pausedTooFast: "请放慢"
        case .pausedRollback: "已回滚"
        case .heightLimitReached: "已达上限"
        case .finalizing: "合成中"
        }
    }

    var statusBadgeColor: Color {
        switch phase {
        case .idle, .preparing, .lowTexture: .secondary
        case .capturing: .green
        case .inCapturedRange: .blue
        case .recovering: .teal
        case .pausedTooFast, .pausedRollback, .heightLimitReached: .orange
        case .finalizing: .accentColor
        }
    }

    func applyProgress(_ progress: ScrollingStitchProgress, thumbnailImage: CGImage?, isCroppedTop: Bool = false, isCroppedBottom: Bool = false) {
        if initialHeight == 0 && progress.totalHeight > 0 {
            initialHeight = progress.totalHeight
        }
        totalHeight = progress.totalHeight
        pixelWidth = progress.width
        confidence = progress.confidence
        stripCount = progress.stripCount
        spilledToDisk = progress.spilledToDisk

        switch progress.status {
        case .appended, .prepended:
            hasExtendedContent = true
        default:
            if progress.stripCount > 1 || (initialHeight > 0 && progress.totalHeight > initialHeight) {
                hasExtendedContent = true
            }
        }

        if let thumbnailImage {
            thumbnail = NSImage(
                cgImage: thumbnailImage,
                size: NSSize(width: thumbnailImage.width, height: thumbnailImage.height)
            )
            previewIsCroppedTop = isCroppedTop
            previewIsCroppedBottom = isCroppedBottom
        }

        switch progress.status {
        case .inCapturedRange:
            phase = .inCapturedRange
            statusHint = "正在查看已截取区域"
        case .recovering:
            phase = .recovering
            statusHint = "正在对齐画面…"
        case .tooFast:
            phase = .pausedTooFast
            statusHint = "滚动太快已断开，请稍微回滚后缓慢滚动"
        case .rolledBack:
            phase = .pausedRollback
            statusHint = "检测到回滚，请继续向下滚动"
        case .lowTexture:
            phase = .lowTexture
            statusHint = "纯色区域较多，继续滚动"
        case .heightLimitReached:
            phase = .heightLimitReached
            statusHint = "已达最大高度，请点击复制"
        case .initialized, .appended, .prepended, .stationary:
            if !progress.isPaused {
                phase = .capturing
                statusHint = "向下滚动页面以延展内容"
            }
        }
    }
}

internal struct ScrollingCaptureHUDView: View {
    @ObservedObject var model: ScrollingHUDModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onCancel: () -> Void
    let onEdit: () -> Void
    let onSave: () -> Void
    let onFinish: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(alignment: .center, spacing: 8) {
                previewContent
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    )
                    .overlay(alignment: .top) {
                        if model.isWarning {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(model.statusBadgeText)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Color.orange.opacity(0.92), in: Capsule())
                            .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                            .padding(.top, 6)
                            .help(model.statusHint)
                            .transition(.opacity)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(statusDotColor)
                                .frame(width: 6, height: 6)
                            Text(model.totalHeight > 0 ? "\(model.totalHeight) px" : model.statusBadgeText)
                                .font(.system(size: 10.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.66), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
                        .padding(6)
                        .help(model.totalHeight > 0
                            ? "\(model.pixelWidth) × \(model.totalHeight) px · \(model.statusBadgeText)"
                            : model.statusHint)
                    }
                    .padding(6)
                    .frame(width: 168)
                    .glassEffect(.clear, in: .rect(cornerRadius: 15))
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.26), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                    .animation(reduceMotion ? .easeInOut(duration: 0.16) : .easeOut(duration: 0.18), value: model.isWarning)

                HStack(spacing: 8) {
                    FloatingToolbar(spacing: 4, horizontalPadding: 10, verticalPadding: 4, shape: .capsule, glass: .clear) {
                        FloatingToolbarButton(
                            symbol: "xmark",
                            help: "取消 (Esc)",
                            isDisabled: model.phase == .finalizing,
                            width: 28,
                            height: 28,
                            iconSize: 12.5,
                            action: onCancel
                        )
                        FloatingToolbarDivider(height: 16, horizontalPadding: 2)
                        FloatingToolbarButton(
                            symbol: "slider.horizontal.3",
                            help: "在编辑器中打开",
                            isDisabled: !model.canComplete,
                            width: 28,
                            height: 28,
                            iconSize: 12.5,
                            action: onEdit
                        )
                        FloatingToolbarButton(
                            symbol: "square.and.arrow.down",
                            help: "保存图片",
                            isDisabled: !model.canComplete,
                            width: 28,
                            height: 28,
                            iconSize: 13,
                            action: onSave
                        )
                    }
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.26), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                    if model.canComplete {
                        Button(action: onFinish) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13.5, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.accentColor, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("完成并复制")
                        .accessibilityLabel("完成并复制")
                        .glassEffect(.clear.interactive(), in: .capsule)
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.16), radius: 6, y: 2)
                    } else {
                        FloatingToolbarButton(
                            symbol: "checkmark",
                            help: "完成并复制",
                            isDisabled: true,
                            width: 36,
                            height: 36,
                            iconSize: 13.5,
                            iconWeight: .bold,
                            action: onFinish
                        )
                        .glassEffect(.clear, in: .capsule)
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                    }
                }
            }
        }
        .padding(10)
    }

    private var statusDotColor: Color {
        switch model.phase {
        case .idle, .preparing, .lowTexture: .white.opacity(0.78)
        case .capturing: Color(red: 0.24, green: 0.86, blue: 0.44)
        case .inCapturedRange: .cyan
        case .recovering: .mint
        case .pausedTooFast, .pausedRollback, .heightLimitReached: .orange
        case .finalizing: .cyan
        }
    }

    @ViewBuilder
    private var previewContent: some View {
        if let thumbnail = model.thumbnail {
            let baseImage = Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 156)
                .frame(maxHeight: 320, alignment: model.previewIsCroppedBottom ? .top : .bottom)
            if model.previewIsCroppedTop {
                baseImage.mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.14),
                            .init(color: .black, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            } else if model.previewIsCroppedBottom {
                baseImage.mask(
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: .black, location: 0.86),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            } else {
                baseImage
            }
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.06))
                .frame(width: 156, height: 108)
                .overlay {
                    ProgressView()
                        .controlSize(.small)
                }
        }
    }
}

private final class ScrollingBorderView: NSView {
    var isWarning = false {
        didSet {
            if oldValue != isWarning { needsDisplay = true }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: 2, dy: 2)
        guard insetRect.width > 2, insetRect.height > 2 else { return }
        let path = NSBezierPath(roundedRect: insetRect, xRadius: 6, yRadius: 6)
        (isWarning ? NSColor.systemOrange : NSColor.controlAccentColor).withAlphaComponent(0.92).setStroke()
        path.lineWidth = 2.5
        path.stroke()
    }
}

private final class ScrollingBorderOverlayPanel: NSPanel {
    let borderView = ScrollingBorderView()

    init(selectionScreenRect: NSRect) {
        let frame = selectionScreenRect.insetBy(dx: -4, dy: -4)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        contentView = borderView
    }
}

internal final class ScrollingFloatingHUDPanel: NSPanel {
    init(contentRect: NSRect, rootView: ScrollingCaptureHUDView) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        let host = NSHostingView(rootView: rootView)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = host
    }
}

@MainActor
public final class ScrollingCaptureCoordinator {
    private let streamEngine: any ScrollingFrameStreamControlling
    private let showsOverlayUI: Bool
    private var stitcher: ScrollingStitcher?
    private var consumerTask: Task<Void, Never>?
    private var continuation: CheckedContinuation<ScrollingCaptureOutcome, Error>?
    private var borderPanel: ScrollingBorderOverlayPanel?
    private var hudPanel: ScrollingFloatingHUDPanel?
    private var hudModel: ScrollingHUDModel?
    private var activeTarget: ScrollingCaptureTarget?
    private var activeHotKeyManager: HotKeyManager?
    private var fallbackLocalEscapeMonitor: Any?
    private var fallbackGlobalEscapeMonitor: Any?
    private var startClock: ContinuousClock.Instant?
    private var sessionID: UInt64 = 0

    public init() {
        self.streamEngine = ScrollingFrameStreamEngine()
        self.showsOverlayUI = true
    }

    internal init(streamEngine: any ScrollingFrameStreamControlling, showsOverlayUI: Bool = true) {
        self.streamEngine = streamEngine
        self.showsOverlayUI = showsOverlayUI
    }

    isolated deinit {
        teardownUIAndState(cancelStitcher: true)
    }

    static func hudFrame(forSelection selection: NSRect, hudSize: NSSize, inVisibleFrame visibleFrame: NSRect) -> NSRect {
        let gap: CGFloat = 14
        var x = selection.maxX + gap
        if x + hudSize.width > visibleFrame.maxX - 8 {
            x = selection.minX - hudSize.width - gap
        }
        x = max(visibleFrame.minX + 8, min(visibleFrame.maxX - hudSize.width - 8, x))
        let proposedY = selection.maxY - hudSize.height
        let y = max(visibleFrame.minY + 8, min(visibleFrame.maxY - hudSize.height - 8, proposedY))
        return NSRect(x: x, y: y, width: hudSize.width, height: hudSize.height)
    }

    func capture(target: ScrollingCaptureTarget, hotKeyManager: HotKeyManager) async throws -> ScrollingCaptureOutcome {
        guard continuation == nil else {
            throw CaptureError.sessionAlreadyActive
        }

        activeTarget = target
        activeHotKeyManager = hotKeyManager
        startClock = .now
        sessionID &+= 1
        let currentSessionID = sessionID

        let model = ScrollingHUDModel()
        model.phase = .preparing
        model.statusHint = "正在准备捕捉…"
        hudModel = model

        if showsOverlayUI {
            let border = ScrollingBorderOverlayPanel(selectionScreenRect: target.screenRect)
            borderPanel = border
            border.orderFrontRegardless()

            let hudView = ScrollingCaptureHUDView(
                model: model,
                onCancel: { [weak self] in self?.cancel() },
                onEdit: { [weak self] in self?.edit() },
                onSave: { [weak self] in self?.save() },
                onFinish: { [weak self] in self?.finish() }
            )
            let screenVisible = (NSScreen.screens.first(where: { $0.frame.intersects(target.screenRect) }) ?? NSScreen.main)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            let initialSize = NSSize(width: 188, height: 184)
            let initialFrame = Self.hudFrame(forSelection: target.screenRect, hudSize: initialSize, inVisibleFrame: screenVisible)
            let panel = ScrollingFloatingHUDPanel(contentRect: initialFrame, rootView: hudView)
            hudPanel = panel
            panel.orderFrontRegardless()

            let regStatus = hotKeyManager.register(action: .cancelScrolling, keyCode: UInt32(kVK_Escape), modifiers: 0) { [weak self] in
                self?.cancel()
            }
            if regStatus != noErr {
                fallbackLocalEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    if event.keyCode == UInt16(kVK_Escape) {
                        self?.cancel()
                        return nil
                    }
                    return event
                }
                fallbackGlobalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard event.keyCode == UInt16(kVK_Escape) else { return }
                    Task { @MainActor [weak self] in
                        self?.cancel()
                    }
                }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                self.continuation = cont
                Task { @MainActor [weak self] in
                    await self?.startStreamAndStitcher(target: target, model: model, expectedSessionID: currentSessionID)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    private func startStreamAndStitcher(target: ScrollingCaptureTarget, model: ScrollingHUDModel, expectedSessionID: UInt64) async {
        do {
            let streamConfig = ScrollingStreamConfig(
                displayID: target.displayID,
                sourceRect: target.localCGRect,
                fps: 60,
                queueDepth: 8,
                ringCapacity: 5,
                deliveryMode: .zeroCopyPixelBuffer
            )
            let startInfo = try await streamEngine.start(config: streamConfig)
            guard self.sessionID == expectedSessionID, self.continuation != nil else {
                await self.streamEngine.stop(discardBuffered: true)
                return
            }
            let stitch = ScrollingStitcher(config: ScrollingStitchConfig(
                scale: startInfo.scale,
                spillThresholdPixels: 4096,
                recoveryGraceFrames: 4,
                minCommitStridePixels: 48
            ))
            self.stitcher = stitch
            stitch.onError = { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.failAndCleanup(error: error)
                }
            }

            model.pixelWidth = startInfo.pixelWidth

            streamEngine.onStreamStopped = { [weak self] error in
                guard error != nil else { return }
                Task { @MainActor [weak self] in
                    self?.cancel()
                }
            }

            consumerTask = Task.detached(priority: .userInitiated) { [weak self] in
                enum FrameStep {
                    case finished
                    case invalid
                    case stitched(ScrollingStitchProgress)
                }

                var lastThumbTime = ContinuousClock.now - .seconds(1)
                var thumbDirty = false
                var activeFocusEdge: PreviewFocusEdge = .bottom
                var lastDispatchedHeight = -1
                var lastDispatchedPaused = false
                var lastDispatchedTag = ""
                while !Task.isCancelled {
                    let step: FrameStep = await {
                        await stitch.waitForMemoryCapacity()
                        guard let active = await startInfo.ring.nextAdaptiveFrameWithBackpressure(
                            maxSkip: 1,
                            minimumBuffered: 5
                        ) else { return .finished }
                        let hadDrop = active.droppedBeforeFrame > 0
                        defer { active.frame.pooledBuffer?.release() }
                        do {
                            let progress = try active.frame.withBGRABytes { base, bpr in
                                try stitch.appendBGRA(
                                    base,
                                    width: active.frame.width,
                                    height: active.frame.height,
                                    bytesPerRow: bpr,
                                    hadBackpressureDrop: hadDrop
                                )
                            }
                            return .stitched(progress)
                        } catch let error as StripStagingError where error.isFatalStorageError {
                            Task { @MainActor [weak self] in
                                self?.failAndCleanup(error: error)
                            }
                            return .finished
                        } catch {
                            return .invalid
                        }
                    }()
                    let progress: ScrollingStitchProgress
                    switch step {
                    case .finished:
                        return
                    case .invalid:
                        continue
                    case .stitched(let p):
                        progress = p
                    }
                    let statusTag: String = switch progress.status {
                    case .initialized: "init"
                    case .appended: "appended"
                    case .prepended: "prepended"
                    case .inCapturedRange: "inRange"
                    case .stationary: "stationary"
                    case .recovering: "recovering"
                    case .rolledBack: "rolledBack"
                    case .tooFast: "tooFast"
                    case .lowTexture: "lowTexture"
                    case .heightLimitReached: "limit"
                    }
                    let now = ContinuousClock.now
                    let shouldRefreshThumb: Bool
                    switch progress.status {
                    case .initialized:
                        thumbDirty = true
                        shouldRefreshThumb = true
                    case .appended:
                        activeFocusEdge = .bottom
                        thumbDirty = true
                        shouldRefreshThumb = lastThumbTime.duration(to: now) >= .milliseconds(160)
                    case .prepended:
                        activeFocusEdge = .top
                        thumbDirty = true
                        shouldRefreshThumb = lastThumbTime.duration(to: now) >= .milliseconds(160)
                    case .stationary, .inCapturedRange, .heightLimitReached:
                        shouldRefreshThumb = thumbDirty && lastThumbTime.duration(to: now) >= .milliseconds(120)
                    default:
                        shouldRefreshThumb = false
                    }
                    if shouldRefreshThumb {
                        lastThumbTime = now
                        thumbDirty = false
                    }
                    let preview = shouldRefreshThumb ? stitch.previewTailImage(maxWidth: 380, maxHeight: 640, focusEdge: activeFocusEdge) : nil
                    let shouldDispatchUI = preview != nil
                        || progress.totalHeight != lastDispatchedHeight
                        || statusTag != lastDispatchedTag
                        || progress.isPaused != lastDispatchedPaused
                    if shouldDispatchUI {
                        lastDispatchedHeight = progress.totalHeight
                        lastDispatchedTag = statusTag
                        lastDispatchedPaused = progress.isPaused
                        Task { @MainActor [weak self] in
                            self?.applyUIUpdate(
                                progress: progress,
                                thumbnail: preview?.image,
                                isCroppedTop: preview?.isCroppedTop ?? false,
                                isCroppedBottom: preview?.isCroppedBottom ?? false
                            )
                        }
                    }
                }
            }
        } catch {
            failAndCleanup(error: error)
        }
    }

    private func applyUIUpdate(progress: ScrollingStitchProgress, thumbnail: CGImage?, isCroppedTop: Bool, isCroppedBottom: Bool) {
        guard hudModel?.phase != .finalizing else { return }
        let prevPhase = hudModel?.phase
        hudModel?.applyProgress(progress, thumbnailImage: thumbnail, isCroppedTop: isCroppedTop, isCroppedBottom: isCroppedBottom)
        borderPanel?.borderView.isWarning = hudModel?.isWarning ?? false
        if prevPhase != .heightLimitReached, hudModel?.phase == .heightLimitReached {
            HapticFeedback.levelChange()
        }
        if thumbnail != nil {
            repositionHUDIfNeeded()
        }
    }

    private func repositionHUDIfNeeded() {
        guard let hudPanel, let target = activeTarget, let hosting = hudPanel.contentView else { return }
        hosting.layoutSubtreeIfNeeded()
        let fitSize = hosting.fittingSize
        guard fitSize.width > 10, fitSize.height > 10 else { return }
        let visible = (NSScreen.screens.first(where: { $0.frame.intersects(target.screenRect) }) ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = Self.hudFrame(forSelection: target.screenRect, hudSize: fitSize, inVisibleFrame: visible)
        if abs(hudPanel.frame.height - frame.height) > 2 || abs(hudPanel.frame.origin.y - frame.origin.y) > 2 {
            hudPanel.setFrame(frame, display: true)
        }
    }

    private enum CompletionMode {
        case copy
        case save
        case edit
    }

    func finish() {
        complete(mode: .copy)
    }

    func save() {
        complete(mode: .save)
    }

    func edit() {
        complete(mode: .edit)
    }

    private func complete(mode: CompletionMode) {
        guard let stitcher, hudModel?.phase != .finalizing else { return }
        hudModel?.phase = .finalizing
        hudModel?.statusHint = "正在合成长截图…"

        let consumer = consumerTask
        consumerTask = nil
        let target = activeTarget
        let startedAt = startClock

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.streamEngine.stop(discardBuffered: false)
            await consumer?.value
            do {
                let useStreamingExport = stitcher.currentTotalHeight > ScrollingStitcher.legacyMaxOutputHeightPixels
                    && (mode == .save || mode == .copy)
                if useStreamingExport {
                    let exportScale = target?.scale ?? 2.0
                    switch mode {
                    case .copy:
                        let streamed = try await Task.detached(priority: .userInitiated) {
                            try stitcher.finalizeStreamingPNGData(scale: exportScale)
                        }.value
                        let cont = self.continuation
                        self.continuation = nil
                        self.teardownUIAndState(cancelStitcher: false)
                        cont?.resume(returning: .streamedCopy(pngData: streamed.data, width: streamed.width, height: streamed.height, scale: exportScale))
                    case .save:
                        let tempURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent("aircap-stream-\(UUID().uuidString).png")
                        do {
                            let streamed = try await Task.detached(priority: .userInitiated) {
                                try stitcher.finalizeStreamingPNG(to: tempURL, scale: exportScale)
                            }.value
                            let cont = self.continuation
                            self.continuation = nil
                            self.teardownUIAndState(cancelStitcher: false)
                            if let cont {
                                cont.resume(returning: .streamedSave(tempFileURL: tempURL, width: streamed.width, height: streamed.height, scale: exportScale))
                            } else {
                                try? FileManager.default.removeItem(at: tempURL)
                            }
                        } catch {
                            try? FileManager.default.removeItem(at: tempURL)
                            throw error
                        }
                    case .edit:
                        break
                    }
                    return
                }
                let finalImage = try await Task.detached(priority: .userInitiated) {
                    try stitcher.finalize()
                }.value
                let elapsed = startedAt?.duration(to: .now)
                let result = CapturedImage(
                    image: finalImage,
                    scale: target?.scale ?? 2.0,
                    displayID: target?.displayID,
                    sourceName: "滚动长截图",
                    elapsed: elapsed
                )
                let cont = self.continuation
                self.continuation = nil
                self.teardownUIAndState(cancelStitcher: false)
                switch mode {
                case .copy:
                    cont?.resume(returning: .copy(result))
                case .save:
                    cont?.resume(returning: .save(result))
                case .edit:
                    cont?.resume(returning: .edit(result))
                }
            } catch {
                self.failAndCleanup(error: error)
            }
        }
    }

    func cancel() {
        guard continuation != nil, hudModel?.phase != .finalizing else { return }
        failAndCleanup(error: CaptureError.cancelled)
    }

    private func failAndCleanup(error: Error) {
        let cont = continuation
        continuation = nil
        Task { [streamEngine] in
            await streamEngine.stop(discardBuffered: true)
        }
        teardownUIAndState(cancelStitcher: true)
        cont?.resume(throwing: error)
    }

    private func teardownUIAndState(cancelStitcher: Bool) {
        activeHotKeyManager?.unregister(action: .cancelScrolling)
        activeHotKeyManager = nil
        if let fallbackLocalEscapeMonitor {
            NSEvent.removeMonitor(fallbackLocalEscapeMonitor)
            self.fallbackLocalEscapeMonitor = nil
        }
        if let fallbackGlobalEscapeMonitor {
            NSEvent.removeMonitor(fallbackGlobalEscapeMonitor)
            self.fallbackGlobalEscapeMonitor = nil
        }
        consumerTask?.cancel()
        consumerTask = nil
        if cancelStitcher {
            stitcher?.cancel()
        }
        stitcher = nil
        streamEngine.onStreamStopped = nil
        hudModel?.thumbnail = nil
        borderPanel?.contentView = nil
        borderPanel?.close()
        borderPanel = nil
        hudPanel?.contentView = nil
        hudPanel?.close()
        hudPanel = nil
        hudModel = nil
        activeTarget = nil
        startClock = nil
    }
}
