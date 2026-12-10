import contextlib

from genkan_bcp import telemetry


def test_off_without_collector():
    telemetry.setup(None, None)
    assert telemetry._tracer is None
    assert isinstance(telemetry.span("bcp.talk.open"), contextlib.nullcontext)
