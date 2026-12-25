//! The flat, data-oriented IR (DESIGN §4.4): the bridge (`bridge.zig`) converts cmark's tree
//! into this, and layout/render consume it. Indices, not pointers; SoA via `std.MultiArrayList`;
//! children are contiguous after their parent in pre-order. Text is zero-copy into `source`
//! where possible, else copied into the `strings` arena (a flag bit in `text_start` says which).
//!
//! Memory: the MultiArrayLists grow in the borrowed `ir_arena` (free is a no-op, reset reclaims);
//! text copies go in the borrowed `strings` arena. Count caps are `limits.ir_*_max`; hitting one
//! is `error.DocumentTooComplex`. Nothing here allocates outside those two arenas.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const html = @import("html.zig");

const BoundedArena = core.BoundedArena;
const assert = std.debug.assert;

/// No parent / child / sibling / link.
pub const none: u32 = std.math.maxInt(u32);

/// `text_start` flag: set when the bytes live in the strings arena, clear for a source slice.
pub const strings_flag: u32 = 0x8000_0000;

pub const BlockKind = enum(u8) {
    document,
    paragraph,
    heading,
    list,
    item,
    quote,
    alert, // task 3 pass
    code,
    math, // M7
    diagram, // M8
    table,
    row,
    cell,
    hr,
    html,
    details, // M5
    summary, // M5
    /// A `<div>`/`<dl>` around HTML content (M5 task 4): no margins of its own, children flow.
    html_div,
    footnote_def,
    image_block, // M5
    /// GitHub's `section.footnotes` (M2 task 5d): the bridge wraps the footnote definitions in it,
    /// as one ordered loose `list` whose items are the `footnote_def`s. Last of the document's
    /// children; one top-level block, so its key covers every definition.
    footnotes,
    /// Leading YAML frontmatter metadata card: `attr` is the number of entry rows; its children
    /// are `.row` blocks holding two `.cell` blocks (key then value) with plain text runs.
    front_matter,
};

pub const RunKind = enum(u8) {
    text,
    soft_break,
    hard_break,
    math_inline, // M7
    image,
    /// `text` = the ordinal cmark assigned ("1", "2", …); `link` = index into `footnote_defs`
    /// (`none` until the footnote pass resolves it).
    footnote_ref,
    /// Task-list checkbox, the first run of a task item's first paragraph. No text.
    checkbox_unchecked,
    checkbox_checked,
    /// A `:shortcode:` replaced by its emoji; `text` = the emoji's UTF-8 bytes.
    emoji,
    /// Inline raw HTML (`<b>`, `<span …>`), verbatim. Drawn as text until M5's tokenizer reads
    /// it; kept apart from text so an escaped `\<b>` and a raw `<b>` stay distinguishable.
    html_inline,
};

/// GitHub alert kinds (`> [!NOTE]` …); an `alert` block stores its kind in `Block.attr`.
pub const AlertKind = enum(u8) {
    note,
    tip,
    important,
    warning,
    caution,
};

pub const LinkKind = enum(u8) {
    external,
    anchor,
    local_md,
    local_file,
};

/// GitHub's prettylights syntax classes (DESIGN §11). The highlighter maps a tree-sitter capture
/// name to one of these; layout maps the class to a `style.theme.Paint` (text and background).
/// The names mirror the CSS custom properties minus the `--color-prettylights-syntax-` prefix.
pub const SyntaxClass = enum(u8) {
    comment,
    constant,
    constant_other_reference_link,
    entity,
    entity_tag,
    keyword,
    markup_bold,
    markup_changed,
    markup_deleted,
    markup_heading,
    markup_ignored,
    markup_inserted,
    markup_italic,
    markup_list,
    meta_diff_range,
    storage_modifier_import,
    string,
    string_regexp,
    variable,
    invalid_illegal,
    carriage_return,
    brackethighlighter_unmatched,
    brackethighlighter_angle,
    sublimelinter_gutter_mark,

    /// `.pl-mh`, `.pl-mb` and `.pl-mdr` are bold in the pinned stylesheet.
    pub fn bold(class: SyntaxClass) bool {
        return switch (class) {
            .markup_heading, .markup_bold, .meta_diff_range => true,
            else => false,
        };
    }

    /// `.pl-mi` is italic.
    pub fn italic(class: SyntaxClass) bool {
        return class == .markup_italic;
    }

    /// `.pl-corl` is underlined.
    pub fn underline(class: SyntaxClass) bool {
        return class == .constant_other_reference_link;
    }
};

