//! The cmark tree → flat IR bridge (DESIGN §4.4). One pre-order walk: block nodes become
//! `Block`s (children contiguous after their parent), inline nesting flattens to `Style` bits
//! plus a link index on `Run`s. Block sourcepos (line/column) becomes byte offsets via a
//! line-start table. Top-level blocks get memo keys (§4.5). Pure over explicit inputs; the only
//! allocations are in the two borrowed arenas.
//!
//! Degradations until later milestones (listed in DESIGN §18): raw inline HTML stays a text run
//! (M5 tokenizes it); an image's alt text is collected into the image run; tasklist checkboxes
//! and emoji shortcodes are emitted here (task 3); alerts, footnotes and slugs are `passes.zig`.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const cmark = @import("cmark.zig");
const ir = @import("ir.zig");
const emoji = @import("emoji.zig");
const vs16 = @import("vs16.zig");
const passes = @import("passes.zig");

const BoundedArena = core.BoundedArena;
const assert = std.debug.assert;
const none = ir.none;

pub const Error = error{ DocumentTooComplex, OutOfMemory, ArenaCapacity };

/// Builds the IR for `source` (which `tree` was parsed from) in the two arenas.
pub fn build(ir_arena: *BoundedArena, strings: *BoundedArena, source: []const u8, tree: cmark.Tree) Error!ir.Doc {
    var doc = try buildPart(ir_arena, strings, source, tree);
    errdefer doc.deinit();
    const gpa = ir_arena.allocator();
    try doc.definitions.ensureTotalCapacityPrecise(gpa, tree.definitions.list.len);
    for (tree.definitions.list) |definition| doc.definitions.appendAssumeCapacity(.{
        .label = try doc.copyString(definition.label),
        .url = try doc.copyString(definition.url),
        .title = try doc.copyString(definition.title),
    });
    doc.definitions_complete = tree.definitions.complete;
    try finish(&doc);
    doc.strings_full_bytes = strings.usedBytes();
    return doc;
}

/// The walk alone: blocks, runs and side tables, without memo keys or passes. Incremental
/// reparse builds a window's IR with it, splices it in, then `finish`es the whole document.
pub fn buildPart(ir_arena: *BoundedArena, strings: *BoundedArena, source: []const u8, tree: cmark.Tree) Error!ir.Doc {
    var doc: ir.Doc = .{ .source = source, .ir_arena = ir_arena, .strings = strings };
    errdefer doc.deinit();
    const gpa = ir_arena.allocator();
    try buildLineStarts(&doc, gpa, source);

    var builder: Builder = .{ .doc = &doc, .gpa = gpa };
    try builder.findReplacements(source);
    // cmark's getters lazily allocate through the tree's arena, so the walk runs under the
    // same enter/leave + jump scope as a parse (exhaustion → clean error.ArenaCapacity).
    cmark.enter(tree.arena);
    defer cmark.leave();
    var scope: cmark.JmpScope = .{};
    scope.arm();
    defer scope.end();
    if (cmark.setjmp(&scope.env) != 0) return error.ArenaCapacity;
    try builder.walk(tree);
    assert(doc.blocks.len == 0 or doc.tops.items.len == topLevelCount(&doc));
    return doc;
}

/// Memo keys (§4.5), then the passes (§4.3: alerts, footnotes, slugs), over the whole document.
/// Only reads what the walk built, so a spliced IR finishes exactly like a fresh one.
pub fn finish(doc: *ir.Doc) Error!void {
    finishKeys(doc, null);
    try passes.run(doc);
}

/// `finish` for a spliced IR (ADR-044) whose top-level blocks outside `window` (indices into
/// `tops`) kept their keys: unless `defs_hash` changed from `old_defs_hash`, only the window's
/// blocks and the footnotes section (its key counts references) are keyed again. A kept key is
/// the one a full parse computes: same kind, bytes, list attributes and `defs_hash`.
pub fn finishSpliced(doc: *ir.Doc, window: [2]u32, old_defs_hash: u64) Error!void {
    finishKeys(doc, .{ .window = window, .old_defs_hash = old_defs_hash });
    try passes.run(doc);
}

fn topLevelCount(doc: *const ir.Doc) usize {
    var count: usize = 0;
    var child = doc.blocks.items(.first_child)[0];
    while (child != none) : (child = doc.blocks.items(.next_sibling)[child]) count += 1;
    return count;
}

/// Line starts as cmark counts lines: after `\n`, `\r\n`, or a `\r` alone (a CR-only file,
/// or a stray CR, would otherwise map every later block to the wrong line: M2 review).
fn buildLineStarts(doc: *ir.Doc, gpa: std.mem.Allocator, source: []const u8) !void {
    try doc.line_starts.append(gpa, 0);
    for (source, 0..) |byte, i| {
        const line_end = byte == '\n' or (byte == '\r' and (i + 1 == source.len or source[i + 1] != '\n'));
        if (line_end and i + 1 < source.len) try doc.line_starts.append(gpa, @intCast(i + 1));
    }
    assert(doc.line_starts.items[0] == 0);
}

