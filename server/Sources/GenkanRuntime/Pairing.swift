import CryptoKit
import Foundation

/// Device pairing (owner decision 2026-11-10): an app can do nothing until it presents the household's
/// pairing password once. It then gets its own random bearer token. The password lives in
/// `var/secrets/pairing`; tokens are stored only as SHA-256 hashes in `var/secrets/devices.json`.
public final class PairingStore: @unchecked Sendable {
    public struct Device: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        public var pairedAt: Date
    }

    public enum Result: Sendable, Equatable {
        case paired(token: String, deviceId: String)
        case wrongPassword
        case locked(retryAfter: Int)
        case notConfigured
    }

    /// Five wrong passwords within ten minutes lock pairing until the oldest of them ages out.
    static let maxFailures = 5
    static let failureWindow: TimeInterval = 600

    private let lock = NSLock()
    private let devicesFile: URL
    private let passwordFile: URL
    private let staticTokens: [String: String]
    private var devices: [String: Device]
    private var failures: [Date] = []

    public init(secretsDir: URL, staticTokens: [String: String] = [:]) {
        devicesFile = secretsDir.appending(path: "devices.json")
        passwordFile = secretsDir.appending(path: "pairing")
        self.staticTokens = staticTokens
        devices = (try? JSONDecoder().decode([String: Device].self, from: Data(contentsOf: devicesFile))) ?? [:]
    }

    /// True when anything can authenticate: config tokens, paired devices or a pairing password.
    public var configured: Bool {
        lock.withLock { !staticTokens.isEmpty || !devices.isEmpty } || password != nil
    }

    /// The device id a bearer token belongs to, or nil.
    public func device(token: String) -> String? {
        if let d = staticTokens[token] { return d }
        let h = Self.hash(token)
        return lock.withLock { devices[h]?.id }
    }

    public func pair(password attempt: String, name: String, kind: String, now: Date = Date()) -> Result {
        guard let password else { return .notConfigured }
        return lock.withLock {
            failures.removeAll { now.timeIntervalSince($0) > Self.failureWindow }
            if failures.count >= Self.maxFailures, let oldest = failures.first {
                return .locked(retryAfter: max(1, Int((Self.failureWindow - now.timeIntervalSince(oldest)).rounded(.up))))
            }
            guard Self.equal(Self.hash(attempt), Self.hash(password)) else {
                failures.append(now)
                return .wrongPassword
            }
            failures.removeAll()
            let token = Self.randomToken()
            let safeKind = kind.filter { $0.isLetter || $0.isNumber }.prefix(12)
            let id = "\(safeKind.isEmpty ? "device" : String(safeKind))-\(token.prefix(6))"
            devices[Self.hash(token)] = Device(id: id, name: String(name.prefix(64)), pairedAt: now)
            save()
            return .paired(token: token, deviceId: id)
        }
    }

    /// Forget one device (the app's 「接続を解除」).
    public func unpair(token: String) {
        lock.withLock {
            devices[Self.hash(token)] = nil
            save()
        }
    }

    public var pairedDevices: [Device] { lock.withLock { Array(devices.values).sorted { $0.pairedAt < $1.pairedAt } } }

    private var password: String? {
        guard let s = try? String(contentsOf: passwordFile, encoding: .utf8) else { return nil }
        let p = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? nil : p
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(devices) else { return }
        try? data.write(to: devicesFile, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: devicesFile.path)
    }

    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time comparison of two equal-length hex digests.
    static func equal(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func randomToken() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &g)) }.joined()
    }
}
