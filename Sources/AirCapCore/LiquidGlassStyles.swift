import OutputAndCloudKit
import SwiftUI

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
                Button {
                    selection = item.value
                    onSelect()
                } label: {
                    switch item.style {
                    case .dot(let diameter):
                        Circle()
                            .fill(selected ? Color.accentColor : Color.primary.opacity(0.75))
                            .frame(width: diameter, height: diameter)
                            .frame(width: 26, height: 26)
                            .background {
                                if selected {
                                    Circle().fill(Color.accentColor.opacity(0.18))
                                }
                            }
                            .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .help(item.help)
                .accessibilityLabel(item.help)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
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
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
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
                if !editing {
                    onUpdate(false)
                }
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
            FloatingToolbarButton(
                symbol: "minus",
                help: "减小编号",
                isDisabled: value <= range.lowerBound,
                width: 22,
                height: 22,
                iconSize: 10
            ) {
                onChange(max(range.lowerBound, value - 1))
            }
            Text("\(value)")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .frame(minWidth: 20, alignment: .center)
            FloatingToolbarButton(
                symbol: "plus",
                help: "增大编号",
                isDisabled: value >= range.upperBound,
                width: 22,
                height: 22,
                iconSize: 10
            ) {
                onChange(min(range.upperBound, value + 1))
            }
        }
        .contextMenu {
            Button("重置为 1") { onChange(range.lowerBound) }
        }
        .help("编号数值（右键可重置为 1）")
    }
}

struct StudioWorkbenchBackground: View {
    var body: some View {
        Color(nsColor: .windowBackgroundColor)
    }
}
