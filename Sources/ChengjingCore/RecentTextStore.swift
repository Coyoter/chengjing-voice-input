import Foundation

public struct RecentTextEntry: Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let storedAtMonotonic: TimeInterval
    public let expiresAtMonotonic: TimeInterval

    public init(id: UUID, text: String, storedAtMonotonic: TimeInterval, expiresAtMonotonic: TimeInterval) {
        self.id = id
        self.text = text
        self.storedAtMonotonic = storedAtMonotonic
        self.expiresAtMonotonic = expiresAtMonotonic
    }
}

/// Keeps at most one recent final text in memory for up to 600 seconds (Spec §03, §19).
/// Never persists to disk; old timers are strictly bound to entry ID so they never clear newer entries.
public final class RecentTextStore: @unchecked Sendable {
    public static let retentionSeconds: TimeInterval = 600.0

    private let lock = NSLock()
    private let clock: ClockProviding
    private var entry: RecentTextEntry?
    private var expiryTask: Task<Void, Never>?
    private var onChange: ((RecentTextEntry?) -> Void)?

    public init(clock: ClockProviding = SystemClock(), onChange: ((RecentTextEntry?) -> Void)? = nil) {
        self.clock = clock
        self.onChange = onChange
    }

    public func setOnChange(_ handler: @escaping (RecentTextEntry?) -> Void) {
        lock.lock()
        self.onChange = handler
        lock.unlock()
    }

    @discardableResult
    public func store(_ text: String, scheduleAutoExpiry: Bool = true) -> RecentTextEntry? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let now = clock.monotonicSeconds()
        let newEntry = RecentTextEntry(
            id: UUID(),
            text: text,
            storedAtMonotonic: now,
            expiresAtMonotonic: now + Self.retentionSeconds
        )

        lock.lock()
        expiryTask?.cancel()
        entry = newEntry
        let callback = onChange
        if scheduleAutoExpiry {
            let boundID = newEntry.id
            let clk = clock
            expiryTask = Task { [weak self] in
                do {
                    try await clk.sleep(nanoseconds: UInt64(Self.retentionSeconds * 1_000_000_000))
                } catch {
                    return
                }
                self?.clearIfMatching(id: boundID)
            }
        }
        lock.unlock()

        callback?(newEntry)
        return newEntry
    }

    public var current: RecentTextEntry? {
        lock.lock()
        guard let currentEntry = entry else {
            lock.unlock()
            return nil
        }
        if clock.monotonicSeconds() >= currentEntry.expiresAtMonotonic {
            entry = nil
            expiryTask?.cancel()
            expiryTask = nil
            let callback = onChange
            lock.unlock()
            callback?(nil)
            return nil
        }
        lock.unlock()
        return currentEntry
    }

    public func clearIfMatching(id: UUID) {
        lock.lock()
        guard entry?.id == id else {
            lock.unlock()
            return
        }
        entry = nil
        expiryTask?.cancel()
        expiryTask = nil
        let callback = onChange
        lock.unlock()
        callback?(nil)
    }

    public func clear() {
        lock.lock()
        let hadEntry = entry != nil
        entry = nil
        expiryTask?.cancel()
        expiryTask = nil
        let callback = onChange
        lock.unlock()
        if hadEntry {
            callback?(nil)
        }
    }
}
