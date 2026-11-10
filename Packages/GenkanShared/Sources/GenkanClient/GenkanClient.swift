import Foundation
import GenkanWire

/// Errors surfaced by the owner API client.
public enum GenkanClientError: Error, Sendable, Equatable {
    case http(Int, String)
    case notPaired
    case badResponse
}

/// Connection settings for one paired home server.
public struct ServerEndpoint: Codable, Hashable, Sendable {
    public var baseURLs: [URL]
    public var token: String
    public var deviceId: DeviceID

    public init(baseURLs: [URL], token: String, deviceId: DeviceID) {
        self.baseURLs = baseURLs
        self.token = token
        self.deviceId = deviceId
    }
}

/// Minimal client for the Genkan owner API. Uses plain URLSession HTTP only, so it is
/// allowed on watchOS outside a call (research H11, TN3135).
public final class GenkanClient: Sendable {
    public let endpoint: ServerEndpoint
    private let session: URLSession

    public init(endpoint: ServerEndpoint, timeout: TimeInterval = 8) {
        self.endpoint = endpoint
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    // MARK: Requests

    public func status() async throws -> StatusDTO {
        try await get("v1/status")
    }

    public func currentVisit() async throws -> VisitDTO? {
        let r: VisitEventsResponse = try await get("v1/visits/current")
        return r.visit
    }

    public func visits(limit: Int = 50) async throws -> [VisitDTO] {
        try await get("v1/visits?limit=\(limit)")
    }

    public func visit(_ id: VisitID) async throws -> VisitDTO {
        try await get("v1/visits/\(id)")
    }

    /// Long-poll for new utterances and visit changes (the Watch's caption feed).
    public func events(visit id: VisitID, after seq: Int, wait: Int = 20) async throws -> VisitEventsResponse {
        try await get("v1/visits/\(id)/events?after=\(seq)&wait=\(wait)", timeout: TimeInterval(wait + 5))
    }

    /// Take over the active visit. Works without knowing the visit id (design §0.8.4).
    public func takeOverCurrent(commandId: String = UUID().uuidString) async throws -> CommandResponse {
        try await post("v1/visits/current/takeover", CommandRequest(commandId: commandId, deviceId: endpoint.deviceId))
    }

    public func takeOver(visit id: VisitID, commandId: String = UUID().uuidString, force: Bool = false) async throws -> CommandResponse {
        try await post("v1/visits/\(id)/takeover", CommandRequest(commandId: commandId, deviceId: endpoint.deviceId, force: force))
    }

    public func handBack(visit id: VisitID) async throws -> CommandResponse {
        try await post("v1/visits/\(id)/handback", CommandRequest(deviceId: endpoint.deviceId))
    }

    public func comingNow(visit id: VisitID) async throws -> CommandResponse {
        try await post("v1/visits/\(id)/atdoor", CommandRequest(deviceId: endpoint.deviceId))
    }

    public func ackRendered(visit id: VisitID, commandId: String) async throws {
        let _: CommandResponse = try await post("v1/visits/\(id)/rendered", RenderedAck(commandId: commandId, deviceId: endpoint.deviceId))
    }

    public func say(visit id: VisitID, quick: QuickPhrase) async throws -> CommandResponse {
        try await post("v1/visits/\(id)/say", SayRequest(deviceId: endpoint.deviceId, kind: .quick, phraseId: quick))
    }

    public func say(visit id: VisitID, dictation text: String) async throws -> CommandResponse {
        try await post("v1/visits/\(id)/say", SayRequest(deviceId: endpoint.deviceId, kind: .dictation, text: text))
    }

    public func ptt(visit id: VisitID, _ state: PTTRequest.State, commandId: String = UUID().uuidString) async throws -> CommandResponse {
        try await post("v1/visits/\(id)/ptt", PTTRequest(commandId: commandId, deviceId: endpoint.deviceId, state: state))
    }

    /// Upload one chunk of push-to-talk audio (16 kHz mono s16le).
    /// The server's verdict on the chunk (`.noVisit` once the visit is over, `.floorBusy` once another device
    /// holds the floor): the caller stops the clip on either.
    @discardableResult
    public func ownerAudio(visit id: VisitID, clip: String, seq: Int, final: Bool, pcm: Data) async throws -> CommandResult? {
        var request = try makeRequest("v1/visits/\(id)/owner-audio?clip=\(clip)&seq=\(seq)&final=\(final ? 1 : 0)&device=\(endpoint.deviceId)")
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = pcm
        let data = try await send(request)
        return (try? WireJSON.decoder().decode(CommandResponse.self, from: data))?.result
    }

    public func search(_ q: String, offline: Bool = false) async throws -> SearchResponse {
        try await post("v1/search", SearchRequest(q: q, offline: offline ? true : nil), timeout: 30)
    }

    // MARK: House rules

    public func rules() async throws -> RulesDTO { try await get("v1/rules") }

    /// Save an edit. The server validates places (spoken aloud) and returns the rules in force.
    public func saveRules(_ r: RulesDTO) async throws -> RulesDTO {
        var req = try makeRequest("v1/rules")
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try WireJSON.encoder().encode(r)
        return try WireJSON.decoder().decode(RulesDTO.self, from: try await send(req))
    }

    // MARK: Push

    /// Hand an APNs token to the server; the reply says whether it will start Live Activities by push.
    public func registerPush(_ r: PushRegistration) async throws -> PushRegistrationResponse {
        try await post("v1/push", r)
    }

    // MARK: Presence and the away digest

    /// "home" or "away", from this device (geofence or the owner's own toggle).
    public func setPresence(_ state: String, source: String) async throws {
        struct Body: Encodable { var state: String; var source: String }
        let _: [String: String] = try await post("v1/presence", Body(state: state, source: source))
    }

    /// "home" or "away", as the server last heard it from any of the owner's devices.
    public func presence() async throws -> String {
        let r: [String: String] = try await get("v1/presence")
        return r["state"] ?? "home"
    }

    public func summary(day: String) async throws -> String {
        let r: [String: String] = try await get("v1/summaries/\(day)")
        return r["text"] ?? ""
    }

    // MARK: People

    public func people() async throws -> [PersonDTO] { try await get("v1/people") }

    public func visits(person id: String) async throws -> [VisitDTO] { try await get("v1/people/\(id)/visits") }

    public func chipURL(person id: String) -> URL? {
        endpoint.baseURLs.first?.appending(path: "v1/people/\(id)/chip.jpg")
    }

    public func forget(person id: String) async throws {
        var r = try makeRequest("v1/people/\(id)")
        r.httpMethod = "DELETE"
        _ = try await send(r)
    }

    /// 「この人は…」: tell the server who was at the door on a visit.
    public func identify(visit id: VisitID, as personId: String) async throws {
        let _: [String: String] = try await post("v1/visits/\(id)/identity", IdentifyRequest(personId: personId))
    }

    /// Authorised GET for images the server serves (thumbnails, face chips).
    public func imageData(_ url: URL) async throws -> Data {
        var r = URLRequest(url: url)
        r.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        r.setValue(endpoint.deviceId, forHTTPHeaderField: "X-Genkan-Device")
        return try await send(r)
    }

    public func thumbnailURL(visit id: VisitID) -> URL? {
        endpoint.baseURLs.first?.appending(path: "v1/visits/\(id)/thumb.jpg")
    }

    /// Authorised request for streaming endpoints (`/v1/live.mjpeg`, `/v1/events`, `/v1/visits/{id}/listen`).
    public func streamingRequest(_ path: String) throws -> URLRequest {
        var r = try makeRequest(path)
        r.timeoutInterval = 45   // idle limit between bytes: the server sends `health` every 15 s
        return r
    }

    // MARK: Coaching and suggestions

    /// 「置き配で」「再配達で」「お断り」「伝言を」: steer the butler without taking the floor.
    public func coach(visit id: VisitID, _ chip: CoachChip, commandId: String = UUID().uuidString) async throws -> CommandResponse {
        try await post("v1/visits/\(id)/coach", CoachRequest(commandId: commandId, deviceId: endpoint.deviceId, chip: chip))
    }

    public func suggestions(visit id: VisitID) async throws -> SuggestionsResponse {
        try await get("v1/visits/\(id)/suggestions", timeout: 15)
    }

    // MARK: Clips and identity corrections

    public func clipURL(visit id: VisitID) -> URL? {
        endpoint.baseURLs.first?.appending(path: "v1/visits/\(id)/clip.mp4")
    }

    /// The recorded clip of a visit, downloaded to a temporary file (AVPlayer cannot send the bearer token).
    public func downloadClip(visit id: VisitID) async throws -> URL {
        var r = try makeRequest("v1/visits/\(id)/clip.mp4")
        r.timeoutInterval = 60
        let data = try await send(r)
        let url = FileManager.default.temporaryDirectory.appending(path: "genkan-clip-\(id).mp4")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// 「この人ではない」: the face match on this visit was wrong.
    public func rejectIdentity(visit id: VisitID) async throws {
        var r = try makeRequest("v1/visits/\(id)/identity")
        r.httpMethod = "DELETE"
        _ = try await send(r)
    }

    // MARK: People editing

    public func editPerson(_ id: String, _ edit: PersonEdit) async throws -> PersonDTO {
        var r = try makeRequest("v1/people/\(id)")
        r.httpMethod = "PATCH"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try WireJSON.encoder().encode(edit)
        return try WireJSON.decoder().decode(PersonDTO.self, from: try await send(r))
    }

    public func merge(person id: String, with other: String) async throws -> PersonDTO {
        try await post("v1/people/\(id)/merge", MergeRequest(other: other))
    }

    /// A household member from a photo (JPEG). Returns the person, or the reason no face was learned.
    public func enroll(name: String, jpeg: Data) async throws -> EnrollResponse {
        try await post("v1/people", EnrollRequest(displayName: name, jpegBase64: jpeg.base64EncodedString()), timeout: 30)
    }

    /// Add photos to someone already known.
    public func enroll(person id: String, jpeg: Data) async throws -> EnrollResponse {
        try await post("v1/people/\(id)/enroll", EnrollRequest(displayName: "", jpegBase64: jpeg.base64EncodedString()), timeout: 30)
    }

    // MARK: Rules in plain words, previews, settings, statistics

    public func compileRules(_ text: String) async throws -> RulesCompileResponse {
        try await post("v1/rules/compile", RulesCompileRequest(text: text), timeout: 30)
    }

    public func previewRules(_ situation: PreviewSituation, rules: RulesDTO? = nil, settings: OwnerSettingsDTO? = nil) async throws -> RulesPreviewResponse {
        try await post("v1/rules/preview", RulesPreviewRequest(situation: situation, rules: rules, settings: settings), timeout: 30)
    }

    public func settings() async throws -> OwnerSettingsDTO { try await get("v1/settings") }

    public func saveSettings(_ s: OwnerSettingsDTO) async throws -> OwnerSettingsDTO {
        var r = try makeRequest("v1/settings")
        r.httpMethod = "PUT"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try WireJSON.encoder().encode(s)
        return try WireJSON.decoder().decode(OwnerSettingsDTO.self, from: try await send(r))
    }

    public func stats(days: Int = 30) async throws -> StatsDTO { try await get("v1/stats?days=\(days)") }

    // MARK: The door without a visitor

    /// 「玄関で話す」: open the door speaker (a takeover when someone is already there).
    public func openDoor(commandId: String = UUID().uuidString) async throws -> CommandResponse {
        try await post("v1/door/talk", CommandRequest(commandId: commandId, deviceId: endpoint.deviceId))
    }

    /// 「執事に言わせる」: the butler says this at the door.
    public func doorSay(_ text: String) async throws -> CommandResponse {
        try await post("v1/door/say", DoorSayRequest(deviceId: endpoint.deviceId, text: text))
    }

    public func doorSnapshot() async throws -> Data {
        var r = try makeRequest("v1/door/snapshot.jpg")
        r.timeoutInterval = 10
        return try await send(r)
    }

    /// Talk with the butler about the door (Claude, text only).
    public func chat(_ messages: [ChatMessage]) async throws -> ChatResponse {
        try await post("v1/butler/chat", ChatRequest(messages: messages), timeout: 40)
    }

    // MARK: Test hooks (simulated provider only)

    public func testRing(scenario: String) async throws {
        struct Ring: Codable { var scenario: String }
        let _: [String: String] = try await post("test/ring", Ring(scenario: scenario))
    }

    public func testBarrier(_ name: String, parties: Int = 2) async throws {
        struct Empty: Codable {}
        let _: [String: String] = try await post("test/barrier/\(name)?parties=\(parties)", Empty(), timeout: 200)
    }

    // MARK: Plumbing

    private func makeRequest(_ path: String) throws -> URLRequest {
        guard let base = endpoint.baseURLs.first, let url = URL(string: path, relativeTo: base) else {
            throw GenkanClientError.notPaired
        }
        var r = URLRequest(url: url)
        r.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        r.setValue(endpoint.deviceId, forHTTPHeaderField: "X-Genkan-Device")
        return r
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GenkanClientError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: data, as: UTF8.self)
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? body
            throw GenkanClientError.http(http.statusCode, message)
        }
        return data
    }

