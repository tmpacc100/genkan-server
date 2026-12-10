import Foundation
import GenkanBrain
import GenkanCore

/// genkand configuration (design §3.6). Profiles differ only here: going live changes configuration,
/// not code paths. Loaded from `config/genkan.<profile>.json`, then overridden by flags.
public struct GenkanConfig: Codable, Sendable {
    public var profile: String = "sim"
    /// Repository root (stills, scenarios, config) and runtime directory (db, media, sockets, secrets).
    public var root: String = FileManager.default.currentDirectoryPath
    public var varDir: String = "var"
    public var apiHost: String = "127.0.0.1"
    public var apiPort: Int = 7443
    public var go2rtcBinary: String = "vendor/bin/go2rtc"
    /// Live on the home server: go2rtc runs as its own launchd daemon (local-network privacy does not apply
    /// to daemons, and it must reach the doorbell). genkand still writes its config and restarts it.
    public var go2rtcExternal: Bool = false
    public var go2rtcAPIPort: Int = 11984
    public var go2rtcRTSPPort: Int = 18554
    /// Live profile: an explicit FLV URL for the door stream; sim profile: empty (d340sim publishes).
    /// Usually left empty and built from `doorHost` instead, so the password never sits in a config file.
    public var doorFLV: String?
    /// Live profile: the doorbell's LAN address and login. The password is read from `var/secrets/door`.
    public var doorHost: String?
    public var doorUser: String = "admin"
    /// Reolink stream for the media pipeline and live view: `channel0_ext.bcs` (896×672) or `channel0_main.bcs`.
    public var doorStream: String = "channel0_ext.bcs"
    /// Bonjour name the apps find this server under on the home network (`_genkan._tcp`); empty: not advertised.
    public var bonjourName: String = ""
    public var bcpSocket: String = "var/run/bcp.sock"
    public var ffmpeg: String = "/opt/homebrew/bin/ffmpeg"
    /// `dictation` (DictationTranscriber on door audio) or `oracle` (simulator transcripts, CI).
    public var speech: String = "dictation"
    /// `claude`, `mock` or `off`.
    public var brain: String = "claude"
    public var brainConfig = BrainConfig()
    public var testHooks: Bool = true
    public var simControl: String = "http://127.0.0.1:18081"
    public var announce: Bool = false
    public var playoutSeconds: Double = 1.0
    public var rules = HouseRules.default
    /// Bearer tokens of paired owner devices: token → device id (`iphone-1`, `watch-1`).
    public var tokens: [String: String] = [:]
    /// Household members enrolled from portraits at startup (design §6.4; in the sim, the indoor portraits).
    public var household: [HouseholdMember] = []
    public var faceModel: String = "models/SFace_fp16.mlpackage"
    public var perceptionConfig: String = "config/perception.json"
    /// Turn faces and parcels off entirely (the butler still works on voice alone).
    public var perception: Bool = true
    /// OpenTelemetry traces of the visit pipeline (OTLP/HTTP), e.g. "http://127.0.0.1:4318" for a collector on
    /// this Mac. Empty: off. Spans carry stage names, timings, the visit ID and yes/no flags only: never what
    /// anyone said, names, companies or face labels.
    public var otlpEndpoint: String = ""
    /// Pyroscope push address for the doorbell sidecar's CPU profiles (install.sh passes it on). Empty: off.
    public var pyroscopeAddress: String = ""

    public init() {}

    /// Load a config file over the defaults: keys missing from the file keep their default values.
    public static func load(path: String?) throws -> GenkanConfig {
        guard let path else { return GenkanConfig() }
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(GenkanConfig())) as? [String: Any] ?? [:]
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any] ?? [:]
        let merged = defaults.merging(file) { _, new in new }
        return try JSONDecoder().decode(GenkanConfig.self, from: JSONSerialization.data(withJSONObject: merged))
    }

    public func url(_ relative: String) -> URL {
        relative.hasPrefix("/") ? URL(fileURLWithPath: relative) : URL(fileURLWithPath: root).appending(path: relative)
    }

    public var varURL: URL { url(varDir) }
    public var go2rtcUser: String { "genkan" }
    public var go2rtcPassword: String {
        let file = varURL.appending(path: "secrets/go2rtc")
        if let s = try? String(contentsOf: file, encoding: .utf8), !s.isEmpty { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        let secret = (0..<24).map { _ in "abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789".randomElement()! }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? String(secret).write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return String(secret)
    }

    /// The FLV URL go2rtc pulls: `doorFLV` if set, else built from `doorHost`, `doorUser` and `var/secrets/door`.
    public var resolvedDoorFLV: String? {
        if let f = doorFLV, !f.isEmpty { return f }
        guard let host = doorHost, !host.isEmpty,
              let raw = try? String(contentsOf: varURL.appending(path: "secrets/door"), encoding: .utf8) else { return nil }
        let password = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var q = CharacterSet.alphanumerics
        q.insert(charactersIn: "-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: q) ?? s }
        return "http://\(host)/flv?port=1935&app=bcs&stream=\(enc(doorStream))&user=\(enc(doorUser))&password=\(enc(password))"
    }

    /// RTSP restream URL for local readers (genkand's media pipeline) and the simulator's publisher.
    public var doorRTSP: String { "rtsp://\(go2rtcUser):\(go2rtcPassword)@127.0.0.1:\(go2rtcRTSPPort)/door_ext" }
}

public struct HouseholdMember: Codable, Sendable {
    public var id: String
    public var displayName: String
    public var portraits: [String]
}
