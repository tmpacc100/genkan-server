import Foundation
import Testing
@testable import GenkanWire

/// Contracts added with faces, the away digest and rule edits.
@Suite struct NewWireTests {
    @Test func summaryEventRoundTrips() throws {
        let d = AwaySummaryDTO(day: "2026-11-09", from: Date(timeIntervalSince1970: 1_794_190_000), to: Date(timeIntervalSince1970: 1_794_200_000),
                               text: "お出かけ中の来客は1件でした。", visitIds: ["v1"], actions: ["14:12 伝言があります"], source: "template")
        let data = try WireJSON.encoder().encode(LinkEvent.summary(d))
        #expect(String(decoding: data, as: UTF8.self).contains("\"type\":\"summary\""))
        #expect(try WireJSON.decoder().decode(LinkEvent.self, from: data) == .summary(d))
    }

    @Test func visitDTOFromAnOlderServerStillDecodes() throws {
        // Fields added later (parcelLeft, message, identityLabel) are optional on the wire.
        let json = #"{"id":"v1","role":"courier","headline":"配達員・ヤマト","line":"置き配で対応済み","phase":"done","ownerJoined":false,"simulated":true,"degraded":[]}"#
        let v = try WireJSON.decoder().decode(VisitDTO.self, from: Data(json.utf8))
        #expect(v.parcelLeft == nil && v.message == nil && v.identityLabel == nil)
    }

    @Test func rulesAndPeopleRoundTrip() throws {
        let r = RulesDTO(okihaiPlace: "宅配ボックス", exclusionWaitSeconds: 20, refuseSales: true, allowFlyers: true, circularPlace: "ドアの横",
                         nightStartHour: 22, nightEndHour: 6, recordNoPress: true, version: 3, fixed: ["x"], preview: ["y"])
        #expect(try WireJSON.decoder().decode(RulesDTO.self, from: WireJSON.encoder().encode(r)) == r)
        let p = PersonDTO(id: "courier-1", kind: "courier", displayName: "ヤマトの配達員A", company: "ヤマト", visits: 2,
                          lastSeen: Date(timeIntervalSince1970: 1_794_190_000), expiresAt: nil, samples: 3)
        #expect(try WireJSON.decoder().decode(PersonDTO.self, from: WireJSON.encoder().encode(p)) == p)
    }

    @Test func noMessageOutcomeHasItsOwnPhrase() {
        #expect(VisitOutcome.noMessage.phrase == "伝言なしで帰られました")
        #expect(Set(VisitOutcome.allCases.map(\.phrase)).count == VisitOutcome.allCases.count)
    }
}
