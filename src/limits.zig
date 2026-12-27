//! Every capacity limit in mdr, as comptime constants (DESIGN §3). Starting values: tune them
//! with measurements, and record the reason in DESIGN §3 when you change one.
//!
//! Hitting a limit is an explicit, user-visible error (banner/toast), never silent growth.
//! Nothing else in the program may hardcode a capacity: import it from here.
const std = @import("std");

const KiB: u64 = 1024;
const MiB: u64 = 1024 * KiB;

// Documents, windows, tabs.
pub const docs_max: u32 = 64;
pub const windows_max: u32 = 16;
pub const tabs_per_window_max: u32 = 64;
/// A view's jumplist (Vim's JUMPLISTSIZE): 32 B an entry, 3.2 KB a view; a full list drops its
/// oldest entry (Vim's way, not an error).
pub const jumplist_entries_max: u32 = 100;
/// A view's lowercase marks (`m{a-z}` / `'{a-z}`): Vim's 26.
/// M4 task 7: a mark is `{doc, scroll_anchor.Anchor}`; `:marks` lists them (ADR-065).
pub const marks_max: u32 = 26;
/// `gO` collects at most the first this many headings of a document (one row each; more is a
/// status-line note, never silent growth).
pub const outline_entries_max: u32 = 128;
/// `gO` composes at most this many filtered rows (the rows fit `layout.status.listing_bytes_max`).
pub const outline_rows_max: u32 = 128;
/// One heading's text kept for fuzzy matching and the overlay, cut with "…" past this.
pub const outline_text_bytes_max: u32 = 96;
/// Layouts one document keeps at once (ADR-060): a lane per window that shows it, each at that
/// window's width and scale. A lane reserves its layout arena when first laid out, not before.
pub const layout_lanes_max: u32 = windows_max;
/// Larger files are refused with a message.
pub const doc_bytes_max: u64 = 32 * MiB;

// Input.
/// Bytes typed after `:` (or `/`, `?`). M4's `:e {path}` takes a path relative to the document's
/// directory, and 256 B holds a deep relative path with room to spare (tab completion means
/// long ones aren't typed in full). A key past the limit is dropped with a message.
pub const command_line_bytes_max: u32 = 256;
/// The config file (`$XDG_CONFIG_HOME/mdr/config.toml`, DESIGN §9, ADR-095): 64 KiB is far more
/// than a full keymap, custom palettes and font stacks. A larger file is ignored with a message.
pub const config_bytes_max: u32 = 64 * 1024;
/// One config line (`config.toml` is read as bounded TOML, not Vim lines): a key/value, array
/// or table header. 1 KiB holds every valid line this schema emits; a longer line is refused
/// with a diagnostic.
pub const config_line_bytes_max: u32 = 1024;
/// Longest logical statement after joining a multiline array (a single-line statement is
/// already bounded by `config_line_bytes_max`); covers `font_families_max` quoted names.
pub const config_statement_bytes_max: u32 = 4 * 1024;
/// Segments in one `[a.b.c]` table header, e.g. `themes.default.light`; a deeper header is
/// refused with a diagnostic, never silently truncated.
pub const config_table_segments_max: u32 = 8;
/// Named custom themes one config file may define (`[themes.<name>]`). More are refused with a
/// diagnostic.
pub const config_themes_max: u32 = 8;
/// Token overrides one theme variant may set (`[themes.<name>.light]`, `.dark`). Past it the
/// extra overrides are refused with a diagnostic.
pub const config_theme_overrides_max: u32 = 256;
/// Bytes of one custom theme name (`[A-Za-z0-9_-]`). A longer name is refused with a diagnostic.
pub const config_theme_name_bytes_max: u32 = 32;
/// Key mappings from the config (`[keymap]`, ADR-095). A full personal keymap fits in 64;
/// the 65th is refused with a message.
pub const keymap_entries_max: u32 = 64;
/// Keys in a mapping's left-hand side (a normal-mode key sequence, e.g. `gg`, `<Space>t`).
pub const keymap_lhs_keys_max: u32 = 4;
/// Keys in a mapping's right-hand side (a key sequence fed as input, e.g. `:set bg=dark<CR>`).
pub const keymap_rhs_keys_max: u32 = 32;
/// The largest vim count (`99999j`). Digits past it saturate: Vim itself takes counts up to
/// 2^31, but no motion in a reader moves further than the document, so a larger count changes
/// nothing except overflow risk downstream.
pub const vim_count_max: u32 = 99_999;
/// Search matches kept per view (`layout/search.zig`), 12 B each: 768 KiB, touched only as far
/// as a search fills it. "e" in the 49 KB README is ≈ 4 500 matches, in 200 KB ≈ 18 000. Past it
/// the title says "65536+ matches" and the matches after it aren't highlighted or reached by `n`.
pub const search_matches_max: u32 = 65_536;
/// Hint targets labelled at once (M4 task 3, `f`/`F`/`yf`): the visible links, footnote refs,
/// back-links and code blocks. A 4K screen at 1× holds ≈ 90 body lines; a link-dense README
/// (a table of contents) has ≈ 5 links per line, ≈ 450. Past it, the targets after the limit get
/// no label and the title says so. 1 024 labels of the 17-letter alphabet are ≤ 3 keys long.
pub const hint_targets_max: u32 = 1024;
/// Bytes one yank puts on the clipboard (a code block, a link; task 4's selections): a
/// document's size, so any code block fits. Reserved, touched only as far as a yank fills it.
pub const clipboard_bytes_max: u32 = doc_bytes_max;
/// Scroll containers (wide tables and code) a view keeps scrolled sideways at once (M4 task 3b).
/// Each is one you entered h-scroll mode on and left scrolled, so a reading session rarely holds
/// more than a handful. Past it, the oldest one not in h-scroll mode snaps back to its start, with
/// a log line (the shed policy).
pub const hscroll_blocks_max: u32 = 64;
/// `:set zoom=` and `C-+`/`C--` stay within this range (a factor on the display scale).
pub const zoom_min: f32 = 0.5;
pub const zoom_max: f32 = 3;