/// `lists`: lists among this block and its ancestors, saturating (cmark caps list nesting per
/// line, not per document: tab-indented continuations stack it without bound, M2 review). Layout
/// lays anything past `limits.layout_nesting_max` flat, and markers past depth 2 are all squares.
/// cmark's `utf8proc_valid`: the sequence's length, or minus the bytes an invalid one skips.
fn utf8Valid(b: []const u8) i32 {
    const length: u32 = switch (b[0]) {
        0xC0...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF7 => 4,
        else => return -1, // a continuation byte, or 0xF8...0xFF
    };
    if (length > b.len) return -@as(i32, @intCast(b.len));
    for (1..length) |k| {
        if (b[k] & 0xC0 != 0x80) return -@as(i32, @intCast(k));
    }
    const bad = switch (length) {
        2 => b[0] < 0xC2, // overlong
        3 => (b[0] == 0xE0 and b[1] < 0xA0) or (b[0] == 0xED and b[1] >= 0xA0), // overlong, surrogate
        else => (b[0] == 0xF0 and b[1] < 0x90) or (b[0] >= 0xF4 and (b[0] > 0xF4 or b[1] >= 0x90)),
    };
    return if (bad) -@as(i32, @intCast(length)) else @intCast(length);
}

/// Where cmark's processed text differs from the raw source: one per replaced sequence (a NUL or
/// an invalid UTF-8 sequence, which became a 3-byte U+FFFD), in source order. `raw_end` and
/// `processed_end` are both offsets from the start of the source, just past the sequence.
/// Replacements that end at or before raw offset `raw` (they are sorted, and don't overlap).
fn countBefore(fixes: []const Replacement, raw: u32) usize {
    var low: usize = 0;
    var high: usize = fixes.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (fixes[mid].raw_end <= raw) low = mid + 1 else high = mid;
    }
    return low;
}

/// Processed can be shorter than raw: an invalid 4-byte sequence becomes one 3-byte U+FFFD (M2
/// re-probe), so shifts between the two are signed.
const Replacement = struct { raw_start: u32, raw_end: u32, processed_end: u64 };

const BlockFrame = struct { index: u32, last_child: u32, lists: u16 };
const InlineFrame = struct { style: ir.Style, link: u32, parent: ir.Style.CodeParent };

