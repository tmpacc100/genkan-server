import Foundation
import Testing
@testable import GenkanMemory
import GenkanCore
import GenkanWire

@Suite struct StatsTests {
    @Test func countsPerDayHourRoleAndOutcome() throws {
        let cal = Calendar.tokyo
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 20))!
        func at(_ day: Int, _ hour: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: 5))! }
        let visits = [
            VisitDTO(id: "a", pressedAt: at(10, 14), endedAt: at(10, 14).addingTimeInterval(40), role: .courier, headline: "", line: "",
                     phase: .done, outcome: .okihai, simulated: true, parcelLeft: true),
            VisitDTO(id: "b", pressedAt: at(10, 14), endedAt: at(10, 14).addingTimeInterval(20), role: .sales, headline: "", line: "",
                     phase: .done, outcome: .refusedSales, simulated: true),
            VisitDTO(id: "c", pressedAt: at(9, 9), endedAt: at(9, 9).addingTimeInterval(60), role: .courier, headline: "", line: "",
                     phase: .done, outcome: .ownerHandled, ownerJoined: true, simulated: true),
            VisitDTO(id: "call", pressedAt: at(10, 15), role: .unknown, headline: "玄関で呼びかけ", line: "", phase: .done,
                     outcome: .ownerCalled, simulated: true),
            VisitDTO(id: "old", pressedAt: at(1, 9), role: .courier, headline: "", line: "", phase: .done, outcome: .okihai, simulated: true),
        ]
        let s = VisitStats.compute(visits, days: 7, now: now, calendar: cal)
        #expect(s.total == 3)
        #expect(s.perDay.count == 7)
        #expect(s.perDay.last?.count == 2)
        #expect(s.perDay.last?.key == "2026-11-10")
        #expect(s.perHour[14].count == 2)
        #expect(s.busiestHour == 14)
        #expect(s.byRole.first?.key == "courier")
        #expect(s.parcels == 1)
        #expect(abs(s.handledByButler - 2.0 / 3.0) < 0.001)
        #expect(s.medianSeconds == 40)
    }
}
