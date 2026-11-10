// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [.treatAllWarnings(as: .error)]

let package = Package(
    name: "GenkanShared",
    platforms: [.macOS("26.0"), .iOS("27.0"), .watchOS("27.0")],
    products: [
        .library(name: "GenkanWire", targets: ["GenkanWire"]),
        .library(name: "GenkanClient", targets: ["GenkanClient"]),
    ],
    targets: [
        .target(name: "GenkanWire", swiftSettings: strict),
        .target(name: "GenkanClient", dependencies: ["GenkanWire"], swiftSettings: strict),
        .testTarget(name: "GenkanWireTests", dependencies: ["GenkanWire", "GenkanClient"], swiftSettings: strict),
    ]
)