/// One highlighted byte range of a code block (DESIGN §11). Sorted by (block, start), covering
/// only the bytes that have a class: a byte with no span is painted in the block's own colour.
pub const Highlight = struct {
    block: u32,
    start: u32,
    end: u32,
    class: SyntaxClass,
};

/// One block's highlight spans, as three column slices (the `Doc.highlights` SoA).
pub const HighlightSlice = struct {
    start: []const u32 = &.{},
    end: []const u32 = &.{},
    class: []const SyntaxClass = &.{},

    pub fn len(slice: HighlightSlice) usize {
        return slice.start.len;
    }
};

/// Inline nesting flattened to bits (DESIGN §4.4). A link also sets `Run.link`.
pub const Style = packed struct(u16) {
    bold: bool = false,
    italic: bool = false,
    strike: bool = false,
    code: bool = false,
    sup: bool = false,
    sub: bool = false,
    mark: bool = false,
    kbd: bool = false,
    underline: bool = false,
    link: bool = false,
    /// A VS16 emoji sequence (`vs16.zig`): GitHub's `<g-emoji>`, drawn at 1.25em in its own box.
    g_emoji: bool = false,
    /// Inside a `del` that is itself inside a link (`a del`): the `del`'s line takes the link's
    /// colour (a decoration is painted in its decorating box's colour).
    strike_in_link: bool = false,
    /// Inline code under a `del` (GitHub's `del code { text-decoration: inherit }`): the element it
    /// inherits its own decoration lines from. `.other` (no lines) when its parent is `strong` or
    /// `em` (`text-decoration` isn't inherited, so they pass on none) or when no `del` encloses it.
    code_parent: CodeParent = .other,
    /// A display-math run (`$$…$$`, a ```math block): laid out at display size and centred.
    math_display: bool = false,
    _pad: u1 = 0,

    pub const CodeParent = enum(u2) { other, del, link };
};

pub const Block = struct {
    kind: BlockKind,
    parent: u32,
    first_child: u32,
    next_sibling: u32,
    src_start: u32,
    src_end: u32,
    /// Into `runs`; only leaf text blocks (paragraph, heading, cell, code) have runs.
    run_start: u32,
    run_len: u32,
    /// Index into the kind-specific side table (`headings`, `lists`, `codes`, `tables`,
    /// `footnote_defs`); for `alert`, the `AlertKind` value itself (no side table for one
    /// byte); `none` when the kind has no side table.
    attr: u32,
    /// Memo key (DESIGN §4.5); top-level blocks only, 0 otherwise.
    key: u64,
    /// cmark gave no position (a paragraph whose last lines a GFM table took: start line 0).
    /// `src_start == src_end` then sits at the previous sibling's end, or the parent's start, and
    /// the enclosing top-level block's key hashes its text instead (ADR-044).
    pos_unknown: bool = false,
};

pub const Run = struct {
    kind: RunKind,
    /// Byte offset into `source` (flag clear) or the strings arena (flag set).
    text_start: u32,
    text_len: u32,
    style: Style,
    /// Index into `links` of the link this run is in (an image's too: its own source is in
    /// `Doc.images`), or `none`. A `footnote_ref`'s is its definition (see `RunKind`).
    link: u32,
};

pub const Link = struct {
    href_start: u32,
    href_len: u32,
    title_start: u32,
    title_len: u32,
    kind: LinkKind,
};

/// An image run's source (DESIGN §4.4; M5 fetches and decodes from this table).
pub const Image = struct {
    /// The image run (`RunKind.image`); the table is sorted by it (walk order).
    run: u32,
    /// Index into `links`: the image's fallback source URL and title (the `<img src>` of a
    /// `<picture>`, or the Markdown image's own).
    src: u32,
    /// `<picture><source>` candidates, checked before `src` by theme (M5 task 4).
    sources_start: u32 = 0,
    sources_len: u16 = 0,
    /// HTML `width`/`height` attributes in CSS px (0: absent). They win over the intrinsic size.
    width_px: u16 = 0,
    height_px: u16 = 0,
    /// `width="50%"`: a share of the containing block's content width (0: absent). Layout resolves
    /// it where the content width is known (M5's corpus: rust's 50% logo, nixpkgs' 500px one).
    width_percent: u8 = 0,
};