const Builder = struct {
    doc: *ir.Doc,
    gpa: std.mem.Allocator,
    block_stack: std.ArrayList(BlockFrame) = .empty,
    inline_stack: std.ArrayList(InlineFrame) = .empty,
    cur_style: ir.Style = .{},
    cur_link: u32 = none,
    /// The innermost open inline element, as inline code's `code_parent` names it.
    cur_parent: ir.Style.CodeParent = .other,
    /// The leaf block currently collecting runs (paragraph/heading/cell/code), or none.
    cur_leaf: u32 = none,
    /// Image alt collection: while set, inline text appends here instead of emitting runs.
    alt: ?std.ArrayList(u8) = null,
    alt_run: u32 = none,
    /// Images nested inside the collected alt (`![a ![b](u)](v)`): they add only their text.
    alt_depth: u32 = 0,
    /// Task item whose checkbox is still to be emitted (as the first run of its first child
    /// paragraph), or none. cmark consumed the `[ ]` marker, so only the tree knows the state.
    task_item: u32 = none,
    /// The source holds a NUL or invalid UTF-8, so cmark's columns aren't byte columns.
    /// cmark's replacements in a dirty source (a NUL or invalid UTF-8), empty for a clean one.
    replacements: std.ArrayList(Replacement) = .empty,
    task_checked: bool = false,
    /// The `footnotes` section, once the first definition opened it (cmark moves every
    /// definition to the end of the document, in reference order), or none.
    footnotes: u32 = none,

    fn walk(self: *Builder, tree: cmark.Tree) !void {
        var iter = try tree.iterator();
        defer iter.deinit();
        while (iter.next()) |step| {
            const kind = step.node.kind();
            switch (step.event) {
                .enter => try self.enter(kind, step.node),
                .exit => try self.exit(kind, step.node),
            }
        }
        assert(self.block_stack.items.len == 0);
        assert(self.inline_stack.items.len == 0);
    }

    fn enter(self: *Builder, kind: cmark.Kind, node: cmark.Node) !void {
        if (blockKind(kind)) |bk| return self.enterBlock(bk, kind, node);
        try self.enterInline(kind, node);
    }

    fn exit(self: *Builder, kind: cmark.Kind, node: cmark.Node) !void {
        _ = node;
        if (blockKind(kind) != null) return self.exitBlock(kind);
        try self.exitInline(kind);
    }

    // --- blocks ---

    fn enterBlock(self: *Builder, bk: ir.BlockKind, kind: cmark.Kind, node: cmark.Node) !void {
        if (self.doc.blocks.len >= limits.ir_blocks_max) return error.DocumentTooComplex;
        const pos = node.sourcepos();
        // cmark-gfm gives no position (line 0) to the paragraph a table interrupts (its last lines
        // became the table's header): anchor it after what precedes it, which is where a parse of
        // any text window holding it puts it too (ADR-044).
        const unknown = pos.start_line == 0 and bk != .document;
        const src_start = if (unknown) self.anchor() else self.offset(pos.start_line, pos.start_column, false);
        // cmark can report an HTML block's end column one before its start column on the same
        // line (e.g. a comment-only block); the IR invariant is src_end >= src_start.
        const src_end = if (unknown) src_start else @max(src_start, self.offset(pos.end_line, pos.end_column, true));
        if (bk == .footnote_def and self.footnotes == none) try self.openFootnotes(src_start);
        const parent: u32 = if (self.block_stack.items.len > 0) self.block_stack.items[self.block_stack.items.len - 1].index else none;
        // Only definitions go straight into the section's list, and they come last.
        assert((self.footnotes != none and parent == self.footnotes + 1) == (bk == .footnote_def));
        if (parent == 0) try self.doc.tops.append(self.gpa, self.doc.mark(@intCast(self.doc.blocks.len)));
        try self.appendBlock(bk, parent, src_start, src_end);
        const index: u32 = @intCast(self.doc.blocks.len - 1);
        if (unknown) self.setField(index, .pos_unknown, true);
        // cmark's iterator emits ENTER only (no EXIT) for leaf nodes, so a leaf block is
        // finished here and never pushed; container blocks are pushed and popped on EXIT.
        const cmark_leaf = isCmarkLeafBlock(kind);
        if (!cmark_leaf) try self.pushFrame(index, bk == .list);
        if (bk == .footnote_def) {
            // The section and its list span the definitions' source, which cmark reorders by
            // first reference: the earliest start to the latest end.
            for ([2]u32{ self.footnotes, self.footnotes + 1 }) |wrapper| {
                const block = self.doc.blocks.get(wrapper);
                self.setField(wrapper, .src_start, @min(block.src_start, src_start));
                self.setField(wrapper, .src_end, @max(block.src_end, src_end));
            }
        }
        try self.finishEnter(bk, node, index, cmark_leaf, parent);
    }

    /// GitHub's `<section class="footnotes"><ol>` around the definitions: a `footnotes` block in
    /// the document, holding an ordered loose list (GitHub's `li > p` margins, decimal markers).
    fn openFootnotes(self: *Builder, src_start: u32) !void {
        assert(self.block_stack.items.len == 1); // the document's direct children
        if (self.doc.blocks.len + 2 >= limits.ir_blocks_max) return error.DocumentTooComplex;
        self.footnotes = @intCast(self.doc.blocks.len);
        try self.doc.tops.append(self.gpa, self.doc.mark(self.footnotes));
        try self.appendBlock(.footnotes, 0, src_start, src_start);
        try self.pushFrame(self.footnotes, false);
        try self.appendBlock(.list, self.footnotes, src_start, src_start);
        try self.pushFrame(self.footnotes + 1, true);
        const attr: u32 = @intCast(self.doc.lists.len);
        try self.doc.lists.append(self.gpa, .{ .start = 1, .tight = false, .ordered = true, .delim = '.', .depth = 0 });
        self.setField(self.footnotes + 1, .attr, attr);
    }

    /// Where a block without a position goes: after its previous sibling, else at its parent's start.
    fn anchor(self: *const Builder) u32 {
        const frames = self.block_stack.items;
        if (frames.len == 0) return 0;
        const top = frames[frames.len - 1];
        const blocks = self.doc.blocks.slice();
        return if (top.last_child != none) blocks.items(.src_end)[top.last_child] else blocks.items(.src_start)[top.index];
    }

    fn pushFrame(self: *Builder, index: u32, is_list: bool) !void {
        const outer: u16 = if (self.block_stack.items.len > 0) self.block_stack.items[self.block_stack.items.len - 1].lists else 0;
        try self.block_stack.append(self.gpa, .{ .index = index, .last_child = none, .lists = outer +| @intFromBool(is_list) });
    }

    /// Appends a block under `parent` (the newest child: pre-order), not yet pushed.
    fn appendBlock(self: *Builder, bk: ir.BlockKind, parent: u32, src_start: u32, src_end: u32) !void {
        const index: u32 = @intCast(self.doc.blocks.len);
        try self.doc.blocks.append(self.gpa, .{
            .kind = bk,
            .parent = parent,
            .first_child = none,
            .next_sibling = none,
            .src_start = src_start,
            .src_end = src_end,
            .run_start = none,
            .run_len = 0,
            .attr = none,
            .key = 0,
        });
        // Link into the parent's child list (pre-order: this is the parent's newest child).
        if (parent != none) {
            const frame = &self.block_stack.items[self.block_stack.items.len - 1];
            assert(frame.index == parent);
            if (self.doc.blocks.get(parent).first_child == none) {
                self.setField(parent, .first_child, index);
            } else {
                self.setField(frame.last_child, .next_sibling, index);
            }
            frame.last_child = index;
        }
    }

    fn finishEnter(self: *Builder, bk: ir.BlockKind, node: cmark.Node, index: u32, cmark_leaf: bool, parent: u32) !void {
        try self.sideTable(bk, node, index);
        if (bk == .item and node.isTaskItem()) {
            self.task_item = index;
            self.task_checked = node.tasklistChecked();
        }
        // The task item's first child decides its checkbox: GitHub puts it at the start of a
        // leading paragraph; an item whose first child is anything else (a code block, or a
        // setext heading: `- [ ] Title\n  ---`) gets none (DESIGN §18).
        const checkbox = parent != none and parent == self.task_item;
        if (checkbox) {
            assert(self.doc.blocks.get(parent).first_child == index);
            self.task_item = none;
        }
        if (isLeafText(bk)) {
            self.cur_leaf = index;
            self.setField(index, .run_start, @as(u32, @intCast(self.doc.runs.len)));
            if (checkbox and bk == .paragraph) {
                const kind_run: ir.RunKind = if (self.task_checked) .checkbox_checked else .checkbox_unchecked;
                try self.appendRun(.{ .kind = kind_run, .text_start = 0, .text_len = 0, .style = .{}, .link = none });
            } else if (checkbox and bk == .heading) {
                // GitHub keeps the consumed marker as the heading's text (`<h2>[ ] Title</h2>`).
                if (self.taskMarker(index)) |marker| {
                    const ref = try self.copyStrings(marker);
                    try self.appendRun(.{ .kind = .text, .text_start = ref.start, .text_len = ref.len, .style = .{}, .link = none });
                }
            }
            if (bk == .code or bk == .html) try self.emitLeafContent(node);
            if (cmark_leaf) {
                self.setField(index, .run_len, @as(u32, @intCast(self.doc.runs.len - self.doc.blocks.get(index).run_start)));
                self.cur_leaf = none;
            }
        }
    }

    fn exitBlock(self: *Builder, kind: cmark.Kind) !void {
        if (kind == .document and self.footnotes != none) {
            // The section's list, then the section, close before the document.
            const list = self.block_stack.pop().?;
            const section = self.block_stack.pop().?;
            assert(list.index == self.footnotes + 1 and section.index == self.footnotes);
        }
        const frame = self.block_stack.pop().?;
        if (frame.index == self.task_item) self.task_item = none; // no leading paragraph
        if (isLeafText(blockKind(kind).?)) {
            const start = self.doc.blocks.get(frame.index).run_start;
            self.setField(frame.index, .run_len, @as(u32, @intCast(self.doc.runs.len - start)));
            self.cur_leaf = none;
        }
    }

    /// Partial-field update helper: MultiArrayList.set replaces a whole element, so read-modify-write.
    fn setField(self: *Builder, index: u32, comptime field: std.meta.FieldEnum(ir.Block), value: anytype) void {
        var block = self.doc.blocks.get(index);
        @field(block, @tagName(field)) = value;
        self.doc.blocks.set(index, block);
    }

    fn sideTable(self: *Builder, bk: ir.BlockKind, node: cmark.Node, index: u32) !void {
        const attr: u32 = switch (bk) {
            .heading => blk: {
                if (self.doc.headings.len >= limits.ir_headings_max) return error.DocumentTooComplex;
                const a: u32 = @intCast(self.doc.headings.len);
                try self.doc.headings.append(self.gpa, .{ .level = node.headingLevel(), .slug_start = 0, .slug_len = 0, .block = index });
                break :blk a;
            },
            .list => blk: {
                const a: u32 = @intCast(self.doc.lists.len);
                const info = node.listInfo();
                // Depth = ancestor lists (the current list is already on the stack, top).
                const top = self.block_stack.items[self.block_stack.items.len - 1];
                assert(top.index == index and top.lists >= 1);
                const depth: u16 = top.lists - 1;
                try self.doc.lists.append(self.gpa, .{ .start = info.start, .tight = info.tight, .ordered = info.ordered, .delim = info.delim, .depth = depth });
                break :blk a;
            },
            .code => blk: {
                const a: u32 = @intCast(self.doc.codes.len);
                try self.doc.codes.append(self.gpa, try self.codeAttr(node, index));
                break :blk a;
            },
            .table => blk: {
                const a: u32 = @intCast(self.doc.tables.len);
                try self.doc.tables.append(self.gpa, try self.tableAttr(node));
                break :blk a;
            },
            .footnote_def => blk: {
                const a: u32 = @intCast(self.doc.footnote_defs.len);
                const label = node.literal() orelse "";
                const ref = try self.copyStrings(label);
                try self.doc.footnote_defs.append(self.gpa, .{ .label_start = ref.start, .label_len = ref.len, .ordinal = 0, .ref_count = 0, .block = index });
                break :blk a;
            },
            else => none,
        };
        if (attr != none) self.setField(index, .attr, attr);
    }

    fn codeAttr(self: *Builder, node: cmark.Node, index: u32) !ir.CodeAttr {
        const info = node.fenceInfo();
        const info_ref = try self.copyStrings(info);
        const lang = std.mem.sliceTo(info, ' ');
        const lang_ref = try self.copyStrings(lang);
        const src_start = self.doc.blocks.get(index).src_start;
        return .{
            .lang_start = lang_ref.start,
            .lang_len = lang_ref.len,
            .info_start = info_ref.start,
            .info_len = info_ref.len,
            .fenced = isFencedSource(self.doc.source[src_start..]),
        };
    }

    fn tableAttr(self: *Builder, node: cmark.Node) !ir.TableAttr {
        const columns = node.tableColumns();
        const aligns = node.tableAlignments();
        const start: u32 = @intCast(self.doc.table_aligns.items.len);
        try self.doc.table_aligns.appendSlice(self.gpa, aligns);
        return .{ .columns = columns, .aligns_start = start, .aligns_len = @intCast(aligns.len) };
    }

    fn emitLeafContent(self: *Builder, node: cmark.Node) !void {
        const text = node.literal() orelse "";
        const ref = try self.copyStrings(text);
        try self.appendRun(.{ .kind = .text, .text_start = ref.start, .text_len = ref.len, .style = .{}, .link = none });
    }

    // --- inlines ---

    fn enterInline(self: *Builder, kind: cmark.Kind, node: cmark.Node) !void {
        switch (kind) {
            .emph, .strong, .strikethrough, .link => {
                try self.inline_stack.append(self.gpa, .{ .style = self.cur_style, .link = self.cur_link, .parent = self.cur_parent });
                self.cur_parent = .other;
                switch (kind) {
                    .emph => self.cur_style.italic = true,
                    .strong => self.cur_style.bold = true,
                    .strikethrough => {
                        self.cur_style.strike = true;
                        self.cur_style.strike_in_link = self.cur_style.link;
                        self.cur_parent = .del;
                    },
                    .link => {
                        self.cur_link = try self.addLink(node);
                        self.cur_style.link = true;
                        self.cur_parent = .link;
                    },
                    else => unreachable,
                }
            },
            .html_inline => {
                const text = node.literal() orelse "";
                if (self.alt) |*alt| {
                    try alt.appendSlice(self.gpa, text);
                    return;
                }
                try self.emitRun(.html_inline, text, self.cur_style); // no emoji/VS16 split: verbatim
            },
            .text, .code, .custom_inline => {
                const text = node.literal() orelse "";
                if (self.alt) |*alt| {
                    try alt.appendSlice(self.gpa, text);
                    return;
                }
                var style = self.cur_style;
                if (kind == .code) {
                    style.code = true;
                    // `del code` matches any code under a `del`; `inherit` takes its parent's lines.
                    if (style.strike) style.code_parent = self.cur_parent;
                }
                try self.emitText(text, style);
            },
            .soft_break => {
                if (self.alt) |*alt| {
                    try alt.append(self.gpa, ' ');
                    return;
                }
                try self.appendRun(.{ .kind = .soft_break, .text_start = 0, .text_len = 0, .style = self.cur_style, .link = none });
            },
            .hard_break => {
                if (self.alt) |*alt| {
                    try alt.append(self.gpa, '\n');
                    return;
                }
                try self.appendRun(.{ .kind = .hard_break, .text_start = 0, .text_len = 0, .style = self.cur_style, .link = none });
            },
            .footnote_reference => {
                const label = node.literal() orelse "";
                if (self.alt) |*alt| {
                    try alt.appendSlice(self.gpa, label);
                    return;
                }
                const ref = try self.copyStrings(label);
                try self.appendRun(.{ .kind = .footnote_ref, .text_start = ref.start, .text_len = ref.len, .style = self.cur_style, .link = none });
            },
            .image => {
                if (self.alt != null) {
                    self.alt_depth += 1;
                    return;
                }
                const link = try self.addLink(node);
                const run_index: u32 = @intCast(self.doc.runs.len);
                try self.appendRun(.{ .kind = .image, .text_start = 0, .text_len = 0, .style = self.cur_style, .link = self.cur_link });
                try self.doc.images.append(self.gpa, .{ .run = run_index, .src = link });
                self.alt_run = run_index;
                self.alt = .empty;
            },
            else => {},
        }
    }

    fn exitInline(self: *Builder, kind: cmark.Kind) !void {
        switch (kind) {
            .emph, .strong, .strikethrough, .link => {
                const frame = self.inline_stack.pop().?;
                self.cur_style = frame.style;
                self.cur_link = frame.link;
                self.cur_parent = frame.parent;
            },
            .image => {
                if (self.alt_depth > 0) {
                    self.alt_depth -= 1;
                    return;
                }
                var alt = self.alt.?; // set by enterInline's image branch
                defer alt.deinit(self.gpa);
                const ref = try self.copyStrings(alt.items);
                var run = self.doc.runs.get(self.alt_run);
                run.text_start = ref.start;
                run.text_len = ref.len;
                self.doc.runs.set(self.alt_run, run);
                self.alt = null;
                self.alt_run = none;
            },
            else => {},
        }
    }

    /// One cmark text node → text runs, with `:shortcode:`s split out as emoji runs and VS16
    /// sequences marked `g_emoji` (never in code). Splitting here, while runs are appended, avoids
    /// rebuilding the SoA run list later.
    fn emitText(self: *Builder, text: []const u8, style: ir.Style) !void {
        if (style.code or text.len == 0) return self.emitRun(.text, text, style);
        var from: usize = 0;
        while (emoji.findNext(text, from)) |m| : (from = m.end) {
            assert(m.start >= from and m.end <= text.len);
            if (m.start > from) try self.emitPlain(text[from..m.start], style);
            var shortcode_style = style;
            shortcode_style.g_emoji = std.mem.indexOf(u8, m.emoji, "\u{FE0F}") != null;
            try self.emitRun(.emoji, m.emoji, shortcode_style);
        }
        if (from < text.len) try self.emitPlain(text[from..], style);
    }

    /// Text without shortcodes: text runs, with each VS16 sequence a `g_emoji` run of its own.
    fn emitPlain(self: *Builder, text: []const u8, style: ir.Style) !void {
        assert(text.len > 0 and !style.code);
        var from: usize = 0;
        while (vs16.findNext(text, from)) |range| : (from = range.end) {
            if (range.start > from) try self.emitRun(.text, text[from..range.start], style);
            var emoji_style = style;
            emoji_style.g_emoji = true;
            try self.emitRun(.text, text[range.start..range.end], emoji_style);
        }
        if (from < text.len) try self.emitRun(.text, text[from..], style);
    }

    fn emitRun(self: *Builder, kind: ir.RunKind, text: []const u8, style: ir.Style) !void {
        const ref = try self.copyStrings(text);
        try self.appendRun(.{ .kind = kind, .text_start = ref.start, .text_len = ref.len, .style = style, .link = self.cur_link });
    }

    fn appendRun(self: *Builder, run: ir.Run) !void {
        if (self.doc.runs.len >= limits.ir_runs_max) return error.DocumentTooComplex;
        assert(self.cur_leaf != none); // runs only inside a leaf text block
        try self.doc.runs.append(self.gpa, run);
    }

    fn addLink(self: *Builder, node: cmark.Node) !u32 {
        if (self.doc.links.len >= limits.ir_links_max) return error.DocumentTooComplex;
        const href = node.url();
        const title = node.title();
        const href_ref = try self.copyStrings(href);
        const title_ref = try self.copyStrings(title);
        const index: u32 = @intCast(self.doc.links.len);
        try self.doc.links.append(self.gpa, .{
            .href_start = href_ref.start,
            .href_len = href_ref.len,
            .title_start = title_ref.start,
            .title_len = title_ref.len,
            .kind = classifyLink(href),
        });
        return index;
    }

    // --- helpers ---


    /// The `[ ] ` / `[x] ` marker cmark consumed before block `index`'s text, from the source:
    /// the bytes from the `[` on the same line up to the block's start, or null if not found.
    fn taskMarker(self: *Builder, index: u32) ?[]const u8 {
        const src = self.doc.source;
        const end = self.doc.blocks.get(index).src_start;
        assert(end <= src.len);
        var i = end;
        while (i > 0) {
            i -= 1;
            if (src[i] == '\n' or src[i] == '\r') return null;
            if (src[i] == '[') return if (end - i >= 4) src[i..end] else null;
        }
        return null;
    }

    /// Copy bytes into the strings arena, returning a flagged reference.
    fn copyStrings(self: *Builder, text: []const u8) !ir.StrRef {
        return self.doc.copyString(text);
    }

    /// sourcepos (1-based line/column) → byte offset. `end` selects the exclusive end convention.
    /// cmark's columns count its processed line, where each NUL and each invalid UTF-8 sequence
    /// became a 3-byte U+FFFD; a dirty source maps them back to raw bytes (M2 review). A binary
    /// search over the replacements: O(log n) whatever the query order (a walk from the line's
    /// start was quadratic under deep nesting, M2 review re-probe).
    fn offset(self: *Builder, line: u32, column: u32, end: bool) u32 {
        if (line == 0) return 0;
        const line_index = line - 1;
        const src = self.doc.source;
        if (line_index >= self.doc.line_starts.items.len) return @intCast(src.len);
        const base = self.doc.line_starts.items[line_index];
        const col = if (end) column else column -| 1;
        const fixes = self.replacements.items;
        // The line's end: cmark's column never passes it (the old walk stopped there too), and a
        // span clamped to it can't run into the next block whatever the mapping says.
        var line_end: usize = if (line_index + 1 < self.doc.line_starts.items.len) self.doc.line_starts.items[line_index + 1] else src.len;
        while (line_end > base and (src[line_end - 1] == '\n' or src[line_end - 1] == '\r')) line_end -= 1;
        assert(line_end <= src.len);
        if (fixes.len == 0) return @intCast(@max(@min(@as(u64, base) + col, line_end), base));
        // The line's start in processed bytes: replacements before it shift it.
        const before = countBefore(fixes, base);
        const shift: i64 = if (before == 0) 0 else @as(i64, @intCast(fixes[before - 1].processed_end)) - fixes[before - 1].raw_end;
        const target_signed: i64 = @as(i64, base) + shift + col;
        assert(target_signed >= 0);
        const target: u64 = @intCast(target_signed);
        // The last replacement that ends at or before the target, then identity from its end.
        var low: usize = before;
        var high: usize = fixes.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (fixes[mid].processed_end <= target) low = mid + 1 else high = mid;
        }
        const from_raw: u64 = if (low == 0) 0 else fixes[low - 1].raw_end;
        const from_processed: u64 = if (low == 0) 0 else fixes[low - 1].processed_end;
        // `from` ends on this line before the target, or before the line: never past the target.
        assert(target >= from_processed);
        var raw: u64 = from_raw + (target - from_processed);
        // A target inside the next replacement's U+FFFD lands past its raw bytes.
        if (low < fixes.len and raw > fixes[low].raw_start) raw = fixes[low].raw_end;
        const result: u32 = @intCast(@min(raw, line_end));
        assert(result >= base or line_end < base);
        return @max(result, base);
    }

    /// Records cmark's replacements, line by line as cmark processes them: `S_parser_feed` first
    /// turns each NUL into U+FFFD, then `cmark_utf8proc_check` validates the line without its end
    /// (so a sequence cut by the line's end, or by a NUL's U+FFFD, is invalid there; M2 re-probe:
    /// `ab\xF0\x00c`). A line holding a NUL is rebuilt as cmark sees it, in two scratch lists
    /// (IR arena, ≤ 3× + 4× its length, once per such line: dirty sources only).
    fn findReplacements(self: *Builder, source: []const u8) !void {
        var processed: u64 = 0;
        var i: usize = 0;
        var line_bytes: std.ArrayList(u8) = .empty;
        var line_raw: std.ArrayList(u32) = .empty;
        while (i < source.len) {
            const line_end = std.mem.indexOfAnyPos(u8, source, i, "\r\n") orelse source.len;
            const line = source[i..line_end];
            if (std.mem.indexOfScalar(u8, line, 0) == null) {
                processed = try self.checkLine(line, null, i, processed);
            } else {
                line_bytes.clearRetainingCapacity();
                line_raw.clearRetainingCapacity();
                for (line, i..) |byte, raw| {
                    const as_seen: []const u8 = if (byte == 0) "\u{FFFD}" else &.{byte};
                    try line_bytes.appendSlice(self.gpa, as_seen);
                    try line_raw.appendNTimes(self.gpa, @intCast(raw), as_seen.len);
                }
                processed = try self.checkLine(line_bytes.items, line_raw.items, i, processed);
            }
            i = line_end;
            // The line's end, as is.
            while (i < source.len and (source[i] == '\r' or source[i] == '\n')) {
                i += 1;
                processed += 1;
            }
        }
    }

    /// `cmark_utf8proc_check` over one line as cmark has it (no NUL left): each valid sequence
    /// passes, each invalid one becomes U+FFFD. `raw_of` maps the line's bytes to the source's
    /// (null: the line is the source's bytes from `raw_base`). Records every step whose raw and
    /// processed lengths differ; returns the processed offset after the line.
    fn checkLine(self: *Builder, line: []const u8, raw_of: ?[]const u32, raw_base: usize, processed_start: u64) !u64 {
        assert(raw_of == null or raw_of.?.len == line.len);
        var processed = processed_start;
        var v: usize = 0;
        while (v < line.len) {
            assert(line[v] != 0);
            var n: usize = 1;
            var out: u32 = 1;
            if (line[v] >= 0x80) {
                const valid = utf8Valid(line[v..]);
                n = @abs(valid);
                out = if (valid > 0) @intCast(valid) else 3;
            }
            // A NUL's U+FFFD is never split: its lead is no continuation byte, and a valid
            // 3-byte sequence takes it whole.
            if (raw_of) |map| assert(v + n == line.len or map[v + n] != map[v + n - 1]);
            const raw_start = if (raw_of) |map| map[v] else raw_base + v;
            const raw_end = if (raw_of) |map| map[v + n - 1] + 1 else raw_base + v + n;
            processed += out;
            if (raw_end - raw_start != out) {
                try self.replacements.append(self.gpa, .{ .raw_start = @intCast(raw_start), .raw_end = @intCast(raw_end), .processed_end = processed });
            }
            v += n;
        }
        return processed;
    }
};

