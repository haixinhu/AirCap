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
        let isFloat16Linear = image.bitsPerComponent == 16
            && image.bitsPerPixel == 64
            && image.bitmapInfo.contains(.floatComponents)
            && (order == .byteOrder16Little || order.isEmpty)
            && (csName == (CGColorSpace.extendedLinearDisplayP3 as String)
                || csName == (CGColorSpace.extendedLinearSRGB as String))

        let peakLinear: Float
        if isFloat16Linear, let scanned = scanFloat16PeakLinear(image) {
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

        DispatchQueue.concurrentPerform(iterations: stripes) { stripe in
            let y0 = (stripe * height) / stripes
            let y1 = ((stripe + 1) * height) / stripes
            var localMax: UInt16 = 0
            let componentCount = width &* 4
            for y in y0..<y1 {
                let row = UnsafeRawPointer(rawBox.ptr.advanced(by: y &* bpr))
                    .assumingMemoryBound(to: UInt16.self)
                var i = 0
                while i < componentCount {
                    // For IEEE-754 binary16, bit patterns in 0..<0x7C00 are non-negative finite
                    // values ordered monotonically by integer comparison; negative (>=0x8000) and
                    // Inf/NaN (0x7C00..<0x8000) are rejected without conversion overhead.
                    let r = row[i]
                    let g = row[i &+ 1]
                    let b = row[i &+ 2]
                    if r < 0x7C00 && r > localMax { localMax = r }
                    if g < 0x7C00 && g > localMax { localMax = g }
                    if b < 0x7C00 && b > localMax { localMax = b }
                    i &+= 4
                }
            }
            outBox.ptr[stripe] = localMax
        }

        var globalMax: UInt16 = 0
        for stripe in 0..<stripes where maxPtr[stripe] > globalMax {
            globalMax = maxPtr[stripe]
        }
        _ = data
        return Float(Float16(bitPattern: globalMax))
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
