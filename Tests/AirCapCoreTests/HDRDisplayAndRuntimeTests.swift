@testable import AirCapCore
import AnnotationEditorKit
import AppKit
import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit
import OutputAndCloudKit
import QuartzCore
import Testing

@MainActor
struct HDRDisplaySurfaceTests {
    private static func makeFloat16P3(
        width: Int,
        height: Int,
        fill: Float16 = 0.35,
        hotRect: (x0: Int, y0: Int, x1: Int, y1: Int, value: Float16)? = nil,
        headroom: Float = 4.0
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
        let info = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
        )
        let raw = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bpr,
            space: BitmapContextFactory.extendedLinearDisplayP3,
            bitmapInfo: info,
            provider: CGDataProvider(data: data as CFData)!,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )!
        return headroom > 1.001 ? BitmapContextFactory.attachingHeadroom(headroom, to: raw) : raw
    }

    private static func makeSDRDisplayP3(width: Int, height: Int) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.25, 0.50, 0.85, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    @Test
    func displayFlagDefaultsOffKeepsCanvasPinnedAndSelectionStandard() {
        #expect(!HDRFeatureFlags.displayEnabled)
        let hdrImg = Self.makeFloat16P3(
            width: 96,
            height: 96,
            fill: 0.4,
            hotRect: (x0: 24, y0: 24, x1: 60, y1: 60, value: 4.0),
            headroom: 4.0
        )

        HDRFeatureFlags.withOverrides([HDRFeatureFlags.displayKey: false]) {
            let store = EditorStore(document: AnnotationDocument(image: hdrImg, scale: 1.0))
            let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 96, height: 96))
            canvas.store = store
            canvas.syncLayerMode()
            #expect(canvas.staticLayerDynamicRangeForTesting == .standard)
            #expect(canvas.staticLayerHeadroomForTesting == 0)
            #expect(canvas.overlayLayerDynamicRangeForTesting == .standard)

            let panel = PinnedImagePanel(image: hdrImg, scale: 1.0)
            #expect(!panel.isEDRActiveForTesting)
            #expect(panel.edrHeadroomForTesting == 0)

            let areaView = AreaSelectionView(
                snapshot: nil,
                image: hdrImg,
                scale: 1.0,
                cgFrame: ScreenRect(x: 0, y: 0, width: 96, height: 96),
                displayID: 1,
                mode: .interactiveArea
            )
            #expect(areaView.snapshotLayerDynamicRangeForTesting == .standard)
            #expect(areaView.snapshotLayerHeadroomForTesting == 0)
        }
    }

    @Test
    func editorCanvasActivatesEDRAndTogglesSDRPreviewAndDowngradesOnSDRCrop() {
        let hdrImg = Self.makeFloat16P3(
            width: 120,
            height: 120,
            fill: 0.4,
            hotRect: (x0: 72, y0: 72, x1: 104, y1: 104, value: 4.0),
            headroom: 4.0
        )

        HDRFeatureFlags.withOverrides([HDRFeatureFlags.displayKey: true]) {
            let store = EditorStore(document: AnnotationDocument(image: hdrImg, scale: 1.0))
            #expect(store.isHDRDocument)
            let canvas = EditorCanvasView(frame: NSRect(x: 0, y: 0, width: 120, height: 120))
            canvas.store = store
            canvas.syncLayerMode()

            #expect(canvas.staticLayerDynamicRangeForTesting == .high)
            #expect((canvas.staticLayerHeadroomForTesting ?? 0) >= 3.9)
            #expect(canvas.overlayLayerDynamicRangeForTesting == .standard)

            // Add vector annotation and verify rendered staticLayer.contents preserves Float16 4.0x peak
            store.addAnnotation(Annotation(
                kind: .rectangle,
                start: CGPoint(x: 4, y: 4),
                end: CGPoint(x: 24, y: 24),
                color: .red,
                lineWidth: 2
            ))
            canvas.invalidateCanvas()
            if let hdrContents = canvas.staticLayerContentsForTesting {
                #expect(hdrContents.bitsPerComponent == 16)
                #expect(hdrContents.contentHeadroom >= 3.9)
                #expect(HDRImageInspector.inspect(hdrContents).peakLinear >= 3.9)
            } else {
                Issue.record("Expected headroom-tagged Float16 CGImage on staticLayer.contents")
            }

            store.isHDRPreviewEnabled = false
            canvas.syncEDRDisplayState()
            #expect(canvas.staticLayerDynamicRangeForTesting == .standard)
            #expect(canvas.staticLayerHeadroomForTesting == 0)
            #expect(canvas.staticLayerContentsForTesting == nil)

            store.isHDRPreviewEnabled = true
            canvas.syncEDRDisplayState()
            #expect(canvas.staticLayerDynamicRangeForTesting == .high)
            #expect((canvas.staticLayerHeadroomForTesting ?? 0) >= 3.9)

            // Crop strictly into the pure-SDR top-left region (0..40, 0..40)
            store.pendingCrop = CGRect(x: 0, y: 0, width: 40, height: 40)
            store.applyCrop()
            canvas.syncEDRDisplayState()
            #expect(!store.isHDRDocument)
            #expect(canvas.staticLayerDynamicRangeForTesting == .standard)
            #expect(canvas.staticLayerHeadroomForTesting == 0)
        }
    }

    @Test
    func pinnedPanelEnablesEDRForHDRAndStaysStandardForSDR() {
        let hdrImg = Self.makeFloat16P3(
            width: 80,
            height: 80,
            fill: 0.5,
            hotRect: (x0: 10, y0: 10, x1: 30, y1: 30, value: 4.0),
            headroom: 4.0
        )
        let sdrImg = Self.makeSDRDisplayP3(width: 80, height: 80)

        HDRFeatureFlags.withOverrides([HDRFeatureFlags.displayKey: true]) {
            let hdrPanel = PinnedImagePanel(image: hdrImg, scale: 1.0)
            #expect(hdrPanel.isEDRActiveForTesting)
            #expect(hdrPanel.edrHeadroomForTesting >= 3.9)

            let sdrPanel = PinnedImagePanel(image: sdrImg, scale: 1.0)
            #expect(!sdrPanel.isEDRActiveForTesting)
            #expect(sdrPanel.edrHeadroomForTesting == 0)
        }
    }

    @Test
    func areaSelectionViewActivatesEDRForHDRSnapshot() {
        let hdrImg = Self.makeFloat16P3(
            width: 80,
            height: 80,
            fill: 0.5,
            hotRect: (x0: 20, y0: 20, x1: 50, y1: 50, value: 3.5),
            headroom: 3.5
        )
        HDRFeatureFlags.withOverrides([HDRFeatureFlags.displayKey: true]) {
            let areaView = AreaSelectionView(
                snapshot: nil,
                image: hdrImg,
                scale: 1.0,
                cgFrame: ScreenRect(x: 0, y: 0, width: 80, height: 80),
                displayID: 1,
                mode: .interactiveArea
            )
            #expect(areaView.snapshotLayerDynamicRangeForTesting == .high)
            #expect((areaView.snapshotLayerHeadroomForTesting ?? 0) >= 3.4)
        }
    }
}

