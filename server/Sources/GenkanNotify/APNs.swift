import CryptoKit
import Foundation
import GenkanCore
import GenkanWire

/// Live Activity pushes over APNs (design §9.2, research H1–H9). Used only when `<var>/secrets/apns.json`
/// exists (see Push.swift); in the simulator profile the loopback transport (SSE to the app) drives the Live
/// Activity instead, because `simctl push` cannot (research H6).
public enum APNsError: Error, Sendable, Equatable {
    case badKey, payloadTooLarge(Int), rejected(Int, String)
}

/// ES256 provider tokens, reused for 50 minutes (APNs rejects refreshing more often than every 20).
public final class APNsTokenSigner: @unchecked Sendable {
    private let key: P256.Signing.PrivateKey
    private let keyId: String
    private let teamId: String
    private let lock = NSLock()
    private var cached: (token: String, at: Date)?

    public init(pem: String, keyId: String, teamId: String) throws {
        guard let k = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { throw APNsError.badKey }
        key = k
        self.keyId = keyId
        self.teamId = teamId
    }

    public func token(now: Date = Date()) throws -> String {
        try lock.withLock {
            if let c = cached, now.timeIntervalSince(c.at) < 50 * 60 { return c.token }
            let header = Self.b64(Data(#"{"alg":"ES256","kid":"\#(keyId)"}"#.utf8))
            let claims = Self.b64(Data(#"{"iss":"\#(teamId)","iat":\#(Int(now.timeIntervalSince1970))}"#.utf8))
            let input = "\(header).\(claims)"
            let sig = try key.signature(for: Data(input.utf8)).rawRepresentation
            let t = "\(input).\(Self.b64(sig))"
            cached = (t, now)
            return t
        }
    }

    static func b64(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Builds the `aps` payload for a Live Activity event. Content state is encoded with a default
/// JSONEncoder (dates as seconds since 2001) so ActivityKit decodes it (research H3); no transcripts.
public enum LiveActivityPayload {
    public static let maxBytes = 4096

    /// How a push-to-start subscribes the new activity for updates (iOS 18+).
    public enum StartInput: Sendable, Equatable { case channel(String), token }

    public static func body(_ e: LAEvent, input: StartInput? = nil) throws -> Data {
        let state = try JSONSerialization.jsonObject(with: JSONEncoder().encode(e.state))
        var aps: [String: Any] = [
            "timestamp": Int(e.timestamp.timeIntervalSince1970),
            "event": e.kind == .start ? "start" : (e.kind == .end ? "end" : "update"),
            "content-state": state,
        ]
        if let stale = e.staleDate { aps["stale-date"] = Int(stale.timeIntervalSince1970) }
        if e.kind == .start {
            aps["attributes-type"] = "VisitAttributes"
            aps["attributes"] = ["visitId": e.visitId, "startedAt": e.startedAt.timeIntervalSinceReferenceDate]
            switch input {
            case .channel(let id): aps["input-push-channel"] = id
            case .token: aps["input-push-token"] = 1
            case nil: break
            }
        }
        if let d = e.dismissalDate { aps["dismissal-date"] = Int(d.timeIntervalSince1970) }
        if let title = e.alertTitle {
            aps["alert"] = ["title": title, "body": e.alertBody ?? ""]
            if let sound = e.apnsSound { aps["sound"] = sound }
        }
        let data = try JSONSerialization.data(withJSONObject: ["aps": aps], options: [.sortedKeys])
        guard data.count <= maxBytes else { throw APNsError.payloadTooLarge(data.count) }
        return data
    }

    /// Alerting and start/end pushes go at priority 10; silent updates at 5 so iOS does not throttle (H5).
    public static func priority(_ e: LAEvent) -> Int { e.kind == .update && e.alertTitle == nil ? 5 : 10 }
}

