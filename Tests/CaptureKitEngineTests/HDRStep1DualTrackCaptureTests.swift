@testable import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit
import Testing

struct HDRStep1DualTrackCaptureTests {
    private static func makeFloat16ExtendedLinearP3(
        width: Int,
        height: Int,
        fill: Float16 = 1.0,
        hotRect: (x0: Int, y0: Int, x1: Int, y1: Int, value: Float16)? = nil
    ) -> CGImage {
        let bpr = width * 8
        var data = Data(count: bpr * height)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let fp = base.assumingMemoryBound(to: Float16.self)
            for y in 0..<height {
                for x in 0..<width {
                    let off = (y * width + x) * 4
                    let v: Float16
                    if let hotRect,
                       x >= hotRect.x0, x < hotRect.x1,
                       y >= hotRect.y0, y < hotRect.y1 {
                        v = hotRect.value
                    } else {
                        v = fill
                    }
                    fp[off] = v
                    fp[off + 1] = fill
                    fp[off + 2] = fill
                    fp[off + 3] = 1.0
                }
            }
        }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bpr,
            space: BitmapContextFactory.extendedLinearDisplayP3,
            bitmapInfo: bitmapInfo,
            provider: CGDataProvider(data: data as CFData)!,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )!
    }

    @Test
    func hdrCaptureGateDefaultsOffAndRequiresActiveEDR() {
        #expect(!HDRFeatureFlags.captureEnabled)
        #expect(!CaptureService.shouldCaptureHDR(currentEDR: 4.0, captureEnabled: false))
        #expect(!CaptureService.shouldCaptureHDR(currentEDR: 1.0, captureEnabled: true))
        #expect(!CaptureService.shouldCaptureHDR(currentEDR: 1.02, captureEnabled: true))
        #expect(!CaptureService.shouldCaptureHDR(currentEDR: .nan, captureEnabled: true))
        #expect(CaptureService.shouldCaptureHDR(currentEDR: 1.25, captureEnabled: true))
        #expect(CaptureService.shouldCaptureHDR(currentEDR: 4.0, captureEnabled: true))
    }

    @Test
    func dualTrackResolutionDropsHDRForPureSDRFloat16AndPreservesRealHDR() {
        let pureSDRFloat16 = Self.makeFloat16ExtendedLinearP3(width: 32, height: 32, fill: 1.0)
        let sdrResolved = CaptureService.resolveDualTrackOutput(hdrCandidate: pureSDRFloat16)
        #expect(!sdrResolved.hdrMetadata.isHDR)
        #expect(sdrResolved.sdrReferenceImage == nil)
        #expect(sdrResolved.image.bitsPerComponent == 8)
        #expect((sdrResolved.image.colorSpace?.name as String?) == (CGColorSpace.displayP3 as String))

        let realHDRFloat16 = Self.makeFloat16ExtendedLinearP3(
            width: 32,
            height: 32,
            fill: 1.0,
            hotRect: (x0: 10, y0: 10, x1: 14, y1: 14, value: 4.0)
        )
        let hdrResolved = CaptureService.resolveDualTrackOutput(hdrCandidate: realHDRFloat16)
        #expect(hdrResolved.hdrMetadata.isHDR)
        #expect(abs(hdrResolved.hdrMetadata.peakLinear - 4.0) < 0.05)
        #expect(hdrResolved.image.bitsPerComponent == 16)
        #expect(hdrResolved.image.contentHeadroom > 3.9)
        let sdrRef = hdrResolved.sdrReferenceImage
        #expect(sdrRef != nil)
        #expect(sdrRef?.bitsPerComponent == 8)
        #expect((sdrRef?.colorSpace?.name as String?) == (CGColorSpace.displayP3 as String))
    }

    @Test
    func cropDowngradesSDRSubRegionOnHDRSnapshotAndPreservesHDRSubRegion() throws {
        let hdrImg = Self.makeFloat16ExtendedLinearP3(
            width: 64,
            height: 64,
            fill: 1.0,
            hotRect: (x0: 40, y0: 40, x1: 52, y1: 52, value: 3.5)
        )
        let resolved = CaptureService.resolveDualTrackOutput(hdrCandidate: hdrImg)
        let snapshot = DisplaySnapshot(
            displayID: 1,
            cgFrame: ScreenRect(x: 0, y: 0, width: 64, height: 64),
            scale: 1.0,
            image: resolved.image,
            elapsed: .zero,
            sdrReferenceImage: resolved.sdrReferenceImage,
            hdrMetadata: resolved.hdrMetadata
        )
        #expect(snapshot.isHDR)

        let sdrCrop = try CaptureService.crop(
            snapshot: snapshot,
            localRect: ScreenRect(x: 0, y: 0, width: 24, height: 24)
        )
        #expect(!sdrCrop.isHDR)
        #expect(sdrCrop.sdrReferenceImage == nil)
        #expect(sdrCrop.image.bitsPerComponent == 8)
        #expect((sdrCrop.image.colorSpace?.name as String?) == (CGColorSpace.displayP3 as String))

        let hdrCrop = try CaptureService.crop(
            snapshot: snapshot,
            localRect: ScreenRect(x: 32, y: 32, width: 32, height: 32)
        )
        #expect(hdrCrop.isHDR)
        #expect(abs(hdrCrop.hdrMetadata.peakLinear - 3.5) < 0.05)
        #expect(hdrCrop.image.bitsPerComponent == 16)
        #expect(hdrCrop.image.contentHeadroom > 3.4)
        #expect(hdrCrop.sdrReferenceImage?.bitsPerComponent == 8)
    }
}
