# Third-party components

Genkan server itself is MIT-licensed (see `LICENSE`). It bundles or downloads the following components,
each under its own license.

## Bundled in this repository

| Component | Where | License |
|---|---|---|
| SFace face-recognition model (OpenCV Model Zoo, `face_recognition_sface_2021dec`), converted to Core ML fp16 | `models/SFace_fp16.mlpackage` | Apache-2.0 — `models/NOTICE`, `models/LICENSE-APACHE-2.0.txt` |
| reolink-aio 0.22.0 (starkillerOG) with upstream pull request #219 (two-way audio) applied | `sidecar/vendor/reolink_aio` | MIT — `sidecar/vendor/reolink_aio/LICENSE`, provenance in `sidecar/vendor/PROVENANCE.md` |
| Simulated doorbell stills (synthetic people, generated with FLUX.2 [klein] 4B) | `sim/stills` | Apache-2.0 model; prompts and seeds in `sim/stills/PROVENANCE.json`. No real person is depicted. |

## Downloaded during setup (not in this repository)

| Component | How | License |
|---|---|---|
| go2rtc v1.9.15 (AlexxIT), darwin/arm64 binary | `tools/fetch-go2rtc.sh` (sha256-pinned) | MIT |
| Swift packages: Hummingbird, AsyncHTTPClient and their swift-server / Apple dependencies (SwiftNIO, swift-crypto, swift-log, ...) | `swift build` (versions in `server/Package.resolved`) | Apache-2.0 |
| Python packages for the sidecar (versions in `sidecar/uv.lock`) | `uv sync` | aiohttp (Apache-2.0 AND MIT), aiortsp (LGPL-3.0-or-later, used unmodified as a library), orjson (MPL-2.0 AND (Apache-2.0 OR MIT)), pycryptodomex (BSD-2-Clause / Public Domain), multidict / yarl / frozenlist / aiosignal / propcache (Apache-2.0), aiohappyeyeballs / typing-extensions (PSF-2.0), attrs (MIT), idna (BSD-3-Clause), dpkt (BSD-3-Clause) |
| ffmpeg | Homebrew (`brew install ffmpeg`), installed by you | LGPL-2.1+ / GPL-2+ depending on build |

Development-only Python tools (pytest, pytest-asyncio, ruff, pluggy, iniconfig, packaging, Pygments) are
installed only for `uv run pytest` and are not used by the running server.

"Reolink" is a trademark of its owner. This project is not affiliated with or endorsed by Reolink.
