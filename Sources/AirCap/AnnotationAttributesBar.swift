import AnnotationEditorKit
import SwiftUI

enum AnnotationContextKind: Equatable {
    case shape
    case counter
    case text
    case blur
    case magnifier
    case spotlight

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
                LiquidGlassCounterSizePicker(diameter: $store.counterDiameter) {
                    store.applyLiveCounterDiameter()
                }

            case .text:
                LiquidGlassDivider()
                LiquidGlassTextSizePicker(textSize: $store.textSize) {
                    store.applyLiveTextSize()
                }
                LiquidGlassDivider()
                LiquidGlassTextBackgroundToggle(isEnabled: $store.textBackgroundEnabled) {
                    store.applyLiveTextBackground()
                }

            case .blur:
                LiquidGlassBlurStrengthPicker(intensity: $store.blurIntensity) { editing in
                    store.applyLiveBlurIntensity(isEditing: editing)
                }

            case .magnifier:
                LiquidGlassMagnifierPicker(magnification: $store.magnification) { editing in
                    store.applyLiveMagnification(isEditing: editing)
                }

            case .spotlight:
                LiquidGlassSpotlightDimPicker(dimOpacity: $store.spotlightDimOpacity) { editing in
                    store.applyLiveSpotlightOpacity(isEditing: editing)
                }

            case .shape:
                LiquidGlassDivider()
                LiquidGlassStrokeSizePicker(lineWidth: $store.lineWidth) { editing in
                    store.applyLiveLineWidth(isEditing: editing)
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
