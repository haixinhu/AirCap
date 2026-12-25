import CoreFoundationKit
import CoreGraphics
import Foundation

extension AnnotationRenderer {
    /// Rollback dispatch path used exclusively when `AIRCAP_ARCH_TYPED_ANNOTATION=0`.
    /// Dispatches via legacy `annotation.kind` switching and compatibility getters.
    static func drawLegacy(
        _ annotation: Annotation,
        document: AnnotationDocument,
        activeBlurs: [Annotation],
        imageFingerprint: CGImageContentFingerprint?,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        switch annotation.kind {
        case .arrow:
            AnnotationVectorRenderer.drawArrow(
                start: annotation.start,
                end: annotation.end,
                controlPoint: annotation.controlPoint,
                style: annotation.arrowStyle,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .rectangle:
            AnnotationVectorRenderer.drawRectangle(
                bounds: annotation.bounds,
                isFilled: annotation.isFilled,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .ellipse:
            AnnotationVectorRenderer.drawEllipse(
                bounds: annotation.bounds,
                isFilled: annotation.isFilled,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .text:
            AnnotationVectorRenderer.drawTextAnnotation(annotation, canvasRect: canvasRect, cg: cg, zoom: zoom)
        case .counter:
            AnnotationVectorRenderer.drawCounter(
                bounds: annotation.bounds,
                number: annotation.counterNumber,
                customDiameter: annotation.counterCustomDiameter,
                color: annotation.color,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .blur:
            AnnotationBlurRedactionRenderer.drawBlurLegacy(
                annotation,
                document: document,
                imageFingerprint: imageFingerprint,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .highlighter:
            AnnotationHighlighterRenderer.drawHighlightersLegacy(
                [annotation],
                document: document,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom,
                layers: .all,
                rawHighlighterFill: false
            )
        case .freehand:
            AnnotationVectorRenderer.drawFreehand(
                points: annotation.points,
                style: annotation.freehandStyle,
                extraStrokes: annotation.extraStrokes,
                color: annotation.color,
                lineWidth: annotation.lineWidth,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .magnifier:
            AnnotationMagnifierRenderer.drawMagnifierLegacy(
                annotation,
                document: document,
                activeBlurs: activeBlurs,
                imageFingerprint: imageFingerprint,
                canvasRect: canvasRect,
                cg: cg,
                zoom: zoom
            )
        case .spotlight:
            break
        }
    }
}
