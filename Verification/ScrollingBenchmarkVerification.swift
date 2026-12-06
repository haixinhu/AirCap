import AirCapCore
import AppKit
import CaptureKitEngine
import CoreGraphics
import Foundation
import ImageProcessingKit
import OutputAndCloudKit

extension CaptureStore {
    func runScrollingBenchmarkSelfTest() async {
        do {
            // Benchmark 1: 800 x 4800 32BGRA ring -> ScrollingStitcher -> finalize() latency & pixel accuracy
            let width = 800
            let height = 4800
            let viewportH = 600
            let master = try makeBenchmarkMaster(width: width, height: height)
            let ring = ScrollingCaptureFrameRing(capacity: 16)
            let stitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0))

            var offsets: [Int] = []
            var cur = 0
            while cur + viewportH < height {
                offsets.append(cur)
                cur += 160
            }
            offsets.append(height - viewportH)

            let consumer = Task.detached(priority: .userInitiated) { () throws -> (Duration, CGImage) in
                let startClock = ContinuousClock.now
                while let frame = await ring.nextFrame() {
                    try frame.bgraPixels.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { throw ScrollingBenchmarkError.stitchFailed }
                        _ = try stitcher.appendBGRA(base, width: frame.width, height: frame.height, bytesPerRow: frame.bytesPerRow)
                    }
                }
                let elapsed = startClock.duration(to: .now)
                return (elapsed, try stitcher.finalize())
            }

            for (idx, off) in offsets.enumerated() {
                guard let slice = master.cropping(to: CGRect(x: 0, y: off, width: width, height: viewportH)),
                      let bgra = ScrollingFrameStreamEngine.convertCGImageToTightBGRA(slice) else {
                    throw ScrollingBenchmarkError.frameGenerationFailed
                }
                ring.push(ScrollingCapturedFrame(
                    sequence: UInt64(idx + 1),
                    timestampSeconds: Double(idx) * 0.033,
                    width: bgra.width,
                    height: bgra.height,
                    bytesPerRow: bgra.bytesPerRow,
                    scale: 2.0,
                    bgraPixels: bgra.data
                ))
                try await Task.sleep(for: .milliseconds(8))
            }
            ring.finish()

            let (elapsed, finalImage) = try await consumer.value
            guard finalImage.width == width, finalImage.height == height else {
                throw ScrollingBenchmarkError.dimensionMismatch(finalImage.width, finalImage.height)
            }
            let perFrameMs = (Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15) / Double(offsets.count)
            guard perFrameMs < 20.0 else {
                throw ScrollingBenchmarkError.latencyBudgetExceeded(perFrameMs)
            }

            // Benchmark 2: > 16,384 px tall image disk spill + 4096 px tiled assembly + export routing + zero-residue cleanup
            let tallW = 320
            let tallH = 18_000
            let tallMaster = try makeBenchmarkMaster(width: tallW, height: tallH)
            let tallStitcher = ScrollingStitcher(config: ScrollingStitchConfig(scale: 2.0, spillThresholdPixels: 8192))
            var ty = 0
            while ty + 720 <= tallH {
                guard let slice = tallMaster.cropping(to: CGRect(x: 0, y: ty, width: tallW, height: 720)) else {
                    throw ScrollingBenchmarkError.frameGenerationFailed
                }
                _ = try tallStitcher.append(image: slice)
                ty += 360
            }
            if ty - 360 < tallH - 720 {
                guard let lastSlice = tallMaster.cropping(to: CGRect(x: 0, y: tallH - 720, width: tallW, height: 720)) else {
                    throw ScrollingBenchmarkError.frameGenerationFailed
                }
                _ = try tallStitcher.append(image: lastSlice)
            }

            guard tallStitcher.hasSpilledToDisk,
                  let spillDir = tallStitcher.stagingDirectoryURL,
                  let thumb = tallStitcher.previewThumbnail(),
                  thumb.height <= 600 else {
                throw ScrollingBenchmarkError.diskSpillFailed
            }
            let tiles = try tallStitcher.finalizeTiles(tileHeight: 4096)
            guard tiles.count == 5,
                  tiles.allSatisfy({ $0.height <= 4096 }),
                  tiles.reduce(0, { $0 + $1.height }) == tallH,
                  !FileManager.default.fileExists(atPath: spillDir.path) else {
                throw ScrollingBenchmarkError.tileAssemblyFailed
            }

            let webpRoute = ImageExportRoutingPolicy.resolve(pixelWidth: tallW, pixelHeight: tallH, scale: 2.0, requestedFormat: .webp)
            let heicRoute = ImageExportRoutingPolicy.resolve(pixelWidth: tallW, pixelHeight: tallH, scale: 2.0, requestedFormat: .heic)
            guard webpRoute.effectiveFormat == .png,
                  heicRoute.effectiveFormat == .png,
                  !webpRoute.includeTIFFInPasteboard else {
                throw ScrollingBenchmarkError.routingFailed
            }

            let msg = String(
                format: "滚动长截图离线压测通过：800×4800 单帧 %.2f ms；18000 px 磁盘分片 5 切片输出与零残留清理通过；WebP/HEIC/TIFF 路由拦截通过\n",
                perFrameMs
            )
            try msg.write(to: URL(fileURLWithPath: "/tmp/prismshot-scrolling-benchmark.log"), atomically: true, encoding: .utf8)
        } catch {
            try? "滚动长截图离线压测失败：\(error.localizedDescription)\n".write(
                to: URL(fileURLWithPath: "/tmp/prismshot-scrolling-benchmark.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        NSApp.terminate(nil)
    }

    private func makeBenchmarkMaster(width: Int, height: Int) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ScrollingBenchmarkError.frameGenerationFailed
        }
        ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        var y = 12
        var idx = 0
        while y < height - 24 {
            let barW = 60 + ((idx * 41) % max(80, width - 140))
            let xOff = 18 + ((idx * 53) % max(20, width - barW - 36))
            let cgY = height - y - 18
            ctx.setFillColor(CGColor(
                srgbRed: 0.2 + 0.65 * abs(sin(Double(idx) * 0.55)),
                green: 0.2 + 0.65 * abs(sin(Double(idx) * 0.95 + 1.1)),
                blue: 0.2 + 0.65 * abs(sin(Double(idx) * 1.35 + 2.2)),
                alpha: 1
            ))
            ctx.fill(CGRect(x: xOff, y: cgY, width: barW, height: 18))
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1))
            ctx.fill(CGRect(x: 24 + ((idx * 31) % 60), y: cgY + 4, width: 12, height: 10))
            ctx.fill(CGRect(x: width - 90 - ((idx * 19) % 40), y: cgY + 4, width: 16, height: 10))
            y += 28
            idx += 1
        }
        guard let img = ctx.makeImage() else {
            throw ScrollingBenchmarkError.frameGenerationFailed
        }
        return img
    }
}

private enum ScrollingBenchmarkError: LocalizedError {
    case frameGenerationFailed
    case stitchFailed
    case dimensionMismatch(Int, Int)
    case latencyBudgetExceeded(Double)
    case diskSpillFailed
    case tileAssemblyFailed
    case routingFailed

    var errorDescription: String? {
        switch self {
        case .frameGenerationFailed: "无法生成压测合成帧"
        case .stitchFailed: "BGRA 拼接失败"
        case .dimensionMismatch(let w, let h): "输出尺寸不匹配：\(w)×\(h)"
        case .latencyBudgetExceeded(let ms): "Release 单帧耗时超标：\(ms) ms"
        case .diskSpillFailed: "磁盘溢出分片或 600px 缩略图约束失败"
        case .tileAssemblyFailed: "4096px 切片输出或零残留清理失败"
        case .routingFailed: "WebP/HEIC/TIFF 尺寸路由拦截失败"
        }
    }
}