/// One argument for the desktop's handler (`xdg-open`, M4 task 6b): a link's URL, or a local
/// file's absolute path (the longest path is `std.fs.max_path_bytes` − 1). A longer one is
/// refused with a message. Fixed, so following a link allocates nothing.
pub const open_argument_bytes_max: u32 = std.fs.max_path_bytes;

// Live update.
/// Connections the IPC server holds at once (DESIGN §8). One more is told "too many clients"
/// and closed.
pub const ipc_clients_max: u32 = 16;
/// One wire-protocol frame, length field included (DESIGN §8): a whole document in a `BUFFER`
/// plus room for its path and header. A bigger length is refused before its bytes are read.
pub const ipc_frame_bytes_max: u64 = doc_bytes_max + 4 * KiB;
/// A path in a frame (`std.fs.max_path_bytes` − 1, so it fits with a sentinel).
pub const ipc_path_bytes_max: u32 = std.fs.max_path_bytes - 1;
/// IPC thread → UI requests (OPEN, FOCUS) between two UI wakes, ≈ 4 KiB each. A full ring
/// answers the client "busy" (shed at the edge: the client may retry).
pub const ipc_requests_ring_capacity: u32 = 64;
/// Receive-buffer bytes a client slot keeps touched after its connection closes. Each slot
/// reserves `ipc_frame_bytes_max` of address space; a `BUFFER` stream touches only its size.
pub const ipc_client_retain_bytes: u64 = 256 * KiB;
/// How long the CLI waits for a starting instance to listen, or for a reply after its frames.
pub const ipc_hand_off_timeout_ms: u32 = 2000;
/// The instance's identity record in the lock file (DESIGN §8): magic, format, version,
/// executable identity and config fingerprint. Fixed size, so `readContents` can require the
/// whole record and refuse a longer one. 115 B fits with room for a longer version later.
pub const ipc_state_bytes_max: u32 = 256;
/// How long a new instance waits for a stale one to hand over after asking it to quit.
pub const ipc_replace_timeout_ms: u32 = 2000;
/// How long it waits after sending SIGTERM for the stale process to drop the lock.
pub const ipc_replace_term_ms: u32 = 500;
/// The CLI's buffer for the instance's reply to a hand-off (`ERROR` texts are short).
pub const ipc_hand_off_reply_bytes: u32 = 4096;
/// An `ERROR` frame's text from the server; a longer message is cut.
pub const ipc_error_text_bytes: u32 = 256;
/// Ring capacities must be powers of two (index = position & mask).
pub const job_ring_capacity: u32 = 256;
pub const result_ring_capacity: u32 = 256;
/// Worker threads, fixed at startup: min(this, cores − 1), at least 1 (DESIGN §2). Parses run one
/// at a time anyway (ADR-037's cmark mutex); more workers pay off once highlight, math and image
/// jobs exist (M6+).
pub const workers_max: u32 = 4;
/// Local image files watched per document (M5 task 5): the first N local images of its shown
/// plan; the rest are not watched live (the app logs it once per plan).
pub const image_watches_per_doc_max: u32 = 32;
/// Config files watched live: `config.toml` and, when it is a symlink, its resolved target.
pub const config_watches_max: u32 = 2;
/// (directory watch, name) → document or image entries: one per open document plus its watched
/// local images, plus the config file (and its resolved target).
pub const watches_max: u32 = docs_max * (1 + image_watches_per_doc_max) + config_watches_max;
/// Watcher → UI raw events between two UI wakes. A save is 2–3 events; past it the watcher
/// sheds events and the UI reloads every document (ADR-039).
pub const watch_events_ring_capacity: u32 = 1024;
/// One inotify `read`: ≈ 60 events with short names (16 B header + name padded to 16–32 B).
pub const watcher_read_bytes: u32 = 4096;
/// Parse-arena bytes a worker keeps touched between parses, so re-parsing a document while the
/// user types faults no pages (a 200 KB document expands ≈ 17.6× ≈ 3.5 MiB). Above it the pages
/// go back to the OS: one pathological parse doesn't pin 2 GiB.
pub const parse_arena_retain_bytes: u64 = 64 * MiB;
/// Incremental reparse (ADR-044): extensions of the window, each by one top-level block on each
/// side that needs it, before a full parse is cheaper.
pub const reparse_rounds_max: u32 = 8;
/// Below this, garbage in a generation's strings arena never asks for a full parse.
pub const reparse_strings_slack_bytes: u64 = 64 * KiB;
/// The definitions' prelude is parsed with every window: past this, a full parse costs less.
pub const reparse_prelude_bytes_max: u64 = 64 * KiB;

