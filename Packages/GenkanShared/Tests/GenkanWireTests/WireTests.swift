import Foundation
import Testing
@testable import GenkanWire
@testable import GenkanClient

@Suite struct WireTests {
    @Test func contentStateRoundTripsThroughDefaultDecoder() throws {
        // The server must encode with a default JSONEncoder so ActivityKit can decode (research H3).
        let s = VisitContentState(seq: 3, phase: .done, headline: "配達員・ヤマト", line: "置き配で対応済み",
                                  roleSymbol: VisitorRole.courier.symbol, activity: .idle, canTakeOver: false,
                                  endedAt: Date(timeIntervalSince1970: 1_762_646_400), outcome: .okihai)
        let data = try JSONEncoder().encode(s)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("784339200"))          // seconds since 2001, not 1970
        #expect(data.count < 500)                     // research H4
        #expect(try JSONDecoder().decode(VisitContentState.self, from: data) == s)
        #expect(s.quietLine == "配達員・ヤマト — 置き配で対応済み")
    }

    @Test func linkEventsRoundTrip() throws {
        let u = UtteranceDTO(id: 7, visitId: "v1", speaker: .butler, text: "こんにちは。", at: Date(timeIntervalSince1970: 100), cutAtChar: 3)
        let events: [LinkEvent] = [.utterance(u), .floor(visitId: "v1", device: "watch-1"), .floor(visitId: "v1", device: nil)]
        for e in events {
            let data = try WireJSON.encoder().encode(e)
            #expect(try WireJSON.decoder().decode(LinkEvent.self, from: data) == e)
        }
    }

    @Test func sseParserYieldsEventsOnBlankLine() throws {
        var p = SSEParser()
        let data = try WireJSON.encoder().encode(LinkEvent.floor(visitId: "v9", device: "iphone-1"))
        #expect(p.feed(line: "event: floor") == nil)
        #expect(p.feed(line: "data: " + String(decoding: data, as: UTF8.self)) == nil)
        #expect(p.feed(line: "") == .floor(visitId: "v9", device: "iphone-1"))
    }

    @Test func quietLineCarriesTakeoverSuffix() {
        var v = VisitDTO(id: "v", pressedAt: nil, role: .courier, headline: "配達員・ヤマト", line: "置き配で対応済み",
                         phase: .done, outcome: .okihai, simulated: true)
        #expect(v.quietLine == "配達員・ヤマト — 置き配で対応済み")
        v.ownerJoined = true
        #expect(v.quietLine == "配達員・ヤマト — 置き配で対応済み（途中からあなた）")
    }
}
