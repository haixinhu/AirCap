import CoreGraphics
import Foundation
import os

public struct HDRPolicy: Sendable, Equatable {
    public static let killSwitchKey = "AIRCAP_HDR_KILL_SWITCH"

    public let isEnabled: Bool
    public let allowsCapture: Bool
    public let allowsRender: Bool
    public let allowsDisplay: Bool
    public let allowsExport: Bool
    public let allowsMetalBackdrop: Bool

    public init(
        isEnabled: Bool,
        allowsCapture: Bool,
        allowsRender: Bool,
        allowsDisplay: Bool,
        allowsExport: Bool,
        allowsMetalBackdrop: Bool
    ) {
        self.isEnabled = isEnabled
        self.allowsCapture = allowsCapture
        self.allowsRender = allowsRender
        self.allowsDisplay = allowsDisplay
        self.allowsExport = allowsExport
        self.allowsMetalBackdrop = allowsMetalBackdrop
    }

    public static let disabled = HDRPolicy(
        isEnabled: false,
        allowsCapture: false,
        allowsRender: false,
        allowsDisplay: false,
        allowsExport: false,
        allowsMetalBackdrop: false
    )

    @TaskLocal internal static var scopedOverrides: [String: Bool] = [:]

    private static let runtimeDefaultsLock = OSAllocatedUnfairLock(initialState: [String: Bool]())

    public static var isKillSwitchEngaged: Bool {
        resolveFlag(killSwitchKey, environment: ProcessInfo.processInfo.environment) ?? false
    }

    public static var current: HDRPolicy {
        resolve(environment: ProcessInfo.processInfo.environment)
    }

    public static func resolve(environment: [String: String]) -> HDRPolicy {
        if resolveFlag(killSwitchKey, environment: environment) == true {
            return .disabled
        }
        let pipeline = resolveFlag(HDRFeatureFlags.pipelineKey, environment: environment) ?? false
        return HDRPolicy(
            isEnabled: pipeline,
            allowsCapture: resolveFlag(HDRFeatureFlags.captureKey, environment: environment) ?? pipeline,
            allowsRender: resolveFlag(HDRFeatureFlags.renderKey, environment: environment) ?? pipeline,
            allowsDisplay: resolveFlag(HDRFeatureFlags.displayKey, environment: environment) ?? pipeline,
            allowsExport: resolveFlag(HDRFeatureFlags.exportKey, environment: environment) ?? pipeline,
            allowsMetalBackdrop: resolveFlag(HDRFeatureFlags.metalBackdropKey, environment: environment) ?? pipeline
        )
    }

    public static func setRuntimeEnabled(_ enabled: Bool?) {
        setRuntimeDefault(enabled, forKey: HDRFeatureFlags.pipelineKey)
    }

    public static func setRuntimeMetalBackdropEnabled(_ enabled: Bool?) {
        setRuntimeDefault(enabled, forKey: HDRFeatureFlags.metalBackdropKey)
    }

    internal static func setRuntimeDefault(_ value: Bool?, forKey key: String) {
        runtimeDefaultsLock.withLock { state in
            if let value {
                state[key] = value
            } else {
                state.removeValue(forKey: key)
            }
        }
    }

    public static func clearRuntimeDefaults() {
        runtimeDefaultsLock.withLock { $0.removeAll() }
    }

    public static func withKillSwitch<T>(
        _ engaged: Bool,
        operation: () throws -> T
    ) rethrows -> T {
        var merged = mergedOverrides()
        merged[killSwitchKey] = engaged
        return try $scopedOverrides.withValue(merged) {
            try HDRFeatureFlags.$overrides.withValue(merged, operation: operation)
        }
    }

    nonisolated(nonsending) public static func withKillSwitch<T: Sendable>(
        _ engaged: Bool,
        operation: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        var merged = mergedOverrides()
        merged[killSwitchKey] = engaged
        return try await $scopedOverrides.withValue(merged) {
            try await HDRFeatureFlags.$overrides.withValue(merged, operation: operation)
        }
    }

    internal static func mergedOverrides() -> [String: Bool] {
        var merged = HDRFeatureFlags.overrides
        for (key, value) in scopedOverrides {
            merged[key] = value
        }
        return merged
    }

