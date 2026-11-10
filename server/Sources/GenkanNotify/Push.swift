import Foundation
import GenkanWire

/// APNs settings, read from `<var>/secrets/apns.json` so key material never sits in a config file in the repo.
/// Without that file genkand runs on the loopback transport only (simulator, CI).
public struct PushSettings: Codable, Sendable, Equatable {
    public var keyId: String
    public var teamId: String
    /// The APNs auth key (.p8); relative paths are resolved against the secrets directory.
    public var keyFile: String
    public var bundleId: String = "id.genkan.app"
    /// Development builds (Xcode, `aps-environment = development`) get tokens for the sandbox.
    public var production: Bool = false
    /// Broadcast channels need "Broadcast Capability" on the App ID; off → per-activity push tokens only.
    public var channels: Bool = true

    public init(keyId: String, teamId: String, keyFile: String, bundleId: String = "id.genkan.app",
                production: Bool = false, channels: Bool = true) {
        self.keyId = keyId
        self.teamId = teamId
        self.keyFile = keyFile
        self.bundleId = bundleId
        self.production = production
        self.channels = channels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keyId = try c.decode(String.self, forKey: .keyId)
        teamId = try c.decode(String.self, forKey: .teamId)
        keyFile = try c.decode(String.self, forKey: .keyFile)
        bundleId = try c.decodeIfPresent(String.self, forKey: .bundleId) ?? "id.genkan.app"
        production = try c.decodeIfPresent(Bool.self, forKey: .production) ?? false
        channels = try c.decodeIfPresent(Bool.self, forKey: .channels) ?? true
    }

    public static func load(secretsDir: URL) -> PushSettings? {
        guard let data = try? Data(contentsOf: secretsDir.appending(path: "apns.json")) else { return nil }
        return try? JSONDecoder().decode(PushSettings.self, from: data)
    }

    public var deviceHost: String { production ? "api.push.apple.com" : "api.sandbox.push.apple.com" }
    public var broadcastHost: String { production ? "api-broadcast.push.apple.com" : "api-broadcast.sandbox.push.apple.com" }
    public var manageBase: String {
        production ? "https://api-manage-broadcast.push.apple.com:2196" : "https://api-manage-broadcast.sandbox.push.apple.com:2195"
    }
}

public struct APNsResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// APNs error reason, e.g. `BadDeviceToken`, `Unregistered`, `ChannelNotRegistered`.
    public var reason: String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["reason"] as? String
    }

    /// The token or channel is gone for good: stop using it.
    public var isDeadTarget: Bool {
        status == 410 || ["BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic", "ChannelNotRegistered",
                          "BadChannelId"].contains(reason ?? "")
    }
}

/// The only network seam of the push path (tests record requests instead of sending them).
public protocol APNsHTTP: Sendable {
    func send(_ request: URLRequest) async throws -> APNsResponse
}

public struct URLSessionAPNsHTTP: APNsHTTP {
    let session: URLSession

    public init() {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        session = URLSession(configuration: c)
    }

    public func send(_ request: URLRequest) async throws -> APNsResponse {
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (k, v) in http?.allHeaderFields ?? [:] {
            if let k = k as? String, let v = v as? String { headers[k.lowercased()] = v }
        }
        return APNsResponse(status: http?.statusCode ?? 0, headers: headers, body: data)
    }
}

/// Builds and sends the four kinds of APNs request genkand makes (research H1–H9, H18): Live Activity
/// pushes to a token, broadcasts on a channel, ordinary alerts, and channel management. Bodies carry
/// headlines only, never transcripts (design §6.6); every body is checked against the 4 KB limit.
public struct APNsClient: Sendable {
    public let settings: PushSettings
    let signer: APNsTokenSigner
    let http: APNsHTTP

    public init(settings: PushSettings, pem: String, http: APNsHTTP = URLSessionAPNsHTTP()) throws {
        self.settings = settings
        signer = try APNsTokenSigner(pem: pem, keyId: settings.keyId, teamId: settings.teamId)
        self.http = http
    }

    public static func make(settings: PushSettings, secretsDir: URL) throws -> APNsClient {
        let path = settings.keyFile.hasPrefix("/") ? URL(fileURLWithPath: settings.keyFile) : secretsDir.appending(path: settings.keyFile)
        return try APNsClient(settings: settings, pem: String(contentsOf: path, encoding: .utf8))
    }

