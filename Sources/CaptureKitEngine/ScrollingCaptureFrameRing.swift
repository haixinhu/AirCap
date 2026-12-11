import CoreVideo
import Foundation
import os

public struct ScrollingBufferPoolStats: Sendable, Equatable {
    public let capacity: Int
    public let availableCount: Int
    public let borrowedCount: Int
    public let epoch: UInt64
    public let allocations: UInt64
    public let reuses: UInt64
    public let exhaustions: UInt64
}

public enum ScrollingFrameBufferError: Error {
    case bufferReleased
    case bufferUnavailable
}

public final class PooledBGRABuffer: @unchecked Sendable {
    public let byteCount: Int
    let pointer: UnsafeMutableRawPointer
    private let epoch: UInt64
    private weak var pool: ScrollingFrameBufferPool?

    private struct State {
        var activeBorrows = 0
        var isReleased = false
    }

    private let stateLock: OSAllocatedUnfairLock<State>

    init(byteCount: Int, pointer: UnsafeMutableRawPointer, pool: ScrollingFrameBufferPool?, epoch: UInt64 = 0) {
        self.byteCount = byteCount
        self.pointer = pointer
        self.pool = pool
        self.epoch = epoch
        self.stateLock = OSAllocatedUnfairLock(initialState: State())
    }

    deinit {
        release()
    }

    public func withBytes<R>(bytesPerRow: Int, _ body: (UnsafeRawPointer, Int) throws -> R) throws -> R {
        try withBorrowedPointer { pointer in
            try body(UnsafeRawPointer(pointer), bytesPerRow)
        }
    }

    public func withMutableBytes<R>(_ body: (UnsafeMutableRawPointer) throws -> R) throws -> R {
        try withBorrowedPointer(body)
    }

    private func withBorrowedPointer<R>(_ body: (UnsafeMutableRawPointer) throws -> R) throws -> R {
        try stateLock.withLock { state in
            guard !state.isReleased else {
                throw ScrollingFrameBufferError.bufferReleased
            }
            state.activeBorrows += 1
        }
        defer { finishBorrow() }
        return try body(pointer)
    }

    public func release() {
        let shouldRecycle = stateLock.withLock { state in
            guard !state.isReleased else { return false }
            state.isReleased = true
            return state.activeBorrows == 0
        }
        if shouldRecycle {
            recycleNow()
        }
    }

    private func finishBorrow() {
        let shouldRecycle = stateLock.withLock { state in
            state.activeBorrows -= 1
            return state.isReleased && state.activeBorrows == 0
        }
        if shouldRecycle {
            recycleNow()
        }
    }

    private func recycleNow() {
        if let pool {
            pool.recycle(pointer: pointer, byteCount: byteCount, epoch: epoch)
        } else {
            free(pointer)
        }
    }
}

public final class ScrollingFrameBufferPool: @unchecked Sendable {
    private struct UncheckedMutPtr: @unchecked Sendable {
        let ptr: UnsafeMutableRawPointer
    }

    private struct State: @unchecked Sendable {
        var freeSlots: [UnsafeMutableRawPointer] = []
        var slotByteCount: Int = 0
        var epoch: UInt64 = 0
        var borrowedCount: Int = 0
        var allocations: UInt64 = 0
        var reuses: UInt64 = 0
        var exhaustions: UInt64 = 0
    }

    public let capacity: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init(capacity: Int = 12) {
        self.capacity = min(24, max(2, capacity))
    }

    deinit {
        lock.withLock { state in
            for ptr in state.freeSlots {
                free(ptr)
            }
            state.freeSlots.removeAll()
        }
    }

    public var stats: ScrollingBufferPoolStats {
        lock.withLock { state in
            ScrollingBufferPoolStats(
                capacity: capacity,
                availableCount: state.freeSlots.count,
                borrowedCount: state.borrowedCount,
                epoch: state.epoch,
                allocations: state.allocations,
                reuses: state.reuses,
                exhaustions: state.exhaustions
            )
        }
    }

