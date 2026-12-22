# Images

Images are rendered as atomic inline boxes with reserved layout space, placeholder/broken states, GPU textures, and live local-file watching.

## Sources

| Form | Behavior |
|---|---|
| Relative local path (`assets/logo.png`) | Resolved against the document's directory; query/fragment dropped; `%XX` decoded |
| Root-relative path (`/images/x.png`) | Resolved against the nearest enclosing git repository root (`.git`), or filesystem `/` outside a repository (GitHub's meaning) |
| `file:` URL | Absolute (`file:/a/b`, `file:///a/b`, `file://localhost/a/b`) or relative (`file:a.png`); other hosts refused |
| `data:` URL | Must be base64-encoded (`;base64` anywhere in metadata); raw/percent data URLs become placeholders |
| `http:` / `https:` | Fetched by default (bounded pool, disk cache); `:set remoteimages=off` disables fetching |
| `//host/path` | Fetched as `https://host/path` |

Remote image cache: `$XDG_CACHE_HOME/mdr/img` (or `~/.cache/mdr/img`), 512 MiB / 16 384 files, LRU by mtime. Cached entries remember `ETag` and `Last-Modified` and revalidate with conditional GETs: `304` reuses cached bytes, `200` replaces them, and network errors/timeouts serve cached bytes for offline rendering. HTTP status errors are reported as missing.

## Sizing

- HTML `width`/`height` attributes win: CSS px (`500`, `500px`) or whole percent (`50%`, capped at 100%).
- Missing dimensions come from the intrinsic ratio.
- `max-width: 100%` caps the box at the content width while keeping the ratio.
- An image with no known size yet is measured from its label (alt text, source, reason) plus 6 px padding, so no arbitrary default size is used.

## Formats and decoding

- PNG, JPEG, GIF (first frame only; animated GIFs don't animate), BMP, and SVG (vendored lunasvg 3.5.0)
- WebP and AVIF render as `undecodable` placeholders
- EXIF orientation is ignored (stb does not apply it)
- Between `image_pixels_max` (64 MP) and a 2× hard cap, images are downscaled on decode; past the cap they are refused (`undecodable`)
- SVG filters (`feGaussianBlur`) are unsupported and dropped; nested `data:image/svg+xml` `<image>` icons stay blank; colour emoji in SVG text need a monochrome face
- Images are rasterized at intrinsic pixel size and scaled by the GPU; they are not re-rasterized per display scale

## Placeholders and broken images

- Pending/unready and `remoteimages=off` images show a GitHub-like bordered box: 1 px `border_default`, `bg_muted` fill, 6 px radius, centered alt text in `fg_default` and source/host in `fg_muted`.
- Missing or undecodable images use the same box with a danger-coloured border and a short reason (`missing`, `undecodable`). Using the image's hint shows the reason on the status line.
- A drawable image replaces the placeholder and label with the GPU texture over the same reserved box.
- A reserved image is a U+FFFC atomic placeholder in the paragraph; `y` copies the alt text in its place. Search sees the placeholder, not the alt text.

## Theme-only images

`#gh-dark-mode-only` / `#gh-light-mode-only` at the end of an image URL hides the image at the other scheme. The plan entry becomes `hidden`; layout emits no box or label, and the source is neither fetched nor decoded. `<picture><source media>` and the suffix compose.

## Live watching

Local image files of the shown plan (first 32 images per document) are watched. Saving the file drops the decoded bitmap and GPU texture and re-decodes it; deleting it shows the missing placeholder. A per-entry revision rejects decodes already in flight for old bytes and keeps those pixels out of the shared cache.

## Hints

- Standalone image: `f` opens its source with the desktop handler; `yf` copies its href.
- Image inside a link: the hint follows the link instead.

## Limits

- At most `limits.document_images_max` (1 024) images per document are resolved; later ones stay pending placeholders with a logged warning.
- `image_encoded_bytes_max` = 32 MiB, `image_pixels_max` = 64 MP
- Decoded bitmap cache and GPU texture cache are each 256 MiB LRU.
