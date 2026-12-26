import AirCapCore
import AnnotationEditorKit
import AppKit
import CaptureKitEngine
import CoreFoundationKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import ImageProcessingKit
import OutputAndCloudKit
import QuartzCore

private enum HDRVerificationError: LocalizedError {
    case checkFailed(String)

    var errorDescription: String? {
        switch self {
        case .checkFailed(let detail): detail
        }
    }
}

private nonisolated func hdrVerifyFootprintBytes() -> Int {
    var info = rusage_info_current()
    let status = withUnsafeMutablePointer(to: &info) { pointer -> Int32 in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
            proc_pid_rusage(getpid(), RUSAGE_SELF, rebound)
        }
    }
    guard status == 0 else { return 0 }
    return Int(info.ri_phys_footprint)
}

private nonisolated func hdrVerifyOpenFDCount() -> Int {
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") else {
        return -1
    }
    return entries.count
}

extension CaptureStore {
    func runHDRPipelineSelfTest() async {
        var stageLog: [String] = []
        do {
            guard HDRPolicy.pipelineEnabled else {
                throw HDRVerificationError.checkFailed("AIRCAP_HDR_PIPELINE 未启用")
            }

            // Stage 1: Live EDR window capture (or synthetic fallback on SDR-only hosts)
            let edrScreen = NSScreen.screens.max {
                $0.maximumPotentialExtendedDynamicRangeColorComponentValue
                    < $1.maximumPotentialExtendedDynamicRangeColorComponentValue
            }
            let hasEDRDisplay = (edrScreen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0) > 1.05
            let winSize: CGFloat = 240
            let syntheticPatch = makeHDRVerifyFloat16Patch(width: Int(winSize), height: Int(winSize), fill: 3.5, headroom: 4.0)

            let stage1Image: CGImage
            let stage1SDRRefBPC: Int
            let stage1Headroom: Float
            if hasEDRDisplay, let targetScreen = edrScreen {
                NSApp.activate(ignoringOtherApps: true)
                let origin = NSPoint(
                    x: targetScreen.frame.midX - winSize / 2,
                    y: targetScreen.frame.midY - winSize / 2
                )
                let probeWin = NSWindow(
                    contentRect: NSRect(origin: origin, size: NSSize(width: winSize, height: winSize)),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                probeWin.title = "AirCapHDRVerifyProbe"
                probeWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                probeWin.level = .floating
                probeWin.isOpaque = true
                probeWin.colorSpace = NSColorSpace(cgColorSpace: BitmapContextFactory.extendedLinearDisplayP3)
                probeWin.isReleasedWhenClosed = false
                let hostView = NSView(frame: NSRect(x: 0, y: 0, width: winSize, height: winSize))
                hostView.wantsLayer = true
                hostView.layer?.preferredDynamicRange = .high
                hostView.layer?.contentsFormat = .RGBA16Float
                hostView.layer?.contents = syntheticPatch
                probeWin.contentView = hostView
                probeWin.orderFrontRegardless()
                probeWin.displayIfNeeded()
                CATransaction.flush()
                defer {
                    probeWin.orderOut(nil)
                    probeWin.close()
                }
                for step in 0..<20 {
                    try await Task.sleep(for: .milliseconds(50))
                    if step >= 2 && targetScreen.maximumExtendedDynamicRangeColorComponentValue > 1.05 {
                        break
                    }
                }
                let captured = try await CaptureService.captureWindow(id: CGWindowID(probeWin.windowNumber), ignoreShadows: true)
                guard captured.image.bitsPerComponent == 16,
                      captured.isHDR,
                      captured.hdrMetadata.peakLinear >= 3.2,
                      captured.hdrMetadata.contentHeadroom >= 3.2,
                      captured.sdrReferenceImage?.bitsPerComponent == 8 else {
                    throw HDRVerificationError.checkFailed(
                        "Stage 1 实时捕获未达预期 bpc=\(captured.image.bitsPerComponent) peak=\(captured.hdrMetadata.peakLinear) hr=\(captured.hdrMetadata.contentHeadroom) sdrRef=\(String(describing: captured.sdrReferenceImage?.bitsPerComponent))"
                    )
                }
                stage1Image = captured.image
                stage1SDRRefBPC = captured.sdrReferenceImage?.bitsPerComponent ?? -1
                stage1Headroom = captured.hdrMetadata.contentHeadroom
                stageLog.append(String(
                    format: "S1(live): bpc=16 peak=%.2f hr=%.2f sdrRefBPC=%d",
                    captured.hdrMetadata.peakLinear,
                    stage1Headroom,
                    stage1SDRRefBPC
                ))
            } else {
                let meta = HDRImageInspector.inspect(syntheticPatch)
                let sdrRef = HDRToneMapper.toneMapToSDRDisplayP3(syntheticPatch, sourceHeadroom: 4.0)
                guard meta.isHDR, sdrRef?.bitsPerComponent == 8 else {
                    throw HDRVerificationError.checkFailed("Stage 1 SDR 主机合成回退校验失败")
                }
                stage1Image = syntheticPatch
                stage1SDRRefBPC = sdrRef?.bitsPerComponent ?? -1
                stage1Headroom = meta.contentHeadroom
                stageLog.append(String(
                    format: "S1(synthetic-fallback): bpc=16 peak=%.2f hr=%.2f sdrRefBPC=%d",
                    meta.peakLinear,
                    stage1Headroom,
                    stage1SDRRefBPC
                ))
            }

            // Stage 2: Float16 render + Metal Backdrop + annotations + rotate
            let backdropCfg = BackdropPalette.config(
                for: .oceanTeal,
                padding: 24,
                logicalSize: CGSize(width: stage1Image.width, height: stage1Image.height)
            )
            let doc = AnnotationDocument(
                image: stage1Image,
                scale: 1.0,
                annotations: [
                    Annotation(kind: .rectangle, start: CGPoint(x: 16, y: 16), end: CGPoint(x: 96, y: 72), color: .red, lineWidth: 3),
                    Annotation(kind: .arrow, start: CGPoint(x: 24, y: 110), end: CGPoint(x: 140, y: 140), color: RGBAColor(red: 0.1, green: 0.6, blue: 1.0), lineWidth: 4),
                    Annotation(kind: .blur, start: CGPoint(x: 140, y: 20), end: CGPoint(x: 210, y: 80), blurStyle: .cleanMatte),
                    Annotation(kind: .spotlight, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 220, y: 220), dimOpacity: 0.4),
                    Annotation(kind: .magnifier, start: CGPoint(x: 40, y: 160), end: CGPoint(x: 100, y: 220), magnification: 2.0)
                ],
                backdrop: backdropCfg
            )
            guard let rendered = AnnotationRenderer.render(document: doc) else {
                throw HDRVerificationError.checkFailed("Stage 2 Float16 渲染返回 nil")
            }
            let renderedMeta = HDRImageInspector.inspect(rendered)
            guard rendered.bitsPerComponent == 16, renderedMeta.isHDR, renderedMeta.peakLinear >= 3.2 else {
                throw HDRVerificationError.checkFailed(
                    "Stage 2 渲染未保留 HDR bpc=\(rendered.bitsPerComponent) peak=\(renderedMeta.peakLinear)"
                )
            }
            var rotDoc = AnnotationDocument(image: stage1Image, scale: 1.0)
            try rotDoc.rotateClockwise()
            let rotMeta = HDRImageInspector.inspect(rotDoc.image)
            guard rotDoc.image.bitsPerComponent == 16, rotMeta.peakLinear >= 3.2 else {
                throw HDRVerificationError.checkFailed(
                    "Stage 2 旋转未保留 HDR bpc=\(rotDoc.image.bitsPerComponent) peak=\(rotMeta.peakLinear)"
                )
            }
            stageLog.append(String(format: "S2(render+rot): bpc=16 peak=%.2f rotPeak=%.2f", renderedMeta.peakLinear, rotMeta.peakLinear))

            // Stage 3: Live WindowServer EDR surfaces + SDR preview toggle
            if hasEDRDisplay, let targetScreen = edrScreen {
                let origin = NSPoint(
                    x: targetScreen.frame.midX - CGFloat(rendered.width) / 2,
                    y: targetScreen.frame.midY - CGFloat(rendered.height) / 2
                )
                let anchorRect = NSRect(origin: origin, size: NSSize(width: rendered.width, height: rendered.height))

                let pinnedPanel = PinnedImagePanel(image: rendered, scale: 1.0, anchorRect: anchorRect)
                pinnedPanel.orderFrontRegardless()
                pinnedPanel.displayIfNeeded()
                CATransaction.flush()
                defer {
                    pinnedPanel.orderOut(nil)
                    pinnedPanel.close()
                }
                let pinnedCap = try await waitAndCaptureWindow(windowNumber: pinnedPanel.windowNumber, screen: targetScreen, minSteps: 3)
                guard pinnedCap.image.bitsPerComponent == 16, pinnedCap.isHDR, pinnedCap.hdrMetadata.peakLinear >= 3.0 else {
                    throw HDRVerificationError.checkFailed(
                        "Stage 3 PinnedImagePanel EDR 未达预期 bpc=\(pinnedCap.image.bitsPerComponent) peak=\(pinnedCap.hdrMetadata.peakLinear)"
                    )
                }
                pinnedPanel.orderOut(nil)
                pinnedPanel.close()

                let canvasWin = NSWindow(
                    contentRect: anchorRect,
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                canvasWin.title = "AirCapHDRVerifyCanvas"
                canvasWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                canvasWin.level = .floating
                canvasWin.isOpaque = true
                canvasWin.isReleasedWhenClosed = false
                let canvasStore = EditorStore(document: AnnotationDocument(image: rendered, scale: 1.0))
                canvasStore.viewportState.zoom = 1.0
                let canvasView = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: rendered.width, height: rendered.height))
                let canvasDriver = EditorCanvasVerificationDriver(canvas: canvasView)
                canvasDriver.attach(store: canvasStore)
                canvasWin.contentView = canvasView
                canvasWin.orderFrontRegardless()
                canvasWin.displayIfNeeded()
                CATransaction.flush()
                defer {
                    canvasWin.orderOut(nil)
                    canvasWin.close()
                }
                let canvasEDRCap = try await waitAndCaptureWindow(windowNumber: canvasWin.windowNumber, screen: targetScreen, minSteps: 3)
                guard canvasEDRCap.image.bitsPerComponent == 16, canvasEDRCap.isHDR, canvasEDRCap.hdrMetadata.peakLinear >= 3.0 else {
                    throw HDRVerificationError.checkFailed(
                        "Stage 3 EditorCanvasView EDR 未达预期 bpc=\(canvasEDRCap.image.bitsPerComponent) peak=\(canvasEDRCap.hdrMetadata.peakLinear)"
                    )
                }

                canvasStore.viewportState.isHDRPreviewEnabled = false
                canvasDriver.refreshEDR()
                canvasWin.displayIfNeeded()
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(250))
                let canvasSDRCap = try await waitAndCaptureWindow(windowNumber: canvasWin.windowNumber, screen: targetScreen, minSteps: 1)
                guard canvasSDRCap.image.bitsPerComponent == 8, !canvasSDRCap.isHDR, canvasSDRCap.hdrMetadata.peakLinear <= 1.02 else {
                    throw HDRVerificationError.checkFailed(
                        "Stage 3 SDR 预览未降级 bpc=\(canvasSDRCap.image.bitsPerComponent) peak=\(canvasSDRCap.hdrMetadata.peakLinear)"
                    )
                }
                stageLog.append(String(
                    format: "S3(live-surfaces): pinPeak=%.2f canvasEDRPeak=%.2f canvasSDRPeak=%.2f",
                    pinnedCap.hdrMetadata.peakLinear,
                    canvasEDRCap.hdrMetadata.peakLinear,
                    canvasSDRCap.hdrMetadata.peakLinear
                ))
            } else {
                stageLog.append("S3(skipped-sdr-host)")
            }

