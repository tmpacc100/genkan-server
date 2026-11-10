import Foundation
import Testing
@testable import GenkanRuntime

@Suite struct PairingTests {
    func store(password: String?) throws -> (PairingStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "pairing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let password { try password.write(to: dir.appending(path: "pairing"), atomically: true, encoding: .utf8) }
        return (PairingStore(secretsDir: dir), dir)
    }

    @Test func rightPasswordGivesATokenThatAuthenticatesAndSurvivesARestart() throws {
        let (s, dir) = try store(password: "abcd-efgh\n")
        guard case .paired(let token, let id) = s.pair(password: "abcd-efgh", name: "iPhone", kind: "iphone") else {
            Issue.record("not paired"); return
        }
        #expect(s.device(token: token) == id)
        #expect(PairingStore(secretsDir: dir).device(token: token) == id)
        let stored = try String(contentsOf: dir.appending(path: "devices.json"), encoding: .utf8)
        #expect(!stored.contains(token))
    }

    @Test func wrongPasswordsLockPairingForAWhile() throws {
        let (s, _) = try store(password: "secret")
        let t0 = Date()
        for i in 0..<5 { #expect(s.pair(password: "nope", name: "x", kind: "iphone", now: t0 + Double(i)) == .wrongPassword) }
        guard case .locked = s.pair(password: "secret", name: "x", kind: "iphone", now: t0 + 10) else {
            Issue.record("not locked"); return
        }
        guard case .paired = s.pair(password: "secret", name: "x", kind: "iphone", now: t0 + 700) else {
            Issue.record("still locked"); return
        }
    }

    @Test func unpairForgetsTheTokenAndNoPasswordMeansNotConfigured() throws {
        let (s, _) = try store(password: "secret")
        guard case .paired(let token, _) = s.pair(password: "secret", name: "x", kind: "iphone") else { return }
        s.unpair(token: token)
        #expect(s.device(token: token) == nil)
        let (empty, _) = try store(password: nil)
        #expect(empty.pair(password: "", name: "x", kind: "iphone") == .notConfigured)
        #expect(!empty.configured)
    }
}
