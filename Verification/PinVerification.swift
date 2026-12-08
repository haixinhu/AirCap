import AirCapCore
import AppKit
import CoreGraphics
import Foundation
import OutputAndCloudKit

extension CaptureStore {
    func runPinSelfTest() async {
        do {
            NSApp.activate(ignoringOtherApps: true)
            let image = try makePinVerificationImage()
            let panel = pinnedManager.pin(image: image, scale: 1)
            guard pinnedManager.panelCount == 1,
                  panel.level == .floating,
                  panel.collectionBehavior.contains(.canJoinAllSpaces),
                  panel.collectionBehavior.contains(.fullScreenAuxiliary),
                  panel.isMovable,
                  panel.isMovableByWindowBackground,
                  panel.contentView?.mouseDownCanMoveWindow == true,
                  panel.contentView?.acceptsFirstMouse(for: nil) == true else {
                throw PinVerificationError.windowConfiguration
            }

            let targetOrigin = NSPoint(x: panel.frame.origin.x + 40, y: panel.frame.origin.y + 30)
            panel.setFrameOrigin(targetOrigin)
            guard abs(panel.frame.origin.x - targetOrigin.x) < 1,
                  abs(panel.frame.origin.y - targetOrigin.y) < 1 else {
                throw PinVerificationError.windowConfiguration
            }

            try await Task.sleep(for: .milliseconds(150))
            let onScreen = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements],
                kCGNullWindowID
            ) as? [[String: Any]] ?? []
            guard onScreen.contains(where: {
                ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == panel.windowNumber
            }) else {
                throw PinVerificationError.windowNotVisible
            }

            panel.applyScrollZoom(delta: -1000)
            guard panel.state.zoom == 4.0 else { throw PinVerificationError.zoomFailed }
            panel.applyScrollZoom(delta: 1000)
            guard panel.state.zoom == 0.2 else { throw PinVerificationError.zoomFailed }
            panel.applyOpacityKey(5)
            guard panel.alphaValue == 0.5, !panel.hasShadow else {
                throw PinVerificationError.opacityFailed
            }
            panel.applyOpacityKey(0)
            guard panel.alphaValue == 0.5 else { throw PinVerificationError.opacityFailed }

            panel.resetZoom()
            guard panel.state.zoom == 1.0 else { throw PinVerificationError.zoomFailed }
            panel.resetOpacity()
            guard panel.state.opacity == 1.0, panel.alphaValue == 1.0, panel.hasShadow else {
                throw PinVerificationError.opacityFailed
            }
            guard panel.contentView?.menu(for: NSEvent()) != nil else {
                throw PinVerificationError.windowConfiguration
            }

            panel.close()
            guard pinnedManager.panelCount == 0, !panel.isVisible else {
                throw PinVerificationError.closeFailed
            }

            pinnedManager.closeAll()
            guard pinnedManager.panelCount == 0 else {
                throw PinVerificationError.closeFailed
            }

            try "置顶创建与可见性通过；跨桌面属性通过；缩放上下限通过；透明度与关闭通过\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-pin-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        } catch {
            try? "置顶自动验证失败：\(error.localizedDescription)\n".write(
                to: VerificationPaths.outputURL(filename: "prismshot-pin-verification.log"),
                atomically: true,
                encoding: .utf8
            )
        }
        NSApp.terminate(nil)
    }

    private func makePinVerificationImage() throws -> CGImage {
        let context = CGContext(
            data: nil,
            width: 320,
            height: 180,
            bitsPerComponent: 8,
            bytesPerRow: 1280,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        context?.setFillColor(CGColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        guard let image = context?.makeImage() else { throw PinVerificationError.imageFailed }
        return image
    }
}

private enum PinVerificationError: LocalizedError {
    case windowConfiguration
    case windowNotVisible
    case zoomFailed
    case opacityFailed
    case closeFailed
    case imageFailed

    var errorDescription: String? {
        switch self {
        case .windowConfiguration: "置顶窗口层级或跨桌面属性不正确"
        case .windowNotVisible: "置顶窗口没有出现在系统可见窗口列表"
        case .zoomFailed: "置顶窗口缩放上下限不符合预期"
        case .opacityFailed: "透明度或阴影状态不符合预期"
        case .closeFailed: "置顶窗口关闭后仍有残留"
        case .imageFailed: "无法生成置顶验证图片"
        }
    }
}
