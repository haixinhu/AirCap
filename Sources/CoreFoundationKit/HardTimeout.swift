import Foundation
import os

private final class HardTimeoutRaceState<T: Sendable>: @unchecked Sendable {
    struct Inner {
        var continuation: CheckedContinuation<T, Error>?
        var pendingResult: Result<T, Error>?
        var finished = false
        var workerTask: Task<Void, Never>?
        var timerTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock(initialState: Inner())

    func install(
        continuation: CheckedContinuation<T, Error>,
        workerTask: Task<Void, Never>,
        timerTask: Task<Void, Never>
    ) {
        let earlyResult = lock.withLock { state -> Result<T, Error>? in
            if state.finished {
                let resolved = state.pendingResult ?? .failure(CancellationError())
                state.pendingResult = nil
                return resolved
            }
            state.continuation = continuation
            state.workerTask = workerTask
            state.timerTask = timerTask
            return nil
        }
        if let earlyResult {
            workerTask.cancel()
            timerTask.cancel()
            continuation.resume(with: earlyResult)
        }
    }

    func finish(with result: Result<T, Error>) {
        let payload = lock.withLock { state -> (CheckedContinuation<T, Error>?, Task<Void, Never>?, Task<Void, Never>?) in
            guard !state.finished else { return (nil, nil, nil) }
            state.finished = true
            guard let cont = state.continuation else {
                state.pendingResult = result
                return (nil, nil, nil)
            }
            let worker = state.workerTask
            let timer = state.timerTask
            state.continuation = nil
            state.workerTask = nil
            state.timerTask = nil
            return (cont, worker, timer)
        }
        payload.1?.cancel()
        payload.2?.cancel()
        payload.0?.resume(with: result)
    }
}

public func withHardTimeout<T: Sendable, E: Error & Sendable>(
    _ timeout: Duration,
    timeoutError: E,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = HardTimeoutRaceState<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                do {
                    let value = try await operation()
                    race.finish(with: .success(value))
                } catch {
                    race.finish(with: .failure(error))
                }
            }
            let timer = Task.detached(priority: .userInitiated) {
                do {
                    try await Task.sleep(for: timeout)
                    race.finish(with: .failure(timeoutError))
                } catch {
                }
            }
            race.install(continuation: continuation, workerTask: worker, timerTask: timer)
            if Task.isCancelled {
                race.finish(with: .failure(CancellationError()))
            }
        }
    } onCancel: {
        race.finish(with: .failure(CancellationError()))
    }
}
