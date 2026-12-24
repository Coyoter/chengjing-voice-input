import Foundation

public protocol ClockProviding: Sendable {
    /// Monotonic time in seconds (for gesture timing, timeouts, latency measurement).
    func monotonicSeconds() -> TimeInterval
    /// Wall-clock date (for timestamps, expiration_date checks, cache metadata).
    func now() -> Date
    /// Async sleep in nanoseconds.
    func sleep(nanoseconds: UInt64) async throws
}

public struct SystemClock: ClockProviding {
    public init() {}

    public func monotonicSeconds() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    public func now() -> Date {
        Date()
    }

    public func sleep(nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

public final class ManualClock: ClockProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _monotonic: TimeInterval
    private var _date: Date

    public init(monotonic: TimeInterval = 1000.0, date: Date = Date(timeIntervalSince1970: 1_797_651_458)) {
        self._monotonic = monotonic
        self._date = date
    }

    public func monotonicSeconds() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return _monotonic
    }

    public func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return _date
    }

    public func advance(seconds: TimeInterval) {
        lock.lock()
        _monotonic += seconds
        _date = _date.addingTimeInterval(seconds)
        lock.unlock()
    }

    public func set(monotonic: TimeInterval? = nil, date: Date? = nil) {
        lock.lock()
        if let monotonic { _monotonic = monotonic }
        if let date { _date = date }
        lock.unlock()
    }

    public func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        await Task.yield()
    }
}

/// Hard-deadline async race helper that returns IMMEDIATELY when the deadline elapses,
/// even if the underlying operation blocks non-cooperatively (unlike `withThrowingTaskGroup`,
/// which waits for every cancelled child task to exit before returning).
public enum AsyncTimeout {
    private final class ResumeState<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var continuation: CheckedContinuation<Value, Error>?
        private var opTask: Task<Void, Never>?
        private var timerTask: Task<Void, Never>?

        func install(continuation: CheckedContinuation<Value, Error>) {
            lock.withLock {
                self.continuation = continuation
            }
        }

        func attach(opTask: Task<Void, Never>, timerTask: Task<Void, Never>) {
            let shouldCancelNow = lock.withLock { () -> Bool in
                self.opTask = opTask
                self.timerTask = timerTask
                return finished
            }
            if shouldCancelNow {
                opTask.cancel()
                timerTask.cancel()
            }
        }

        func complete(with result: Result<Value, Error>, cancelOp: Bool, onFinish: (() -> Void)? = nil) {
            let (cont, op, timer): (CheckedContinuation<Value, Error>?, Task<Void, Never>?, Task<Void, Never>?) = lock.withLock {
                guard !finished else { return (nil, nil, nil) }
                finished = true
                let c = continuation
                continuation = nil
                let o = opTask
                let t = timerTask
                opTask = nil
                timerTask = nil
                return (c, o, t)
            }
            guard let cont else { return }
            timer?.cancel()
            if cancelOp {
                op?.cancel()
            }
            onFinish?()
            switch result {
            case .success(let value):
                cont.resume(returning: value)
            case .failure(let error):
                cont.resume(throwing: error)
            }
        }
    }

    public static func run<Value: Sendable>(
        seconds: TimeInterval,
        clock: ClockProviding = SystemClock(),
        timeoutError: @escaping @Sendable () -> Error,
        onTimeout: @escaping @Sendable () -> Void = {},
        onCancel: @escaping @Sendable () -> Void = {},
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let state = ResumeState<Value>()
        let timeoutNs = UInt64(max(0.01, seconds) * 1_000_000_000)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.install(continuation: continuation)

                let opTask = Task {
                    do {
                        let val = try await operation()
                        state.complete(with: .success(val), cancelOp: false)
                    } catch {
                        state.complete(with: .failure(error), cancelOp: false)
                    }
                }

                let timerTask = Task {
                    do {
                        try await clock.sleep(nanoseconds: timeoutNs)
                    } catch {
                        return
                    }
                    state.complete(with: .failure(timeoutError()), cancelOp: true, onFinish: onTimeout)
                }

                state.attach(opTask: opTask, timerTask: timerTask)
            }
        } onCancel: {
            state.complete(with: .failure(CancellationError()), cancelOp: true, onFinish: onCancel)
        }
    }

    private struct InternalTimeoutError: Error {}

    public static func runValue<Value: Sendable>(
        seconds: TimeInterval,
        clock: ClockProviding = SystemClock(),
        timeoutFallback: @escaping @Sendable () -> Value,
        onTimeout: @escaping @Sendable () -> Void = {},
        onCancel: @escaping @Sendable () -> Void = {},
        operation: @escaping @Sendable () async -> Value
    ) async -> Value {
        do {
            return try await run(
                seconds: seconds,
                clock: clock,
                timeoutError: { InternalTimeoutError() },
                onTimeout: onTimeout,
                onCancel: onCancel,
                operation: {
                    await operation()
                }
            )
        } catch {
            return timeoutFallback()
        }
    }
}
