import CoreGraphics
import CoreFoundationKit
import Foundation

public struct CapturedImage: Sendable {
    public let image: CGImage
    public let sdrReferenceImage: CGImage?
    public let hdrMetadata: HDRSurfaceMetadata
    public let scale: Double
    public let displayID: CGDirectDisplayID?
    public let sourceName: String
    public let elapsed: Duration?

    public var isHDR: Bool { hdrMetadata.isHDR }
    public var sdrImage: CGImage { sdrReferenceImage ?? image }

    public init(
        image: CGImage,
        scale: Double,
        displayID: CGDirectDisplayID?,
        sourceName: String,
        elapsed: Duration?,
        sdrReferenceImage: CGImage? = nil,
        hdrMetadata: HDRSurfaceMetadata = .sdr
    ) {
        self.image = image
        self.sdrReferenceImage = sdrReferenceImage
        self.hdrMetadata = hdrMetadata
        self.scale = scale
        self.displayID = displayID
        self.sourceName = sourceName
        self.elapsed = elapsed
    }
}

public struct DisplaySnapshot: Sendable {
    public let displayID: CGDirectDisplayID
    public let cgFrame: ScreenRect
    public let scale: Double
    public let image: CGImage
    public let sdrReferenceImage: CGImage?
    public let hdrMetadata: HDRSurfaceMetadata
    public let elapsed: Duration

    public var isHDR: Bool { hdrMetadata.isHDR }
    public var sdrImage: CGImage { sdrReferenceImage ?? image }

    public init(
        displayID: CGDirectDisplayID,
        cgFrame: ScreenRect,
        scale: Double,
        image: CGImage,
        elapsed: Duration,
        sdrReferenceImage: CGImage? = nil,
        hdrMetadata: HDRSurfaceMetadata = .sdr
    ) {
        self.displayID = displayID
        self.cgFrame = cgFrame
        self.scale = scale
        self.image = image
        self.sdrReferenceImage = sdrReferenceImage
        self.hdrMetadata = hdrMetadata
        self.elapsed = elapsed
    }
}

public struct CaptureWindowDescriptor: Sendable {
    public let id: CGWindowID
    public let frame: ScreenRect
    public let title: String
    public let ownerName: String
}