    private static func resolveFlag(_ key: String, environment: [String: String]) -> Bool? {
        if let overridden = scopedOverrides[key] ?? HDRFeatureFlags.overrides[key] {
            return overridden
        }
        if let raw = environment[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() {
            switch raw {
            case "1", "true", "yes":
                return true
            case "0", "false", "no":
                return false
            default:
                break
            }
        }
        return runtimeDefaultsLock.withLock { $0[key] }
    }
}

/// Backward-compatible shim bridged to `HDRPolicy`.
/// Production code outside this file must query `HDRPolicy.current` / `HDRPolicy.withKillSwitch`.
public enum HDRFeatureFlags: Sendable {
    public static let pipelineKey = "AIRCAP_HDR_PIPELINE"
    public static let captureKey = "AIRCAP_HDR_CAPTURE"
    public static let renderKey = "AIRCAP_HDR_RENDER"
    public static let displayKey = "AIRCAP_HDR_DISPLAY"
    public static let exportKey = "AIRCAP_HDR_EXPORT"
    public static let metalBackdropKey = "AIRCAP_HDR_METAL_BACKDROP"

    @TaskLocal public static var overrides: [String: Bool] = [:]

    public static func setRuntimeDefault(_ value: Bool?, forKey key: String) {
        HDRPolicy.setRuntimeDefault(value, forKey: key)
    }

    public static func clearRuntimeDefaults() {
        HDRPolicy.clearRuntimeDefaults()
    }

    public static var pipelineEnabled: Bool { HDRPolicy.current.isEnabled }
    public static var captureEnabled: Bool { HDRPolicy.current.allowsCapture }
    public static var renderEnabled: Bool { HDRPolicy.current.allowsRender }
    public static var displayEnabled: Bool { HDRPolicy.current.allowsDisplay }
    public static var exportEnabled: Bool { HDRPolicy.current.allowsExport }
    public static var metalBackdropEnabled: Bool { HDRPolicy.current.allowsMetalBackdrop }

    public static func withOverrides<T>(
        _ values: [String: Bool],
        operation: () throws -> T
    ) rethrows -> T {
        var merged = HDRPolicy.mergedOverrides()
        for (key, value) in values {
            merged[key] = value
        }
        return try HDRPolicy.$scopedOverrides.withValue(merged) {
            try $overrides.withValue(merged, operation: operation)
        }
    }

    nonisolated(nonsending) public static func withOverrides<T: Sendable>(
        _ values: [String: Bool],
        operation: nonisolated(nonsending) () async throws -> T
    ) async rethrows -> T {
        var merged = HDRPolicy.mergedOverrides()
        for (key, value) in values {
            merged[key] = value
        }
        return try await HDRPolicy.$scopedOverrides.withValue(merged) {
            try await $overrides.withValue(merged, operation: operation)
        }
    }
}

public struct HDRSurfaceMetadata: Sendable, Equatable, Codable {
    public static let hdrPeakThreshold: Float = 1.02

    public let contentHeadroom: Float
    public let peakLinear: Float
    public let bitsPerComponent: Int
    public let isFloatComponents: Bool
    public let colorSpaceName: String?

    public init(
        contentHeadroom: Float,
        peakLinear: Float,
        bitsPerComponent: Int,
        isFloatComponents: Bool,
        colorSpaceName: String?
    ) {
        self.contentHeadroom = contentHeadroom
        self.peakLinear = peakLinear
        self.bitsPerComponent = bitsPerComponent
        self.isFloatComponents = isFloatComponents
        self.colorSpaceName = colorSpaceName
    }

    public var isHDR: Bool { peakLinear > Self.hdrPeakThreshold }

    public var peakEV: Double {
        peakLinear > 1.0 ? log2(Double(peakLinear)) : 0.0
    }

    public static let sdr = HDRSurfaceMetadata(
        contentHeadroom: 1.0,
        peakLinear: 1.0,
        bitsPerComponent: 8,
        isFloatComponents: false,
        colorSpaceName: CGColorSpace.displayP3 as String
    )
}

public enum BitmapPixelPrecision: Sendable, Equatable {
    case sdr8Bit
    case hdrFloat16
}

public enum BitmapContextFactory {
    public static let extendedLinearDisplayP3: CGColorSpace =
        CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.displayP3)
            ?? CGColorSpaceCreateDeviceRGB()

    private static let srgbSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let deviceRGBName = CGColorSpaceCreateDeviceRGB().name as String?

    private static let hdrColorSpaceNames: Set<String> = [
        CGColorSpace.extendedLinearDisplayP3 as String,
        CGColorSpace.extendedDisplayP3 as String,
        CGColorSpace.extendedLinearSRGB as String,
        CGColorSpace.extendedSRGB as String,
        CGColorSpace.itur_2100_PQ as String,
        CGColorSpace.itur_2100_HLG as String
    ]

