# Vendored reolink-aio

- `reolink_aio/`: the reolink-aio **0.22.0** sdist from PyPI
  (`reolink_aio-0.22.0.tar.gz`, sha256 `08850191e7de268692346d52d411dd17c1d69bd9a171410fbcef7e95acafbb89`),
  with **PR #219** (two-way audio: `start_talk`, `send_talk_audio`, `stop_talk`, IMA ADPCM + BcMedia framing)
  applied from `pr219.diff` (sha256 `a2a6d44d26b52220f06f4989cbcd2b8dd8fe540ef8c0f525f2298b9585cc248f`).
- One hunk did not apply verbatim: 0.22.0 has no `media_decoder` import, so
  `from .audio import TalkSession, bcmedia_adpcm_frame` was added after `from . import xmls` by hand.
- `tests/test_contract.py` fails if any private attribute or PR #219 method the sidecar relies on drifts (design §4.6, E12).
- orjson removed (2026-12-18): 3.13.0, its last release, has four advisories with no fix (PYSEC-2026-4403..4406).
  `reolink_aio/_json.py` gives the same three names (`dumps` -> compact UTF-8 bytes, `loads`, `JSONDecodeError`)
  from the standard library; `api.py` and `baichuan/baichuan.py` import from it; orjson dropped from setup.py / PKG-INFO.
- License: MIT (see `reolink_aio/LICENSE`).
