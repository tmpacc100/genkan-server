#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation

/// Live Activity attributes for one visit. One activity per visit (research J7, H6).
public struct VisitAttributes: ActivityAttributes {
    public typealias ContentState = VisitContentState
    public var visitId: VisitID
    public var startedAt: Date

    public init(visitId: VisitID, startedAt: Date) {
        self.visitId = visitId
        self.startedAt = startedAt
    }
}
#endif
