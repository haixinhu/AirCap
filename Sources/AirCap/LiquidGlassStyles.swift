import SwiftUI

struct LiquidGlassIconButton: View {
    let symbol: String
    let help: String
    var isSelected: Bool = false
    var isTintedActive: Bool = false
    var isDisabled: Bool = false
    var tint: Color? = nil
    var size: CGFloat = 34
    var height: CGFloat = 32
    var iconSize: CGFloat = 15.5
    var namespace: Namespace.ID? = nil
    var id: String? = nil
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if isSelected {
                    let fill = (tint ?? Color.accentColor).opacity(0.92)
                    if let namespace, let id {
                        Capsule()
                            .fill(fill)
                            .matchedGeometryEffect(id: "liquid-glass-selection-\(id)", in: namespace)
                    } else {
                        Capsule().fill(fill)
                    }
                } else if isTintedActive {
                    Capsule().fill((tint ?? Color.accentColor).opacity(isHovering ? 0.22 : 0.15))
                } else if isHovering && !isDisabled {
                    Capsule().fill(Color.primary.opacity(0.08))
                }

                Image(systemName: symbol)
                    .font(.system(size: iconSize, weight: (isSelected || isTintedActive) ? .semibold : .medium))
                    .foregroundStyle(foregroundColor)
            }
            .frame(width: size, height: height)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovering = $0 }
        .help(help)
    }

    private var foregroundColor: Color {
        if isDisabled { return Color.primary.opacity(0.28) }
        if isSelected { return .white }
        if isTintedActive { return tint ?? Color.accentColor }
        return tint ?? .primary
    }
}

struct LiquidGlassDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(width: 1, height: 20)
            .padding(.horizontal, 3)
    }
}

struct LiquidGlassOptionPreset {
    enum LabelStyle {
        case text(String, width: CGFloat? = nil)
        case symbol(String)
        case dot(CGFloat)
    }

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
                    labelView(for: item.style, selected: selected)
                }
                .buttonStyle(.plain)
                .help(item.help)
            }
        }
    }

    @ViewBuilder
    private func labelView(for style: LiquidGlassOptionPreset.LabelStyle, selected: Bool) -> some View {
        switch style {
        case .text(let title, let width):
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .medium).monospacedDigit())
                .foregroundStyle(selected ? .white : .primary)
                .padding(.horizontal, width == nil ? 8 : 0)
                .frame(width: width, height: 24)
                .background(Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.07)))
        case .symbol(let symbol):
            Image(systemName: symbol)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? .white : .primary)
                .frame(width: 26, height: 24)
                .background(Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.08)))
        case .dot(let diameter):
            ZStack {
                Circle()
                    .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear)
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(selected ? Color.accentColor : Color.primary.opacity(0.75))
                    .frame(width: diameter, height: diameter)
            }
        }
    }
}

struct LiquidGlassSliderOptionBar: View {
    @Binding var value: Double
    let presets: [LiquidGlassOptionPreset]
    let tolerance: Double
    let range: ClosedRange<Double>
    var leadingSymbol: String? = nil
    var sliderWidth: CGFloat = 90
    var sliderHelp: String
    var readoutText: String? = nil
    var onUpdate: (Bool) -> Void

    @State private var isDraggingSlider = false

    var body: some View {
        HStack(spacing: 8) {
            if let leadingSymbol {
                Image(systemName: leadingSymbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            LiquidGlassOptionStrip(selection: $value, presets: presets, tolerance: tolerance) {
                isDraggingSlider = false
                onUpdate(false)
            }

            Slider(value: $value, in: range) { editing in
                isDraggingSlider = editing
                onUpdate(editing)
            }
            .onChange(of: value) { _, _ in
                if isDraggingSlider { onUpdate(true) }
            }
            .frame(width: sliderWidth)
            .help(sliderHelp)

            if let readoutText {
                Text(readoutText)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }
        }
    }
}

struct LiquidGlassTextBackgroundToggle: View {
    @Binding var isEnabled: Bool
    var onToggle: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button {
                if isEnabled { isEnabled = false; onToggle() }
            } label: {
                Text("A")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(!isEnabled ? .white : .primary)
                    .frame(width: 30, height: 24)
                    .background(Capsule().fill(!isEnabled ? Color.accentColor : Color.clear))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("纯文字（无底衬）")

            Button {
                if !isEnabled { isEnabled = true; onToggle() }
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(isEnabled ? Color.white : Color.primary.opacity(0.82))
                        .frame(width: 17, height: 17)
                    Text("A")
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .foregroundStyle(isEnabled ? Color.accentColor : Color(nsColor: .windowBackgroundColor))
                }
                .frame(width: 30, height: 24)
                .background(Capsule().fill(isEnabled ? Color.accentColor : Color.clear))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("底衬背景（文字气泡）")
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
    }
}

struct StudioWorkbenchBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        (isDark
            ? Color(red: 0.110, green: 0.110, blue: 0.118)
            : Color(red: 0.961, green: 0.961, blue: 0.969))
    }
}
