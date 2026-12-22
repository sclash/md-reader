#!/usr/bin/env bash
# Dev-only (never shipped): rebuild `tests/corpus/` from the pinned manifest, or check it.
#
#   tools/fetch_corpus.sh            # fetch every README and its local image assets at the pinned commits
#   tools/fetch_corpus.sh --check    # verify SHA256SUMS and the manifest offline
#   tools/fetch_corpus.sh --index    # rewrite SHA256SUMS and SOURCES.md from the files on disk
#
# The corpus is 33 real READMEs (M5's exit, DESIGN §16). Each entry in MANIFEST.tsv names the
# repository, the commit it was taken at, its slug (the directory under tests/corpus/), its license
# and the path of the README inside the repository. READMEs are stored verbatim at
# tests/corpus/<slug>/README.md; a README's local images are fetched at the same commit into the
# same directory, at the paths the README writes, so they resolve exactly as GitHub renders them.
# Remote images are not mirrored: the corpus check fetches them with `--network` (or shows the
# supported placeholder offline). A root-relative image path (`/images/x.png`) is refused: mdr
# resolves local paths against the document's directory, never a repository root (§18).
#
# Requires `gh` with a GitHub token (`gh auth status`). The corpus is committed, so a normal
# checkout needs no network: `zig build corpus` reads what is here.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
corpus="$root/tests/corpus"
manifest="$corpus/MANIFEST.tsv"
mode=${1:-fetch}
case "$mode" in
  fetch|--check|--index) ;;
  *) echo "usage: $0 [--check|--index]" >&2; exit 2 ;;
esac

urlencode() {
  python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe="/"))' "$1"
}

# Print "href<TAB>source path<TAB>store path" for every local image the README references:
# Markdown inline/reference images, <img src>, and every candidate of srcset. source path is
# relative to the repository root, store path relative to the README's directory. Root-relative
# hrefs exit 1 with a message.
local_images() {
  python3 - "$1" "$2" <<'PY'
import re, sys, urllib.parse
readme = open(sys.argv[1], encoding="utf-8", errors="replace").read()
readme_dir = sys.argv[2]
# Link reference definitions: `[label]: url`, with the destination allowed on the next line
# (OpenSSL's README wraps it), optionally in angle brackets.
lines = readme.splitlines()
defs = {}
for i, line in enumerate(lines):
    m = re.match(r'^\[([^\]]+)\]:\s*(.*)$', line)
    if not m: continue
    rest = m.group(2).strip()
    j = i + 1
    while not rest and j < len(lines):
        rest = lines[j].strip(); j += 1
    dest = re.match(r'<?([^\s>]+)>?', rest)
    if dest: defs[m.group(1).lower()] = dest.group(1)
hrefs = []
hrefs += re.findall(r'!\[[^\]]*\]\(\s*<?([^)\s>]+)', readme)
for m in re.finditer(r'!\[([^\]]*)\]\[([^\]]*)\]', readme):
    label = (m.group(2) or m.group(1)).lower()
    if label in defs: hrefs.append(defs[label])
for m in re.finditer(r'!\[([^\]]+)\](?!\s*[\[(])', readme):
    label = m.group(1).lower()
    if label in defs: hrefs.append(defs[label])
hrefs += re.findall(r'<img[^>]*\ssrc\s*=\s*["\']([^"\']+)', readme, re.I)
for srcset in re.findall(r'srcset\s*=\s*["\']([^"\']+)', readme, re.I):
    for candidate in srcset.split(','):
        fields = candidate.strip().split()
        if fields: hrefs.append(fields[0])
seen = set()
for href in hrefs:
    if re.match(r'^(https?:|data:|//)', href, re.I) or re.match(r'^[a-z][a-z0-9+.-]*:', href, re.I):
        continue
    path = urllib.parse.unquote(href.split('#')[0].split('?')[0])
    if not path:
        continue
    if path.startswith('/'):
        print(f"root-relative image {href!r}: mdr has no repository root to resolve it against", file=sys.stderr)
        sys.exit(1)
    source = path if readme_dir in ("", ".") else f"{readme_dir}/{path}"
    key = (source, path)
    if key in seen:
        continue
    seen.add(key)
    print(f"{href}\t{source}\t{path}")
PY
}

check_asset() {
  python3 - "$1" <<'PY'
import sys
data = open(sys.argv[1], "rb").read(4096)
ok = (data.startswith(b"\x89PNG") or data.startswith(b"\xff\xd8") or data.startswith(b"GIF8")
      or data.startswith(b"BM") or data.startswith(b"<?xml") or b"<svg" in data)
if not ok:
    sys.exit(f"not an image: {sys.argv[1]} ({data[:12]!r})")
PY
}

