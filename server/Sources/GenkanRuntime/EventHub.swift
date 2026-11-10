import Foundation
import GenkanCore
import GenkanWire

/// Fans out realtime events to owner devices (`GET /v1/events`, Server-Sent Events) and wakes long-polls
/// (`/v1/visits/{id}/events?wait=`, the Watch's caption feed). Also coalesces Live Activity updates to at
/// most one per 1.5 s (research H5), except starts, ends and alerting updates.
public actor EventHub {
    private var subscribers: [UUID: AsyncStream<LinkEvent>.Continuation] = [:]
    private var waiters: [UUID: (visitId: VisitID, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var lastLAAt: [VisitID: Date] = [:]
    private var pendingLA: [VisitID: LAEvent] = [:]
    private var flushScheduled: Set<VisitID> = []
    public private(set) var laHistory: [LAEvent] = []

    public init() {}

    public func subscribe() -> AsyncStream<LinkEvent> {
        let id = UUID()
        let (stream, cont) = AsyncStream.makeStream(of: LinkEvent.self, bufferingPolicy: .bufferingNewest(200))
        subscribers[id] = cont
        cont.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
        return stream
    }

    private func remove(_ id: UUID) { subscribers[id] = nil }

    public var subscriberCount: Int { subscribers.count }

    public func publish(_ e: LinkEvent) {
        for c in subscribers.values { c.yield(e) }
        if case .utterance(let u) = e { wake(u.visitId) }
        if case .visit(let v) = e { wake(v.id) }
    }

    private func wake(_ visitId: VisitID) {
        for (id, w) in waiters where w.visitId == visitId {
            waiters[id] = nil
            w.continuation.resume()
        }
    }

    /// Wait until something happens on a visit, or the timeout passes.
    public func wait(visitId: VisitID, timeout: Double) async {
        let id = UUID()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiters[id] = (visitId, c)
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                self.timeoutWaiter(id)
            }
        }
    }

    private func timeoutWaiter(_ id: UUID) {
        if let w = waiters.removeValue(forKey: id) { w.continuation.resume() }
    }

    // MARK: Live Activity loopback

    private var lastState: [VisitID: VisitContentState] = [:]

    public func liveActivity(_ u: LAUpdate, now: Date) {
        // Identical content (apart from its sequence number) is not worth an update (research H5).
        var comparable = u.state
        comparable.seq = 0
        if u.kind == .update, !u.alert, lastState[u.visitId] == comparable { return }
        lastState[u.visitId] = comparable
        var event = LAEvent(kind: LAEvent.Kind(rawValue: u.kind.rawValue) ?? .update, visitId: u.visitId, startedAt: u.startedAt,
                            state: u.state, alertTitle: u.alert ? u.state.headline : nil, alertBody: u.alert ? u.state.line : nil,
                            staleDate: now.addingTimeInterval(120),
                            dismissalDate: u.kind == .end ? now.addingTimeInterval(15 * 60) : nil, timestamp: now)
        if u.alert { event.sound = Self.alertSound(kind: event.kind, state: u.state, settings: soundSettings, now: now) }
        let last = lastLAAt[u.visitId] ?? .distantPast
        if u.kind != .update || u.alert || now.timeIntervalSince(last) >= 1.5 {
            pendingLA[u.visitId] = nil
            send(event, now: now)
        } else {
            pendingLA[u.visitId] = event
            guard !flushScheduled.contains(u.visitId) else { return }
            flushScheduled.insert(u.visitId)
            let delay = 1.5 - now.timeIntervalSince(last)
            Task {
                try? await Task.sleep(for: .seconds(max(0.05, delay)))
                self.flush(u.visitId)
            }
        }
    }

    /// The owner's bell and quiet-hour settings, applied to every alerting Live Activity event.
    private var soundSettings = OwnerSettingsDTO()

    public func setSoundSettings(_ s: OwnerSettingsDTO) { soundSettings = s }

    /// The bell sound on a ring, the system sound on a question for the owner, silence in quiet hours (except a
    /// possible emergency, which always sounds).
    static func alertSound(kind: LAEvent.Kind, state: VisitContentState, settings: OwnerSettingsDTO, now: Date) -> String? {
        let emergency = state.headline.contains("緊急") || state.outcome == .emergencyNotified
        if settings.isQuiet(now, calendar: .tokyo) && !emergency { return "none" }
        guard kind == .start else { return nil }
        return settings.bellSound.fileName
    }

    private func flush(_ visitId: VisitID) {
        flushScheduled.remove(visitId)
        guard var e = pendingLA.removeValue(forKey: visitId) else { return }
        e.timestamp = Date()
        send(e, now: e.timestamp)
    }

    private func send(_ e: LAEvent, now: Date) {
        lastLAAt[e.visitId] = now
        laHistory.append(e)
        if laHistory.count > 200 { laHistory.removeFirst(50) }
        publish(.liveActivity(e))
    }
}

/// Simple named barriers for the concurrent iOS + watchOS acceptance tests (design §0.8.4).
public actor Barriers {
    private var arrived: [String: Int] = [:]
    private var waiting: [String: [CheckedContinuation<Bool, Never>]] = [:]

    public init() {}

    public func arrive(_ name: String, parties: Int, timeout: Double) async -> Bool {
        arrived[name, default: 0] += 1
        if arrived[name, default: 0] >= parties {
            for c in waiting[name] ?? [] { c.resume(returning: true) }
            waiting[name] = nil
            arrived[name] = 0
            return true
        }
        return await withCheckedContinuation { c in
            waiting[name, default: []].append(c)
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                self.expire(name)
            }
        }
    }

    private func expire(_ name: String) {
        for c in waiting[name] ?? [] { c.resume(returning: false) }
        waiting[name] = nil
        arrived[name] = 0
    }
}
