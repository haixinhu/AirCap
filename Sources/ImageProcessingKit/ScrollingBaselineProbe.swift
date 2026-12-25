import Darwin
import Foundation
import os

public enum ScrollingBaselinePhase: String, Sendable {
    case registration
    case rgbaExtraction
    case thumbnail
    case encryptionWrite
    case aesSeal
    case diskPwrite
    case backpressureWait
    case decryptionRead
    case imageAssembly
    case assembleTotal
}

public struct ScrollingBaselineEvent: Sendable {
    public let phase: ScrollingBaselinePhase
    public let isStart: Bool
    public let bytes: Int
    public let scratchBytes: Int
    public let threadID: UInt64

    public init(phase: ScrollingBaselinePhase, isStart: Bool, bytes: Int = 0, scratchBytes: Int = 0, threadID: UInt64 = 0) {
        self.phase = phase
        self.isStart = isStart
        self.bytes = bytes
        self.scratchBytes = scratchBytes
        self.threadID = threadID
    }
}

public enum ScrollingBaselineProbe {
    public typealias Handler = @Sendable (ScrollingBaselineEvent) -> Void

    private struct HandlerState: Sendable {
        var handler: Handler?
    }

    private static let handlerLock = OSAllocatedUnfairLock(initialState: HandlerState())

    public static func setHandler(_ handler: Handler?) {
        handlerLock.withLock { $0.handler = handler }
    }

    public static func currentThreadID() -> UInt64 {
        UInt64(pthread_mach_thread_np(pthread_self()))
    }

    static func record(_ phase: ScrollingBaselinePhase, isStart: Bool, bytes: Int = 0, scratchBytes: Int = 0) {
        guard let handler = handlerLock.withLock({ $0.handler }) else { return }
        handler(ScrollingBaselineEvent(
            phase: phase,
            isStart: isStart,
            bytes: bytes,
            scratchBytes: scratchBytes,
            threadID: currentThreadID()
        ))
    }
}
