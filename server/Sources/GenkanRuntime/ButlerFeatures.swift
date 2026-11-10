import Foundation
import GenkanBrain
import GenkanCore
import GenkanMemory
import GenkanSpeech
import GenkanWire

/// Owner features beyond the moment itself: settings, reply suggestions, rules in plain words, previews,
/// statistics, people editing and retention.
extension Butler {
    // MARK: Owner settings

    var settingsURL: URL { config.varURL.appending(path: "db/settings.json") }

    func loadSettings() {
        guard let data = try? Data(contentsOf: settingsURL), let s = try? JSONDecoder().decode(OwnerSettingsDTO.self, from: data) else { return }
        ownerSettings = (try? validated(s)) ?? OwnerSettingsDTO()
    }

    /// The settings with the voices this Mac can speak with.
    public func settingsDTO() async -> OwnerSettingsDTO {
        var s = ownerSettings
        s.voices = await Self.installedVoices()
        return s
    }

    @MainActor static func installedVoices() -> [VoiceOption] {
        Voices.japanese().map { VoiceOption(id: $0.id, name: $0.name, quality: $0.quality) }
    }

    func validated(_ s: OwnerSettingsDTO) throws -> OwnerSettingsDTO {
        var s = s
        s.voices = []
        guard (0.8...1.2).contains(s.speechRate) else { throw RulesError.invalid("話す速さは0.8〜1.2倍です") }
        guard ["fast", "smart"].contains(s.replySpeed) else { throw RulesError.invalid("返答の速さの設定が正しくありません") }
        guard (0..<24).contains(s.quietStartHour), (0..<24).contains(s.quietEndHour) else { throw RulesError.invalid("静かな時間帯の時刻が正しくありません") }
        guard OwnerSettingsDTO.retentionChoices.contains(s.retentionDays) else { throw RulesError.invalid("保存期間が正しくありません") }
        s.houseNotes = try HouseNotes.validated(s.houseNotes, householdNames: brain.redactor.names)
        return s
    }

    /// Save new settings. A new voice or pace re-renders the butler's lines before any visitor can hear them.
    public func updateSettings(_ edit: OwnerSettingsDTO) async throws -> OwnerSettingsDTO {
        var s = try validated(edit)
        if s.voiceId != ownerSettings.voiceId {
            let installed = await Self.installedVoices().map(\.id)
            guard installed.contains(s.voiceId) else { throw RulesError.invalid("この声はサーバーのMacに入っていません") }
        }
        let voiceChanged = s.voiceId != ownerSettings.voiceId || s.speechRate != ownerSettings.speechRate
        if voiceChanged {
            let loud = config.profile == "live"
            let voice = s.voiceId, rate = Voices.utteranceRate(s.speechRate)
            let cache = await MainActor.run { PhraseCache(synth: SpeechSynth(doorLoud: loud), voice: voice, rate: rate) }
            await cache.prewarm(TemplateCatalog(rules: rules).allSentences)
            phrases = cache
        }
        let retentionShortened = s.retentionDays != 0 && (ownerSettings.retentionDays == 0 || s.retentionDays < ownerSettings.retentionDays)
        s.voices = []
        ownerSettings = s
        let data = try JSONEncoder().encode(s)
        try data.write(to: settingsURL, options: .atomic)
        await hub.setSoundSettings(s)
        brain.houseNotes = s.houseNotes
        applyAIReplies()
        log("settings: voice=\(s.voiceId) rate=\(s.speechRate) bell=\(s.bellSound.rawValue) quiet=\(s.quietHoursEnabled ? "\(s.quietStartHour)-\(s.quietEndHour)" : "off") keep=\(s.retentionDays)d notes=\(s.houseNotes.count)")
        if retentionShortened { await purgeOldVisits(now: Date()) }
        return await settingsDTO()
    }

