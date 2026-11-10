import Foundation
import Hummingbird

/// Loopback control API of the simulator (design §4.3): ring scenarios, read the speaker log and the
/// audible progress of the current sentence, change faults.
public enum SimControl {
    struct Ring: Codable { var scenario: String }

    struct Current: Codable {
        var scenario: String?
        var step: Int
        var sentenceId: String?
        var sentence: String?
        var fraction: Double?
        var speakerBusyFor: Double
        var scenarios: [String]
        var shot: String
    }

    struct SpeakerLog: Codable {
        var sentences: [SentenceEntry]
        var log: [String]
    }

    struct SentenceEntry: Codable {
        var sentenceId: String
        var lane: String
        var text: String
        var heardChars: Int?
        var cut: Bool
        var audibleStart: Double?
        var audibleEnd: Double?
    }

    public static func makeApp(sim: SimDoorbell, host: String, port: Int) -> some ApplicationProtocol {
        let router = Router()
        router.post("/sim/ring") { request, context -> Response in
            let body = try await request.decode(as: Ring.self, context: context)
            do {
                try sim.ring(body.scenario)
                return json(["ok": "ringing \(body.scenario)"])
            } catch {
                return json(["error": "unknown scenario \(body.scenario)"], status: .notFound)
            }
        }
        router.get("/sim/visit/current") { _, _ -> Response in
            let cur = sim.engine.currentSentence()
            return json(Current(scenario: sim.scenarioId, step: sim.stepIndex, sentenceId: cur?.id, sentence: cur?.text,
                                fraction: cur?.fraction, speakerBusyFor: sim.engine.speakerBusyFor,
                                scenarios: sim.availableScenarios(), shot: sim.engine.renderer.currentShot))
        }
        router.get("/sim/speaker") { _, _ -> Response in
            let entries = sim.engine.sentenceLog().map { s -> SentenceEntry in
                let w = sim.engine.audibleWindow(s)
                return SentenceEntry(sentenceId: s.sentenceId, lane: s.lane, text: s.text, heardChars: s.heardChars, cut: s.cut,
                                     audibleStart: w?.0, audibleEnd: w?.1)
            }
            return json(SpeakerLog(sentences: entries, log: sim.log))
        }
        // Diagnostics: play the ding now (measures the door-audio path latency).
        router.post("/sim/ding") { _, _ -> Response in
            sim.engine.ding()
            return json(["at": "\(Date().timeIntervalSince1970)"])
        }
        router.put("/sim/faults") { request, context -> Response in
            sim.engine.faults = try await request.decode(as: SimFaults.self, context: context)
            return json(["ok": "faults updated"])
        }
        return Application(router: router, configuration: .init(address: .hostname(host, port: port), serverName: "d340sim"))
    }

    static func json<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) -> Response {
        let data = (try? JSONEncoder().encode(value)) ?? Data()
        return Response(status: status, headers: [.contentType: "application/json"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}