// Text.
/// Side of each square glyph atlas: R8 (masks) and RGBA8 (colour emoji). No growth, LRU eviction.
pub const glyph_atlas_px: u32 = 2048;
/// Dirty rectangles one atlas page reports per frame: one per shelf band, and bands are multiples
/// of 4 px tall (`text.atlas`), so a page has at most `glyph_atlas_px / 4` of them.
pub const atlas_dirty_rects_max: u32 = glyph_atlas_px / 4;
/// Time one window frame may spend rasterising glyphs it meets for the first time (M3 task 7a,
/// the user's choice). The rest are drawn by the frames right after it; ≈ 2 ms leaves the frame's
/// other work (build + submit, p99 ≈ 0.5–1 ms at 4K) within the 4 ms frame budget (AGENTS.md).
pub const frame_raster_ns_max: u64 = 2 * std.time.ns_per_ms;
/// Glyphs one raster job takes to a worker (M3 task 7b): ≈ 0.5 ms of 16 px CJK (≈ 15 µs each),
/// so a screen's misses spread over every worker. A parse never waits for a whole job: workers
/// look at the parse ring before every glyph.
pub const raster_batch_glyphs: u32 = 32;
/// Raster jobs in flight at once: a fixed pool, and the raster rings hold all of it. 64 × 32 =
/// 2 048 glyphs, about one 1080p screen of distinct CJK ideographs.
pub const raster_batches: u32 = 64;
/// Bitmap bytes one raster job brings back: 2 KiB a glyph (a 32 px ideograph ≈ 1.1 KiB; a 40 px
/// colour emoji, 6.4 KiB, fits beside smaller ones). A glyph that doesn't fit goes back undone
/// and is met again by the next frame. 64 × 64 KiB = 4 MiB, reserved, committed on touch.
pub const raster_batch_bytes: u32 = raster_batch_glyphs * 2 * 1024;
/// Glyphs queued for or rasterising on the workers.
pub const raster_in_flight_max: u32 = raster_batch_glyphs * raster_batches;
/// Raster jobs a prefetch leaves free for the frames' own misses (M3 task 7b-2): 16 × 32 = 512
/// glyphs, ≈ 4 lines of new CJK at 4K 1×, which a frame met while prefetch runs can always send.
pub const raster_batches_frame_reserve: u32 = 16;
/// Glyphs one atlas indexes. A 16 px Latin glyph takes ≈ 11×18 px with its gutter, so a full R8
/// atlas holds ≈ 21 k of them; 32 k leaves room for small glyphs (punctuation, sub/superscripts).
pub const glyph_atlas_entries: u32 = 32_768;
/// Largest glyph bitmap side. Bigger glyphs (h1 at 2× scale is 64 px, a display integral ≈ 3 em)
/// fail with an explicit error instead of filling the atlas with one glyph.
pub const glyph_bitmap_px_max: u32 = 512;
pub const shape_cache_entries: u32 = 65_536;
/// Hinted advances cached for 1× layout (ADR-031): one per (face, pixel size, glyph). A Latin
/// document uses a few hundred (≈ 95 ASCII glyphs × the faces and sizes it shows); 8 k entries
/// (128 KiB of slots) leave room for CJK text. A full cache clears itself (`AdvanceCache.put`).
pub const hinted_advances_max: u32 = 8192;
/// Distinct font faces mdr can name: 10 primaries (body and mono × 4 styles, emoji, math) plus
/// fontconfig's trimmed fallback chain for the body stack (176 faces in the dev shell, 172 on a
/// full NixOS desktop). Faces past the cap are dropped with a warning; what only they cover
/// renders as tofu.
pub const font_faces_max: u32 = 512;
/// Family names in one font role's stack (`[fonts]` `body`/`mono`/`emoji`/`math`). Past this
/// the extra names are refused with a diagnostic.
pub const font_families_max: u32 = 16;
/// Bytes of one configured font family name. A longer name is refused with a diagnostic.
pub const font_family_bytes_max: u32 = 128;
/// Longest text HarfBuzz shapes in one call. Longer items are split at a grapheme boundary.
pub const shape_item_bytes_max: u32 = 4096;
/// Glyphs one shaped word may produce (some scripts decompose a character into several glyphs).
pub const shape_glyphs_max: u32 = 2 * shape_item_bytes_max;
/// Shape cache ring: header + text + 24 B per glyph, ≈ 300 B for an average Latin word, so ≈ 28 k
/// words. The 57 KB nixpkgs README needs 2 567 entries, 0.75 MiB (measured). Reserved, committed on touch.
pub const shape_cache_bytes: u64 = 8 * MiB;

// Math (DESIGN §12).
/// MATH-table variants one glyph may report (a font's chain of larger sizes: < 10 in practice).
pub const math_variants_max: u32 = 32;
/// Parts of one MATH-table glyph assembly (a bracket's extension pieces: ≈ 3–7).
pub const math_parts_max: u32 = 32;
/// Nodes (atoms, groups, scripts) one parsed expression may hold. A README's inline formula is
/// a handful; `\begin{aligned}` with hundreds of rows is M7b. Past it the expression renders as
/// its TeX source (the error path), never silently truncated.
pub const math_nodes_max: u32 = 4096;
/// Glyph/rule items one expression's box tree flattens to. A glyph is one item; the bound is
/// generous for a display formula (fractions, radicals, big delimiters) at script sizes.
pub const math_items_max: u32 = 8192;
/// Recursion depth of the parser and the box layout (`\frac{\frac{…}}`, nested radicals). Past
/// it the expression is an error, so a pathological input can't exhaust the stack.
pub const math_depth_max: u32 = 64;
/// Bytes of one expression's TeX (inline or display). Longer input is refused (its source still
/// shows in the caution colour), never silently truncated.
pub const math_tex_bytes_max: u32 = 16 * 1024;
/// `\newcommand` definitions one expression may hold (`\def`, `\renewcommand` and
/// `\providecommand` share the table). TeX treats them as global for the expression.
pub const math_macros_max: u32 = 32;
/// Bytes of one macro's stored body (the replacement text, `#1` placeholders included).
pub const math_macro_body_max: u32 = 256;
/// A macro name (without the backslash) is at most this long; longer is a parse error.
pub const math_macro_name_max: u32 = 31;
/// The expression's expanded text pool: the source copied at offset 0, then every macro expansion
/// appended. Parser nodes and layout both address this one buffer, so an expanded run's offsets
/// stay valid after `parse` returns. Past it the expression is `TooComplex`.
pub const math_text_bytes_max: u32 = 32 * 1024;
/// Nested macro expansions (`\a` expanding to `\a` stops here): a cycle is a `TooComplex` error.
pub const math_macro_depth_max: u32 = 8;
/// Cells of one aligned/matrix/array environment (rows × columns), and its row cap. More is
/// `TooComplex`.
pub const math_env_cells_max: u32 = 256;
/// Columns of one environment; the array alignment spec has one entry per column.
pub const math_env_columns_max: u32 = 16;

