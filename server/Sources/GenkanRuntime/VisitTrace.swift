import Foundation
import GenkanCore
import GenkanWire
import Tracing

/// Spans of a visit for the owner's own trace backend (config `otlpEndpoint`). Without it the global tracer is
/// the no-op tracer and all of this costs nothing.
///
/// Privacy (README「サーバーが外部と通信する先」): spans carry stage names, timings, the visit ID and yes/no flags
/// only. Never put what anyone said, names, companies, house rules or face labels into a span.
enum VisitTrace {
    /// The root span of one visit, from the press to the end of the after-visit work.
    static func start(_ id: VisitID) -> any Span {
        let span: any Span = InstrumentationSystem.tracer.startSpan("visit", context: .topLevel)
        span.attributes["genkan.visit_id"] = id
        return span
    }

    static func context(_ visit: (any Span)?) -> InstrumentationContext { visit?.context ?? .topLevel }

    /// A latency-ledger hop (press→greeting, visitorEnd→reply, ...) as a span that ends now and lasted `ms`.
    static func hop(_ hop: LatencyLedger.Hop, parent: (any Span)?) {
        let end = DefaultTracerClock.now
        let lasted = UInt64(max(hop.ms, 0)) * 1_000_000
        let begin = Instant(nanosecondsSinceEpoch: end.nanosecondsSinceEpoch &- min(lasted, end.nanosecondsSinceEpoch))
        let span: any Span = InstrumentationSystem.tracer.startSpan("ledger \(hop.name)", context: context(parent), at: begin)
        span.attributes["genkan.ms"] = hop.ms
        span.end(at: end)
    }

    struct Instant: TracerInstant {
        var nanosecondsSinceEpoch: UInt64
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.nanosecondsSinceEpoch < rhs.nanosecondsSinceEpoch }
    }
}
