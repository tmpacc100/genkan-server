import CoreGraphics
import Foundation
import GenkanCore
import GenkanWire
import Testing
@testable import GenkanPerception

/// Perception regression on the sim stills (design §0.8.7): same-person pairs clear the bars, impostors
/// stay under them, and a parcel left on the porch is seen.
@Suite(.serialized) struct PerceptionTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let stills = root.appending(path: "sim/stills")
    static let engine: FaceEngine? = try? FaceEngine(package: root.appending(path: "models/SFace_fp16.mlpackage"),
                                                       cacheDir: FileManager.default.temporaryDirectory.appending(path: "genkan-test-models"))

    func still(_ name: String) -> CGImage { FaceEngine.load(Self.stills.appending(path: "\(name).jpg"))! }

    func embed(_ name: String) async throws -> [Float] {
        let e = try #require(Self.engine)
        let s = try #require(await e.observe(still(name)), "no face in \(name)")
        return s.embedding
    }

    @Test func samePeopleMatchAndStrangersDoNot() async throws {
        let names = ["courier_yamato_door", "courier_yamato_door_evening", "family_son_door", "family_son_portrait",
                     "family_mother_door", "family_mother_portrait", "stranger_door_day", "stranger_door_evening",
                     "courier_sagawa_door", "sales_door", "neighbor_door", "courier_post_door", "police_door", "tourist_door"]
        var e: [String: [Float]] = [:]
        for n in names { e[n] = try await embed(n) }
        let same: [(String, String, Double)] = [("courier_yamato_door", "courier_yamato_door_evening", 0.45),
                                                ("stranger_door_day", "stranger_door_evening", 0.40),
                                                ("family_son_door", "family_son_portrait", 0.45)]
        for (a, b, bar) in same {
            let c = cosine(e[a]!, e[b]!)
            print(String(format: "same %@ ~ %@ = %.3f", a, b, c))
            #expect(c >= bar, "\(a) ~ \(b) = \(c)")
        }
        var worst = -1.0
        let pairs = Set(same.flatMap { [[$0.0, $0.1], [$0.1, $0.0]] }.map { $0.joined(separator: "|") })
            .union(["family_mother_door|family_mother_portrait", "family_mother_portrait|family_mother_door"])
        for (i, a) in names.enumerated() {
            for b in names[(i + 1)...] where !pairs.contains("\(a)|\(b)") {
                worst = max(worst, cosine(e[a]!, e[b]!))
            }
        }
        print(String(format: "impostor max %.3f", worst))
        #expect(worst < PerceptionConfig().returning)
    }

    @Test func galleryLearnsCouriersAndReturningStrangers() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "genkan-gallery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let g = try FaceGallery(path: dir.appending(path: "faces.sqlite").path, config: PerceptionConfig())
        let e = try #require(Self.engine)
        func sightings(_ n: String) async -> [FaceSighting] {
            guard let s = await e.observe(still(n)) else { return [] }
            return [s, s]
        }
        let mother = await sightings("family_mother_portrait")
        await g.enrollHousehold(id: "mother", displayName: "母", sightings: mother, now: Date())
        let day1 = Date(timeIntervalSince1970: 1_793_000_000)
        // First courier visit: unknown face → 「ヤマトの配達員A」.
        let y1 = await sightings("courier_yamato_door_evening")
        let f1 = await g.match(y1.map(\.embedding))
        #expect(f1.decision == .new)
        let created = await g.conclude(visitId: "v1", fact: f1, sightings: y1, role: .courier, company: "ヤマト", at: day1)
        #expect(created?.displayName == "ヤマトの配達員A")
        // Next day: the same courier in daylight is known.
        let y2 = await sightings("courier_yamato_door")
        let f2 = await g.match(y2.map(\.embedding))
        #expect(f2.decision == .known && f2.identityId == created?.id)
        #expect(IdentityText.label(for: f2) == "ヤマトの配達員A（2回目）")
        // A stranger by day, then again in the evening.
        let s1 = await sightings("stranger_door_day")
        let fs1 = await g.match(s1.map(\.embedding))
        #expect(fs1.decision == .new)
        let stranger = await g.conclude(visitId: "v2", fact: fs1, sightings: s1, role: .unknown, company: nil, at: day1.addingTimeInterval(3600))
        let s2 = await sightings("stranger_door_evening")
        let fs2 = await g.match(s2.map(\.embedding))
        #expect(fs2.decision == .known && fs2.identityId == stranger?.id)
        #expect(IdentityText.label(for: fs2)?.hasPrefix("以前にも来た方（") == true)
        // Someone else entirely is not mistaken for any of them.
        let other = await sightings("sales_door")
        #expect(await g.match(other.map(\.embedding)).decision == .new)
        // Forget removes the identity.
        await g.forget(stranger!.id)
        #expect(await g.match(s2.map(\.embedding)).identityId == nil)
    }

    @Test func parcelOnThePorchIsSeen() async throws {
        let d = ParcelDetector()
        let empty = still("plate_day"), parcel = still("parcel_porch_day")
        let v = await d.check(reference: empty, now: parcel)
        print("parcel verdict", v, await ParcelDetector.labels(parcel, roi: d.roi))
        #expect(v.left)
        let none = await d.check(reference: empty, now: empty)
        #expect(!none.left)
    }
}

extension PerceptionTests {
    /// The same check on frames as the sim publishes them (896×672 JPEG through go2rtc, noise and OSD).
    @Test func parcelOnSimFramesIsSeen() async throws {
        let dir = Self.root.appending(path: "server/Tests/GenkanPerceptionTests/frames")
        let empty = try #require(FaceEngine.load(dir.appending(path: "porch_empty.jpg")))
        let parcel = try #require(FaceEngine.load(dir.appending(path: "porch_parcel.jpg")))
        let d = ParcelDetector()
        let v = await d.check(reference: empty, now: parcel, courier: true)
        print("sim-frame parcel verdict", v, ParcelDetector.changedRegion(empty, parcel, roi: d.roi) as Any)
        #expect(v.left)
        // The same empty porch twice is nothing, courier or not.
        #expect(await d.check(reference: empty, now: empty, courier: true).left == false)
    }
}

extension PerceptionTests {
    /// Faces on frames as the sim publishes them (896×672, noise, evening light): the evening stranger is
    /// matched to the same person seen by day.
    @Test func strangerOnSimFramesMatchesAcrossDayAndEvening() async throws {
        let e = try #require(Self.engine)
        let dir = Self.root.appending(path: "server/Tests/GenkanPerceptionTests/frames")
        let day = try #require(FaceEngine.load(dir.appending(path: "stranger_day.jpg")))
        let eve = try #require(FaceEngine.load(dir.appending(path: "stranger_evening.jpg")))
        let a = await e.observe(day, minFaceWidth: 16), b = await e.observe(eve, minFaceWidth: 16)
        print("sim-frame faces: day width \(a?.faceWidth ?? -1), evening width \(b?.faceWidth ?? -1)")
        let x = try #require(a), y = try #require(b)
        let c = cosine(x.embedding, y.embedding)
        print(String(format: "sim-frame stranger day ~ evening = %.3f", c))
        #expect(c > 0.35)
    }
}
