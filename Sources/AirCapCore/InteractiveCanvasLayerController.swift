import AppKit
import QuartzCore

@MainActor
final class DualLayerCanvasHostView: NSView {
    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class InteractiveCanvasLayerController: NSObject, CALayerDelegate {
    let hostView: DualLayerCanvasHostView
    let staticLayer = CALayer()
    let overlayLayer = CALayer()

    var drawStatic: ((NSRect, CGContext) -> Void)?
    var drawOverlay: ((NSRect, CGContext) -> Void)?

    public private(set) var staticLayerDrawCount = 0
    public private(set) var overlayLayerDrawCount = 0

    private var lastFrameOrigin: CGPoint = .zero
    private var lastBoundsSize: CGSize = .zero
    private var lastBackingScale: CGFloat = 0
    private var lastStaticOpaque: Bool?

    override init() {
        self.hostView = DualLayerCanvasHostView(frame: .zero)
        super.init()

        hostView.wantsLayer = true
        hostView.layer = CALayer()
        hostView.layer?.isGeometryFlipped = false
        hostView.layer?.backgroundColor = NSColor.clear.cgColor
        hostView.layer?.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]

        configureLayer(staticLayer, opaque: true)
        configureLayer(overlayLayer, opaque: false)

        hostView.layer?.addSublayer(staticLayer)
        hostView.layer?.addSublayer(overlayLayer)
    }

    private func configureLayer(_ layer: CALayer, opaque: Bool) {
        layer.delegate = self
        layer.isOpaque = opaque
        layer.isGeometryFlipped = false
        layer.backgroundColor = NSColor.clear.cgColor
        layer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "contents": NSNull(),
            "contentsScale": NSNull(),
            "opacity": NSNull()
        ]
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        drawStatic = nil
        drawOverlay = nil
        staticLayer.delegate = nil
        overlayLayer.delegate = nil
        staticLayer.removeFromSuperlayer()
        overlayLayer.removeFromSuperlayer()
        hostView.removeFromSuperview()
    }

    public func resetDrawCounters() {
        staticLayerDrawCount = 0
        overlayLayerDrawCount = 0
    }

    func convertToLocal(_ rectInSuperview: NSRect) -> NSRect {
        rectInSuperview.offsetBy(dx: -hostView.frame.minX, dy: -hostView.frame.minY)
    }

    func syncViewportFrame(_ frame: NSRect, backingScale: CGFloat, isOpaqueStatic: Bool) {
        let scale = max(1.0, backingScale)
        let originChanged = abs(lastFrameOrigin.x - frame.origin.x) > 0.5
            || abs(lastFrameOrigin.y - frame.origin.y) > 0.5
        let sizeChanged = abs(lastBoundsSize.width - frame.width) > 0.5
            || abs(lastBoundsSize.height - frame.height) > 0.5
        let scaleChanged = abs(lastBackingScale - scale) > 0.01
        let opaqueChanged = lastStaticOpaque != isOpaqueStatic
        guard originChanged || sizeChanged || scaleChanged || opaqueChanged || hostView.frame != frame else {
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostView.frame = frame
        let localBounds = NSRect(origin: .zero, size: frame.size)
        staticLayer.frame = localBounds
        overlayLayer.frame = localBounds
        staticLayer.contentsScale = scale
        overlayLayer.contentsScale = scale
        staticLayer.isOpaque = isOpaqueStatic
        CATransaction.commit()

        lastFrameOrigin = frame.origin
        lastBoundsSize = frame.size
        lastBackingScale = scale
        lastStaticOpaque = isOpaqueStatic

        if originChanged || sizeChanged || scaleChanged || opaqueChanged {
            staticLayer.setNeedsDisplay()
            overlayLayer.setNeedsDisplay()
        }
    }

    func invalidateStaticLayer() {
        staticLayer.setNeedsDisplay()
    }

    func invalidateOverlayLayer(dirtyRect: NSRect? = nil) {
        if let dirtyRect {
            overlayLayer.setNeedsDisplay(dirtyRect)
        } else {
            overlayLayer.setNeedsDisplay()
        }
    }

    func invalidateBoth() {
        staticLayer.setNeedsDisplay()
        overlayLayer.setNeedsDisplay()
    }

    func displayIfNeededForTesting() {
        staticLayer.displayIfNeeded()
        overlayLayer.displayIfNeeded()
    }

    nonisolated func draw(_ layer: CALayer, in ctx: CGContext) {
        nonisolated(unsafe) let layerRef = layer
        nonisolated(unsafe) let ctxRef = ctx
        MainActor.assumeIsolated {
            NSGraphicsContext.saveGraphicsState()
            let nsCtx = NSGraphicsContext(cgContext: ctxRef, flipped: false)
            NSGraphicsContext.current = nsCtx
            defer { NSGraphicsContext.restoreGraphicsState() }

            if layerRef === staticLayer {
                staticLayerDrawCount += 1
                drawStatic?(layerRef.bounds, ctxRef)
            } else if layerRef === overlayLayer {
                overlayLayerDrawCount += 1
                drawOverlay?(layerRef.bounds, ctxRef)
            }
        }
    }
}
