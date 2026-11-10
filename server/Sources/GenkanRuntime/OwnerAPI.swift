import Foundation
import GenkanBrain
import GenkanCore
import GenkanMemory
import GenkanNotify
import GenkanWire
import AsyncHTTPClient
import Hummingbird

/// The owner API (design §10, revised §0.8): REST commands, Server-Sent Events, long-poll captions for
/// the Watch, the MJPEG live view proxy, search and the simulator test hooks.
public enum OwnerAPI {
    public static func makeApp(butler: Butler, config: GenkanConfig) -> some ApplicationProtocol {
        let router = Router()
        // Without tokens or a pairing password the API is open only on loopback (the simulator); on any other
        // address it fails closed rather than open.
        let pairing = PairingStore(secretsDir: config.varURL.appending(path: "secrets"), staticTokens: config.tokens)
        let loopback = ["127.0.0.1", "localhost", "::1"].contains(config.apiHost)
        router.middlewares.add(AuthMiddleware(pairing: pairing, open: !pairing.configured && loopback))

        // Pairing: the only route that works without a token.
        router.post("/v1/pair") { request, context -> Response in
            let p = try await request.decode(as: PairRequest.self, context: context)
            switch pairing.pair(password: p.password, name: p.name, kind: p.kind) {
            case .paired(let token, let deviceId):
                return try json(PairResponse(token: token, deviceId: deviceId))
            case .wrongPassword:
                try await Task.sleep(for: .seconds(1))
                return Response(status: .forbidden)
            case .locked(let retry):
                return Response(status: .tooManyRequests, headers: [.retryAfter: String(retry)])
            case .notConfigured:
                return Response(status: .serviceUnavailable)
            }
        }
        router.delete("/v1/pair") { request, _ -> Response in
            let header = request.headers[.authorization] ?? ""
            if let id = pairing.device(token: String(header.dropFirst(7))) { await butler.push?.forget(deviceId: id) }
            pairing.unpair(token: String(header.dropFirst(7)))
            return Response(status: .noContent)
        }

        // APNs tokens from an owner device (design §9.2). Without an APNs key the tokens are not kept.
        router.post("/v1/push") { request, context -> Response in
            let r = try await request.decode(as: PushRegistration.self, context: context)
            let header = request.headers[.authorization] ?? ""
            let deviceId = header.hasPrefix("Bearer ") ? pairing.device(token: String(header.dropFirst(7))) ?? "local" : "local"
            guard let push = butler.push else { return try json(PushRegistrationResponse(enabled: false, startsByPush: false)) }
            await push.register(deviceId: deviceId, r)
            return try json(PushRegistrationResponse(enabled: true, startsByPush: await push.startsByPush(deviceId: deviceId)))
        }

        router.get("/v1/status") { _, _ in try json(await butler.status()) }

        router.get("/v1/events") { _, _ -> Response in
            let stream = await butler.hub.subscribe()
            let hello = await butler.status()
            let body = ResponseBody { writer in
                try await writer.write(ByteBuffer(string: sse(.hello(hello))))
                // The butler publishes `health` every 15 s, so a client can treat 45 s of silence as dead.
                for await e in stream {
                    try await writer.write(ByteBuffer(string: sse(e)))
                }
                try await writer.finish(nil)
            }
            return Response(status: .ok, headers: [.contentType: "text/event-stream", .cacheControl: "no-cache"], body: body)
        }

        router.get("/v1/visits") { request, _ in
            let limit = Int(request.uri.queryParameters["limit"].map(String.init) ?? "") ?? 50
            return try json(try await butler.store.visits(limit: limit))
        }

        router.get("/v1/visits/current") { _, _ -> Response in
            guard let id = await butler.currentVisitId, let v = await live(try await butler.store.visit(id), butler) else {
                return try json(VisitEventsResponse(visit: nil, utterances: [], lastSeq: 0))
            }
            return try json(VisitEventsResponse(visit: v, utterances: v.utterances ?? [], lastSeq: v.utterances?.last?.id ?? 0))
        }

        router.get("/v1/visits/{id}") { _, context -> Response in
            let id = try context.parameters.require("id")
            guard var v = await live(try await butler.store.visit(id), butler) else { return Response(status: .notFound) }
            v.hasClip = await butler.clipExists(id)
            return try json(v)
        }

        // The visit's recording (owner devices only; it never leaves the home network otherwise).
        router.get("/v1/visits/{id}/clip.mp4") { _, context -> Response in
            let id = try context.parameters.require("id")
            guard !id.contains("/"), !id.contains(".."),
                  let data = try? Data(contentsOf: ClipRecorder.clipURL(mediaDir: config.varURL.appending(path: "media"), visitId: id)) else {
                return Response(status: .notFound)
            }
            return Response(status: .ok, headers: [.contentType: "video/mp4"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }

        router.get("/v1/visits/{id}/suggestions") { _, context -> Response in
            try json(await butler.suggestions(visitId: try context.parameters.require("id")))
        }

        router.delete("/v1/visits/{id}/identity") { _, context -> Response in
            let ok = await butler.rejectIdentity(visitId: try context.parameters.require("id"))
            return try json(["ok": ok ? "rejected" : "nothing to reject"], status: ok ? .ok : .notFound)
        }

        // Long-poll for the Watch: new utterances after `after`, or a visit change, within `wait` seconds.
        router.get("/v1/visits/{id}/events") { request, context -> Response in
            let id = try context.parameters.require("id")
            let after = Int(request.uri.queryParameters["after"].map(String.init) ?? "") ?? 0
            let wait = min(25, Double(request.uri.queryParameters["wait"].map(String.init) ?? "") ?? 20)
            if try await butler.store.utterances(visitId: id, after: after).isEmpty && wait > 0 {
                await butler.hub.wait(visitId: id, timeout: wait)
            }
            // New sentences plus the last few already sent: a takeover cut or a delivery mark changes them in place.
            let utts = try await butler.store.captionFeed(visitId: id, after: after)
            let visit = await live(try await butler.store.visit(id, withUtterances: false), butler)
            return try json(VisitEventsResponse(visit: visit, utterances: utts, lastSeq: max(after, utts.last?.id ?? after)))
        }

        router.get("/v1/visits/{id}/thumb.jpg") { _, context -> Response in
            let id = try context.parameters.require("id")
            let url = config.varURL.appending(path: "media/\(id)/thumb.jpg")
            guard let data = try? Data(contentsOf: url) else { return Response(status: .notFound) }
            return Response(status: .ok, headers: [.contentType: "image/jpeg"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }

        // Live view: go2rtc's MJPEG behind our token auth (go2rtc itself stays on loopback, research G1).
        router.get("/v1/live.mjpeg") { _, _ -> Response in
            var upstream = HTTPClientRequest(url: "http://127.0.0.1:\(config.go2rtcAPIPort)/api/stream.mjpeg?src=door_mjpeg")
            upstream.headers.add(name: "Authorization", value: "Basic " + Data("\(config.go2rtcUser):\(config.go2rtcPassword)".utf8).base64EncodedString())
            let response = try await HTTPClient.shared.execute(upstream, timeout: .hours(12))
            let ctype = response.headers.first(name: "Content-Type") ?? "multipart/x-mixed-replace; boundary=frame"
            let body = ResponseBody { writer in
                for try await chunk in response.body { try await writer.write(chunk) }
                try await writer.finish(nil)
            }
            return Response(status: .ok, headers: [.contentType: ctype, .cacheControl: "no-cache"], body: body)
        }

        // Door audio monitor (「聞く」): raw 16 kHz s16le mono.
        router.get("/v1/listen") { _, _ -> Response in
            let stream = await butler.monitor()
            let body = ResponseBody { writer in
                for await chunk in stream { try await writer.write(ByteBuffer(bytes: chunk)) }
                try await writer.finish(nil)
            }
            return Response(status: .ok, headers: [.contentType: "audio/L16; rate=16000; channels=1"], body: body)
        }

        // MARK: Commands (idempotent by commandId)

        router.post("/v1/visits/current/takeover") { request, context -> Response in
            let c = try await request.decode(as: CommandRequest.self, context: context)
            return try json(await butler.command(.takeover(commandId: c.commandId, device: c.deviceId, force: c.force ?? false), commandId: c.commandId))
        }
        router.post("/v1/visits/{id}/takeover") { request, context -> Response in
            if let stale = try await notCurrent(context, butler) { return stale }
            let c = try await request.decode(as: CommandRequest.self, context: context)
            return try json(await butler.command(.takeover(commandId: c.commandId, device: c.deviceId, force: c.force ?? false), commandId: c.commandId))
        }
        router.post("/v1/visits/{id}/handback") { request, context -> Response in
            if let stale = try await notCurrent(context, butler) { return stale }
            let c = try await request.decode(as: CommandRequest.self, context: context)
            return try json(await butler.command(.handback(commandId: c.commandId, device: c.deviceId), commandId: c.commandId))
        }
        router.post("/v1/visits/{id}/atdoor") { request, context -> Response in
            if let stale = try await notCurrent(context, butler) { return stale }
            let c = try await request.decode(as: CommandRequest.self, context: context)
            return try json(await butler.command(.atDoor(commandId: c.commandId, device: c.deviceId), commandId: c.commandId))
        }
        router.post("/v1/visits/{id}/rendered") { request, context -> Response in
            if let stale = try await notCurrent(context, butler) { return stale }
            let c = try await request.decode(as: RenderedAck.self, context: context)
            return try json(await butler.command(.rendered(commandId: c.commandId, device: c.deviceId), commandId: "rendered-" + c.commandId))
        }
        router.post("/v1/visits/{id}/say") { request, context -> Response in
            if let stale = try await notCurrent(context, butler) { return stale }
            let s = try await request.decode(as: SayRequest.self, context: context)
            let cmd: OwnerCommand
            switch s.kind {
            case .quick: cmd = .quick(commandId: s.commandId, device: s.deviceId, phrase: s.phraseId ?? .pleaseWait)
            case .dictation: cmd = .dictation(commandId: s.commandId, device: s.deviceId, text: s.text ?? "")
            }
            return try json(await butler.command(cmd, commandId: s.commandId))
        }
        // MARK: The door without a visitor

        router.post("/v1/door/talk") { request, context -> Response in
            let c = try await request.decode(as: CommandRequest.self, context: context)
            return try json(await butler.command(.openDoor(commandId: c.commandId, device: c.deviceId), commandId: c.commandId))
        }
        router.post("/v1/door/say") { request, context -> Response in
            let s = try await request.decode(as: DoorSayRequest.self, context: context)
            let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...60).contains(text.count) else { return try json(["error": "1〜60文字で入力してください"], status: .unprocessableContent) }
            return try json(await butler.command(.announce(commandId: s.commandId, device: s.deviceId, text: text), commandId: s.commandId))
        }
        router.get("/v1/door/snapshot.jpg") { _, _ -> Response in
            guard let data = await butler.doorSnapshot() else { return Response(status: .serviceUnavailable) }
            return Response(status: .ok, headers: [.contentType: "image/jpeg"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }
        router.post("/v1/butler/chat") { request, context -> Response in
            let c = try await request.decode(as: ChatRequest.self, context: context)
            return try json(await butler.chat(c.messages))
        }

        router.post("/v1/visits/{id}/coach") { request, context -> Response in
            if let stale = try await notCurrent(context, butler) { return stale }
            let c = try await request.decode(as: CoachRequest.self, context: context)
            return try json(await butler.command(.coach(commandId: c.commandId, device: c.deviceId, chip: c.chip), commandId: c.commandId))
        }
        router.post("/v1/visits/{id}/ptt") { request, context -> Response in
            if let stale = try await notCurrent(context, butler) { return stale }
            let p = try await request.decode(as: PTTRequest.self, context: context)
            let cmd: OwnerCommand = p.state == .start ? .pttStart(device: p.deviceId) : .pttEnd(device: p.deviceId)
            return try json(await butler.command(cmd, commandId: p.commandId))
        }
        router.post("/v1/visits/{id}/owner-audio") { request, context -> Response in
            // Audio addressed to a finished visit must never take over the next one (a talk clip left running
            // after its visit ended took the floor from the butler half a second into a new ring).
            if let stale = try await notCurrent(context, butler) { return stale }
            let q = request.uri.queryParameters
            let clip = q["clip"].map(String.init) ?? UUID().uuidString
            let seq = Int(q["seq"].map(String.init) ?? "") ?? 0
            let final = q["final"].map(String.init) == "1"
            let device = q["device"].map(String.init) ?? "unknown"
            let buffer = try await request.body.collect(upTo: 4 * 1024 * 1024)
            let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) ?? []
            let pcm = stride(from: 0, to: bytes.count - 1, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8) }
            let r = await butler.ownerAudio(device: device, clip: clip, seq: seq, pcm: pcm, final: final)
            return try json(CommandResponse(result: r, visitId: await butler.currentVisitId, floorDevice: nil, at: Date()))
        }

        // MARK: Search and history

        router.post("/v1/search") { request, context -> Response in
            let s = try await request.decode(as: SearchRequest.self, context: context)
            return try json(await Searcher(butler: butler).search(s.q, offline: s.offline ?? false))
        }
        router.get("/v1/sendlog") { _, _ in try json(try await butler.store.brainCalls()) }
        router.post("/v1/presence") { request, context -> Response in
            struct Presence: Codable { var state: String; var source: String? }
            let p = try await request.decode(as: Presence.self, context: context)
            guard ["home", "away"].contains(p.state) else { return try json(["error": "state must be home or away"], status: .badRequest) }
            await butler.presenceChanged(p.state, source: p.source ?? "app")
            return try json(["ok": p.state])
        }
        router.get("/v1/presence") { _, _ -> Response in
            try json(["state": (try? await butler.store.presence(at: Date())) ?? "home"])
        }
        router.get("/v1/summaries/{day}") { _, context -> Response in
            let day = try context.parameters.require("day")
            let text = try await NightlySummary(butler: butler).summary(day: day)
            return try json(["day": day, "text": text])
        }

        // MARK: House rules

        router.get("/v1/rules") { _, _ in try json(RulesMapper.dto(await butler.rules)) }
        router.put("/v1/rules") { request, context -> Response in
            let edit = try await request.decode(as: RulesDTO.self, context: context)
            do {
                let applied = try await butler.updateRules(RulesMapper.rules(edit, base: await butler.rules))
                return try json(RulesMapper.dto(applied))
            } catch RulesError.invalid(let why) {
                return try json(["error": why], status: .unprocessableContent)
            }
        }

        router.post("/v1/rules/compile") { request, context -> Response in
            let r = try await request.decode(as: RulesCompileRequest.self, context: context)
            return try json(await butler.compileRules(r.text))
        }
        router.post("/v1/rules/preview") { request, context -> Response in
            let r = try await request.decode(as: RulesPreviewRequest.self, context: context)
            return try json(await butler.previewRules(r))
        }

        // MARK: Owner settings and statistics

        router.get("/v1/settings") { _, _ in try json(await butler.settingsDTO()) }
        router.put("/v1/settings") { request, context -> Response in
            let s = try await request.decode(as: OwnerSettingsDTO.self, context: context)
            do {
                return try json(try await butler.updateSettings(s))
            } catch RulesError.invalid(let why) {
                return try json(["error": why], status: .unprocessableContent)
            }
        }
        router.get("/v1/stats") { request, _ -> Response in
            let days = Int(request.uri.queryParameters["days"].map(String.init) ?? "") ?? 30
            return try json(await butler.stats(days: days))
        }

        // MARK: People (faces stay on this Mac; crops are served to owner devices only)

        router.get("/v1/people") { _, _ in try json(await butler.perception.people()) }
        router.get("/v1/people/{id}/chip.jpg") { _, context -> Response in
            let id = try context.parameters.require("id")
            guard let data = await butler.perception.chip(id) else { return Response(status: .notFound) }
            return Response(status: .ok, headers: [.contentType: "image/jpeg"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }
        router.get("/v1/people/{id}/visits") { _, context -> Response in
            try json(try await butler.store.visits(identityId: try context.parameters.require("id")))
        }
        router.patch("/v1/people/{id}") { request, context -> Response in
            let e = try await request.decode(as: PersonEdit.self, context: context)
            if let n = e.displayName, n.trimmingCharacters(in: .whitespacesAndNewlines).count > 20 {
                return try json(["error": "名前は20文字までです"], status: .unprocessableContent)
            }
            guard let p = await butler.editPerson(try context.parameters.require("id"), e) else { return Response(status: .notFound) }
            return try json(p)
        }
        router.post("/v1/people/{id}/merge") { request, context -> Response in
            let m = try await request.decode(as: MergeRequest.self, context: context)
            guard let p = await butler.mergePeople(keep: try context.parameters.require("id"), other: m.other) else { return Response(status: .notFound) }
            return try json(p)
        }
        router.post("/v1/people") { request, context -> Response in
            let e = try await request.decode(as: EnrollRequest.self, context: context)
            guard let jpeg = Data(base64Encoded: e.jpegBase64) else { return try json(["error": "写真を読み込めませんでした"], status: .badRequest) }
            let r = await butler.enroll(personId: nil, name: e.displayName, jpeg: jpeg)
            return try json(r, status: r.person == nil ? .unprocessableContent : .ok)
        }
        router.post("/v1/people/{id}/enroll") { request, context -> Response in
            let e = try await request.decode(as: EnrollRequest.self, context: context)
            guard let jpeg = Data(base64Encoded: e.jpegBase64) else { return try json(["error": "写真を読み込めませんでした"], status: .badRequest) }
            let r = await butler.enroll(personId: try context.parameters.require("id"), name: "", jpeg: jpeg)
            return try json(r, status: r.person == nil ? .unprocessableContent : .ok)
        }
        router.delete("/v1/people/{id}") { _, context -> Response in
            let id = try context.parameters.require("id")
            await butler.forgetPerson(id)
            return try json(["ok": "forgotten"])
        }
        router.post("/v1/visits/{id}/identity") { request, context -> Response in
            let id = try context.parameters.require("id")
            let body = try await request.decode(as: IdentifyRequest.self, context: context)
            let ok = await butler.confirmIdentity(visitId: id, personId: body.personId)
            return try json(["ok": ok ? "confirmed" : "nothing to confirm"], status: ok ? .ok : .notFound)
        }

        // MARK: Test hooks (simulated provider only, design §10)

        if config.testHooks {
            router.post("/test/ring") { request, _ -> Response in
                guard await butler.simulated else { return Response(status: .forbidden) }
                let body = try await request.body.collect(upTo: 4096)
                var r = URLRequest(url: URL(string: config.simControl + "/sim/ring")!)
                r.httpMethod = "POST"
                r.setValue("application/json", forHTTPHeaderField: "Content-Type")
                r.httpBody = Data(buffer: body)
                let (data, resp) = try await URLSession.shared.data(for: r)
                return Response(status: .init(code: (resp as? HTTPURLResponse)?.statusCode ?? 500), headers: [.contentType: "application/json"],
                                body: .init(byteBuffer: ByteBuffer(bytes: data)))
            }
            router.get("/test/visit/current") { _, _ -> Response in
                let (data, _) = try await URLSession.shared.data(from: URL(string: config.simControl + "/sim/visit/current")!)
                return Response(status: .ok, headers: [.contentType: "application/json"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
            }
            router.get("/test/speaker") { _, _ -> Response in
                let (data, _) = try await URLSession.shared.data(from: URL(string: config.simControl + "/sim/speaker")!)
                return Response(status: .ok, headers: [.contentType: "application/json"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
            }
            router.post("/test/barrier/{name}") { request, context -> Response in
                let name = try context.parameters.require("name")
                let parties = Int(request.uri.queryParameters["parties"].map(String.init) ?? "") ?? 2
                let ok = await butler.barriers.arrive(name, parties: parties, timeout: 180)
                return try json(["barrier": name, "result": ok ? "passed" : "timeout"], status: ok ? .ok : .requestTimeout)
            }
            router.post("/test/seed") { _, _ -> Response in
                guard await butler.simulated else { return Response(status: .forbidden) }
                let n = try await Seeder(butler: butler).seed()
                return try json(["seeded": "\(n)"])
            }
            router.get("/test/la") { _, _ -> Response in
                guard await butler.simulated else { return Response(status: .forbidden) }
                return try json(await butler.hub.laHistory)
            }
        }

        return Application(router: router, configuration: .init(address: .hostname(config.apiHost, port: config.apiPort), serverName: "genkand"))
    }

    /// A command addressed to a visit that is no longer at the door (a late tap, a delayed relay) must not
    /// act on whoever is there now.
    static func notCurrent(_ context: some RequestContext, _ butler: Butler) async throws -> Response? {
        let id = try context.parameters.require("id")
        guard await butler.currentVisitId != id else { return nil }
        return try json(CommandResponse(result: .noVisit, visitId: await butler.currentVisitId, floorDevice: nil, at: Date()))
    }

    /// Stored visits do not carry the live floor; overlay it for the active visit.
    static func live(_ v: VisitDTO?, _ butler: Butler) async -> VisitDTO? {
        guard var v else { return nil }
        if let snap = await butler.currentSnapshot, snap.id == v.id {
            v.floorDevice = snap.floorDevice
            v.phase = snap.phase
        }
        return v
    }

    static func sse(_ e: LinkEvent) -> String {
        let data = (try? WireJSON.encoder().encode(e)) ?? Data()
        return "event: \(e.name)\ndata: \(String(decoding: data, as: UTF8.self))\n\n"
    }

    static func json<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) throws -> Response {
        let data = try WireJSON.encoder().encode(value)
        return Response(status: status, headers: [.contentType: "application/json"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }
}

/// Bearer-token auth for owner devices; test hooks and status share it (design §10).
struct AuthMiddleware<Context: RequestContext>: RouterMiddleware {
    let pairing: PairingStore
    let open: Bool

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        if open || (request.method == .post && request.uri.path == "/v1/pair") { return try await next(request, context) }
        let header = request.headers[.authorization] ?? ""
        guard header.hasPrefix("Bearer "), pairing.device(token: String(header.dropFirst(7))) != nil else {
            return Response(status: .unauthorized)
        }
        return try await next(request, context)
    }
}

/// Maps the owner-editable view of the rules to and from `HouseRules`.
enum RulesMapper {
    static func dto(_ r: HouseRules) -> RulesDTO {
        let catalog = TemplateCatalog(rules: r)
        let preview = [catalog.sentences(.delivOkihai).last, catalog.sentences(.circularAccept).last,
                       r.refuseSales ? catalog.sentences(.salesRefuse).first : nil,
                       r.allowFlyers && r.refuseSales ? catalog.sentences(.salesFlyers).first : nil].compactMap { $0 }
        return RulesDTO(okihaiPlace: r.okihaiPlace, exclusionWaitSeconds: Int(r.exclusionWaitSeconds), refuseSales: r.refuseSales,
                        allowFlyers: r.allowFlyers, circularPlace: r.circularPlace, nightStartHour: r.nightStartMinute / 60,
                        nightEndHour: r.nightEndMinute / 60, recordNoPress: r.recordNoPress, version: r.version,
                        fixed: HouseRules.fixedRules.map(\.label), preview: preview)
    }

    static func rules(_ d: RulesDTO, base: HouseRules) -> HouseRules {
        var r = base
        r.okihaiPlace = d.okihaiPlace
        r.exclusionWaitSeconds = Double(d.exclusionWaitSeconds)
        r.refuseSales = d.refuseSales
        r.allowFlyers = d.allowFlyers
        r.circularPlace = d.circularPlace
        r.nightStartMinute = (d.nightStartHour % 24) * 60
        r.nightEndMinute = (d.nightEndHour % 24) * 60
        r.recordNoPress = d.recordNoPress
        return r
    }
}
