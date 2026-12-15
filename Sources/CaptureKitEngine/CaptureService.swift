import CoreFoundation
import CoreFoundationKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

public enum CaptureError: LocalizedError {
    case screenRecordingPermissionMissing, noDisplay, displayNotFound, windowNotFound, missingImage, invalidCrop, cancelled, sessionAlreadyActive, invalidDelay

    public var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionMissing: "尚未获得屏幕录制权限"
        case .noDisplay: "ScreenCaptureKit 未返回可截取显示器"
        case .displayNotFound: "原截图显示器已断开或无法识别"
        case .windowNotFound: "目标窗口已关闭或不再可截取"
        case .missingImage: "截图接口未返回 SDR 图像"
        case .invalidCrop: "选区不在当前图像范围内"
        case .cancelled: "已取消截图"
        case .sessionAlreadyActive: "已有截图会话正在进行"
        case .invalidDelay: "延时秒数必须大于 0"
        }
    }
}

public enum CaptureService {
    public static func preflight() -> Bool { CGPreflightScreenCaptureAccess() }
    public static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    @concurrent
    public static func captureAllDisplays() async throws -> [DisplaySnapshot] {
        try await PerfMetrics.measureAsync("capture.allDisplays") {
            try ensurePermission()
            let content = try await sharedContent()
            let own = ownApplications(in: content)
            var out: [DisplaySnapshot] = []
            for display in content.displays {
                out.append(try await snapshot(display: display, excludingApplications: own))
            }
            return out
        }
    }

    @concurrent
    public static func captureDisplay(id: CGDirectDisplayID) async throws -> CapturedImage {
        try await captureDisplayRegion(id: id, localRect: nil)
    }

    @concurrent
    public static func captureDisplayRegion(id: CGDirectDisplayID, localRect: ScreenRect?) async throws -> CapturedImage {
        try ensurePermission()
        let content = try await sharedContent()
        guard let display = content.displays.first(where: { $0.displayID == id }) else { throw CaptureError.displayNotFound }
        let snap = try await snapshot(display: display, excludingApplications: ownApplications(in: content))
        if let localRect {
            let cropped = try crop(snapshot: snap, localRect: localRect)
            return CapturedImage(image: cropped.image, scale: cropped.scale, displayID: cropped.displayID, sourceName: "延时区域截图", elapsed: snap.elapsed)
        }
        return CapturedImage(image: snap.image, scale: snap.scale, displayID: snap.displayID, sourceName: "延时全屏截图", elapsed: snap.elapsed)
    }

    @concurrent
    public static func availableWindows() async throws -> [CaptureWindowDescriptor] {
        try ensurePermission()
        let content = try await sharedContent()
        let pid = ProcessInfo.processInfo.processIdentifier
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var order: [CGWindowID: Int] = [:]
        for (idx, entry) in info.enumerated() {
            if let num = entry[kCGWindowNumber as String] as? NSNumber { order[CGWindowID(num.uint32Value)] = idx }
        }
        return content.windows.compactMap { win in
            guard win.windowLayer == 0, win.owningApplication?.processID != pid, win.frame.width >= 40, win.frame.height >= 40 else { return nil }
            let owner = win.owningApplication?.applicationName ?? "未知应用"
            let title = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return CaptureWindowDescriptor(id: win.windowID, frame: ScreenRect(x: win.frame.origin.x, y: win.frame.origin.y, width: win.frame.size.width, height: win.frame.size.height), title: title.isEmpty ? owner : title, ownerName: owner)
        }.sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
    }

    @concurrent
    public static func captureWindow(id: CGWindowID, ignoreShadows: Bool = true) async throws -> CapturedImage {
        try ensurePermission()
        let content = try await sharedContent()
        guard let window = content.windows.first(where: { $0.windowID == id }) else { throw CaptureError.windowNotFound }
        let (image, scale, elapsed) = try await captureFiltered(SCContentFilter(desktopIndependentWindow: window), ignoreShadows: ignoreShadows)
        return CapturedImage(image: image, scale: scale, displayID: nil, sourceName: window.title ?? window.owningApplication?.applicationName ?? "窗口截图", elapsed: elapsed)
    }

    public static func crop(snapshot: DisplaySnapshot, localRect: ScreenRect) throws -> CapturedImage {
        let start = ContinuousClock.now
        guard let crop = PixelCropper.cropRect(localRect: localRect, scale: snapshot.scale, imageWidth: snapshot.image.width, imageHeight: snapshot.image.height),
              let image = snapshot.image.cropping(to: CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)) else {
            throw CaptureError.invalidCrop
        }
        return CapturedImage(image: image, scale: snapshot.scale, displayID: snapshot.displayID, sourceName: "区域截图", elapsed: start.duration(to: .now))
    }

    @concurrent
    private static func sharedContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    private static func ownApplications(in content: SCShareableContent) -> [SCRunningApplication] {
        let pid = ProcessInfo.processInfo.processIdentifier
        return content.applications.filter { $0.processID == pid }
    }

    @concurrent
    private static func snapshot(display: SCDisplay, excludingApplications: [SCRunningApplication]) async throws -> DisplaySnapshot {
        let filter = SCContentFilter(display: display, excludingApplications: excludingApplications, exceptingWindows: [])
        let (image, scale, elapsed) = try await captureFiltered(filter, ignoreShadows: nil)
        return DisplaySnapshot(displayID: display.displayID, cgFrame: ScreenRect(x: display.frame.origin.x, y: display.frame.origin.y, width: display.frame.size.width, height: display.frame.size.height), scale: scale, image: image, elapsed: elapsed)
    }

    @concurrent
    private static func captureFiltered(_ filter: SCContentFilter, ignoreShadows: Bool?) async throws -> (CGImage, Double, Duration) {
        let config = SCScreenshotConfiguration()
        config.width = max(1, Int(ceil(filter.contentRect.width * CGFloat(filter.pointPixelScale))))
        config.height = max(1, Int(ceil(filter.contentRect.height * CGFloat(filter.pointPixelScale))))
        config.showsCursor = false
        config.dynamicRange = .sdr
        config.displayIntent = .local
        if let ignoreShadows { config.ignoreShadows = ignoreShadows }
        let start = ContinuousClock.now
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage else { throw CaptureError.missingImage }
        return (image, Double(filter.pointPixelScale), start.duration(to: .now))
    }

    private static func ensurePermission() throws {
        guard preflight() else { throw CaptureError.screenRecordingPermissionMissing }
    }
}
