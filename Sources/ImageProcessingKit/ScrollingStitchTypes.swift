import Accelerate
import CoreFoundationKit
import CoreGraphics
import Foundation
import os

public struct ScrollingStitchConfig: Sendable, Equatable {
    public var scale: Double
    public var horizontalInsetPoints: Double
    public var minConfidence: Double
    public var minTextureStdDev: Double
    public var seamFeatherRows: Int
    public var spillThresholdPixels: Int
    public var maxOutputHeightPixels: Int
    public var recoveryGraceFrames: Int
    public var maxAlignedPixelMAD: Double
    public var allowBidirectional: Bool
    public var minCommitStridePixels: Int
    public var highWatermarkBytes: Int
    public var lowWatermarkBytes: Int

    public init(
        scale: Double = 2.0,
        horizontalInsetPoints: Double = 14.0,
        minConfidence: Double = 0.72,
        minTextureStdDev: Double = 4.5,
        seamFeatherRows: Int = 3,
        spillThresholdPixels: Int = 8192,
        maxOutputHeightPixels: Int? = nil,
        recoveryGraceFrames: Int = 2,
        maxAlignedPixelMAD: Double = 12.0,
        allowBidirectional: Bool = true,
        minCommitStridePixels: Int = 0,
        highWatermarkBytes: Int = 60 * 1024 * 1024,
        lowWatermarkBytes: Int = 40 * 1024 * 1024
    ) {
        self.scale = max(1.0, scale)
        self.horizontalInsetPoints = max(0.0, horizontalInsetPoints)
        self.minConfidence = min(0.99, max(0.3, minConfidence))
        self.minTextureStdDev = max(0.5, minTextureStdDev)
        self.seamFeatherRows = max(0, min(8, seamFeatherRows))
        self.spillThresholdPixels = max(512, spillThresholdPixels)
        let resolvedMaxHeight = maxOutputHeightPixels ?? ScrollingStitcher.streamingMaxOutputHeightPixels
        self.maxOutputHeightPixels = max(2048, resolvedMaxHeight)
        self.recoveryGraceFrames = max(0, min(6, recoveryGraceFrames))
        self.maxAlignedPixelMAD = max(4.0, min(30.0, maxAlignedPixelMAD))
        self.allowBidirectional = allowBidirectional
        self.minCommitStridePixels = max(0, min(128, minCommitStridePixels))
        self.lowWatermarkBytes = max(1, lowWatermarkBytes)
        self.highWatermarkBytes = max(self.lowWatermarkBytes + 1, highWatermarkBytes)
    }
}

public enum ScrollingStitchStatus: Sendable, Equatable {
    case initialized
    case appended(deltaY: Int, confidence: Double, totalHeight: Int)
    case prepended(deltaY: Int, confidence: Double, totalHeight: Int)
    case inCapturedRange(viewportY: Int, confidence: Double)
    case stationary
    case recovering(confidence: Double, missCount: Int)
    case rolledBack(deltaY: Int)
    case tooFast(confidence: Double)
    case lowTexture
    case heightLimitReached(totalHeight: Int)
}

public struct ScrollingMotionTelemetry: Sendable, Equatable {
    public var predictionAttempts: Int = 0
    public var predictionHits: Int = 0
    public var predictionFallbacks: Int = 0
    public var estimatedSavedMs: Double = 0
    public var loopClosureSnaps: Int = 0
    public var provisionalPromotions: Int = 0
    public var provisionalRollbacks: Int = 0

    public var hitRate: Double { predictionAttempts > 0 ? Double(predictionHits) / Double(predictionAttempts) : 0 }
    public var fallbackRate: Double { predictionAttempts > 0 ? Double(predictionFallbacks) / Double(predictionAttempts) : 0 }
}

public struct ScrollingStitchProgress: Sendable, Equatable {
    public let status: ScrollingStitchStatus
    public let totalHeight: Int
    public let width: Int
    public let confidence: Double
    public let stripCount: Int
    public let safeBand: ClosedRange<Int>
    public let spilledToDisk: Bool
    public let isPaused: Bool
    public let isProvisional: Bool
    public let viewportY: Int

    public init(
        status: ScrollingStitchStatus,
        totalHeight: Int,
        width: Int,
        confidence: Double,
        stripCount: Int,
        safeBand: ClosedRange<Int>,
        spilledToDisk: Bool,
        isPaused: Bool,
        isProvisional: Bool = false,
        viewportY: Int = 0
    ) {
        self.status = status
        self.totalHeight = totalHeight
        self.width = width
        self.confidence = confidence
        self.stripCount = stripCount
        self.safeBand = safeBand
        self.spilledToDisk = spilledToDisk
        self.isPaused = isPaused
        self.isProvisional = isProvisional
        self.viewportY = viewportY
    }
}

public enum ScrollingStitchError: LocalizedError {
    case emptySession, dimensionMismatch, invalidImage, assemblyFailed, alreadyFinalized
    public var errorDescription: String? {
        switch self {
        case .emptySession: "尚未采集到任何长截图帧"
        case .dimensionMismatch: "帧尺寸与当前会话不一致"
        case .invalidImage: "无法读取有效图像像素"
        case .assemblyFailed: "长截图合成失败"
        case .alreadyFinalized: "长截图已完成合成"
        }
    }
}

