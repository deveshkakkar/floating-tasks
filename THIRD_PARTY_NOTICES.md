# Third-party components

Floating Brain is licensed under the [MIT License](LICENSE). This file records
third-party sources, which retain their own licenses and notices.

| Component | Source | License information |
| --- | --- | --- |
| Spectrum agent skill and its topic files in `floating/.agents/skills/spectrum/` | [photon-hq/skills](https://github.com/photon-hq/skills/tree/main/skills/spectrum), author `photon-hq` | The bundled `SKILL.md` declares `license: MIT`; its declaration and source metadata are preserved. |
| Spectrum TypeScript SDK | [photon-hq/spectrum-ts](https://github.com/photon-hq/spectrum-ts) | MIT; installed as an npm dependency, with the upstream license distributed in the package. |
| Other npm dependencies | Sources and exact versions in `floating/package-lock.json` | Each package retains its own license and notices in its installed distribution. |

When distributing dependency bundles, retain the license and copyright notices
from those packages. When adding third-party code, documentation, fonts, or
artwork, record its origin and applicable terms here. The app icon's provenance
should be confirmed by the maintainer before publishing a release artifact.

## Optional offline transcription

Voice builds use [TinyASR](https://github.com/dkaraush/tinyasr/tree/c2e03f26442ab2e4b9e14c3919a85eede2f86d84) and its en-es-it-pt INT4 model under Apache 2.0. Upstream identifies [YODAS v3](https://huggingface.co/datasets/espnet/yodas3) as the primary training dataset. [Silero VAD](https://github.com/snakers4/silero-vad) is distributed under the MIT license. Both licenses accompany the models in the app's Voice directory.
