import CryptoKit
import Foundation
import GenkanWire
import Testing
@testable import GenkanNotify

@Suite struct APNsTests {
    @Test func providerTokenIsAValidES256JWT() throws {
        let key = P256.Signing.PrivateKey()
        let signer = try APNsTokenSigner(pem: key.pemRepresentation, keyId: "ABC123DEFG", teamId: "TEAM123456")
        let now = Date(timeIntervalSince1970: 1_794_200_000)
        let t = try signer.token(now: now)
        let parts = t.split(separator: ".").map(String.init)
        #expect(parts.count == 3)
        func unb64(_ s: String) -> Data {
            var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b.count % 4 != 0 { b += "=" }
            return Data(base64Encoded: b)!
        }
        #expect(String(decoding: unb64(parts[0]), as: UTF8.self) == #"{"alg":"ES256","kid":"ABC123DEFG"}"#)
        #expect(String(decoding: unb64(parts[1]), as: UTF8.self) == #"{"iss":"TEAM123456","iat":1794200000}"#)
        let sig = try P256.Signing.ECDSASignature(rawRepresentation: unb64(parts[2]))
        #expect(key.publicKey.isValidSignature(sig, for: Data("\(parts[0]).\(parts[1])".utf8)))
        // Reused within 50 minutes.
        #expect(try signer.token(now: now.addingTimeInterval(600)) == t)
    }

    @Test func liveActivityPayloadIsSmallAndDecodableByActivityKit() throws {
        let state = VisitContentState(seq: 4, phase: .done, headline: "配達員・ヤマト", line: "置き配で対応済み",
                                      roleSymbol: VisitorRole.courier.symbol, activity: .idle, canTakeOver: false,
                                      endedAt: Date(timeIntervalSince1970: 1_794_200_000), outcome: .okihai)
        let e = LAEvent(kind: .end, visitId: "v1", startedAt: Date(timeIntervalSince1970: 1_794_199_900), state: state,
                        alertTitle: nil, alertBody: nil, staleDate: Date(timeIntervalSince1970: 1_794_200_120),
                        dismissalDate: Date(timeIntervalSince1970: 1_794_201_000), timestamp: Date(timeIntervalSince1970: 1_794_200_000))
        let body = try LiveActivityPayload.body(e)
        #expect(body.count < 1024)
        let aps = try #require((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["aps"] as? [String: Any])
        #expect(aps["event"] as? String == "end")
        let cs = try JSONSerialization.data(withJSONObject: aps["content-state"]!)
        #expect(try JSONDecoder().decode(VisitContentState.self, from: cs) == state)
        #expect(LiveActivityPayload.priority(e) == 10)
        var update = e
        update.kind = .update
        update.dismissalDate = nil
        #expect(LiveActivityPayload.priority(update) == 5)
    }
}
