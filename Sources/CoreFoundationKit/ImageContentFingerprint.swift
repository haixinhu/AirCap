import CoreGraphics
import CryptoKit
import Foundation
import os

public struct CGImageContentFingerprint: Hashable, Sendable {
    public enum Identity: Hashable, Sendable {
        case session(UInt64)
        case sha256(String)
    }

    public let identity: Identity
    public let width: Int
    public let height: Int

    private init(identity: Identity, image: CGImage) {
        self.identity = identity
        width = image.width
        height = image.height
    }

    public static func forSession(_ image: CGImage) -> CGImageContentFingerprint {
        CGImageContentFingerprint(identity: .session(SessionTokenRegistry.token(for: image)), image: image)
    }

    public static func strong(_ image: CGImage) -> CGImageContentFingerprint? {
        guard let digest = canonicalPixelSHA256(image) else { return nil }
        return CGImageContentFingerprint(identity: .sha256(digest), image: image)
    }

    private static func canonicalPixelSHA256(_ image: CGImage) -> String? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow else { return nil }

        var pixels = [UInt8](repeating: 0, count: byteCount)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return SHA256.hash(data: pixels).map { String(format: "%02x", $0) }.joined()
    }
}

private enum SessionTokenRegistry {
    private final class WeakImage: @unchecked Sendable {
        weak var value: CGImage?

        init(_ value: CGImage) {
            self.value = value
        }
    }

    private struct Entry: @unchecked Sendable {
        let token: UInt64
        let image: WeakImage
    }

    private struct State: @unchecked Sendable {
        var nextToken: UInt64 = 1
        var entries: [ObjectIdentifier: Entry] = [:]
    }

    private static let lock = OSAllocatedUnfairLock(initialState: State())

    static func token(for image: CGImage) -> UInt64 {
        lock.withLock { state in
            let id = ObjectIdentifier(image)
            if let existing = state.entries[id], existing.image.value === image {
                return existing.token
            }

            if state.entries.count >= 64 {
                state.entries = state.entries.filter { $0.value.image.value != nil }
            }
            let token = state.nextToken
            state.nextToken &+= 1
            state.entries[id] = Entry(token: token, image: WeakImage(image))
            return token
        }
    }
}
