import AppKit
import CoreFoundationKit
import SwiftUI

public enum IPhoneColorGridPalette {
    public static let columnCount = 12
    public static let rowCount = 10

    public static let rows: [[Color]] = {
        let grayRow: [Color] = (0..<columnCount).map { col in
            let v = 1.0 - Double(col) / Double(columnCount - 1)
            return Color(.sRGB, red: v, green: v, blue: v, opacity: 1.0)
        }

        let hueColumns: [Double] = [
            0.55, 0.62, 0.72, 0.80, 0.90, 0.99,
            0.05, 0.10, 0.15, 0.22, 0.34, 0.47
        ]

        let shadeRows: [[Color]] = (0..<(rowCount - 1)).map { rowIdx in
            let t = Double(rowIdx) / Double(rowCount - 2)
            let saturation: Double
            let brightness: Double
            if t < 0.45 {
                let k = t / 0.45
                saturation = 0.25 + k * 0.72
                brightness = 0.98 - k * 0.04
            } else {
                let k = (t - 0.45) / 0.55
                saturation = 0.97 - k * 0.08
                brightness = 0.94 - k * 0.62
            }
            return hueColumns.map { hue in
                Color(hue: hue, saturation: saturation, brightness: brightness)
            }
        }

        return [grayRow] + shadeRows
    }()
}

struct IPhoneStyleColorPickerView: View {
    enum Mode: String, CaseIterable {
        case grid = "网格"
        case spectrum = "光谱"
    }

    @Binding var selectedColor: Color
    var minBrightness: Double = 0.0
    var maxBrightness: Double = 1.0
    var onHexFocusChange: ((Bool) -> Void)? = nil
    var onUpdate: (_ isEditing: Bool) -> Void

    @State private var mode: Mode = .grid
    @State private var hue = 0.0
    @State private var saturation = 0.85
    @State private var brightness = 0.92
    @State private var hexText = "#F04438"
    @State private var initialized = false
    @State private var isDraggingControl = false
    @FocusState private var isHexFieldFocused: Bool

    private let panelWidth: CGFloat = 204
    private let spectrumHeight: CGFloat = 136

