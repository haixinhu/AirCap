import Foundation
import os

public struct ScrollingCapturedFrame: Sendable {
    public let sequence: UInt64
    public let timestampSeconds: Double
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let scale: Double
    public let bgraPixels: Data
    public let isFallbackSnapshot: Bool

    public init(
        sequence: UInt64,
        timestampSeconds: Double,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        scale: Double,
        bgraPixels: Data,
        isFallbackSnapshot: Bool = false
    ) {
        self.sequence = sequence
        self.timestampSeconds = timestampSeconds
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.scale = scale
        self.bgraPixels = bgraPixels
        self.isFallbackSnapshot = isFallbackSnapshot
    }
}

public struct ScrollingFrameRingStats: Sendable, Equatable {
    public let pushedCount: UInt64
    public let poppedCount: UInt64
    public let droppedCount: UInt64
    public let bufferedCount: Int
}

public struct ScrollingPoppedFrame: Sendable {
    public let frame: ScrollingCapturedFrame
    public let droppedBeforeFrame: UInt64
    public let remainingBuffered: Int
}

public final class ScrollingCaptureFrameRing: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<ScrollingCapturedFrame?, Never>
    }

    private struct State {
        var buffer: [ScrollingCapturedFrame] = []
        var waiters: [Waiter] = []
        var pushedCount: UInt64 = 0
        var poppedCount: UInt64 = 0
        var droppedCount: UInt64 = 0
        var lastReportedDroppedCount: UInt64 = 0
        var isFinished = false
    }

    public let capacity: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(capacity: Int = 4) {
        self.capacity = min(24, max(1, capacity))
    }

    public var stats: ScrollingFrameRingStats {
        lock.withLock { state in
            ScrollingFrameRingStats(
                pushedCount: state.pushedCount,
                poppedCount: state.poppedCount,
                droppedCount: state.droppedCount,
                bufferedCount: state.buffer.count
            )
        }
    }

    public func push(_ frame: ScrollingCapturedFrame) {
        enum Action {
            case ignore
            case deliver(CheckedContinuation<ScrollingCapturedFrame?, Never>)
            case buffered
        }

        let action: Action = lock.withLock { state in
            guard !state.isFinished else { return .ignore }
            state.pushedCount += 1
            if !state.waiters.isEmpty {
                let waiter = state.waiters.removeFirst()
                state.poppedCount += 1
                return .deliver(waiter.continuation)
            }
            if state.buffer.count >= capacity {
                state.buffer.removeFirst()
                state.droppedCount += 1
            }
            state.buffer.append(frame)
            return .buffered
        }

        if case .deliver(let continuation) = action {
            continuation.resume(returning: frame)
        }
    }

    public func popNext() -> ScrollingCapturedFrame? {
        lock.withLock { state in
            guard !state.buffer.isEmpty else { return nil }
            state.poppedCount += 1
            return state.buffer.removeFirst()
        }
    }

    public func popLatest() -> ScrollingCapturedFrame? {
        lock.withLock { state in
            guard let latest = state.buffer.last else { return nil }
            let dropped = UInt64(max(0, state.buffer.count - 1))
            state.droppedCount += dropped
            state.buffer.removeAll(keepingCapacity: true)
            state.poppedCount += 1
            return latest
        }
    }

    public func nextFrame() async -> ScrollingCapturedFrame? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enum Immediate {
                    case frame(ScrollingCapturedFrame)
                    case finished
                    case wait
                }

                let immediate: Immediate = lock.withLock { state in
                    if !state.buffer.isEmpty {
                        state.poppedCount += 1
                        return .frame(state.buffer.removeFirst())
                    }
                    if state.isFinished || Task.isCancelled {
                        return .finished
                    }
                    state.waiters.append(Waiter(id: waiterID, continuation: continuation))
                    return .wait
                }

                switch immediate {
                case .frame(let f):
                    continuation.resume(returning: f)
                case .finished:
                    continuation.resume(returning: nil)
                case .wait:
                    break
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<ScrollingCapturedFrame?, Never>? = lock.withLock { state in
                guard let idx = state.waiters.firstIndex(where: { $0.id == waiterID }) else {
                    return nil
                }
                return state.waiters.remove(at: idx).continuation
            }
            cancelled?.resume(returning: nil)
        }
    }

    public func nextFrameWithBackpressure() async -> ScrollingPoppedFrame? {
        guard let frame = await nextFrame() else { return nil }
        return lock.withLock { state in
            let droppedDelta = state.droppedCount - state.lastReportedDroppedCount
            state.lastReportedDroppedCount = state.droppedCount
            return ScrollingPoppedFrame(
                frame: frame,
                droppedBeforeFrame: droppedDelta,
                remainingBuffered: state.buffer.count
            )
        }
    }

    public func popAdaptiveCatchUp(maxSkip: Int = 1) -> ScrollingPoppedFrame? {
        lock.withLock { state in
            guard !state.buffer.isEmpty else { return nil }
            let clampedSkip = max(0, min(maxSkip, state.buffer.count - 1))
            if clampedSkip > 0 {
                state.buffer.removeFirst(clampedSkip)
                state.droppedCount += UInt64(clampedSkip)
            }
            let frame = state.buffer.removeFirst()
            state.poppedCount += 1
            let droppedDelta = state.droppedCount - state.lastReportedDroppedCount
            state.lastReportedDroppedCount = state.droppedCount
            return ScrollingPoppedFrame(
                frame: frame,
                droppedBeforeFrame: droppedDelta,
                remainingBuffered: state.buffer.count
            )
        }
    }

    public func clear() {
        lock.withLock { state in
            state.buffer.removeAll(keepingCapacity: true)
        }
    }

    public func finish() {
        let pendingWaiters: [Waiter] = lock.withLock { state in
            state.isFinished = true
            let w = state.waiters
            state.waiters.removeAll()
            return w
        }
        for waiter in pendingWaiters {
            waiter.continuation.resume(returning: nil)
        }
    }
}
