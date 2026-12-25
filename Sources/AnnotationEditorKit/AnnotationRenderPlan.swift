import CoreGraphics
import Foundation

public enum AnnotationRenderLayer: Int, Sendable, Equatable, Comparable, CaseIterable {
    case blur = 0
    case spotlightVeil = 1
    case baseAnnotations = 2
    case callouts = 3
    case privileged = 4

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct AnnotationRenderPlan: Sendable {
    public let activeBlurs: [Annotation]
    public let visibleBlurs: [Annotation]
    public let spotlights: [Annotation]
    public let highlighters: [Annotation]
    public let baseAnnotations: [Annotation]
    public let callouts: [Annotation]
    public let privileged: [Annotation]
    public let selectedOutlineAnnotation: Annotation?

    public init(
        annotations: [Annotation],
        selectedID: UUID? = nil,
        hiddenID: UUID? = nil,
        isVisible: ((Annotation) -> Bool)? = nil,
        isSelectionVisible: ((Annotation) -> Bool)? = nil
    ) {
        var activeBlurs: [Annotation] = []
        var visibleBlurs: [Annotation] = []
        var spotlights: [Annotation] = []
        var highlighters: [Annotation] = []
        var baseAnnotations: [Annotation] = []
        var callouts: [Annotation] = []
        var privileged: [Annotation] = []
        var selectedOutline: Annotation?

        for annotation in annotations where annotation.id != hiddenID {
            if annotation.id == selectedID,
               annotation.kind != .arrow,
               annotation.kind != .rectangle,
               annotation.kind != .ellipse {
                if isSelectionVisible?(annotation) ?? true {
                    selectedOutline = annotation
                }
            }
            switch annotation.renderLayer {
            case .blur:
                activeBlurs.append(annotation)
                if isVisible?(annotation) ?? true {
                    visibleBlurs.append(annotation)
                }
            case .spotlightVeil:
                spotlights.append(annotation)
            case .baseAnnotations:
                if isVisible?(annotation) ?? true {
                    if case .highlighter = annotation.payload {
                        highlighters.append(annotation)
                    } else {
                        baseAnnotations.append(annotation)
                    }
                }
            case .callouts:
                if isVisible?(annotation) ?? true {
                    callouts.append(annotation)
                }
            case .privileged:
                if isVisible?(annotation) ?? true {
                    privileged.append(annotation)
                }
            }
        }

        self.activeBlurs = activeBlurs
        self.visibleBlurs = visibleBlurs
        self.spotlights = spotlights
        self.highlighters = highlighters
        self.baseAnnotations = baseAnnotations
        self.callouts = callouts
        self.privileged = privileged
        self.selectedOutlineAnnotation = selectedOutline
    }

    public var drawOrder: [Annotation] {
        visibleBlurs + spotlights + highlighters + baseAnnotations + callouts + privileged
    }

    public func hitTest(
        at point: CGPoint,
        matching kind: AnnotationKind? = nil,
        excludeBackgroundEffects: Bool = false
    ) -> Annotation? {
        let layers: [[Annotation]] = excludeBackgroundEffects
            ? [privileged, callouts, baseAnnotations]
            : [privileged, callouts, baseAnnotations, highlighters, spotlights, visibleBlurs]
        for layer in layers {
            for annotation in layer.reversed() {
                if let kind, annotation.kind != kind {
                    continue
                }
                if annotation.hitTest(point) {
                    return annotation
                }
            }
        }
        return nil
    }
}
