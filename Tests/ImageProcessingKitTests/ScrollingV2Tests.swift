import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageIO
@testable import ImageProcessingKit
import Testing

@Suite("ScrollingV2Tests", .serialized)
struct ScrollingV2Tests {
    private static func makePatternStrip(width: Int, height: Int, seed: UInt8) -> Data {
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    base[offset] = UInt8((Int(seed) + y * 7 + x) & 0xFF)
                    base[offset + 1] = UInt8((Int(seed) &* 3 + y * 5 + x * 2) & 0xFF)
                    base[offset + 2] = UInt8((Int(seed) &* 5 + y * 3 + x * 3) & 0xFF)
                    base[offset + 3] = 255
                }
            }
        }
        return data
    }

    private static func extractRGBA(_ image: CGImage) throws -> Data {
        let w = image.width
        let h = image.height
        var out = Data(count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        try out.withUnsafeMutableBytes { raw in
            let ctx = try #require(CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return out
    }

    private static func cropTopDown(_ image: CGImage, y: Int, height: Int) throws -> CGImage {
        try #require(image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height)))
    }

    @Test("Piece table mutates spilled slabs with zero re-encryption and exact pixel parity")
    func pieceTableParityAndZeroReencrypt() async throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .scrollingSlabPieceTable)

        let width = 32
        let diskBuf = StripDiskStagingBuffer(
            width: width,
            spillThresholdPixels: 512,
            maxInMemoryReferenceStrips: 1,
            chunkPlaintextSize: 1024
        )
        let memBuf = StripDiskStagingBuffer(
            width: width,
            spillThresholdPixels: 200_000,
            maxInMemoryReferenceStrips: 100,
            chunkPlaintextSize: 1024
        )
        defer {
            diskBuf.purge()
            memBuf.purge()
        }

        for idx in 0..<6 {
            let strip = Self.makePatternStrip(width: width, height: 150, seed: UInt8(idx * 23))
            if idx == 0 {
                _ = try diskBuf.prependStrip(rgbaPixels: strip, height: 150)
                _ = try memBuf.prependStrip(rgbaPixels: strip, height: 150)
            } else {
                _ = try diskBuf.appendStrip(rgbaPixels: strip, height: 150)
                _ = try memBuf.appendStrip(rgbaPixels: strip, height: 150)
            }
        }
        await diskBuf.waitForWritesToDrain()
        #expect(diskBuf.hasSpilledToDisk)

        let offsetBefore = diskBuf.backingFileOffset
        let seqBefore = diskBuf.lastAssignedSpillSeq

        let trimTopD = try diskBuf.trimTopRows(9)
        let trimTopM = try memBuf.trimTopRows(9)
        #expect(trimTopD == trimTopM)

        let trimBotD = try diskBuf.trimBottomRows(11)
        let trimBotM = try memBuf.trimBottomRows(11)
        #expect(trimBotD == trimBotM)

        let overlap = Self.makePatternStrip(width: width, height: 5, seed: 77)
        let origHeadD = try diskBuf.blendHeadRows(with: overlap, rowCount: 5)
        let origHeadM = try memBuf.blendHeadRows(with: overlap, rowCount: 5)
        #expect(origHeadD == origHeadM)

        let origTailD = try diskBuf.blendTailRows(with: overlap, rowCount: 5)
        let origTailM = try memBuf.blendTailRows(with: overlap, rowCount: 5)
        #expect(origTailD == origTailM)
        if let origTailD, let origTailM {
            try diskBuf.restoreTailRows(origTailD, rowCount: 5)
            try memBuf.restoreTailRows(origTailM, rowCount: 5)
        }

        let extra = Self.makePatternStrip(width: width, height: 17, seed: 131)
        try diskBuf.appendTailRows(extra, rowCount: 17)
        try memBuf.appendTailRows(extra, rowCount: 17)
        await diskBuf.waitForWritesToDrain()

        // Spilled slabs MUST NOT be re-encrypted or re-appended during Piece Table mutations.
        #expect(diskBuf.hasSpilledToDisk)
        #expect(diskBuf.backingFileOffset == offsetBefore)
        #expect(diskBuf.lastAssignedSpillSeq == seqBefore)

        let diskImg = try diskBuf.assembleImage()
        let memImg = try memBuf.assembleImage()
        #expect(diskImg.width == memImg.width && diskImg.height == memImg.height)
        let expectedRGBA = try Self.extractRGBA(memImg)
        #expect(try Self.extractRGBA(diskImg) == expectedRGBA)

        let diskTiles = try diskBuf.assembleTiles(tileHeight: 256)
        let memTiles = try memBuf.assembleTiles(tileHeight: 256)
        #expect(diskTiles.count == memTiles.count)
        for (dt, mt) in zip(diskTiles, memTiles) {
            #expect(try Self.extractRGBA(dt) == Self.extractRGBA(mt))
        }

        let prevDisk = try #require(diskBuf.makeTailPreviewImage(maxWidth: width, maxHeight: 160, focusEdge: .bottom))
        let prevMem = try #require(memBuf.makeTailPreviewImage(maxWidth: width, maxHeight: 160, focusEdge: .bottom))
        #expect(try Self.extractRGBA(prevDisk.image) == Self.extractRGBA(prevMem.image))

        var streamedRGBA = Data()
        try diskBuf.streamRowBands(bandHeight: 64) { _, _, buf in
            if let base = buf.baseAddress {
                streamedRGBA.append(base, count: buf.count)
            }
        }
        #expect(streamedRGBA == expectedRGBA)
    }

    @Test("Streaming 256-row PNG encoder produces bit-exact RGBA pixels and Retina 144 DPI")
    func streamingPNGEncoderBitExactAndDPI() async throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .scrollingSlabPieceTable)
        FeatureFlags.shared.setOverride(true, for: .scrollingStreamingExport)

        let width = 160
        let viewportH = 300
        let totalH = 1200
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for y in stride(from: 0, to: totalH, by: 15) {
            let r = CGFloat((y * 7) % 255) / 255.0
            let g = CGFloat((y * 13) % 255) / 255.0
            let b = CGFloat((y * 29) % 255) / 255.0
            ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: totalH - y - 15, width: width, height: 15))
            ctx.setFillColor(CGColor(srgbRed: 1 - r, green: 0.2, blue: 1 - b, alpha: 1.0))
            ctx.fill(CGRect(x: (y * 3) % (width - 30), y: totalH - y - 12, width: 28, height: 9))
        }
        let master = try #require(ctx.makeImage())

        let buf = StripDiskStagingBuffer(width: width, spillThresholdPixels: 256, maxInMemoryReferenceStrips: 1, chunkPlaintextSize: 1024)
        defer { buf.purge() }
        for offset in stride(from: 0, to: totalH, by: viewportH) {
            let slice = try Self.cropTopDown(master, y: offset, height: viewportH)
            let rgba = try Self.extractRGBA(slice)
            _ = try buf.appendStrip(rgbaPixels: rgba, height: viewportH)
        }
        await buf.waitForWritesToDrain()
        #expect(buf.hasSpilledToDisk)

        let expectedImg = try buf.assembleImage()
        let expectedRGBA = try Self.extractRGBA(expectedImg)

        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("aircap-stream-test-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let byteCount = try StreamingPNGEncoder.writePNG(
            to: tmpURL, width: width, height: totalH, scale: 2.0, bandHeight: 256
        ) { bandH, consumer in
            try buf.streamRowBands(bandHeight: bandH, consumer: consumer)
        }
        #expect(byteCount > 100)

        let src = try #require(CGImageSourceCreateWithURL(tmpURL as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let dpiX = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 0
        let dpiY = (props[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue ?? 0
        #expect(abs(dpiX - 144.0) < 0.5)
        #expect(abs(dpiY - 144.0) < 0.5)

        let decodedFile = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(decodedFile.width == width && decodedFile.height == totalH)
        #expect(try Self.extractRGBA(decodedFile) == expectedRGBA)

        let data = try StreamingPNGEncoder.encodePNGData(
            width: width, height: totalH, scale: 2.0, bandHeight: 256
        ) { bandH, consumer in
            try buf.streamRowBands(bandHeight: bandH, consumer: consumer)
        }
        let dataSrc = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let decodedData = try #require(CGImageSourceCreateImageAtIndex(dataSrc, 0, nil))
        #expect(try Self.extractRGBA(decodedData) == expectedRGBA)
    }

    @Test("Streaming export lifts maxOutputHeightPixels cap to 262144 and encodes 65536px PNG")
    func streamingExportLiftsCapPast32768() async throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .scrollingStreamingExport)

        let cfg = ScrollingStitchConfig(scale: 2.0)
        #expect(cfg.maxOutputHeightPixels == 262_144)

        let width = 128
        let stripH = 4096
        let stripCount = 16
        let totalH = stripH * stripCount // 65,536 px (> 32,768!)
        let buf = StripDiskStagingBuffer(width: width, spillThresholdPixels: 4096, maxInMemoryReferenceStrips: 1)
        defer { buf.purge() }
        let baseStrip = Self.makePatternStrip(width: width, height: stripH, seed: 41)
        for _ in 0..<stripCount {
            _ = try buf.appendStrip(rgbaPixels: baseStrip, height: stripH)
        }
        await buf.waitForWritesToDrain()
        #expect(buf.hasSpilledToDisk)

        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("aircap-65k-test-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let bytes = try StreamingPNGEncoder.writePNG(
            to: tmpURL, width: width, height: totalH, scale: 2.0, bandHeight: 256
        ) { bandH, consumer in
            try buf.streamRowBands(bandHeight: bandH, consumer: consumer)
        }
        #expect(bytes > 0)

        let src = try #require(CGImageSourceCreateWithURL(tmpURL as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        #expect((props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == width)
        #expect((props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == totalH)
    }

    @Test("NSTableView alternating rows disambiguate cleanly while pure periodic stripes still reject")
    func alternatingRowTableDisambiguation() throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .scrollingSlabPieceTable)

        let width = 800
        let totalH = 2560
        let viewportH = 640
        let rowH = 64
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalH))
        for row in 0..<(totalH / rowH) {
            let cgY = totalH - (row + 1) * rowH
            if row % 2 == 1 {
                ctx.setFillColor(CGColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 1))
                ctx.fill(CGRect(x: 0, y: cgY, width: width, height: rowH))
            }
            // Repeated middle chrome (45% of width: x = 250..<610) identical across rows
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.22, blue: 0.26, alpha: 1))
            ctx.fill(CGRect(x: 250, y: cgY + 24, width: 360, height: 14))
            // Left Name/ID column (x = 28..<236) with deterministic per-row unique blocks
            let leftShade = Double((row * 67) % 190) / 255.0
            let leftWidth = 80 + ((row * 37) % 128)
            ctx.setFillColor(CGColor(srgbRed: leftShade, green: Double((row * 43) % 170) / 255.0, blue: 0.22, alpha: 1))
            ctx.fill(CGRect(x: 28 + ((row * 19) % max(1, 208 - leftWidth)), y: cgY + 10, width: leftWidth, height: 44))
            // Right Status/Timestamp column (x = 620..<768) with deterministic per-row unique blocks
            let rightShade = Double((row * 83 + 40) % 210) / 255.0
            let rightWidth = 64 + ((row * 29) % 84)
            ctx.setFillColor(CGColor(srgbRed: 0.16, green: rightShade, blue: Double((row * 59) % 200) / 255.0, alpha: 1))
            ctx.fill(CGRect(x: 620 + ((row * 17) % max(1, 148 - rightWidth)), y: cgY + 10, width: rightWidth, height: 44))
        }
        let tableMaster = try #require(ctx.makeImage())
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, recoveryGraceFrames: 4, minCommitStridePixels: 48))
        var falseTooFast = 0
        let offsets = stride(from: 0, through: totalH - viewportH, by: 256).map { $0 }
        for off in offsets {
            let p = try stitcher.append(image: try Self.cropTopDown(tableMaster, y: off, height: viewportH))
            if case .tooFast = p.status { falseTooFast += 1 }
        }
        let out = try stitcher.finalize()
        #expect(falseTooFast == 0)
        #expect(abs(out.height - (offsets.last! + viewportH)) <= 2)

        // Pure identical periodic stripes MUST still refuse to commit ambiguous append.
        let stripeCtx = try #require(CGContext(
            data: nil, width: 600, height: 1800, bitsPerComponent: 8, bytesPerRow: 600 * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        stripeCtx.setFillColor(.white)
        stripeCtx.fill(CGRect(x: 0, y: 0, width: 600, height: 1800))
        for row in 0..<(1800 / 40) {
            stripeCtx.setFillColor(CGColor(srgbRed: 0.2, green: 0.25, blue: 0.35, alpha: 1))
            stripeCtx.fill(CGRect(x: 40, y: 1800 - (row + 1) * 40 + 8, width: 520, height: 12))
        }
        let stripeMaster = try #require(stripeCtx.makeImage())
        let stripeStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))
        _ = try stripeStitcher.append(image: try Self.cropTopDown(stripeMaster, y: 0, height: 600))
        let pStripe = try stripeStitcher.append(image: try Self.cropTopDown(stripeMaster, y: 120, height: 600))
        if case .appended = pStripe.status {
            Issue.record("Pure identical periodic stripes must not commit ambiguous append")
        }
        stripeStitcher.cancel()
    }

    @Test("Lazy-image mid-scroll placeholder swap preserves exact height without dropping frames")
    func lazyImageMidScrollSwapRecovery() throws {
        defer { FeatureFlags.shared.resetOverrides() }
        FeatureFlags.shared.setOverride(true, for: .scrollingSlabPieceTable)

        let width = 800
        let totalH = 2600
        let viewportH = 760
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        func makeFeed(swapCard1: Bool) throws -> CGImage {
            let ctx = try #require(CGContext(
                data: nil, width: width, height: totalH, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalH))
            for i in 0..<10 {
                let topY = i * 260
                let cgY = totalH - topY - 220
                let isSwappedCard = (i == 2 && swapCard1)
                if isSwappedCard {
                    ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.35, blue: 0.88, alpha: 1))
                    ctx.fill(CGRect(x: 32, y: cgY, width: width - 64, height: 220))
                    ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.18, blue: 0.45, alpha: 1))
                    ctx.fill(CGRect(x: 120, y: cgY + 40, width: 420, height: 120))
                } else {
                    ctx.setFillColor(CGColor(srgbRed: 0.78, green: 0.82, blue: 0.87, alpha: 1))
                    ctx.fill(CGRect(x: 32, y: cgY, width: width - 64, height: 160))
                    // Unique deterministic text-like blocks beneath card
                    ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
                    for k in 0..<4 {
                        ctx.fill(CGRect(x: 40 + ((i * 53 + k * 97) % 420), y: cgY - 28 + k * 0, width: 64 + ((i * 19 + k * 13) % 80), height: 14))
                    }
                    ctx.fill(CGRect(x: 48 + ((i * 71) % 300), y: cgY - 46, width: 220, height: 12))
                }
            }
            return try #require(ctx.makeImage())
        }

        let beforeSwap = try makeFeed(swapCard1: false)
        let afterSwap = try makeFeed(swapCard1: true)
        let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, recoveryGraceFrames: 4))
        let offsets = [0, 180, 360, 540, 720, 900, 1080, 1260]
        var tooFast = 0
        for (idx, off) in offsets.enumerated() {
            let src = idx >= 3 ? afterSwap : beforeSwap
            let p = try stitcher.append(image: try Self.cropTopDown(src, y: off, height: viewportH))
            if case .tooFast = p.status { tooFast += 1 }
        }
        let out = try stitcher.finalize()
        #expect(tooFast == 0)
        #expect(abs(out.height - (offsets.last! + viewportH)) <= 2)
    }

    @Test("Parallel StreamingPNGEncoder roundtrips small, odd-width opaque, and translucent multi-band PNGs exactly")
    func streamingPNGEncoderParallelRoundtripExactPixels() throws {
        struct CaseSpec {
            let name: String
            let width: Int
            let height: Int
            let bandHeight: Int
            let translucent: Bool
        }
        let specs: [CaseSpec] = [
            CaseSpec(name: "small-1band", width: 64, height: 40, bandHeight: 64, translucent: false),
            CaseSpec(name: "odd-width-11bands-opaque", width: 103, height: 700, bandHeight: 64, translucent: false),
            CaseSpec(name: "translucent-multiband", width: 128, height: 600, bandHeight: 64, translucent: true)
        ]
        let alphas: [UInt8] = [0, 1, 85, 170, 255]
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aircap-png-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        for spec in specs {
            var premul = [UInt8](repeating: 0, count: spec.width * spec.height * 4)
            var expectedStraight = [UInt8](repeating: 0, count: spec.width * spec.height * 4)
            for y in 0..<spec.height {
                for x in 0..<spec.width {
                    let i = (y * spec.width + x) * 4
                    let a: UInt8 = spec.translucent ? alphas[(x + y * 3) % alphas.count] : 255
                    let sr = UInt8((x * 13 + y * 7) & 0xFF)
                    let sg = UInt8((x * 5 + y * 17) & 0xFF)
                    let sb = UInt8((x * 19 + y * 3) & 0xFF)
                    let pr = UInt8((Int(sr) * Int(a) + 127) / 255)
                    let pg = UInt8((Int(sg) * Int(a) + 127) / 255)
                    let pb = UInt8((Int(sb) * Int(a) + 127) / 255)
                    premul[i] = pr
                    premul[i + 1] = pg
                    premul[i + 2] = pb
                    premul[i + 3] = a

                    if a == 255 {
                        expectedStraight[i] = pr
                        expectedStraight[i + 1] = pg
                        expectedStraight[i + 2] = pb
                    } else if a == 0 {
                        expectedStraight[i] = 0
                        expectedStraight[i + 1] = 0
                        expectedStraight[i + 2] = 0
                    } else {
                        let ai = Int(a)
                        let half = ai >> 1
                        expectedStraight[i] = UInt8(min(255, (Int(pr) * 255 + half) / ai))
                        expectedStraight[i + 1] = UInt8(min(255, (Int(pg) * 255 + half) / ai))
                        expectedStraight[i + 2] = UInt8(min(255, (Int(pb) * 255 + half) / ai))
                    }
                    expectedStraight[i + 3] = a
                }
            }

            let feed: (Int, (Int, Int, UnsafeBufferPointer<UInt8>) throws -> Void) throws -> Void = { reqH, emit in
                var y = 0
                try premul.withUnsafeBufferPointer { full in
                    let base = full.baseAddress!
                    while y < spec.height {
                        let rows = min(reqH, spec.height - y)
                        let start = y * spec.width * 4
                        let count = rows * spec.width * 4
                        try emit(y, rows, UnsafeBufferPointer(start: base.advanced(by: start), count: count))
                        y += rows
                    }
                }
            }

            let pngData = try StreamingPNGEncoder.encodePNGData(
                width: spec.width,
                height: spec.height,
                scale: 2.0,
                bandHeight: spec.bandHeight,
                streamBands: feed
            )
            let fileURL = tempDir.appendingPathComponent("\(spec.name).png")
            let written = try StreamingPNGEncoder.writePNG(
                to: fileURL,
                width: spec.width,
                height: spec.height,
                scale: 2.0,
                bandHeight: spec.bandHeight,
                streamBands: feed
            )
            #expect(written == pngData.count)
            let diskData = try Data(contentsOf: fileURL)
            #expect(diskData == pngData)

            let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
            let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            let dpiX = (props[kCGImagePropertyDPIWidth] as? Double) ?? 0
            let dpiY = (props[kCGImagePropertyDPIHeight] as? Double) ?? 0
            #expect(abs(dpiX - 144.0) <= 1.0)
            #expect(abs(dpiY - 144.0) <= 1.0)

            let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(decoded.width == spec.width)
            #expect(decoded.height == spec.height)
            let decodedData = try #require(decoded.dataProvider?.data)
            let decodedBytes = [UInt8](decodedData as Data)
            let bpr = decoded.bytesPerRow
            for y in 0..<spec.height {
                for x in 0..<spec.width {
                    let srcOff = y * bpr + x * 4
                    let expOff = (y * spec.width + x) * 4
                    #expect(decodedBytes[srcOff] == expectedStraight[expOff], "\(spec.name) R mismatch at (\(x),\(y))")
                    #expect(decodedBytes[srcOff + 1] == expectedStraight[expOff + 1], "\(spec.name) G mismatch at (\(x),\(y))")
                    #expect(decodedBytes[srcOff + 2] == expectedStraight[expOff + 2], "\(spec.name) B mismatch at (\(x),\(y))")
                    #expect(decodedBytes[srcOff + 3] == expectedStraight[expOff + 3], "\(spec.name) A mismatch at (\(x),\(y))")
                }
            }
        }
    }
}
