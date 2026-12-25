import AppKit
import CoreFoundationKit
import Foundation

internal enum AnnotationVectorRenderer {
    static func drawArrow(
        start rawStart: CGPoint,
        end rawEnd: CGPoint,
        controlPoint rawControlPoint: CGPoint?,
        style _: ArrowStyle,
        color: RGBAColor,
        lineWidth: Double,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let start = AnnotationRenderer.appPoint(rawStart, canvasRect: canvasRect, zoom: zoom)
        let end = AnnotationRenderer.appPoint(rawEnd, canvasRect: canvasRect, zoom: zoom)
        let control = rawControlPoint.map { AnnotationRenderer.appPoint($0, canvasRect: canvasRect, zoom: zoom) }
        guard let chevron = ArrowGeometry.openChevronGeometry(
            start: start,
            controlPoint: control,
            end: end,
            lineWidth: lineWidth * zoom
        ) else { return }
        let path = CGMutablePath()
        path.move(to: start)
        if let shaftCtrl = chevron.shaftControlPoint {
            path.addQuadCurve(to: chevron.shaftEnd, control: shaftCtrl)
        } else {
            path.addLine(to: chevron.shaftEnd)
        }
        path.move(to: chevron.leftWing)
        path.addLine(to: chevron.tip)
        path.addLine(to: chevron.rightWing)
        AnnotationRenderStyle.drawCrispStrokedAnnotation(
            path,
            lineWidth: lineWidth * zoom,
            color: color,
            cg: cg,
            zoom: zoom,
            lineCap: .round,
            lineJoin: .round
        )
    }

