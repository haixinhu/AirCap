import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit

extension AnnotationRenderer {
    static func renderDirectCopyFastPath(
        document: AnnotationDocument,
        pixelW: Int,
        pixelH: Int,
        precision: BitmapPixelPrecision,
        outSpace: CGColorSpace,
        headroom: Float?
    ) -> CGImage? {
        guard document.backdrop == nil,
              document.image.width == pixelW,
              document.image.height == pixelH else {
            return nil
        }
        let image = document.image
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        let bpc: Int
        let bpp: Int
        let bytesPerPixel: Int
        let bitmapInfoRaw: UInt32
        switch precision {
        case .hdrFloat16:
            guard image.bitsPerComponent == 16,
                  image.bitsPerPixel == 64,
                  image.bitmapInfo.contains(.floatComponents),
                  image.alphaInfo == .premultipliedLast,
                  (order.isEmpty || order == .byteOrder16Little),
                  (image.colorSpace?.name as String?) == (CGColorSpace.extendedLinearDisplayP3 as String) else {
                return nil
            }
            bpc = 16
            bpp = 64
            bytesPerPixel = 8
            bitmapInfoRaw = CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
        case .sdr8Bit:
            guard image.bitsPerComponent == 8,
                  image.bitsPerPixel == 32,
                  image.alphaInfo == .premultipliedLast,
                  (order.isEmpty || order == .byteOrder32Big),
                  image.colorSpace?.name == outSpace.name else {
                return nil
            }
            bpc = 8
            bpp = 32
            bytesPerPixel = 4
            bitmapInfoRaw = CGImageAlphaInfo.premultipliedLast.rawValue
        }
        guard let data = image.dataProvider?.data,
              let srcPtr = CFDataGetBytePtr(data) else {
            return nil
        }
        let srcBPR = image.bytesPerRow
        let dstBPR = pixelW * bytesPerPixel
        let minNeeded = (pixelH - 1) * srcBPR + dstBPR
        guard srcBPR >= dstBPR, CFDataGetLength(data) >= minNeeded else {
            return nil
        }
        let totalBytes = dstBPR * pixelH
        let buf = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 64)
        if srcBPR == dstBPR {
            BitmapContextFactory.parallelMemcpy(dst: buf, src: srcPtr, count: totalBytes)
        } else {
            for row in 0..<pixelH {
                memcpy(buf.advanced(by: row * dstBPR), srcPtr.advanced(by: row * srcBPR), dstBPR)
            }
        }
        let drewOverlay: Bool = {
            guard let fastCG = CGContext(
                data: buf,
                width: pixelW,
                height: pixelH,
                bitsPerComponent: bpc,
                bytesPerRow: dstBPR,
                space: outSpace,
                bitmapInfo: bitmapInfoRaw
            ) else {
                return false
            }
            fastCG.interpolationQuality = .high
            drawVectorOverlay(
                document: document,
                in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH),
                cg: fastCG,
                zoom: document.scale,
                selectedID: nil
            )
            return true
        }()
        guard drewOverlay else {
            buf.deallocate()
            return nil
        }
        guard let provider = CGDataProvider(
            dataInfo: buf,
            data: buf,
            size: totalBytes,
            releaseData: { info, _, _ in info?.deallocate() }
        ) else {
            buf.deallocate()
            return nil
        }
        guard let raw = CGImage(
            width: pixelW,
            height: pixelH,
            bitsPerComponent: bpc,
            bitsPerPixel: bpp,
            bytesPerRow: dstBPR,
            space: outSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfoRaw),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }
        return headroom.map { BitmapContextFactory.attachingHeadroom($0, to: raw) } ?? raw
    }

    public static func verticalTileRanges(forHeight pixelHeight: Int, tileHeight: Int = verticalTileHeight) -> [Range<Int>] {
        guard pixelHeight > 0 else { return [] }
        let step = max(256, tileHeight)
        var ranges: [Range<Int>] = []
        var y = 0
        while y < pixelHeight {
            let end = min(pixelHeight, y + step)
            ranges.append(y..<end)
            y = end
        }
        return ranges
    }

    static func drawCGImage(_ image: CGImage, in rect: CGRect, cg: CGContext, visibleRect: CGRect? = nil) {
        if image.height > metalTextureSafeLimit || (visibleRect != nil && image.height > verticalTileHeight) {
            let totalH = Double(image.height)
            let imageFingerprint = CGImageContentFingerprint.forSession(image)
            cg.saveGState()
            cg.interpolationQuality = .high
            for range in verticalTileRanges(forHeight: image.height) {
                let tileH = range.count
                // CGImage is top-down while CGContext rect is Y-up
                let fracTop = Double(range.lowerBound) / totalH
                let fracHeight = Double(tileH) / totalH
                let tileRect = CGRect(
                    x: rect.minX,
                    y: rect.maxY - (fracTop + fracHeight) * rect.height,
                    width: rect.width,
                    height: fracHeight * rect.height
                )
                if let visibleRect, !tileRect.intersects(visibleRect) {
                    continue
                }
                if let tile = SharedRenderResources.cachedVerticalTile(for: image, fingerprint: imageFingerprint, startY: range.lowerBound, height: tileH) {
                    cg.draw(tile, in: tileRect)
                }
            }
            cg.restoreGState()
            return
        }
        cg.saveGState()
        cg.interpolationQuality = .high
        cg.draw(image, in: rect)
        cg.restoreGState()
    }
}
