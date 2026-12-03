import CoreFoundation
import CoreFoundationKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

public struct CapturePOCResult: Sendable {
    public let image: CGImage
    public let displayID: CGDirectDisplayID
    public let scale: Double
    public let elapsed: Duration
}

public enum CaptureError: LocalizedError {
    case screenRecordingPermissionMissing
    case noDisplay
    case displayNotFound
    case windowNotFound
    case missingImage
    case invalidCrop
    case noPreviousRegion
    case cancelled
    case sessionAlreadyActive
    case invalidDelay

    public var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionMissing: "尚未获得屏幕录制权限"
        case .noDisplay: "ScreenCaptureKit 未返回可截取显示器"
        case .displayNotFound: "原截图显示器已断开或无法识别"
        case .windowNotFound: "目标窗口已关闭或不再可截取"
        case .missingImage: "截图接口未返回 SDR 图像"
        case .invalidCrop: "选区不在当前图像范围内"
        case .noPreviousRegion: "还没有可重复的上次截图区域"
        case .cancelled: "已取消截图"
        case .sessionAlreadyActive: "已有截图会话正在进行"
        case .invalidDelay: "延时秒数必须大于 0"
        }
    }
}

public enum CaptureService {
    public static func preflight() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    @concurrent
    public static func captureAllDisplays() async throws -> [DisplaySnapshot] {
        try await PerfMetrics.measureAsync("capture.allDisplays") {
            try ensurePermission()
            let content = try await sharedContent()
            var snapshots: [DisplaySnapshot] = []
            let ownApps = ownApplications(in: content)
            for display in content.displays {
                snapshots.append(try await snapshot(display: display, excludingApplications: ownApps))
            }
            return snapshots
        }
    }

    @concurrent
    public static func captureDisplay(id: CGDirectDisplayID) async throws -> CapturedImage {
        try ensurePermission()
        let content = try await sharedContent()
        guard let display = content.displays.first(where: { $0.displayID == id }) else {
            throw CaptureError.displayNotFound
        }
        let snapshot = try await snapshot(display: display, excludingApplications: ownApplications(in: content))
        return CapturedImage(
            image: snapshot.image,
            scale: snapshot.scale,
            displayID: snapshot.displayID,
            sourceName: "全屏截图",
            elapsed: snapshot.elapsed
        )
    }

    @concurrent
    public static func captureFirstDisplay() async throws -> CapturePOCResult {
        try ensurePermission()
        let content = try await sharedContent()
        guard let display = content.displays.first else { throw CaptureError.noDisplay }
        let start = ContinuousClock.now
        let snapshot = try await snapshot(display: display, excludingApplications: ownApplications(in: content))
        return CapturePOCResult(
            image: snapshot.image,
            displayID: snapshot.displayID,
            scale: snapshot.scale,
            elapsed: start.duration(to: .now)
        )
    }