// --- keys (DESIGN §4.5) ---

const Kept = struct { window: [2]u32, old_defs_hash: u64 };

fn finishKeys(doc: *ir.Doc, kept: ?Kept) void {
    doc.defs_hash = defsHash(doc);
    // Top-level blocks are the document's children (block 0 is the document), filed in `tops`.
    if (doc.blocks.len == 0) return;
    const keys = doc.blocks.items(.key);
    const kinds = doc.blocks.items(.kind);
    const tops = doc.tops.items;
    const only = if (kept) |k| (if (k.old_defs_hash == doc.defs_hash) k.window else null) else null;
    for (tops, 0..) |mark, t| {
        const in_window = if (only) |w| t >= w[0] and t < w[1] else true;
        if (in_window or kinds[mark.block] == .footnotes) keys[mark.block] = blockKey(doc, mark.block);
    }
}

fn defsHash(doc: *const ir.Doc) u64 {
    var h = std.hash.XxHash3.init(0);
    const links = doc.links.slice();
    for (links.items(.href_start), links.items(.href_len), links.items(.title_start), links.items(.title_len)) |hs, hl, ts, tl| {
        h.update(doc.str(hs, hl));
        h.update(doc.str(ts, tl));
    }
    const defs = doc.footnote_defs.slice();
    for (defs.items(.label_start), defs.items(.label_len)) |start, len| h.update(doc.str(start, len));
    return h.final();
}

