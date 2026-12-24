import AppKit
import CoreFoundation
import CoreFoundationKit
import CoreGraphics
import Foundation
import ImageProcessingKit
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

struct WindowEnumerationCandidate: Sendable {
    let id: CGWindowID
    let layer: Int
    let isOnScreen: Bool
    let ownerPID: pid_t?
    let ownerName: String?
    let title: String?
    let frame: CGRect

    init(
        id: CGWindowID,
        layer: Int,
        isOnScreen: Bool,
        ownerPID: pid_t?,
        ownerName: String?,
        title: String?,
        frame: CGRect
    ) {
        self.id = id
        self.layer = layer
        self.isOnScreen = isOnScreen
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.title = title
        self.frame = frame
    }
}

public struct DisplayEDRState: Sendable, Equatable {
    public let currentEDR: Double
    public let potentialEDR: Double

    public init(currentEDR: Double, potentialEDR: Double) {
        self.currentEDR = currentEDR
        self.potentialEDR = potentialEDR
    }
}

public enum CaptureService {
    private struct CapturePayload: Sendable {
        let image: CGImage
        let sdrReferenceImage: CGImage?
        let hdrMetadata: HDRSurfaceMetadata
        let scale: Double
        let elapsed: Duration
    }

    public static func preflight() -> Bool { CGPreflightScreenCaptureAccess() }
    public static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    @MainActor
    public static func currentDisplayEDRMap() -> [CGDirectDisplayID: DisplayEDRState] {
        var result: [CGDirectDisplayID: DisplayEDRState] = [:]
        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let id = CGDirectDisplayID(num.uint32Value)
            result[id] = DisplayEDRState(
                currentEDR: Double(screen.maximumExtendedDynamicRangeColorComponentValue),
                potentialEDR: Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
            )
        }
        return result
    }

    public static func shouldCaptureHDR(
        currentEDR: Double,
        captureEnabled: Bool = HDRFeatureFlags.captureEnabled
    ) -> Bool {
        guard captureEnabled else { return false }
        return currentEDR.isFinite && currentEDR > 1.02
    }

    public static func resolveDualTrackOutput(
        hdrCandidate: CGImage,
        sdrFallback: CGImage? = nil
    ) -> (image: CGImage, sdrReferenceImage: CGImage?, hdrMetadata: HDRSurfaceMetadata) {
        let meta = HDRImageInspector.inspect(hdrCandidate)
        guard meta.isHDR else {
            let sdrImage = sdrFallback
                ?? HDRToneMapper.toneMapToSDRDisplayP3(hdrCandidate, sourceHeadroom: 1.0)
                ?? hdrCandidate
            return (image: sdrImage, sdrReferenceImage: nil, hdrMetadata: .sdr)
        }
        let taggedHDR = BitmapContextFactory.attachingHeadroom(meta.contentHeadroom, to: hdrCandidate)
        let sdrRef = sdrFallback
            ?? HDRToneMapper.toneMapToSDRDisplayP3(taggedHDR, sourceHeadroom: meta.contentHeadroom)
        return (image: taggedHDR, sdrReferenceImage: sdrRef, hdrMetadata: meta)
    }

    private static func bestMatchingEDR(
        for windowFrame: CGRect,
        in displays: [SCDisplay],
        edrMap: [CGDirectDisplayID: DisplayEDRState]
    ) -> Double {
        var bestArea: CGFloat = 0
        var bestDisplayID: CGDirectDisplayID?
        for display in displays {
            let inter = windowFrame.intersection(display.frame)
            guard !inter.isNull, !inter.isEmpty else { continue }
            let area = inter.width * inter.height
            if area > bestArea {
                bestArea = area
                bestDisplayID = display.displayID
            }
        }
        if let bestDisplayID, let state = edrMap[bestDisplayID] {
            return state.currentEDR
        }
        return edrMap.values.map(\.currentEDR).max() ?? 1.0
    }

    @concurrent
    public static func captureAllDisplays() async throws -> [DisplaySnapshot] {
        try await PerfMetrics.measureAsync("capture.allDisplays") {
            try ensurePermission()
            let content = try await sharedContent()
            let own = ownApplications(in: content)
            let edrMap = HDRFeatureFlags.captureEnabled ? await currentDisplayEDRMap() : [:]
            var out: [DisplaySnapshot] = []
            for display in content.displays {
                let currentEDR = edrMap[display.displayID]?.currentEDR ?? 1.0
                out.append(try await snapshot(
                    display: display,
                    excludingApplications: own,
                    captureHDR: shouldCaptureHDR(currentEDR: currentEDR)
                ))
            }
            return out
        }
    }

    static func resolvedCaptureSourceName(isDelayed: Bool, hasLocalRect: Bool) -> String {
        switch (isDelayed, hasLocalRect) {
        case (false, false):
            return "全屏截图"
        case (false, true):
            return "区域截图"
        case (true, false):
            return "延时全屏截图"
        case (true, true):
            return "延时区域截图"
        }
    }

    static func onScreenWindowMap(from info: [[String: Any]]) -> [CGWindowID: (order: Int, alpha: Double)] {
        var result: [CGWindowID: (order: Int, alpha: Double)] = [:]
        result.reserveCapacity(info.count)
        for (idx, entry) in info.enumerated() {
            guard let num = entry[kCGWindowNumber as String] as? NSNumber else { continue }
            let wid = CGWindowID(num.uint32Value)
            guard result[wid] == nil else { continue }
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            result[wid] = (order: idx, alpha: alpha)
        }
        return result
    }

    static func filterAndOrderWindows(
        _ candidates: [WindowEnumerationCandidate],
        ownPID: pid_t,
        onScreenInfo: [CGWindowID: (order: Int, alpha: Double)]
    ) -> [CaptureWindowDescriptor] {
        var matched: [(order: Int, descriptor: CaptureWindowDescriptor)] = []
        matched.reserveCapacity(candidates.count)

        for candidate in candidates {
            guard candidate.layer == 0,
                  candidate.isOnScreen,
                  let ownerPID = candidate.ownerPID,
                  ownerPID != ownPID,
                  !candidate.frame.isNull,
                  !candidate.frame.isInfinite,
                  candidate.frame.origin.x.isFinite,
                  candidate.frame.origin.y.isFinite,
                  candidate.frame.size.width.isFinite,
                  candidate.frame.size.height.isFinite,
                  candidate.frame.size.width >= 40,
                  candidate.frame.size.height >= 40,
                  let onScreen = onScreenInfo[candidate.id],
                  onScreen.alpha.isFinite,
                  onScreen.alpha > 0 else {
                continue
            }

            let trimmedOwner = (candidate.ownerName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let owner = trimmedOwner.isEmpty ? "未知应用" : (candidate.ownerName ?? trimmedOwner)
            let trimmedTitle = (candidate.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = trimmedTitle.isEmpty ? owner : trimmedTitle

            let descriptor = CaptureWindowDescriptor(
                id: candidate.id,
                frame: ScreenRect(
                    x: candidate.frame.origin.x,
                    y: candidate.frame.origin.y,
                    width: candidate.frame.size.width,
                    height: candidate.frame.size.height
                ),
                title: resolvedTitle,
                ownerName: owner
            )
            matched.append((order: onScreen.order, descriptor: descriptor))
        }

        matched.sort { $0.order < $1.order }
        return matched.map(\.descriptor)
    }

    @concurrent
    public static func captureDisplay(id: CGDirectDisplayID) async throws -> CapturedImage {
        try await captureDisplaySnapshot(
            id: id,
            localRect: nil,
            sourceName: resolvedCaptureSourceName(isDelayed: false, hasLocalRect: false)
        )
    }

    @concurrent
    public static func captureDisplayRegion(id: CGDirectDisplayID, localRect: ScreenRect?) async throws -> CapturedImage {
        try await captureDisplaySnapshot(
            id: id,
            localRect: localRect,
            sourceName: resolvedCaptureSourceName(isDelayed: true, hasLocalRect: localRect != nil)
        )
    }

    @concurrent
    private static func captureDisplaySnapshot(
        id: CGDirectDisplayID,
        localRect: ScreenRect?,
        sourceName: String
    ) async throws -> CapturedImage {
        try ensurePermission()
        let content = try await sharedContent()
        guard let display = content.displays.first(where: { $0.displayID == id }) else { throw CaptureError.displayNotFound }
        let edrMap = HDRFeatureFlags.captureEnabled ? await currentDisplayEDRMap() : [:]
        let currentEDR = edrMap[display.displayID]?.currentEDR ?? 1.0
        let snap = try await snapshot(
            display: display,
            excludingApplications: ownApplications(in: content),
            captureHDR: shouldCaptureHDR(currentEDR: currentEDR)
        )
        if let localRect {
            let cropped = try crop(snapshot: snap, localRect: localRect)
            return CapturedImage(
                image: cropped.image,
                scale: cropped.scale,
                displayID: cropped.displayID,
                sourceName: sourceName,
                elapsed: snap.elapsed,
                sdrReferenceImage: cropped.sdrReferenceImage,
                hdrMetadata: cropped.hdrMetadata
            )
        }
        return CapturedImage(
            image: snap.image,
            scale: snap.scale,
            displayID: snap.displayID,
            sourceName: sourceName,
            elapsed: snap.elapsed,
            sdrReferenceImage: snap.sdrReferenceImage,
            hdrMetadata: snap.hdrMetadata
        )
    }

    @concurrent
    public static func availableWindows() async throws -> [CaptureWindowDescriptor] {
        try ensurePermission()
        let content = try await sharedContent()
        let pid = ProcessInfo.processInfo.processIdentifier
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let onScreenInfo = onScreenWindowMap(from: info)
        let candidates = content.windows.map { win in
            WindowEnumerationCandidate(
                id: win.windowID,
                layer: Int(win.windowLayer),
                isOnScreen: win.isOnScreen,
                ownerPID: win.owningApplication?.processID,
                ownerName: win.owningApplication?.applicationName,
                title: win.title,
                frame: win.frame
            )
        }
        return filterAndOrderWindows(candidates, ownPID: pid, onScreenInfo: onScreenInfo)
    }

    @concurrent
    public static func captureWindow(id: CGWindowID, ignoreShadows: Bool = true) async throws -> CapturedImage {
        try ensurePermission()
        let content = try await sharedContent()
        guard let window = content.windows.first(where: { $0.windowID == id }) else { throw CaptureError.windowNotFound }
        let currentEDR: Double
        if HDRFeatureFlags.captureEnabled {
            let edrMap = await currentDisplayEDRMap()
            currentEDR = bestMatchingEDR(for: window.frame, in: content.displays, edrMap: edrMap)
        } else {
            currentEDR = 1.0
        }
        let payload = try await captureFiltered(
            SCContentFilter(desktopIndependentWindow: window),
            ignoreShadows: ignoreShadows,
            captureHDR: shouldCaptureHDR(currentEDR: currentEDR)
        )
        return CapturedImage(
            image: payload.image,
            scale: payload.scale,
            displayID: nil,
            sourceName: window.title ?? window.owningApplication?.applicationName ?? "窗口截图",
            elapsed: payload.elapsed,
            sdrReferenceImage: payload.sdrReferenceImage,
            hdrMetadata: payload.hdrMetadata
        )
    }

    public static func crop(snapshot: DisplaySnapshot, localRect: ScreenRect) throws -> CapturedImage {
        let start = ContinuousClock.now
        guard let cropRect = PixelCropper.cropRect(localRect: localRect, scale: snapshot.scale, imageWidth: snapshot.image.width, imageHeight: snapshot.image.height),
              let croppedImage = snapshot.image.cropping(to: CGRect(x: cropRect.x, y: cropRect.y, width: cropRect.width, height: cropRect.height)) else {
            throw CaptureError.invalidCrop
        }
        guard snapshot.isHDR else {
            return CapturedImage(
                image: croppedImage,
                scale: snapshot.scale,
                displayID: snapshot.displayID,
                sourceName: "区域截图",
                elapsed: start.duration(to: .now)
            )
        }
        let cgCrop = CGRect(x: cropRect.x, y: cropRect.y, width: cropRect.width, height: cropRect.height)
        let croppedSDR: CGImage?
        if let sdrRef = snapshot.sdrReferenceImage,
           sdrRef.width == snapshot.image.width,
           sdrRef.height == snapshot.image.height {
            croppedSDR = sdrRef.cropping(to: cgCrop)
        } else {
            croppedSDR = nil
        }
        let resolved = resolveDualTrackOutput(hdrCandidate: croppedImage, sdrFallback: croppedSDR)
        return CapturedImage(
            image: resolved.image,
            scale: snapshot.scale,
            displayID: snapshot.displayID,
            sourceName: "区域截图",
            elapsed: start.duration(to: .now),
            sdrReferenceImage: resolved.sdrReferenceImage,
            hdrMetadata: resolved.hdrMetadata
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
        excludingApplications: [SCRunningApplication],
        captureHDR: Bool = false
    ) async throws -> DisplaySnapshot {
        let filter = SCContentFilter(display: display, excludingApplications: excludingApplications, exceptingWindows: [])
        let payload = try await captureFiltered(filter, ignoreShadows: nil, captureHDR: captureHDR)
        return DisplaySnapshot(
            displayID: display.displayID,
            cgFrame: ScreenRect(x: display.frame.origin.x, y: display.frame.origin.y, width: display.frame.size.width, height: display.frame.size.height),
            scale: payload.scale,
            image: payload.image,
            elapsed: payload.elapsed,
            sdrReferenceImage: payload.sdrReferenceImage,
            hdrMetadata: payload.hdrMetadata
        )
    }

    @concurrent
    private static func captureFiltered(
        _ filter: SCContentFilter,
        ignoreShadows: Bool?,
        captureHDR: Bool
    ) async throws -> CapturePayload {
        let pixelWidth = max(1, Int(ceil(filter.contentRect.width * CGFloat(filter.pointPixelScale))))
        let pixelHeight = max(1, Int(ceil(filter.contentRect.height * CGFloat(filter.pointPixelScale))))
        let scale = Double(filter.pointPixelScale)

        if captureHDR {
            // Do NOT use SCStreamConfiguration(preset: .captureHDRScreenshotLocalDisplay):
            // on macOS 27.3 it crashes with SIGSEGV (exit 139). Manual configuration with
            // hdrLocalDisplay + 64RGBAHalf + extendedLinearDisplayP3 captures linear Float16
            // cleanly and atomically; fall back to SDR if the OS call throws.
            let streamConfig = SCStreamConfiguration()
            streamConfig.width = pixelWidth
            streamConfig.height = pixelHeight
            streamConfig.showsCursor = false
            streamConfig.captureDynamicRange = .hdrLocalDisplay
            streamConfig.pixelFormat = kCVPixelFormatType_64RGBAHalf
            streamConfig.colorSpaceName = CGColorSpace.extendedLinearDisplayP3
            if let ignoreShadows {
                streamConfig.ignoreShadowsSingleWindow = ignoreShadows
            }
            let start = ContinuousClock.now
            if let hdrCandidate = try? await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: streamConfig
            ) {
                let resolved = resolveDualTrackOutput(hdrCandidate: hdrCandidate)
                return CapturePayload(
                    image: resolved.image,
                    sdrReferenceImage: resolved.sdrReferenceImage,
                    hdrMetadata: resolved.hdrMetadata,
                    scale: scale,
                    elapsed: start.duration(to: .now)
                )
            }
        }

        let config = SCScreenshotConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.showsCursor = false
        config.dynamicRange = .sdr
        config.displayIntent = .local
        if let ignoreShadows { config.ignoreShadows = ignoreShadows }
        let start = ContinuousClock.now
        let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
        guard let image = output.sdrImage else { throw CaptureError.missingImage }
        return CapturePayload(
            image: image,
            sdrReferenceImage: nil,
            hdrMetadata: .sdr,
            scale: scale,
            elapsed: start.duration(to: .now)
        )
    }

    private static func ensurePermission() throws {
        guard preflight() else { throw CaptureError.screenRecordingPermissionMissing }
    }
}