    public func acquire(byteCount: Int) -> PooledBGRABuffer? {
        guard byteCount > 0 else { return nil }
        enum Action: @unchecked Sendable {
            case reuse(UnsafeMutableRawPointer, epoch: UInt64)
            case allocate(exhausted: Bool, epoch: UInt64)
        }

        let action: Action = lock.withLock { state in
            if state.slotByteCount != byteCount {
                for ptr in state.freeSlots {
                    free(ptr)
                }
                state.freeSlots.removeAll(keepingCapacity: true)
                state.slotByteCount = byteCount
                state.epoch &+= 1
                state.borrowedCount = 0
            }
            if let ptr = state.freeSlots.popLast() {
                state.reuses += 1
                state.borrowedCount += 1
                return .reuse(ptr, epoch: state.epoch)
            }
            let exhausted = state.borrowedCount >= capacity
            if exhausted {
                state.exhaustions += 1
            } else {
                state.allocations += 1
                state.borrowedCount += 1
            }
            return .allocate(exhausted: exhausted, epoch: state.epoch)
        }

        switch action {
        case .reuse(let ptr, let epoch):
            return PooledBGRABuffer(byteCount: byteCount, pointer: ptr, pool: self, epoch: epoch)
        case .allocate(let exhausted, let epoch):
            guard let ptr = malloc(byteCount) else {
                if !exhausted {
                    lock.withLock { state in
                        if state.epoch == epoch, state.borrowedCount > 0 {
                            state.borrowedCount -= 1
                        }
                    }
                }
                return nil
            }
            // Exhaustion fallback allocations are freed on release instead of overfilling pool
            return PooledBGRABuffer(byteCount: byteCount, pointer: ptr, pool: exhausted ? nil : self, epoch: epoch)
        }
    }

    fileprivate func recycle(pointer: UnsafeMutableRawPointer, byteCount: Int, epoch: UInt64) {
        let ptrBox = UncheckedMutPtr(ptr: pointer)
        let shouldFree: Bool = lock.withLock { state in
            guard state.epoch == epoch, state.slotByteCount == byteCount else {
                return true
            }
            if state.borrowedCount > 0 {
                state.borrowedCount -= 1
            }
            guard state.freeSlots.count < capacity else {
                return true
            }
            state.freeSlots.append(ptrBox.ptr)
            return false
        }
        if shouldFree {
            free(pointer)
        }
    }
}

public final class UncheckedPixelBufferBox: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    let lockBaseAddress: @Sendable (CVPixelBuffer, CVPixelBufferLockFlags) -> CVReturn
    let unlockBaseAddress: @Sendable (CVPixelBuffer, CVPixelBufferLockFlags) -> CVReturn
    let baseAddress: @Sendable (CVPixelBuffer) -> UnsafeMutableRawPointer?
    public var onDeinit: (@Sendable () -> Void)?

    deinit {
        onDeinit?()
    }

    public init(_ pixelBuffer: CVPixelBuffer) {
        self.pixelBuffer = pixelBuffer
        lockBaseAddress = { CVPixelBufferLockBaseAddress($0, $1) }
        unlockBaseAddress = { CVPixelBufferUnlockBaseAddress($0, $1) }
        baseAddress = { CVPixelBufferGetBaseAddress($0) }
    }

    init(
        _ pixelBuffer: CVPixelBuffer,
        lockBaseAddress: @escaping @Sendable (CVPixelBuffer, CVPixelBufferLockFlags) -> CVReturn,
        baseAddress: @escaping @Sendable (CVPixelBuffer) -> UnsafeMutableRawPointer?
    ) {
        self.pixelBuffer = pixelBuffer
        self.lockBaseAddress = lockBaseAddress
        unlockBaseAddress = { CVPixelBufferUnlockBaseAddress($0, $1) }
        self.baseAddress = baseAddress
    }
}

public struct ScrollingCapturedFrame: Sendable {
    public let sequence: UInt64
    public let timestampSeconds: Double
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let scale: Double
    public let bgraPixels: Data
    public let pooledBuffer: PooledBGRABuffer?
    public let pixelBufferBox: UncheckedPixelBufferBox?
    public let isFallbackSnapshot: Bool

    public init(
        sequence: UInt64,
        timestampSeconds: Double,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        scale: Double,
        bgraPixels: Data,
        pooledBuffer: PooledBGRABuffer? = nil,
        pixelBufferBox: UncheckedPixelBufferBox? = nil,
        isFallbackSnapshot: Bool = false
    ) {
        self.sequence = sequence
        self.timestampSeconds = timestampSeconds
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.scale = scale
        self.bgraPixels = bgraPixels
        self.pooledBuffer = pooledBuffer
        self.pixelBufferBox = pixelBufferBox
        self.isFallbackSnapshot = isFallbackSnapshot
    }

