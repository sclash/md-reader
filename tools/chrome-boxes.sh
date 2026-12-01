#!/usr/bin/env bash
# Dev-only (never shipped): Chromium's block boxes and text lines for a Markdown file rendered by
# GitHub (tools/gh-reference.sh), in physical px at 1/64 precision, to compare with our layout.
# Run it inside `nix develop` (the pinned fonts); it drops the dev shell's LD_LIBRARY_PATH, which
# crashes Chromium. --width is the window width in physical px, as `mdr --render-png --width`.
#
#   tools/chrome-boxes.sh [--scale 1.25] [--width 900] [--theme light|dark] file.md
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
scale=1
width=900
theme=light
while [ $# -gt 1 ]; do
  case "$1" in
    --scale) scale=$2; shift 2 ;;
    --width) width=$2; shift 2 ;;
    --theme) theme=$2; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ $# -eq 1 ] || { echo "usage: $0 [--scale S] [--width W] [--theme light|dark] file.md" >&2; exit 2; }
[ -n "${FONTCONFIG_FILE:-}" ] || { echo "run inside nix develop (pinned fonts)" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$here/gh-reference.sh" --theme "$theme" --inject "$here/chrome_boxes.js" "$1" > "$work/page.html"
css_width=$(awk -v w="$width" -v s="$scale" 'BEGIN { printf "%d", w / s + 0.5 }')
env -u LD_LIBRARY_PATH chromium --headless=new --disable-gpu --hide-scrollbars --user-data-dir="$work/profile" \
  --force-device-scale-factor="$scale" --window-size="$css_width,4000" \
  --dump-dom "file://$work/page.html#width=$width" 2>/dev/null |
  sed -n '/<pre id="out">/,/<\/pre>/p' |
  sed -e 's/.*<pre id="out">//' -e 's/<\/pre>.*//' -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g'
