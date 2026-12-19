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
