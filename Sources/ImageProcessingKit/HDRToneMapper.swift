import CoreFoundationKit
import CoreGraphics
import CoreImage
import Foundation
import os

public enum HDRToneMapper {
    private static let ciLock = OSAllocatedUnfairLock()
    private static let lutCacheLock = OSAllocatedUnfairLock<[Int: [UInt8]]>(initialState: [:])

    private static let displayP3: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    private static func opaqueLUT(for sourceHeadroom: Float) -> [UInt8] {
        let clampedHeadroom: Float = sourceHeadroom.isFinite ? max(1.0, sourceHeadroom) : 1.0
        let key = Int((clampedHeadroom * 100.0).rounded())
        if let cached = lutCacheLock.withLock({ $0[key] }) {
            return cached
        }
        let applyRolloff = clampedHeadroom > HDRSurfaceMetadata.hdrPeakThreshold
        let knee: Float = 0.8
        let invRange: Float = 1.0 / max(0.001, clampedHeadroom - knee)
        var table = [UInt8](repeating: 0, count: 0x7C00)
        for bits in 0..<0x7C00 {
            let value = Float(Float16(bitPattern: UInt16(bits)))
            table[bits] = encodeChannel(
                value,
                alpha: 1.0,
                alphaByte: 255,
                applyRolloff: applyRolloff,
                knee: knee,
                invRange: invRange
            )
        }
        let immutableTable = table
        lutCacheLock.withLock { cache in
            if cache.count >= 8 {
                cache.removeAll()
            }
            cache[key] = immutableTable
        }
        return immutableTable
    }

    public static func toneMapToSDRDisplayP3(
        _ image: CGImage,
        sourceHeadroom: Float? = nil
    ) -> CGImage? {
        let csName = image.colorSpace?.name as String?
        if !BitmapContextFactory.isHDRCandidate(image),
           image.bitsPerComponent == 8,
           csName == (CGColorSpace.displayP3 as String) {
            return image
        }

        let rawHeadroom = sourceHeadroom ?? image.contentHeadroom
        let effectiveSourceHeadroom: Float = rawHeadroom.isFinite ? max(1.0, rawHeadroom) : 1.0

        if let fastMapped = toneMapFloat16DisplayP3Fast(
            image,
            sourceHeadroom: effectiveSourceHeadroom
        ) {
            return fastMapped
        }

        if MetalRenderContext.shared.isMetalAvailable,
           let gpuMapped = toneMapViaCoreImage(
               image,
               sourceHeadroom: effectiveSourceHeadroom
           ) {
            return gpuMapped
        }

        return drawFallbackToSDRDisplayP3(image)
    }

    private static func toneMapViaCoreImage(
        _ image: CGImage,
        sourceHeadroom: Float
    ) -> CGImage? {
        let ciImage = CIImage(cgImage: image)
        guard !ciImage.extent.isEmpty else { return nil }
        guard let filter = CIFilter(
            name: "CIToneMapHeadroom",
            parameters: [
                kCIInputImageKey: ciImage,
                "inputSourceHeadroom": NSNumber(value: sourceHeadroom),
                "inputTargetHeadroom": NSNumber(value: Float(1.0))
            ]
        ),
        let output = filter.outputImage else {
            return nil
        }
        return ciLock.withLock {
            MetalRenderContext.shared.ciContext.createCGImage(
                output,
                from: ciImage.extent,
                format: .RGBA8,
                colorSpace: displayP3
            )
        }
    }