fn blockKey(doc: *const ir.Doc, index: u32) u64 {
    const block = doc.blocks.get(index);
    var h = std.hash.XxHash3.init(0);
    // Keys come before the passes, so a full parse keys an alert as the quote it was parsed as;
    // a spliced IR keys its unchanged alerts again (ADR-044). Alert-ness is in the span anyway.
    const kind: ir.BlockKind = if (block.kind == .alert) .quote else block.kind;
    h.update(&[_]u8{@intFromEnum(kind)});
    h.update(doc.source[block.src_start..block.src_end]);
    if (block.kind == .list and block.attr != none) {
        const la = doc.lists.get(block.attr);
        h.update(std.mem.asBytes(&la.start));
        h.update(&[_]u8{@intFromBool(la.tight)});
        h.update(std.mem.asBytes(&la.depth));
    }
    const end = doc.subtreeEnd(index);
    if (usesRefs(doc, index, end)) h.update(std.mem.asBytes(&doc.defs_hash));
    // A block without a position has no source bytes in the span above: hash its text.
    if (std.mem.findScalar(bool, doc.blocks.items(.pos_unknown)[index..end], true) != null) {
        const blocks = doc.blocks.slice();
        for (blocks.items(.run_start)[index..end], blocks.items(.run_len)[index..end]) |run_start, run_len| {
            for (run_start..run_start + run_len) |r| {
                const run = doc.runs.get(r);
                h.update(&[_]u8{@intFromEnum(run.kind)});
                h.update(doc.str(run.text_start, run.text_len));
            }
        }
    }
    return h.final();
}

