import Foundation
import GenkanWire

/// What a visit looks like to Claude: role, the company the visitor named, and the outcome. Never the
/// owner-facing identity text (family names, 「以前にも来た方」, courier labels), which comes from faces
/// and stays on this Mac (fixed rule R5, design §0.8.11).
public enum BrainText {
    public static func headline(role: VisitorRole, company: String?, emergency: Bool = false) -> String {
        switch role {
        case .courier: company.map { "配達員・\($0)" } ?? "配達員らしき方"
        case .postal: "配達員・\(company ?? "郵便局")"
        case .sales: company.map { "営業・\($0)" } ?? "営業の方"
        case .neighbor: "ご近所の方"
        case .police: "警察の方"
        case .utility: "点検の方"
        case .household: "家族らしき方"
        case .survey: "訪問の方"
        case .stranger, .unknown: emergency ? "緊急の可能性" : "来客"
        }
    }

    public static func line(role: VisitorRole, company: String?, outcome: VisitOutcome?, fallback: String, emergency: Bool = false) -> String {
        "\(headline(role: role, company: company, emergency: emergency)) — \(outcome?.phrase ?? fallback)"
    }

    public static func line(_ s: VisitSnapshot) -> String {
        line(role: s.role, company: s.company, outcome: s.outcome, fallback: "対応中", emergency: s.outcome == .emergencyNotified)
    }
}