    private func get<T: Decodable>(_ path: String, timeout: TimeInterval? = nil) async throws -> T {
        var r = try makeRequest(path)
        if let timeout { r.timeoutInterval = timeout }
        return try WireJSON.decoder().decode(T.self, from: try await send(r))
    }

    private func post<B: Encodable, T: Decodable>(_ path: String, _ body: B, timeout: TimeInterval? = nil) async throws -> T {
        var r = try makeRequest(path)
        r.httpMethod = "POST"
        if let timeout { r.timeoutInterval = timeout }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try WireJSON.encoder().encode(body)
        return try WireJSON.decoder().decode(T.self, from: try await send(r))
    }
}

/// Parses a Server-Sent Events byte stream into `LinkEvent`s.
public struct SSEParser: Sendable {
    private var buffer = ""
    private var data: [String] = []

    public init() {}

    /// Feed one line (without the trailing newline). Returns an event when a blank line completes one.
    public mutating func feed(line: String) -> LinkEvent? {
        if line.isEmpty {
            defer { data.removeAll() }
            guard !data.isEmpty else { return nil }
            let json = data.joined(separator: "\n")
            return try? WireJSON.decoder().decode(LinkEvent.self, from: Data(json.utf8))
        }
        if line.hasPrefix("data:") {
            data.append(String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
}