/// A block depends on definitions if any run in its subtree is a link or footnote reference.
fn usesRefs(doc: *const ir.Doc, index: u32, end: u32) bool {
    const blocks = doc.blocks.slice();
    const kinds = doc.runs.items(.kind);
    const links = doc.runs.items(.link);
    for (blocks.items(.run_start)[index..end], blocks.items(.run_len)[index..end]) |run_start, run_len| {
        if (run_len == 0) continue;
        for (kinds[run_start..][0..run_len], links[run_start..][0..run_len]) |kind, link| {
            if (link != none or kind == .footnote_ref or kind == .image) return true;
        }
    }
    return false;
}

fn blockKind(kind: cmark.Kind) ?ir.BlockKind {
    return switch (kind) {
        .document => .document,
        .paragraph => .paragraph,
        .heading => .heading,
        .list => .list,
        .item => .item,
        .block_quote => .quote,
        .code_block => .code,
        .html_block, .custom_block => .html,
        .thematic_break => .hr,
        .footnote_definition => .footnote_def,
        .table => .table,
        .table_row => .row,
        .table_cell => .cell,
        else => null,
    };
}

fn isLeafText(bk: ir.BlockKind) bool {
    return bk == .paragraph or bk == .heading or bk == .cell or bk == .code or bk == .html;
}

