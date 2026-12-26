import AnnotationEditorKit
import CoreGraphics
import ImageProcessingKit
import Observation
import SwiftUI

@Observable
@MainActor
public final class EditorOverlayState {
    public var mode: EditorOverlayMode = .none {
        didSet {
            guard mode != .liveText else { return }
            if !liveTextSelectedText.isEmpty { liveTextSelectedText = "" }
            if isLiveTextAnalyzing { isLiveTextAnalyzing = false }
        }
    }
    public var liveTextSelectedText = ""
    public var isLiveTextAnalyzing = false
    @ObservationIgnored var onTextInputFocusChanged: (() -> Void)?
    public var isEditingInlineText = false {
        didSet {
            if oldValue != isEditingInlineText { onTextInputFocusChanged?() }
        }
    }
    public var isEditingHexField = false {
        didSet {
            if oldValue != isEditingHexField { onTextInputFocusChanged?() }
        }
    }

    public var isBackdropPanelActive: Bool {
        get { mode == .backdrop }
        set {
            if newValue {
                if mode != .backdrop { mode = .backdrop }
            } else if mode == .backdrop {
                mode = .none
            }
        }
    }

    public var isLiveTextActive: Bool {
        get { mode == .liveText }
        set {
            if newValue {
                if mode != .liveText { mode = .liveText }
            } else if mode == .liveText {
                mode = .none
            }
        }
    }

    public var isTranslationActive: Bool {
        get { mode == .translation }
        set {
            if newValue {
                if mode != .translation { mode = .translation }
            } else if mode == .translation {
                mode = .none
            }
        }
    }

    public var isEditingTextInput: Bool { isEditingInlineText || isEditingHexField }
    public var isIntelligenceActive: Bool { isLiveTextActive || isTranslationActive }

    public init() {}
}

@Observable
@MainActor
public final class EditorViewportState {
    public var zoom: Double
    public var isAutoFitZoom = true
    @ObservationIgnored var onHDRPreviewChanged: (() -> Void)?
    public var isHDRPreviewEnabled = true {
        didSet {
            if oldValue != isHDRPreviewEnabled { onHDRPreviewChanged?() }
        }
    }
    public var screenCurrentEDR = 1.0
    public var screenPotentialEDR = 1.0
    public var canvasSize: CGSize
    public var canvasScale: Double
    public var hasBackdrop: Bool
    public var canResetCrop: Bool

    public init(document: AnnotationDocument, zoom: Double = 1.0) {
        self.zoom = zoom
        self.canvasSize = document.canvasSize
        self.canvasScale = document.scale
        self.hasBackdrop = document.backdrop != nil
        self.canResetCrop = document.canResetCrop
    }
}

@Observable
@MainActor
public final class EditorToolInspectorState {
    @ObservationIgnored var onInteractionModeChanged: (() -> Void)?
    public var tool: EditorTool = .select {
        didSet {
            if oldValue != tool { onInteractionModeChanged?() }
        }
    }
    public var selectedID: UUID? {
        didSet {
            if oldValue != selectedID { onInteractionModeChanged?() }
        }
    }
    public var pendingCrop: CGRect?
    public var color = Color(.sRGB, red: 0.941, green: 0.267, blue: 0.220, opacity: 1)
    public var lineWidth = 3.5
    public var text = "文本标注"
    public var textSize = 24.0
    public var nextCounterValue = 1
    public var blurStyle: BlurStyle = .cleanMatte
    public var magnification = 2.0
    public var magnifierShape: EffectShape = .oval
    public var spotlightShape: EffectShape = .roundedRect
    public var shapeFillEnabled = false
    public var spotlightDimOpacity = 0.55
    public var textBackgroundEnabled = false
    public var backdropPreset: BackdropStylePreset = .adaptive
    public var customBackdropColor = Color(.sRGB, red: 0.38, green: 0.48, blue: 0.92, opacity: 1)
    public var backdropPadding = 40.0
    public var counterDiameter = 32.0
    public var errorMessage: String?

    public init(blurStyle: BlurStyle = .cleanMatte) {
        self.blurStyle = blurStyle
    }
}

@Observable
@MainActor
public final class EditorDocumentRevisionState {
    public var renderRevision = 0
    public var canUndo = false
    public var canRedo = false

    public init() {}
}
