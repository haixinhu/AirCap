import AnnotationEditorKit
import IntelligenceOverlayKit
import SwiftUI

enum AnnotationContextKind: Equatable {
    case shape, highlighter, counter, text, blur, magnifier, spotlight

    static func resolve(for store: EditorStore) -> AnnotationContextKind? {
        if let sel = store.selectedAnnotation {
            return kind(for: sel.kind)
        }
        switch store.inspectorState.tool {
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
    let store: EditorStore
    @Bindable var inspector: EditorToolInspectorState
    let kind: AnnotationContextKind
    var compact: Bool = false

    init(store: EditorStore, kind: AnnotationContextKind, compact: Bool = false) {
        self.store = store
        self.inspector = store.inspectorState
        self.kind = kind
        self.compact = compact
    }

    private static let counterSizes: [LiquidGlassOptionPreset] = [
        .init(value: 24, style: .dot(8), help: "小号 (24pt)"),
        .init(value: 32, style: .dot(12), help: "中号 (32pt)"),
        .init(value: 44, style: .dot(16), help: "大号 (44pt)")
    ]
    private static let textSizePresets: [Double] = [12, 14, 16, 20, 24, 32, 40, 48]
    private static let strokeSizes: [LiquidGlassOptionPreset] = [
        .init(value: 2.0, style: .dot(6), help: "细线"),
        .init(value: 3.5, style: .dot(10), help: "中线"),
        .init(value: 6.0, style: .dot(15), help: "粗线")
    ]
    private static let highlighterSizes: [LiquidGlassOptionPreset] = [
        .init(value: 14.0, style: .dot(8), help: "窄 (14pt)"),
        .init(value: 22.0, style: .dot(12), help: "标准 (22pt)"),
        .init(value: 32.0, style: .dot(16), help: "宽 (32pt)")
    ]

    var body: some View {
        HStack(spacing: 10) {
            if kind == .shape || kind == .counter || kind == .text || kind == .highlighter {
                InlineAnnotationColorPicker(
                    selectedColor: $inspector.color,
                    presets: kind == .highlighter
                        ? InlineAnnotationColorPicker.highlighterPresets
                        : InlineAnnotationColorPicker.defaultPresets,
                    usePopover: true,
                    onHexFocusChange: { store.overlayState.isEditingHexField = $0 }
                ) {
                    store.applyLiveColor(isEditing: $0)
                }
            }

            switch kind {
            case .counter:
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassOptionStrip(selection: $inspector.counterDiameter, presets: Self.counterSizes, tolerance: 5) {
                    store.applyLiveCounterDiameter()
                }
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassCounterStepper(value: $inspector.nextCounterValue) {
                    store.updateSelectedCounterNumber($0)
                }

            case .text:
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                FloatingToolbarMenu(title: "\(Int(inspector.textSize.rounded()))pt", help: "文字字号") {
                    ForEach(Self.textSizePresets, id: \.self) { size in
                        Button {
                            inspector.textSize = size
                            store.applyLiveTextSize()
                        } label: {
                            if abs(inspector.textSize - size) < 0.5 {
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
                    isSelected: inspector.textBackgroundEnabled,
                    width: 28,
                    height: 26,
                    iconSize: 12.5
                ) {
                    inspector.textBackgroundEnabled.toggle()
                    store.applyLiveTextBackground()
                }

            case .blur:
                FloatingToolbarButton(
                    symbol: "aqi.medium",
                    help: "无痕抹除",
                    isSelected: inspector.blurStyle == .cleanMatte,
                    width: 28,
                    height: 26,
                    iconSize: 12.5
                ) {
                    inspector.blurStyle = .cleanMatte
                    store.applyLiveBlurStyle()
                }
                FloatingToolbarButton(
                    symbol: "square.grid.2x2.fill",
                    help: "马赛克",
                    isSelected: inspector.blurStyle == .syntheticMosaic,
                    width: 28,
                    height: 26,
                    iconSize: 12.5
                ) {
                    inspector.blurStyle = .syntheticMosaic
                    store.applyLiveBlurStyle()
                }

            case .magnifier:
                LiquidGlassCompactSlider(value: $inspector.magnification, range: 1.5...4.0, symbol: "plus.magnifyingglass", sliderWidth: compact ? 86 : 106, help: "放大倍率", readoutText: String(format: "%.1f×", inspector.magnification)) {
                    store.applyLiveMagnification(isEditing: $0)
                }
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                FloatingToolbarButton(symbol: "circle", help: "圆形放大镜", isSelected: inspector.magnifierShape == .oval, width: 28, height: 26, iconSize: 12.5) {
                    inspector.magnifierShape = .oval
                    store.applyLiveMagnifierShape()
                }
                FloatingToolbarButton(symbol: "rectangle", help: "圆角矩形放大镜", isSelected: inspector.magnifierShape == .roundedRect, width: 28, height: 26, iconSize: 12.5) {
                    inspector.magnifierShape = .roundedRect
                    store.applyLiveMagnifierShape()
                }

            case .spotlight:
                LiquidGlassCompactSlider(value: $inspector.spotlightDimOpacity, range: 0.15...0.85, symbol: "sun.min", sliderWidth: compact ? 96 : 116, help: "背景暗度", readoutText: "\(Int((inspector.spotlightDimOpacity * 100).rounded()))%") {
                    store.applyLiveSpotlightOpacity(isEditing: $0)
                }
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                FloatingToolbarButton(symbol: "rectangle", help: "矩形聚光灯", isSelected: inspector.spotlightShape == .roundedRect, width: 28, height: 26, iconSize: 12.5) {
                    inspector.spotlightShape = .roundedRect
                    store.applyLiveSpotlightShape()
                }
                FloatingToolbarButton(symbol: "circle", help: "圆形聚光灯", isSelected: inspector.spotlightShape == .oval, width: 28, height: 26, iconSize: 12.5) {
                    inspector.spotlightShape = .oval
                    store.applyLiveSpotlightShape()
                }

            case .highlighter:
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassOptionStrip(selection: $inspector.lineWidth, presets: Self.highlighterSizes, tolerance: 5.0) {
                    store.applyLiveLineWidth(isEditing: false)
                }

            case .shape:
                FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                LiquidGlassOptionStrip(selection: $inspector.lineWidth, presets: Self.strokeSizes, tolerance: 0.7) {
                    store.applyLiveLineWidth(isEditing: false)
                }
                .opacity(store.isFillableShapeContext && inspector.shapeFillEnabled ? 0.38 : 1.0)
                .disabled(store.isFillableShapeContext && inspector.shapeFillEnabled)
                if let shapeKind = store.activeFillableShapeKind {
                    FloatingToolbarDivider(height: 20, horizontalPadding: 3)
                    let symbol: String = switch shapeKind {
                    case .ellipse: inspector.shapeFillEnabled ? "circle.fill" : "circle"
                    default: inspector.shapeFillEnabled ? "square.fill" : "square"
                    }
                    FloatingToolbarButton(
                        symbol: symbol,
                        help: "实心填充",
                        isSelected: inspector.shapeFillEnabled,
                        width: 28,
                        height: 26,
                        iconSize: 12.5
                    ) {
                        inspector.shapeFillEnabled.toggle()
                        store.applyLiveShapeFill()
                    }
                }
            }

            if inspector.selectedID != nil {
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
