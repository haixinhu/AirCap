import AppKit
import CoreFoundationKit
import ImageProcessingKit
import QuartzCore

@MainActor
final class DualLayerCanvasHostView: NSView {
    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

nonisolated private final class CanvasStaticLayer: CALayer {
    @MainActor var onDisplayHDR: ((CanvasStaticLayer) -> Void)?
    @MainActor var isHDRDisplayActive = false

    override init() {
        super.init()
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func display() {
        nonisolated(unsafe) let layerRef = self
        let shouldHandleHDR = MainActor.assumeIsolated { layerRef.isHDRDisplayActive }
        if shouldHandleHDR {
            MainActor.assumeIsolated {
                layerRef.onDisplayHDR?(layerRef)
            }
        } else {
            super.display()
        }
    }
}

@MainActor
final class InteractiveCanvasLayerController: NSObject, CALayerDelegate {
    let hostView: DualLayerCanvasHostView
    private let staticCanvasLayer = CanvasStaticLayer()
    var staticLayer: CALayer { staticCanvasLayer }
    let overlayLayer = CALayer()

    var drawStatic: ((NSRect, CGContext) -> Void)?
    var renderStaticHDRImage: ((NSRect, CGFloat) -> CGImage?)?
    var drawOverlay: ((NSRect, CGContext) -> Void)?

    public private(set) var staticLayerDrawCount = 0
    public private(set) var overlayLayerDrawCount = 0

    private var lastFrameOrigin: CGPoint = .zero
    private var lastBoundsSize: CGSize = .zero
    private var lastBackingScale: CGFloat = 0
    private var lastStaticOpaque: Bool?
    private var lastEDRState: (active: Bool, previewAsSDR: Bool, headroomTenths: Int)?
    private var isEDRActive = false
    private var activeEDRHeadroom: Float = 1.0

    #if DEBUG
    var staticLayerDynamicRangeForTesting: CALayer.DynamicRange { staticLayer.preferredDynamicRange }
    var staticLayerHeadroomForTesting: CGFloat { staticLayer.contentsHeadroom }
    var overlayLayerDynamicRangeForTesting: CALayer.DynamicRange { overlayLayer.preferredDynamicRange }
    var staticLayerContentsForTesting: CGImage? {
        if isEDRActive {
            staticLayer.displayIfNeeded()
        }
        guard let obj = staticLayer.contents else { return nil }
        let ref = obj as CFTypeRef
        guard CFGetTypeID(ref) == CGImage.typeID else { return nil }
        return unsafeDowncast(ref, to: CGImage.self)
    }
    #endif

    override init() {
        self.hostView = DualLayerCanvasHostView(frame: .zero)
        super.init()

        hostView.wantsLayer = true
        hostView.layer = CALayer()
        hostView.layer?.isGeometryFlipped = false
        hostView.layer?.backgroundColor = NSColor.clear.cgColor
        hostView.layer?.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]

        staticCanvasLayer.onDisplayHDR = { [weak self] _ in
            self?.refreshStaticHDRContents()
        }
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
            "opacity": NSNull(),
            "contentsFormat": NSNull(),
            "preferredDynamicRange": NSNull(),
            "contentsHeadroom": NSNull()
        ]
    }

    isolated deinit {
        tearDown()
    }

    func tearDown() {
        drawStatic = nil
        renderStaticHDRImage = nil
        drawOverlay = nil
        staticCanvasLayer.onDisplayHDR = nil
        staticLayer.contents = nil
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

    private func refreshStaticHDRContents() {
        guard isEDRActive,
              staticLayer.bounds.width > 0.5,
              staticLayer.bounds.height > 0.5 else {
            return
        }
        let scale = max(1.0, lastBackingScale == 0 ? 2.0 : lastBackingScale)
        guard let hdrImage = renderStaticHDRImage?(staticLayer.bounds, scale) else {
            return
        }
        staticLayerDrawCount += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        staticLayer.contents = hdrImage
        staticLayer.contentsGravity = .resize
        staticLayer.contentsScale = scale
        HDRDisplaySurfaceConfig.apply(
            to: staticLayer,
            isHDR: true,
            headroom: activeEDRHeadroom,
            previewAsSDR: false,
            displayEnabled: true
        )
        CATransaction.commit()
    }

    func syncDynamicRange(
        isHDR: Bool,
        headroom: Float,
        previewAsSDR: Bool,
        displayEnabled: Bool = HDRPolicy.current.allowsDisplay
    ) {
        HDRDisplaySurfaceConfig.apply(
            to: overlayLayer,
            isHDR: false,
            headroom: 1.0,
            previewAsSDR: true,
            displayEnabled: false
        )
        let active = displayEnabled
            && isHDR
            && !previewAsSDR
            && headroom.isFinite
            && headroom > HDRSurfaceMetadata.hdrPeakThreshold
        let nextState = (
            active: active,
            previewAsSDR: previewAsSDR,
            headroomTenths: active ? Int((headroom * 10).rounded()) : 0
        )
        if let last = lastEDRState,
           last.active == nextState.active,
           last.previewAsSDR == nextState.previewAsSDR,
           last.headroomTenths == nextState.headroomTenths {
            return
        }
        if active {
            isEDRActive = true
            activeEDRHeadroom = headroom
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            staticCanvasLayer.isHDRDisplayActive = true
            HDRDisplaySurfaceConfig.apply(
                to: staticLayer,
                isHDR: true,
                headroom: headroom,
                previewAsSDR: false,
                displayEnabled: true
            )
            CATransaction.commit()
            lastEDRState = nextState
            staticLayer.setNeedsDisplay()
        } else {
            let wasActive = isEDRActive
            isEDRActive = false
            activeEDRHeadroom = 1.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            staticCanvasLayer.isHDRDisplayActive = false
            if wasActive {
                staticLayer.contents = nil
            }
            HDRDisplaySurfaceConfig.apply(
                to: staticLayer,
                isHDR: isHDR,
                headroom: headroom,
                previewAsSDR: previewAsSDR,
                displayEnabled: displayEnabled
            )
            CATransaction.commit()
            lastEDRState = nextState
            staticLayer.setNeedsDisplay()
        }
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

    #if DEBUG
    func displayIfNeededForTesting() {
        staticLayer.displayIfNeeded()
        overlayLayer.displayIfNeeded()
    }
    #endif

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
