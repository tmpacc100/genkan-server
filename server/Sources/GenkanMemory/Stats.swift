import Foundation
import GenkanCore
import GenkanWire

/// Door statistics for the owner (「来客の記録」): counts per day, hour, role and outcome over a window.
public enum VisitStats {
    public static func compute(_ visits: [VisitDTO], days: Int, now: Date, calendar: Calendar = .tokyo) -> StatsDTO {
        let start = calendar.date(byAdding: .day, value: -(days - 1), to: calendar.startOfDay(for: now)) ?? now
        // The owner calling out or the butler passing on a message from the app is not a visitor.
        let inWindow = visits.filter { ($0.pressedAt ?? .distantPast) >= start && ($0.pressedAt ?? .distantFuture) <= now }
            .filter { $0.outcome != .ownerCalled && $0.outcome != .announced }
        let fmt = DateFormatter()
        fmt.calendar = calendar
        fmt.timeZone = calendar.timeZone
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"

        var perDay: [StatsDTO.Count] = []
        for i in 0..<days {
            guard let d = calendar.date(byAdding: .day, value: i, to: start) else { continue }
            let key = fmt.string(from: d)
            let n = inWindow.filter { $0.pressedAt.map { calendar.isDate($0, inSameDayAs: d) } ?? false }.count
            let c = calendar.dateComponents([.month, .day], from: d)
            perDay.append(.init(key: key, label: "\(c.month ?? 0)/\(c.day ?? 0)", count: n))
        }
        var hours = [Int](repeating: 0, count: 24)
        for v in inWindow { if let at = v.pressedAt { hours[calendar.component(.hour, from: at)] += 1 } }
        let perHour = hours.enumerated().map { StatsDTO.Count(key: "\($0.offset)", label: "\($0.offset)時", count: $0.element) }

        var roles: [VisitorRole: Int] = [:]
        for v in inWindow { roles[v.role, default: 0] += 1 }
        let byRole = roles.sorted { ($0.value, $1.key.rawValue) > ($1.value, $0.key.rawValue) }
            .map { StatsDTO.Count(key: $0.key.rawValue, label: $0.key.label, count: $0.value) }
        var outcomes: [VisitOutcome: Int] = [:]
        for v in inWindow { if let o = v.outcome { outcomes[o, default: 0] += 1 } }
        let byOutcome = outcomes.sorted { ($0.value, $1.key.rawValue) > ($1.value, $0.key.rawValue) }
            .map { StatsDTO.Count(key: $0.key.rawValue, label: $0.key.phrase, count: $0.value) }

        let finished = inWindow.filter { $0.outcome != nil }
        let byButler = finished.filter { !$0.ownerJoined && $0.outcome != .ownerHandled && $0.outcome != .interrupted }.count
        let durations = inWindow.compactMap { v -> Double? in
            guard let a = v.pressedAt, let b = v.endedAt, b > a else { return nil }
            return b.timeIntervalSince(a)
        }.sorted()
        let busiest = hours.max().flatMap { m in m > 0 ? hours.firstIndex(of: m) : nil }
        return StatsDTO(days: days, total: inWindow.count, perDay: perDay, perHour: perHour, byRole: byRole, byOutcome: byOutcome,
                        handledByButler: finished.isEmpty ? 0 : Double(byButler) / Double(finished.count),
                        parcels: inWindow.filter { $0.parcelLeft == true }.count,
                        medianSeconds: durations.isEmpty ? nil : durations[durations.count / 2], busiestHour: busiest)
    }
}
