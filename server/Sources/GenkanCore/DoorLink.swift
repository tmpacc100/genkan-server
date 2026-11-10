import Foundation

/// Whether the doorbell can reach genkand, and when to tell the owner it cannot.
///
/// A ring that never arrives is the worst failure this product has, and nobody notices it on their own.
/// The link is down while the provider (bcp-sidecar or the simulator) is not connected, or while the sidecar
/// reports that the doorbell itself stopped answering. The owner hears about it once the outage has lasted
/// `alertAfter`, and again when it is over; short blips (Wi-Fi roaming, a sidecar restart) stay quiet.
public struct DoorLink: Sendable, Equatable {
    public enum Notice: Sendable, Equatable {
        case down
        case restored(minutes: Int)
    }

    public var alertAfter: TimeInterval
    public private(set) var downSince: Date?
    private var notified = false

    /// The link starts down: until the provider says hello, rings cannot reach us.
    public init(alertAfter: TimeInterval = 90, startingAt start: Date) {
        self.alertAfter = alertAfter
        downSince = start
    }

    public var isDown: Bool { downSince != nil }

    public mutating func down(at now: Date) {
        if downSince == nil { downSince = now }
    }

    /// The link is back. Returns a notice only if the owner was told it was down.
    public mutating func up(at now: Date) -> Notice? {
        defer {
            downSince = nil
            notified = false
        }
        guard let since = downSince, notified else { return nil }
        return .restored(minutes: max(1, Int((now.timeIntervalSince(since) / 60).rounded())))
    }

    /// Called periodically. Returns `.down` once per outage, after it has lasted `alertAfter`.
    public mutating func tick(at now: Date) -> Notice? {
        guard let since = downSince, !notified, now.timeIntervalSince(since) >= alertAfter else { return nil }
        notified = true
        return .down
    }

    /// Owner-facing text for a notice (Japanese UI copy).
    public static func text(_ n: Notice) -> (title: String, body: String) {
        switch n {
        case .down:
            ("ドアホンと接続できていません",
             "呼び鈴が押されても執事が応対できない状態です。ドアホンの電源とWi-Fi、玄関サーバーを確認してください。")
        case .restored(let minutes):
            ("ドアホンとの接続が戻りました", "約\(minutes)分間つながっていませんでした。この間の呼び鈴は記録されていない可能性があります。")
        }
    }
}
