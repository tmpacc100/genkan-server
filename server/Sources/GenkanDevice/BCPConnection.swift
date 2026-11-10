import Foundation
import Network

/// A framed BCP connection over a unix stream socket (Network.framework).
/// Sends are fire-and-forget and ordered; received frames arrive on `frames`.
public final class BCPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var decoder = BCPFrame.Decoder()
    private var continuation: AsyncStream<BCPFrame.Decoded>.Continuation?
    private var stateContinuation: AsyncStream<Bool>.Continuation?
    public let frames: AsyncStream<BCPFrame.Decoded>
    /// `true` when ready, `false` once failed or cancelled.
    public let readiness: AsyncStream<Bool>

    public init(connection: NWConnection, label: String) {
        self.connection = connection
        queue = DispatchQueue(label: "genkan.bcp.\(label)", qos: .userInteractive)
        var c: AsyncStream<BCPFrame.Decoded>.Continuation?
        frames = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
        var s: AsyncStream<Bool>.Continuation?
        readiness = AsyncStream(bufferingPolicy: .bufferingNewest(4)) { s = $0 }
        stateContinuation = s
    }

    /// Client side: connect to a provider's socket.
    public convenience init(path: String) {
        let conn = NWConnection(to: .unix(path: path), using: NWParameters(tls: nil, tcp: NWProtocolTCP.Options()))
        self.init(connection: conn, label: "client")
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.stateContinuation?.yield(true)
            // No socket yet (the provider is still starting) parks the connection in .waiting forever:
            // report it as not ready so the device loop cancels it and retries with backoff.
            case .waiting: self?.stateContinuation?.yield(false)
            case .failed, .cancelled:
                self?.stateContinuation?.yield(false)
                self?.stateContinuation?.finish()
                self?.continuation?.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                let decoded = self.lock.withLock { self.decoder.feed(data) }
                for d in decoded { self.continuation?.yield(d) }
            }
            if isComplete || error != nil {
                self.continuation?.finish()
                self.stateContinuation?.yield(false)
                self.connection.cancel()
                return
            }
            self.receive()
        }
    }

    public func send(_ message: BCPMessage) { send(raw: BCPFrame.encode(message)) }
    public func send(_ block: PCMBlock) { send(raw: BCPFrame.encode(block)) }

    public func send(raw: Data) {
        connection.send(content: raw, completion: .contentProcessed { _ in })
    }

    public func cancel() {
        connection.cancel()
        continuation?.finish()
    }
}

/// Server side of BCP (used by d340sim; the Python sidecar has its own).
public final class BCPListener: @unchecked Sendable {
    private let listener: NWListener
    public let connections: AsyncStream<BCPConnection>
    private var continuation: AsyncStream<BCPConnection>.Continuation?

    public init(path: String) throws {
        unlink(path)
        let params = NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        params.requiredLocalEndpoint = .unix(path: path)
        listener = try NWListener(using: params)
        var c: AsyncStream<BCPConnection>.Continuation?
        connections = AsyncStream { c = $0 }
        continuation = c
    }

    public func start() {
        listener.newConnectionHandler = { [weak self] conn in
            let c = BCPConnection(connection: conn, label: "server")
            c.start()
            self?.continuation?.yield(c)
        }
        listener.start(queue: DispatchQueue(label: "genkan.bcp.listener"))
    }

    public func cancel() {
        listener.cancel()
        continuation?.finish()
    }
}