// Markdown parse (cmark-gfm).
/// Address space reserved for one parse arena (cmark's nodes, buffers and maps; DESIGN §3).
/// An exhausted arena is a clean `error.ArenaCapacity` from `md.cmark.parse` (longjmp fault
/// model, ADR-023): cmark never checks its allocator, so this is the explicit "document too
/// complex" limit. Sized for realistic documents: the bench probes measure 17.6x for the
/// 57 KB README and up to 328 arena bytes per source byte for pathological input (dense
/// tables); 2 GiB parses a 32 MiB prose document (~560 MiB) with headroom, and refuses
/// pathological ones past ~6 MiB. Reserved with MAP_NORESERVE: only touched pages commit.
pub const parse_arena_bytes: u64 = 2 * 1024 * MiB;

// Markdown IR (the SoA document the bridge builds; DESIGN §4.4).
/// Address space for one IR arena: blocks, runs, links and the side tables (MultiArrayLists,
/// grown geometrically, ≤ 2× final). Sized for a 32 MiB prose document (~250 MiB) with room.
pub const ir_arena_bytes: u64 = 1 * 1024 * MiB;
/// Text copies (cmark unescapes entities and drops escapes, so literals are not source slices):
/// run text, link hrefs/titles, code info, footnote labels. A 32 MiB source copies ≤ 32 MiB.
pub const ir_strings_bytes: u64 = 64 * MiB;
/// Explicit count caps; hitting one is `error.DocumentTooComplex`, never silent growth. The
/// densest accepted source (~12 MiB of 3-byte paragraphs, refused past that by the parse arena)
/// stays well under these. Side tables are bounded by `ir_blocks_max`.
pub const ir_blocks_max: u32 = 8_000_000;
pub const ir_runs_max: u32 = 16_000_000;
pub const ir_links_max: u32 = 2_000_000;
pub const ir_headings_max: u32 = 512_000;
/// Leading YAML frontmatter (the metadata card): bytes, lines and entries. Absent, malformed,
/// unclosed or over-limit frontmatter falls back to ordinary Markdown; never truncation.
pub const frontmatter_bytes_max: u32 = 64 * 1024;
pub const frontmatter_lines_max: u32 = 512;
pub const frontmatter_entries_max: u32 = 128;
/// Nested YAML collections and total nodes (including the pretty-printed output buffer) in the
/// frontmatter scanner; over-limit blocks fall back to ordinary Markdown.
pub const frontmatter_depth_max: u32 = 16;
pub const frontmatter_nodes_max: u32 = 1024;
pub const frontmatter_output_bytes_max: u32 = 256 * 1024;
/// The HTML subset (DESIGN §14): attributes kept per tag (the rest are dropped; HTML keeps the
/// first of a duplicate too), and open elements the bridge nests before it treats the rest as
/// siblings (well-formed READMEs are ≤ 10 deep; a pathological nest is cut, not an error).
pub const html_attrs_max: u32 = 16;
pub const html_depth_max: u32 = 64;
/// `<picture>` sources kept per image, and `<details>` blocks a view remembers a toggle for
/// (past it, the rest use their `open` attribute). More sources is a status-free cut (the later
/// ones never win), more details are laid out at their default.
pub const image_sources_max: u32 = 8;
pub const details_max: u32 = 256;