    public static func isHDRCandidate(_ image: CGImage) -> Bool {
        if image.bitsPerComponent >= 10 { return true }
        if image.bitmapInfo.contains(.floatComponents) { return true }
        if image.contentHeadroom > 1.01 { return true }
        if let csName = image.colorSpace?.name as String?, hdrColorSpaceNames.contains(csName) {
            return true
        }
        return false
    }

    public static func resolvedPrecision(
        for image: CGImage,
        metadata: HDRSurfaceMetadata? = nil,
        forceHDR: Bool = false
    ) -> BitmapPixelPrecision {
        guard forceHDR || HDRPolicy.current.allowsRender else {
            return .sdr8Bit
        }
        if metadata?.isHDR == true || isHDRCandidate(image) {
            return .hdrFloat16
        }
        return .sdr8Bit
    }

    public static func makeContext(
        width: Int,
        height: Int,
        precision: BitmapPixelPrecision,
        colorSpace: CGColorSpace? = nil,
        alphaInfo: CGImageAlphaInfo = .premultipliedLast
    ) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        switch precision {
        case .sdr8Bit:
            let resolvedSpace: CGColorSpace
            if let colorSpace,
               colorSpace.model == .rgb,
               colorSpace.supportsOutput,
               (colorSpace.name as String?) != deviceRGBName {
                resolvedSpace = colorSpace
            } else {
                resolvedSpace = srgbSpace
            }
            return CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: resolvedSpace,
                bitmapInfo: alphaInfo.rawValue
            )
        case .hdrFloat16:
            let bitmapInfo = alphaInfo.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
            return CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 16,
                bytesPerRow: width * 8,
                space: extendedLinearDisplayP3,
                bitmapInfo: bitmapInfo
            )
        }
    }

    public static func attachingHeadroom(_ headroom: Float, to image: CGImage) -> CGImage {
        guard headroom > 1.001,
              let provider = image.dataProvider,
              let cs = image.colorSpace else {
            return image
        }
        return CGImage(
            headroom: headroom,
            width: image.width,
            height: image.height,
            bitsPerComponent: image.bitsPerComponent,
            bitsPerPixel: image.bitsPerPixel,
            bytesPerRow: image.bytesPerRow,
            space: cs,
            bitmapInfo: image.bitmapInfo,
            provider: provider,
            decode: image.decode,
            shouldInterpolate: image.shouldInterpolate,
            intent: image.renderingIntent
        ) ?? image
    }

    public static func makeCGImage(from context: CGContext, headroom: Float? = nil) -> CGImage? {
        guard let raw = context.makeImage() else { return nil }
        if let headroom, headroom > 1.001 {
            return attachingHeadroom(headroom, to: raw)
        }
        return raw
    }

    public static func resolvedSDRColorSpace(for image: CGImage) -> CGColorSpace {
        if let cs = image.colorSpace, cs.model == .rgb, cs.supportsOutput, (cs.name as String?) != deviceRGBName {
            if let name = cs.name as String? {
                if name == (CGColorSpace.extendedLinearDisplayP3 as String)
                    || name == (CGColorSpace.extendedDisplayP3 as String)
                    || name == (CGColorSpace.itur_2100_PQ as String)
                    || name == (CGColorSpace.itur_2100_HLG as String) {
                    return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
                }
                if name == (CGColorSpace.extendedLinearSRGB as String)
                    || name == (CGColorSpace.extendedSRGB as String) {
                    return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
                }
            }
            return cs
        }
        return srgbSpace
    }

    public static func parallelMemcpy(dst: UnsafeMutableRawPointer, src: UnsafeRawPointer, count: Int) {
        if count >= 2_000_000 {
            let dAddr = UInt(bitPattern: dst)
            let sAddr = UInt(bitPattern: src)
            DispatchQueue.concurrentPerform(iterations: 8) { stripe in
                let o0 = (stripe * count) / 8
                let o1 = ((stripe + 1) * count) / 8
                memcpy(
                    UnsafeMutableRawPointer(bitPattern: dAddr)!.advanced(by: o0),
                    UnsafeRawPointer(bitPattern: sAddr)!.advanced(by: o0),
                    o1 - o0
                )
            }
        } else {
            memcpy(dst, src, count)
        }
    }
}
