import CoreGraphics
import Foundation
import GenkanCore
import GenkanPerception
import GenkanWire

/// Runs faces and parcels next to the visit (design §6): samples go2rtc frames while someone is at the
/// door, tells the reducer who it is (owner-facing text only), learns the face when the visit ends, and
/// looks for a parcel after the visitor walks away. Everything stays on this Mac.
actor PerceptionService {
    let engine: FaceEngine?
    let gallery: FaceGallery?
    let parcel = ParcelDetector()
    private let frame: @Sendable () async -> Data?
    private let feed: FrameFeed?
    private let config: PerceptionConfig
    private var reference: CGImage?
    private var referenceAt = Date.distantPast
    private var sessions: [VisitID: Session] = [:]
    private var idle = true

    final class Session: @unchecked Sendable {
        var sightings: [FaceSighting] = []
        var fact: IdentityFact?
        var task: Task<Void, Never>?
    }

    init(config: GenkanConfig, feed: FrameFeed? = nil, frame: @escaping @Sendable () async -> Data?) {
        self.frame = frame
        self.feed = feed
        let pc = PerceptionConfig.load(config.url(config.perceptionConfig))
        self.config = pc
        guard config.perception else {
            engine = nil
            gallery = nil
            return
        }
        engine = try? FaceEngine(package: config.url(config.faceModel), cacheDir: config.varURL.appending(path: "models"))
        gallery = try? FaceGallery(path: config.varURL.appending(path: "db/faces.sqlite").path, config: pc)
    }

    var available: Bool { engine != nil && gallery != nil }

    /// Enroll household portraits that are not in the gallery yet.
    func enrollHousehold(_ members: [HouseholdMember], root: (String) -> URL) async {
        guard let engine, let gallery else { return }
        for m in members {
            if await gallery.wasForgotten(m.id) { continue }   // the owner said 「この人を忘れる」
            if let existing = await gallery.identity(m.id), existing.displayName == m.displayName, await gallery.sampleCount(m.id) > 0 { continue }
            var sightings: [FaceSighting] = []
            for p in m.portraits {
                if let img = FaceEngine.load(root(p)), let s = await engine.observe(img) { sightings.append(s) }
            }
            if !sightings.isEmpty { await gallery.enrollHousehold(id: m.id, displayName: m.displayName, sightings: sightings, now: Date()) }
        }
    }

    // MARK: Parcel reference

    /// While nobody is at the door, refresh the empty-porch reference now and then.
    func setIdle(_ on: Bool) { idle = on }

    func refreshReference(force: Bool = false) async {
        guard idle || force, force || Date().timeIntervalSince(referenceAt) > 4 else { return }
        guard let data = await frame(), let img = FaceEngine.decode(data) else { return }
        reference = img
        referenceAt = Date()
    }

    /// A few seconds after the visitor left: is something new in the door area?
    func checkParcel(courier: Bool) async -> ParcelDetector.Verdict? {
        guard let reference, let data = await frame(), let first = FaceEngine.decode(data) else { return nil }
        let a = await parcel.check(reference: reference, now: first, courier: courier)
        guard a.left else { return a }
        // It must still be there a second later (not someone's shadow or a passing cat).
        try? await Task.sleep(for: .seconds(1))
        guard let data2 = await frame(), let second = FaceEngine.decode(data2) else { return a }
        let b = await parcel.check(reference: reference, now: second, courier: courier)
        return b.left ? a : b
    }

    // MARK: Faces

    /// Sample frames during the visit; report the identity once it is settled (or after the last frame).
    func startVisit(_ id: VisitID, report: @escaping @Sendable (IdentityFact) async -> Void) {
        guard let engine, let gallery, sessions[id] == nil else { return }
        let session = Session()
        sessions[id] = session
        let frame = self.frame, cfg = config, stream = feed?.frames(fps: cfg.feedFps, seconds: cfg.feedSeconds)
        session.task = Task {
            var reported = false
            var looked = 0
            /// One frame: keep the face if there is one, match, report once settled. True when done.
            func consider(_ img: CGImage) async -> Bool {
                looked += 1
                guard let s = await engine.observe(img) else { return false }
                session.sightings.append(s)
                if session.sightings.count > cfg.maxSightings {
                    session.sightings.sort { $0.faceWidth > $1.faceWidth }   // keep the widest faces
                    session.sightings.removeLast()
                }
                guard session.sightings.count >= cfg.minFrames else { return false }
                let fact = await gallery.match(session.sightings.map(\.embedding))
                session.fact = fact
                if !reported, fact.decision != .new {
                    reported = true
                    await report(fact)
                }
                return reported && session.sightings.count >= cfg.framesPerVisit
            }
            if let stream {
                for await img in stream {
                    if Task.isCancelled { break }
                    if await consider(img) { break }
                }
            } else {
                for i in 0..<cfg.framesPerVisit {
                    if Task.isCancelled { break }
                    if i > 0 { try? await Task.sleep(for: .milliseconds(cfg.frameIntervalMs)) }
                    guard let data = await frame(), let img = FaceEngine.decode(data) else { continue }
                    _ = await consider(img)
                }
            }
            if !reported, let fact = session.fact {
                await report(fact)
            }
            FileHandle.standardError.write(Data("genkand: faces for \(id): \(session.sightings.count) faces in \(looked) frames (\(stream == nil ? "jpeg" : "stream")), widths \(session.sightings.map { Int($0.faceWidth) })\n".utf8))
        }
    }

    /// The visit is over: learn the face and return the owner-facing label for the record.
    func endVisit(_ snap: VisitSnapshot) async -> (identityId: String?, label: String?) {
        guard let gallery, let session = sessions.removeValue(forKey: snap.id) else { return (nil, snap.identityLabel) }
        session.task?.cancel()
        _ = await session.task?.value
        let fact = session.fact ?? IdentityFact(identityId: nil, kind: nil, displayName: nil, decision: .new, score: 0, frames: 0)
        let identity = await gallery.conclude(visitId: snap.id, fact: fact, sightings: session.sightings, role: snap.role,
                                              company: snap.company, at: snap.pressedAt)
        return (identity?.id ?? fact.identityId, snap.identityLabel)
    }

    // MARK: People (owner API)

    func people() async -> [PersonDTO] {
        guard let gallery else { return [] }
        var out: [PersonDTO] = []
        for i in await gallery.all() {
            out.append(PersonDTO(id: i.id, kind: i.kind.rawValue, displayName: i.displayName ?? Self.fallbackName(i),
                                 company: i.company, visits: i.visits, lastSeen: i.lastSeen, expiresAt: i.expiresAt,
                                 samples: await gallery.sampleCount(i.id), pinned: i.pinned))
        }
        return out
    }

    static func fallbackName(_ i: Identity) -> String {
        switch i.kind {
        case .household: "家族"
        case .courier: "配達員"
        case .stranger: i.lastSeen.map { "以前にも来た方（\(IdentityText.when($0))）" } ?? "以前にも来た方"
        }
    }

    func person(_ id: String) async -> PersonDTO? { await people().first { $0.id == id } }

    func edit(_ id: String, _ e: PersonEdit) async -> PersonDTO? {
        guard let gallery else { return nil }
        let name = e.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard await gallery.edit(id, displayName: name?.isEmpty == true ? nil : name, company: e.company, pinned: e.pinned,
                                 kind: e.kind.flatMap(IdentityKind.init(rawValue:))) != nil else { return nil }
        return await person(id)
    }

    func merge(keep: String, other: String) async -> PersonDTO? {
        guard let gallery, await gallery.merge(keep: keep, other: other) != nil else { return nil }
        return await person(keep)
    }

    /// Faces in a photo the owner picked. Every face found is learned; nil with a reason when none is usable.
    func enroll(id: String?, displayName: String, jpeg: Data) async -> (PersonDTO?, String?) {
        guard let engine, let gallery else { return (nil, "顔の認識がオフになっています") }
        guard let img = FaceEngine.decode(jpeg) else { return (nil, "写真を読み込めませんでした") }
        guard let s = await engine.observe(img) else { return (nil, "顔が見つかりませんでした。正面から大きく写った写真を選んでください") }
        guard let i = await gallery.enrollPhotos(id: id, displayName: displayName, sightings: [s], now: Date()) else {
            return (nil, "登録できませんでした")
        }
        return (await person(i.id), nil)
    }

    func reject(visitId: VisitID) async -> String? { await gallery?.reject(visitId: visitId) }

    func chip(_ id: String) async -> Data? { await gallery?.chip(id) }
    func forget(_ id: String) async { await gallery?.forget(id) }
    func confirm(visitId: VisitID, as id: String) async -> Bool { await gallery?.confirm(visitId: visitId, as: id, at: Date()) ?? false }
    func purge() async -> Int { await gallery?.purge(now: Date()) ?? 0 }
}
