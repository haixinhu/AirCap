import AirCapCore
import AppKit
import CaptureKitEngine
import Foundation
import OutputAndCloudKit

extension CaptureStore {
    func runDelaySelfTest() async {
        do {
            NSApp.activate(ignoringOtherApps: true)
            guard let screen = NSScreen.main ?? NSScreen.screens.first else {
                throw DelayVerificationError.noScreen
            }

            let start = ContinuousClock.now
            let captured = try await delayedCapture.capture(after: 1, screen: screen)
            guard start.duration(to: .now) >= .seconds(1), captured.image.width > 0 else {
                throw DelayVerificationError.delayNotObserved
            }
            try await ImageOutputService.saveForVerification(
                image: captured.image,
                scale: captured.scale,
                url: VerificationPaths.outputURL(filename: "prismshot-delay.png")
            )

            do {
                _ = try await delayedCapture.capture(after: 0, screen: screen)
                throw DelayVerificationError.invalidDelayAccepted
            } catch CaptureError.invalidDelay {
            }

            let pending = Task {
                try await delayedCapture.capture(after: 5, screen: screen)
            }
            try await Task.sleep(for: .milliseconds(200))
            delayedCapture.cancel()
            do {
                _ = try await pending.value
                throw DelayVerificationError.cancellationFailed
            } catch CaptureError.cancelled {
            }

            try "到时截图通过；取消截图通过；非法延时拒绝通过\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-delay-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            try? "延时截图自动验证失败：\(error.localizedDescription)\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-delay-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        NSApp.terminate(nil)
    }
}

private enum DelayVerificationError: LocalizedError {
    case noScreen
    case delayNotObserved
    case invalidDelayAccepted
    case cancellationFailed

    var errorDescription: String? {
        switch self {
        case .noScreen: "没有可用于延时截图测试的显示器"
        case .delayNotObserved: "实际等待时间不足或没有抓到图像"
        case .invalidDelayAccepted: "非法的 0 秒延时没有被拒绝"
        case .cancellationFailed: "取消后仍然返回了截图"
        }
    }
}