    var body: some View {
        VStack(spacing: 10) {
            modeSwitcher

            if mode == .grid {
                gridPaletteView
            } else {
                spectrumPaletteView
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(currentColor)
                    .frame(width: 18, height: 18)
                    .overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 0.8))
                    .accessibilityHidden(true)

                TextField("#RRGGBB", text: $hexText)
                    .accessibilityLabel("十六进制颜色值")
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .focused($isHexFieldFocused)
                    .frame(width: 82)
                    .onSubmit { commitHexInput(normalize: true) }
                    .onChange(of: hexText) { _, val in
                        guard isHexFieldFocused else { return }
                        let stripped = val.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
                        if stripped.count == 6, SampledPixelColor.parseHex(stripped) != nil {
                            commitHexInput(normalize: false)
                        }
                    }
                    .onChange(of: isHexFieldFocused) { _, focused in
                        onHexFocusChange?(focused)
                        if !focused {
                            commitHexInput(normalize: true)
                        }
                    }

                Spacer(minLength: 4)

                Button {
                    sampleColorFromScreen()
                } label: {
                    Image(systemName: "eyedropper")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("屏幕取色")
                .accessibilityLabel("屏幕取色")
            }
            .frame(width: panelWidth)
        }
        .onAppear {
            if !initialized {
                syncFromSelected()
                hexText = hexString
                initialized = true
            }
        }
        .onDisappear {
            onHexFocusChange?(false)
        }
        .onChange(of: selectedColor) { _, _ in
            guard initialized, !isDraggingControl, !isHexFieldFocused else { return }
            syncFromSelected()
            hexText = hexString
        }
    }

    private var modeSwitcher: some View {
        HStack(spacing: 4) {
            ForEach(Mode.allCases, id: \.self) { item in
                let isSelected = (mode == item)
                Button {
                    mode = item
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.12))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(width: panelWidth)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var gridPaletteView: some View {
        VStack(spacing: 0) {
            ForEach(0..<IPhoneColorGridPalette.rows.count, id: \.self) { rowIdx in
                HStack(spacing: 0) {
                    ForEach(0..<IPhoneColorGridPalette.rows[rowIdx].count, id: \.self) { colIdx in
                        let swatch = IPhoneColorGridPalette.rows[rowIdx][colIdx]
                        let isSelected = isColorClose(swatch, selectedColor)
                        Button {
                            selectGridColor(swatch)
                        } label: {
                            Rectangle()
                                .fill(swatch)
                                .frame(width: panelWidth / CGFloat(IPhoneColorGridPalette.columnCount), height: 15)
                                .overlay {
                                    if isSelected {
                                        RoundedRectangle(cornerRadius: 2)
                                            .strokeBorder(Color.white, lineWidth: 1.8)
                                            .shadow(color: .black.opacity(0.45), radius: 1)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("网格色块 \(rowIdx + 1) 行 \(colIdx + 1) 列")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
        }
        .frame(width: panelWidth)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
    }

    private var spectrumPaletteView: some View {
        VStack(spacing: 10) {
            ZStack {
                LinearGradient(
                    colors: [.white, Color(hue: hue, saturation: 1, brightness: 1)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                LinearGradient(
                    colors: [.clear, .black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                Circle()
                    .fill(currentColor)
                    .frame(width: 16, height: 16)
                    .overlay(Circle().stroke(Color.white, lineWidth: 2.2))
                    .shadow(color: .black.opacity(0.32), radius: 2.5, y: 1)
                    .position(spectrumThumbPosition)
            }
            .frame(width: panelWidth, height: spectrumHeight)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        isDraggingControl = true
                        isHexFieldFocused = false
                        updateSaturationBrightness(at: v.location)
                        applyColor(isEditing: true)
                    }
                    .onEnded { v in
                        updateSaturationBrightness(at: v.location)
                        applyColor(isEditing: false)
                        isDraggingControl = false
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("饱和度与明度面板")
            .accessibilityValue("饱和度 \(Int(saturation * 100))%，明度 \(Int(brightness * 100))%")
            .accessibilityAdjustableAction { direction in
                adjustBrightness(by: direction == .increment ? 0.05 : -0.05)
            }

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: stride(from: 0.0, through: 1.0, by: 1.0 / 6.0).map {
                                Color(hue: $0, saturation: 1, brightness: 1)
                            },
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: panelWidth, height: 14)
                    .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.75))

                Circle()
                    .fill(Color(hue: hue, saturation: 1, brightness: 1))
                    .frame(width: 16, height: 16)
                    .overlay(Circle().stroke(Color.white, lineWidth: 2.0))
                    .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                    .offset(x: hueThumbOffset)
            }
            .frame(width: panelWidth, height: 18)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        isDraggingControl = true
                        isHexFieldFocused = false
                        updateHue(at: v.location.x)
                        applyColor(isEditing: true)
                    }
                    .onEnded { v in
                        updateHue(at: v.location.x)
                        applyColor(isEditing: false)
                        isDraggingControl = false
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("色相滑条")
            .accessibilityValue("\(Int(hue * 360)) 度")
            .accessibilityAdjustableAction { direction in
                adjustHue(by: direction == .increment ? 0.03 : -0.03)
            }
        }
    }

    private var currentColor: Color {
        Color(hue: hue, saturation: saturation, brightness: brightness)
    }

    private var spectrumThumbPosition: CGPoint {
        let clampedB = min(1, max(0, (brightness - minBrightness) / max(0.001, maxBrightness - minBrightness)))
        return CGPoint(
            x: max(8, min(panelWidth - 8, CGFloat(saturation) * panelWidth)),
            y: max(8, min(spectrumHeight - 8, CGFloat(1.0 - clampedB) * spectrumHeight))
        )
    }

    private var hueThumbOffset: CGFloat {
        CGFloat(min(1, max(0, hue))) * (panelWidth - 16)
    }

    private var hexString: String {
        let ns = NSColor(currentColor).usingColorSpace(.sRGB) ?? .red
        let clampByte = { (v: CGFloat) in UInt8((min(1, max(0, v)) * 255).rounded()) }
        return SampledPixelColor(
            red: clampByte(ns.redComponent),
            green: clampByte(ns.greenComponent),
            blue: clampByte(ns.blueComponent)
        ).hexString
    }

    private func selectGridColor(_ swatch: Color) {
        isHexFieldFocused = false
        syncFromNSColor(NSColor(swatch).usingColorSpace(.sRGB) ?? .red)
        selectedColor = swatch
        hexText = hexString
        onUpdate(false)
    }

    private func sampleColorFromScreen() {
        let sampler = NSColorSampler()
        sampler.show { picked in
            guard let picked, let srgb = picked.usingColorSpace(.sRGB) else { return }
            let r = srgb.redComponent
            let g = srgb.greenComponent
            let b = srgb.blueComponent
            Task { @MainActor in
                let sampledColor = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
                syncFromNSColor(sampledColor)
                selectedColor = Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
                hexText = hexString
                onUpdate(false)
            }
        }
    }

    private func updateSaturationBrightness(at loc: CGPoint) {
        saturation = min(1, max(0, Double(loc.x / panelWidth)))
        let normY = 1.0 - min(1, max(0, Double(loc.y / spectrumHeight)))
        brightness = minBrightness + normY * (maxBrightness - minBrightness)
    }

    private func updateHue(at x: CGFloat) {
        hue = min(1, max(0, Double(x / panelWidth)))
    }

    private func adjustHue(by delta: Double) {
        hue = (hue + delta).truncatingRemainder(dividingBy: 1)
        if hue < 0 {
            hue += 1
        }
        applyColor(isEditing: false)
    }

    private func adjustBrightness(by delta: Double) {
        brightness = min(maxBrightness, max(minBrightness, brightness + delta))
        applyColor(isEditing: false)
    }

    private func applyColor(isEditing: Bool) {
        selectedColor = currentColor
        hexText = hexString
        onUpdate(isEditing)
    }

    private func commitHexInput(normalize: Bool) {
        guard let sampled = SampledPixelColor.parseHex(hexText) else {
            if normalize {
                hexText = hexString
            }
            return
        }
        syncFromNSColor(
            NSColor(
                srgbRed: Double(sampled.red) / 255,
                green: Double(sampled.green) / 255,
                blue: Double(sampled.blue) / 255,
                alpha: 1
            )
        )
        selectedColor = currentColor
        if normalize {
            hexText = hexString
        }
        onUpdate(false)
    }

    private func syncFromSelected() {
        syncFromNSColor(NSColor(selectedColor).usingColorSpace(.sRGB) ?? .red)
    }

    private func syncFromNSColor(_ ns: NSColor) {
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        hue = h.isFinite ? Double(h) : 0
        saturation = s.isFinite ? Double(s) : 0.85
        brightness = min(maxBrightness, max(minBrightness, b.isFinite ? Double(b) : 0.92))
    }

    private func isColorClose(_ a: Color, _ b: Color) -> Bool {
        let ca = NSColor(a).usingColorSpace(.sRGB) ?? .clear
        let cb = NSColor(b).usingColorSpace(.sRGB) ?? .clear
        return abs(ca.redComponent - cb.redComponent) < 0.04
            && abs(ca.greenComponent - cb.greenComponent) < 0.04
            && abs(ca.blueComponent - cb.blueComponent) < 0.04
    }
}

struct InlineAnnotationColorPicker: View {
    struct PresetColor {
        let name: String
        let color: Color
    }

    @Binding var selectedColor: Color
    var presets: [PresetColor] = InlineAnnotationColorPicker.defaultPresets
    var usePopover: Bool = true
    var onHexFocusChange: ((Bool) -> Void)? = nil
    var onSelect: (_ isEditing: Bool) -> Void
    @State private var showCustom = false

    static let defaultPresets: [PresetColor] = [
        PresetColor(name: "珊瑚红", color: Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)),
        PresetColor(name: "琥珀橙", color: Color(.sRGB, red: 0.969, green: 0.565, blue: 0.035, opacity: 1)),
        PresetColor(name: "翡翠绿", color: Color(.sRGB, red: 0.071, green: 0.718, blue: 0.416, opacity: 1)),
        PresetColor(name: "皇家蓝", color: Color(.sRGB, red: 0.180, green: 0.565, blue: 0.980, opacity: 1)),
        PresetColor(name: "紫罗兰", color: Color(.sRGB, red: 0.478, green: 0.353, blue: 0.973, opacity: 1)),
        PresetColor(name: "深炭黑", color: Color(.sRGB, red: 0.114, green: 0.161, blue: 0.224, opacity: 1))
    ]

    static let highlighterPresets: [PresetColor] = [
        PresetColor(name: "荧光黄", color: Color(.sRGB, red: 1.0, green: 0.902, blue: 0.0, opacity: 1)),
        PresetColor(name: "薄荷绿", color: Color(.sRGB, red: 0.388, green: 0.922, blue: 0.541, opacity: 1)),
        PresetColor(name: "樱花粉", color: Color(.sRGB, red: 1.0, green: 0.490, blue: 0.710, opacity: 1)),
        PresetColor(name: "天青蓝", color: Color(.sRGB, red: 0.310, green: 0.808, blue: 1.0, opacity: 1)),
        PresetColor(name: "蜜桃橙", color: Color(.sRGB, red: 1.0, green: 0.678, blue: 0.251, opacity: 1))
    ]

    var body: some View {
        let isCustomSelected = !presets.contains { isClose(selectedColor, $0.color) }
        HStack(spacing: 7) {
            ForEach(presets, id: \.name) { item in
                Button {
                    selectedColor = item.color
                    onSelect(false)
                } label: {
                    Circle()
                        .fill(item.color)
                        .frame(width: 18, height: 18)
                        .overlay(
                            Circle().stroke(
                                isClose(selectedColor, item.color) ? Color.accentColor : Color.primary.opacity(0.22),
                                lineWidth: isClose(selectedColor, item.color) ? 2.2 : 0.8
                            )
                        )
                }
                .buttonStyle(.plain)
                .help(item.name)
                .accessibilityLabel(item.name)
                .accessibilityAddTraits(isClose(selectedColor, item.color) ? .isSelected : [])
            }
            if usePopover {
                Button { showCustom.toggle() } label: {
                    Circle()
                        .fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                        .frame(width: 18, height: 18)
                        .overlay(
                            Circle().stroke(
                                isCustomSelected ? Color.accentColor : Color.primary.opacity(0.25),
                                lineWidth: isCustomSelected ? 2.2 : 0.8
                            )
                        )
                }
                .buttonStyle(.plain)
                .help("更多颜色")
                .accessibilityLabel("更多颜色")
                .accessibilityHint("打开调色盘")
                .popover(isPresented: $showCustom, arrowEdge: .bottom) {
                    IPhoneStyleColorPickerView(
                        selectedColor: $selectedColor,
                        minBrightness: 0.0,
                        maxBrightness: 1.0,
                        onHexFocusChange: onHexFocusChange,
                        onUpdate: onSelect
                    )
                    .padding(14)
                }
            }
        }
    }

    private func isClose(_ a: Color, _ b: Color) -> Bool {
        let ca = NSColor(a).usingColorSpace(.sRGB) ?? .clear
        let cb = NSColor(b).usingColorSpace(.sRGB) ?? .clear
        return abs(ca.redComponent - cb.redComponent) < 0.03
            && abs(ca.greenComponent - cb.greenComponent) < 0.03
            && abs(ca.blueComponent - cb.blueComponent) < 0.03
    }
}

struct InlineBackdropCustomColorButton: View {
    @Binding var selectedColor: Color
    let isSelected: Bool
    var onHexFocusChange: ((Bool) -> Void)? = nil
    var onSelect: (_ isEditing: Bool) -> Void
    @State private var showPopover = false

    var body: some View {
        Button { showPopover.toggle() } label: {
            ZStack {
                Circle().fill(selectedColor)
                Image(systemName: "eyedropper")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .frame(width: 18, height: 18)
            .overlay(
                Circle().stroke(
                    isSelected ? Color.accentColor : Color.secondary.opacity(0.35),
                    lineWidth: isSelected ? 2.2 : 1
                )
            )
        }
        .buttonStyle(.plain)
        .help("自选配色（自动防丑优化）")
        .accessibilityLabel("自选配色")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            IPhoneStyleColorPickerView(
                selectedColor: $selectedColor,
                minBrightness: 0.08,
                maxBrightness: 0.98,
                onHexFocusChange: onHexFocusChange,
                onUpdate: onSelect
            )
            .padding(14)
        }
    }
}
