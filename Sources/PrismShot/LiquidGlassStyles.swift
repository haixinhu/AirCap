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
                    if let namespace, let id {
                        Capsule()
                            .fill((tint ?? Color.accentColor).opacity(0.92))
                            .matchedGeometryEffect(id: "liquid-glass-selection-\(id)", in: namespace)
                    } else {
                        Capsule()
                            .fill((tint ?? Color.accentColor).opacity(0.92))
                    }
                } else if isTintedActive {
                    Capsule()
                        .fill((tint ?? Color.accentColor).opacity(isHovering ? 0.22 : 0.15))
                } else if isHovering && !isDisabled {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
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
        .onHover { hovering in
            isHovering = hovering
        }
        .help(help)
    }

    private var foregroundColor: Color {
        if isDisabled {
            return Color.primary.opacity(0.28)
        }
        if isSelected {
            return .white
        }
        if isTintedActive {
            return tint ?? Color.accentColor
        }
        if let tint {
            return tint
        }
        return .primary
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

struct LiquidGlassStrokeSizePicker: View {
    @Binding var lineWidth: Double
    var onCommit: (Bool) -> Void

    private static let sizes: [(width: Double, dotDiameter: CGFloat, help: String)] = [
        (2.5, 6, "细线"),
        (5.0, 10, "中线"),
        (9.0, 15, "粗线")
    ]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Self.sizes, id: \.width) { item in
                let selected = abs(lineWidth - item.width) < 1.3
                Button {
                    lineWidth = item.width
                    onCommit(false)
                } label: {
                    ZStack {
                        Circle()
                            .fill(selected ? Color.accentColor.opacity(0.18) : Color.clear)
                            .frame(width: 24, height: 24)
                        Circle()
                            .fill(selected ? Color.accentColor : Color.primary.opacity(0.75))
                            .frame(width: item.dotDiameter, height: item.dotDiameter)
                    }
                }
                .buttonStyle(.plain)
                .help(item.help)
            }
        }
    }
}

struct LiquidGlassTextSizePicker: View {
    @Binding var textSize: Double
    var onCommit: () -> Void

    private static let sizes: [(value: Double, label: String, help: String)] = [
        (16, "16", "小号字 (16pt)"),
        (24, "24", "中号字 (24pt)"),
        (36, "36", "大号字 (36pt)")
    ]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.sizes, id: \.value) { item in
                let selected = abs(textSize - item.value) < 4
                Button {
                    textSize = item.value
                    onCommit()
                } label: {
                    Text(item.label)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(selected ? .white : .primary)
                        .frame(width: 28, height: 24)
                        .background(
                            Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.07))
                        )
                }
                .buttonStyle(.plain)
                .help(item.help)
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
                if isEnabled {
                    isEnabled = false
                    onToggle()
                }
            } label: {
                Text("A")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(!isEnabled ? .white : .primary)
                    .frame(width: 30, height: 24)
                    .background(
                        Capsule().fill(!isEnabled ? Color.accentColor : Color.clear)
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("纯文字（无底衬）")

            Button {
                if !isEnabled {
                    isEnabled = true
                    onToggle()
                }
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
                .background(
                    Capsule().fill(isEnabled ? Color.accentColor : Color.clear)
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("底衬背景（文字气泡）")
        }
        .padding(2)
        .background(
            Capsule().fill(Color.primary.opacity(0.07))
        )
    }
}

struct LiquidGlassCounterSizePicker: View {
    @Binding var diameter: Double
    var onCommit: () -> Void

    private static let sizes: [(value: Double, label: String, help: String)] = [
        (24, "小", "小号编号 (24pt)"),
        (32, "中", "中号编号 (32pt)"),
        (44, "大", "大号编号 (44pt)")
    ]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Self.sizes, id: \.value) { item in
                let selected = abs(diameter - item.value) < 5
                Button {
                    diameter = item.value
                    onCommit()
                } label: {
                    Text(item.label)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .white : .primary)
                        .frame(width: 26, height: 24)
                        .background(
                            Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.07))
                        )
                }
                .buttonStyle(.plain)
                .help(item.help)
            }
        }
    }
}

struct LiquidGlassBlurStrengthPicker: View {
    @Binding var intensity: Double
    var onUpdate: (Bool) -> Void
    @State private var isDraggingSlider = false

    private static let presets: [(value: Double, symbol: String, help: String)] = [
        (0.35, "circle.dotted", "轻度模糊"),
        (1.0, "drop.halffull", "标准模糊"),
        (2.0, "drop.fill", "强力模糊")
    ]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Self.presets, id: \.value) { item in
                let selected = abs(intensity - item.value) < 0.25
                Button {
                    isDraggingSlider = false
                    intensity = item.value
                    onUpdate(false)
                } label: {
                    Image(systemName: item.symbol)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .white : .primary)
                        .frame(width: 26, height: 24)
                        .background(
                            Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
                .help(item.help)
            }

            Slider(value: $intensity, in: 0.25...2.2) { editing in
                isDraggingSlider = editing
                onUpdate(editing)
            }
            .onChange(of: intensity) { _, _ in
                if isDraggingSlider {
                    onUpdate(true)
                }
            }
            .frame(width: 92)
            .help("精细调整模糊强度")
        }
    }
}

struct LiquidGlassSpotlightDimPicker: View {
    @Binding var dimOpacity: Double
    var onUpdate: (Bool) -> Void
    @State private var isDraggingSlider = false

    private static let presets: [(value: Double, label: String, help: String)] = [
        (0.30, "30%", "轻度压暗背景"),
        (0.55, "55%", "标准聚焦暗度"),
        (0.80, "80%", "深度聚焦暗度")
    ]

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sun.min")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            ForEach(Self.presets, id: \.value) { item in
                let selected = abs(dimOpacity - item.value) < 0.08
                Button {
                    isDraggingSlider = false
                    dimOpacity = item.value
                    onUpdate(false)
                } label: {
                    Text(item.label)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(selected ? .white : .primary)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
                .help(item.help)
            }

            Slider(value: $dimOpacity, in: 0.15...0.85) { editing in
                isDraggingSlider = editing
                onUpdate(editing)
            }
            .onChange(of: dimOpacity) { _, _ in
                if isDraggingSlider {
                    onUpdate(true)
                }
            }
            .frame(width: 90)
            .help("拖动精细调节聚光灯背景暗度")

            Text("\(Int((dimOpacity * 100).rounded()))%")
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }
}

struct LiquidGlassMagnifierPicker: View {
    @Binding var magnification: Double
    var onUpdate: (Bool) -> Void
    @State private var isDraggingSlider = false

    private static let presets: [(value: Double, label: String)] = [
        (1.5, "1.5×"),
        (2.0, "2×"),
        (3.0, "3×")
    ]

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus.magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            ForEach(Self.presets, id: \.value) { item in
                let selected = abs(magnification - item.value) < 0.18
                Button {
                    isDraggingSlider = false
                    magnification = item.value
                    onUpdate(false)
                } label: {
                    Text(item.label)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium).monospacedDigit())
                        .foregroundStyle(selected ? .white : .primary)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            Capsule().fill(selected ? Color.accentColor : Color.primary.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
                .help("放大 \(item.label)")
            }

            Slider(value: $magnification, in: 1.5...4.0) { editing in
                isDraggingSlider = editing
                onUpdate(editing)
            }
            .onChange(of: magnification) { _, _ in
                if isDraggingSlider {
                    onUpdate(true)
                }
            }
            .frame(width: 86)
            .help("拖动精细调节放大倍率")

            Text(String(format: "%.1f×", magnification))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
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
