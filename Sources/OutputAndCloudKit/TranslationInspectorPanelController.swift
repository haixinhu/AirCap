import AppKit
import SwiftUI

@MainActor
private final class TranslationInspectorModel: ObservableObject {
    @Published var block: TranslatedTextBlock?
}

@MainActor
public final class TranslationInspectorPanelController {
    private let model = TranslationInspectorModel()
    private var panel: NSPanel?
    private var hosting: NSHostingView<TranslationInspectorCardView>?
    private var currentBlockID: UUID?

    public init() {}

    public static func inspectorOrigin(
        cardSize: NSSize,
        anchorScreenRect: NSRect,
        avoidScreenRect: NSRect,
        visibleFrame: NSRect
    ) -> NSPoint {
        let margin: CGFloat = 8
        let gap: CGFloat = 12
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - cardSize.width - margin)
        let minY = visibleFrame.minY + margin
        let maxY = max(minY, visibleFrame.maxY - cardSize.height - margin)

        // 1. Right of avoidScreenRect
        let rightX = avoidScreenRect.maxX + gap
        if rightX + cardSize.width <= visibleFrame.maxX - margin {
            let y = max(minY, min(maxY, anchorScreenRect.midY - cardSize.height / 2))
            return NSPoint(x: rightX, y: y)
        }

        // 2. Left of avoidScreenRect
        let leftX = avoidScreenRect.minX - cardSize.width - gap
        if leftX >= visibleFrame.minX + margin {
            let y = max(minY, min(maxY, anchorScreenRect.midY - cardSize.height / 2))
            return NSPoint(x: leftX, y: y)
        }

        // 3. Above avoidScreenRect
        let aboveY = avoidScreenRect.maxY + gap
        if aboveY + cardSize.height <= visibleFrame.maxY - margin {
            let x = max(minX, min(maxX, anchorScreenRect.midX - cardSize.width / 2))
            return NSPoint(x: x, y: aboveY)
        }

        // 4. Below avoidScreenRect
        let belowY = avoidScreenRect.minY - cardSize.height - gap
        if belowY >= visibleFrame.minY + margin {
            let x = max(minX, min(maxX, anchorScreenRect.midX - cardSize.width / 2))
            return NSPoint(x: x, y: belowY)
        }

        // 5. Fallback when avoidScreenRect fills the screen: anchor above or below the hovered paragraph
        let x = max(minX, min(maxX, anchorScreenRect.midX - cardSize.width / 2))
        let anchorAboveY = anchorScreenRect.maxY + 10
        if anchorAboveY + cardSize.height <= visibleFrame.maxY - margin {
            return NSPoint(x: x, y: anchorAboveY)
        }
        let anchorBelowY = anchorScreenRect.minY - cardSize.height - 10
        if anchorBelowY >= visibleFrame.minY + margin {
            return NSPoint(x: x, y: anchorBelowY)
        }
        return NSPoint(x: x, y: max(minY, min(maxY, anchorScreenRect.maxY + 10)))
    }

    public func update(
        block: TranslatedTextBlock?,
        anchorScreenRect: NSRect,
        avoidScreenRect: NSRect,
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

        hosting?.rootView = TranslationInspectorCardView(model: model, maxHeight: maxHeight)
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
            visibleFrame: visibleFrame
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
        let card = TranslationInspectorCardView(model: model, maxHeight: 480)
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
    @ObservedObject var model: TranslationInspectorModel
    let maxHeight: CGFloat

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
            .frame(maxHeight: maxHeight, alignment: .topLeading)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
            .padding(6)
        }
    }
}
