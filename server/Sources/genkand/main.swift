import Foundation
import GenkanRuntime
import Hummingbird
import OTel
import Tracing

// genkand: the Genkan home server (design §3.2). Usage:
//   genkand --config config/genkan.sim.json [--root <repo>] [--var <dir>] [--port <n>] [--brain claude|mock|off] [--speech dictation|oracle]
let args = CommandLine.arguments
func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

var config: GenkanConfig
do {
    config = try GenkanConfig.load(path: value("--config"))
} catch {
    FileHandle.standardError.write(Data("genkand: cannot read config: \(error)\n".utf8))
    exit(2)
}
if let root = value("--root") { config.root = root }
if let v = value("--var") { config.varDir = v }
if let p = value("--port").flatMap(Int.init) { config.apiPort = p }
if let b = value("--brain") { config.brain = b }
if let s = value("--speech") { config.speech = s }
if let s = value("--sim-control") { config.simControl = s }
if let p = value("--go2rtc-api").flatMap(Int.init) { config.go2rtcAPIPort = p }
if let p = value("--go2rtc-rtsp").flatMap(Int.init) { config.go2rtcRTSPPort = p }
if let b = value("--bcp") { config.bcpSocket = b }
if let t = value("--token") { config.tokens[t] = "owner" }

// Traces (config `otlpEndpoint`, off when empty): bootstrapped before the Butler so every span goes out.
if !config.otlpEndpoint.isEmpty {
    var otel = OTel.Configuration.default
    otel.serviceName = "genkand"
    otel.logs.enabled = false
    otel.metrics.enabled = false
    otel.traces.otlpExporter.endpoint = config.otlpEndpoint
    otel.traces.otlpExporter.protocol = .httpProtobuf
    do {
        let tracing = try OTel.makeTracingBackend(configuration: otel)
        InstrumentationSystem.bootstrap(tracing.factory)
        Task { try? await tracing.service.run() }
        FileHandle.standardError.write(Data("genkand: traces to \(config.otlpEndpoint)\n".utf8))
    } catch {
        FileHandle.standardError.write(Data("genkand: traces off: \(error)\n".utf8))
    }
}

let butler: Butler
do {
    butler = try Butler(config: config)
    try await butler.start()
} catch {
    FileHandle.standardError.write(Data("genkand: failed to start: \(error)\n".utf8))
    exit(1)
}
FileHandle.standardError.write(Data("genkand: listening on \(config.apiHost):\(config.apiPort) (profile \(config.profile), speech \(config.speech), brain \(config.brain))\n".utf8))
// Keep the advert alive for the life of the process.
let bonjour = config.bonjourName.isEmpty ? nil : BonjourAdvert(name: config.bonjourName, port: config.apiPort)
if !config.bonjourName.isEmpty && bonjour == nil { FileHandle.standardError.write(Data("genkand: Bonjour advert failed\n".utf8)) }
let app = OwnerAPI.makeApp(butler: butler, config: config)
try await app.runService()