            // Stage 4: On-disk HEIC/JPEG ISO Gain Map, PQ16 PNG & Option 1 Clipboard
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("aircap-hdr-verify-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let hdrDecodeOpts: [CFString: Any] = [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR]

            let heicURL = try await ImageOutputService.saveDirectly(
                image: rendered,
                scale: 1.0,
                format: .heic,
                quality: 0.88,
                filenameTemplate: "hdr-soak",
                directory: tempDir
            )
            let heicData = try Data(contentsOf: heicURL)
            let (heicSDRBPC, heicPeak, heicHasGM) = try inspectGainMapFile(data: heicData, hdrDecodeOpts: hdrDecodeOpts)
            guard heicHasGM, heicSDRBPC == 8, heicPeak >= 3.0 else {
                throw HDRVerificationError.checkFailed("Stage 4 HEIC 校验失败 gm=\(heicHasGM) sdrBPC=\(heicSDRBPC) peak=\(heicPeak)")
            }

            let jpegURL = try await ImageOutputService.saveDirectly(
                image: rendered,
                scale: 1.0,
                format: .jpeg,
                quality: 0.88,
                filenameTemplate: "hdr-soak",
                directory: tempDir
            )
            let jpegData = try Data(contentsOf: jpegURL)
            let (jpegSDRBPC, jpegPeak, jpegHasGM) = try inspectGainMapFile(data: jpegData, hdrDecodeOpts: hdrDecodeOpts)
            guard jpegHasGM, jpegSDRBPC == 8, jpegPeak >= 3.0 else {
                throw HDRVerificationError.checkFailed("Stage 4 JPEG 校验失败 gm=\(jpegHasGM) sdrBPC=\(jpegSDRBPC) peak=\(jpegPeak)")
            }

            let pngURL = try await ImageOutputService.saveDirectly(
                image: rendered,
                scale: 1.0,
                format: .png,
                quality: 1.0,
                filenameTemplate: "hdr-soak",
                directory: tempDir
            )
            let pngData = try Data(contentsOf: pngURL)
            guard let pngSrc = CGImageSourceCreateWithData(pngData as CFData, nil),
                  let pngDecoded = CGImageSourceCreateImageAtIndex(pngSrc, 0, nil) else {
                throw HDRVerificationError.checkFailed("Stage 4 PNG 解码失败")
            }
            let pngPeak = HDRImageInspector.inspect(pngDecoded).peakLinear
            guard pngDecoded.bitsPerComponent == 16, pngPeak >= 3.2 else {
                throw HDRVerificationError.checkFailed("Stage 4 PNG PQ16 校验失败 bpc=\(pngDecoded.bitsPerComponent) peak=\(pngPeak)")
            }

            let clipPayload = try await ImageOutputService.encodePasteboardPayload(image: rendered, scale: 2.0)
            guard let clipSrc = CGImageSourceCreateWithData(clipPayload.pngData as CFData, nil),
                  let clipImg = CGImageSourceCreateImageAtIndex(clipSrc, 0, nil) else {
                throw HDRVerificationError.checkFailed("Stage 4 剪贴板 PNG 解码失败")
            }
            let clipMeta = HDRImageInspector.inspect(clipImg)
            guard clipImg.bitsPerComponent == 8,
                  clipImg.colorSpace?.name == CGColorSpace.displayP3,
                  clipImg.contentHeadroom <= 1.01,
                  !clipMeta.isHDR else {
                throw HDRVerificationError.checkFailed(
                    "Stage 4 选项 1 剪贴板校验失败 bpc=\(clipImg.bitsPerComponent) cs=\(String(describing: clipImg.colorSpace?.name)) hr=\(clipImg.contentHeadroom) isHDR=\(clipMeta.isHDR)"
                )
            }
            stageLog.append(String(
                format: "S4(export): heic=%dB(peak=%.2f) jpeg=%dB(peak=%.2f) png=%dB(peak=%.2f) clip=8bpc/P3/SDR",
                heicData.count, heicPeak,
                jpegData.count, jpegPeak,
                pngData.count, pngPeak
            ))

            // Stage 5: 20-cycle end-to-end soak & memory/FD audit
            for _ in 0..<2 {
                if let frame = AnnotationRenderer.render(document: doc) {
                    _ = try ImageOutputService.encodedData(image: frame, scale: 1.0, format: .heic, quality: 0.88)
                    _ = try ImageOutputService.encodedData(image: frame, scale: 1.0, format: .jpeg, quality: 0.88)
                    _ = try await ImageOutputService.encodePasteboardPayload(image: frame, scale: 2.0)
                }
            }
            AnnotationRenderer.clearRenderCaches()
            BackdropRenderer.clearCache()
            let startFootprintMiB = Double(hdrVerifyFootprintBytes()) / 1_048_576.0
            let startFDs = hdrVerifyOpenFDCount()

            for _ in 0..<20 {
                guard let frame = AnnotationRenderer.render(document: doc) else {
                    throw HDRVerificationError.checkFailed("Stage 5 soak 渲染失败")
                }
                _ = try ImageOutputService.encodedData(image: frame, scale: 1.0, format: .heic, quality: 0.88)
                _ = try ImageOutputService.encodedData(image: frame, scale: 1.0, format: .jpeg, quality: 0.88)
                _ = try await ImageOutputService.encodePasteboardPayload(image: frame, scale: 2.0)
            }
            AnnotationRenderer.clearRenderCaches()
            BackdropRenderer.clearCache()
            let endFootprintMiB = Double(hdrVerifyFootprintBytes()) / 1_048_576.0
            let endFDs = hdrVerifyOpenFDCount()
            let deltaMiB = endFootprintMiB - startFootprintMiB
            let fdDelta = endFDs - startFDs
            guard deltaMiB <= 64.0, abs(fdDelta) <= 2 else {
                throw HDRVerificationError.checkFailed(
                    String(format: "Stage 5 soak 越界 deltaMiB=%.2f fdDelta=%d", deltaMiB, fdDelta)
                )
            }
            stageLog.append(String(format: "S5(soak20): deltaMiB=%.2f fdDelta=%d", deltaMiB, fdDelta))

            // Stage 6: Emergency kill-switch rollback check
            try HDRPolicy.withOverrides([HDRPolicy.pipelineKey: false]) {
                guard ImageExportFormat.allCases == [.png, .jpeg] else {
                    throw HDRVerificationError.checkFailed("Stage 6 kill-switch allCases 校验失败")
                }
                guard let sdrRendered = AnnotationRenderer.render(document: doc),
                      sdrRendered.bitsPerComponent == 8 else {
                    throw HDRVerificationError.checkFailed("Stage 6 kill-switch 渲染未回落 8-bit")
                }
                let sdrJPEG = try ImageOutputService.encodedData(image: rendered, scale: 1.0, format: .jpeg, quality: 0.88)
                guard let src = CGImageSourceCreateWithData(sdrJPEG.data as CFData, nil),
                      CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) == nil else {
                    throw HDRVerificationError.checkFailed("Stage 6 kill-switch JPEG 仍包含 ISO Gain Map")
                }
            }
            stageLog.append("S6(kill-switch): ok")

