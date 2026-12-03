import AppKit
import SwiftUI

struct CompactColorWheelView: View {
    @Binding var selectedColor: Color
    var minBrightness: Double = 0.12
    var maxBrightness: Double = 1.0
    var onHexFocusChange: ((Bool) -> Void)? = nil
    var onUpdate: (_ isEditing: Bool) -> Void

    @State private var hue: Double = 0.0
    @State private var saturation: Double = 0.85
    @State private var brightness: Double = 0.92
    @State private var hexText: String = "#FF0000"
    @State private var initialized = false
    @State private var isDraggingControl = false
    @FocusState private var isHexFieldFocused: Bool

    private let wheelSize: CGFloat = 152
    private let barWidth: CGFloat = 152

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red],
                            center: .center,
                            startAngle: .zero,
                            endAngle: .degrees(360)
                        )
                    )
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [.white, .clear],
                            center: .center,
                            startRadius: 0,
                            endRadius: wheelSize / 2
                        )
                    )
                Circle()
                    .fill(Color.black.opacity(max(0, 1.0 - brightness)))
                Circle()
                    .stroke(Color.primary.opacity(0.16), lineWidth: 1)

                thumbView
                    .position(thumbPosition)
            }
            .frame(width: wheelSize, height: wheelSize)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isDraggingControl = true
                        isHexFieldFocused = false
                        updateWheel(at: value.location)
                        applyColor(isEditing: true)
                    }
                    .onEnded { value in
                        updateWheel(at: value.location)
                        applyColor(isEditing: false)
                        isDraggingControl = false
                    }
            )

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(hue: hue, saturation: saturation, brightness: minBrightness),
                                Color(hue: hue, saturation: saturation, brightness: maxBrightness)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: barWidth, height: 14)
                    .overlay(
                        Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.8)
                    )

                Circle()
                    .fill(Color.white)
                    .frame(width: 16, height: 16)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    .overlay(Circle().stroke(Color.black.opacity(0.12), lineWidth: 0.5))
                    .offset(x: brightnessThumbOffset)
            }
            .frame(width: barWidth, height: 18)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isDraggingControl = true
                        isHexFieldFocused = false
                        updateBrightness(at: value.location.x)
                        applyColor(isEditing: true)
                    }
                    .onEnded { value in
                        updateBrightness(at: value.location.x)
                        applyColor(isEditing: false)
                        isDraggingControl = false
                    }
            )

            HStack(spacing: 8) {
                Circle()
                    .fill(currentColor)
                    .frame(width: 16, height: 16)
                    .overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 0.8))

                TextField("#RRGGBB", text: $hexText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .focused($isHexFieldFocused)
                    .frame(width: 74)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.primary.opacity(isHexFieldFocused ? 0.35 : 0.14), lineWidth: 0.8)
                    )
                    .onSubmit {
                        commitHexInput(normalize: true)
                    }
                    .onChange(of: hexText) { _, newValue in
                        guard isHexFieldFocused else { return }
                        let stripped = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: "#", with: "")
                        if stripped.count == 6, parseHex(stripped) != nil {
                            commitHexInput(normalize: false)
                        }
                    }
                    .onChange(of: isHexFieldFocused) { _, focused in
                        onHexFocusChange?(focused)
                        if !focused {
                            commitHexInput(normalize: true)
                        }
                    }
            }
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

    private var currentColor: Color {
        Color(hue: hue, saturation: saturation, brightness: brightness)
    }

    private var thumbView: some View {
        Circle()
            .fill(currentColor)
            .frame(width: 18, height: 18)
            .overlay(Circle().stroke(Color.white, lineWidth: 2.5))
            .shadow(color: .black.opacity(0.32), radius: 3, y: 1)
    }

    private var thumbPosition: CGPoint {
        let radius = wheelSize / 2 - 9
        let angle = hue * 2 * .pi
        return CGPoint(
            x: wheelSize / 2 + cos(angle) * saturation * radius,
            y: wheelSize / 2 + sin(angle) * saturation * radius
        )
    }

    private var brightnessThumbOffset: CGFloat {
        let span = max(0.001, maxBrightness - minBrightness)
        let ratio = min(1, max(0, (brightness - minBrightness) / span))
        return CGFloat(ratio) * (barWidth - 16)
    }

    private var hexString: String {
        let ns = NSColor(currentColor).usingColorSpace(.sRGB) ?? .red
        let r = Int((min(1, max(0, ns.redComponent)) * 255).rounded())
        let g = Int((min(1, max(0, ns.greenComponent)) * 255).rounded())
        let b = Int((min(1, max(0, ns.blueComponent)) * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private func updateWheel(at location: CGPoint) {
        let radius = wheelSize / 2
        let dx = location.x - radius
        let dy = location.y - radius
        let dist = min(radius, hypot(dx, dy))
        let angle = atan2(dy, dx)
        let normalizedAngle = angle < 0 ? angle + 2 * .pi : angle
        hue = Double(normalizedAngle / (2 * .pi))
        saturation = Double(dist / radius)
    }

    private func updateBrightness(at x: CGFloat) {
        let ratio = min(1, max(0, Double(x / barWidth)))
        brightness = minBrightness + ratio * (maxBrightness - minBrightness)
    }

    private func applyColor(isEditing: Bool) {
        selectedColor = currentColor
        hexText = hexString
        onUpdate(isEditing)
    }

    private func commitHexInput(normalize: Bool) {
        guard let rgb = parseHex(hexText) else {
            if normalize {
                hexText = hexString
            }
            return
        }
        let ns = NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        hue = h.isFinite ? Double(h) : 0
        saturation = s.isFinite ? Double(s) : 0
        brightness = min(maxBrightness, max(minBrightness, b.isFinite ? Double(b) : 0.92))
        selectedColor = currentColor
        if normalize {
            hexText = hexString
        }
        onUpdate(false)
    }

    private func parseHex(_ input: String) -> (r: Double, g: Double, b: Double)? {
        var cleaned = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        if cleaned.count == 3 {
            cleaned = cleaned.map { "\($0)\($0)" }.joined()
        }
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }

    private func syncFromSelected() {
        let ns = NSColor(selectedColor).usingColorSpace(.sRGB) ?? .red
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        hue = h.isFinite ? Double(h) : 0
        saturation = s.isFinite ? Double(s) : 0.85
        let clampedB = b.isFinite ? Double(b) : 0.92
        brightness = min(maxBrightness, max(minBrightness, clampedB))
    }
}

struct InlineAnnotationColorPicker: View {
    @Binding var selectedColor: Color
    var usePopover: Bool = true
    var onHexFocusChange: ((Bool) -> Void)? = nil
    var onSelect: (_ isEditing: Bool) -> Void

    @State private var showCustom = false

    private static let presets: [(name: String, color: Color)] = [
        ("红色", Color(red: 0.94, green: 0.24, blue: 0.24)),
        ("琥珀", Color(red: 0.98, green: 0.68, blue: 0.14)),
        ("翠绿", Color(red: 0.16, green: 0.76, blue: 0.44)),
        ("晴蓝", Color(red: 0.16, green: 0.52, blue: 0.98)),
        ("纯白", Color(red: 0.98, green: 0.98, blue: 0.99)),
        ("炭黑", Color(red: 0.14, green: 0.16, blue: 0.20))
    ]

    var body: some View {
        HStack(spacing: 7) {
            ForEach(Self.presets, id: \.name) { item in
                Button {
                    selectedColor = item.color
                    onSelect(false)
                } label: {
                    Circle()
                        .fill(item.color)
                        .frame(width: 16, height: 16)
                        .overlay(
                            Circle().stroke(
                                isClose(selectedColor, item.color) ? Color.accentColor : Color.primary.opacity(0.22),
                                lineWidth: isClose(selectedColor, item.color) ? 2.2 : 0.8
                            )
                        )
                }
                .buttonStyle(.plain)
                .help(item.name)
            }

            if usePopover {
                customButton
                    .popover(isPresented: $showCustom, arrowEdge: .bottom) {
                        CompactColorWheelView(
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

    private var customButton: some View {
        Button {
            showCustom.toggle()
        } label: {
            Circle()
                .fill(AngularGradient(
                    colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red],
                    center: .center
                ))
                .frame(width: 16, height: 16)
                .overlay(
                    Circle().stroke(Color.primary.opacity(0.25), lineWidth: 0.8)
                )
        }
        .buttonStyle(.plain)
        .help("更多颜色")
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
        Button {
            showPopover.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(selectedColor)
                Image(systemName: "eyedropper")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .frame(width: 20, height: 20)
            .overlay(
                Circle().stroke(
                    isSelected ? Color.accentColor : Color.secondary.opacity(0.35),
                    lineWidth: isSelected ? 2.2 : 1
                )
            )
        }
        .buttonStyle(.plain)
        .help("自选配色（自动防丑优化）")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            CompactColorWheelView(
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
