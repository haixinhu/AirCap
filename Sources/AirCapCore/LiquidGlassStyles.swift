import OutputAndCloudKit
import SwiftUI
import VisionIntelKit

typealias LiquidGlassIconButton = GlassIconButton

struct LiquidGlassDivider: View {
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 20).padding(.horizontal, 3)
    }
}

struct LiquidGlassOptionPreset {
    enum LabelStyle { case dot(CGFloat) }
    let value: Double
    let style: LabelStyle
    let help: String
}

struct LiquidGlassOptionStrip: View {
    @Binding var selection: Double
    let presets: [LiquidGlassOptionPreset]
    let tolerance: Double
    var onSelect: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(presets.indices, id: \.self) { index in
                let item = presets[index]
                let selected = abs(selection - item.value) < tolerance
                LiquidGlassOptionDotButton(item: item, selected: selected) {
                    selection = item.value
                    onSelect()
                }
            }
        }
    }
}

private struct LiquidGlassOptionDotButton: View {
    let item: LiquidGlassOptionPreset
    let selected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            switch item.style {
            case .dot(let diameter):
                ZStack {
                    Circle()
                        .fill(selected ? Color.accentColor.opacity(0.18) : (isHovering ? Color.primary.opacity(0.08) : .clear))
                    Circle()
                        .fill(selected ? Color.accentColor : Color.primary.opacity(0.75))
                        .frame(width: diameter, height: diameter)
                }
                .frame(width: 26, height: 26)
                .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(item.help)
    }
}

struct LiquidGlassCompactSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let symbol: String
    var sliderWidth: CGFloat = 112
    let help: String
    let readoutText: String
    var onUpdate: (Bool) -> Void

    @State private var isDraggingSlider = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { value },
                    set: { newValue in
                        value = newValue
                        onUpdate(true)
                    }
                ),
                in: range
            ) { editing in
                isDraggingSlider = editing
                if !editing { onUpdate(false) }
            }
            .controlSize(.small)
            .frame(width: sliderWidth)
            Text(readoutText)
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
        .help(help)
    }
}

struct LiquidGlassCounterStepper: View {
    @Binding var value: Int
    var range: ClosedRange<Int> = 1...99
    var onChange: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            GlassIconButton(symbol: "minus", help: "减小编号", isDisabled: value <= range.lowerBound, size: 22, height: 22, iconSize: 10) {
                onChange(max(range.lowerBound, value - 1))
            }
            Text("\(value)")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .frame(minWidth: 20, alignment: .center)
            GlassIconButton(symbol: "plus", help: "增大编号", isDisabled: value >= range.upperBound, size: 22, height: 22, iconSize: 10) {
                onChange(min(range.upperBound, value + 1))
            }
        }
        .contextMenu {
            Button("重置为 1") { onChange(range.lowerBound) }
        }
        .help("编号数值（右键可重置为 1）")
    }
}

struct BarcodeBannerPill: View {
    let result: BarcodeResult
    let onCopy: () -> Void
    var onOpen: (() -> Void)?
    var onClose: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "qrcode.viewfinder").font(.system(size: 13.5, weight: .medium)).foregroundStyle(Color.accentColor)
            Text(BarcodeLinkPolicy.displaySummary(for: result.payload)).font(.callout).lineLimit(1)
            Button("复制", action: onCopy).buttonStyle(.glass).controlSize(.small)
            if let onOpen {
                Button("打开", action: onOpen).buttonStyle(.glassProminent).controlSize(.small)
            }
            if let onClose {
                GlassIconButton(symbol: "xmark", help: "关闭", size: 22, height: 22, iconSize: 10, action: onClose)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
    }
}

struct StudioWorkbenchBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        colorScheme == .dark ? Color(red: 0.110, green: 0.110, blue: 0.118) : Color(red: 0.961, green: 0.961, blue: 0.969)
    }
}
