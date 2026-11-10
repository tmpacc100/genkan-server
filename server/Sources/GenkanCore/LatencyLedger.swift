import Foundation

/// Per-visit latency hops (design §5.7), measured on genkand's monotonic clock in seconds.
///
/// "Audible" is the arbiter's prediction of when a sample plays at the door (send time + the device's
/// playout), so hops ending there include the doorbell's buffer but not the acoustic path.
/// - `press→greeting`: the bell press to the butler's first audible word.
/// - `visitorEnd→reply`: the visitor stops talking (VAD end) to the start of the next butler sentence.
/// - `ownerAudio→door`: the first chunk of an owner clip reaching genkand to its first audible sample. The
///   phone's own chunking and the network come before this and are not included.
public struct LatencyLedger: Sendable, Equatable {
    public struct Hop: Codable, Sendable, Equatable {
        public var name: String
        public var ms: Int
        public init(name: String, ms: Int) {
            self.name = name
            self.ms = ms
        }
    }

    public static let pressToGreeting = "press→greeting"
    public static let visitorEndToReply = "visitorEnd→reply"
    public static let ownerAudioToDoor = "ownerAudio→door"
    /// Our own voice heard back by the door mic, after its predicted audible start (EchoGate calibration).
    /// Send → heard back = the arbiter's playout (1 s) + this.
    public static let echoReturn = "audible→echo"

    private var pressAt: Double?
    private var greeted = false
    private var visitorEndAt: Double?
    private var ownerAt: Double?

    public init() {}

    public mutating func visitStarted(at t: Double) {
        self = LatencyLedger()
        pressAt = t
    }

    public mutating func visitorEnded(at t: Double) { visitorEndAt = t }

    /// The first chunk of an owner clip arrived (later chunks of the same clip are ignored by the caller).
    public mutating func ownerAudioStarted(at t: Double) {
        if ownerAt == nil { ownerAt = t }
    }

    /// Something became audible at the door at `start`. Returns the hops it completes.
    public mutating func audible(at start: Double, owner: Bool) -> [Hop] {
        var hops: [Hop] = []
        func hop(_ name: String, from t: Double?) {
            guard let t, start >= t else { return }
            hops.append(Hop(name: name, ms: Int(((start - t) * 1000).rounded())))
        }
        if owner {
            hop(Self.ownerAudioToDoor, from: ownerAt)
            ownerAt = nil
            return hops
        }
        if !greeted {
            hop(Self.pressToGreeting, from: pressAt)
            greeted = true
        }
        hop(Self.visitorEndToReply, from: visitorEndAt)
        visitorEndAt = nil
        return hops
    }

    public mutating func visitEnded() { self = LatencyLedger() }

    /// p50 / p95 / count per hop name, for `genkanctl latency`.
    public static func summary(_ hops: [Hop]) -> [(name: String, p50: Int, p95: Int, n: Int)] {
        Dictionary(grouping: hops, by: \.name).map { name, list in
            let ms = list.map(\.ms).sorted()
            func pct(_ p: Double) -> Int { ms[min(ms.count - 1, Int((Double(ms.count - 1) * p).rounded()))] }
            return (name, pct(0.5), pct(0.95), ms.count)
        }.sorted { $0.name < $1.name }
    }
}
