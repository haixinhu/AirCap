import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import Combine
import CoreFoundationKit
import CoreImage
import Foundation
import OutputAndCloudKit
import QuartzCore
import SwiftUI
import VisionIntelKit
import VisionKit

@MainActor
final class LoupeCardModel: ObservableObject {
    @Published var patchImage: CGImage?
    @Published var swatchColor: Color = .black
    @Published var label: String = "#000000"
    @Published var showHint: Bool = true
}

final class PassthroughLoupeHost: NSHostingView<LoupeGlassCardView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct LoupeGlassCardView: View {
    @ObservedObject var model: LoupeCardModel

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                if let cg = model.patchImage {
                    Image(decorative: cg, scale: 1.0)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 110, height: 110)
                } else {
                    Color.black.opacity(0.2)
                        .frame(width: 110, height: 110)
                }

                // Optical-precision crosshair reticle aligned to 11x11 sampled pixels (10pt per pixel)
                Canvas { context, _ in
                    let left: CGFloat = 0, right: CGFloat = 110
                    let top: CGFloat = 0, bottom: CGFloat = 110
                    let midX: CGFloat = 55, midY: CGFloat = 55
                    let boxMin: CGFloat = 50, boxMax: CGFloat = 60

                    let segments: [(CGPoint, CGPoint)] = [
                        (CGPoint(x: left, y: midY), CGPoint(x: boxMin, y: midY)),
                        (CGPoint(x: right, y: midY), CGPoint(x: boxMax, y: midY)),
                        (CGPoint(x: midX, y: top), CGPoint(x: midX, y: boxMin)),
                        (CGPoint(x: midX, y: bottom), CGPoint(x: midX, y: boxMax))
                    ]
                    for (start, end) in segments {
                        var path = Path()
                        path.move(to: start)
                        path.addLine(to: end)
                        let darkGrad = GraphicsContext.Shading.linearGradient(
                            Gradient(colors: [.black.opacity(0.06), .black.opacity(0.20)]),
                            startPoint: start,
                            endPoint: end
                        )
                        let lightGrad = GraphicsContext.Shading.linearGradient(
                            Gradient(colors: [.white.opacity(0.06), .white.opacity(0.85)]),
                            startPoint: start,
                            endPoint: end
                        )
                        context.stroke(path, with: darkGrad, lineWidth: 1.5)
                        context.stroke(path, with: lightGrad, lineWidth: 0.5)
                    }

                    let box = Path(CGRect(x: boxMin, y: boxMin, width: 10, height: 10))
                    context.stroke(box, with: .color(.black.opacity(0.55)), lineWidth: 1.5)
                    context.stroke(box, with: .color(.white.opacity(0.95)), lineWidth: 1.0)
                }
                .frame(width: 110, height: 110)
            }
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )

            VStack(spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.swatchColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.24), lineWidth: 0.75))
                    Text(model.label)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                if model.showHint {
                    Text("C 复制 · Tab 切换")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(8)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(4)
    }
}

@MainActor
final class SizeBadgeModel: ObservableObject {
    @Published var label: String = ""
}

final class PassthroughLayerView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class InlineAnnotationOverlayView: NSView {
    private let drawBlock: () -> Void
    init(drawBlock: @escaping () -> Void) {
        self.drawBlock = drawBlock
        super.init(frame: .zero)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { drawBlock() }
}

final class PassthroughSizeBadgeHost: NSHostingView<SelectionSizeBadgeGlassView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct SelectionSizeBadgeGlassView: View {
    @ObservedObject var model: SizeBadgeModel

    var body: some View {
        Text(model.label)
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .glassEffect(.regular, in: .capsule)
            .padding(4)
    }
}

final class PassthroughDelayedBadgeHost: NSHostingView<DelayedModeBadgeView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct DelayedModeBadgeView: View {
    let seconds: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "timer")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text("\(seconds)s · 空格全屏")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
    }
}

@MainActor
final class QuickTranslatePillModel: ObservableObject {
    enum Phase: Equatable {
        case translating
        case ready
    }

    enum CopiedTarget: Equatable {
        case text
        case image
    }

    @Published var phase: Phase = .translating
    @Published var copiedTarget: CopiedTarget? = nil
}

struct QuickTranslateStatusPillView: View {
    @ObservedObject var model: QuickTranslatePillModel
    let onCopyText: () -> Void
    let onCopyImage: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 6) {
                switch model.phase {
                case .translating:
                    ProgressView()
                        .controlSize(.small)
                    Text("翻译中…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)

                case .ready:
                    Button(action: onCopyText) {
                        Image(systemName: model.copiedTarget == .text ? "checkmark" : "doc.text")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(model.copiedTarget == .text ? Color.green : Color.primary)
                            .frame(width: 30, height: 26)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("复制译文 (⌘C)")

                    Divider()
                        .frame(height: 14)

                    Button(action: onCopyImage) {
                        Image(systemName: model.copiedTarget == .image ? "checkmark" : "photo")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(model.copiedTarget == .image ? Color.green : Color.primary)
                            .frame(width: 30, height: 26)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("复制图片 (⇧⌘C)")
                }
            }
            .padding(.horizontal, model.phase == .translating ? 12 : 8)
            .padding(.vertical, model.phase == .translating ? 6 : 4)
            .glassEffect(.regular, in: .capsule)
        }
        .padding(4)
        .fixedSize()
        .animation(.easeInOut(duration: 0.14), value: model.phase)
        .animation(.easeInOut(duration: 0.14), value: model.copiedTarget)
    }
}
