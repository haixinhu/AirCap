import AppKit
import CoreFoundationKit
import SwiftUI

struct CompactColorWheelView: View {
    @Binding var selectedColor: Color
    var minBrightness: Double = 0.12
    var maxBrightness: Double = 1.0
    var onHexFocusChange: ((Bool) -> Void)? = nil
    var onUpdate: (_ isEditing: Bool) -> Void

    @State private var hue = 0.0
    @State private var saturation = 0.85
    @State private var brightness = 0.92
    @State private var hexText = "#FF0000"
    @State private var initialized = false
    @State private var isDraggingControl = false
    @FocusState private var isHexFieldFocused: Bool

    private let wheelSize: CGFloat = 152

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center, startAngle: .zero, endAngle: .degrees(360)))
                Circle().fill(RadialGradient(colors: [.white, .clear], center: .center, startRadius: 0, endRadius: wheelSize / 2))
                Circle().fill(Color.black.opacity(max(0, 1.0 - brightness)))
                Circle().stroke(Color.primary.opacity(0.16), lineWidth: 1)
                Circle().fill(currentColor).frame(width: 18, height: 18)
                    .overlay(Circle().stroke(Color.white, lineWidth: 2.5))
                    .shadow(color: .black.opacity(0.32), radius: 3, y: 1)
                    .position(thumbPosition)
            }
            .frame(width: wheelSize, height: wheelSize)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in isDraggingControl = true; isHexFieldFocused = false; updateWheel(at: v.location); applyColor(isEditing: true) }
                .onEnded { v in updateWheel(at: v.location); applyColor(isEditing: false); isDraggingControl = false })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("色相与饱和度")
            .accessibilityValue("色相 \(Int(hue * 360)) 度，饱和度 \(Int(saturation * 100))%")
            .accessibilityAdjustableAction { direction in
                adjustHue(by: direction == .increment ? 0.02 : -0.02)
            }
            .accessibilityAction(named: "增加饱和度") { adjustSaturation(by: 0.05) }
            .accessibilityAction(named: "减少饱和度") { adjustSaturation(by: -0.05) }

            ZStack(alignment: .leading) {
                Capsule().fill(LinearGradient(colors: [Color(hue: hue, saturation: saturation, brightness: minBrightness), Color(hue: hue, saturation: saturation, brightness: maxBrightness)], startPoint: .leading, endPoint: .trailing))
                    .frame(width: wheelSize, height: 14)
                    .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.8))
                Circle().fill(Color.white).frame(width: 16, height: 16)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    .overlay(Circle().stroke(Color.black.opacity(0.12), lineWidth: 0.5))
                    .offset(x: brightnessThumbOffset)
            }
            .frame(width: wheelSize, height: 18).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in isDraggingControl = true; isHexFieldFocused = false; updateBrightness(at: v.location.x); applyColor(isEditing: true) }
                .onEnded { v in updateBrightness(at: v.location.x); applyColor(isEditing: false); isDraggingControl = false })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("亮度")
            .accessibilityValue("\(Int(brightness * 100))%")
            .accessibilityAdjustableAction { direction in
                adjustBrightness(by: direction == .increment ? 0.05 : -0.05)
            }

            HStack(spacing: 8) {
                Circle().fill(currentColor).frame(width: 16, height: 16).overlay(Circle().stroke(Color.primary.opacity(0.18), lineWidth: 0.8))
                    .accessibilityHidden(true)
                TextField("#RRGGBB", text: $hexText)
                    .accessibilityLabel("十六进制颜色值")
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .focused($isHexFieldFocused).frame(width: 78)
                    .onSubmit { commitHexInput(normalize: true) }
                    .onChange(of: hexText) { _, val in
                        guard isHexFieldFocused else { return }
                        let stripped = val.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
                        if stripped.count == 6, SampledPixelColor.parseHex(stripped) != nil { commitHexInput(normalize: false) }
                    }
                    .onChange(of: isHexFieldFocused) { _, focused in
                        onHexFocusChange?(focused)
                        if !focused { commitHexInput(normalize: true) }
                    }
            }
        }
        .onAppear {
            if !initialized { syncFromSelected(); hexText = hexString; initialized = true }
        }
        .onDisappear { onHexFocusChange?(false) }
        .onChange(of: selectedColor) { _, _ in
            guard initialized, !isDraggingControl, !isHexFieldFocused else { return }
            syncFromSelected(); hexText = hexString
        }
    }

    private var currentColor: Color { Color(hue: hue, saturation: saturation, brightness: brightness) }

    private var thumbPosition: CGPoint {
        let radius = wheelSize / 2 - 9, angle = hue * 2 * .pi
        return CGPoint(x: wheelSize / 2 + cos(angle) * saturation * radius, y: wheelSize / 2 + sin(angle) * saturation * radius)
    }

    private var brightnessThumbOffset: CGFloat {
        let ratio = min(1, max(0, (brightness - minBrightness) / max(0.001, maxBrightness - minBrightness)))
        return CGFloat(ratio) * (wheelSize - 16)
    }

    private var hexString: String {
        let ns = NSColor(currentColor).usingColorSpace(.sRGB) ?? .red
        let clampByte = { (v: CGFloat) in UInt8((min(1, max(0, v)) * 255).rounded()) }
        return SampledPixelColor(red: clampByte(ns.redComponent), green: clampByte(ns.greenComponent), blue: clampByte(ns.blueComponent)).hexString
    }

    private func updateWheel(at loc: CGPoint) {
        let r = wheelSize / 2, dx = loc.x - r, dy = loc.y - r
        let a = atan2(dy, dx)
        hue = Double((a < 0 ? a + 2 * .pi : a) / (2 * .pi))
        saturation = Double(min(r, hypot(dx, dy)) / r)
    }

    private func updateBrightness(at x: CGFloat) {
        brightness = minBrightness + min(1, max(0, Double(x / wheelSize))) * (maxBrightness - minBrightness)
    }

    private func adjustHue(by delta: Double) {
        hue = (hue + delta).truncatingRemainder(dividingBy: 1)
        if hue < 0 { hue += 1 }
        applyColor(isEditing: false)
    }

    private func adjustSaturation(by delta: Double) {
        saturation = min(1, max(0, saturation + delta))
        applyColor(isEditing: false)
    }

    private func adjustBrightness(by delta: Double) {
        brightness = min(maxBrightness, max(minBrightness, brightness + delta))
        applyColor(isEditing: false)
    }

    private func applyColor(isEditing: Bool) {
        selectedColor = currentColor; hexText = hexString; onUpdate(isEditing)
    }

    private func commitHexInput(normalize: Bool) {
        guard let sampled = SampledPixelColor.parseHex(hexText) else {
            if normalize { hexText = hexString }; return
        }
        syncFromNSColor(NSColor(srgbRed: Double(sampled.red) / 255, green: Double(sampled.green) / 255, blue: Double(sampled.blue) / 255, alpha: 1))
        selectedColor = currentColor
        if normalize { hexText = hexString }
        onUpdate(false)
    }

    private func syncFromSelected() { syncFromNSColor(NSColor(selectedColor).usingColorSpace(.sRGB) ?? .red) }

    private func syncFromNSColor(_ ns: NSColor) {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        hue = h.isFinite ? Double(h) : 0; saturation = s.isFinite ? Double(s) : 0.85
        brightness = min(maxBrightness, max(minBrightness, b.isFinite ? Double(b) : 0.92))
    }
}