    private static func toneMapFloat16DisplayP3Fast(
        _ image: CGImage,
        sourceHeadroom: Float
    ) -> CGImage? {
        let csName = image.colorSpace?.name as String?
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let alphaInfo = image.alphaInfo
        guard image.bitsPerComponent == 16,
              image.bitsPerPixel == 64,
              image.bitmapInfo.contains(.floatComponents),
              (order == .byteOrder16Little || order.isEmpty),
              (alphaInfo == .premultipliedLast || alphaInfo == .last || alphaInfo == .noneSkipLast),
              csName == (CGColorSpace.extendedLinearDisplayP3 as String) else {
            return nil
        }
        let isNoneSkipLast = (alphaInfo == .noneSkipLast)
        let isPremultiplied = (alphaInfo == .premultipliedLast)

        let width = image.width
        let height = image.height
        let srcBPR = image.bytesPerRow
        guard width > 0, height > 0, srcBPR >= width * 8,
              let srcData = image.dataProvider?.data,
              let srcPtr = CFDataGetBytePtr(srcData) else {
            return nil
        }
        let (span, ov1) = (height - 1).multipliedReportingOverflow(by: srcBPR)
        let (minLen, ov2) = span.addingReportingOverflow(width * 8)
        guard !ov1, !ov2, CFDataGetLength(srcData) >= minLen else {
            return nil
        }

        let dstBPR = width * 4
        let dstBytes = dstBPR * height
        let dstRaw = UnsafeMutableRawPointer.allocate(byteCount: dstBytes, alignment: 64)
        let srcAddr = UInt(bitPattern: srcPtr)
        let dstAddr = UInt(bitPattern: dstRaw)
        let lut = opaqueLUT(for: sourceHeadroom)
        let applyRolloff = sourceHeadroom > HDRSurfaceMetadata.hdrPeakThreshold
        let knee: Float = 0.8
        let invRange: Float = 1.0 / max(0.001, sourceHeadroom - knee)
        let stripes = min(8, max(1, height))
        let rowEnd = dstBPR

        lut.withUnsafeBufferPointer { lutBuf in
            guard let lutBase = lutBuf.baseAddress else { return }
            let lutAddr = UInt(bitPattern: lutBase)
            DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                let y0 = (stripe * height) / stripes
                let y1 = ((stripe + 1) * height) / stripes
                let sBase = UnsafePointer<UInt8>(bitPattern: srcAddr)!
                let dBase = UnsafeMutablePointer<UInt8>(bitPattern: dstAddr)!
                let lPtr = UnsafePointer<UInt8>(bitPattern: lutAddr)!
                for y in y0..<y1 {
                    let srcRow = UnsafeRawPointer(sBase.advanced(by: y &* srcBPR))
                        .assumingMemoryBound(to: UInt16.self)
                    let dstRow = dBase.advanced(by: y &* dstBPR)
                    var si = 0
                    var di = 0
                    while di < rowEnd {
                        let aBits: UInt16 = isNoneSkipLast ? 0x3C00 : srcRow[si &+ 3]
                        if aBits == 0x3C00 {
                            let rB = srcRow[si]
                            let gB = srcRow[si &+ 1]
                            let bB = srcRow[si &+ 2]
                            dstRow[di] = rB < 0x7C00 ? lPtr[Int(rB)] : (rB == 0x7C00 ? 255 : 0)
                            dstRow[di &+ 1] = gB < 0x7C00 ? lPtr[Int(gB)] : (gB == 0x7C00 ? 255 : 0)
                            dstRow[di &+ 2] = bB < 0x7C00 ? lPtr[Int(bB)] : (bB == 0x7C00 ? 255 : 0)
                            dstRow[di &+ 3] = 255
                        } else {
                            let aRaw = Float(Float16(bitPattern: aBits))
                            let aClamped: Float = aRaw.isFinite ? max(0.0, min(1.0, aRaw)) : 0.0
                            if aClamped <= 0 {
                                dstRow[di] = 0
                                dstRow[di &+ 1] = 0
                                dstRow[di &+ 2] = 0
                                dstRow[di &+ 3] = 0
                            } else {
                                let invA: Float = (isPremultiplied && aClamped < 1.0) ? (1.0 / aClamped) : 1.0
                                let rRaw = Float(Float16(bitPattern: srcRow[si])) * invA
                                let gRaw = Float(Float16(bitPattern: srcRow[si &+ 1])) * invA
                                let bRaw = Float(Float16(bitPattern: srcRow[si &+ 2])) * invA
                                let aByte = UInt8(max(0, min(255, Int((aClamped * 255.0 + 0.5).rounded(.down)))))
                                dstRow[di] = encodeChannel(rRaw, alpha: aClamped, alphaByte: aByte, applyRolloff: applyRolloff, knee: knee, invRange: invRange)
                                dstRow[di &+ 1] = encodeChannel(gRaw, alpha: aClamped, alphaByte: aByte, applyRolloff: applyRolloff, knee: knee, invRange: invRange)
                                dstRow[di &+ 2] = encodeChannel(bRaw, alpha: aClamped, alphaByte: aByte, applyRolloff: applyRolloff, knee: knee, invRange: invRange)
                                dstRow[di &+ 3] = aByte
                            }
                        }
                        si &+= 4
                        di &+= 4
                    }
                }
            }
        }
        _ = srcData

        guard let provider = CGDataProvider(
            dataInfo: dstRaw,
            data: dstRaw,
            size: dstBytes,
            releaseData: { info, _, _ in info?.deallocate() }
        ) else {
            dstRaw.deallocate()
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstBPR,
            space: displayP3,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    @inline(__always)
    private static func encodeChannel(
        _ value: Float,
        alpha: Float,
        alphaByte: UInt8,
        applyRolloff: Bool,
        knee: Float,
        invRange: Float
    ) -> UInt8 {
        if value.isInfinite { return value > 0 ? alphaByte : 0 }
        guard !value.isNaN, value > 0 else { return 0 }
        let mapped: Float
        if !applyRolloff {
            mapped = min(1.0, value)
        } else if value <= knee {
            mapped = value
        } else {
            let t = min(1.0, max(0.0, (value - knee) * invRange))
            mapped = min(1.0, knee + (1.0 - knee) * (t * (2.0 - t)))
        }
        let encoded: Float = mapped <= 0.0031308
            ? mapped * 12.92
            : 1.055 * powf(mapped, 1.0 / 2.4) - 0.055
        let premultiplied = alpha < 1.0 ? encoded * alpha : encoded
        let byte = UInt8(max(0, min(255, Int((premultiplied * 255.0 + 0.5).rounded(.down)))))
        return min(byte, alphaByte)
    }

    private static func drawFallbackToSDRDisplayP3(_ image: CGImage) -> CGImage? {
        guard let ctx = BitmapContextFactory.makeContext(
            width: image.width,
            height: image.height,
            precision: .sdr8Bit,
            colorSpace: displayP3
        ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }
}
