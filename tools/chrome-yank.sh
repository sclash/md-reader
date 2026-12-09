#!/usr/bin/env bash
# Dev-only (never shipped): what Chromium copies after selecting all of GitHub's HTML for a
# Markdown file (`getSelection().toString()`), the reference `y` matches (src/layout/yank.zig).
# Run it inside `nix develop`; it drops the dev shell's LD_LIBRARY_PATH, which crashes Chromium.
#
#   tools/chrome-yank.sh tests/fixtures/m2-lists.md > tests/reference/m2-lists.yank.txt
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[ $# -eq 1 ] || { echo "usage: $0 file.md" >&2; exit 2; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
"$here/gh-reference.sh" --inject "$here/chrome_yank.js" "$1" > "$work/page.html"
env -u LD_LIBRARY_PATH chromium --headless=new --disable-gpu --user-data-dir="$work/profile" --window-size=900,4000 \
  --dump-dom "file://$work/page.html" 2>/dev/null |
  sed -n 's/.*<pre id="out">\([A-Za-z0-9+/=]*\)<\/pre>.*/\1/p' | base64 -d
