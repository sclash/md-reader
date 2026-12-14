#!/usr/bin/env bash
# Dev-only (never shipped): Mermaid's own rendering of tests/mermaid/*.mmd, the spec our diagram
# layout is compared with (DESIGN §13).
#
#   tools/mermaid-ref.sh [--theme default|dark] [--out dir] file.mmd...
#
# Runs from `nix develop .#refs` (mermaid-cli + Chromium). The GitHub look is `look: classic`
# with dagre's layered layout and Mermaid's 50 px node/rank spacing; the SVG and a white-backed
# PNG are written next to each other (default: zig-out/mermaid/). Keep one diagram per .mmd:
# mermaid-cli writes a single SVG per input and fails when a file contains several.
set -euo pipefail
command -v mmdc >/dev/null || { echo "mermaid-ref: run this in nix develop .#refs" >&2; exit 2; }
theme=default
out=zig-out/mermaid
files=()
while [ $# -gt 0 ]; do
  case "$1" in
    --theme) theme=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    -*) echo "mermaid-ref: unknown option $1" >&2; exit 2 ;;
    *) files+=("$1"); shift ;;
  esac
done
[ ${#files[@]} -gt 0 ] || { echo "usage: $0 [--theme default|dark] [--out dir] file.mmd..." >&2; exit 2; }
case "$theme" in default|dark) ;; *) echo "mermaid-ref: theme must be default or dark" >&2; exit 2 ;; esac
mkdir -p "$out"
cfg=$(mktemp)
trap 'rm -f "$cfg"' EXIT
cat > "$cfg" <<JSON
{
  "theme": "$theme",
  "look": "classic",
  "layout": "dagre",
  "flowchart": { "htmlLabels": true, "curve": "basis", "nodeSpacing": 50, "rankSpacing": 50 }
}
JSON
for f in "${files[@]}"; do
  name=$(basename "$f" .mmd)
  mmdc -i "$f" -o "$out/$name-$theme.svg" -c "$cfg" -b transparent
  mmdc -i "$f" -o "$out/$name-$theme.png" -c "$cfg" -b white
  echo "$out/$name-$theme.svg"
done
