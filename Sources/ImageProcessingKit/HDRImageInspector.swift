import CoreFoundationKit
import CoreGraphics
import CoreImage
import Foundation
import os

public enum HDRImageInspector {
    private static let ciRenderLock = OSAllocatedUnfairLock()

    private struct RawByteBox: @unchecked Sendable {
        let ptr: UnsafePointer<UInt8>
    }

    private struct StripeMaxBox: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<UInt16>
    }

    public static func inspect(_ image: CGImage) -> HDRSurfaceMetadata {
        let csName = image.colorSpace?.name as String?
        if !BitmapContextFactory.isHDRCandidate(image) {
            return HDRSurfaceMetadata(
                contentHeadroom: 1.0,
                peakLinear: 1.0,
                bitsPerComponent: image.bitsPerComponent,
                isFloatComponents: false,
                colorSpaceName: csName
            )
        }

        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let alphaInfo = image.alphaInfo
        let isFloat16Linear = image.bitsPerComponent == 16
            && image.bitsPerPixel == 64
            && image.bitmapInfo.contains(.floatComponents)
            && (order == .byteOrder16Little || order.isEmpty)
            && (alphaInfo == .premultipliedLast || alphaInfo == .last || alphaInfo == .noneSkipLast)
            && (csName == (CGColorSpace.extendedLinearDisplayP3 as String)
                || csName == (CGColorSpace.extendedLinearSRGB as String))

        let isPQ16 = !isFloat16Linear
            && image.bitsPerComponent == 16
            && image.bitsPerPixel == 64
            && !image.bitmapInfo.contains(.floatComponents)
            && csName == (CGColorSpace.itur_2100_PQ as String)

        let peakLinear: Float
        if isFloat16Linear, let scanned = scanFloat16PeakLinear(image) {
            peakLinear = scanned
        } else if isPQ16, let scanned = scanPQ16PeakLinear(image) {
            peakLinear = scanned
        } else {
            peakLinear = measurePeakViaCIAreaMaximum(image)
        }

        let safePeak = peakLinear.isFinite ? max(0.0, peakLinear) : 0.0
        let existingHeadroom = image.contentHeadroom.isFinite ? max(1.0, image.contentHeadroom) : 1.0
        let effectiveHeadroom = max(
            existingHeadroom,
            safePeak > HDRSurfaceMetadata.hdrPeakThreshold ? safePeak : 1.0
        )
        return HDRSurfaceMetadata(
            contentHeadroom: effectiveHeadroom,
            peakLinear: safePeak,
            bitsPerComponent: image.bitsPerComponent,
            isFloatComponents: image.bitmapInfo.contains(.floatComponents),
            colorSpaceName: csName
        )
    }

    private static let pqEOTFLUT: [Float] = {
        let m1 = 2610.0 / 16384.0
        let m2 = (2523.0 / 4096.0) * 128.0
        let invM1 = 1.0 / m1
        let invM2 = 1.0 / m2
        let c1 = 3424.0 / 4096.0
        let c2 = (2413.0 / 4096.0) * 32.0
        let c3 = (2392.0 / 4096.0) * 32.0
        let scale = 10000.0 / 203.0
        var table = [Float](repeating: 0, count: 65_536)
        for code in 1..<65_536 {
            let e = Double(code) / 65_535.0
            let p = pow(e, invM2)
            let num = max(0.0, p - c1)
            let den = max(1e-12, c2 - c3 * p)
            table[code] = Float(scale * pow(num / den, invM1))
        }
        return table
    }()

    private static func scanFloat16PeakLinear(_ image: CGImage) -> Float? {
        let width = image.width
        let height = image.height
        let bpr = image.bytesPerRow
        guard width > 0, height > 0, bpr >= width * 8,
              let data = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else {
            return nil
        }
        let (span, ov1) = (height - 1).multipliedReportingOverflow(by: bpr)
        let (minLen, ov2) = span.addingReportingOverflow(width * 8)
        guard !ov1, !ov2, CFDataGetLength(data) >= minLen else {
            return nil
        }

        let stripes = min(8, max(1, height))
        let maxPtr = UnsafeMutablePointer<UInt16>.allocate(capacity: stripes)
        maxPtr.initialize(repeating: 0, count: stripes)
        defer {
            maxPtr.deinitialize(count: stripes)
            maxPtr.deallocate()
        }
        let rawBox = RawByteBox(ptr: ptr)
        let outBox = StripeMaxBox(ptr: maxPtr)
        let vecCount = (width &* 4) / 8
        let hasOddPixel = (width & 1) != 0
        let oddStart = (width &- 1) &* 4

        DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
            let y0 = (stripe * height) / stripes
            let y1 = ((stripe + 1) * height) / stripes
            let rgbMask = SIMD8<UInt16>(0xFFFF, 0xFFFF, 0xFFFF, 0, 0xFFFF, 0xFFFF, 0xFFFF, 0)
            let infMask = SIMD8<UInt16>(repeating: 0x7C00)
            let zero = SIMD8<UInt16>.zero
            var a0 = zero
            var a1 = zero
            var a2 = zero
            var a3 = zero
            var scalarTail: UInt16 = 0

            for y in y0..<y1 {
                let row = UnsafeRawPointer(rawBox.ptr.advanced(by: y &* bpr))
                var v = 0
                while v &+ 3 < vecCount {
                    // For IEEE-754 binary16, bit patterns in 0..<0x7C00 are non-negative finite
                    // values ordered monotonically by integer comparison; negative (>=0x8000) and
                    // Inf/NaN (0x7C00..<0x8000) are zeroed branchlessly.
                    let v0 = row.loadUnaligned(fromByteOffset: v &* 16, as: SIMD8<UInt16>.self) & rgbMask
                    let v1 = row.loadUnaligned(fromByteOffset: (v &+ 1) &* 16, as: SIMD8<UInt16>.self) & rgbMask
                    let v2 = row.loadUnaligned(fromByteOffset: (v &+ 2) &* 16, as: SIMD8<UInt16>.self) & rgbMask
                    let v3 = row.loadUnaligned(fromByteOffset: (v &+ 3) &* 16, as: SIMD8<UInt16>.self) & rgbMask
                    a0 = pointwiseMax(a0, v0.replacing(with: zero, where: v0 .>= infMask))
                    a1 = pointwiseMax(a1, v1.replacing(with: zero, where: v1 .>= infMask))
                    a2 = pointwiseMax(a2, v2.replacing(with: zero, where: v2 .>= infMask))
                    a3 = pointwiseMax(a3, v3.replacing(with: zero, where: v3 .>= infMask))
                    v &+= 4
                }
                while v < vecCount {
                    let vx = row.loadUnaligned(fromByteOffset: v &* 16, as: SIMD8<UInt16>.self) & rgbMask
                    a0 = pointwiseMax(a0, vx.replacing(with: zero, where: vx .>= infMask))
                    v &+= 1
                }
                if hasOddPixel {
                    let row16 = row.assumingMemoryBound(to: UInt16.self)
                    let r = row16[oddStart]
                    let g = row16[oddStart &+ 1]
                    let b = row16[oddStart &+ 2]
                    if r < 0x7C00 && r > scalarTail { scalarTail = r }
                    if g < 0x7C00 && g > scalarTail { scalarTail = g }
                    if b < 0x7C00 && b > scalarTail { scalarTail = b }
                }
            }
            let combined = pointwiseMax(pointwiseMax(a0, a1), pointwiseMax(a2, a3)).max()
            outBox.ptr[stripe] = max(combined, scalarTail)
        }

        var globalMax: UInt16 = 0
        for stripe in 0..<stripes where maxPtr[stripe] > globalMax {
            globalMax = maxPtr[stripe]
        }
        _ = data
        return Float(Float16(bitPattern: globalMax))
    }

    private struct StripeFloatBox: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<Float>
    }

    private static func scanPQ16PeakLinear(_ image: CGImage) -> Float? {
        let alpha = image.alphaInfo
        guard alpha == .premultipliedLast || alpha == .last || alpha == .noneSkipLast else {
            return nil
        }
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let isBigEndian: Bool
        if order == .byteOrder16Big {
            isBigEndian = true
        } else if order == .byteOrder16Little || order.isEmpty {
            isBigEndian = false
        } else {
            return nil
        }
        let isPremultiplied = (alpha == .premultipliedLast)

        let width = image.width
        let height = image.height
        let bpr = image.bytesPerRow
        guard width > 0, height > 0, bpr >= width * 8,
              let data = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else {
            return nil
        }
        let (span, ov1) = (height - 1).multipliedReportingOverflow(by: bpr)
        let (minLen, ov2) = span.addingReportingOverflow(width * 8)
        guard !ov1, !ov2, CFDataGetLength(data) >= minLen else {
            return nil
        }

        let stripes = min(8, max(1, height))
        let maxPtr = UnsafeMutablePointer<UInt16>.allocate(capacity: stripes)
        maxPtr.initialize(repeating: 0, count: stripes)
        defer {
            maxPtr.deinitialize(count: stripes)
            maxPtr.deallocate()
        }
        let rawBox = RawByteBox(ptr: ptr)
        let outBox = StripeMaxBox(ptr: maxPtr)
        let vecCount = (width &* 4) / 8
        let hasOddPixel = (width & 1) != 0
        let oddStart = (width &- 1) &* 4

        // Pass 1: exact 8-core branchless SIMD8<UInt16> max across RGB channels.
        DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
            let y0 = (stripe * height) / stripes
            let y1 = ((stripe + 1) * height) / stripes
            let rgbMask = SIMD8<UInt16>(0xFFFF, 0xFFFF, 0xFFFF, 0, 0xFFFF, 0xFFFF, 0xFFFF, 0)
            var a0 = SIMD8<UInt16>.zero
            var a1 = SIMD8<UInt16>.zero
            var scalarTail: UInt16 = 0
            for y in y0..<y1 {
                let row = UnsafeRawPointer(rawBox.ptr.advanced(by: y &* bpr))
                var v = 0
                while v &+ 1 < vecCount {
                    var v0 = row.loadUnaligned(fromByteOffset: v &* 16, as: SIMD8<UInt16>.self)
                    var v1 = row.loadUnaligned(fromByteOffset: (v &+ 1) &* 16, as: SIMD8<UInt16>.self)
                    if isBigEndian {
                        v0 = (v0 &<< 8) | (v0 &>> 8)
                        v1 = (v1 &<< 8) | (v1 &>> 8)
                    }
                    a0 = pointwiseMax(a0, v0 & rgbMask)
                    a1 = pointwiseMax(a1, v1 & rgbMask)
                    v &+= 2
                }
                while v < vecCount {
                    var vx = row.loadUnaligned(fromByteOffset: v &* 16, as: SIMD8<UInt16>.self)
                    if isBigEndian {
                        vx = (vx &<< 8) | (vx &>> 8)
                    }
                    a0 = pointwiseMax(a0, vx & rgbMask)
                    v &+= 1
                }
                if hasOddPixel {
                    let row16 = row.assumingMemoryBound(to: UInt16.self)
                    let r = isBigEndian ? UInt16(bigEndian: row16[oddStart]) : row16[oddStart]
                    let g = isBigEndian ? UInt16(bigEndian: row16[oddStart &+ 1]) : row16[oddStart &+ 1]
                    let b = isBigEndian ? UInt16(bigEndian: row16[oddStart &+ 2]) : row16[oddStart &+ 2]
                    if r > scalarTail { scalarTail = r }
                    if g > scalarTail { scalarTail = g }
                    if b > scalarTail { scalarTail = b }
                }
            }
            outBox.ptr[stripe] = max(pointwiseMax(a0, a1).max(), scalarTail)
        }

        var globalMaxU16: UInt16 = 0
        for stripe in 0..<stripes where maxPtr[stripe] > globalMaxU16 {
            globalMaxU16 = maxPtr[stripe]
        }

        let lut = pqEOTFLUT
        let baseLinear = lut[Int(globalMaxU16)]
        // Rec.2020 -> Display P3 max positive matrix coefficient is ~1.3436.
        if !isPremultiplied && baseLinear * 1.3436 <= HDRSurfaceMetadata.hdrPeakThreshold {
            _ = data
            return baseLinear
        }

        // Binary search smallest code value whose Display P3 expansion could exceed baseLinear.
        var lo = 0
        var hi = Int(globalMaxU16)
        while lo < hi {
            let mid = (lo + hi) >> 1
            if lut[mid] * 1.3436 >= baseLinear {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        let thresholdU16 = UInt16(min(Int(globalMaxU16), lo))

        let floatMaxPtr = UnsafeMutablePointer<Float>.allocate(capacity: stripes)
        floatMaxPtr.initialize(repeating: baseLinear, count: stripes)
        defer {
            floatMaxPtr.deinitialize(count: stripes)
            floatMaxPtr.deallocate()
        }
        let floatBox = StripeFloatBox(ptr: floatMaxPtr)

        // Pass 2: 8-core SIMD8 skip + exact Rec.2020 -> Display P3 conversion on bright saturated candidates.
        lut.withUnsafeBufferPointer { lutBuf in
            let lutAddr = UInt(bitPattern: lutBuf.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
                let y0 = (stripe * height) / stripes
                let y1 = ((stripe + 1) * height) / stripes
                let lutPtr = UnsafePointer<Float>(bitPattern: lutAddr)!
                let threshVec = SIMD8<UInt16>(repeating: thresholdU16)
                let rgbMask = SIMD8<UInt16>(0xFFFF, 0xFFFF, 0xFFFF, 0, 0xFFFF, 0xFFFF, 0xFFFF, 0)
                let alphaMask = SIMD8<UInt16>(0, 0, 0, 0xFFFF, 0, 0, 0, 0xFFFF)
                let opaqueAlpha = SIMD8<UInt16>(0, 0, 0, 0xFFFF, 0, 0, 0, 0xFFFF)
                var localPeak = baseLinear

                for y in y0..<y1 {
                    let row = UnsafeRawPointer(rawBox.ptr.advanced(by: y &* bpr))
                    var v = 0
                    while v < vecCount {
                        var vec = row.loadUnaligned(fromByteOffset: v &* 16, as: SIMD8<UInt16>.self)
                        if isBigEndian {
                            vec = (vec &<< 8) | (vec &>> 8)
                        }
                        let allOpaque = !isPremultiplied || ((vec & alphaMask) == opaqueAlpha)
                        if allOpaque {
                            let rgb = vec & rgbMask
                            let bright = (rgb .>= threshVec)
                            if !any(bright) {
                                v &+= 1
                                continue
                            }
                            let neutral0 = (vec[0] == vec[1] && vec[1] == vec[2])
                            let neutral1 = (vec[4] == vec[5] && vec[5] == vec[6])
                            if neutral0 && neutral1 {
                                v &+= 1
                                continue
                            }
                            if !neutral0 {
                                let p = Self.evalPQ16Pixel(rRaw: vec[0], gRaw: vec[1], bRaw: vec[2], aRaw: 65_535, isPremultiplied: isPremultiplied, lutPtr: lutPtr)
                                if p > localPeak { localPeak = p }
                            }
                            if !neutral1 {
                                let p = Self.evalPQ16Pixel(rRaw: vec[4], gRaw: vec[5], bRaw: vec[6], aRaw: 65_535, isPremultiplied: isPremultiplied, lutPtr: lutPtr)
                                if p > localPeak { localPeak = p }
                            }
                        } else {
                            let p0 = Self.evalPQ16Pixel(rRaw: vec[0], gRaw: vec[1], bRaw: vec[2], aRaw: vec[3], isPremultiplied: isPremultiplied, lutPtr: lutPtr)
                            if p0 > localPeak { localPeak = p0 }
                            let p1 = Self.evalPQ16Pixel(rRaw: vec[4], gRaw: vec[5], bRaw: vec[6], aRaw: vec[7], isPremultiplied: isPremultiplied, lutPtr: lutPtr)
                            if p1 > localPeak { localPeak = p1 }
                        }
                        v &+= 1
                    }
                    if hasOddPixel {
                        let row16 = row.assumingMemoryBound(to: UInt16.self)
                        let r = isBigEndian ? UInt16(bigEndian: row16[oddStart]) : row16[oddStart]
                        let g = isBigEndian ? UInt16(bigEndian: row16[oddStart &+ 1]) : row16[oddStart &+ 1]
                        let b = isBigEndian ? UInt16(bigEndian: row16[oddStart &+ 2]) : row16[oddStart &+ 2]
                        let a = isBigEndian ? UInt16(bigEndian: row16[oddStart &+ 3]) : row16[oddStart &+ 3]
                        let p = Self.evalPQ16Pixel(rRaw: r, gRaw: g, bRaw: b, aRaw: a, isPremultiplied: isPremultiplied, lutPtr: lutPtr)
                        if p > localPeak { localPeak = p }
                    }
                }
                floatBox.ptr[stripe] = localPeak
            }
        }

        var globalPeak = baseLinear
        for stripe in 0..<stripes where floatMaxPtr[stripe] > globalPeak {
            globalPeak = floatMaxPtr[stripe]
        }
        _ = data
        return globalPeak
    }

    @inline(__always)
    private static func evalPQ16Pixel(
        rRaw: UInt16,
        gRaw: UInt16,
        bRaw: UInt16,
        aRaw: UInt16,
        isPremultiplied: Bool,
        lutPtr: UnsafePointer<Float>
    ) -> Float {
        let rLin: Float
        let gLin: Float
        let bLin: Float
        if isPremultiplied && aRaw < 65_535 {
            if aRaw == 0 { return 0 }
            let scale = 65_535.0 / Float(aRaw)
            let rn = min(65_535, Int((Float(rRaw) * scale).rounded()))
            let gn = min(65_535, Int((Float(gRaw) * scale).rounded()))
            let bn = min(65_535, Int((Float(bRaw) * scale).rounded()))
            rLin = lutPtr[rn]
            gLin = lutPtr[gn]
            bLin = lutPtr[bn]
        } else {
            if rRaw == gRaw && gRaw == bRaw {
                return lutPtr[Int(rRaw)]
            }
            rLin = lutPtr[Int(rRaw)]
            gLin = lutPtr[Int(gRaw)]
            bLin = lutPtr[Int(bRaw)]
        }
        let rP3 = 1.34357825 * rLin - 0.28217967 * gLin - 0.06139858 * bLin
        let gP3 = -0.06529745 * rLin + 1.07578792 * gLin - 0.01049046 * bLin
        let bP3 = 0.00282179 * rLin - 0.01959849 * gLin + 1.01677671 * bLin
        return max(rP3, max(gP3, bP3))
    }

    private static func measurePeakViaCIAreaMaximum(_ image: CGImage) -> Float {
        let ciImage = CIImage(cgImage: image)
        guard !ciImage.extent.isEmpty,
              let filter = CIFilter(
                  name: "CIAreaMaximum",
                  parameters: [
                      kCIInputImageKey: ciImage,
                      kCIInputExtentKey: CIVector(cgRect: ciImage.extent)
                  ]
              ),
              let output = filter.outputImage else {
            return max(1.0, image.contentHeadroom)
        }
        let peak = ciRenderLock.withLock {
            var pixel = [Float](repeating: 0, count: 4)
            MetalRenderContext.shared.ciContext.render(
                output,
                toBitmap: &pixel,
                rowBytes: 16,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                format: .RGBAf,
                colorSpace: BitmapContextFactory.extendedLinearDisplayP3
            )
            return max(pixel[0], max(pixel[1], pixel[2]))
        }
        return peak.isFinite ? max(0.0, peak) : 0.0
    }
}