// Images.
pub const image_cache_bytes: u64 = 256 * MiB;
pub const gpu_texture_bytes: u64 = 256 * MiB;
pub const image_encoded_bytes_max: u64 = 32 * MiB;
/// Longest value kept for a remote image's `ETag` or `Last-Modified` response header (and sent
/// back as `If-None-Match` / `If-Modified-Since`); a longer validator is not stored.
pub const image_validator_bytes_max: u32 = 256;
/// Larger images are downscaled on decode.
pub const image_pixels_max: u64 = 64_000_000;
/// Slots in the decoded-image and GPU-texture LRU caches (`image/cache.zig`): 512 × ≈ 40 B = 20 KB
/// a cache. A 256 MiB budget averages 512 KiB an image; a 4K screenshot (8 MB) still leaves room
/// for ~30 neighbours, and a full table evicts its least recently used entry (M5 task 1a).
pub const image_cache_entries_max: u32 = 512;
/// Images one document resolves and decodes (M5 task 1c). Past it the rest stay pending
/// placeholders and the app logs one warning: a limit is never silent. 1 024 entries × ≈ 24 B a
/// document (64 slots reserve ≈ 1.5 MiB in all); a README gallery is far below it.
pub const document_images_max: u32 = 1024;
/// Image decode jobs the workers hold at once (M5 task 1c): 64 jobs × ≈ 64 B = 4 KiB of metadata.
/// The app fills free slots as results come back, so a 1 000-image document can't grow a queue.
pub const image_jobs_max: u32 = 64;
/// A remote image URL longer than this is refused (DESIGN §14). 8 KiB holds every badge and
/// screenshot URL met so far, including shields.io's encoded parameters; the URL is copied once
/// per job into a worker stack buffer.
pub const image_url_bytes_max: u32 = 8192;
/// The HTTP fetch budget per remote image (DESIGN §14): DNS, connect, TLS, headers and body share
/// it. The fetch runs as two concurrent tasks (the request and a timer, `image/remote.zig`), so a
/// server that accepts and never answers costs one worker for ten seconds, not forever.
pub const image_fetch_timeout_ns: u64 = 10 * std.time.ns_per_s;
/// Threads that fetch and decode remote images, separate from the parse/raster workers (DESIGN
/// §14's four fetch workers): a hung network then ties up only these, and a live edit still gets a
/// worker at once. Four idle threads wait on one futex, so idle CPU stays 0 %.
pub const image_fetch_workers_max: u32 = 4;
/// Redirects followed per remote image; a longer chain is a broken source.
pub const image_fetch_redirects_max: u8 = 5;
/// The remote-image disk cache (`$XDG_CACHE_HOME/mdr/img`): least-recently-used files are deleted
/// after a fetch until the directory fits. 512 MiB holds a few hundred README screenshots.
pub const image_disk_cache_bytes: u64 = 512 * MiB;
/// Files the disk cache may hold; a directory of tiny files is not allowed to make pruning (one
/// directory scan per successful fetch) unbounded. Past it the oldest files are deleted too.
pub const image_disk_cache_files_max: u32 = 16_384;
/// Bytes of one image upload tile (`platform/quad.zig`): a 16 MiB transfer buffer is mapped with
/// `cycle = true` and holds one tile, so a 64 MP image is uploaded in a handful of copy calls
/// without reserving its 256 MiB a second time. Host-visible memory is touched as far as used.
pub const image_upload_bytes: u32 = 16 * MiB;
/// Frames a released image texture is kept before `SDL_ReleaseGPUTexture`: SDL's default is two
/// frames in flight, so the third frame after the retire can no longer sample it. A frame may
/// still be recording when a cache eviction retires a texture it has already collected.
pub const image_texture_grace_frames: u32 = 3;
/// Deferred texture releases held at once: a power of two above three frames of worst-case churn
/// (a 1 024-image view creating one texture each, plus the 512 entries a put can evict, times the
/// 3-frame grace = 4 608). When full anyway, the manager waits for the GPU and releases
/// everything (the explicit shed policy: a stall, never unbounded growth). 8 192 × 16 B = 128 KiB.
pub const image_texture_releases_max: u32 = 8192;
/// SVG decode guards (ADR-013). lunasvg parses into C++ heap objects and has no caps of its own, so
/// `image/svg.zig` refuses these before it is handed the bytes: a badge is ≈ 1.5 KiB and a logo
/// < 10 KiB, while each cap stops a known pathological input (4 MiB encoded, 256 XML levels,
/// 65 536 elements, 16 Ki text characters, and `<use>` graphs deeper than 8 — depth 12 measured
/// 2.8 s, and a cycle would never return). Past a cap the image is `undecodable`, never hidden.
pub const image_svg_bytes_max: u32 = 4 * MiB;
pub const image_svg_depth_max: u32 = 256;
pub const image_svg_elements_max: u32 = 65_536;
pub const image_svg_text_chars_max: u32 = 16 * 1024;
pub const image_svg_use_depth_max: u8 = 8;
/// `<use>` references one SVG may carry. The element cap already bounds a document, but each
/// reference costs a graph edge (16 B) and a depth walk; 4 096 is far past any badge or logo.
pub const image_svg_use_refs_max: u32 = 4096;
/// The largest side of a raster embedded in an SVG (`<image href="data:...">`), enforced by
/// plutovg's stb build (`-DSTBI_MAX_DIMENSIONS=4096` in `build.zig`). Its 2^24 default would let a
/// crafted header allocate a terabyte; 4096² × 4 B = 64 MiB, and SVG icons are far smaller.
pub const image_svg_embedded_dimension_max: u32 = 4096;

// Layout.
/// A laid-out document's height (and a paragraph's), in physical px. Positions are i32 in 1/64 px:
/// 2^24 px is 2^30, half the i32 range, and layout checks each sum in i64 before storing it.
/// ≈ 700 k lines of 24 px: a 32 MiB document of short paragraphs, or a window 1 px wide, can pass it;
/// what's past it isn't laid out, and the view says so.
pub const layout_height_px_max: u32 = 1 << 24;
/// Containers (quotes, lists, alerts) nested deeper than this are laid out flat: the leaf blocks of
/// their subtree stack at that depth, without more indents (as Chromium's HTML parser reparents
/// elements past 512 levels). Layout recurses once per level, so this bounds its stack (each level
/// ≈ 0.5 KB). cmark puts no limit on `>` nesting.
pub const layout_nesting_max: u32 = 64;
/// Documents at least this large lay out viewport-first (M9 task 2): the top-level blocks around
/// the viewport are laid out before the first frame, the rest get estimated heights and are
/// refined in the background. Smaller documents lay out in full up front (fast, and exact for
/// goldens and tests).
pub const layout_viewport_first_bytes_min: u64 = 1024 * 1024;
/// Top-level blocks one background refinement slice lays out before the app draws another frame.
/// 64 small paragraphs ≈ 1 ms; visible blocks are always laid out before the frame regardless.
pub const layout_refine_blocks_max: u32 = 64;
/// Page wrapper (`[layout]`, `layout/page.zig`) bounds, in CSS px: `max_width_px` accepts
/// 200..16 384, `min_width_px` 64..16 384, `padding_px`/`padding_narrow_px` 0..4 096 and
/// `narrow_max_width_px` 0..16 384. Values outside (or `min_width_px > max_width_px`) are
/// refused with a diagnostic.
pub const layout_page_max_width_px_min: u32 = 200;
pub const layout_page_max_width_px_max: u32 = 16_384;
pub const layout_page_min_width_px_min: u32 = 64;
pub const layout_page_min_width_px_max: u32 = 16_384;
pub const layout_page_padding_px_max: u32 = 4_096;
pub const layout_page_narrow_width_px_max: u32 = 16_384;