    /// AI応対 needs the real brain; without it (or with the scripted mock used by CI and acceptance) the butler keeps
    /// its standard lines. Claude's whole door_turn takes about 4 s, so the deadline before the template fallback is
    /// longer than in the classifier-first mode.
    func applyAIReplies() {
        let on = ownerSettings.aiReplies && brain.available && config.brain != "mock"
        reducer.env.aiReplies = on
        brain.aiReplies = on
        reducer.env.decisionDeadlineMs = on ? 7000 : 4500
        brain.turnRole = ButlerBrain.turnRole(fast: ownerSettings.replySpeed != "smart", base: brain.config.turn)
    }

    // MARK: Retention

    func purgeOldVisits(now: Date) async {
        lastPurge = now
        try? await store.pruneLinkSamples(before: now.addingTimeInterval(-30 * 86_400))
        let days = ownerSettings.retentionDays
        guard days > 0 else { return }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        guard let ids = try? await store.deleteVisits(before: cutoff), !ids.isEmpty else { return }
        let media = config.varURL.appending(path: "media")
        for id in ids { try? FileManager.default.removeItem(at: media.appending(path: id)) }
        log("retention: deleted \(ids.count) visits older than \(days) days")
    }

    // MARK: Reply suggestions

    /// Replies for the owner to send through the butler. Claude writes them for this conversation when allowed;
    /// otherwise fixed lines for the visitor's role.
    public func suggestions(visitId: VisitID) async -> SuggestionsResponse {
        let current = reducer.state.current.flatMap { $0.snap.id == visitId ? $0 : nil }
        var role = current?.snap.role ?? .unknown
        if current == nil, let stored = try? await store.visit(visitId, withUtterances: false) { role = stored.role }
        guard let v = current, ownerSettings.smartReplies, brain.available else {
            return SuggestionsResponse(replies: ButlerBrain.offlineReplies(role: role), source: "offline")
        }
        do {
            let replies = try await brain.suggestReplies(transcript: v.transcript, role: v.snap.role, company: v.snap.company)
            return SuggestionsResponse(replies: replies, source: "claude")
        } catch {
            return SuggestionsResponse(replies: ButlerBrain.offlineReplies(role: role), source: "offline")
        }
    }

    // MARK: Rules in plain words

