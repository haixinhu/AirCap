import AnnotationEditorKit
import SwiftUI

enum AnnotationContextKind: Equatable {
    case shape, counter, text, blur, magnifier, spotlight

    static func resolve(for store: EditorStore) -> AnnotationContextKind? {
        if let selected = store.selectedAnnotation {
            switch selected.kind {
            case .counter: return .counter
            case .text: return .text
            case .blur: return .blur
            case .magnifier: return .magnifier
            case .spotlight: return .spotlight
            case .rectangle, .ellipse, .arrow, .freehand: return .shape
            }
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
}

struct AnnotationAttributesBar: View {
    @ObservedObject var store: EditorStore
    let kind: AnnotationContextKind
    var compact: Bool = false

    private static let counterSizes: [LiquidGlassOptionPreset] = [
        .init(value: 24, style: .text("小", width: 26), help: "小号编号 (24pt)"),
        .init(value: 32, style: .text("中", width: 26), help: "中号编号 (32pt)"),
        .init(value: 44, style: .text("大", width: 26), help: "大号编号 (44pt)")
    ]
    private static let textSizes: [LiquidGlassOptionPreset] = [
        .init(value: 16, style: .text("16", width: 28), help: "小号字 (16pt)"),
        .init(value: 24, style: .text("24", width: 28), help: "中号字 (24pt)"),
        .init(value: 36, style: .text("36", width: 28), help: "大号字 (36pt)")
    ]
    private static let strokeSizes: [LiquidGlassOptionPreset] = [
        .init(value: 2.5, style: .dot(6), help: "细线"),
        .init(value: 5.0, style: .dot(10), help: "中线"),
        .init(value: 9.0, style: .dot(15), help: "粗线")
    ]
    private static let blurPresets: [LiquidGlassOptionPreset] = [
        .init(value: 0.35, style: .symbol("circle.dotted"), help: "轻度模糊"),
        .init(value: 1.0, style: .symbol("drop.halffull"), help: "标准模糊"),
        .init(value: 2.0, style: .symbol("drop.fill"), help: "强力模糊")
    ]
    private static let magnifierPresets: [LiquidGlassOptionPreset] = [
        .init(value: 1.5, style: .text("1.5×"), help: "1.5 倍放大"),
        .init(value: 2.0, style: .text("2×"), help: "2 倍放大"),
        .init(value: 3.0, style: .text("3×"), help: "3 倍放大")
    ]
    private static let spotlightPresets: [LiquidGlassOptionPreset] = [
        .init(value: 0.30, style: .text("30%"), help: "轻度压暗背景"),
        .init(value: 0.55, style: .text("55%"), help: "标准聚焦暗度"),
        .init(value: 0.80, style: .text("80%"), help: "深度聚焦暗度")
    ]

    var body: some View {
        HStack(spacing: 10) {
            if kind == .shape || kind == .counter || kind == .text {
                InlineAnnotationColorPicker(
                    selectedColor: $store.color,
                    usePopover: true,
                    onHexFocusChange: { store.isEditingHexField = $0 }
                ) { isEditing in
                    store.applyLiveColor(isEditing: isEditing)
                }
            }

            switch kind {
            case .counter:
                LiquidGlassDivider()
                Stepper(
                    "编号 \(store.nextCounterValue)",
                    value: Binding(
                        get: { store.nextCounterValue },
                        set: { store.updateSelectedCounterNumber($0) }
                    ),
                    in: 1...99
                )
                .controlSize(.small)
                .frame(width: compact ? 104 : 112)
                LiquidGlassDivider()
                LiquidGlassOptionStrip(selection: $store.counterDiameter, presets: Self.counterSizes, tolerance: 5) {
                    store.applyLiveCounterDiameter()
                }

            case .text:
                LiquidGlassDivider()
                LiquidGlassOptionStrip(selection: $store.textSize, presets: Self.textSizes, tolerance: 4) {
                    store.applyLiveTextSize()
                }
                LiquidGlassDivider()
                LiquidGlassTextBackgroundToggle(isEnabled: $store.textBackgroundEnabled) {
                    store.applyLiveTextBackground()
                }

            case .blur:
                LiquidGlassSliderOptionBar(
                    value: $store.blurIntensity,
                    presets: Self.blurPresets,
                    tolerance: 0.25,
                    range: 0.25...2.2,
                    sliderWidth: 92,
                    sliderHelp: "精细调整模糊强度"
                ) { editing in
                    store.applyLiveBlurIntensity(isEditing: editing)
                }

            case .magnifier:
                LiquidGlassSliderOptionBar(
                    value: $store.magnification,
                    presets: Self.magnifierPresets,
                    tolerance: 0.15,
                    range: 1.5...4.0,
                    leadingSymbol: "plus.magnifyingglass",
                    sliderWidth: 82,
                    sliderHelp: "拖动精细调节放大倍率",
                    readoutText: String(format: "%.1f×", store.magnification)
                ) { editing in
                    store.applyLiveMagnification(isEditing: editing)
                }

            case .spotlight:
                LiquidGlassSliderOptionBar(
                    value: $store.spotlightDimOpacity,
                    presets: Self.spotlightPresets,
                    tolerance: 0.08,
                    range: 0.15...0.85,
                    leadingSymbol: "sun.min",
                    sliderWidth: 90,
                    sliderHelp: "拖动精细调节聚光灯背景暗度",
                    readoutText: "\(Int((store.spotlightDimOpacity * 100).rounded()))%"
                ) { editing in
                    store.applyLiveSpotlightOpacity(isEditing: editing)
                }

            case .shape:
                LiquidGlassDivider()
                LiquidGlassOptionStrip(selection: $store.lineWidth, presets: Self.strokeSizes, tolerance: 1.3) {
                    store.applyLiveLineWidth(isEditing: false)
                }
            }

            if store.selectedID != nil {
                LiquidGlassDivider()
                LiquidGlassIconButton(
                    symbol: "trash",
                    help: "删除选中 (Delete)",
                    tint: .red,
                    size: compact ? 28 : 26,
                    height: compact ? 26 : 24,
                    iconSize: compact ? 13.5 : 13
                ) {
                    store.deleteSelected()
                }
            }
        }
    }
}
