import Foundation

/// `genkanctl wifi`: the doorbell's Wi-Fi signal per hour and the outages, so a drop can be matched to a weak link.
public enum LinkReport {
    public static func render(_ samples: [LinkSample], timeZone: TimeZone = TimeZone(identifier: "Asia/Tokyo")!) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let f = DateFormatter()
        f.dateFormat = "MM/dd HH:mm"
        f.timeZone = timeZone
        var lines = ["doorbell Wi-Fi signal per hour (as the device reports it)"]
        let wifi = samples.filter { $0.kind == "wifi" }
        let hours = Dictionary(grouping: wifi) { cal.dateInterval(of: .hour, for: $0.at)!.start }
        for hour in hours.keys.sorted() {
            let v = hours[hour]!.map(\.value).sorted()
            lines.append("  \(f.string(from: hour))  n=\(v.count)  min \(v.first!)  median \(v[v.count / 2])  max \(v.last!)")
        }
        if wifi.isEmpty { lines.append("  (no samples)") }
        lines.append("outages")
        var since: Date?
        var outages: [String] = []
        for s in samples where s.kind != "wifi" {
            if s.kind == "offline", since == nil { since = s.at }
            if s.kind == "online", let start = since {
                outages.append("  \(f.string(from: start)) for \(max(1, Int((s.at.timeIntervalSince(start) / 60).rounded()))) min")
                since = nil
            }
        }
        if let start = since { outages.append("  \(f.string(from: start)) still offline") }
        lines += outages.isEmpty ? ["  (none)"] : outages
        return lines.joined(separator: "\n")
    }
}
