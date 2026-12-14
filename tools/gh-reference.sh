#!/usr/bin/env bash
# Dev-only (never shipped): GitHub's own rendering of a Markdown file as a standalone HTML page
# (DESIGN §16), the spec our layout is compared with.
#
#   tools/gh-reference.sh [--theme light|dark] [--refresh] [--inject file.js]
#                         [--mathjax spans.json] file.md > page.html
#
# GitHub's HTML comes from `gh api markdown` (mode gfm) and is cached next to the fixtures in
# tests/reference/<name>.gh.html, so references are reproducible offline and a change on GitHub's
# side shows up as a diff; --refresh fetches it again. <name>.gh.sha256 holds the hash of the
# Markdown that was sent: an edited fixture is fetched again on its own (M2 review). The page wraps it in the pinned
# github-markdown-css (build.zig.zon, extracted by zig into zig-pkg/) plus the GitHub.com overrides
# of ADR-025, inside the `.markdown-body` wrapper of the stylesheet's readme (980 px max, 45 px
# padding, 15 px below 768 px). --inject appends a script (tools/chrome-boxes.sh uses it).
# --mathjax renders the math: the API's <math-renderer> text is Markdown-unescaped (not TeX), so
# spans.json — tools/math_spans.zig's exact TeX from our parser, in document order — replaces it,
# typeset by the pinned MathJax (MDR_MATHJAX_DIR and MDR_MATHJAX_FONTS, dev shell; ADR-079).
# Open the page in a Chromium started from `nix develop` so it uses the pinned fonts.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
theme=light
refresh=0
inject=
mathjax=
while [ $# -gt 1 ]; do
  case "$1" in
    --theme) theme=$2; shift 2 ;;
    --refresh) refresh=1; shift ;;
    --inject) inject=$2; shift 2 ;;
    --mathjax) mathjax=$2; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ $# -eq 1 ] || { echo "usage: $0 [--theme light|dark] [--refresh] [--inject file.js] [--mathjax spans.json] file.md" >&2; exit 2; }
if [ -n "$mathjax" ]; then
  : "${MDR_MATHJAX_DIR:?gh-reference: --mathjax needs the dev shell's MDR_MATHJAX_DIR}"
  : "${MDR_MATHJAX_FONTS:?gh-reference: --mathjax needs the dev shell's MDR_MATHJAX_FONTS}"
  [ -f "$mathjax" ] || { echo "gh-reference: no math spans file $mathjax" >&2; exit 2; }
fi
md=$1
case "$theme" in
  light) canvas='#ffffff'; danger_muted='#ffebe9' ;;
  dark) canvas='#0d1117'; danger_muted='#f851491a' ;;
  *) echo "theme must be light or dark" >&2; exit 2 ;;
esac
css=$(ls "$root"/zig-pkg/*/github-markdown-"$theme".css 2>/dev/null | head -n1)
[ -n "$css" ] || { echo "pinned CSS not found under zig-pkg/: run zig build once" >&2; exit 1; }
cache="$root/tests/reference/$(basename "$md" .md).gh.html"
mkdir -p "$(dirname "$cache")"
sent=$(mktemp)
trap 'rm -f "$sent"' EXIT
# Only mode=gfm has task lists, alerts and GitHub's footnotes markup, but it is the comment
# renderer: every soft break becomes <br>. A README renders soft breaks as spaces. So each real
# hard break (2+ trailing spaces or a trailing backslash, before a non-blank line, outside fences,
# not on a heading or table row) is first rewritten as a literal <br>; then every <br> GitHub puts
# at a line end is a soft break and goes back to a newline. Fixtures must stay inside that rule.
awk '
  function flush(next_line,   l) {
    l = held
    if (!in_fence && l !~ /^ {0,3}(#|\|)/ && next_line !~ /^[ >]*$/ && (l ~ /  +$/ || l ~ /[^\\]\\$/)) {
      sub(/( +|\\)$/, "<br>", l)
    }
    print l
  }
  {
    if (NR > 1) flush($0)
    if (match(held, /^ {0,3}(```+|~~~+)/)) in_fence = !in_fence
    held = $0
  }
  END { if (NR > 0) flush("") }
' "$md" > "$sent"
hash=$(sha256sum < "$sent" | cut -d' ' -f1)
stamp="${cache%.html}.sha256"
if [ "$refresh" = 1 ] || [ ! -f "$cache" ] || [ "$(cat "$stamp" 2>/dev/null)" != "$hash" ]; then
  gh api markdown -f mode=gfm -F text=@"$sent" | sed -e 's/<br>$//' > "$cache.tmp"
  mv "$cache.tmp" "$cache"
  printf '%s\n' "$hash" > "$stamp"
fi
cat <<EOF
<!doctype html>
<html data-a11y-link-underlines="true" data-color-mode="$theme">
<head>
<meta charset="utf-8">
<style>
$(cat "$css")
/* ADR-025: GitHub.com overrides of the pinned stylesheet. */
.markdown-body { --bgColor-danger-muted: $danger_muted; }
.markdown-body a { text-decoration: underline; }
.markdown-body hr { height: 1px; }
.markdown-body g-emoji { font-size: 1.25em; }
/* Primer's .sr-only (GitHub.com): the footnotes section's "Footnotes" heading is for screen readers only. */
.sr-only { position: absolute; width: 1px; height: 1px; padding: 0; overflow: hidden; clip: rect(0, 0, 0, 0); word-wrap: normal; border: 0; }
/* The readme's wrapper; the page is the window. */
html, body { margin: 0; background-color: $canvas; }
.markdown-body { box-sizing: border-box; min-width: 200px; max-width: 980px; margin: 0 auto; padding: 45px; }
@media (max-width: 767px) { .markdown-body { padding: 15px; } }
</style>
</head>
<body>
<article class="markdown-body">
$(cat "$cache")
</article>
EOF
if [ -n "$inject" ]; then
  printf '<script>\n%s\n</script>\n' "$(cat "$inject")"
fi
if [ -n "$mathjax" ]; then
  # The config and the spans must exist before tex-svg.js starts; the renderer polls for startup.
  printf '<script>\n'
  printf 'window.MathJax = { startup: { typeset: false }, options: { menuOptions: { settings: { enrich: false, speech: false, braille: false } } }, loader: { paths: { fonts: "file://%s" } }, svg: { fontCache: "local" } };\n' "$MDR_MATHJAX_FONTS"
  printf 'window.MDR_MATH_SPANS = '
  cat "$mathjax"
  printf ';\n</script>\n'
  printf '<script src="file://%s/tex-svg.js"></script>\n' "$MDR_MATHJAX_DIR"
  printf '<script src="file://%s/tools/mathjax_render.js"></script>\n' "$root"
fi
printf '</body>\n</html>\n'
