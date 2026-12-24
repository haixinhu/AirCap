import AppKit
import CoreGraphics
import SwiftUI
import Testing
@testable import AirCapCore

@Suite("ScrollingHUDLayoutTests", .serialized)
@MainActor
struct ScrollingHUDLayoutTests {
    private static func makeThumb(width: Int = 312, height: Int = 520, dark: Bool = false) throws -> NSImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(dark ? CGColor(srgbRed: 0.11, green: 0.12, blue: 0.15, alpha: 1) : CGColor(srgbRed: 0.99, green: 0.99, blue: 1.0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = try #require(ctx.makeImage())
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }

    private static func fittingSize(for model: ScrollingHUDModel) -> NSSize {
        let view = ScrollingCaptureHUDView(
            model: model,
            onCancel: {},
            onEdit: {},
            onSave: {},
            onFinish: {}
        )
        let hosting = NSHostingView(rootView: view)
        hosting.layoutSubtreeIfNeeded()
        return hosting.fittingSize
    }

    @Test("S1 HUD stays compact (<= 190pt) and has 0pt height jitter across warning and extended states")
    func compactWidthAndZeroHeightJitter() throws {
        let thumb = try Self.makeThumb()

        let preparing = ScrollingHUDModel()
        preparing.phase = .preparing
        let prepSize = Self.fittingSize(for: preparing)
        #expect(prepSize.width <= 190)

        let capturing = ScrollingHUDModel()
        capturing.phase = .capturing
        capturing.pixelWidth = 1280
        capturing.totalHeight = 2480
        capturing.hasExtendedContent = false
        capturing.thumbnail = thumb
        capturing.previewIsCroppedTop = true
        let capSize = Self.fittingSize(for: capturing)
        #expect(capSize.width <= 190)

        let extended = ScrollingHUDModel()
        extended.phase = .capturing
        extended.pixelWidth = 1280
        extended.totalHeight = 2480
        extended.hasExtendedContent = true
        extended.thumbnail = thumb
        extended.previewIsCroppedTop = true
        let extSize = Self.fittingSize(for: extended)
        #expect(abs(extSize.height - capSize.height) < 0.5)

        let warning = ScrollingHUDModel()
        warning.phase = .pausedTooFast
        warning.pixelWidth = 1280
        warning.totalHeight = 2480
        warning.hasExtendedContent = true
        warning.statusHint = "滚动太快已断开，请稍微回滚后缓慢滚动"
        warning.thumbnail = thumb
        warning.previewIsCroppedTop = true
        let warnSize = Self.fittingSize(for: warning)
        #expect(abs(warnSize.height - capSize.height) < 0.5)
        #expect(abs(warnSize.width - capSize.width) < 0.5)
    }

    @Test("Non-activating scrolling HUD panel keeps vivid blue checkmark and clear zero-fog Liquid Glass")
    func nonActivatingPanelPreservesVividBlueCTAAndClearGlass() throws {
        let model = ScrollingHUDModel()
        model.phase = .capturing
        model.pixelWidth = 1280
        model.totalHeight = 2480
        model.hasExtendedContent = true
        model.thumbnail = try Self.makeThumb()

        let hudView = ScrollingCaptureHUDView(
            model: model,
            onCancel: {},
            onEdit: {},
            onSave: {},
            onFinish: {}
        )
        let panel = ScrollingFloatingHUDPanel(
            contentRect: NSRect(x: -2000, y: -2000, width: 188, height: 340),
            rootView: hudView
        )
        defer { panel.close() }
        panel.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))

        #expect(!panel.hasShadow)
        #expect(!panel.isKeyWindow)

        let rootLayer = try #require(panel.contentView?.layer)
        var foundVividBlueCTA = false
        var glassFilterCount = 0
        var allGlassClear = true

        func walk(_ layer: CALayer) {
            if let bg = layer.backgroundColor, bg.alpha > 0.8,
               let srgb = bg.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
               let comps = srgb.components, comps.count >= 3 {
                if comps[2] > 0.7 && comps[0] < 0.25 {
                    foundVividBlueCTA = true
                }
            }
            if let filters = layer.filters {
                for item in filters {
                    let obj = item as AnyObject
                    if (obj.value(forKey: "name") as? String) == "glassBackground" {
                        glassFilterCount += 1
                        let lighten = (obj.value(forKey: "inputBlurFillLightenOpacity") as? NSNumber)?.doubleValue ?? -1
                        let innerRef = (obj.value(forKey: "inputInnerRefractionAmount") as? NSNumber)?.doubleValue ?? 0
                        if abs(lighten) > 1e-4 || innerRef > -20.0 {
                            allGlassClear = false
                        }
                    }
                }
            }
            for sub in layer.sublayers ?? [] {
                walk(sub)
            }
        }
        walk(rootLayer)

        #expect(foundVividBlueCTA)
        #expect(glassFilterCount >= 1)
        #expect(allGlassClear)
    }
}
