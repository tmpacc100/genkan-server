import Foundation

/// Owner-facing wording for what perception recognised (design §6.3, J4). Fixed text, never model-written.
public enum IdentityText {
    /// 「家族・母」「ヤマトの配達員A（3回目）」「以前にも来た方（11/09 昼）」, or nil for a face we do not know.
    public static func label(for f: IdentityFact, calendar: Calendar = .tokyo) -> String? {
        guard f.decision != .new else { return nil }
        switch f.kind {
        case .household?:
            guard let name = f.displayName else { return nil }
            return f.decision == .known ? "家族・\(name)" : "家族らしき方・\(name)"
        case .courier?:
            let base = f.displayName ?? (f.company.map { "\($0)の配達員" } ?? "配達員")
            return f.priorVisits > 0 ? "\(base)（\(f.priorVisits + 1)回目）" : base
        case .stranger?, nil:
            let base = f.decision == .known ? "以前にも来た方" : "以前にも来た方かも"
            guard let last = f.lastSeen else { return base }
            return "\(base)（\(when(last, calendar: calendar))）"
        }
    }

    /// 「11/09 昼」: month/day plus a part of the day, in the house's time zone.
    public static func when(_ date: Date, calendar: Calendar = .tokyo) -> String {
        let c = calendar.dateComponents([.month, .day, .hour], from: date)
        return "\(c.month ?? 0)/\(String(format: "%02d", c.day ?? 0)) \(dayPart(hour: c.hour ?? 12))"
    }

    public static func dayPart(hour: Int) -> String {
        switch hour {
        case 5..<10: "朝"
        case 10..<16: "昼"
        case 16..<19: "夕方"
        default: "夜"
        }
    }
}