    static func drawRectangle(
        bounds: CGRect,
        isFilled: Bool,
        color: RGBAColor,
        lineWidth: Double,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let r = AnnotationRenderer.appRect(bounds, canvasRect: canvasRect, zoom: zoom)
        let cr = min(5.0 * zoom, min(r.width, r.height) * 0.18)
        let path = cr > 0.5
            ? AnnotationRenderStyle.continuousRoundedRectPath(r, radius: cr)
            : CGPath(rect: r, transform: nil)
        if isFilled {
            AnnotationRenderStyle.drawCrispFilledAnnotation(path, color: color, cg: cg, zoom: zoom, lineJoin: .round)
            if AnnotationRenderStyle.relativeLuminance(of: color) > 0.85 {
                let borderInset = max(0.5, 0.5 * zoom)
                let innerRect = r.insetBy(dx: borderInset, dy: borderInset)
                if innerRect.width > 4, innerRect.height > 4 {
                    let innerRadius = max(0, cr - borderInset)
                    cg.saveGState()
                    cg.addPath(innerRadius > 0.5 ? AnnotationRenderStyle.continuousRoundedRectPath(innerRect, radius: innerRadius) : CGPath(rect: innerRect, transform: nil))
                    cg.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.10))
                    cg.setLineWidth(max(0.75, 0.75 * zoom))
                    cg.strokePath()
                    cg.restoreGState()
                }
            }
        } else {
            AnnotationRenderStyle.drawCrispStrokedAnnotation(
                path,
                lineWidth: lineWidth * zoom,
                color: color,
                cg: cg,
                zoom: zoom,
                lineCap: .round,
                lineJoin: .round,
                useElevationShadow: true
            )
        }
    }

    static func drawEllipse(
        bounds: CGRect,
        isFilled: Bool,
        color: RGBAColor,
        lineWidth: Double,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let r = AnnotationRenderer.appRect(bounds, canvasRect: canvasRect, zoom: zoom)
        let path = CGPath(ellipseIn: r, transform: nil)
        if isFilled {
            AnnotationRenderStyle.drawCrispFilledAnnotation(path, color: color, cg: cg, zoom: zoom, lineJoin: .round)
        } else {
            AnnotationRenderStyle.drawCrispStrokedAnnotation(
                path,
                lineWidth: lineWidth * zoom,
                color: color,
                cg: cg,
                zoom: zoom,
                lineCap: .round,
                lineJoin: .round,
                useElevationShadow: true
            )
        }
    }

    static func drawFreehand(
        points: [CGPoint],
        style: FreehandStrokeStyle,
        extraStrokes: [[CGPoint]],
        color: RGBAColor,
        lineWidth: Double,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let allStrokes = ([points] + extraStrokes).filter { !$0.isEmpty }
        guard !allStrokes.isEmpty else { return }
        let path = CGMutablePath()
        switch style {
        case .crispPolyline:
            for stroke in allStrokes {
                let p0 = AnnotationRenderer.appPoint(stroke[0], canvasRect: canvasRect, zoom: zoom)
                path.move(to: p0)
                if stroke.count == 1 {
                    path.addLine(to: p0)
                } else {
                    for pt in stroke.dropFirst() {
                        path.addLine(to: AnnotationRenderer.appPoint(pt, canvasRect: canvasRect, zoom: zoom))
                    }
                }
            }
        case .smooth:
            for stroke in allStrokes {
                let viewPts = stroke.map { AnnotationRenderer.appPoint($0, canvasRect: canvasRect, zoom: zoom) }
                appendSmoothQuadraticBezier(viewPts, to: path)
            }
        }
        AnnotationRenderStyle.drawStrokedWithContrastHalo(path, lineWidth: lineWidth * zoom, color: color, cg: cg, zoom: zoom, lineCap: .round, lineJoin: .round)
    }

    static func drawTextAnnotation(_ annotation: Annotation, canvasRect: CGRect, cg: CGContext, zoom: Double) {
        drawText(
            bounds: annotation.bounds,
            text: annotation.text,
            size: annotation.textSize,
            background: annotation.textBackground,
            boxWidth: annotation.textBoxWidth,
            textPillPadding: annotation.textPillPadding,
            color: annotation.color,
            canvasRect: canvasRect,
            cg: cg,
            zoom: zoom
        )
    }

    static func drawText(
        bounds: CGRect,
        text: String,
        size textSize: Double,
        background: RGBAColor?,
        boxWidth _: Double?,
        textPillPadding: CGSize,
        color: RGBAColor,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let rect = AnnotationRenderer.appRect(bounds, canvasRect: canvasRect, zoom: zoom)
        let nsFont = NSFont.systemFont(ofSize: textSize * zoom, weight: .semibold)

        if background != nil {
            let pillRect = rect.insetBy(dx: -textPillPadding.width * zoom, dy: -textPillPadding.height * zoom)
            let radius = min(11.0 * zoom, pillRect.height * 0.40)
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
            AnnotationRenderStyle.withDualShadow(cg: cg, zoom: zoom) {
                cg.addPath(pillPath)
                cg.setFillColor(AnnotationRenderer.cgColor(from: color).copy(alpha: 0.96) ?? AnnotationRenderer.cgColor(from: color))
                cg.fillPath()
            }
            let isLightPill = AnnotationRenderStyle.prefersDarkBadgeInk(on: color)
            let borderInset = max(0.5, 0.5 * zoom)
            let innerRect = pillRect.insetBy(dx: borderInset, dy: borderInset)
            if innerRect.width > 2, innerRect.height > 2 {
                let ir = max(0, radius - borderInset)
                cg.saveGState()
                cg.addPath(CGPath(roundedRect: innerRect, cornerWidth: ir, cornerHeight: ir, transform: nil))
                cg.setStrokeColor(isLightPill
                    ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08)
                    : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
                cg.setLineWidth(max(0.75, 0.75 * zoom))
                cg.strokePath()
                cg.restoreGState()
            }
            let fgColor = AnnotationRenderer.cgColor(from: isLightPill ? AnnotationRenderStyle.darkInkColor : AnnotationRenderStyle.lightInkColor)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: nsFont,
                .foregroundColor: fgColor
            ]
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
            let fitSize = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: max(1, rect.width), height: .greatestFiniteMagnitude),
                nil
            )
            let centered = CGRect(
                x: rect.minX + max(0, (rect.width - ceil(fitSize.width)) / 2),
                y: pillRect.midY - ceil(fitSize.height) / 2,
                width: ceil(fitSize.width) + 2,
                height: ceil(fitSize.height) + 2
            )
            drawCoreText(attrStr, in: centered, cg: cg)
        } else {
            let halo = AnnotationRenderStyle.contrastHaloStyle(for: color, zoom: zoom, textSize: textSize)
            if halo.strokeWidth > 0 {
                let strokeWidthPercent = (halo.strokeWidth * 2.0) / max(1.0, nsFont.pointSize) * 100.0
                let strokeAttrs: [NSAttributedString.Key: Any] = [
                    .font: nsFont,
                    .strokeColor: AnnotationRenderer.cgColor(from: halo.strokeColor),
                    .strokeWidth: strokeWidthPercent
                ]
                AnnotationRenderStyle.withShadow(cg: cg, blur: halo.shadowBlur, offsetY: halo.shadowOffsetY, opacity: halo.shadowOpacity) {
                    cg.setLineJoin(.round)
                    cg.setLineCap(.round)
                    drawCoreText(NSAttributedString(string: text, attributes: strokeAttrs), in: rect, cg: cg)
                }
                let fillAttrs: [NSAttributedString.Key: Any] = [
                    .font: nsFont,
                    .foregroundColor: AnnotationRenderer.cgColor(from: color)
                ]
                drawCoreText(NSAttributedString(string: text, attributes: fillAttrs), in: rect, cg: cg)
            } else {
                let fillAttrs: [NSAttributedString.Key: Any] = [
                    .font: nsFont,
                    .foregroundColor: AnnotationRenderer.cgColor(from: color)
                ]
                AnnotationRenderStyle.withDualShadow(cg: cg, zoom: zoom) {
                    drawCoreText(NSAttributedString(string: text, attributes: fillAttrs), in: rect, cg: cg)
                }
            }
        }
    }

    static func drawCounter(
        bounds: CGRect,
        number: Int,
        customDiameter: Double?,
        color: RGBAColor,
        canvasRect: CGRect,
        cg: CGContext,
        zoom: Double
    ) {
        let rect = AnnotationRenderer.appRect(bounds, canvasRect: canvasRect, zoom: zoom)
        let side = customDiameter.map { max(4.0, $0 * zoom) } ?? min(rect.width, rect.height)
        guard side >= 4 else { return }
        let circleRect = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        let circle = CGPath(ellipseIn: circleRect, transform: nil)
        let halo = AnnotationRenderStyle.contrastHaloStyle(for: color, zoom: zoom)
        let isLight = AnnotationRenderStyle.prefersDarkBadgeInk(on: color)

        if halo.strokeWidth > 0 {
            AnnotationRenderStyle.withShadow(cg: cg, blur: max(3, 4.5 * zoom), offsetY: -max(1, 1.5 * zoom), opacity: 0.16) {
                cg.addPath(circle)
                cg.setStrokeColor(AnnotationRenderer.cgColor(from: halo.strokeColor))
                cg.setLineWidth(halo.strokeWidth * 2.0)
                cg.strokePath()
            }
            cg.saveGState()
            cg.addPath(circle)
            cg.setFillColor(AnnotationRenderer.cgColor(from: color))
            cg.fillPath()
            cg.restoreGState()
        } else {
            AnnotationRenderStyle.withShadow(cg: cg, blur: max(3, 4.5 * zoom), offsetY: -max(1, 1.5 * zoom), opacity: 0.16) {
                cg.addPath(circle)
                cg.setFillColor(AnnotationRenderer.cgColor(from: color))
                cg.fillPath()
            }
        }

        let label = "\(number)"
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(10, side * 0.54), weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: AnnotationRenderer.cgColor(from: isLight ? AnnotationRenderStyle.darkInkColor : AnnotationRenderStyle.lightInkColor)
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        cg.saveGState()
        cg.textMatrix = .identity
        cg.textPosition = CGPoint(
            x: circleRect.midX - width * 0.5,
            y: circleRect.midY - (ascent - descent) * 0.5
        )
        CTLineDraw(line, cg)
        cg.restoreGState()
    }

    static func drawCoreText(_ attrStr: NSAttributedString, in rect: CGRect, cg: CGContext) {
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
        let frameRect = CGRect(x: rect.minX, y: rect.minY - 4, width: rect.width + 2, height: rect.height + 4)
        let path = CGPath(rect: frameRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        cg.saveGState()
        cg.textMatrix = .identity
        CTFrameDraw(frame, cg)
        cg.restoreGState()
    }

    static func appendSmoothQuadraticBezier(_ pts: [CGPoint], to path: CGMutablePath) {
        guard let first = pts.first else { return }
        if pts.count == 1 {
            path.move(to: first)
            path.addLine(to: first)
            return
        }
        if pts.count == 2 {
            path.move(to: first)
            path.addLine(to: pts[1])
            return
        }
        let mid: (CGPoint, CGPoint) -> CGPoint = { a, b in
            CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
        }
        path.move(to: first)
        var current = mid(first, pts[1])
        path.addLine(to: current)
        for idx in 1..<(pts.count - 1) {
            let q = pts[idx]
            let p2 = mid(q, pts[idx + 1])
            let c1 = CGPoint(x: current.x + (2.0 / 3.0) * (q.x - current.x), y: current.y + (2.0 / 3.0) * (q.y - current.y))
            let c2 = CGPoint(x: p2.x + (2.0 / 3.0) * (q.x - p2.x), y: p2.y + (2.0 / 3.0) * (q.y - p2.y))
            path.addCurve(to: p2, control1: c1, control2: c2)
            current = p2
        }
        if let last = pts.last {
            path.addLine(to: last)
        }
    }

    static func wrappedTextHeight(text: String, textSize: Double, constrainedWidth: Double) -> Double {
        let content = text.isEmpty ? " " : text
        let nsFont = NSFont.systemFont(ofSize: textSize, weight: .semibold)
        let attrStr = NSAttributedString(string: content, attributes: [.font: nsFont])
        let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
        let fitSize = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            CGSize(width: max(1.0, constrainedWidth), height: .greatestFiniteMagnitude),
            nil
        )
        return max(ceil(textSize * 1.28), ceil(fitSize.height) + 4.0)
    }

    static func fittedTextBounds(text: String, textSize: Double, origin: CGPoint, maxWidth: Double = 600) -> CGRect {
        let content = text.isEmpty ? " " : text
        let measured = (content as NSString).boundingRect(
            with: NSSize(width: max(120.0, maxWidth), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: textSize, weight: .semibold)]
        )
        return CGRect(x: origin.x, y: origin.y, width: max(36.0, ceil(measured.width) + 6.0), height: max(ceil(textSize * 1.28), ceil(measured.height) + 4.0))
    }
}