/// cmark's iterator emits ENTER without EXIT for these block leaves (iterator.c S_is_leaf).
fn isCmarkLeafBlock(kind: cmark.Kind) bool {
    return kind == .code_block or kind == .thematic_break or kind == .html_block;
}

/// A code block is fenced when its source opens with ``` or ~~~ (up to 3 leading spaces);
/// cmark exposes no fenced flag, and indented code has empty fence info but so does a bare fence.
fn isFencedSource(rest: []const u8) bool {
    var i: usize = 0;
    while (i < rest.len and i < 3 and rest[i] == ' ') i += 1;
    return std.mem.startsWith(u8, rest[i..], "```") or std.mem.startsWith(u8, rest[i..], "~~~");
}

/// Link classification (DESIGN §4.4): anchor, local Markdown, local file, or external. A URI with
/// a scheme (RFC 3986: a letter, then letters, digits, `+`, `-`, `.`, then `:`, before any `/`,
/// `?` or `#`), or a network-path reference (`//host/x`, which GitHub resolves against https), is
/// external whatever the scheme: `file:`, `javascript:` and `vscode:` included. Which schemes may
/// be opened is the link-following milestone's allow-list, not the IR's (M2 review). Anything else
/// is a path; `.md`/`.markdown` (any case) before its `?query` or `#fragment` → local_md.
pub fn classifyLink(href: []const u8) ir.LinkKind {
    if (std.mem.startsWith(u8, href, "#")) return .anchor;
    if (hasScheme(href) or std.mem.startsWith(u8, href, "//")) return .external;
    const path_end = std.mem.indexOfAny(u8, href, "?#") orelse href.len;
    const path = href[0..path_end];
    if (std.ascii.endsWithIgnoreCase(path, ".md") or std.ascii.endsWithIgnoreCase(path, ".markdown")) return .local_md;
    return .local_file;
}

