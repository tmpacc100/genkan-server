"""reolink_aio runs on the standard-library json stand-in, not orjson (vendor/PROVENANCE.md, 2026-12-18)."""
import importlib.util

import pytest
from reolink_aio import _json


def test_orjson_is_not_installed():
    assert importlib.util.find_spec("orjson") is None


def test_dumps_is_compact_utf8_bytes_like_orjson():
    assert _json.dumps({"a": [1, "é"], "b": None}) == '{"a":[1,"é"],"b":null}'.encode()


def test_loads_takes_str_bytes_and_memoryview():
    for data in ('{"x": 1}', b'{"x": 1}', bytearray(b'{"x": 1}'), memoryview(b'{"x": 1}')):
        assert _json.loads(data) == {"x": 1}


def test_bad_input_raises_json_decode_error():
    for data in (b"{", b"\xff\xfe{}", "not json"):
        with pytest.raises(_json.JSONDecodeError):
            _json.loads(data)


def test_reolink_modules_import_the_stand_in():
    from reolink_aio import api
    from reolink_aio.baichuan import baichuan

    assert api.json_loads is _json.loads and api.json_dumps is _json.dumps
    assert baichuan.json_loads is _json.loads and api.JSONDecodeError is _json.JSONDecodeError