    public func compileRules(_ text: String) async -> RulesCompileResponse {
        let trimmed = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(400))
        guard !trimmed.isEmpty else { return RulesCompileResponse(proposed: nil, settings: nil, changes: [], note: "変えたいことを書いてください。", source: "offline") }
        guard brain.available else {
            return RulesCompileResponse(proposed: nil, settings: nil, changes: [],
                                        note: "執事がオフラインのため、文章での変更は使えません。下の項目から変更してください。", source: "offline")
        }
        let current = RulesMapper.dto(rules)
        let settings = ownerSettings
        let state = """
        okihaiPlace=\(current.okihaiPlace) exclusionWaitSeconds=\(current.exclusionWaitSeconds) refuseSales=\(current.refuseSales) \
        allowFlyers=\(current.allowFlyers) circularPlace=\(current.circularPlace) nightStartHour=\(current.nightStartHour) \
        nightEndHour=\(current.nightEndHour) recordNoPress=\(current.recordNoPress) quietHoursEnabled=\(settings.quietHoursEnabled) \
        quietStartHour=\(settings.quietStartHour) quietEndHour=\(settings.quietEndHour) speechRate=\(settings.speechRate)
        houseNotes:
        \(settings.houseNotes.map { "- " + $0 }.joined(separator: "\n"))
        """
        let p: RulesEditProposal
        do {
            p = try await brain.compileRules(trimmed, current: state)
        } catch {
            return RulesCompileResponse(proposed: nil, settings: nil, changes: [], note: "うまく読み取れませんでした。もう一度お試しください。", source: "offline")
        }
        var r = current
        if let v = p.okihaiPlace { r.okihaiPlace = v }
        if let v = p.exclusionWaitSeconds { r.exclusionWaitSeconds = [0, 10, 20, 30, 60].min { abs($0 - v) < abs($1 - v) } ?? v }
        if let v = p.refuseSales { r.refuseSales = v }
        if let v = p.allowFlyers { r.allowFlyers = v }
        if let v = p.circularPlace { r.circularPlace = v }
        if let v = p.nightStartHour { r.nightStartHour = v }
        if let v = p.nightEndHour { r.nightEndHour = v }
        if let v = p.recordNoPress { r.recordNoPress = v }
        var s = settings
        if let v = p.quietHoursEnabled { s.quietHoursEnabled = v }
        if let v = p.quietStartHour { s.quietStartHour = v; s.quietHoursEnabled = p.quietHoursEnabled ?? true }
        if let v = p.quietEndHour { s.quietEndHour = v }
        if let v = p.speechRate { s.speechRate = (min(1.2, max(0.8, v)) * 20).rounded() / 20 }
        s.houseNotes.removeAll { n in p.removeHouseNotes.contains { n.contains($0) || $0.contains(n) } }
        for n in p.addHouseNotes where !s.houseNotes.contains(n) { s.houseNotes.append(n) }
        do {
            _ = try RulesMapper.rules(r, base: rules).validated()
            s = try validated(s)
        } catch RulesError.invalid(let why) {
            return RulesCompileResponse(proposed: nil, settings: nil, changes: [], note: why, source: "claude")
        } catch {
            return RulesCompileResponse(proposed: nil, settings: nil, changes: [], note: "変更できませんでした。", source: "claude")
        }
        let changes = Self.changes(from: current, to: r, settings: settings, to: s)
        guard p.understood, !changes.isEmpty else {
            return RulesCompileResponse(proposed: nil, settings: nil, changes: [],
                                        note: p.note.isEmpty ? "変更するところが見つかりませんでした。" : p.note, source: "claude")
        }
        r.preview = RulesMapper.dto((try? RulesMapper.rules(r, base: rules).validated()) ?? rules).preview
        return RulesCompileResponse(proposed: r, settings: s, changes: changes, note: p.note, source: "claude")
    }

    static func changes(from a: RulesDTO, to b: RulesDTO, settings sa: OwnerSettingsDTO, to sb: OwnerSettingsDTO) -> [RuleChange] {
        func yes(_ v: Bool) -> String { v ? "する" : "しない" }
        func wait(_ s: Int) -> String { s == 0 ? "すぐ不在票" : "\(s)秒待つ" }
        var out: [RuleChange] = []
        func add(_ f: String, _ l: String, _ x: String, _ y: String) { if x != y { out.append(RuleChange(field: f, label: l, before: x, after: y)) } }
        add("okihaiPlace", "置き配の場所", a.okihaiPlace, b.okihaiPlace)
        add("exclusionWaitSeconds", "サイン・代引きの荷物", wait(a.exclusionWaitSeconds), wait(b.exclusionWaitSeconds))
        add("refuseSales", "営業・勧誘をお断り", yes(a.refuseSales), yes(b.refuseSales))
        add("allowFlyers", "チラシはポストへ", yes(a.allowFlyers), yes(b.allowFlyers))
        add("circularPlace", "回覧板の置き場所", a.circularPlace, b.circularPlace)
        add("night", "夜間", "\(a.nightStartHour)時〜\(a.nightEndHour)時", "\(b.nightStartHour)時〜\(b.nightEndHour)時")
        add("recordNoPress", "押さずに帰った人の記録", yes(a.recordNoPress), yes(b.recordNoPress))
        func quiet(_ s: OwnerSettingsDTO) -> String { s.quietHoursEnabled ? "\(s.quietStartHour)時〜\(s.quietEndHour)時" : "オフ" }
        add("quiet", "静かな時間帯", quiet(sa), quiet(sb))
        add("speechRate", "話す速さ", String(format: "%.2g倍", sa.speechRate), String(format: "%.2g倍", sb.speechRate))
        for n in sb.houseNotes where !sa.houseNotes.contains(n) { out.append(RuleChange(field: "note+" + n, label: "伝えてよいこと", before: "", after: n)) }
        for n in sa.houseNotes where !sb.houseNotes.contains(n) { out.append(RuleChange(field: "note-" + n, label: "伝えてよいこと", before: n, after: "（削除）")) }
        return out
    }

    // MARK: 「試しに聞く」

    public func previewRules(_ req: RulesPreviewRequest) async -> RulesPreviewResponse {
        var r = rules
        if let d = req.rules, let v = try? RulesMapper.rules(d, base: r).validated() { r = v }
        let s = req.settings ?? ownerSettings
        let catalog = TemplateCatalog(rules: r)
        let ids: [TemplateID]
        switch req.situation {
        case .greeting: ids = [.greetDay, .greetInvite]
        case .courier: ids = [.delivOkihai, .delivThanks]
        case .signature: ids = [r.exclusionWaitSeconds > 0 ? .delivSignature : .delivFuzaihyo]
        case .sales: ids = r.refuseSales ? ([.salesAsk, .salesRefuse] + (r.allowFlyers ? [.salesFlyers] : [])) : [.salesAsk, .msgAsk]
        case .circular: ids = [.circularAccept]
        case .night: ids = [.greetEve, .greetNight]
        case .message: ids = [.msgAsk, .msgDone]
        }
        let sentences = ids.flatMap { catalog.sentences($0) }
        let voice = s.voiceId, rate = Voices.utteranceRate(s.speechRate)
        let pcm = await Self.renderPreview(sentences, voice: voice, rate: rate)
        return RulesPreviewResponse(sentences: sentences, wavBase64: pcm.isEmpty ? nil : Voices.wav(pcm, rate: 16000).base64EncodedString())
    }

    @MainActor static func renderPreview(_ sentences: [String], voice: String, rate: Float) async -> [Int16] {
        let synth = SpeechSynth()
        var out: [Int16] = []
        let gap = [Int16](repeating: 0, count: 16000 * 35 / 100)
        for s in sentences {
            guard let r = try? await synth.render(s, voice: voice, rate: rate) else { continue }
            out += r.pcm + gap
        }
        return out
    }

    // MARK: Statistics

    public func stats(days: Int) async -> StatsDTO {
        let days = min(365, max(1, days))
        let now = Date()
        let from = now.addingTimeInterval(-Double(days + 1) * 86_400)
        let visits = (try? await store.visitsBetween(from, now.addingTimeInterval(1))) ?? []
        return VisitStats.compute(visits, days: days, now: now)
    }

    // MARK: People

    /// Family names are redacted before any text reaches Claude, including ones added in the app.
    func learnHouseholdNames() async {
        let names = await perception.people().filter { $0.kind == "household" }.map(\.displayName)
        addHouseholdNames(names)
    }

    func addHouseholdNames(_ names: [String]) {
        var r = brain.redactor
        // Generic words the app uses for unnamed family members are not names.
        for n in names where n.count >= 2 && n != "家族" && !r.names.contains(n) { r.names.append(n) }
        brain.redactor = r
    }

    public func editPerson(_ id: String, _ e: PersonEdit) async -> PersonDTO? {
        let before = await perception.person(id)
        guard let after = await perception.edit(id, e) else { return nil }
        if after.kind == "household" { addHouseholdNames([after.displayName]) }
        if let old = before?.displayName, old != after.displayName {
            for v in (try? await store.visits(identityId: id)) ?? [] {
                if let label = v.identityLabel, label.contains(old) {
                    try? await store.setIdentity(v.id, identityId: id, label: label.replacingOccurrences(of: old, with: after.displayName))
                }
                // Short names (母) would also match other words, so only longer ones are replaced in the text.
                if old.count >= 2 { try? await store.redact(visitId: v.id, old, with: after.displayName) }
            }
        }
        return after
    }

    public func mergePeople(keep: String, other: String) async -> PersonDTO? {
        let visits = (try? await store.visits(identityId: other)) ?? []
        guard let kept = await perception.merge(keep: keep, other: other) else { return nil }
        let label = kept.kind == "household" ? "家族・\(kept.displayName)" : kept.displayName
        for v in visits { try? await store.setIdentity(v.id, identityId: keep, label: label) }
        return kept
    }

    public func enroll(personId: String?, name: String, jpeg: Data) async -> EnrollResponse {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if personId == nil {
            guard (1...20).contains(clean.count) else { return EnrollResponse(person: nil, error: "名前は1〜20文字で入力してください") }
        }
        let (p, error) = await perception.enroll(id: personId, displayName: clean.isEmpty ? "家族" : clean, jpeg: jpeg)
        if let p, p.kind == "household" { addHouseholdNames([p.displayName]) }
        return EnrollResponse(person: p, error: error)
    }

    /// 「この人ではない」: drop the face match from the visit and from the person it was filed under.
    public func rejectIdentity(visitId: VisitID) async -> Bool {
        guard let v = try? await store.visit(visitId, withUtterances: false) else { return false }
        let wrong = await perception.reject(visitId: visitId)
        guard wrong != nil || v.identityLabel != nil else { return false }
        try? await store.setIdentity(visitId, identityId: nil, label: nil)
        if let label = v.identityLabel, !label.isEmpty, label != "（削除済み）" {
            try? await store.redact(visitId: visitId, label, with: "来客")
        }
        if let dto = try? await store.visit(visitId, withUtterances: false) { await hub.publish(.visit(dto)) }
        return true
    }

    func clipExists(_ visitId: VisitID) -> Bool {
        FileManager.default.fileExists(atPath: ClipRecorder.clipURL(mediaDir: config.varURL.appending(path: "media"), visitId: visitId).path)
    }
}

