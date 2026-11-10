import CryptoKit
import Foundation
import GenkanWire
import Testing
@testable import GenkanNotify

/// Records every APNs request and answers from a script (no network).
final class FakeAPNs: APNsHTTP, @unchecked Sendable {
    struct Sent {
        var url: String
        var method: String
        var headers: [String: String]
        var json: [String: Any]
        var aps: [String: Any] { json["aps"] as? [String: Any] ?? [:] }
    }

    private let lock = NSLock()
    private var _sent: [Sent] = []
    var sent: [Sent] { lock.withLock { _sent } }
    var channelCounter = 0
    var failChannels = false
    var answer: @Sendable (URLRequest) -> APNsResponse? = { _ in nil }

    func send(_ request: URLRequest) async throws -> APNsResponse {
        let json = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let s = Sent(url: request.url!.absoluteString, method: request.httpMethod ?? "", headers: request.allHTTPHeaderFields ?? [:], json: json)
        return lock.withLock {
            _sent.append(s)
            if let a = answer(request) { return a }
            if s.url.hasSuffix("/channels") && s.method == "POST" {
                if failChannels { return APNsResponse(status: 403, body: Data(#"{"reason":"BroadcastNotEnabled"}"#.utf8)) }
                channelCounter += 1
                return APNsResponse(status: 201, headers: ["apns-channel-id": "ch\(channelCounter)=="])
            }
            return APNsResponse(status: 200)
        }
    }
}

@Suite struct PushTests {
    let dir = FileManager.default.temporaryDirectory.appending(path: "push-\(UUID().uuidString)")

    func notifier(_ http: FakeAPNs, channels: Bool = true) throws -> PushNotifier {
        let settings = PushSettings(keyId: "KEY1234567", teamId: "TEAM123456", keyFile: "k.p8", channels: channels)
        let client = try APNsClient(settings: settings, pem: P256.Signing.PrivateKey().pemRepresentation, http: http)
        return PushNotifier(client: client, stateURL: dir.appending(path: "push.json"))
    }

    func event(_ kind: LAEvent.Kind, _ line: String, alert: Bool = false, at t: Double = 0) -> LAEvent {
        let state = VisitContentState(seq: Int(t), phase: kind == .end ? .done : .conversing, headline: "配達員・ヤマト", line: line,
                                      roleSymbol: "shippingbox.fill", activity: .listening, canTakeOver: kind != .end)
        return LAEvent(kind: kind, visitId: "v1", startedAt: Date(timeIntervalSince1970: 1_794_200_000), state: state,
                       alertTitle: alert ? "配達員・ヤマト" : nil, alertBody: alert ? line : nil,
                       staleDate: Date(timeIntervalSince1970: 1_794_200_120 + t), timestamp: Date(timeIntervalSince1970: 1_794_200_000 + t))
    }

    @Test func ringStartsTheActivityByPushAndFollowsItOnAChannel() async throws {
        let http = FakeAPNs()
        let push = try notifier(http)
        await push.register(deviceId: "iphone-1", PushRegistration(kind: .liveActivityStart, token: "AB CD 01"))
        #expect(await push.startsByPush(deviceId: "iphone-1"))
        await push.prepare()
        #expect(http.sent.filter { $0.url.hasSuffix("/channels") }.count == 2)

        await push.handle(event(.start, "応対中"))
        let start = try #require(http.sent.last)
        #expect(start.url == "https://api.sandbox.push.apple.com/3/device/abcd01")
        #expect(start.headers["apns-topic"] == "id.genkan.app.push-type.liveactivity")
        #expect(start.headers["apns-priority"] == "10")
        #expect(start.headers["apns-expiration"] != nil)
        #expect(start.aps["event"] as? String == "start")
        #expect(start.aps["input-push-channel"] as? String == "ch1==")
        #expect(start.aps["attributes-type"] as? String == "VisitAttributes")
        // A push-to-start always carries an alert, even when the reducer did not ask for one.
        #expect((start.aps["alert"] as? [String: Any])?["title"] as? String == "配達員・ヤマト")

        await push.handle(event(.update, "置き配をお願いしています", at: 2))
        await push.handle(event(.end, "置き配で対応済み", at: 9))
        let broadcasts = http.sent.filter { $0.url.contains("/4/broadcasts/apps/id.genkan.app") }
        #expect(broadcasts.count == 2)
        #expect(broadcasts.allSatisfy { $0.headers["apns-channel-id"] == "ch1==" && $0.headers["apns-push-type"] == "liveactivity" })
        #expect(broadcasts.first?.headers["apns-priority"] == "5")
        #expect(broadcasts.last?.aps["event"] as? String == "end")
        #expect(((broadcasts.last?.aps["content-state"] as? [String: Any])?["line"] as? String) == "置き配で対応済み")
        // The next visit within the cooldown takes the other pooled channel.
        var next = event(.start, "応対中", at: 60)
        next.visitId = "v2"
        await push.handle(next)
        #expect(http.sent.last?.aps["input-push-channel"] as? String == "ch2==")
    }

    @Test func withoutChannelsUpdatesWaitForTheActivityToken() async throws {
        let http = FakeAPNs()
        http.failChannels = true
        let push = try notifier(http)
        await push.register(deviceId: "iphone-1", PushRegistration(kind: .liveActivityStart, token: "aa11"))
        await push.handle(event(.start, "応対中"))
        #expect(http.sent.last?.aps["input-push-token"] as? Int == 1)
        await push.handle(event(.update, "ご用件を伺っています", at: 2))
        #expect(!http.sent.contains { $0.url.contains("/3/device/bb22") })

        // The token arrives ~10 s later (research H2): it is caught up with the latest state at once.
        await push.register(deviceId: "iphone-1", PushRegistration(kind: .liveActivity, token: "bb22", visitId: "v1"))
        let catchUp = try #require(http.sent.last)
        #expect(catchUp.url.hasSuffix("/3/device/bb22"))
        #expect(catchUp.aps["event"] as? String == "update")
        await push.handle(event(.end, "対応済み", at: 9))
        #expect(http.sent.last?.url.hasSuffix("/3/device/bb22") == true)
        #expect(http.sent.last?.aps["event"] as? String == "end")
    }

    @Test func aPhoneWithoutLiveActivitiesStillGetsATimeSensitiveRing() async throws {
        let http = FakeAPNs()
        let push = try notifier(http, channels: false)
        await push.register(deviceId: "iphone-1", PushRegistration(kind: .device, token: "cc33"))
        await push.handle(event(.start, "応対中"))
        let ring = try #require(http.sent.last)
        #expect(ring.headers["apns-push-type"] == "alert")
        #expect(ring.headers["apns-topic"] == "id.genkan.app")
        #expect(ring.aps["interruption-level"] as? String == "time-sensitive")
        #expect(ring.aps["mutable-content"] as? Int == 1)
        #expect(ring.json["visitId"] as? String == "v1")
        #expect(ring.json["kind"] as? String == "ring")
    }

    @Test func deadTokensAreDroppedAndTheRingFallsBackToAnAlert() async throws {
        let http = FakeAPNs()
        http.answer = { r in
            r.url!.absoluteString.hasSuffix("/3/device/dead") ? APNsResponse(status: 410, body: Data(#"{"reason":"Unregistered"}"#.utf8)) : nil
        }
        let push = try notifier(http, channels: false)
        await push.register(deviceId: "iphone-1", PushRegistration(kind: .liveActivityStart, token: "dead"))
        await push.register(deviceId: "iphone-1", PushRegistration(kind: .device, token: "ee55"))
        await push.handle(event(.start, "応対中"))
        #expect(http.sent.last?.url.hasSuffix("/3/device/ee55") == true)
        #expect(await push.startsByPush(deviceId: "iphone-1") == false)
    }

    @Test func tokensAndChannelsSurviveARestartAndMoveWithTheirPhone() async throws {
        let http = FakeAPNs()
        let push = try notifier(http)
        await push.register(deviceId: "iphone-1", PushRegistration(kind: .liveActivityStart, token: "ff66"))
        await push.prepare()
        // The same phone pairs again under a new device id: its token leaves the old entry.
        await push.register(deviceId: "iphone-2", PushRegistration(kind: .liveActivityStart, token: "ff66"))
        let again = try notifier(http)
        #expect(await again.startsByPush(deviceId: "iphone-2"))
        #expect(await again.startsByPush(deviceId: "iphone-1") == false)
        #expect(await again.channelIds == ["ch1==", "ch2=="])
        await again.prepare()
        #expect(http.sent.filter { $0.url.hasSuffix("/channels") }.count == 2)
    }

    @Test func nothingButHeadlinesLeavesTheHouse() throws {
        let body = try AlertPayload.body(title: "お出かけ中の来客", body: "3件", kind: "summary", visitId: nil, timeSensitive: false)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(json.keys) == ["aps", "kind"])
        #expect((json["aps"] as? [String: Any])?["interruption-level"] == nil)
    }
}