write_index() {
  python3 - "$corpus" "$manifest" <<'PY'
import hashlib, os, subprocess, sys
corpus, manifest = sys.argv[1], sys.argv[2]
rows = []
for line in open(manifest, encoding="utf-8"):
    if line.startswith("#") or not line.strip(): continue
    repo, sha, slug, license, path = line.rstrip("\n").split("\t")
    rows.append((repo, sha, slug, license, path))
lines = []
out = ["# README corpus (M5 exit)", "",
       "33 real READMEs, stored verbatim from the commits in `MANIFEST.tsv`, with the local images",
       "each one references. `zig build corpus` loads every one, decodes its images, lays it out and",
       "builds the production draw list for every viewport band (see DESIGN §16 and ADR-072).",
       "",
       "The files are test inputs, not shipped code. Each README and image stays under its own",
       "repository's license; `MANIFEST.tsv` records the SPDX expression GitHub reports at the pinned",
       "commit. `SHA256SUMS` pins every byte; `tools/fetch_corpus.sh --check` verifies it offline.",
       "",
       "| Slug | Repository at the pinned commit | License | README | Files | Bytes |",
       "|---|---|---|---|---|---|"]
total_files = total_bytes = 0
for repo, sha, slug, license, path in rows:
    files = []
    for base, _, names in os.walk(os.path.join(corpus, slug)):
        for name in names:
            full = os.path.join(base, name)
            files.append(full)
    size = sum(os.path.getsize(f) for f in files)
    total_files += len(files); total_bytes += size
    out.append(f"| `{slug}` | [{repo}@{sha[:12]}](https://github.com/{repo}/tree/{sha}) | {license} | `{path}` | {len(files)} | {size:,} |")
out += ["", f"Total: {len(rows)} READMEs, {total_files} files, {total_bytes:,} bytes.", "",
        "Known gaps, listed in DESIGN §18: a root-relative image path (`/images/x.png`) is not",
        "resolved against a repository root (no corpus README relies on it); WebP and AVIF are",
        "placeholders and no corpus README uses them (math and Mermaid are supported since M7/M8).", ""]
open(os.path.join(corpus, "SOURCES.md"), "w", encoding="utf-8").write("\n".join(out))
hashes = []
for base, dirs, names in os.walk(corpus):
    dirs.sort(); names.sort()
    for name in names:
        if name in ("SHA256SUMS", "SOURCES.md", "MANIFEST.tsv"): continue
        full = os.path.join(base, name)
        rel = os.path.relpath(full, os.path.dirname(corpus))
        digest = hashlib.sha256(open(full, "rb").read()).hexdigest()
        hashes.append(f"{digest}  {rel}")
open(os.path.join(corpus, "SHA256SUMS"), "w", encoding="utf-8").write("\n".join(hashes) + "\n")
print(f"index: {len(rows)} READMEs, {total_files} files, {total_bytes} bytes")
PY
}

if [ "$mode" = "--check" ]; then
  [ -f "$manifest" ] || { echo "missing $manifest" >&2; exit 1; }
  while IFS=$'\t' read -r repo sha slug license path; do
    [ "${repo#\#}" != "$repo" ] && continue
    [ -n "$repo" ] || continue
    [ -f "$corpus/$slug/README.md" ] || { echo "missing README for $slug" >&2; exit 1; }
  done < "$manifest"
  (cd "$(dirname "$corpus")" && sha256sum -c "$corpus/SHA256SUMS" >/dev/null)
  echo "corpus: manifest and SHA256SUMS agree"
  exit 0
fi
if [ "$mode" = "--index" ]; then
  write_index
  exit 0
fi

command -v gh >/dev/null || { echo "gh is required to fetch the corpus" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "gh is not logged in" >&2; exit 1; }
while IFS=$'\t' read -r repo sha slug license path; do
  [ "${repo#\#}" != "$repo" ] && continue
  [ -n "$repo" ] || continue
  dir="$corpus/$slug"
  mkdir -p "$dir"
  echo "== $slug ($repo@${sha:0:12})"
  gh api "repos/$repo/contents/$(urlencode "$path")?ref=$sha" -H 'Accept: application/vnd.github.raw' > "$dir/README.md"
  # Fetch the local images the README references, at the same commit.
  while IFS=$'\t' read -r href source target; do
    [ -n "$href" ] || continue
    mkdir -p "$dir/$(dirname "$target")"
    gh api "repos/$repo/contents/$(urlencode "$source")?ref=$sha" -H 'Accept: application/vnd.github.raw' > "$dir/$target"
    check_asset "$dir/$target"
    echo "  image $target"
  done < <(local_images "$dir/README.md" "$(dirname "$path")")
done < "$manifest"
write_index
