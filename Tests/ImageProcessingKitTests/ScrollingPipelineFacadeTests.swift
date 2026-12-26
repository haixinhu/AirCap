import CoreFoundationKit
import CoreGraphics
import Foundation
@testable import ImageProcessingKit
import Testing

@Suite("ScrollingPipelineFacadeTests", .serialized)
struct ScrollingPipelineFacadeTests {
    private static func makeTexturedMaster(width: Int, height: Int, seed: UInt64 = 0x57E6_0001) throws -> CGImage {
        var bytes = [UInt8](repeating: 245, count: width * height * 4)
        var state = seed
        func nextByte() -> UInt8 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return UInt8((z ^ (z >> 31)) & 0xFF)
        }
        // Deterministic rich banded UI-like content so every vertical offset is uniquely identifiable.
        for y in 0..<height {
            let band = y / 44
            let bandPhase = y % 44
            let rBase = UInt8((band * 37 + 41) % 210)
            let gBase = UInt8((band * 73 + 83) % 210)
            let bBase = UInt8((band * 113 + 29) % 210)
            let rowStart = y * width * 4
            for x in 0..<width {
                let off = rowStart + x * 4
                let inCard = x >= 48 && x < width - 48 && bandPhase >= 6 && bandPhase < 36
                if inCard {
                    let stripe = ((x + band * 19 + (y % 11) * 7) % 29) < 11
                    let noise = Int(nextByte() & 0x0F)
                    bytes[off] = UInt8(min(255, Int(stripe ? rBase : 225) + noise))
                    bytes[off + 1] = UInt8(min(255, Int(stripe ? gBase : 228) + noise))
                    bytes[off + 2] = UInt8(min(255, Int(stripe ? bBase : 232) + noise))
                } else {
                    bytes[off] = 244
                    bytes[off + 1] = 246
                    bytes[off + 2] = 250
                }
                bytes[off + 3] = 255
            }
        }
        let data = Data(bytes)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
    }

    private static func cropTopDown(_ image: CGImage, y: Int, height: Int) throws -> CGImage {
        try #require(image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height)))
    }

    private static func extractRGBA(_ image: CGImage) throws -> Data {
        let w = image.width, h = image.height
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

    private static func makeBGRAFrame(from image: CGImage) throws -> (bytes: [UInt8], bytesPerRow: Int) {
        let w = image.width, h = image.height
        let bpr = ((w * 4) + 63) & ~63
        var out = [UInt8](repeating: 0, count: bpr * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        try out.withUnsafeMutableBytes { raw in
            let ctx = try #require(CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: cs,
                bitmapInfo: bitmapInfo
            ))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (out, bpr)
    }

    @Test("ScrollingPipelineFacade resolves mode from ArchitectureFlags and supports instant rollback")
    func facadeModeResolvesFromArchitectureFlag() {
        ArchitectureFlags.withOverrides([ArchitectureFlags.scrollingV3FacadeKey: true]) {
            let facade = ScrollingPipelineFacade()
            #expect(facade.activeMode == .v3Facade)
            #expect(facade.metrics.mode == .v3Facade)
            facade.cancel()
        }
        ArchitectureFlags.withOverrides([ArchitectureFlags.scrollingV3FacadeKey: false]) {
            let facade = ScrollingPipelineFacade()
            #expect(facade.activeMode == .legacyStitcher)
            #expect(facade.metrics.mode == .legacyStitcher)
            facade.cancel()
        }
    }

    @Test("ScrollingPipelineFacade produces bit-exact identical output across v3Facade=true and rollback=false (with disk spill & BGRA)")
    func bitExactParityAcrossFacadeAndRollbackWithDiskSpill() throws {
        let width = 640
        let viewportH = 560
        let totalH = 2600
        let master = try Self.makeTexturedMaster(width: width, height: totalH, seed: 0x57E6_AA01)
        let offsets = [0, 140, 290, 440, 610, 790, 960, 1140, 1320, 1510, 1700, 1890, 2040]
        let bgraFrames = try offsets.map { off -> (bytes: [UInt8], bytesPerRow: Int) in
            let slice = try Self.cropTopDown(master, y: off, height: viewportH)
            return try Self.makeBGRAFrame(from: slice)
        }
        let cfg = ScrollingStitchConfig(scale: 2.0, spillThresholdPixels: 1024)

        func runSession(enabled: Bool) throws -> (rgba: Data, width: Int, height: Int, statuses: [ScrollingStitchStatus], metrics: ScrollingPipelineMetrics, pngBytes: Int) {
            try ArchitectureFlags.withOverrides([ArchitectureFlags.scrollingV3FacadeKey: enabled]) {
                let facade = ScrollingPipelineFacade(config: cfg)
                #expect(facade.activeMode == (enabled ? .v3Facade : .legacyStitcher))
                var statuses: [ScrollingStitchStatus] = []
                for frame in bgraFrames {
                    let p = try frame.bytes.withUnsafeBytes { raw in
                        let base = try #require(raw.baseAddress)
                        return try facade.ingestBGRA(base, width: width, height: viewportH, bytesPerRow: frame.bytesPerRow)
                    }
                    statuses.append(p.status)
                }
                let snapshotMetrics = facade.metrics
                let img = try facade.finalize()
                let rgba = try Self.extractRGBA(img)

                // Also verify streaming PNG parity on an independent session
                let streamFacade = ScrollingPipelineFacade(config: cfg)
                for frame in bgraFrames {
                    _ = try frame.bytes.withUnsafeBytes { raw in
                        let base = try #require(raw.baseAddress)
                        return try streamFacade.ingestBGRA(base, width: width, height: viewportH, bytesPerRow: frame.bytesPerRow)
                    }
                }
                let streamed = try streamFacade.finalizeStreamingPNGData(scale: 2.0)
                return (rgba, img.width, img.height, statuses, snapshotMetrics, streamed.data.count)
            }
        }

        let v3 = try runSession(enabled: true)
        let legacy = try runSession(enabled: false)

        #expect(v3.width == width && legacy.width == width)
        #expect(v3.height == legacy.height)
        #expect(abs(v3.height - totalH) <= 2)
        #expect(v3.statuses == legacy.statuses)
        #expect(v3.rgba == legacy.rgba)
        #expect(v3.pngBytes == legacy.pngBytes)
        #expect(v3.metrics.framesIngested == offsets.count)
        #expect(legacy.metrics.framesIngested == offsets.count)
        #expect(v3.metrics.spilledToDisk == legacy.metrics.spilledToDisk)
        #expect(v3.metrics.spilledToDisk == true)

        print("[arch-step6-after] facade_parity=BIT_EXACT width=\(v3.width) height=\(v3.height) frames=\(offsets.count) spilled=\(v3.metrics.spilledToDisk) png_bytes=\(v3.pngBytes) v3_mode=\(v3.metrics.mode.rawValue) rollback_mode=\(legacy.metrics.mode.rawValue)")
    }

    @Test("ScrollingPipelineFacade bidirectional scroll, undoLastSegment, and finalizeTiles match rollback bit-for-bit")
    func bidirectionalUndoAndTilesBitExactParity() throws {
        let width = 480
        let viewportH = 420
        let totalH = 1500
        let master = try Self.makeTexturedMaster(width: width, height: totalH, seed: 0x57E6_BB02)
        // Start in the middle, scroll down, then undo one segment, then scroll up past start.
        let downOffsets = [400, 560, 730, 900]
        let upOffsets = [560, 400, 240, 80]
        let cfg = ScrollingStitchConfig(scale: 1.0, spillThresholdPixels: 2048, allowBidirectional: true)

        func run(enabled: Bool) throws -> (fullRGBA: Data, tileRGBAs: [Data]) {
            try ArchitectureFlags.withOverrides([ArchitectureFlags.scrollingV3FacadeKey: enabled]) {
                let fFull = ScrollingPipelineFacade(config: cfg)
                let fTiles = ScrollingPipelineFacade(config: cfg)
                for off in downOffsets {
                    let frame = try Self.cropTopDown(master, y: off, height: viewportH)
                    _ = try fFull.ingest(image: frame)
                    _ = try fTiles.ingest(image: frame)
                }
                let undoFull = fFull.undoLastSegment()
                let undoTiles = fTiles.undoLastSegment()
                #expect(undoFull != nil && undoTiles != nil)
                #expect(undoFull == undoTiles)

                for off in upOffsets {
                    let frame = try Self.cropTopDown(master, y: off, height: viewportH)
                    _ = try fFull.ingest(image: frame)
                    _ = try fTiles.ingest(image: frame)
                }
                let fullImg = try fFull.finalize()
                let tiles = try fTiles.finalizeTiles(tileHeight: 512)
                return (try Self.extractRGBA(fullImg), try tiles.map { try Self.extractRGBA($0) })
            }
        }

        let v3 = try run(enabled: true)
        let legacy = try run(enabled: false)
        #expect(v3.fullRGBA == legacy.fullRGBA)
        #expect(v3.tileRGBAs.count == legacy.tileRGBAs.count)
        for (a, b) in zip(v3.tileRGBAs, legacy.tileRGBAs) {
            #expect(a == b)
        }
    }
}
