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

public struct LastCaptureRegion: Codable, Sendable {
    public let displayID: CGDirectDisplayID
    public let localRect: ScreenRect
}

public enum LastRegionStore {
    private static let key = "lastCaptureRegion"

    public static func save(_ region: LastCaptureRegion) {
        if let data = try? JSONEncoder().encode(region) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    public static func load() -> LastCaptureRegion? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(LastCaptureRegion.self, from: data)
    }
}