// Diagrams (DESIGN §13).
/// Nodes and edges of one Mermaid flowchart. A diagram past either is refused (drawn as its
/// source, like a parse error), never truncated.
pub const diagram_nodes_max: u32 = 1024;
pub const diagram_edges_max: u32 = 2048;
/// Diagram sources per document that get a layout; later `mermaid` fences render as code.
/// Each block reserves the label bounds below, so this is the document-wide memory bound.
pub const diagrams_per_doc_max: u32 = 32;
/// A node or edge label's bytes, lines, and every label's bytes in one diagram. Node labels
/// wrap at Mermaid's 120 px; edge labels fit one line (`<br>` splits lines).
pub const diagram_label_bytes_max: u32 = 2048;
pub const diagram_label_lines_max: u32 = 16;
pub const diagram_text_bytes_max: u32 = 64 * 1024;
/// One diagram's node ids, class names and style declarations (the parser's own text apart).
pub const diagram_id_bytes_max: u32 = 256;
pub const diagram_classes_max: u32 = 64;
pub const diagram_class_bytes_max: u32 = 2048;
pub const diagram_styles_max: u32 = 256;
/// The layered layout graph, after dummy nodes split long edges: dagre's node and edge arrays.
pub const diagram_dagre_nodes_max: u32 = 4096;
pub const diagram_dagre_edges_max: u32 = 8192;
/// Routed edge points (CSS px) and the flattened curves drawn from them.
pub const diagram_points_max: u32 = 65_536;
/// Flattened curve samples per edge (a long edge through many dummy nodes is sampled at most
/// this many times; the curve stays smooth at the sizes a README shows).
pub const diagram_curve_segments_max: u32 = 2048;
/// Quad instances one diagram may emit: node shapes, their details, and the dashes, markers and
/// label backgrounds of its edges. A larger diagram is refused (`error.TooManyGlyphs`), never
/// silently truncated.
pub const diagram_rects_max: u32 = 16_384;
/// The parser, dagre and scene scratch one document's diagrams share (allocated once, from the
/// document's arena, only when the IR has a `mermaid` fence).
pub const diagram_workspace_bytes_max: usize = 16 * 1024 * 1024;

/// One Mermaid sequence diagram (M8 task 8b): participants, events (messages, notes, activation
/// markers and block starts/sections/ends), block nesting, and every measured label. A diagram
/// past any cap is refused (drawn as its source), never truncated.
pub const diagram_sequence_actors_max: u32 = 64;
pub const diagram_sequence_events_max: u32 = 1024;
pub const diagram_sequence_blocks_max: u32 = diagram_sequence_events_max;
pub const diagram_sequence_nesting_max: u32 = 16;
pub const diagram_sequence_labels_max: u32 = diagram_sequence_actors_max + diagram_sequence_events_max + 1;
/// One Mermaid pie chart's sections (labels and values); the palette wraps after 12, as Mermaid's
/// does. `diagram_pie_labels_max` covers the legend labels (one per section) and the title.
pub const diagram_pie_sections_max: u32 = 64;
pub const diagram_pie_labels_max: u32 = diagram_pie_sections_max + 1;
/// Flowchart subgraphs (M8 task 8d): the cluster count and nesting depth. A diagram past either
/// cap is refused (drawn as its source), never truncated.
pub const diagram_clusters_max: u32 = 64;
pub const diagram_cluster_nesting_max: u32 = 16;
/// One Mermaid gantt chart (M8 task 8d): tasks, sections, excluded-day tokens, labels and the
/// grid's tick count. A chart past any cap is refused (drawn as its source), never truncated.
pub const diagram_gantt_tasks_max: u32 = 256;
pub const diagram_gantt_sections_max: u32 = 64;
pub const diagram_gantt_excludes_max: u32 = 64;
pub const diagram_gantt_labels_max: u32 = diagram_gantt_tasks_max + diagram_gantt_sections_max + 1;
pub const diagram_gantt_ticks_max: u32 = 128;
pub const diagram_gantt_text_bytes_max: u32 = 65_536;
/// One gantt chart's calendar span (`max_day - min_day`) and any single task's duration, in days
/// (100 years). A chart past this is refused (`error.TooComplex`, drawn as its source), which
/// keeps the tick-step arithmetic in `u32`, the date formatter in its 16-byte buffer, and the
/// excluded-day scan bounded on arbitrary input (M8 exit review, ADR-088).
pub const diagram_gantt_span_days_max: u32 = 36_525;
/// One Mermaid class diagram (M8 task 8c): classes, their member/method rows (both classes
/// share the two arrays), relations, notes and every measured label. A diagram past any cap is
/// refused (drawn as its source), never truncated.
pub const diagram_struct_nodes_max: u32 = diagram_nodes_max;
pub const diagram_struct_edges_max: u32 = diagram_edges_max;
pub const diagram_struct_rows_max: u32 = 4096;
pub const diagram_struct_notes_max: u32 = 256;
pub const diagram_struct_labels_max: u32 = 8192;
/// One Mermaid ER diagram's entities, attribute rows, relationships and labels (`entities`
/// and `labels` are shared with class/state: the layouts run one at a time).
pub const diagram_er_attributes_max: u32 = diagram_struct_rows_max;
/// The primitive boxes, lines and texts one structured diagram (class, state or ER) emits. A
/// diagram past any of these is refused (`error.TooComplex`), never truncated.
pub const diagram_boxes_max: u32 = 8192;
pub const diagram_box_lines_max: u32 = 16_384;
pub const diagram_box_texts_max: u32 = 8192;

// Rendering.
/// Device pixel ratio, from the desktop or `--scale`. Below 1/4 a 16 px body would be under 4 px
/// (the glyph cache needs ≥ 1 px); above 4, glyph sizes stay under the atlas's 1023 px cap.
pub const display_scale_min: f32 = 0.25;
pub const display_scale_max: f32 = 4;
pub const draw_instances_max: u32 = 262_144;
/// Draw segments per frame (`render.draw_list.Segment`: a run of instances and its clip). A code
/// block in view takes two (its clipped text, then the unclipped rest): a 4K screen at 1× holds
/// ≈ 2160 / 68 px ≈ 32 one-line blocks, 65 segments; headless renders the whole document in one
/// frame (≤ 16 384 px: ≈ 240 blocks). Past the limit the frame reports `DrawListFull`.
pub const draw_segments_max: u32 = 1024;
/// Headless `--render-png` size. One offscreen texture: Vulkan guarantees only 4096 per side,
/// but every desktop driver and lavapipe give 16384. Taller documents need tiling (M2).
/// Readback memory at the maximum: 8192 × 16384 × 4 B = 512 MiB, allocated only in that mode.
pub const render_png_width_px_max: u32 = 8192;
pub const render_png_height_px_max: u32 = 16_384;

