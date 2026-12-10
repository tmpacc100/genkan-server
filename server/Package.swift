// swift-tools-version: 6.2
import PackageDescription

// Warnings are errors in our own targets (design §1.5); dependencies are unaffected.
let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]
let wire: Target.Dependency = .product(name: "GenkanWire", package: "GenkanShared")

let package = Package(
    name: "GenkanServer",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "genkand", targets: ["genkand"]),
        .executable(name: "genkanctl", targets: ["genkanctl"]),
        .executable(name: "d340sim", targets: ["d340sim"]),
    ],
    dependencies: [
        .package(path: "../Packages/GenkanShared"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.20.0"),
        // Optional traces of the visit pipeline (config `otlpEndpoint`); OTLP/HTTP only, no gRPC stack.
        .package(url: "https://github.com/apple/swift-distributed-tracing.git", from: "1.1.0"),
        .package(url: "https://github.com/swift-otel/swift-otel.git", from: "1.6.1", traits: ["OTLPHTTP"]),
    ],
    targets: [
        // Pure logic: the visit reducer, house rules, templates, classifier. Foundation + NaturalLanguage only.
        .target(name: "GenkanCore", dependencies: [wire], swiftSettings: strict),
        // Claude (text only), validator, name redaction and the egress gate. Must never import media frameworks.
        .target(name: "GenkanBrain", dependencies: ["GenkanCore", wire], swiftSettings: strict),
        // The device seam: BCP framing, provider client, go2rtc config.
        .target(name: "GenkanDevice", dependencies: ["GenkanCore", wire], swiftSettings: strict),
        // Media input from go2rtc, audio utilities.
        .target(name: "GenkanMedia", dependencies: ["GenkanCore"], swiftSettings: strict),
        // Speech in/out: DictationTranscriber, VAD, echo gate, Kyoko TTS, phrase cache.
        .target(name: "GenkanSpeech", dependencies: ["GenkanCore", "GenkanMedia"], swiftSettings: strict),
        // Faces, parcels, OCR (local only).
        .target(name: "GenkanPerception", dependencies: ["GenkanCore", wire], swiftSettings: strict),
        // SQLite store, event log, Japanese full-text search, summaries.
        .target(name: "GenkanMemory", dependencies: ["GenkanCore", wire], swiftSettings: strict),
        // Live Activity transports and APNs.
        .target(name: "GenkanNotify", dependencies: ["GenkanCore", wire], swiftSettings: strict),
        // The runtime that wires everything together, plus the owner API.
        .target(name: "GenkanRuntime", dependencies: [
            "GenkanCore", "GenkanBrain", "GenkanDevice", "GenkanMedia", "GenkanSpeech", "GenkanPerception",
            "GenkanMemory", "GenkanNotify", wire,
            .product(name: "Hummingbird", package: "hummingbird"),
            .product(name: "AsyncHTTPClient", package: "async-http-client"),
            .product(name: "Tracing", package: "swift-distributed-tracing"),
        ], swiftSettings: strict),
        .executableTarget(name: "genkand", dependencies: ["GenkanRuntime",
                                                         .product(name: "OTel", package: "swift-otel"),
                                                         .product(name: "Tracing", package: "swift-distributed-tracing")],
                          swiftSettings: strict),
        .executableTarget(name: "genkanctl", dependencies: ["GenkanRuntime", "GenkanBrain", "GenkanNotify", "GenkanMemory", "GenkanCore", wire], swiftSettings: strict),
        // The simulated D340: scene renderer, audio mixer, ffmpeg publisher, BCP provider, visitor actors.
        .target(name: "SimKit", dependencies: ["GenkanCore", "GenkanDevice", "GenkanMedia", "GenkanSpeech",
                                               .product(name: "Hummingbird", package: "hummingbird")], swiftSettings: strict),
        .executableTarget(name: "d340sim", dependencies: ["SimKit"], swiftSettings: strict),
        .testTarget(name: "GenkanCoreTests", dependencies: ["GenkanCore", wire], swiftSettings: strict),
        .testTarget(name: "GenkanBrainTests", dependencies: ["GenkanBrain", "GenkanCore", wire], swiftSettings: strict),
        .testTarget(name: "GenkanDeviceTests", dependencies: ["GenkanDevice", "GenkanCore", "SimKit"], swiftSettings: strict),
        .testTarget(name: "GenkanMemoryTests", dependencies: ["GenkanMemory", "GenkanCore", wire], swiftSettings: strict),
        .testTarget(name: "GenkanNotifyTests", dependencies: ["GenkanNotify", wire], swiftSettings: strict),
        .testTarget(name: "GenkanPerceptionTests", dependencies: ["GenkanPerception", "GenkanCore", wire], exclude: ["frames"], swiftSettings: strict),
        .testTarget(name: "GenkanRuntimeTests", dependencies: ["GenkanRuntime", "GenkanSpeech", "SimKit", wire], swiftSettings: strict),
    ]
)
