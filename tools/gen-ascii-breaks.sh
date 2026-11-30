#!/usr/bin/env bash
# Dev-only (never shipped): regenerates src/text/ascii_breaks.zig, Chromium's line-break decision
# for every pair of printable ASCII characters (DESIGN §5). Needs `chromium` in PATH. Run it when
# Chrome's line breaking changes, then inspect the diff:
#
#   tools/gen-ascii-breaks.sh > src/text/ascii_breaks.zig
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
version=$(chromium --version 2>/dev/null | awk '{print $2}')
profile=$(mktemp -d)
trap 'rm -rf "$profile"' EXIT
chromium --headless=new --disable-gpu --user-data-dir="$profile" --virtual-time-budget=60000 \
  --dump-dom "file://$here/ascii_breaks.html" 2>/dev/null |
  sed -n '/<pre id="out">/,/<\/pre>/p' |
  sed -e 's/.*<pre id="out">//' -e 's/<\/pre>.*//' \
      -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&quot;/"/g' -e 's/&amp;/\&/g' |
  sed -e '${/^$/d;}' -e "s/CHROMIUM_VERSION/$version/"
