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

const BoundedArena = core.BoundedArena;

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
    footnote_def,
    image_block, // M5
};

pub const RunKind = enum(u8) {
    text,
    soft_break,
    hard_break,
    math_inline, // M7
    image,
    footnote_ref,
    checkbox, // task 3 pass
    emoji, // task 3 pass
};

pub const LinkKind = enum(u8) {
    external,
    anchor,
    local_md,
    local_file,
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
    _pad: u6 = 0,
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
    /// `footnote_defs`); `none` when the kind has no side table.
    attr: u32,
    /// Memo key (DESIGN §4.5); top-level blocks only, 0 otherwise.
    key: u64,
};

pub const Run = struct {
    kind: RunKind,
    /// Byte offset into `source` (flag clear) or the strings arena (flag set).
    text_start: u32,
    text_len: u32,
    style: Style,
    /// Index into `links`, or `none`.
    link: u32,
};

pub const Link = struct {
    href_start: u32,
    href_len: u32,
    title_start: u32,
    title_len: u32,
    kind: LinkKind,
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
    /// Order of first reference, filled by the task-3 pass (0 until then).
    ordinal: u32,
    block: u32,
};

pub const Doc = struct {
    source: []const u8,
    blocks: std.MultiArrayList(Block) = .{},
    runs: std.MultiArrayList(Run) = .{},
    links: std.MultiArrayList(Link) = .{},
    headings: std.MultiArrayList(Heading) = .{},
    lists: std.MultiArrayList(ListAttr) = .{},
    codes: std.MultiArrayList(CodeAttr) = .{},
    tables: std.MultiArrayList(TableAttr) = .{},
    footnote_defs: std.MultiArrayList(FootnoteDef) = .{},
    table_aligns: std.ArrayList(u8) = .empty,
    /// Byte offset of each line's first byte (line_starts[0] == 0); sourcepos → offsets.
    line_starts: std.ArrayList(u32) = .empty,
    ir_arena: *BoundedArena,
    strings: *BoundedArena,
    /// Hash of all link targets + footnote labels (DESIGN §4.5 defs_hash).
    defs_hash: u64 = 0,

    pub fn deinit(self: *Doc) void {
        const gpa = self.ir_arena.allocator();
        self.blocks.deinit(gpa);
        self.runs.deinit(gpa);
        self.links.deinit(gpa);
        self.headings.deinit(gpa);
        self.lists.deinit(gpa);
        self.codes.deinit(gpa);
        self.tables.deinit(gpa);
        self.footnote_defs.deinit(gpa);
        self.table_aligns.deinit(gpa);
        self.line_starts.deinit(gpa);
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
        var end = index + 1;
        while (end < self.blocks.len) : (end += 1) {
            const parent = self.blocks.get(end).parent;
            if (parent == none or parent < index) break;
        }
        return end;
    }
};

test "Style is 16 bits and packs the named flags" {
    try std.testing.expectEqual(@as(usize, 2), @sizeOf(Style));
    const s: Style = .{ .bold = true, .link = true };
    try std.testing.expect(s.bold and s.link and !s.italic);
    try std.testing.expectEqual(@as(u16, 0b10_0000_0001), @as(u16, @bitCast(s)));
}