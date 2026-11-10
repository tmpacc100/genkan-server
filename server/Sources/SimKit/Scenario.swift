import Foundation

/// A simulated visit: a plate, a cast and a script of timed shots, device edges and reactive lines
/// (design §4.3). Scenarios live in `sim/scenarios/*.json`.
public struct Scenario: Codable, Sendable {
    public var id: String
    public var title: String
    public var plate: String
    public var cast: [String: CastMember]
    public var steps: [Step]

    public struct CastMember: Codable, Sendable {
        public var voice: String
        public var pitch: Float?
        public var rate: Float?
        /// Still names keyed by pose, e.g. approach/door/leave.
        public var stills: [String: String]
    }

    /// One step of the visitor script. Exactly one action field is set.
    public struct Step: Codable, Sendable {
        /// Pause for this many seconds.
        public var wait: Double?
        /// Show a still ("plate", "parcel" or "member.pose"), crossfading for `fade` seconds.
        public var shot: String?
        public var fade: Double?
        /// Device person edge.
        public var person: Bool?
        /// Press the doorbell button.
        public var press: Bool?
        /// Wait until the door speaker has been silent this long (ms), at most `timeout` seconds.
        public var waitSilence: Int?
        public var timeout: Double?
        /// Say a line in a cast member's voice.
        public var say: String?
        public var by: String?
        /// Branch on what the visitor hears next (butler or owner), first match wins.
        public var listen: [Branch]?
        public var otherwise: [Step]?
        public var within: Double?
        /// End the scenario.
        public var end: Bool?
    }

    public struct Branch: Codable, Sendable {
        /// Any of these words heard from the door speaker.
        public var heard: [String]
        /// Restrict to a speaker: "butler" or "owner".
        public var from: String?
        public var then: [Step]
    }

    public static func load(_ url: URL) throws -> Scenario {
        try JSONDecoder().decode(Scenario.self, from: Data(contentsOf: url))
    }
}

/// Fault and timing knobs reproducing research §14.K quirks.
public struct SimFaults: Codable, Sendable, Equatable {
    public var playoutMs: Int = 1000
    public var talkConfigMs: Int = 120
    public var resetCostMs: Int = 150
    public var ackMedianMs: Int = 99
    public var echo: Bool = true
    public var echoGainDb: Double = -12
    public var talkBusy: Bool = false
    public var stuckTalk: Bool = false
    public var pushDelayMs: Int = 150
    public var micPipelineMs: Int = 400

    public init() {}
}
