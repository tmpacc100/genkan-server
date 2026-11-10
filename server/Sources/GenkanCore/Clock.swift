import Foundation

/// Time source for everything that schedules or stamps (design §4.1). The reducer never reads it;
/// inputs arrive already stamped.
public protocol GenkanClock: Sendable {
    /// Wall clock (NTP-disciplined Mac time). Never the doorbell's clock (research A9).
    var now: Date { get }
    /// Monotonic nanoseconds for ordering and latency.
    var monotonicNanos: UInt64 { get }
    func sleep(for duration: Duration) async throws
}

public struct SystemClock: GenkanClock {
    public init() {}
    public var now: Date { Date() }
    public var monotonicNanos: UInt64 { DispatchTime.now().uptimeNanoseconds }
    public func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

/// A value stamped with both clocks when it entered genkand.
public struct Stamped<Value: Sendable>: Sendable {
    public var value: Value
    public var wall: Date
    public var mono: UInt64

    public init(_ value: Value, wall: Date, mono: UInt64) {
        self.value = value
        self.wall = wall
        self.mono = mono
    }
}

extension Stamped: Codable where Value: Codable {}
extension Stamped: Equatable where Value: Equatable {}

/// Manual clock for tests. `advance(by:)` resumes every sleeper due by the new time
/// and yields until they have run (design nit 7).
public final class ManualClock: GenkanClock, @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000
    private var base = Date(timeIntervalSince1970: 1_762_664_400) // 2025-11-09 05:00 UTC
    private var sleepers: [(due: UInt64, cont: CheckedContinuation<Void, Error>)] = []

    public init(start: Date? = nil) {
        if let start { base = start }
    }

    public var now: Date { lock.withLock { base.addingTimeInterval(Double(nanos - 1_000_000_000) / 1e9) } }
    public var monotonicNanos: UInt64 { lock.withLock { nanos } }

    public func sleep(for duration: Duration) async throws {
        let due = lock.withLock { nanos } + UInt64(max(0, duration.seconds) * 1e9)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.withLock {
                if due <= nanos { c.resume() } else { sleepers.append((due, c)) }
            }
        }
    }

    public var pendingSleepers: Int { lock.withLock { sleepers.count } }

    public func advance(by duration: Duration) async {
        let ready: [CheckedContinuation<Void, Error>] = lock.withLock {
            nanos += UInt64(max(0, duration.seconds) * 1e9)
            let due = sleepers.filter { $0.due <= nanos }
            sleepers.removeAll { $0.due <= nanos }
            return due.map(\.cont)
        }
        for c in ready { c.resume() }
        for _ in 0..<8 { await Task.yield() }
    }
}

extension Duration {
    /// Seconds as a Double.
    public var seconds: Double {
        let (s, atto) = components
        return Double(s) + Double(atto) / 1e18
    }

    public var milliseconds: Int { Int((seconds * 1000).rounded()) }
}
