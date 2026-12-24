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
        if let cached = StrongDigestCache.digest(for: image) {
            return CGImageContentFingerprint(identity: .sha256(cached), image: image)
        }
        guard let digest = canonicalPixelSHA256(image) else { return nil }
        StrongDigestCache.store(digest, for: image)
        return CGImageContentFingerprint(identity: .sha256(digest), image: image)
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hexString(from digest: SHA256Digest) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func canonicalPixelSHA256(_ image: CGImage) -> String? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let (pixelCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow else { return nil }

        let rowBytes = width &* 4
        if image.bitsPerComponent == 8,
           image.bitsPerPixel == 32,
           image.colorSpace?.name == CGColorSpace.sRGB,
           image.alphaInfo == .premultipliedLast,
           image.bitmapInfo.intersection(.byteOrderMask).isEmpty,
           let providerData = image.dataProvider?.data,
           let ptr = CFDataGetBytePtr(providerData) {
            let length = CFDataGetLength(providerData)
            let bpr = image.bytesPerRow
            if bpr == rowBytes, length >= byteCount {
                let raw = UnsafeRawBufferPointer(start: ptr, count: byteCount)
                return hexString(from: SHA256.hash(data: raw))
            } else if bpr > rowBytes {
                let (span, ov1) = (height - 1).multipliedReportingOverflow(by: bpr)
                let (minLen, ov2) = span.addingReportingOverflow(rowBytes)
                if !ov1, !ov2, length >= minLen {
                    var hasher = SHA256()
                    for y in 0..<height {
                        let rowPtr = UnsafeRawBufferPointer(start: ptr.advanced(by: y &* bpr), count: rowBytes)
                        hasher.update(bufferPointer: rowPtr)
                    }
                    return hexString(from: hasher.finalize())
                }
            }
        }

        var pixels = [UInt8](repeating: 0, count: byteCount)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: rowBytes,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return hexString(from: SHA256.hash(data: pixels))
    }
}

private final class WeakCGImage: @unchecked Sendable {
    weak var value: CGImage?

    init(_ value: CGImage) {
        self.value = value
    }
}

private enum SessionTokenRegistry {
    private struct Entry: @unchecked Sendable {
        let token: UInt64
        let image: WeakCGImage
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
            state.entries[id] = Entry(token: token, image: WeakCGImage(image))
            return token
        }
    }
}

private enum StrongDigestCache {
    private struct Entry: @unchecked Sendable {
        let digest: String
        let image: WeakCGImage
        var stamp: UInt64
    }

    private struct State: @unchecked Sendable {
        var entries: [ObjectIdentifier: Entry] = [:]
        var clock: UInt64 = 0
    }

    private static let lock = OSAllocatedUnfairLock(initialState: State())
    private static let pruneThreshold = 64
    private static let maxEntries = 128

    static func digest(for image: CGImage) -> String? {
        lock.withLock { state in
            let id = ObjectIdentifier(image)
            guard var entry = state.entries[id], entry.image.value === image else {
                return nil
            }
            state.clock &+= 1
            entry.stamp = state.clock
            state.entries[id] = entry
            return entry.digest
        }
    }

    static func store(_ digest: String, for image: CGImage) {
        lock.withLock { state in
            if state.entries.count >= pruneThreshold {
                state.entries = state.entries.filter { $0.value.image.value != nil }
            }
            if state.entries.count >= maxEntries,
               let oldest = state.entries.min(by: { $0.value.stamp < $1.value.stamp })?.key {
                state.entries.removeValue(forKey: oldest)
            }
            state.clock &+= 1
            state.entries[ObjectIdentifier(image)] = Entry(
                digest: digest,
                image: WeakCGImage(image),
                stamp: state.clock
            )
        }
    }
}