    public func withBGRABytes<R>(_ body: (UnsafeRawPointer, Int) throws -> R) throws -> R {
        guard width > 0, height > 0, bytesPerRow > 0, width <= Int.max / 4, height <= Int.max / bytesPerRow else {
            throw ScrollingFrameBufferError.bufferUnavailable
        }
        let requiredByteCount = bytesPerRow * height
        guard bytesPerRow >= width * 4 else {
            throw ScrollingFrameBufferError.bufferUnavailable
        }

        if let pooledBuffer {
            guard pooledBuffer.byteCount >= requiredByteCount else {
                throw ScrollingFrameBufferError.bufferUnavailable
            }
            return try pooledBuffer.withBytes(bytesPerRow: bytesPerRow, body)
        }
        if let pixelBufferBox {
            let pb = pixelBufferBox.pixelBuffer
            guard pixelBufferBox.lockBaseAddress(pb, .readOnly) == kCVReturnSuccess else {
                throw ScrollingFrameBufferError.bufferUnavailable
            }
            defer { _ = pixelBufferBox.unlockBaseAddress(pb, .readOnly) }
            guard let base = pixelBufferBox.baseAddress(pb),
                  CVPixelBufferGetWidth(pb) >= width,
                  CVPixelBufferGetHeight(pb) >= height,
                  CVPixelBufferGetBytesPerRow(pb) >= width * 4 else {
                throw ScrollingFrameBufferError.bufferUnavailable
            }
            return try body(base, CVPixelBufferGetBytesPerRow(pb))
        }
        guard bgraPixels.count >= requiredByteCount else {
            throw ScrollingFrameBufferError.bufferUnavailable
        }
        return try bgraPixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                throw ScrollingFrameBufferError.bufferUnavailable
            }
            return try body(base, bytesPerRow)
        }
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
        let reportsBackpressure: Bool
        let continuation: CheckedContinuation<ScrollingPoppedFrame?, Never>
    }

    private struct Consumption {
        let popped: ScrollingPoppedFrame
        let dropped: [ScrollingCapturedFrame]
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
            case deliver(CheckedContinuation<ScrollingPoppedFrame?, Never>, ScrollingPoppedFrame)
            case buffered(dropped: ScrollingCapturedFrame?)
        }

        let action: Action = lock.withLock { state in
            guard !state.isFinished else { return .ignore }
            state.pushedCount += 1
            if !state.waiters.isEmpty {
                let waiter = state.waiters.removeFirst()
                let popped = deliverToWaiterLocked(frame, waiter: waiter, state: &state)
                return .deliver(waiter.continuation, popped)
            }
            var dropped: ScrollingCapturedFrame?
            if state.buffer.count >= capacity {
                dropped = state.buffer.removeFirst()
                state.droppedCount += 1
            }
            state.buffer.append(frame)
            return .buffered(dropped: dropped)
        }

        if case .deliver(let continuation, let popped) = action {
            continuation.resume(returning: popped)
        }
        withExtendedLifetime(action) {}
    }

    @discardableResult
    public func pushIfEmpty(_ frame: ScrollingCapturedFrame) -> Bool {
        enum Action {
            case ignore
            case deliver(CheckedContinuation<ScrollingPoppedFrame?, Never>, ScrollingPoppedFrame)
            case buffered
        }

        let action: Action = lock.withLock { state in
            guard !state.isFinished, state.pushedCount == 0 else { return .ignore }
            state.pushedCount += 1
            if !state.waiters.isEmpty {
                let waiter = state.waiters.removeFirst()
                let popped = deliverToWaiterLocked(frame, waiter: waiter, state: &state)
                return .deliver(waiter.continuation, popped)
            }
            state.buffer.append(frame)
            return .buffered
        }

        switch action {
        case .ignore:
            return false
        case .deliver(let continuation, let popped):
            continuation.resume(returning: popped)
            return true
        case .buffered:
            return true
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
        let result: (frame: ScrollingCapturedFrame?, dropped: [ScrollingCapturedFrame]) = lock.withLock { state in
            guard let latest = state.buffer.last else { return (nil, []) }
            let dropped = Array(state.buffer.dropLast())
            state.droppedCount += UInt64(dropped.count)
            state.buffer.removeAll(keepingCapacity: true)
            state.poppedCount += 1
            return (latest, dropped)
        }
        withExtendedLifetime(result.dropped) {}
        return result.frame
    }

    public func nextFrame() async -> ScrollingCapturedFrame? {
        await nextPoppedFrame(adaptiveMaxSkip: nil, minimumBufferedForCatchUp: 1, reportsBackpressure: false)?.frame
    }

    public func nextFrameWithBackpressure() async -> ScrollingPoppedFrame? {
        await nextPoppedFrame(adaptiveMaxSkip: nil, minimumBufferedForCatchUp: 1, reportsBackpressure: true)
    }

    public func nextAdaptiveFrameWithBackpressure(
        maxSkip: Int = 1,
        minimumBuffered: Int = 5
    ) async -> ScrollingPoppedFrame? {
        await nextPoppedFrame(
            adaptiveMaxSkip: maxSkip,
            minimumBufferedForCatchUp: max(1, minimumBuffered),
            reportsBackpressure: true
        )
    }

    public func popAdaptiveCatchUp(maxSkip: Int = 1) -> ScrollingPoppedFrame? {
        let consumption = lock.withLock { state in
            consumeBufferedFrameLocked(
                &state,
                adaptiveMaxSkip: maxSkip,
                minimumBufferedForCatchUp: 1,
                reportsBackpressure: true
            )
        }
        withExtendedLifetime(consumption?.dropped) {}
        return consumption?.popped
    }

    private func nextPoppedFrame(
        adaptiveMaxSkip: Int?,
        minimumBufferedForCatchUp: Int,
        reportsBackpressure: Bool
    ) async -> ScrollingPoppedFrame? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enum Immediate {
                    case consumed(Consumption)
                    case finished
                    case wait
                }

                let immediate: Immediate = lock.withLock { state in
                    if let consumption = consumeBufferedFrameLocked(
                        &state,
                        adaptiveMaxSkip: adaptiveMaxSkip,
                        minimumBufferedForCatchUp: minimumBufferedForCatchUp,
                        reportsBackpressure: reportsBackpressure
                    ) {
                        return .consumed(consumption)
                    }
                    if state.isFinished || Task.isCancelled {
                        return .finished
                    }
                    state.waiters.append(Waiter(
                        id: waiterID,
                        reportsBackpressure: reportsBackpressure,
                        continuation: continuation
                    ))
                    return .wait
                }

                switch immediate {
                case .consumed(let consumption):
                    withExtendedLifetime(consumption.dropped) {}
                    continuation.resume(returning: consumption.popped)
                case .finished:
                    continuation.resume(returning: nil)
                case .wait:
                    break
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<ScrollingPoppedFrame?, Never>? = lock.withLock { state in
                guard let idx = state.waiters.firstIndex(where: { $0.id == waiterID }) else {
                    return nil
                }
                return state.waiters.remove(at: idx).continuation
            }
            cancelled?.resume(returning: nil)
        }
    }

    private func consumeBufferedFrameLocked(
        _ state: inout State,
        adaptiveMaxSkip: Int?,
        minimumBufferedForCatchUp: Int,
        reportsBackpressure: Bool
    ) -> Consumption? {
        guard !state.buffer.isEmpty else { return nil }
        let previousDrops = state.droppedCount - state.lastReportedDroppedCount
        let skipCount: Int
        if let adaptiveMaxSkip,
           previousDrops == 0,
           state.buffer.count >= minimumBufferedForCatchUp {
            skipCount = max(0, min(adaptiveMaxSkip, state.buffer.count - 1))
        } else {
            skipCount = 0
        }
        let dropped = Array(state.buffer.prefix(skipCount))
        if skipCount > 0 {
            state.buffer.removeFirst(skipCount)
            state.droppedCount += UInt64(skipCount)
        }
        let frame = state.buffer.removeFirst()
        state.poppedCount += 1
        let droppedDelta = state.droppedCount - state.lastReportedDroppedCount
        if reportsBackpressure {
            state.lastReportedDroppedCount = state.droppedCount
        }
        return Consumption(
            popped: ScrollingPoppedFrame(
                frame: frame,
                droppedBeforeFrame: reportsBackpressure ? droppedDelta : 0,
                remainingBuffered: state.buffer.count
            ),
            dropped: dropped
        )
    }

    private func deliverToWaiterLocked(
        _ frame: ScrollingCapturedFrame,
        waiter: Waiter,
        state: inout State
    ) -> ScrollingPoppedFrame {
        state.poppedCount += 1
        let droppedDelta = state.droppedCount - state.lastReportedDroppedCount
        if waiter.reportsBackpressure {
            state.lastReportedDroppedCount = state.droppedCount
        }
        return ScrollingPoppedFrame(
            frame: frame,
            droppedBeforeFrame: waiter.reportsBackpressure ? droppedDelta : 0,
            remainingBuffered: state.buffer.count
        )
    }

    public func clear() {
        let dropped: [ScrollingCapturedFrame] = lock.withLock { state in
            let dropped = state.buffer
            state.droppedCount += UInt64(state.buffer.count)
            state.buffer.removeAll(keepingCapacity: true)
            return dropped
        }
        withExtendedLifetime(dropped) {}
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

    public func clearAndFinish() {
        let result: (waiters: [Waiter], dropped: [ScrollingCapturedFrame]) = lock.withLock { state in
            let dropped = state.buffer
            state.droppedCount += UInt64(state.buffer.count)
            state.buffer.removeAll(keepingCapacity: false)
            state.isFinished = true
            let waiters = state.waiters
            state.waiters.removeAll()
            return (waiters, dropped)
        }
        for waiter in result.waiters {
            waiter.continuation.resume(returning: nil)
        }
        withExtendedLifetime(result.dropped) {}
    }
}
