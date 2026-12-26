import CoreFoundationKit
import CoreGraphics
import Foundation
import Testing

@Suite("HDRPolicyTests", .serialized)
struct HDRPolicyTests {
    private static func makeFloat16HDRImage(width: Int = 32, height: Int = 32, peak: Float16 = 4.0) throws -> CGImage {
        let bpr = width * 8
        var data = Data(count: bpr * height)
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let fp = base.assumingMemoryBound(to: Float16.self)
            for i in 0..<(width * height) {
                fp[i * 4] = peak
                fp[i * 4 + 1] = 0.5
                fp[i * 4 + 2] = 0.5
                fp[i * 4 + 3] = 1.0
            }
        }
        let info = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder16Little.rawValue
        )
        let provider = try #require(CGDataProvider(data: data as CFData))
        let raw = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: bpr,
            space: BitmapContextFactory.extendedLinearDisplayP3,
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ))
        return BitmapContextFactory.attachingHeadroom(Float(peak), to: raw)
    }

    @Test("AIRCAP_HDR_KILL_SWITCH=1 atomically disables all 5 stages and =0/unset restores HDR across env spellings")
    func killSwitchEnvironmentResolutionAndRestoration() {
        defer { HDRPolicy.clearRuntimeDefaults() }
        HDRPolicy.clearRuntimeDefaults()

        // Default unset state is fully disabled.
        let defaultPolicy = HDRPolicy.resolve(environment: [:])
        #expect(defaultPolicy == .disabled)

        let allOnEnv: [String: String] = [
            HDRPolicy.pipelineKey: "1",
            HDRPolicy.captureKey: "1",
            HDRPolicy.renderKey: "1",
            HDRPolicy.displayKey: "1",
            HDRPolicy.exportKey: "1",
            HDRPolicy.metalBackdropKey: "1"
        ]
        let enabledPolicy = HDRPolicy.resolve(environment: allOnEnv)
        #expect(enabledPolicy.isEnabled)
        #expect(enabledPolicy.allowsCapture)
        #expect(enabledPolicy.allowsRender)
        #expect(enabledPolicy.allowsDisplay)
        #expect(enabledPolicy.allowsExport)
        #expect(enabledPolicy.allowsMetalBackdrop)

        // Runtime defaults enabled too — kill switch must still override everything atomically.
        HDRPolicy.setRuntimeEnabled(true)
        HDRPolicy.setRuntimeMetalBackdropEnabled(true)

        for engagedToken in ["1", "true", "TRUE", "yes", " 1 "] {
            var env = allOnEnv
            env[HDRPolicy.killSwitchKey] = engagedToken
            let killed = HDRPolicy.resolve(environment: env)
            #expect(killed == .disabled, "Kill switch token '\(engagedToken)' must disable all 5 HDR stages")
            #expect(!killed.isEnabled)
            #expect(!killed.allowsCapture)
            #expect(!killed.allowsRender)
            #expect(!killed.allowsDisplay)
            #expect(!killed.allowsExport)
            #expect(!killed.allowsMetalBackdrop)
        }

        for disengagedToken in ["0", "false", "no", ""] {
            var env = allOnEnv
            env[HDRPolicy.killSwitchKey] = disengagedToken
            let restored = HDRPolicy.resolve(environment: env)
            #expect(restored.isEnabled, "Token '\(disengagedToken)' must restore HDR pipeline")
            #expect(restored.allowsCapture)
            #expect(restored.allowsRender)
            #expect(restored.allowsDisplay)
            #expect(restored.allowsExport)
            #expect(restored.allowsMetalBackdrop)
        }

        // Unset kill switch restores runtime defaults.
        let runtimeRestored = HDRPolicy.resolve(environment: [:])
        #expect(runtimeRestored.isEnabled)
        #expect(runtimeRestored.allowsCapture)
        #expect(runtimeRestored.allowsRender)
        #expect(runtimeRestored.allowsDisplay)
        #expect(runtimeRestored.allowsExport)
        #expect(runtimeRestored.allowsMetalBackdrop)
    }

    @Test("Scoped HDRPolicy.withKillSwitch interoperates cleanly with HDRPolicy.withOverrides in both nesting orders")
    func scopedKillSwitchAndOverridesInteroperability() async throws {
        defer { HDRPolicy.clearRuntimeDefaults() }
        HDRPolicy.clearRuntimeDefaults()
        let hdrImage = try Self.makeFloat16HDRImage()

        HDRPolicy.setRuntimeEnabled(true)
        HDRPolicy.setRuntimeMetalBackdropEnabled(true)
        #expect(HDRPolicy.current.isEnabled)
        #expect(BitmapContextFactory.resolvedPrecision(for: hdrImage) == .hdrFloat16)

        // Sync withKillSwitch(true) overrides runtime defaults and policy getters.
        HDRPolicy.withKillSwitch(true) {
            #expect(HDRPolicy.isKillSwitchEngaged)
            #expect(HDRPolicy.current == .disabled)
            #expect(!HDRPolicy.pipelineEnabled)
            #expect(!HDRPolicy.captureEnabled)
            #expect(!HDRPolicy.renderEnabled)
            #expect(!HDRPolicy.displayEnabled)
            #expect(!HDRPolicy.exportEnabled)
            #expect(!HDRPolicy.metalBackdropEnabled)
            #expect(BitmapContextFactory.resolvedPrecision(for: hdrImage) == .sdr8Bit)

            // Even inner HDRPolicy.withOverrides cannot defeat an active kill switch.
            HDRPolicy.withOverrides([
                HDRPolicy.pipelineKey: true,
                HDRPolicy.captureKey: true,
                HDRPolicy.renderKey: true,
                HDRPolicy.displayKey: true,
                HDRPolicy.exportKey: true,
                HDRPolicy.metalBackdropKey: true
            ]) {
                #expect(HDRPolicy.current == .disabled)
                #expect(!HDRPolicy.captureEnabled)
                #expect(!HDRPolicy.renderEnabled)
                #expect(!HDRPolicy.metalBackdropEnabled)
            }

            // Explicitly disengaging kill switch in an inner scope restores HDR cleanly.
            HDRPolicy.withKillSwitch(false) {
                #expect(!HDRPolicy.isKillSwitchEngaged)
                #expect(HDRPolicy.current.isEnabled)
                #expect(HDRPolicy.current.allowsCapture)
                #expect(HDRPolicy.current.allowsRender)
                #expect(HDRPolicy.current.allowsDisplay)
                #expect(HDRPolicy.current.allowsExport)
                #expect(HDRPolicy.current.allowsMetalBackdrop)
                #expect(BitmapContextFactory.resolvedPrecision(for: hdrImage) == .hdrFloat16)
            }
        }

        // Reversed nesting: outer scoped overrides + inner withKillSwitch(true) async.
        await HDRPolicy.withOverrides([
            HDRPolicy.pipelineKey: true,
            HDRPolicy.renderKey: true,
            HDRPolicy.exportKey: true
        ]) {
            await HDRPolicy.withKillSwitch(true) {
                await Task.yield()
                #expect(HDRPolicy.current == .disabled)
                #expect(!HDRPolicy.exportEnabled)
            }
            #expect(HDRPolicy.current.isEnabled)
            #expect(HDRPolicy.current.allowsRender)
            #expect(HDRPolicy.current.allowsExport)
        }

        // Per-stage scoped override still works when kill switch is off.
        HDRPolicy.withOverrides([HDRPolicy.renderKey: false]) {
            #expect(HDRPolicy.current.isEnabled)
            #expect(HDRPolicy.current.allowsCapture)
            #expect(!HDRPolicy.current.allowsRender)
            #expect(HDRPolicy.current.allowsDisplay)
            #expect(HDRPolicy.current.allowsExport)
            #expect(HDRPolicy.current.allowsMetalBackdrop)
        }

        HDRPolicy.clearRuntimeDefaults()
        #expect(HDRPolicy.current == .disabled)
    }
}
