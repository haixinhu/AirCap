import AnnotationEditorKit
import OutputAndCloudKit
import SwiftUI

enum AnnotationContextKind: Equatable {
    case shape, counter, text, blur, magnifier, spotlight

    static func resolve(for store: EditorStore) -> AnnotationContextKind? {
        if let sel = store.selectedAnnotation {
            return kind(for: sel.kind)
        }
        switch store.tool {
        case .select, .crop: return nil
        case .counter: return .counter
        case .text: return .text
        case .blur: return .blur
        case .magnifier: return .magnifier
        case .spotlight: return .spotlight
        case .rectangle, .ellipse, .arrow, .freehand: return .shape
        }
    }

    private static func kind(for k: AnnotationKind) -> AnnotationContextKind {
        switch k {
        case .counter: .counter; case .text: .text; case .blur: .blur
        case .magnifier: .magnifier; case .spotlight: .spotlight
        case .rectangle, .ellipse, .arrow, .freehand: .shape
        }
    }
}

struct AnnotationAttributesBar: View {
    @ObservedObject var store: EditorStore
    let kind: AnnotationContextKind
    var compact: Bool = false

    private static let counterSizes: [LiquidGlassOptionPreset] = [
        .init(value: 24, style: .dot(8), help: "小号编号 (24pt)"),
        .init(value: 32, style: .dot(12), help: "中号编号 (32pt)"),
        .init(value: 44, style: .dot(16), help: "大号编号 (44pt)")
    ]
    private static let textSizePresets: [Double] = [12, 14, 16, 20, 24, 32, 40, 48]
    private static let strokeSizes: [LiquidGlassOptionPreset] = [
        .init(value: 2.5, style: .dot(6), help: "细线"),
        .init(value: 5.0, style: .dot(10), help: "中线"),
        .init(value: 9.0, style: .dot(15), help: "粗线")
    ]

    var body: some View {
        HStack(spacing: 10) {
            if kind == .shape || kind == .counter || kind == .text {
                InlineAnnotationColorPicker(selectedColor: $store.color, usePopover: true, onHexFocusChange: { store.isEditingHexField = $0 }) {
                    store.applyLiveColor(isEditing: $0)
                }
            }

            switch kind {
            case .counter:
                LiquidGlassDivider()
                LiquidGlassOptionStrip(selection: $store.counterDiameter, presets: Self.counterSizes, tolerance: 5) { store.applyLiveCounterDiameter() }
                LiquidGlassDivider()
                LiquidGlassCounterStepper(value: $store.nextCounterValue) { store.updateSelectedCounterNumber($0) }

            case .text:
                LiquidGlassDivider()
                GlassValueMenu(title: "\(Int(store.textSize.rounded()))pt", help: "文字字号") {
                    ForEach(Self.textSizePresets, id: \.self) { size in
                        Button { store.textSize = size; store.applyLiveTextSize() } label: {
                            if abs(store.textSize - size) < 0.5 { Label("\(Int(size)) pt", systemImage: "checkmark") } else { Text("\(Int(size)) pt") }
                        }
                    }
                }
                LiquidGlassDivider()
                GlassActionPillButton(symbol: "character.textbox", title: "底色", help: store.textBackgroundEnabled ? "关闭文字底色（切换为纯文字）" : "开启文字底色", isLit: store.textBackgroundEnabled) {
                    store.textBackgroundEnabled.toggle(); store.applyLiveTextBackground()
                }

            case .blur:
                LiquidGlassCompactSlider(value: $store.blurIntensity, range: 0.25...2.2, symbol: "drop.halffull", sliderWidth: compact ? 96 : 116, help: "模糊强度", readoutText: "\(Int(((store.blurIntensity - 0.25) / 1.95 * 90 + 10).rounded()))%") {
                    store.applyLiveBlurIntensity(isEditing: $0)
                }

            case .magnifier:
                LiquidGlassCompactSlider(value: $store.magnification, range: 1.5...4.0, symbol: "plus.magnifyingglass", sliderWidth: compact ? 86 : 106, help: "放大倍率", readoutText: String(format: "%.1f×", store.magnification)) {
                    store.applyLiveMagnification(isEditing: $0)
                }
                LiquidGlassDivider()
                HStack(spacing: 3) {
                    LiquidGlassIconButton(symbol: "rectangle", help: "圆角矩形", isSelected: store.magnifierShape == .roundedRect, size: compact ? 28 : 26, height: compact ? 26 : 24, iconSize: compact ? 13 : 12.5) {
                        store.magnifierShape = .roundedRect; store.applyLiveMagnifierShape()
                    }
                    LiquidGlassIconButton(symbol: "circle", help: "圆形 / 椭圆", isSelected: store.magnifierShape == .oval, size: compact ? 28 : 26, height: compact ? 26 : 24, iconSize: compact ? 13 : 12.5) {
                        store.magnifierShape = .oval; store.applyLiveMagnifierShape()
                    }
                }

            case .spotlight:
                LiquidGlassCompactSlider(value: $store.spotlightDimOpacity, range: 0.15...0.85, symbol: "sun.min", sliderWidth: compact ? 96 : 116, help: "聚光灯背景暗度", readoutText: "\(Int((store.spotlightDimOpacity * 100).rounded()))%") {
                    store.applyLiveSpotlightOpacity(isEditing: $0)
                }
                LiquidGlassDivider()
                HStack(spacing: 3) {
                    LiquidGlassIconButton(symbol: "rectangle", help: "圆角矩形", isSelected: store.spotlightShape == .roundedRect, size: compact ? 28 : 26, height: compact ? 26 : 24, iconSize: compact ? 13 : 12.5) {
                        store.spotlightShape = .roundedRect; store.applyLiveSpotlightShape()
                    }
                    LiquidGlassIconButton(symbol: "circle", help: "圆形 / 椭圆", isSelected: store.spotlightShape == .oval, size: compact ? 28 : 26, height: compact ? 26 : 24, iconSize: compact ? 13 : 12.5) {
                        store.spotlightShape = .oval; store.applyLiveSpotlightShape()
                    }
                }

            case .shape:
                LiquidGlassDivider()
                LiquidGlassOptionStrip(selection: $store.lineWidth, presets: Self.strokeSizes, tolerance: 1.3) { store.applyLiveLineWidth(isEditing: false) }
            }

            if store.selectedID != nil {
                LiquidGlassDivider()
                LiquidGlassIconButton(symbol: "trash", help: "删除选中 (Delete)", tint: .red, size: compact ? 28 : 26, height: compact ? 26 : 24, iconSize: compact ? 13.5 : 13) {
                    store.deleteSelected()
                }
            }
        }
    }
}
