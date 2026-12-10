import Foundation
import os

public enum ScrollingBaselinePhase: String, Sendable {
    case registration
    case rgbaExtraction
    case thumbnail
    case encryptionWrite
    case decryptionRead
    case imageAssembly
    case assembleTotal
}

public struct ScrollingBaselineEvent: Sendable {
    public let phase: ScrollingBaselinePhase
    public let isStart: Bool
    public let bytes: Int
    public let scratchBytes: Int

    public init(phase: ScrollingBaselinePhase, isStart: Bool, bytes: Int = 0, scratchBytes: Int = 0) {
        self.phase = phase
        self.isStart = isStart
        self.bytes = bytes
        self.scratchBytes = scratchBytes
    }
}

public enum ScrollingBaselineProbe {
    public typealias Handler = @Sendable (ScrollingBaselineEvent) -> Void

    private static let handlerLock = OSAllocatedUnfairLock<Handler?>(initialState: nil)

    public static func setHandler(_ handler: Handler?) {
        handlerLock.withLock { $0 = handler }
    }

    static func record(_ phase: ScrollingBaselinePhase, isStart: Bool, bytes: Int = 0, scratchBytes: Int = 0) {
        guard let handler = handlerLock.withLock({ $0 }) else { return }
        handler(ScrollingBaselineEvent(phase: phase, isStart: isStart, bytes: bytes, scratchBytes: scratchBytes))
    }
}