/// One `<picture>` candidate: a link (its `srcset`/`src`) and the media that selects it.
pub const ImageSource = struct {
    /// Index into `links`.
    src: u32,
    media: html.Media = .any,
};

/// HTML presentation attributes the layout needs (M5 task 4). Only blocks created from raw HTML
/// carry one; Markdown blocks have `attr == none`.
pub const HtmlAttr = struct {
    /// The element the block came from, for the debug printer and the dump.
    tag: html.Element = .div,
    /// The `align` attribute of `p`/`div`/`td`/`th`: CSS `text-align`.
    text_align: Align = .start,
    /// The UA block margins (`p`, `dl`: 0 top, 16 bottom; `div`: none).
    margin_top_px: u16 = 0,
    margin_bottom_px: u16 = 0,

    pub const Align = enum(u2) { start, center, end, justify };
};

pub const Heading = struct {
    level: u8,
    /// GitHub slug, filled by the task-3 pass (empty until then).
    slug_start: u32,
    slug_len: u32,
    block: u32,
};

pub const ListAttr = struct {
    start: u32,
    tight: bool,
    ordered: bool,
    /// cmark delimiter: '.' or ')' for ordered lists, 0 for bullets.
    delim: u8,
    depth: u16,
};

pub const CodeAttr = struct {
    lang_start: u32,
    lang_len: u32,
    info_start: u32,
    info_len: u32,
    fenced: bool,
};

pub const TableAttr = struct {
    columns: u16,
    /// Into `Doc.table_aligns`: one byte per column (0, 'l', 'c', 'r').
    aligns_start: u32,
    aligns_len: u32,
};

pub const FootnoteDef = struct {
    label_start: u32,
    label_len: u32,
    /// Order of first reference (1-based), filled by the footnote pass (0 until then). cmark
    /// already sorted the definitions by it and dropped unreferenced ones.
    ordinal: u32,
    /// References to this definition: the back-links GitHub renders as `↩ ↩² …`.
    ref_count: u32,
    block: u32,
};

/// A (start, len) pair into `source` or, with `strings_flag`, the strings arena.
pub const StrRef = struct { start: u32, len: u32 };

/// A link reference definition as cmark kept it (`cmark.Definition`): normalized label, then
/// destination and title unescaped. Never drawn: incremental reparse parses a window after them.
pub const Definition = struct { label: StrRef, url: StrRef, title: StrRef };

/// Where a top-level block's entries start in every table (the tables' lengths when the bridge
/// entered it). The bridge appends in walk order, so top-level block t owns the entries from its
/// mark to the next one's: incremental reparse (`incremental.zig`) splices whole ranges by them.
pub const TopMark = struct {
    block: u32,
    runs: u32,
    links: u32,
    images: u32,
    image_sources: u32,
    html_attrs: u32,
    headings: u32,
    lists: u32,
    codes: u32,
    tables: u32,
    table_aligns: u32,
    footnote_defs: u32,
};