    @concurrent
    public static func availableWindows() async throws -> [CaptureWindowDescriptor] {
        try ensurePermission()
        let content = try await sharedContent()
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let info = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        var order: [CGWindowID: Int] = [:]
        for (index, entry) in info.enumerated() {
            if let number = entry[kCGWindowNumber as String] as? NSNumber {
                order[CGWindowID(number.uint32Value)] = index
            }
        }

        return content.windows.compactMap { window in
            guard window.windowLayer == 0,
                  window.owningApplication?.processID != currentPID,
                  window.frame.width >= 40,
                  window.frame.height >= 40 else {
                return nil
            }
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let owner = window.owningApplication?.applicationName ?? "未知应用"
            return CaptureWindowDescriptor(
                id: window.windowID,
                frame: ScreenRect(
                    x: window.frame.origin.x,
                    y: window.frame.origin.y,
                    width: window.frame.size.width,
                    height: window.frame.size.height
                ),
                title: title.isEmpty ? owner : title,
                ownerName: owner
            )
        }
        .sorted { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
    }

    @concurrent
    public static func captureWindow(id: CGWindowID) async throws -> CapturedImage {
        try ensurePermission()
        let content = try await sharedContent()
        guard let window = content.windows.first(where: { $0.windowID == id }) else {
            throw CaptureError.windowNotFound
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCScreenshotConfiguration()
        configuration.width = max(1, Int(ceil(filter.contentRect.width * CGFloat(filter.pointPixelScale))))
        configuration.height = max(1, Int(ceil(filter.contentRect.height * CGFloat(filter.pointPixelScale))))
        configuration.showsCursor = false
        configuration.ignoreShadows = false
        configuration.dynamicRange = .sdr
        let start = ContinuousClock.now
        let output = try await SCScreenshotManager.captureScreenshot(
            contentFilter: filter,
            configuration: configuration
        )
        guard let image = output.sdrImage else { throw CaptureError.missingImage }
        return CapturedImage(
            image: image,
            scale: Double(filter.pointPixelScale),
            displayID: nil,
            sourceName: window.title ?? window.owningApplication?.applicationName ?? "窗口截图",
            elapsed: start.duration(to: .now)
        )
    }

    public static func crop(
        snapshot: DisplaySnapshot,
        localRect: ScreenRect,
        saveAsPrevious: Bool = true
    ) throws -> CapturedImage {
        let start = ContinuousClock.now
        guard let crop = PixelCropper.cropRect(
            localRect: localRect,
            scale: snapshot.scale,
            imageWidth: snapshot.image.width,
            imageHeight: snapshot.image.height
        ) else {
            throw CaptureError.invalidCrop
        }
        let rect = CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)
        guard let image = snapshot.image.cropping(to: rect) else {
            throw CaptureError.invalidCrop
        }
        if saveAsPrevious {
            LastRegionStore.save(LastCaptureRegion(
                displayID: snapshot.displayID,
                localRect: localRect
            ))
        }
        return CapturedImage(
            image: image,
            scale: snapshot.scale,
            displayID: snapshot.displayID,
            sourceName: "区域截图",
            elapsed: start.duration(to: .now)
        )
    }

    @concurrent
    public static func repeatPreviousRegion() async throws -> CapturedImage {
        guard let region = LastRegionStore.load() else { throw CaptureError.noPreviousRegion }
        try ensurePermission()
        let content = try await sharedContent()
        guard let display = content.displays.first(where: { $0.displayID == region.displayID }) else {
            throw CaptureError.displayNotFound
        }
        let snapshot = try await snapshot(display: display, excludingApplications: ownApplications(in: content))
        let cropped = try crop(snapshot: snapshot, localRect: region.localRect, saveAsPrevious: false)
        return CapturedImage(
            image: cropped.image,
            scale: cropped.scale,
            displayID: cropped.displayID,
            sourceName: "重复上次区域",
            elapsed: cropped.elapsed.map { snapshot.elapsed + $0 }
        )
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
    private static func snapshot(
        display: SCDisplay,
        excludingApplications: [SCRunningApplication]
    ) async throws -> DisplaySnapshot {
        let filter = SCContentFilter(
            display: display,
            excludingApplications: excludingApplications,
            exceptingWindows: []
        )
        let configuration = SCScreenshotConfiguration()
        configuration.width = max(1, Int(ceil(filter.contentRect.width * CGFloat(filter.pointPixelScale))))
        configuration.height = max(1, Int(ceil(filter.contentRect.height * CGFloat(filter.pointPixelScale))))
        configuration.showsCursor = false
        configuration.dynamicRange = .sdr
        let start = ContinuousClock.now
        let output = try await SCScreenshotManager.captureScreenshot(
            contentFilter: filter,
            configuration: configuration
        )
        guard let image = output.sdrImage else { throw CaptureError.missingImage }
        return DisplaySnapshot(
            displayID: display.displayID,
            cgFrame: ScreenRect(
                x: display.frame.origin.x,
                y: display.frame.origin.y,
                width: display.frame.size.width,
                height: display.frame.size.height
            ),
            scale: Double(filter.pointPixelScale),
            image: image,
            elapsed: start.duration(to: .now)
        )
    }

    private static func ensurePermission() throws {
        guard preflight() else { throw CaptureError.screenRecordingPermissionMissing }
    }
}