// MARK: Talking with the butler in the app

extension Butler {
    /// The household asks about the door. Claude sees neutral rows only (time, role, the company the visitor gave,
    /// outcome, the after-visit summary), never face-derived labels or presence.
    public func chat(_ messages: [ChatMessage]) async -> ChatResponse {
        let now = Date()
        let visits = ((try? await store.visitsBetween(now.addingTimeInterval(-14 * 86_400), now.addingTimeInterval(1))) ?? []).suffix(60)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "ja_JP")
        fmt.timeZone = Calendar.tokyo.timeZone
        fmt.dateFormat = "M/d(E) H:mm"
        let rows: [(id: String, line: String)] = visits.reversed().map { v in
            let parts = [v.pressedAt.map(fmt.string(from:)) ?? "", v.role.label, v.company ?? "", v.outcome?.phrase ?? v.line, v.summary ?? ""]
            return (v.id, parts.filter { !$0.isEmpty }.joined(separator: " / "))
        }
        let r = RulesMapper.dto(rules)
        let house = """
        now=\(fmt.string(from: now)) okihaiPlace=\(r.okihaiPlace) refuseSales=\(r.refuseSales) allowFlyers=\(r.allowFlyers) \
        circularPlace=\(r.circularPlace) night=\(r.nightStartHour)-\(r.nightEndHour) signatureWait=\(r.exclusionWaitSeconds)s
        notes: \(ownerSettings.houseNotes.joined(separator: " / "))
        """
        let convo = messages.map { (owner: $0.role == .owner, text: String($0.text.prefix(400))) }
        func cards(_ ids: [String]) -> [VisitCard] {
            ids.compactMap { id in visits.first { $0.id == id } }.map {
                VisitCard(visitId: $0.id, at: $0.pressedAt ?? now, quietLine: $0.quietLine, role: $0.role, outcome: $0.outcome,
                          snippet: $0.summary, hasThumb: true)
            }
        }
        if brain.available, let a = try? await brain.chat(convo, visits: rows, house: house) {
            return ChatResponse(message: ChatMessage(role: .butler, text: a.reply, visitIds: a.visitIds, ruleRequest: a.ruleRequest),
                                cards: cards(a.visitIds), source: "claude")
        }
        let today = visits.filter { $0.pressedAt.map { Calendar.tokyo.isDate($0, inSameDayAs: now) } ?? false }
        let text = "執事がオフラインのため、詳しいお話はできません。今日の来客は\(today.count)件です。"
        let ids = today.reversed().prefix(3).map(\.id)
        return ChatResponse(message: ChatMessage(role: .butler, text: text, visitIds: Array(ids)), cards: cards(Array(ids)), source: "offline")
    }

    public func doorSnapshot() async -> Data? { await go2rtc.frame() }
}