    private func request(_ url: String, method: String = "POST", body: Data?, headers: [String: String]) throws -> URLRequest {
        guard let u = URL(string: url) else { throw APNsError.badKey }
        var r = URLRequest(url: u)
        r.httpMethod = method
        r.httpBody = body
        r.setValue("bearer \(try signer.token())", forHTTPHeaderField: "authorization")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    public func liveActivity(token: String, body: Data, priority: Int, expiration: Date? = nil) async throws -> APNsResponse {
        var h = ["apns-push-type": "liveactivity", "apns-topic": "\(settings.bundleId).push-type.liveactivity",
                 "apns-priority": "\(priority)"]
        if let expiration { h["apns-expiration"] = "\(Int(expiration.timeIntervalSince1970))" }
        return try await http.send(request("https://\(settings.deviceHost)/3/device/\(token)", body: body, headers: h))
    }

    public func broadcast(channel: String, body: Data, priority: Int) async throws -> APNsResponse {
        let h = ["apns-push-type": "liveactivity", "apns-channel-id": channel, "apns-priority": "\(priority)",
                 "apns-expiration": "0"]
        return try await http.send(request("https://\(settings.broadcastHost)/4/broadcasts/apps/\(settings.bundleId)",
                                           body: body, headers: h))
    }

    public func alert(token: String, body: Data, collapseId: String?) async throws -> APNsResponse {
        var h = ["apns-push-type": "alert", "apns-topic": settings.bundleId, "apns-priority": "10"]
        if let collapseId { h["apns-collapse-id"] = collapseId }
        return try await http.send(request("https://\(settings.deviceHost)/3/device/\(token)", body: body, headers: h))
    }

    /// A new channel ("Most Recent Message Stored", so a phone that was briefly offline still gets the final line).
    public func createChannel() async throws -> String {
        let body = Data(#"{"message-storage-policy":1,"push-type":"LiveActivity"}"#.utf8)
        let r = try await http.send(request("\(settings.manageBase)/1/apps/\(settings.bundleId)/channels", body: body, headers: [:]))
        guard r.status == 201 || r.status == 200, let id = r.headers["apns-channel-id"], !id.isEmpty else {
            throw APNsError.rejected(r.status, r.reason ?? String(decoding: r.body, as: UTF8.self))
        }
        return id
    }

    public func deleteChannel(_ id: String) async throws {
        _ = try await http.send(request("\(settings.manageBase)/1/apps/\(settings.bundleId)/channels", method: "DELETE",
                                        body: nil, headers: ["apns-channel-id": id]))
    }
}

/// Ordinary notifications: the ring when Live Activities are unavailable, and the 「お出かけ中の来客」 digest.
/// `mutable-content` lets the notification service extension attach the visit's thumbnail.
public enum AlertPayload {
    public static func body(title: String, body: String, kind: String, visitId: VisitID?, timeSensitive: Bool,
                            sound: String? = "default") throws -> Data {
        var aps: [String: Any] = ["alert": ["title": title, "body": body], "thread-id": "genkan.\(kind)", "mutable-content": 1]
        if let sound { aps["sound"] = sound }
        if timeSensitive { aps["interruption-level"] = "time-sensitive" }
        var root: [String: Any] = ["aps": aps, "kind": kind]
        if let visitId { root["visitId"] = visitId }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        guard data.count <= LiveActivityPayload.maxBytes else { throw APNsError.payloadTooLarge(data.count) }
        return data
    }
}

/// Push state that survives restarts: each paired device's tokens and the broadcast channel pool.
struct PushState: Codable, Equatable {
    struct Device: Codable, Equatable {
        var deviceToken: String?
        var startToken: String?
        var updatedAt: Date
    }
    struct Channel: Codable, Equatable {
        var id: String
        var visitId: VisitID?
        /// Free for a new visit after this time (a dismissed activity may still listen for a while).
        var freeAt: Date
    }
    var devices: [String: Device] = [:]
    var channels: [Channel] = []
}

/// Delivers the moment to devices that are not holding the event stream open (design §9.2): the Live Activity
/// is started with push-to-start and followed on a broadcast channel (falling back to per-activity tokens),
/// and a device without a push-to-start token gets an ordinary time-sensitive alert instead.
/// Events arrive in order from one forwarding task, so a start is always sent before its updates.
public actor PushNotifier {
    public typealias Log = @Sendable (String) -> Void

    let client: APNsClient
    let stateURL: URL
    let log: Log
    private var state: PushState
    /// Per-visit delivery: the channel (if any), activity update tokens by device, and the last event sent.
    private var visits: [VisitID: (channel: String?, tokens: [String: String], last: LAEvent?, startedAt: Date)] = [:]
    private var channelsBrokenUntil: Date = .distantPast
    /// Channels are kept unused this long after a visit ends; pool kept at most this size.
    static let channelCooldown: TimeInterval = 20 * 60
    static let poolSize = 4

    public init(client: APNsClient, stateURL: URL, log: @escaping Log = { _ in }) {
        self.client = client
        self.stateURL = stateURL
        self.log = log
        if let data = try? Data(contentsOf: stateURL), let s = try? JSONDecoder().decode(PushState.self, from: data) {
            state = s
        } else {
            state = PushState()
        }
    }

    public nonisolated var settings: PushSettings { client.settings }

    // MARK: Registration

    public func register(deviceId: String, _ r: PushRegistration, now: Date = Date()) async {
        let token = r.token.lowercased().filter(\.isHexDigit)
        guard !token.isEmpty else { return }
        switch r.kind {
        case .device, .liveActivityStart:
            var d = state.devices[deviceId] ?? PushState.Device(updatedAt: now)
            if r.kind == .device { d.deviceToken = token } else { d.startToken = token }
            d.updatedAt = now
            // A token belongs to one device: drop it from any other entry (re-pairing the same phone).
            for (id, var other) in state.devices where id != deviceId {
                if other.deviceToken == token { other.deviceToken = nil }
                if other.startToken == token { other.startToken = nil }
                state.devices[id] = other
            }
            state.devices[deviceId] = d
            save()
        case .liveActivity:
            guard let visitId = r.visitId, var v = visits[visitId] else { return }
            v.tokens[deviceId] = token
            visits[visitId] = v
            // The token can arrive seconds after the start (research H2): catch it up with the latest state.
            if let last = v.last, last.kind != .start, v.channel == nil {
                await sendToToken(deviceId: deviceId, token: token, event: last)
            }
        }
    }

    public func forget(deviceId: String) {
        state.devices[deviceId] = nil
        save()
    }

    /// Whether this device will get its Live Activity started by push (the app then leaves starting to APNs).
    public func startsByPush(deviceId: String) -> Bool { state.devices[deviceId]?.startToken != nil }

    // MARK: Delivery

    public func handle(_ e: LAEvent, now: Date = Date()) async {
        switch e.kind {
        case .start:
            await start(e, now: now)
        case .update, .end:
            guard var v = visits[e.visitId] else { return }
            v.last = e
            visits[e.visitId] = v
            let body: Data
            do { body = try LiveActivityPayload.body(e) } catch { return log("push: \(error)") }
            let priority = LiveActivityPayload.priority(e)
            if let channel = v.channel {
                do {
                    let r = try await client.broadcast(channel: channel, body: body, priority: priority)
                    if r.status != 200 {
                        log("push: broadcast \(r.status) \(r.reason ?? "")")
                        if r.isDeadTarget { dropChannel(channel) }
                    }
                } catch { log("push: broadcast failed: \(error)") }
            }
            for (device, token) in v.tokens { await sendToToken(deviceId: device, token: token, event: e) }
            if e.kind == .end { finish(e.visitId, now: now) }
        }
    }

    private func start(_ e: LAEvent, now: Date) async {
        let channel = await checkoutChannel(for: e.visitId, now: now)
        visits[e.visitId] = (channel, [:], e, now)
        // Visits older than an hour are no longer followed.
        visits = visits.filter { now.timeIntervalSince($0.value.startedAt) < 3600 }

        var start = e
        // A push-to-start without an alert is not shown (research Q21): the ring always says who is at the door.
        if start.alertTitle == nil {
            start.alertTitle = e.state.headline
            start.alertBody = e.state.line
        }
        for (deviceId, d) in state.devices {
            if let token = d.startToken {
                do {
                    let body = try LiveActivityPayload.body(start, input: channel.map { .channel($0) } ?? .token)
                    // A ring older than 90 s is not worth starting an activity for (research H16).
                    let r = try await client.liveActivity(token: token, body: body, priority: 10, expiration: now.addingTimeInterval(90))
                    if r.status == 200 {
                        log("push: live activity start → \(deviceId)\(channel == nil ? " (token updates)" : "")")
                        continue
                    }
                    log("push: start \(r.status) \(r.reason ?? "")")
                    if r.isDeadTarget { state.devices[deviceId]?.startToken = nil; save() }
                } catch { log("push: start failed: \(error)") }
            }
            // No push-to-start (Live Activities off, older token gone): an ordinary alert still rings the phone.
            if let token = d.deviceToken {
                await alert(deviceId: deviceId, token: token, title: start.alertTitle ?? "", body: start.alertBody ?? "",
                            kind: "ring", visitId: e.visitId, timeSensitive: start.sound != "none", sound: start.apnsSound)
            }
        }
    }

    /// The nightly 「お出かけ中の来客」 digest and other owner notices.
    public func notify(title: String, body: String, kind: String, visitId: VisitID? = nil) async {
        for (deviceId, d) in state.devices {
            guard let token = d.deviceToken else { continue }
            await alert(deviceId: deviceId, token: token, title: title, body: body, kind: kind, visitId: visitId, timeSensitive: false)
        }
    }

    private func alert(deviceId: String, token: String, title: String, body: String, kind: String, visitId: VisitID?,
                       timeSensitive: Bool, sound: String? = "default") async {
        do {
            let payload = try AlertPayload.body(title: title, body: body, kind: kind, visitId: visitId, timeSensitive: timeSensitive,
                                                sound: sound)
            let r = try await client.alert(token: token, body: payload, collapseId: visitId.map { "\(kind).\($0)" })
            guard r.status != 200 else { return log("push: \(kind) alert → \(deviceId)") }
            log("push: alert \(r.status) \(r.reason ?? "")")
            if r.isDeadTarget { state.devices[deviceId]?.deviceToken = nil; save() }
        } catch { log("push: alert failed: \(error)") }
    }

    private func sendToToken(deviceId: String, token: String, event: LAEvent) async {
        do {
            let r = try await client.liveActivity(token: token, body: try LiveActivityPayload.body(event),
                                                  priority: LiveActivityPayload.priority(event))
            guard r.status != 200 else { return }
            log("push: update \(r.status) \(r.reason ?? "")")
            if r.isDeadTarget { visits[event.visitId]?.tokens[deviceId] = nil }
        } catch { log("push: update failed: \(error)") }
    }

    // MARK: Channels

    /// Create the pool ahead of the first ring, so a press never waits on channel creation.
    public func prepare(now: Date = Date()) async {
        guard settings.channels else { return }
        while state.channels.count < 2 {
            guard let id = await createChannel(now: now) else { return }
            state.channels.append(.init(id: id, visitId: nil, freeAt: now))
            save()
        }
    }

    private func checkoutChannel(for visitId: VisitID, now: Date) async -> String? {
        guard settings.channels, now >= channelsBrokenUntil else { return nil }
        if let i = state.channels.firstIndex(where: { $0.visitId == nil && $0.freeAt <= now }) {
            state.channels[i].visitId = visitId
            save()
            return state.channels[i].id
        }
        guard let id = await createChannel(now: now) else { return nil }
        state.channels.append(.init(id: id, visitId: visitId, freeAt: now))
        save()
        return id
    }

    private func createChannel(now: Date) async -> String? {
        do {
            return try await client.createChannel()
        } catch {
            // Usually: Broadcast Capability is not enabled on the App ID. Per-activity tokens still work.
            log("push: cannot create a broadcast channel (\(error)); using activity tokens for 10 min")
            channelsBrokenUntil = now.addingTimeInterval(600)
            return nil
        }
    }

    private func finish(_ visitId: VisitID, now: Date) {
        if let i = state.channels.firstIndex(where: { $0.visitId == visitId }) {
            state.channels[i].visitId = nil
            state.channels[i].freeAt = now.addingTimeInterval(Self.channelCooldown)
        }
        // Keep the pool small: channels beyond it are deleted once free.
        let surplus = state.channels.count - Self.poolSize
        if surplus > 0 {
            let idle = state.channels.filter { $0.visitId == nil }.prefix(surplus).map(\.id)
            state.channels.removeAll { idle.contains($0.id) }
            let client = self.client
            Task { for id in idle { try? await client.deleteChannel(id) } }
        }
        save()
    }

    private func dropChannel(_ id: String) {
        state.channels.removeAll { $0.id == id }
        for (k, v) in visits where v.channel == id { visits[k]?.channel = nil }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
    }

    // Test access.
    var channelIds: [String] { state.channels.map(\.id) }
}