// Syntax highlighting (DESIGN §3, §11).
/// Resident grammars: one table slot per language, loaded on the first code block of it
/// (the documented lazy-init exception, ADR-010). A full table refuses new languages with a log
/// line; already-loaded ones keep working.
pub const grammars_max: u32 = 64;
/// Bytes of an alias-resolved language key kept in the table ("typescript" is 10, "c_sharp" 7).
/// Longer keys are truncated and refused: no grammar name in the alias table comes close.
pub const grammar_name_bytes_max: u32 = 32;
/// Grammar search roots kept from `MDR_GRAMMAR_PATH` plus `$XDG_DATA_HOME/mdr/grammars` and the
/// injected dev-shell directory (nvim-treesitter roots are planned, not wired yet).
pub const grammar_roots_max: u32 = 16;
/// One grammar path: a root, `/libtree-sitter-`, the language and `.so`, within a path.
pub const grammar_path_bytes_max: u32 = std.fs.max_path_bytes;
/// Address space for the bounded allocator's own test arena (`src/highlight/allocator.zig`); the
/// production highlighter uses `highlight_scratch_bytes` / `highlight_scratch_retain_bytes`.
/// A parse of a 200 KB code block allocates a tree of roughly 10–20× its source. No page is
/// committed until touched.
pub const grammar_arena_bytes: u64 = 1 * 1024 * MiB;
/// Test-arena bytes kept touched between parses, like `parse_arena_retain_bytes`.
pub const grammar_arena_retain_bytes: u64 = 64 * MiB;

/// Compiled queries kept by the highlighter (one per grammar; `grammars_max` languages exist).
pub const highlight_queries_max: u32 = 64;
/// Capture names a query may declare; a larger query is refused (the language stays plain). No
/// `highlights.scm` in the dev shell's grammars comes near this.
pub const highlight_captures_max: u32 = 512;
/// Patterns whose `#set! priority` is kept; a query with more patterns gives the extras priority 0.
pub const highlight_patterns_max: u32 = 2048;
/// Captures kept for one code block; past it the rest are dropped (the block is still highlighted,
/// with the priority of the spans already seen). A 200 KB block is orders of magnitude below it.
pub const highlight_captures_per_block_max: u32 = 16_384;
/// A grammar's `highlights.scm` is read up to this size; a larger one leaves the language plain.
pub const highlight_query_bytes_max: u32 = 1 * 1024 * 1024;
/// Pending matches one query cursor may hold (`ts_query_cursor_set_match_limit`); past it
/// tree-sitter stops reporting matches for the block.
pub const highlight_match_limit: u32 = 4096;
/// Captures active at one byte boundary; deeper nesting drops the innermost captures (their
/// outer colour still applies). No real code block nests this deep.
pub const highlight_active_max: u32 = 64;
/// Distinct `#match?`/`#lua-match?` patterns compiled per grammar; later ones fail closed (the
/// capture keeps the block's colour) instead of passing every identifier.
pub const highlight_regexes_max: u32 = 64;
/// The predicate regex subset (`src/highlight/regex.zig`) is bounded in pattern, program and
/// subject size. A pattern past any cap refuses to compile, so the predicate fails closed.
pub const highlight_regex_pattern_bytes_max: usize = 1024;
pub const highlight_regex_nodes_max: u16 = 2048;
pub const highlight_regex_kids_max: u16 = 2048;
pub const highlight_regex_classes_max: u8 = 64;
pub const highlight_regex_nesting_max: u8 = 64;
/// Predicate subjects are identifiers, names and short comments; an end anchor on a longer one
/// fails closed.
pub const highlight_regex_text_bytes_max: usize = 256;
/// Work budget for one `matches` call. Nested repeats (`((a*)*)*b`) are accepted by the grammar;
/// this bound makes them linear instead of exponential, and exhaustion fails the predicate closed.
pub const highlight_regex_steps_max: u32 = 32_768;
/// Address space for the highlighter's resident tree-sitter state (queries, parser, cursor). Kept
/// for the process; queries never move, so a cached `TSQuery` stays valid.
pub const highlight_resident_bytes: u64 = 64 * MiB;
/// Address space for one block's syntax tree and the query's match lists; reset after each block
/// (tree-sitter's `free` is a no-op in the bounded arena).
pub const highlight_scratch_bytes: u64 = 256 * MiB;
/// Scratch pages kept touched between blocks, like `grammar_arena_retain_bytes`: a big block's
/// pages go back to the OS, a small one's are reused by the next (no mmap per block).
pub const highlight_scratch_retain_bytes: u64 = 8 * MiB;
/// Bytes of one code block passed to tree-sitter. Blocks are bounded by `doc_bytes_max` anyway; this
/// is the explicit refusal (the block stays plain) for a pathological one.
pub const highlight_block_bytes_max: u32 = 32 * MiB;
/// Blocks whose (canonical language, content hash) the highlight cache remembers (M6 task 3).
/// An incremental reparse splices unchanged blocks, so they hit here instead of running
/// tree-sitter again; the least recently used entry makes room for a new one.
pub const highlight_cache_entries_max: u32 = 256;
/// Spans (`start`, `end`, `class`, 12 B) the highlight cache's fixed pool holds (≈ 384 KiB).
/// Compacted when it fills; a single block larger than the pool is simply not cached.
pub const highlight_cache_spans_max: u32 = 32_768;

// Diagnostics.
/// Spans kept per trace ring (one ring per thread). Oldest spans are overwritten.
pub const trace_spans_max: u32 = 4096;

