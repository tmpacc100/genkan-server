"""Optional traces (OpenTelemetry, OTLP/HTTP) and CPU profiles (Pyroscope) for the sidecar.

Off unless install.sh passes --otlp-endpoint / --pyroscope (config keys otlpEndpoint / pyroscopeAddress), normally a
collector on this Mac. Spans are named after BCP message types and carry nothing else: no audio, no device
addresses, no credentials. HTTP calls to the doorbell are deliberately not instrumented (its API puts the session
token in the URL). Any failure here is logged and ignored: the doorbell link never depends on telemetry.
"""

from __future__ import annotations

import contextlib
import logging

log = logging.getLogger("bcp-sidecar")
_tracer = None


def setup(otlp_endpoint: str | None, pyroscope_address: str | None) -> None:
    global _tracer
    if otlp_endpoint:
        try:
            from opentelemetry import trace
            from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
            from opentelemetry.sdk.resources import Resource
            from opentelemetry.sdk.trace import TracerProvider
            from opentelemetry.sdk.trace.export import BatchSpanProcessor

            provider = TracerProvider(resource=Resource.create({"service.name": "genkan-sidecar", "service.namespace": "genkan"}))
            endpoint = otlp_endpoint.rstrip("/") + "/v1/traces"
            provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter(endpoint=endpoint)))
            trace.set_tracer_provider(provider)
            _tracer = trace.get_tracer("genkan_bcp")
        except Exception as err:
            log.warning("traces off: %s", type(err).__name__)
    if pyroscope_address:
        try:
            import pyroscope

            pyroscope.configure(application_name="genkan.sidecar", server_address=pyroscope_address)
        except Exception as err:
            log.warning("profiles off: %s", type(err).__name__)


def span(name: str):
    """A span around a block while tracing is on; a no-op context otherwise."""
    if _tracer is None:
        return contextlib.nullcontext()
    return _tracer.start_as_current_span(name)
