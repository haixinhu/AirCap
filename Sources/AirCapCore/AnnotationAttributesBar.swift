import AnnotationEditorKit
import OutputAndCloudKit
import SwiftUI

enum AnnotationContextKind: Equatable {
    case shape, highlighter, counter, text, blur, magnifier, spotlight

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
        case .highlighter: return .highlighter
        case .rectangle, .ellipse, .arrow, .freehand: return .shape
        }
    }

    private static func kind(for k: AnnotationKind) -> AnnotationContextKind {
        switch k {
        case .counter: .counter
        case .text: .text
        case .blur: .blur
        case .magnifier: .magnifier
        case .spotlight: .spotlight
        case .highlighter: .highlighter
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
        .init(value: 2.0, style: .dot(6), help: "细线"),
        .init(value: 3.5, style: .dot(10), help: "中线"),
        .init(value: 6.0, style: .dot(15), help: "粗线")
    ]
    private static let highlighterSizes: [LiquidGlassOptionPreset] = [
        .init(value: 14.0, style: .dot(8), help: "窄高亮 (14pt)"),
        .init(value: 22.0, style: .dot(12), help: "标准高亮 (22pt)"),
        .init(value: 32.0, style: .dot(16), help: "宽高亮 (32pt)")
    ]

    var body: some View {
        HStack(spacing: 10) {
            if kind == .shape || kind == .counter || kind == .text || kind == .highlighter {
                InlineAnnotationColorPicker(
                    selectedColor: $store.color,
                    presets: kind == .highlighter
                        ? InlineAnnotationColorPicker.highlighterPresets
                        : InlineAnnotationColorPicker.defaultPresets,
                    usePopover: true,
                    onHexFocusChange: { store.isEditingHexField = $0 }
                ) {
                    store.applyLiveColor(isEditing: $0)
                }
            }

            switch kind {
            case .counter:
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassOptionStrip(selection: $store.counterDiameter, presets: Self.counterSizes, tolerance: 5) {
                    store.applyLiveCounterDiameter()
                }
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassCounterStepper(value: $store.nextCounterValue) {
                    store.updateSelectedCounterNumber($0)
                }

            case .text:
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                FloatingToolbarMenu(title: "\(Int(store.textSize.rounded()))pt", help: "文字字号") {
                    ForEach(Self.textSizePresets, id: \.self) { size in
                        Button {
                            store.textSize = size
                            store.applyLiveTextSize()
                        } label: {
                            if abs(store.textSize - size) < 0.5 {
                                Label("\(Int(size)) pt", systemImage: "checkmark")
                            } else {
                                Text("\(Int(size)) pt")
                            }
                        }
                    }
                }
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                FloatingToolbarButton(
                    symbol: "character.textbox",
                    help: "文字底色",
                    isSelected: store.textBackgroundEnabled,
                    width: 28,
                    height: 26,
                    iconSize: 12.5
                ) {
                    store.textBackgroundEnabled.toggle()
                    store.applyLiveTextBackground()
                }

            case .blur:
                FloatingToolbarButton(
                    symbol: "square.grid.2x2.fill",
                    help: "安全马赛克（零像素泄露 · 推荐）",
                    isSelected: store.blurStyle != .aestheticBlur,
                    width: 28,
                    height: 26,
                    iconSize: 12.5
                ) {
                    store.blurStyle = .syntheticMosaic
                    store.applyLiveBlurStyle()
                }
                FloatingToolbarButton(
                    symbol: "drop.halffull",
                    help: "柔光模糊（仅美观 · 不抗已知字体反推）",
                    isSelected: store.blurStyle == .aestheticBlur,
                    width: 28,
                    height: 26,
                    iconSize: 12.5
                ) {
                    store.blurStyle = .aestheticBlur
                    store.applyLiveBlurStyle()
                }
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassCompactSlider(
                    value: $store.blurIntensity,
                    range: 0.25...2.2,
                    symbol: store.blurStyle == .aestheticBlur ? "drop.halffull" : "square.grid.2x2",
                    sliderWidth: compact ? 86 : 104,
                    help: store.blurStyle == .aestheticBlur ? "模糊强度（仅美观）" : "马赛克粒度",
                    readoutText: "\(Int(((store.blurIntensity - 0.25) / 1.95 * 99 + 1).rounded()))%"
                ) {
                    store.applyLiveBlurIntensity(isEditing: $0)
                }
                if store.blurStyle == .aestheticBlur {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.orange)
                        .help("柔光模糊仅用于视觉美化，无法抵御已知字体像素反推；脱敏请使用安全马赛克")
                }

            case .magnifier:
                LiquidGlassCompactSlider(value: $store.magnification, range: 1.5...4.0, symbol: "plus.magnifyingglass", sliderWidth: compact ? 86 : 106, help: "放大倍率", readoutText: String(format: "%.1f×", store.magnification)) {
                    store.applyLiveMagnification(isEditing: $0)
                }
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                FloatingToolbarButton(
                    symbol: "rectangle",
                    help: "放大镜形状",
                    isSelected: store.magnifierShape == .roundedRect,
                    width: 28,
                    height: 26,
                    iconSize: 12.5
                ) {
                    store.magnifierShape = store.magnifierShape == .roundedRect ? .oval : .roundedRect
                    store.applyLiveMagnifierShape()
                }

            case .spotlight:
                LiquidGlassCompactSlider(value: $store.spotlightDimOpacity, range: 0.15...0.85, symbol: "sun.min", sliderWidth: compact ? 96 : 116, help: "聚光灯背景暗度", readoutText: "\(Int((store.spotlightDimOpacity * 100).rounded()))%") {
                    store.applyLiveSpotlightOpacity(isEditing: $0)
                }
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                FloatingToolbarButton(
                    symbol: "circle",
                    help: "聚光灯形状",
                    isSelected: store.spotlightShape == .oval,
                    width: 28,
                    height: 26,
                    iconSize: 12.5
                ) {
                    store.spotlightShape = store.spotlightShape == .oval ? .roundedRect : .oval
                    store.applyLiveSpotlightShape()
                }

            case .highlighter:
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassOptionStrip(selection: $store.lineWidth, presets: Self.highlighterSizes, tolerance: 5.0) {
                    store.applyLiveLineWidth(isEditing: false)
                }

            case .shape:
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassOptionStrip(selection: $store.lineWidth, presets: Self.strokeSizes, tolerance: 0.7) {
                    store.applyLiveLineWidth(isEditing: false)
                }
                if store.isFillableShapeContext {
                    FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                    FloatingToolbarButton(
                        symbol: store.shapeFillEnabled ? "square.fill" : "square",
                        help: "实心填充",
                        isSelected: store.shapeFillEnabled,
                        width: 28,
                        height: 26,
                        iconSize: 12.5
                    ) {
                        store.shapeFillEnabled.toggle()
                        store.applyLiveShapeFill()
                    }
                }
                if store.isRectangleCornerContext {
                    FloatingToolbarButton(
                        symbol: store.shapeRoundedEnabled ? "app" : "square",
                        help: store.shapeRoundedEnabled ? "圆角矩形（点击切换直角）" : "直角矩形（点击切换圆角）",
                        isSelected: store.shapeRoundedEnabled,
                        width: 28,
                        height: 26,
                        iconSize: 12.5
                    ) {
                        store.shapeRoundedEnabled.toggle()
                        store.applyLiveShapeRounded()
                    }
                }
            }

            if store.selectedID != nil {
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                FloatingToolbarButton(
                    symbol: "trash",
                    help: "删除选中 (Delete)",
                    tint: .red,
                    width: compact ? 28 : 26,
                    height: compact ? 26 : 24,
                    iconSize: compact ? 13.5 : 13
                ) {
                    store.deleteSelected()
                }
            }
        }
    }
}