fn hasScheme(href: []const u8) bool {
    if (href.len == 0 or !std.ascii.isAlphabetic(href[0])) return false;
    for (href[1..]) |byte| {
        if (byte == ':') return true;
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.') return false;
    }
    return false;
}

test "classifyLink" {
    try std.testing.expectEqual(ir.LinkKind.anchor, classifyLink("#section"));
    try std.testing.expectEqual(ir.LinkKind.external, classifyLink("https://example.com"));
    try std.testing.expectEqual(ir.LinkKind.external, classifyLink("mailto:a@b.c"));
    try std.testing.expectEqual(ir.LinkKind.local_md, classifyLink("other.md"));
    try std.testing.expectEqual(ir.LinkKind.local_md, classifyLink("dir/other.md#x"));
    try std.testing.expectEqual(ir.LinkKind.local_file, classifyLink("image.png"));
    try std.testing.expectEqual(ir.LinkKind.local_file, classifyLink("/abs/path"));
    // M2 review: schemes in any case, scheme-relative links, and paths with a query.
    for ([_][]const u8{ "MAILTO:a@b.c", "tel:+1", "data:text/plain,x", "javascript:x()", "file:///etc/passwd", "vscode://x", "//evil.example/x" }) |href| {
        try std.testing.expectEqual(ir.LinkKind.external, classifyLink(href));
    }
    for ([_][]const u8{ "README.MD", "a.md?plain=1", "docs/Guide.Markdown#top" }) |href| {
        try std.testing.expectEqual(ir.LinkKind.local_md, classifyLink(href));
    }
    for ([_][]const u8{ "a:b/../c.png", "./x:y", "1http://x" }) |href| {
        _ = classifyLink(href); // total: never crashes
    }
    try std.testing.expectEqual(ir.LinkKind.local_file, classifyLink("./x:y"));
    try std.testing.expectEqual(ir.LinkKind.local_file, classifyLink("1http://x"));
}