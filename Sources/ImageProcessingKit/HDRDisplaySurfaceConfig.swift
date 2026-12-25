import AppKit
import CoreFoundationKit
import CoreGraphics
import QuartzCore

public enum HDRDisplaySurfaceConfig {
    public static func effectiveHeadroom(
        for image: CGImage,
        metadata: HDRSurfaceMetadata? = nil
    ) -> Float {
        if let metadata, metadata.isHDR {
            return max(1.0, max(metadata.contentHeadroom, metadata.peakLinear))
        }
        if image.contentHeadroom.isFinite && image.contentHeadroom > HDRSurfaceMetadata.hdrPeakThreshold {
            return image.contentHeadroom
        }
        if BitmapContextFactory.isHDRCandidate(image) {
            let inspected = HDRImageInspector.inspect(image)
            return inspected.isHDR ? max(1.0, max(inspected.contentHeadroom, inspected.peakLinear)) : 1.0
        }
        return 1.0
    }

    @MainActor
    public static func apply(
        to layer: CALayer,
        isHDR: Bool,
        headroom: Float,
        previewAsSDR: Bool = false,
        displayEnabled: Bool = HDRPolicy.current.allowsDisplay
    ) {
        let enableEDR = displayEnabled
            && isHDR
            && !previewAsSDR
            && headroom.isFinite
            && headroom > HDRSurfaceMetadata.hdrPeakThreshold
        if enableEDR {
            layer.contentsFormat = .RGBA16Float
            layer.preferredDynamicRange = .high
            layer.contentsHeadroom = CGFloat(headroom)
        } else {
            layer.contentsFormat = .automatic
            layer.preferredDynamicRange = .standard
            layer.contentsHeadroom = 0
        }
    }

    @MainActor
    public static func screenEDRInfo(for window: NSWindow?) -> (currentEDR: Double, potentialEDR: Double) {
        guard let screen = window?.screen ?? NSScreen.main ?? NSScreen.screens.first else {
            return (1.0, 1.0)
        }
        let cur = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
        let pot = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        return (
            currentEDR: cur.isFinite ? max(1.0, cur) : 1.0,
            potentialEDR: pot.isFinite ? max(1.0, pot) : 1.0
        )
    }
}