comptime {
    for (.{ job_ring_capacity, result_ring_capacity, watch_events_ring_capacity, trace_spans_max, shape_cache_bytes }) |capacity| {
        std.debug.assert(std.math.isPowerOfTwo(capacity));
    }
    std.debug.assert(windows_max <= docs_max);
    // The scheduler keeps ≤ 1 job in flight per document (DESIGN §2), and each job yields one
    // result: neither ring can fill, so a full ring is an invariant violation, not a shed case.
    std.debug.assert(docs_max <= job_ring_capacity and docs_max <= result_ring_capacity);
    std.debug.assert(workers_max >= 1);
    // Raster jobs are pool indices (u8) and their rings hold the whole pool, so a push never fails.
    std.debug.assert(std.math.isPowerOfTwo(raster_batches) and raster_batches <= 256);
    // Every glyph of a job can take its largest common size (a 40 px colour emoji at 6.4 KiB
    // needs the room of 3 or 4 smaller ones; it's handed back undone if they took it).
    std.debug.assert(raster_batch_bytes >= raster_batch_glyphs * 1024);
    std.debug.assert(raster_batches_frame_reserve < raster_batches);
    // inotify(7): a read buffer must hold one event with the longest name (NAME_MAX = 255).
    std.debug.assert(watcher_read_bytes >= 16 + 256);
    std.debug.assert(image_watches_per_doc_max >= 1);
    std.debug.assert(watches_max >= docs_max + image_watches_per_doc_max);
    std.debug.assert(parse_arena_retain_bytes <= parse_arena_bytes);
    // Highlighting: the arena keeps its warm pages, the name buffer holds every alias target,
    // and a grammar path has room for the longest layout (`root/libtree-sitter-<lang>.so`).
    std.debug.assert(grammar_arena_retain_bytes <= grammar_arena_bytes);
    std.debug.assert(grammar_name_bytes_max >= 16);
    std.debug.assert(grammar_roots_max >= 4);
    std.debug.assert(grammar_path_bytes_max >= 256);
    // The query cache holds one entry per grammar the table can load.
    std.debug.assert(highlight_queries_max >= grammars_max);
    std.debug.assert(highlight_scratch_bytes >= highlight_query_bytes_max);
    std.debug.assert(highlight_scratch_retain_bytes <= highlight_scratch_bytes);
    std.debug.assert(highlight_captures_per_block_max >= 1024);
    std.debug.assert(highlight_cache_entries_max >= 1);
    std.debug.assert(highlight_cache_entries_max <= 4096);
    std.debug.assert(highlight_cache_spans_max >= 1024);
    std.debug.assert(highlight_match_limit >= 256);
    std.debug.assert(highlight_active_max >= 16);
    std.debug.assert(highlight_regexes_max >= 8);
    std.debug.assert(highlight_regex_pattern_bytes_max <= 4096);
    std.debug.assert(highlight_regex_nodes_max >= 64);
    std.debug.assert(highlight_regex_kids_max >= highlight_regex_nodes_max);
    std.debug.assert(highlight_regex_classes_max >= 8);
    std.debug.assert(highlight_regex_nesting_max >= 8);
    std.debug.assert(highlight_regex_text_bytes_max <= 4096);
    std.debug.assert(highlight_regex_steps_max >= 1024);
    // The download buffer size is a u32.
    std.debug.assert(@as(u64, render_png_width_px_max) * render_png_height_px_max * 4 <= std.math.maxInt(u32));
    std.debug.assert(image_encoded_bytes_max <= image_cache_bytes);
    // One `image_pixels_max` image (64 MP × 4 B = 256 MB) fits a decoded cache or a texture cache
    // alone; anything bigger is downscaled by the decoder (DESIGN §14).
    std.debug.assert(image_cache_bytes >= image_pixels_max * 4);
    std.debug.assert(gpu_texture_bytes >= image_pixels_max * 4);
    std.debug.assert(image_cache_entries_max >= 1);
    // Image job and release rings/tables: fixed capacities, and job slots travel on a ring.
    std.debug.assert(std.math.isPowerOfTwo(image_jobs_max));
    std.debug.assert(document_images_max <= std.math.maxInt(u16));
    std.debug.assert(image_upload_bytes >= 4 and image_upload_bytes % 4 == 0);
    std.debug.assert(image_texture_releases_max >= image_cache_entries_max);
    // Remote images: the URL buffer holds the longest name a worker copies, the disk cache holds
    // at least one maximum-size image, and pruning's per-file cap fits a 512 MiB budget.
    std.debug.assert(image_url_bytes_max >= 256);
    std.debug.assert(image_disk_cache_bytes >= image_encoded_bytes_max);
    std.debug.assert(image_disk_cache_files_max >= 1);
    std.debug.assert(image_fetch_redirects_max >= 1);
    std.debug.assert(image_fetch_workers_max >= 1 and image_fetch_workers_max <= 16);
    // SVG guards (ADR-013/071): far above a badge, while keeping every scanner allocation bounded.
    std.debug.assert(image_svg_bytes_max >= 64 * 1024);
    std.debug.assert(image_svg_depth_max >= 16);
    std.debug.assert(image_svg_elements_max >= 1024);
    std.debug.assert(image_svg_text_chars_max >= 1024);
    std.debug.assert(image_svg_use_depth_max >= 4);
    std.debug.assert(image_svg_use_refs_max >= 64);
    std.debug.assert(image_svg_embedded_dimension_max >= 256);
    // A height in range, in 1/64 px, is at most half the i32 range.
    std.debug.assert(@as(u64, layout_height_px_max) * 64 <= (std.math.maxInt(i32) + 1) / 2);
    std.debug.assert(display_scale_min > 0 and display_scale_min < 1 and display_scale_max >= 2);
    // A full atlas pair: 2048² R8 (4 MiB) + 2048² RGBA8 (16 MiB).
    std.debug.assert(@as(u64, glyph_atlas_px) * glyph_atlas_px * (1 + 4) == 20 * MiB);
}

test "limits are internally consistent" {
    // The comptime block above is the real check; this test makes `zig build test` analyse it.
    try std.testing.expect(doc_bytes_max > 0);
}
