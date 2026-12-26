import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import Carbon.HIToolbox
import Combine
import CoreFoundationKit
import CoreImage
import Foundation
import IntelligenceOverlayKit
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onCopyText: () -> Void
    let onCopyImage: () -> Void

    private var motion: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.24, bounce: 0.18)
    }

    private var contentTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94))
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            FloatingToolbar(
                spacing: 4,
                horizontalPadding: model.phase == .translating ? 14 : 10,
                verticalPadding: model.phase == .translating ? 7 : 5,
                shape: .capsule
            ) {
                switch model.phase {
                case .translating:
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("翻译中…")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .transition(contentTransition)

                case .ready:
                    HStack(spacing: 4) {
                        let copiedText = model.copiedTarget == .text
                        FloatingToolbarButton(
                            symbol: copiedText ? "checkmark.circle.fill" : "doc.on.doc",
                            title: copiedText ? "已复制" : "译文",
                            help: "复制译文 (⌘C)",
                            tint: copiedText ? .green : nil,
                            height: 28,
                            horizontalPadding: 10,
                            iconSize: 12.5,
                            fontSize: 12.5,
                            action: onCopyText
                        )
                        FloatingToolbarDivider(height: 18, horizontalPadding: 2)
                        let copiedImage = model.copiedTarget == .image
                        FloatingToolbarButton(
                            symbol: copiedImage ? "checkmark.circle.fill" : "photo",
                            title: copiedImage ? "已复制" : "译图",
                            help: "复制译图 (⇧⌘C)",
                            tint: copiedImage ? .green : nil,
                            height: 28,
                            horizontalPadding: 10,
                            iconSize: 12.5,
                            fontSize: 12.5,
                            action: onCopyImage
                        )
                    }
                    .transition(contentTransition)
                }
            }
        }
        .padding(4)
        .fixedSize()
        .animation(motion, value: model.phase)
        .animation(motion, value: model.copiedTarget)
    }
}

@MainActor
final class CaptureOverlayHUDController {
    private let loupeModel = LoupeCardModel()
    private var loupeHost: PassthroughLoupeHost?
    private let sizeBadgeModel = SizeBadgeModel()
    private var sizeBadgeHost: PassthroughSizeBadgeHost?
    private var delayedHintHost: PassthroughDelayedBadgeHost?
    private var lastSizeBadgeLabel = ""
    private var cachedSizeBadgeSize: NSSize = .zero

    func hideLoupe() {
        loupeHost?.isHidden = true
    }

    func updateLoupe(
        in hostView: NSView,
        cursorPoint: NSPoint?,
        selection: NSRect?,
        snapshot: DisplaySnapshot?,
        snapshotImage: CGImage,
        snapshotScale: Double,
        snapshotCGFrame: ScreenRect,
        useRGBFormat: Bool,
        shouldShow: Bool,
        sampledColor: SampledPixelColor?
    ) {
        guard shouldShow,
              let point = cursorPoint,
              hostView.window?.frame.contains(NSEvent.mouseLocation) == true else {
            loupeHost?.isHidden = true
            return
        }
        let sampled = sampledColor ?? SampledPixelColor(red: 0, green: 0, blue: 0)
        let isDragging = selection != nil
        let label = selection.map { "\(Int(($0.width * snapshotScale).rounded())) × \(Int(($0.height * snapshotScale).rounded())) px" }
            ?? (useRGBFormat ? sampled.rgbString : sampled.hexString)
        let px = Int((point.x * snapshotScale).rounded(.down))
        let py = Int(((snapshotCGFrame.height - point.y) * snapshotScale).rounded(.down))
        var patchImage: CGImage?
        let loupeSource = snapshot?.sdrImage ?? snapshotImage
        if let loupe = SelectionRectGeometry.loupeSample(
            pixelX: px,
            pixelY: py,
            imageWidth: loupeSource.width,
            imageHeight: loupeSource.height,
            radius: 5
        ) {
            patchImage = loupeSource.cropping(to: CGRect(x: loupe.cropX, y: loupe.cropY, width: loupe.sampleWidth, height: loupe.sampleHeight))
        }

        loupeModel.patchImage = patchImage
        loupeModel.swatchColor = Color(
            .sRGB,
            red: Double(sampled.red) / 255,
            green: Double(sampled.green) / 255,
            blue: Double(sampled.blue) / 255,
            opacity: 1
        )
        loupeModel.label = label
        loupeModel.showHint = !isDragging

        let host: PassthroughLoupeHost
        if let existing = loupeHost {
            host = existing
        } else {
            let created = PassthroughLoupeHost(rootView: LoupeGlassCardView(model: loupeModel))
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            hostView.addSubview(created)
            loupeHost = created
            host = created
        }
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let cardW = max(132, fit.width), cardH = max(140, fit.height)
        var ox = point.x + 18, oy = point.y - cardH - 18
        if ox + cardW > hostView.bounds.width - 8 { ox = point.x - cardW - 18 }
        if oy < 8 { oy = point.y + 18 }
        host.frame = NSRect(x: ox, y: oy, width: cardW, height: cardH)
        host.isHidden = false
    }

