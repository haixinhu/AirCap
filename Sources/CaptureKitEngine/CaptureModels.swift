import CoreGraphics
import CoreFoundationKit
import Foundation

public struct CapturedImage: Sendable {
    public let image: CGImage
    public let scale: Double
    public let displayID: CGDirectDisplayID?
    public let sourceName: String
    public let elapsed: Duration?

    public init(
        image: CGImage,
        scale: Double,
        displayID: CGDirectDisplayID?,
        sourceName: String,
        elapsed: Duration?
    ) {
        self.image = image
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
    public let elapsed: Duration
}

public struct CaptureWindowDescriptor: Sendable {
    public let id: CGWindowID
    public let frame: ScreenRect
    public let title: String
    public let ownerName: String
}
