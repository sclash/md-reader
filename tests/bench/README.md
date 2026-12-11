# Bench documents

Inputs for `zig build bench` (tools/bench.zig). They are not goldens: `tests/fixtures/*.md` is
rendered by `zig build golden`, and these are too tall for a headless render.

## nixpkgs-readme.md

The AGENTS.md budgets (cold start, frame CPU) are set for a ~50 KB README; the text-pipeline rows
in DESIGN §5 were measured on this file. It is a verbatim copy of `pkgs/README.md` from nixpkgs
(NixOS/nixpkgs at `58d0d3e9d527ca7263be6a45d1f86eacdc700dab`), 58 795 bytes,
sha256 `812fb7322b4b9f0de78222fd6886bac847cfec2557c8f2fb513cb14c3d7d29af`. Pinned here rather than read from the
flake input, so bench numbers stay comparable when nixpkgs moves (user's choice, M1 task 6).

It is distributed under the MIT licence of nixpkgs:

```text
Copyright (c) 2003-2026 Eelco Dolstra and the Nixpkgs/NixOS contributors

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

## images-readme.md

50 412 bytes: the M5 exit's bench with images present. It has an 800×600 four-quadrant PNG
(`width="50%"`), a 64×64 icon and an SVG badge, all base64 `data:` URLs, plus 75 repeated
sections with paragraphs, a table, a code block, an alert and a task list. The data URLs keep it
self-contained because `bench_live` writes its document into `.zig-cache/tmp/<random>/`, where
relative image paths would not resolve.

```sh
zig build bench -Dbench-doc=tests/bench/images-readme.md
```

runs every row on it (cold start, frame CPU and the live open/edit rows); since M5's exit
`-Dbench-doc` feeds the live rows too. The size matches the budget's ~50 KB README so the numbers
stay comparable. The images are generated flat-colour PNG/SVG payloads, not third-party assets
(ADR-072).