    func updateSizeBadge(in hostView: NSView, rect: NSRect?, snapshotScale: Double, visible: Bool) {
        guard visible, let rect else {
            sizeBadgeHost?.isHidden = true
            return
        }
        let nextLabel = "\(Int((rect.width * snapshotScale).rounded())) × \(Int((rect.height * snapshotScale).rounded())) px"
        let host: PassthroughSizeBadgeHost
        if let existing = sizeBadgeHost {
            host = existing
        } else {
            let created = PassthroughSizeBadgeHost(rootView: SelectionSizeBadgeGlassView(model: sizeBadgeModel))
            created.wantsLayer = true
            created.layer?.backgroundColor = NSColor.clear.cgColor
            hostView.addSubview(created)
            sizeBadgeHost = created
            host = created
        }
        if nextLabel != lastSizeBadgeLabel || cachedSizeBadgeSize == .zero {
            lastSizeBadgeLabel = nextLabel
            sizeBadgeModel.label = nextLabel
            host.layoutSubtreeIfNeeded()
            let fit = host.fittingSize
            cachedSizeBadgeSize = NSSize(width: max(72, fit.width), height: max(24, fit.height))
        }
        let bw = cachedSizeBadgeSize.width, bh = cachedSizeBadgeSize.height
        var y = rect.maxY + 6
        if y + bh > hostView.bounds.height - 6 { y = max(6, rect.maxY - bh - 6) }
        let x = max(6, min(hostView.bounds.width - bw - 6, rect.minX))
        host.frame = NSRect(x: x, y: y, width: bw, height: bh)
        host.isHidden = false
    }

    func showDelayedModeHint(in hostView: NSView, seconds: Int) {
        delayedHintHost?.removeFromSuperview()
        let host = PassthroughDelayedBadgeHost(rootView: DelayedModeBadgeView(seconds: seconds))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        hostView.addSubview(host)
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let w = max(130, fit.width)
        let h = max(28, fit.height)
        let x = max(12, (hostView.bounds.width - w) / 2)
        let y = max(12, hostView.bounds.height - h - 48)
        host.frame = NSRect(x: x, y: y, width: w, height: h)
        delayedHintHost = host
    }

    func tearDownInline() {
        sizeBadgeHost?.removeFromSuperview()
        sizeBadgeHost = nil
        lastSizeBadgeLabel = ""
        cachedSizeBadgeSize = .zero
    }

    func tearDownAll() {
        tearDownInline()
        loupeModel.patchImage = nil
        loupeHost?.removeFromSuperview()
        loupeHost = nil
        delayedHintHost?.removeFromSuperview()
        delayedHintHost = nil
    }
}