            let message = "HDR 全管线端到端验证通过；" + stageLog.joined(separator: "；") + "\n"
            try message.write(
                to: VerificationPaths.outputURL(filename: "prismshot-hdr-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            let partial = stageLog.isEmpty ? "" : "（已完成：\(stageLog.joined(separator: "；"))）"
            try? "HDR 全管线端到端验证失败：\(error.localizedDescription)\(partial)\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-hdr-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        NSApp.terminate(nil)
    }

    private func makeHDRVerifyFloat16Patch(
        width: Int,
        height: Int,
        fill: Float,
        headroom: Float
    ) -> CGImage {
        let ctx = BitmapContextFactory.makeContext(
            width: width,
            height: height,
            precision: .hdrFloat16,
            alphaInfo: .premultipliedLast
        )!
        let fp = ctx.data!.assumingMemoryBound(to: Float16.self)
        let f = Float16(fill)
        for i in 0..<(width * height) {
            let off = i * 4
            fp[off] = f
            fp[off + 1] = f
            fp[off + 2] = f
            fp[off + 3] = 1.0
        }
        return BitmapContextFactory.makeCGImage(from: ctx, headroom: headroom)!
    }

    private func waitAndCaptureWindow(
        windowNumber: Int,
        screen: NSScreen,
        minSteps: Int
    ) async throws -> CapturedImage {
        for step in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            if step >= minSteps && screen.maximumExtendedDynamicRangeColorComponentValue > 1.05 {
                break
            }
        }
        return try await CaptureService.captureWindow(id: CGWindowID(windowNumber), ignoreShadows: true)
    }

    private func inspectGainMapFile(
        data: Data,
        hdrDecodeOpts: [CFString: Any]
    ) throws -> (sdrBPC: Int, hdrPeak: Float, hasISOGainMap: Bool) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let sdr = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let hdr = CGImageSourceCreateImageAtIndex(src, 0, hdrDecodeOpts as CFDictionary) else {
            throw HDRVerificationError.checkFailed("Gain Map 文件解码失败")
        }
        let hasGM = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
        let peak = HDRImageInspector.inspect(hdr).peakLinear
        return (sdr.bitsPerComponent, peak, hasGM)
    }
}
