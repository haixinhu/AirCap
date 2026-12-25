import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
private final class TranslationInspectorModel {
    var block: TranslatedTextBlock?
    var maxHeight: CGFloat = 480
}

@MainActor
public final class TranslationInspectorPanelController {
    private let model = TranslationInspectorModel()
    private var panel: NSPanel?
    private var hosting: NSHostingView<TranslationInspectorCardView>?
    private var currentBlockID: UUID?

    public init() {}

    public var isPresented: Bool { panel?.isVisible == true && currentBlockID != nil }

    public static func inspectorOrigin(
        cardSize: NSSize,
        anchorScreenRect: NSRect,
        avoidScreenRect: NSRect = .zero,
        visibleFrame: NSRect,
        pointerScreenPoint: NSPoint? = nil
    ) -> NSPoint {
        let margin: CGFloat = 8
        let gap: CGFloat = 6
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - cardSize.width - margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - cardSize.height - margin)

        let anchorX = pointerScreenPoint?.x ?? anchorScreenRect.midX
        let centeredX = max(minX, min(maxX, anchorX - cardSize.width / 2))
        let centeredY = max(minY, min(maxY, anchorScreenRect.midY - cardSize.height / 2))
        var candidates: [NSPoint] = []
        let aboveY = anchorScreenRect.maxY + gap
        if aboveY + cardSize.height <= visibleFrame.maxY - margin {
            candidates.append(NSPoint(x: centeredX, y: aboveY))
        }
        let aboveAvoidY = avoidScreenRect.maxY + gap
        if !avoidScreenRect.isEmpty, aboveAvoidY + cardSize.height <= visibleFrame.maxY - margin {
            candidates.append(NSPoint(x: centeredX, y: aboveAvoidY))
        }
        let belowY = anchorScreenRect.minY - cardSize.height - gap
        if belowY >= visibleFrame.minY + margin {
            candidates.append(NSPoint(x: centeredX, y: belowY))
        }
        let belowAvoidY = avoidScreenRect.minY - cardSize.height - gap
        if !avoidScreenRect.isEmpty, belowAvoidY >= visibleFrame.minY + margin {
            candidates.append(NSPoint(x: centeredX, y: belowAvoidY))
        }
        let rightX = anchorScreenRect.maxX + gap
        if rightX + cardSize.width <= visibleFrame.maxX - margin {
            candidates.append(NSPoint(x: rightX, y: centeredY))
        }
        let rightAvoidX = avoidScreenRect.maxX + gap
        if !avoidScreenRect.isEmpty, rightAvoidX + cardSize.width <= visibleFrame.maxX - margin {
            candidates.append(NSPoint(x: rightAvoidX, y: centeredY))
        }
        let leftX = anchorScreenRect.minX - cardSize.width - gap
        if leftX >= visibleFrame.minX + margin {
            candidates.append(NSPoint(x: leftX, y: centeredY))
        }
        let leftAvoidX = avoidScreenRect.minX - cardSize.width - gap
        if !avoidScreenRect.isEmpty, leftAvoidX >= visibleFrame.minX + margin {
            candidates.append(NSPoint(x: leftAvoidX, y: centeredY))
        }
        candidates.append(NSPoint(x: centeredX, y: centeredY))

        func overlapArea(at origin: NSPoint) -> CGFloat {
            let overlap = NSRect(origin: origin, size: cardSize).intersection(avoidScreenRect)
            return overlap.isNull ? 0 : overlap.width * overlap.height
        }
        return candidates.first(where: { overlapArea(at: $0) == 0 })
            ?? candidates.min(by: { overlapArea(at: $0) < overlapArea(at: $1) })
            ?? NSPoint(x: centeredX, y: centeredY)
    }

    public func update(
        block: TranslatedTextBlock?,
        anchorScreenRect: NSRect,
        avoidScreenRect: NSRect,
        pointerScreenPoint: NSPoint? = nil,
        level: NSWindow.Level = .floating
    ) {
        guard let block else {
            hide()
            return
        }

        let panel = ensurePanel()
        panel.level = level

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchorScreenRect) }) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let maxHeight = max(240, visibleFrame.height * 0.65)

        if currentBlockID != block.id || model.block != block {
            currentBlockID = block.id
            model.block = block
        }
        if model.maxHeight != maxHeight {
            model.maxHeight = maxHeight
        }

        hosting?.layoutSubtreeIfNeeded()
        let fit = hosting?.fittingSize ?? NSSize(width: 280, height: 120)
        let cardSize = NSSize(
            width: max(220, min(360, fit.width)),
            height: min(maxHeight, max(64, fit.height))
        )

        let origin = Self.inspectorOrigin(
            cardSize: cardSize,
            anchorScreenRect: anchorScreenRect,
            avoidScreenRect: avoidScreenRect,
            visibleFrame: visibleFrame,
            pointerScreenPoint: pointerScreenPoint
        )
        panel.setFrame(NSRect(origin: origin, size: cardSize), display: true)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    public func hide() {
        currentBlockID = nil
        model.block = nil
        panel?.orderOut(nil)
    }

    public func close() {
        currentBlockID = nil
        model.block = nil
        panel?.close()
        panel = nil
        hosting = nil
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let card = TranslationInspectorCardView(model: model)
        let host = NSHostingView(rootView: card)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        let win = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.ignoresMouseEvents = true
        win.contentView = host
        self.hosting = host
        self.panel = win
        return win
    }
}

private struct TranslationInspectorCardView: View {
    let model: TranslationInspectorModel

    var body: some View {
        if let block = model.block {
            let trimmedSource = block.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedTrans = block.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
            let showSource = !trimmedSource.isEmpty && trimmedSource != trimmedTrans

            VStack(alignment: .leading, spacing: 8) {
                Text(block.translatedText)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.disabled)

                if showSource {
                    Divider()
                        .opacity(0.6)

                    HStack(alignment: .top, spacing: 7) {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(Color.secondary.opacity(0.45))
                            .frame(width: 2)
                            .padding(.vertical, 2)

                        Text(block.sourceText)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 4) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9.5, weight: .medium))
                    Text("单击复制译文")
                        .font(.system(size: 10.5, weight: .regular))
                }
                .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minWidth: 220, maxWidth: 344, alignment: .leading)
            .frame(maxHeight: model.maxHeight, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.96), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
            .padding(6)
        }
    }
}