struct InlineAnnotationColorPicker: View {
    @Binding var selectedColor: Color
    var usePopover: Bool = true
    var onHexFocusChange: ((Bool) -> Void)? = nil
    var onSelect: (_ isEditing: Bool) -> Void
    @State private var showCustom = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let presets: [(name: String, color: Color)] = [
        ("苹果红", Color(.sRGB, red: 1.0, green: 0.231, blue: 0.188, opacity: 1)),
        ("琥珀橙", Color(.sRGB, red: 1.0, green: 0.584, blue: 0.0, opacity: 1)),
        ("苹果绿", Color(.sRGB, red: 0.157, green: 0.706, blue: 0.275, opacity: 1)),
        ("苹果蓝", Color(.sRGB, red: 0.0, green: 0.478, blue: 1.0, opacity: 1)),
        ("石墨黑", Color(.sRGB, red: 0.114, green: 0.114, blue: 0.122, opacity: 1))
    ]

    var body: some View {
        let isCustomSelected = !Self.presets.contains { isClose(selectedColor, $0.color) }
        HStack(spacing: 7) {
            ForEach(Self.presets, id: \.name) { item in
                Button { selectedColor = item.color; onSelect(false) } label: {
                    Circle().fill(item.color).frame(width: 18, height: 18)
                        .overlay(Circle().stroke(isClose(selectedColor, item.color) ? Color.accentColor : Color.primary.opacity(0.22), lineWidth: isClose(selectedColor, item.color) ? 2.2 : 0.8))
                }
                .buttonStyle(.plain).help(item.name)
                .accessibilityLabel(item.name)
                .accessibilityAddTraits(isClose(selectedColor, item.color) ? .isSelected : [])
            }
            if usePopover {
                Button { showCustom.toggle() } label: {
                    Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                        .frame(width: 18, height: 18)
                        .overlay(Circle().stroke(isCustomSelected ? Color.accentColor : Color.primary.opacity(0.25), lineWidth: isCustomSelected ? 2.2 : 0.8))
                }
                .buttonStyle(.plain).help("更多颜色")
                .accessibilityLabel("更多颜色")
                .accessibilityHint("打开自定义色轮")
                .popover(isPresented: $showCustom, arrowEdge: .bottom) {
                    CompactColorWheelView(selectedColor: $selectedColor, minBrightness: 0.0, maxBrightness: 1.0, onHexFocusChange: onHexFocusChange, onUpdate: onSelect).padding(14)
                        .transition(reduceMotion ? .opacity : .slide)
                }
                .animation(reduceMotion ? .easeInOut(duration: 0.2) : .default, value: showCustom)
            }
        }
    }

    private func isClose(_ a: Color, _ b: Color) -> Bool {
        let ca = NSColor(a).usingColorSpace(.sRGB) ?? .clear, cb = NSColor(b).usingColorSpace(.sRGB) ?? .clear
        return abs(ca.redComponent - cb.redComponent) < 0.03 && abs(ca.greenComponent - cb.greenComponent) < 0.03 && abs(ca.blueComponent - cb.blueComponent) < 0.03
    }
}

struct InlineBackdropCustomColorButton: View {
    @Binding var selectedColor: Color
    let isSelected: Bool
    var onHexFocusChange: ((Bool) -> Void)? = nil
    var onSelect: (_ isEditing: Bool) -> Void
    @State private var showPopover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { showPopover.toggle() } label: {
            ZStack {
                Circle().fill(selectedColor)
                Image(systemName: "eyedropper").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.9))
            }
            .frame(width: 18, height: 18)
            .overlay(Circle().stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: isSelected ? 2.2 : 1))
        }
        .buttonStyle(.plain).help("自选配色（自动防丑优化）")
        .accessibilityLabel("自选配色")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            CompactColorWheelView(selectedColor: $selectedColor, minBrightness: 0.08, maxBrightness: 0.98, onHexFocusChange: onHexFocusChange, onUpdate: onSelect).padding(14)
                .transition(reduceMotion ? .opacity : .slide)
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .default, value: showPopover)
    }
}