pub const Doc = struct {
    source: []const u8,
    blocks: std.MultiArrayList(Block) = .{},
    runs: std.MultiArrayList(Run) = .{},
    links: std.MultiArrayList(Link) = .{},
    /// One per image run; each adds a link, so `limits.ir_links_max` caps it too.
    images: std.MultiArrayList(Image) = .{},
    /// `<picture>` candidates, in document order; each `Image` owns `sources_start..+sources_len`.
    image_sources: std.MultiArrayList(ImageSource) = .{},
    /// Presentation attributes of blocks made from raw HTML (`Block.attr`).
    html_attrs: std.MultiArrayList(HtmlAttr) = .{},
    /// Every `details` block, in document order: a view's open/closed toggles are indexed by this
    /// (`za`, M5 task 4). Filled by `finish`.
    details: std.ArrayList(u32) = .empty,
    /// The source had raw HTML (inline or block). Incremental reparse falls back to a full parse
    /// for those documents: nesting can cross the window's cut (ADR-044's scope).
    has_html: bool = false,
    headings: std.MultiArrayList(Heading) = .{},
    lists: std.MultiArrayList(ListAttr) = .{},
    codes: std.MultiArrayList(CodeAttr) = .{},
    tables: std.MultiArrayList(TableAttr) = .{},
    footnote_defs: std.MultiArrayList(FootnoteDef) = .{},
    /// Syntax classes per code block, sorted by (block, start) (M6 task 2). Empty when nothing was
    /// highlighted (no grammar, or no code blocks): every block then renders in its own colour.
    highlights: std.MultiArrayList(Highlight) = .{},
    table_aligns: std.ArrayList(u8) = .empty,
    /// Byte offset of each line's first byte (line_starts[0] == 0); sourcepos → offsets.
    line_starts: std.ArrayList(u32) = .empty,
    ir_arena: *BoundedArena,
    strings: *BoundedArena,
    /// One per top-level block, in order (the `footnotes` section's last).
    tops: std.ArrayList(TopMark) = .empty,
    /// Every link reference definition, in document order (ADR-044).
    definitions: std.ArrayList(Definition) = .empty,
    /// False when the parse may have refused a reference (`cmark.Definitions.complete`):
    /// incremental reparse then parses in full.
    definitions_complete: bool = false,
    /// Hash of all link targets + footnote labels (DESIGN §4.5 defs_hash).
    defs_hash: u64 = 0,
    /// The strings arena's use after the last full parse. A spliced IR keeps the replaced
    /// blocks' strings (the arena is copied whole), so incremental reparse stops at twice it.
    strings_full_bytes: u64 = 0,

    pub fn deinit(self: *Doc) void {
        const gpa = self.ir_arena.allocator();
        self.blocks.deinit(gpa);
        self.runs.deinit(gpa);
        self.links.deinit(gpa);
        self.images.deinit(gpa);
        self.image_sources.deinit(gpa);
        self.html_attrs.deinit(gpa);
        self.details.deinit(gpa);
        self.headings.deinit(gpa);
        self.lists.deinit(gpa);
        self.codes.deinit(gpa);
        self.tables.deinit(gpa);
        self.footnote_defs.deinit(gpa);
        self.highlights.deinit(gpa);
        self.table_aligns.deinit(gpa);
        self.line_starts.deinit(gpa);
        self.tops.deinit(gpa);
        self.definitions.deinit(gpa);
    }

    /// The highlight spans of `block`, a binary search over the (block, start)-sorted table.
    pub fn highlightRange(self: *const Doc, block: u32) HighlightSlice {
        const blocks = self.highlights.items(.block);
        var lo: usize = 0;
        var hi: usize = blocks.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (blocks[mid] < block) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < blocks.len and blocks[end] == block) end += 1;
        return .{
            .start = self.highlights.items(.start)[lo..end],
            .end = self.highlights.items(.end)[lo..end],
            .class = self.highlights.items(.class)[lo..end],
        };
    }

    /// The tables' lengths now, as a mark for a top-level block about to be entered.
    pub fn mark(self: *const Doc, block: u32) TopMark {
        return .{
            .block = block,
            .runs = @intCast(self.runs.len),
            .links = @intCast(self.links.len),
            .images = @intCast(self.images.len),
            .image_sources = @intCast(self.image_sources.len),
            .html_attrs = @intCast(self.html_attrs.len),
            .headings = @intCast(self.headings.len),
            .lists = @intCast(self.lists.len),
            .codes = @intCast(self.codes.len),
            .tables = @intCast(self.tables.len),
            .table_aligns = @intCast(self.table_aligns.items.len),
            .footnote_defs = @intCast(self.footnote_defs.len),
        };
    }

    /// Copies `text` into the strings arena (`error.DocumentTooComplex` past
    /// `limits.ir_strings_bytes`, the explicit cap; the arena never moves, so refs stay valid).
    pub fn copyString(self: *Doc, text: []const u8) error{DocumentTooComplex}!StrRef {
        if (text.len == 0) return .{ .start = strings_flag, .len = 0 };
        if (self.strings.usedBytes() + text.len > limits.ir_strings_bytes) return error.DocumentTooComplex;
        const bytes = self.strings.alloc(text.len, .@"1") catch return error.DocumentTooComplex;
        @memcpy(bytes, text);
        const off: u32 = @intCast(@intFromPtr(bytes.ptr) - @intFromPtr(self.strings.memory.ptr));
        assert(off & strings_flag == 0);
        return .{ .start = strings_flag | off, .len = @intCast(text.len) };
    }

    /// Resolve a (start, len) pair with the strings flag into a byte slice.
    pub fn str(self: *const Doc, start: u32, len: u32) []const u8 {
        if (start & strings_flag != 0) {
            const off = start & ~strings_flag;
            return self.strings.memory[off..][0..len];
        }
        return self.source[start..][0..len];
    }

    pub fn runText(self: *const Doc, run_index: u32) []const u8 {
        const r = self.runs.get(run_index);
        return self.str(r.text_start, r.text_len);
    }

    /// The fallback source link (into `links`) of image run `run_index`.
    pub fn imageSrc(self: *const Doc, run_index: u32) u32 {
        return self.images.items(.src)[self.imageIndex(run_index)];
    }

    /// The `<picture>` candidate that wins at this theme: the first source whose media matches
    /// (a plain source matches both), else the image's fallback `src`.
    pub fn imageSourceLink(self: *const Doc, image_index: u32, dark: bool) u32 {
        const image = self.images.get(image_index);
        const sources = self.image_sources.items(.src)[image.sources_start..][0..image.sources_len];
        const media = self.image_sources.items(.media)[image.sources_start..][0..image.sources_len];
        for (sources, media) |source, condition| {
            const matches = switch (condition) {
                .any => true,
                .dark => dark,
                .light => !dark,
                .unsupported => false,
            };
            if (matches) return source;
        }
        return image.src;
    }

    /// The winning source URL (`linkHref` of `imageSourceLink`).
    pub fn imageHref(self: *const Doc, image_index: u32, dark: bool) []const u8 {
        return self.linkHref(self.imageSourceLink(image_index, dark));
    }

    /// The ordinal of a `details` block in `Doc.details` (a view's toggle index), or null.
    pub fn detailsOrdinal(self: *const Doc, block: u32) ?u32 {
        const list = self.details.items;
        const at = std.sort.lowerBound(u32, list, block, orderU32);
        return if (at < list.len and list[at] == block) @intCast(at) else null;
    }

    /// The index of image run `run_index` in `images` (its size table index).
    pub fn imageIndex(self: *const Doc, run_index: u32) u32 {
        assert(self.runs.items(.kind)[run_index] == .image);
        const runs = self.images.items(.run);
        const at = std.sort.lowerBound(u32, runs, run_index, orderU32);
        assert(at < runs.len and runs[at] == run_index); // every image run has its entry
        return @intCast(at);
    }

    pub fn linkHref(self: *const Doc, link_index: u32) []const u8 {
        const l = self.links.get(link_index);
        return self.str(l.href_start, l.href_len);
    }

    pub fn linkTitle(self: *const Doc, link_index: u32) []const u8 {
        const l = self.links.get(link_index);
        return self.str(l.title_start, l.title_len);
    }

    /// Pre-order contiguity: the subtree of `index` is the range [index, end). Every block in
    /// it has a parent ≥ `index`; the first block whose parent is outside ends the range.
    pub fn subtreeEnd(self: *const Doc, index: u32) u32 {
        const parents = self.blocks.items(.parent);
        var end = index + 1;
        while (end < parents.len) : (end += 1) {
            const parent = parents[end];
            if (parent == none or parent < index) break;
        }
        return end;
    }
};

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

