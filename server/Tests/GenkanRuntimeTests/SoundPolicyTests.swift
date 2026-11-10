import Foundation
import Testing
@testable import GenkanRuntime
import GenkanCore
import GenkanWire

@Suite struct SoundPolicyTests {
    let state = VisitContentState(seq: 1, phase: .ringing, headline: "配達員・ヤマト", line: "執事が応対中", roleSymbol: "bell.fill",
                                  activity: .speaking, canTakeOver: true)

    @Test func bellSoundOnTheRingAndSystemSoundOnQuestions() {
        var s = OwnerSettingsDTO()
        s.bellSound = .chime
        let noon = Calendar.tokyo.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 12))!
        #expect(EventHub.alertSound(kind: .start, state: state, settings: s, now: noon) == "genkan_chime.caf")
        #expect(EventHub.alertSound(kind: .update, state: state, settings: s, now: noon) == nil)
        s.bellSound = .standard
        #expect(EventHub.alertSound(kind: .start, state: state, settings: s, now: noon) == nil)
    }

    @Test func quietHoursSilenceEverythingButEmergencies() {
        var s = OwnerSettingsDTO()
        s.quietHoursEnabled = true
        s.quietStartHour = 22
        s.quietEndHour = 7
        let night = Calendar.tokyo.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 23, minute: 30))!
        let morning = Calendar.tokyo.date(from: DateComponents(year: 2026, month: 11, day: 11, hour: 7, minute: 1))!
        #expect(EventHub.alertSound(kind: .start, state: state, settings: s, now: night) == "none")
        #expect(EventHub.alertSound(kind: .start, state: state, settings: s, now: morning) == nil)
        var emergency = state
        emergency.headline = "緊急の可能性"
        #expect(EventHub.alertSound(kind: .update, state: emergency, settings: s, now: night) == nil)
    }

    @Test func apnsSoundMapping() {
        var e = LAEvent(kind: .start, visitId: "v", startedAt: Date(), state: state, alertTitle: "t", timestamp: Date())
        #expect(e.apnsSound == "default")
        e.sound = "none"
        #expect(e.apnsSound == nil)
        e.sound = "genkan_soft.caf"
        #expect(e.apnsSound == "genkan_soft.caf")
    }
}
