import Foundation
import GenkanCore

/// Facts from the provider, stamped on receipt in genkand (research A9, D10).
public enum DeviceEvent: Sendable, Equatable {
    case hello(provider: String, simulated: Bool, firmware: String, talk: TalkFormat?)
    case edge(kind: String, on: Bool)
    case talkOpened(session: Int, format: TalkFormat)
    case talkOpenFailed(String)
    case talkAck(seq: UInt32, rttMs: Int)
    case talkResetDone(cutSample: Int?)
    case talkReady(session: Int)
    case talkClosed(session: Int)
    /// Oracle transcripts from the simulator (CI mode, design §0.8.9).
    case oracleSpeech(kind: String, text: String?, confidence: Double)
    /// The provider lost (`false`) or regained (`true`) the doorbell itself while the socket stayed up.
    case deviceHealth(online: Bool)
    /// The doorbell's Wi-Fi signal, as the device reports it (sampled about once a minute).
    case wifiSignal(Int)
    case disconnected
}

/// genkand's side of BCP. Talks to `bcp-sidecar` (real D340) or `d340sim` identically (design §4.1).
public final class BCPDevice: @unchecked Sendable {
    public let socketPath: String
    private let lock = NSLock()
    private var connection: BCPConnection?
    private var nextId = 1
    private var continuation: AsyncStream<DeviceEvent>.Continuation?
    public let events: AsyncStream<DeviceEvent>
    private var wantOracle: Bool
    private var running = true

    public init(socketPath: String, oracle: Bool) {
        self.socketPath = socketPath
        wantOracle = oracle
        var c: AsyncStream<DeviceEvent>.Continuation?
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
    }

    /// Connect and keep reconnecting with backoff (0.5 → 5 s).
    public func start() {
        Task.detached { [weak self] in
            var backoff = 0.5
            while let self, self.lock.withLock({ self.running }) {
                let conn = BCPConnection(path: self.socketPath)
                conn.start()
                var ready = false
                for await r in conn.readiness { ready = r; break }
                if ready {
                    backoff = 0.5
                    self.lock.withLock { self.connection = conn }
                    var sub = BCPMessage(type: "subscribe")
                    sub.final = self.wantOracle
                    self.send(sub)
                    for await frame in conn.frames { self.handle(frame) }
                    self.lock.withLock { self.connection = nil }
                    self.continuation?.yield(.disconnected)
                } else {
                    conn.cancel()
                }
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(5, backoff * 2)
            }
        }
    }

    public func stop() {
        lock.withLock {
            running = false
            connection?.cancel()
        }
        continuation?.finish()
    }

    private func handle(_ frame: BCPFrame.Decoded) {
        guard case .message(let m) = frame else { return }
        let event: DeviceEvent?
        switch m.type {
        case "hello":
            event = .hello(provider: m.provider ?? "?", simulated: m.simulated ?? false, firmware: m.firmVer ?? "?", talk: m.talk)
        case "edge":
            event = m.kind.map { .edge(kind: $0, on: m.on ?? false) }
        case "talk.opened":
            if let e = m.error { event = .talkOpenFailed(e) } else { event = .talkOpened(session: m.session ?? 0, format: m.talk ?? TalkFormat()) }
        case "talk.ack":
            event = .talkAck(seq: m.seq ?? 0, rttMs: m.rttMs ?? 0)
        case "talk.reset.done":
            event = .talkResetDone(cutSample: m.cutSample)
        case "talk.ready":
            event = .talkReady(session: m.session ?? 0)
        case "talk.closed":
            event = .talkClosed(session: m.session ?? -1)
        case "talk.error":
            // The speaker stopped taking audio: same handling as a failed open (voice degraded, owner told).
            event = m.error == "overrun" ? nil : .talkOpenFailed(m.error ?? "device")
        case "device.health":
            event = .deviceHealth(online: m.on ?? true)
        case "device.wifi":
            event = m.signal.map { .wifiSignal($0) }
        case "sim.speech":
            event = .oracleSpeech(kind: m.kind ?? "", text: m.text, confidence: m.confidence ?? 1)
        default:
            event = nil
        }
        if let event { continuation?.yield(event) }
    }

    @discardableResult
    public func send(_ m: BCPMessage) -> Int {
        var m = m
        let (id, conn) = lock.withLock { () -> (Int, BCPConnection?) in
            nextId += 1
            return (nextId, connection)
        }
        if m.id == nil { m.id = id }
        conn?.send(m)
        return id
    }

    /// Hot path: one PCM block, written straight to the socket (no actor hop).
    public func send(_ block: PCMBlock) {
        lock.withLock { connection }?.send(block)
    }

    public var isConnected: Bool { lock.withLock { connection != nil } }

    public func openTalk() { send(BCPMessage(type: "talk.open")) }

    public func resetTalk(session: Int, reopen: Bool) {
        var m = BCPMessage(type: "talk.reset")
        m.session = session
        m.reopen = reopen
        m.drain = false
        send(m)
    }

    public func closeTalk(session: Int, drain: Bool) {
        var m = BCPMessage(type: "talk.close")
        m.session = session
        m.drain = drain
        send(m)
    }

    /// Test hook: tell the simulator what a block range says (speaker log and oracle hearing).
    public func annotate(session: Int, sentenceId: String, lane: String, text: String, fromSeq: UInt32, toSeq: UInt32, charOffsets: [Int]) {
        var m = BCPMessage(type: "talk.annotate")
        m.session = session
        m.sentenceId = sentenceId
        m.kind = lane
        m.text = text
        m.fromSeq = fromSeq
        m.toSeq = toSeq
        m.charSampleOffsets = charOffsets
        send(m)
    }
}
