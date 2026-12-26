import AppKit
import CaptureKitEngine
import CoreFoundationKit
import Foundation
import IntelligenceOverlayKit
import OutputAndCloudKit
import SwiftUI

@MainActor
final class QuickTranslateOverlayController {
    var onFinish: ((QuickTranslateOutcome) -> Void)?
    var onCopyText: ((String) -> Void)?
    var onCopyImage: ((CGImage, Double) async throws -> Void)?
    var onCopyError: ((String) -> Void)?

    private(set) var isActive = false
    private(set) var result: QuickTranslateOverlayResult?
    private var captured: CapturedImage?
    private let pillModel = QuickTranslatePillModel()
    private var pillHost: NSHostingView<QuickTranslateStatusPillView>?
    private var copyFeedbackTask: Task<Void, Never>?
    private var copyImageTask: Task<Void, Never>?
    private var isCopyingImage = false
    private var sessionContext = CaptureSessionContext()

    var hasBlocksToDisplay: Bool {
        guard let result else { return false }
        return !result.blocks.isEmpty
    }

    isolated deinit {
        tearDown()
    }

    func begin(captured: CapturedImage, rect: NSRect, in hostView: NSView) {
        sessionContext.purge()
        sessionContext = CaptureSessionContext()
        isActive = true
        self.captured = captured
        result = nil
        pillModel.copiedTarget = nil
        pillModel.phase = .translating
        layoutPill(for: rect, in: hostView)
    }

    func applyResult(_ result: QuickTranslateOverlayResult, selection: NSRect?, in hostView: NSView) {
        self.result = result
        pillModel.copiedTarget = nil
        pillModel.phase = .ready
        if let selection {
            layoutPill(for: selection, in: hostView)
        }
    }

    func drawOverlay(in selection: NSRect) {
        guard isActive, let result, !result.blocks.isEmpty else { return }
        SessionCacheScope.withSession(sessionContext) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: selection).addClip()
            TranslationOverlayRenderer.draw(blocks: result.blocks, in: selection, hoveredID: nil)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    func handleMouseDown(localPoint: NSPoint, selection: NSRect?) {
        guard isActive else { return }
        if let pillFrame = pillHost?.frame, pillFrame.contains(localPoint) {
            return
        }
        if let selection, !selection.contains(localPoint) {
            onFinish?(.dismissed)
        }
    }

    func handleRightMouseDown() {
        onFinish?(.dismissed)
    }

    func handleKeyDown(event: NSEvent) -> Bool {
        guard isActive, pillModel.phase == .ready else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command),
           let chars = event.charactersIgnoringModifiers?.lowercased(),
           chars == "c" {
            if mods.contains(.shift) {
                if !isCopyingImage {
                    triggerCopyImage()
                }
            } else {
                triggerCopyText()
            }
            return true
        }
        return false
    }

    func tearDown() {
        isActive = false
        captured = nil
        result = nil
        sessionContext.purge()
        copyFeedbackTask?.cancel()
        copyFeedbackTask = nil
        copyImageTask?.cancel()
        copyImageTask = nil
        isCopyingImage = false
        pillHost?.removeFromSuperview()
        pillHost = nil
    }

    private func scheduleCopiedReset(target: QuickTranslatePillModel.CopiedTarget) {
        pillModel.copiedTarget = target
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            if self.pillModel.copiedTarget == target {
                self.pillModel.copiedTarget = nil
            }
        }
    }

    private func triggerCopyText() {
        guard let text = result?.translatedText, !text.isEmpty else { return }
        if let onCopyText {
            onCopyText(text)
        } else {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        scheduleCopiedReset(target: .text)
    }

    private func triggerCopyImage() {
        guard !isCopyingImage,
              let captured,
              let result,
              !result.blocks.isEmpty else { return }
        isCopyingImage = true
        let composited: CGImage
        do {
            composited = try SessionCacheScope.withSession(sessionContext) {
                try TranslationOverlayRenderer.renderCompositeImage(
                    base: captured.sdrImage,
                    blocks: result.blocks,
                    imageInset: 0,
                    scale: captured.scale
                )
            }
        } catch {
            isCopyingImage = false
            onCopyError?(error.localizedDescription)
            return
        }
        copyImageTask?.cancel()
        copyImageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isCopyingImage = false }
            do {
                if let onCopyImage = self.onCopyImage {
                    try await onCopyImage(composited, captured.scale)
                } else {
                    let payload = try await ImageOutputService.encodePasteboardPayload(image: composited, scale: captured.scale)
                    try ImageOutputService.writeToPasteboard(payload: payload)
                }
                guard !Task.isCancelled else { return }
                self.scheduleCopiedReset(target: .image)
            } catch is CancellationError {
                return
            } catch {
                self.onCopyError?(error.localizedDescription)
            }
        }
    }

    private func layoutPill(for rect: NSRect, in hostView: NSView) {
        let host: NSHostingView<QuickTranslateStatusPillView>
        if let existing = pillHost {
            host = existing
        } else {
            let view = QuickTranslateStatusPillView(
                model: pillModel,
                onCopyText: { [weak self] in self?.triggerCopyText() },
                onCopyImage: { [weak self] in self?.triggerCopyImage() }
            )
            let created = NSHostingView(rootView: view)
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            hostView.addSubview(created)
            pillHost = created
            host = created
        }
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let w = max(76, fit.width)
        let h = max(34, fit.height)
        let x = max(12, min(hostView.bounds.width - w - 12, rect.midX - w / 2))
        var y = rect.minY - h - 10
        if y < 12 {
            y = rect.maxY + 10
            if y + h > hostView.bounds.height - 12 {
                y = max(12, rect.minY + 12)
            }
        }
        host.frame = NSRect(x: x, y: y, width: w, height: h)
        host.isHidden = false
    }
}