@Suite(.serialized)
@MainActor
struct HDRRuntimeAndRolloutTests {
    @Test
    func runtimeDefaultsRespectPrecedenceAndEmergencyKillSwitch() {
        defer { HDRFeatureFlags.clearRuntimeDefaults() }
        HDRFeatureFlags.clearRuntimeDefaults()

        #expect(!HDRFeatureFlags.pipelineEnabled)
        #expect(!HDRFeatureFlags.captureEnabled)
        #expect(!HDRFeatureFlags.renderEnabled)
        #expect(!HDRFeatureFlags.displayEnabled)
        #expect(!HDRFeatureFlags.exportEnabled)
        #expect(!HDRFeatureFlags.metalBackdropEnabled)

        HDRFeatureFlags.setRuntimeDefault(true, forKey: HDRFeatureFlags.pipelineKey)
        #expect(HDRFeatureFlags.pipelineEnabled)
        #expect(HDRFeatureFlags.captureEnabled)
        #expect(HDRFeatureFlags.renderEnabled)
        #expect(HDRFeatureFlags.displayEnabled)
        #expect(HDRFeatureFlags.exportEnabled)
        #expect(HDRFeatureFlags.metalBackdropEnabled)

        HDRFeatureFlags.withOverrides([HDRFeatureFlags.captureKey: false]) {
            #expect(!HDRFeatureFlags.captureEnabled)
            #expect(HDRFeatureFlags.renderEnabled)
            #expect(HDRFeatureFlags.displayEnabled)
            #expect(HDRFeatureFlags.exportEnabled)
            #expect(HDRFeatureFlags.metalBackdropEnabled)
        }

        HDRFeatureFlags.withOverrides([HDRFeatureFlags.pipelineKey: false]) {
            #expect(!HDRFeatureFlags.pipelineEnabled)
            #expect(!HDRFeatureFlags.captureEnabled)
            #expect(!HDRFeatureFlags.renderEnabled)
            #expect(!HDRFeatureFlags.displayEnabled)
            #expect(!HDRFeatureFlags.exportEnabled)
            #expect(!HDRFeatureFlags.metalBackdropEnabled)
        }

        HDRFeatureFlags.clearRuntimeDefaults()
        #expect(!HDRFeatureFlags.pipelineEnabled)
        #expect(!HDRFeatureFlags.metalBackdropEnabled)
    }

    @Test
    func productionHDRRuntimePersistsHEICAndDowngradesCleanlyWhenDisabled() throws {
        let suiteName = "com.aircap.tests.hdr5.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer {
            AirCapAppBootstrap.shared.resetProductionHDRRuntimeForTesting()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let initialPrefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(initialPrefs.hdrEnabled)

        AirCapAppBootstrap.shared.configureProductionHDRRuntime(defaults: defaults)
        #expect(HDRFeatureFlags.pipelineEnabled)
        #expect(HDRFeatureFlags.metalBackdropEnabled)
        #expect(ImageExportFormat.allCases == [.png, .jpeg, .heic])

        let prefs = AppPreferences(defaults: defaults, manageSystemServices: false)
        prefs.exportFormat = .heic
        #expect(prefs.exportFormat == .heic)
        #expect(abs(prefs.exportQuality - 0.88) < 1e-6)

        let reloadedEnabled = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(reloadedEnabled.hdrEnabled)
        #expect(reloadedEnabled.exportFormat == .heic)
        #expect(abs(reloadedEnabled.exportQuality - 0.88) < 1e-6)

        prefs.onHDREnabledChanged = { enabled in
            HDRFeatureFlags.setRuntimeDefault(enabled, forKey: HDRFeatureFlags.pipelineKey)
            if !enabled && prefs.exportFormat == .heic {
                prefs.exportFormat = .jpeg
            }
        }
        prefs.hdrEnabled = false
        #expect(!HDRFeatureFlags.pipelineEnabled)
        #expect(ImageExportFormat.allCases == [.png, .jpeg])
        #expect(prefs.exportFormat == .jpeg)
        #expect(abs(prefs.exportQuality - 0.88) < 1e-6)

        let reloadedDisabled = AppPreferences(defaults: defaults, manageSystemServices: false)
        #expect(!reloadedDisabled.hdrEnabled)
        #expect(reloadedDisabled.exportFormat == .jpeg)
    }
}
