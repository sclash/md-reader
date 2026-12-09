# SVG badge corpus (M5 task 2, ADR-013)

Nine real [shields.io](https://shields.io) badge SVGs, fetched 2026-12-09 from
`https://img.shields.io/badge/<label>-<message>-<color>.svg` (the `stars` badge from
`https://img.shields.io/github/stars/ziglang/zig.svg`). They are the acceptance corpus for the
SVG renderer: the chosen library must draw their **text**, not only the rounded rectangles.

| File | Fetched from | Exercises |
|---|---|---|
| `build-passing-brightgreen.svg` | `badge/build-passing-brightgreen.svg` | rounded `clipPath`, gradient, three `<text>` copies with `textLength` and a `feGaussianBlur` shadow |
| `npm-v1.2.3-blue.svg` | `badge/npm-v1.2.3-blue.svg` | digits and dots in `textLength` |
| `license-MIT-yellow.svg` | `badge/license-MIT-yellow.svg` | mixed case |
| `tests-42pct-green.svg` | `badge/tests-42%25-green.svg` | a literal `%` |
| `chat-on-discord-7289da.svg` | `badge/chat-on%20discord-7289da.svg` | a space, a hex colour |
| `logo-github.svg` | `badge/build-passing-brightgreen?logo=github.svg` | a `<path>` icon next to `<text>` |
| `for-the-badge.svg` | `badge/PRs-welcome-brightgreen?style=for-the-badge.svg` | bold/uppercase text |
| `unicode.svg` | `badge/caf%C3%A9-%E2%98%95-brown.svg` | UTF-8 text (`café`, `☕`) |
| `stars.svg` | `github/stars/ziglang/zig.svg` | bold text, a `<style>` block, and an `<image href="data:image/svg+xml;base64,...">` icon |

The ADR-013 measurements used these files at 1× and 4× against Chromium 158 headless with
`DejaVu Sans` (the font shields.io names in its stack). The dev shell pins that file as
`MDR_SVG_FONT`, separate from the text stack's fontconfig set, so the badge goldens stay
reproducible without changing the existing goldens' fallback chain. Golden tests for the
integrated renderer do not exist yet; when SVG decode lands, these files become the
render/refusal tests and the placeholder fixture can point at them.

License: the SVGs are generated badge images, not source code; the labels and simple-icons
logos belong to their projects. They are kept only as test input.
