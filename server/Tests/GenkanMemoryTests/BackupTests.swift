import Foundation
import Testing
@testable import GenkanCore
@testable import GenkanMemory
import GenkanWire

@Suite struct BackupTests {
    @Test func copyIsReadableWhileTheStoreIsOpenAndOldCopiesArePruned() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "genkan-backup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let src = root.appending(path: "genkan.sqlite")
        let st = try Store(path: src.path)
        var v = VisitSnapshot(id: "v1", pressedAt: Date())
        v.role = .courier
        try await st.upsert(v, simulated: true, ownerAway: nil)

        let dir = root.appending(path: "backup")
        for day in 1...9 {
            try DatabaseBackup.snapshot(src, into: dir, stamp: String(format: "202611%02d", day), keep: 7)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(files.count == 7)
        #expect(files.first == "genkan-20261103.sqlite")
        let copy = try Store(path: dir.appending(path: "genkan-20261109.sqlite").path)
        #expect(try await copy.visit("v1", withUtterances: false)?.role == .courier)
        #expect(DatabaseBackup.newest(in: dir) != nil)
    }
}