test "highlightRange: spans are found by block and stay sorted" {
    var doc: Doc = .{ .source = "", .ir_arena = undefined, .strings = undefined };
    defer doc.highlights.deinit(std.testing.allocator);
    try doc.highlights.append(std.testing.allocator, .{ .block = 2, .start = 0, .end = 3, .class = .keyword });
    try doc.highlights.append(std.testing.allocator, .{ .block = 2, .start = 5, .end = 9, .class = .string });
    try doc.highlights.append(std.testing.allocator, .{ .block = 7, .start = 1, .end = 2, .class = .comment });
    const second = doc.highlightRange(2);
    try std.testing.expectEqualSlices(u32, &.{ 0, 5 }, second.start);
    try std.testing.expectEqualSlices(u32, &.{ 3, 9 }, second.end);
    try std.testing.expectEqualSlices(SyntaxClass, &.{ .keyword, .string }, second.class);
    try std.testing.expectEqual(1, doc.highlightRange(7).len());
    try std.testing.expectEqual(0, doc.highlightRange(0).len());
    try std.testing.expectEqual(0, doc.highlightRange(none).len());
}

test "Style is 16 bits and packs the named flags" {
    try std.testing.expectEqual(@as(usize, 2), @sizeOf(Style));
    const s: Style = .{ .bold = true, .link = true };
    try std.testing.expect(s.bold and s.link and !s.italic);
    try std.testing.expectEqual(@as(u16, 0b10_0000_0001), @as(u16, @bitCast(s)));
}
