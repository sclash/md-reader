//! The cmark tree → flat IR bridge (DESIGN §4.4). One pre-order walk: block nodes become
//! `Block`s (children contiguous after their parent), inline nesting flattens to `Style` bits
//! plus a link index on `Run`s. Block sourcepos (line/column) becomes byte offsets via a
//! line-start table. Top-level blocks get memo keys (§4.5). Pure over explicit inputs; the only
//! allocations are in the two borrowed arenas.
//!
//! Raw HTML is tokenized into styles, images, blocks and `<details>` (except in the spec oracle's
//! raw mode, where inline HTML stays a text run); an image's alt text is collected into the image
//! run; tasklist checkboxes and emoji shortcodes are emitted here; alerts, footnotes and slugs are
//! `passes.zig`.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const cmark = @import("cmark.zig");
const ir = @import("ir.zig");
const emoji = @import("emoji.zig");
const vs16 = @import("vs16.zig");
const html = @import("html.zig");
const passes = @import("passes.zig");
const frontmatter = @import("frontmatter.zig");

const BoundedArena = core.BoundedArena;
const assert = std.debug.assert;
const none = ir.none;

pub const Error = error{ DocumentTooComplex, OutOfMemory, ArenaCapacity };

/// What the walk does with raw HTML (M5 task 4). Production tokenizes it into styles, images,
/// blocks and `<details>`; the spec-structure oracle (`spec_test.zig`) asks for raw mode, where
/// inline HTML stays an `html_inline` run and blocks stay `.html`, exactly as cmark rendered them.
/// The tokenizer has its own tests and fuzz; this split keeps the bridge test about cmark.
pub const Options = struct { html: bool = true };

/// Builds the IR for `source` (which `tree` was parsed from) in the two arenas.
pub fn build(ir_arena: *BoundedArena, strings: *BoundedArena, source: []const u8, tree: cmark.Tree) Error!ir.Doc {
    return buildWith(ir_arena, strings, source, tree, .{});
}

/// `build` without HTML tokenization, for the cmark structure oracle.
pub fn buildRaw(ir_arena: *BoundedArena, strings: *BoundedArena, source: []const u8, tree: cmark.Tree) Error!ir.Doc {
    return buildWith(ir_arena, strings, source, tree, .{ .html = false });
}

pub fn buildWith(ir_arena: *BoundedArena, strings: *BoundedArena, source: []const u8, tree: cmark.Tree, options: Options) Error!ir.Doc {
    return buildWithOptions(ir_arena, strings, source, tree, options, null);
}

/// Builds the IR with leading YAML frontmatter (if `front_matter` is present) from a tree parsed
/// over the masked copy; `source` stays the original bytes for offsets and `Y`.
pub fn buildWithFrontMatter(
    ir_arena: *BoundedArena,
    strings: *BoundedArena,
    source: []const u8,
    tree: cmark.Tree,
    front_matter: ?frontmatter.Parsed,
) Error!ir.Doc {
    return buildWithOptions(ir_arena, strings, source, tree, .{}, front_matter);
}

fn buildWithOptions(
    ir_arena: *BoundedArena,
    strings: *BoundedArena,
    source: []const u8,
    tree: cmark.Tree,
    options: Options,
    front_matter: ?frontmatter.Parsed,
) Error!ir.Doc {
    var doc = try buildPartWith(ir_arena, strings, source, tree, options, front_matter);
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
pub fn buildPart(ir_arena: *BoundedArena, strings: *BoundedArena, source: []const u8, tree: cmark.Tree, options: Options) Error!ir.Doc {
    return buildPartWith(ir_arena, strings, source, tree, options, null);
}

fn buildPartWith(
    ir_arena: *BoundedArena,
    strings: *BoundedArena,
    source: []const u8,
    tree: cmark.Tree,
    options: Options,
    front_matter: ?frontmatter.Parsed,
) Error!ir.Doc {
    var doc: ir.Doc = .{ .source = source, .ir_arena = ir_arena, .strings = strings };
    errdefer doc.deinit();
    const gpa = ir_arena.allocator();
    try buildLineStarts(&doc, gpa, source);

    const scan_source = if (front_matter) |fm| fm.masked else source;
    var builder: Builder = .{ .doc = &doc, .gpa = gpa, .html_enabled = options.html, .front_matter = front_matter };
    try builder.findReplacements(scan_source);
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
    // Container spans must reach their content before keys hash them (`<details>`'s key covers
    // the Markdown inside it, M5 task 4).
    try passes.structureHtml(doc);
    finishKeys(doc, null);
    try passes.run(doc);
}

/// `finish` for a spliced IR (ADR-044) whose top-level blocks outside `window` (indices into
/// `tops`) kept their keys: unless `defs_hash` changed from `old_defs_hash`, only the window's
/// blocks and the footnotes section (its key counts references) are keyed again. A kept key is
/// the one a full parse computes: same kind, bytes, list attributes and `defs_hash`.
pub fn finishSpliced(doc: *ir.Doc, window: [2]u32, old_defs_hash: u64) Error!void {
    try passes.structureHtml(doc);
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

/// An open raw-HTML element. Block elements have an IR block; inline ones only change the style
/// of the runs after them (they are pushed on `html_inline_stack`).
const HtmlFrame = struct {
    element: html.Element,
    /// The IR block (a block element's), or `none` for an inline element.
    block: u32 = none,
    /// Where this element's inline content goes (`cur_leaf` at the time); `none` for a container.
    leaf: u32 = none,
    /// On `block_stack`, so the next cmark blocks nest inside it (a `<details>` or `<div>`
    /// opened in one raw HTML block and closed in another).
    pushed: bool = false,
    /// A list frame counts toward `BlockFrame.lists` when pushed.
    is_list: bool = false,
    /// A table's section (`thead`/`tbody`/`tfoot`): sets the header flag of its rows.
    head: bool = false,
    /// The table this row/cell belongs to (`none` outside a table).
    table: u32 = none,
};

const HtmlInlineFrame = struct {
    element: html.Element,
    style: ir.Style,
    link: u32,
};

const Builder = struct {
    doc: *ir.Doc,
    gpa: std.mem.Allocator,
    /// False in the spec oracle (`buildRaw`): raw HTML stays verbatim, as cmark wrote it.
    html_enabled: bool = true,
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
    /// Leading YAML frontmatter parsed before cmark; emitted once as the first document child.
    front_matter: ?frontmatter.Parsed = null,
    front_matter_emitted: bool = false,

    // --- the HTML subset (M5 task 4) ---
    /// Raw-HTML elements open across blocks (a `<details>` opened in one HTML block, Markdown
    /// content, a `</details>` in a later one) and, transiently, the elements of the block being
    /// processed. Frames that stay open at the end of a block go on `block_stack`.
    html_blocks: std.ArrayList(HtmlFrame) = .empty,
    /// Raw inline elements inside the current leaf block (`<b>`, `<a>`, …), last opened last.
    html_inlines: std.ArrayList(HtmlInlineFrame) = .empty,
    /// The style and link the open inline elements add to Markdown's.
    html_style: ir.Style = .{},
    html_link: u32 = none,
    /// Attribute storage for one tag, and entity-decoded text/attribute values.
    html_attrs: [limits.html_attrs_max]html.Attribute = undefined,
    html_scratch: std.ArrayList(u8) = .empty,
    /// The current HTML block's text after leading closing tags (set by `enterBlock`) and where
    /// that text starts relative to the block's source.
    pending_html: []const u8 = "",
    pending_html_offset: u32 = 0,
    /// `<picture>` candidates gathered for the next `<img>` in this leaf block.
    picture_sources: [limits.image_sources_max]ir.ImageSource = undefined,
    picture_count: u16 = 0,
    picture_open: bool = false,

    fn walk(self: *Builder, tree: cmark.Tree) !void {
        var iter = try tree.iterator();
        defer iter.deinit();
        while (iter.next()) |step| {
            const kind = step.node.kind();
            switch (step.event) {
                .enter => {
                    try self.enter(kind, step.node);
                    if (kind == .document) try self.emitFrontMatter();
                },
                .exit => try self.exit(kind, step.node),
            }
        }
        // An unclosed `<details>`/`<div>` runs to the end of the document, as in a browser.
        self.closeHtmlBlocks(0);
        assert(self.block_stack.items.len == 0);
        assert(self.inline_stack.items.len == 0);
    }

    /// Emits the metadata card as the document's first top-level block, before cmark's masked
    /// tree children. One `.front_matter` block, one `.row` per entry, two `.cell` children per
    /// row; every cell carries one plain text run (or none when the value is empty).
    fn emitFrontMatter(self: *Builder) !void {
        const fm = self.front_matter orelse return;
        if (self.front_matter_emitted) return;
        self.front_matter_emitted = true;
        assert(self.block_stack.items.len == 1 and self.block_stack.items[0].index == 0);
        if (self.doc.blocks.len + 1 + 3 * fm.entries.len > @as(usize, limits.ir_blocks_max)) return error.DocumentTooComplex;
        var runs_needed: usize = 0;
        for (fm.entries) |entry| {
            runs_needed += 1; // key
            if (entry.value.len > 0) {
                var lines: usize = 1;
                for (entry.value) |byte| {
                    if (byte == '\n') lines += 1;
                }
                runs_needed += lines + lines - 1;
            }
        }
        if (self.doc.runs.len + runs_needed > @as(usize, limits.ir_runs_max)) return error.DocumentTooComplex;
        const fm_index: u32 = @intCast(self.doc.blocks.len);
        try self.doc.tops.append(self.gpa, self.doc.mark(fm_index));
        try self.appendBlock(.front_matter, 0, fm.src_start, fm.src_end);
        self.setField(fm_index, .attr, @as(u32, @intCast(fm.entries.len)));
        try self.pushFrame(fm_index, false);
        for (fm.entries) |entry| {
            const row_index: u32 = @intCast(self.doc.blocks.len);
            try self.appendBlock(.row, fm_index, fm.src_start, fm.src_end);
            try self.pushFrame(row_index, false);
            try self.appendFrontMatterCell(row_index, fm.src_start, fm.src_end, entry.key);
            try self.appendFrontMatterCell(row_index, fm.src_start, fm.src_end, entry.value);
            _ = self.block_stack.pop();
        }
        _ = self.block_stack.pop();
    }

    fn appendFrontMatterCell(self: *Builder, row: u32, src_start: u32, src_end: u32, text: []const u8) !void {
        const index: u32 = @intCast(self.doc.blocks.len);
        try self.appendBlock(.cell, row, src_start, src_end);
        self.setField(index, .run_start, @as(u32, @intCast(self.doc.runs.len)));
        var run_count: u32 = 0;
        if (text.len > 0) {
            var lines = std.mem.splitScalar(u8, text, '\n');
            var first = true;
            while (lines.next()) |line| {
                if (!first) {
                    if (self.doc.runs.len >= limits.ir_runs_max) return error.DocumentTooComplex;
                    try self.doc.runs.append(self.gpa, .{
                        .kind = .hard_break,
                        .text_start = 0,
                        .text_len = 0,
                        .style = .{},
                        .link = none,
                    });
                    run_count += 1;
                }
                first = false;
                if (line.len == 0) continue;
                if (self.doc.runs.len >= limits.ir_runs_max) return error.DocumentTooComplex;
                const ref = try self.copyStrings(line);
                try self.doc.runs.append(self.gpa, .{
                    .kind = .text,
                    .text_start = ref.start,
                    .text_len = ref.len,
                    .style = .{},
                    .link = none,
                });
                run_count += 1;
            }
        }
        self.setField(index, .run_len, run_count);
    }

    fn enter(self: *Builder, kind: cmark.Kind, node: cmark.Node) !void {
        if (blockKind(kind)) |base| {
            var bk = base;
            if (bk == .code and kind == .code_block and isMathFence(node)) bk = .math;
            if (bk == .code and kind == .code_block and isMermaidFence(node)) bk = .diagram;
            return self.enterBlock(bk, kind, node);
        }
        try self.enterInline(kind, node);
    }

    fn exit(self: *Builder, kind: cmark.Kind, node: cmark.Node) !void {
        _ = node;
        if (blockKind(kind) != null) return self.exitBlock(kind);
        try self.exitInline(kind);
    }

    // --- blocks ---

    fn enterBlock(self: *Builder, bk: ir.BlockKind, kind: cmark.Kind, node: cmark.Node) !void {
        if (bk == .footnote_def and self.footnotes == none) self.closeHtmlBlocks(1);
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
        if (bk == .html) {
            self.doc.has_html = true;
            if (self.html_enabled) {
                const text = node.literal() orelse "";
                // Closing tags that end elements opened in earlier blocks close them before this
                // block gets a parent: the block belongs to the now-current one.
                self.pending_html = (try self.popLeadingHtmlCloses(text, src_start)) orelse return;
                self.pending_html_offset = @intCast(text.len - self.pending_html.len);
            }
        }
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
        try self.block_stack.append(self.gpa, .{ .index = index, .last_child = self.lastChildOf(index), .lists = outer +| @intFromBool(is_list) });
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
        // A GFM table's first row is its header; HTML tables set this per row (`thead`, `th`).
        if (bk == .row and parent != none and self.doc.blocks.get(parent).first_child == index) self.setField(index, .attr, 1);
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
            self.resetInlineHtml();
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
            if (bk == .code or bk == .diagram) {
                try self.emitLeafContent(node);
            } else if (bk == .math) {
                try self.emitMath(node);
            } else if (bk == .html) {
                if (self.html_enabled) {
                    try self.emitHtmlBlock(index, self.pending_html, self.pending_html_offset);
                    self.pending_html = "";
                    self.pending_html_offset = 0;
                    if (self.cur_leaf == index) self.cur_leaf = none;
                    try self.finishHtmlBlock(index);
                } else {
                    try self.emitLeafContent(node);
                    self.setField(index, .run_len, @as(u32, @intCast(self.doc.runs.len)) - self.doc.blocks.get(index).run_start);
                    self.cur_leaf = none;
                }
            }
            if (cmark_leaf and bk != .html) {
                self.setField(index, .run_len, @as(u32, @intCast(self.doc.runs.len - self.doc.blocks.get(index).run_start)));
                self.cur_leaf = none;
            }
        }
    }

    fn exitBlock(self: *Builder, kind: cmark.Kind) !void {
        if (kind == .document) self.closeHtmlBlocks(0);
        if (kind == .document and self.footnotes != none) {
            // The section's list, then the section, close before the document.
            const list = self.block_stack.pop().?;
            const section = self.block_stack.pop().?;
            assert(list.index == self.footnotes + 1 and section.index == self.footnotes);
        }
        const frame = self.block_stack.pop() orelse return;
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
            .code, .diagram => blk: {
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

    /// A ```math fence (DESIGN §12): a display-math run holding the fence's literal.
    fn emitMath(self: *Builder, node: cmark.Node) !void {
        const text = node.literal() orelse "";
        const ref = try self.copyStrings(text);
        try self.appendRun(.{ .kind = .math_inline, .text_start = ref.start, .text_len = ref.len, .style = .{ .math_display = true }, .link = none });
    }

    // --- raw HTML (M5 task 4) -------------------------------------------------------------

    /// The style Markdown's inline nesting gives `base`, with the open raw-HTML elements added.
    fn withHtmlStyle(self: *const Builder, base: ir.Style) ir.Style {
        var style = base;
        style.bold = style.bold or self.html_style.bold;
        style.italic = style.italic or self.html_style.italic;
        style.strike = style.strike or self.html_style.strike;
        style.code = style.code or self.html_style.code;
        style.sup = style.sup or self.html_style.sup;
        style.sub = style.sub or self.html_style.sub;
        style.kbd = style.kbd or self.html_style.kbd;
        style.underline = style.underline or self.html_style.underline;
        style.link = style.link or self.html_style.link;
        // Only the HTML element changes inline code's decorating parent; Markdown's `cur_parent`
        // already recorded its own (`del code { text-decoration: inherit }`).
        if (style.code and self.html_style.strike and style.code_parent == .other) style.code_parent = .del;
        if (style.code and self.html_style.link and style.code_parent == .other) style.code_parent = .link;
        if (self.html_style.strike and self.html_style.link) style.strike_in_link = true;
        return style;
    }

    fn linkNow(self: *const Builder) u32 {
        return if (self.html_link != none) self.html_link else self.cur_link;
    }

    fn resetInlineHtml(self: *Builder) void {
        self.html_inlines.clearRetainingCapacity();
        self.html_style = .{};
        self.html_link = none;
        self.picture_count = 0;
        self.picture_open = false;
    }

    fn decode(self: *Builder, value: []const u8) ![]const u8 {
        try self.html_scratch.resize(self.gpa, value.len);
        return html.decodeEntities(value, self.html_scratch.items);
    }

    /// A link from an HTML `href`/`src` (entities decoded; copied into the strings arena).
    fn addHtmlLink(self: *Builder, href: []const u8, title: []const u8) !u32 {
        if (self.doc.links.len >= limits.ir_links_max) return error.DocumentTooComplex;
        const decoded_href = try self.decode(href);
        const href_ref = try self.copyStrings(decoded_href);
        const decoded_title = try self.decode(title);
        const title_ref = try self.copyStrings(decoded_title);
        const index: u32 = @intCast(self.doc.links.len);
        try self.doc.links.append(self.gpa, .{
            .href_start = href_ref.start,
            .href_len = href_ref.len,
            .title_start = title_ref.start,
            .title_len = title_ref.len,
            .kind = classifyLink(decoded_href),
        });
        return index;
    }

    /// Pushes an inline HTML element's style bits. A tag the allowlist drops pushes nothing.
    fn openHtmlInline(self: *Builder, element: html.Element, tag: *const html.Tag) !void {
        if (tag.closing) return;
        if (self.html_inlines.items.len >= limits.html_depth_max) return;
        var style = self.html_style;
        var link = self.html_link;
        switch (element) {
            .b, .strong => style.bold = true,
            .i, .em => style.italic = true,
            .s, .strike, .del => style.strike = true,
            .ins => style.underline = true,
            .code => style.code = true,
            .kbd => style.kbd = true,
            .sup => style.sup = true,
            .sub => style.sub = true,
            .a => {
                if (tag.attr("href")) |href| {
                    const title = tag.attr("title") orelse "";
                    link = try self.addHtmlLink(href, title);
                    style.link = true;
                } else return; // `<a name=…>` is an anchor, not a link
            },
            .picture => {
                self.picture_open = true;
                self.picture_count = 0;
                return;
            },
            .source => {
                if (!self.picture_open or self.picture_count >= limits.image_sources_max) return;
                const value = tag.attr("srcset") orelse tag.attr("src") orelse return;
                const url = html.srcsetUrl(value);
                if (url.len == 0) return;
                const link_index = try self.addHtmlLink(url, tag.attr("title") orelse "");
                const media = if (tag.attr("media")) |media_value| html.media(media_value) else .any;
                if (media == .unsupported) return;
                self.picture_sources[self.picture_count] = .{ .src = link_index, .media = media };
                self.picture_count += 1;
                return;
            },
            else => return, // unknown or block: no inline style
        }
        try self.html_inlines.append(self.gpa, .{ .element = element, .style = self.html_style, .link = self.html_link });
        self.html_style = style;
        self.html_link = link;
    }

    /// Pops inline HTML elements through `element` (tolerant: a missing opener is ignored).
    fn closeHtmlInline(self: *Builder, element: html.Element) void {
        var i = self.html_inlines.items.len;
        while (i > 0) {
            i -= 1;
            const frame = self.html_inlines.items[i];
            self.html_inlines.items.len = i;
            self.html_style = frame.style;
            self.html_link = frame.link;
            if (frame.element == element) return;
        }
        self.html_style = .{};
        self.html_link = none;
    }

    /// An HTML `<img>`: the source (a `srcset` candidate or `src`), alt text, dimensions and the
    /// `<picture>` candidates gathered before it. Appends the image run and its table entry.
    fn emitHtmlImage(self: *Builder, tag: *const html.Tag, style: ir.Style) !void {
        assert(self.cur_leaf != none);
        const url = blk: {
            if (tag.attr("srcset")) |set| {
                const first = html.srcsetUrl(set);
                if (first.len > 0) break :blk first;
            }
            break :blk tag.attr("src") orelse "";
        };
        const title = tag.attr("title") orelse "";
        const link = try self.addHtmlLink(url, title);
        const alt = try self.decode(tag.attr("alt") orelse "");
        const alt_ref = try self.copyStrings(alt);
        const run_index: u32 = @intCast(self.doc.runs.len);
        try self.appendRun(.{
            .kind = .image,
            .text_start = alt_ref.start,
            .text_len = alt_ref.len,
            .style = self.withHtmlStyle(style),
            .link = if (self.html_link != none) self.html_link else self.cur_link,
        });
        const sources_start: u32 = @intCast(self.doc.image_sources.len);
        if (self.picture_open and self.picture_count > 0) {
            for (self.picture_sources[0..self.picture_count]) |source| try self.doc.image_sources.append(self.gpa, source);
        }
        try self.doc.images.append(self.gpa, .{
            .run = run_index,
            .src = link,
            .sources_start = sources_start,
            .sources_len = if (self.picture_open) self.picture_count else 0,
            .width_px = if (tag.attr("width")) |w| html.dimension(w) else 0,
            .height_px = if (tag.attr("height")) |h| html.dimension(h) else 0,
            .width_percent = if (tag.attr("width")) |w| html.dimensionPercent(w) else 0,
        });
        self.picture_count = 0;
        self.picture_open = false;
    }

    /// One raw inline tag (`enterInline`'s `.html_inline`): updates the inline style stack,
    /// emits `<br>`/`<img>`, drops unknown tags.
    fn handleHtmlInline(self: *Builder, text: []const u8) !void {
        var tokenizer: html.Tokenizer = .init(text, &self.html_attrs);
        while (tokenizer.next()) |token| switch (token) {
            .text => |bytes| {
                if (self.alt) |*alt| {
                    try alt.appendSlice(self.gpa, bytes);
                    continue;
                }
                try self.emitHtmlText(bytes, self.cur_style);
            },
            .literal_less_than => {
                if (self.alt) |*alt| try alt.append(self.gpa, '<') else try self.emitHtmlText("<", self.cur_style);
            },
            .tag => |tag| {
                const element = tag.element();
                if (tag.closing) {
                    if (element == .picture) {
                        self.picture_open = false;
                        self.picture_count = 0;
                    } else {
                        self.closeHtmlInline(element);
                    }
                    continue;
                }
                switch (element) {
                    .br => {
                        if (self.alt) |*alt| try alt.append(self.gpa, '\n') else try self.appendRun(.{ .kind = .hard_break, .text_start = 0, .text_len = 0, .style = self.withHtmlStyle(self.cur_style), .link = self.linkNow() });
                    },
                    .img => {
                        if (self.alt) |*alt| {
                            if (tag.attr("alt")) |attribute| try alt.appendSlice(self.gpa, attribute);
                        } else try self.emitHtmlImage(&tag, self.cur_style);
                    },
                    else => try self.openHtmlInline(element, &tag),
                }
            },
            .comment, .declaration => {},
        };
    }

    /// Raw HTML text into the current leaf: entities decoded, no Markdown emoji/VS16 splitting
    /// (GitHub doesn't run them over HTML text). Collapses like normal text in layout.
    fn emitHtmlText(self: *Builder, text: []const u8, base: ir.Style) !void {
        if (text.len == 0) return;
        const decoded = try self.decode(text);
        const ref = try self.copyStrings(decoded);
        const style = if (self.cur_leaf != none and self.doc.blocks.items(.kind)[self.cur_leaf] == .code)
            base
        else
            self.withHtmlStyle(base);
        assert(self.cur_leaf != none);
        if (self.doc.runs.len >= limits.ir_runs_max) return error.DocumentTooComplex;
        try self.doc.runs.append(self.gpa, .{ .kind = .text, .text_start = ref.start, .text_len = ref.len, .style = style, .link = self.linkNow() });
    }

    /// The last child of `parent` (by walking the sibling links; HTML's child lists are small).
    fn lastChildOf(self: *const Builder, parent: u32) u32 {
        const blocks = self.doc.blocks.slice();
        var child = blocks.items(.first_child)[parent];
        if (child == none) return none;
        while (blocks.items(.next_sibling)[child] != none) child = blocks.items(.next_sibling)[child];
        return child;
    }

    /// Appends a block under `parent` (the IR's pre-order), linking it after the parent's current
    /// last child. Unlike `appendBlock`, the parent need not be the top of `block_stack`.
    fn appendHtmlBlock(self: *Builder, bk: ir.BlockKind, parent: u32, src_start_in: u32, src_end_in: u32) !u32 {
        if (self.doc.blocks.len >= limits.ir_blocks_max) return error.DocumentTooComplex;
        const source_len: u32 = @intCast(self.doc.source.len);
        const src_start = @min(src_start_in, source_len);
        const src_end = @max(src_start, @min(src_end_in, source_len));
        const index: u32 = @intCast(self.doc.blocks.len);
        const last = self.lastChildOf(parent);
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
        if (last == none) {
            self.setField(parent, .first_child, index);
        } else {
            self.setField(last, .next_sibling, index);
        }
        return index;
    }

    /// The current parent for HTML block content: the innermost open HTML element, else the
    /// builder's block stack top.
    fn htmlParent(self: *const Builder) u32 {
        if (self.html_blocks.items.len > 0) {
            const frame = self.html_blocks.items[self.html_blocks.items.len - 1];
            return if (frame.block != none) frame.block else self.block_stack.items[self.block_stack.items.len - 1].index;
        }
        return if (self.block_stack.items.len > 0) self.block_stack.items[self.block_stack.items.len - 1].index else 0;
    }

    fn htmlFrameIndex(self: *const Builder, element: html.Element) ?usize {
        var i = self.html_blocks.items.len;
        while (i > 0) {
            i -= 1;
            if (self.html_blocks.items[i].element == element) return i;
        }
        return null;
    }

    /// Ends inline content of `frame`: its leaf's run length (if the frame owns it).
    fn finishHtmlLeaf(self: *Builder, frame: HtmlFrame) void {
        const leaf = frame.leaf;
        if (leaf == none) return;
        const block = self.doc.blocks.get(leaf);
        if (block.run_start != none) {
            self.setField(leaf, .run_len, @as(u32, @intCast(self.doc.runs.len)) - block.run_start);
        }
        if (self.cur_leaf == leaf) self.cur_leaf = none;
    }

    /// Pops the innermost HTML frame: its leaf's runs end, and a pushed frame leaves
    /// `block_stack` first.
    /// Whether the innermost `block_stack` frame is the document or an HTML frame we pushed:
    /// only then can an HTML element close without popping a live cmark container (a list or
    /// quote in between would see its EXIT twice). Cross-block HTML inside a cmark container is
    /// therefore flattened at the container's first block, which is also what GitHub's Markdown
    /// parser does for `<details>` inside a list item.
    fn htmlAtTop(self: *const Builder) bool {
        if (self.block_stack.items.len == 0) return false;
        if (self.block_stack.items.len == 1) return true;
        const top = self.block_stack.items[self.block_stack.items.len - 1].index;
        for (self.html_blocks.items) |frame| {
            if (frame.pushed and frame.block == top) return true;
        }
        return false;
    }

    fn popHtmlFrame(self: *Builder) HtmlFrame {
        const frame = self.html_blocks.pop().?;
        self.finishHtmlLeaf(frame);
        if (frame.pushed) {
            // Guards keep this frame at the top (`htmlAtTop`); a malformed document may not, and
            // dropping the block-stack frames above it is the tolerant close a browser does.
            while (self.block_stack.pop()) |top| {
                if (top.index == frame.block) break;
            }
        }
        return frame;
    }

    /// Pops HTML block frames from the end down to (and including) `element`, or all when null.
    /// `src_end` is the closing tag's end (0: the document ended).
    fn closeHtmlTo(self: *Builder, element: html.Element, src_end: u32) void {
        if (self.htmlFrameIndex(element) == null or !self.htmlAtTop()) return;
        const end = @min(src_end, @as(u32, @intCast(self.doc.source.len)));
        while (self.html_blocks.items.len > 0) {
            const frame = self.popHtmlFrame();
            if (frame.block != none and end > 0) {
                const block = self.doc.blocks.get(frame.block);
                self.setField(frame.block, .src_end, @max(block.src_end, end));
            }
            if (frame.element == element) return;
        }
    }

    /// Pops every open HTML frame (unclosed elements run to the end of the document).
    fn closeHtmlBlocks(self: *Builder, keep: usize) void {
        while (self.html_blocks.items.len > keep) _ = self.popHtmlFrame();
    }

    /// At the start of a raw HTML block: consumes leading end tags that close elements opened in
    /// earlier blocks. Returns the remaining text, or null when the block holds nothing else.
    fn popLeadingHtmlCloses(self: *Builder, text: []const u8, src_base: u32) !?[]const u8 {
        var tokenizer: html.Tokenizer = .init(text, &self.html_attrs);
        var significant = false;
        while (tokenizer.next()) |token| switch (token) {
            .comment, .declaration => continue,
            .literal_less_than => {
                significant = true;
                return text[tokenizer.pos - 1 ..];
            },
            .text => |bytes| {
                if (std.mem.trim(u8, bytes, " \t\r\n").len > 0) return bytes;
                continue;
            },
            .tag => |tag| {
                if (!tag.closing) {
                    if (!significant) return text[tag.start..];
                    return text[tag.start..];
                }
                const element = tag.element();
                if (self.htmlFrameIndex(element)) |_| {
                    self.closeHtmlTo(element, src_base + @as(u32, @intCast(tag.end)));
                    significant = true;
                    continue;
                }
                // A closing tag with no opener: the parser drops it; if it is all there is,
                // there is nothing to lay out.
                continue;
            },
        };
        return null;
    }

    /// After an HTML block: inline elements don't cross blocks; leaf block elements (p, summary,
    /// headings, cells) don't either. Containers (details, div, quote, lists, tables) stay open
    /// and their frames go on `block_stack` for the next cmark blocks to nest in.
    fn finishHtmlBlock(self: *Builder, index: u32) !void {
        // Inline elements: a raw block's text ends with the block.
        self.html_inlines.clearRetainingCapacity();
        self.html_style = .{};
        self.html_link = none;
        self.picture_count = 0;
        self.picture_open = false;
        // Close leaf block elements from the end (a `<p>` cannot hold a Markdown block).
        while (self.html_blocks.items.len > 0) {
            const frame = self.html_blocks.items[self.html_blocks.items.len - 1];
            const closes = switch (frame.element) {
                .p, .summary, .h1, .h2, .h3, .h4, .h5, .h6, .td, .th, .tr, .pre => true,
                else => false,
            };
            if (!closes) break;
            _ = self.popHtmlFrame();
        }
        // Keep containers open across blocks, but only where the HTML frame is the innermost
        // block-stack frame; inside a live cmark container (a list item) the element ends here.
        if (self.htmlAtTop()) {
            for (self.html_blocks.items) |*frame| {
                if (frame.pushed or frame.block == none) continue;
                try self.pushHtmlFrame(frame);
            }
        } else {
            while (self.html_blocks.items.len > 0 and !self.html_blocks.items[self.html_blocks.items.len - 1].pushed) {
                _ = self.popHtmlFrame();
            }
        }
        // The html block itself may be an inline-only paragraph: its run length covers its runs.
        // Once a block child took them over, the root owns none: recomputing from the current
        // runs length would swallow every run the children appended since `run_start`
        // (regression: a `<div><a><img></a><p><a><picture><img>` duplicated both images, and
        // layout drew only the children's copy; hoppscotch's README).
        const block = self.doc.blocks.get(index);
        if ((block.kind == .html_div or block.kind == .paragraph) and block.first_child == none and block.run_len == 0) {
            const start = block.run_start;
            if (start != none) {
                self.setField(index, .run_len, @as(u32, @intCast(self.doc.runs.len)) - start);
            }
        }
        self.cur_leaf = none;
    }

    fn pushHtmlFrame(self: *Builder, frame: *HtmlFrame) !void {
        assert(!frame.pushed);
        if (self.block_stack.items.len >= limits.html_depth_max) return;
        try self.pushFrame(frame.block, frame.is_list);
        frame.pushed = true;
    }

    /// A `<details>`/`<div>`/list/table frame whose content a block child is about to start:
    /// inline runs already in the container become an anonymous paragraph before the child.
    fn splitInlineRuns(self: *Builder, frame: *HtmlFrame, src_at: u32) !void {
        if (frame.leaf == none) return;
        const leaf = frame.leaf;
        frame.leaf = none;
        if (leaf == frame.block) {
            const block = self.doc.blocks.get(leaf);
            if (block.kind != .html_div) {
                self.finishHtmlLeaf(.{ .element = frame.element, .block = frame.block, .leaf = leaf });
                return;
            }
            if (block.run_start == none) return;
            const start = block.run_start;
            const len: u32 = @as(u32, @intCast(self.doc.runs.len)) - start;
            if (len == 0) return;
            const child = try self.appendHtmlBlock(.paragraph, frame.block, block.src_start, src_at);
            self.setField(child, .run_start, start);
            self.setField(child, .run_len, len);
            self.setField(frame.block, .run_len, 0);
        } else {
            self.finishHtmlLeaf(.{ .element = frame.element, .block = frame.block, .leaf = leaf });
        }
        self.cur_leaf = none;
    }

    /// The leaf a block container receives inline content in, created on demand.
    fn htmlLeaf(self: *Builder, frame: *HtmlFrame, src_at: u32) !u32 {
        if (frame.leaf != none) return frame.leaf;
        if (frame.block == none) return none;
        const block = self.doc.blocks.get(frame.block);
        switch (block.kind) {
            .table, .row => return none,
            .cell, .summary, .code => {
                frame.leaf = frame.block;
                self.cur_leaf = frame.block;
                return frame.block;
            },
            .html_div => if (block.run_len == 0 and block.first_child == none) {
                // A div can hold inline content itself until a block child arrives.
                frame.leaf = frame.block;
                self.cur_leaf = frame.block;
                return frame.block;
            },
            else => {},
        }
        const child = try self.appendHtmlBlock(.paragraph, frame.block, src_at, src_at);
        self.setField(child, .run_start, @as(u32, @intCast(self.doc.runs.len)));
        frame.leaf = child;
        self.cur_leaf = child;
        return child;
    }

    fn htmlAttr(self: *Builder, tag: *const html.Tag, source_start: u32, margin_top: u16, margin_bottom: u16) !u32 {
        const index: u32 = @intCast(self.doc.html_attrs.len);
        var attr: ir.HtmlAttr = .{
            .tag = tag.element(),
            .margin_top_px = margin_top,
            .margin_bottom_px = margin_bottom,
        };
        if (tag.attr("align")) |value| {
            attr.text_align = if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\r\n"), "center"))
                .center
            else if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\r\n"), "right"))
                .end
            else if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\r\n"), "justify"))
                .justify
            else
                .start;
        }
        _ = source_start;
        try self.doc.html_attrs.append(self.gpa, attr);
        return index;
    }

    fn addHtmlHeading(self: *Builder, level: u8, block: u32) !void {
        if (self.doc.headings.len >= limits.ir_headings_max) return error.DocumentTooComplex;
        const index: u32 = @intCast(self.doc.headings.len);
        try self.doc.headings.append(self.gpa, .{ .level = level, .slug_start = 0, .slug_len = 0, .block = block });
        self.setField(block, .attr, index);
    }

    fn addHtmlList(self: *Builder, ordered: bool, start: u32, block: u32) !void {
        const index: u32 = @intCast(self.doc.lists.len);
        const outer: u16 = if (self.block_stack.items.len > 0) self.block_stack.items[self.block_stack.items.len - 1].lists else 0;
        try self.doc.lists.append(self.gpa, .{ .start = start, .tight = true, .ordered = ordered, .delim = if (ordered) '.' else 0, .depth = outer });
        self.setField(block, .attr, index);
    }

    fn addHtmlCode(self: *Builder, block: u32) !void {
        const index: u32 = @intCast(self.doc.codes.len);
        try self.doc.codes.append(self.gpa, .{ .lang_start = 0, .lang_len = 0, .info_start = 0, .info_len = 0, .fenced = false });
        self.setField(block, .attr, index);
    }

    fn addHtmlTable(self: *Builder, block: u32) !void {
        const index: u32 = @intCast(self.doc.tables.len);
        try self.doc.tables.append(self.gpa, .{ .columns = 0, .aligns_start = @intCast(self.doc.table_aligns.items.len), .aligns_len = 0 });
        self.setField(block, .attr, index);
    }

    /// The innermost open table frame (for a `tr`/`td`), or none.
    fn htmlTable(self: *const Builder) ?*HtmlFrame {
        var i = self.html_blocks.items.len;
        while (i > 0) {
            i -= 1;
            const frame = &self.html_blocks.items[i];
            if (frame.element == .table) return frame;
        }
        return null;
    }

    /// Gives an HTML table cell its column's alignment byte and grows the table's column count.
    fn addHtmlCellAlign(self: *Builder, table: *HtmlFrame, tag: *const html.Tag, column: u32) !void {
        const attr_index = self.doc.blocks.items(.attr)[table.block];
        if (attr_index == none) return;
        const table_attr = &self.doc.tables.items(.columns)[attr_index];
        if (column >= table_attr.*) {
            const wanted: u16 = @intCast(column + 1);
            var aligns = self.doc.tables.get(attr_index);
            while (@as(u32, aligns.aligns_start) + aligns.aligns_len < column + 1) {
                try self.doc.table_aligns.append(self.gpa, 0);
                aligns.aligns_len += 1;
            }
            table_attr.* = wanted;
            aligns.columns = wanted;
            aligns.aligns_len = wanted;
            self.doc.tables.set(attr_index, aligns);
        }
        // The first cell in the column sets its alignment; `th` without one keeps the header's
        // centred default (0 here: `cellStyle` centres a header cell with no column alignment).
        if (tag.attr("align")) |value| {
            const trimmed = std.mem.trim(u8, value, " \t\r\n");
            const byte: u8 = if (std.ascii.eqlIgnoreCase(trimmed, "center"))
                'c'
            else if (std.ascii.eqlIgnoreCase(trimmed, "right"))
                'r'
            else if (std.ascii.eqlIgnoreCase(trimmed, "left"))
                'l'
            else
                0;
            const align_slice = self.doc.table_aligns.items;
            const at = self.doc.tables.items(.aligns_start)[attr_index] + column;
            if (at < align_slice.len and align_slice[at] == 0) align_slice[at] = byte;
        }
    }

    /// One raw HTML block: repurposes the `.html` block for its first block element (or holds
    /// its inline text), and appends child blocks for the rest. Tokens are in source order.
    fn emitHtmlBlock(self: *Builder, index: u32, text: []const u8, text_offset: u32) !void {
        self.doc.has_html = true;
        const src_base: u32 = self.doc.blocks.get(index).src_start + text_offset;
        // The block starts as a div-like container; a first block element changes its kind.
        if (text.len > 0) {
            self.setField(index, .kind, .html_div);
        } else {
            self.setField(index, .kind, .html_div);
            self.setField(index, .run_len, 0);
            return;
        }
        var reuse: ?u32 = index;
        var tokenizer: html.Tokenizer = .init(text, &self.html_attrs);
        while (tokenizer.next()) |token| switch (token) {
            .comment, .declaration => {},
            .literal_less_than => {
                const leaf = try self.htmlBlockLeaf(index, &reuse, src_base + @as(u32, @intCast(tokenizer.pos - 1)));
                if (leaf != none) try self.emitHtmlText("<", self.cur_style);
            },
            .text => |bytes| {
                const at = src_base + (@as(u32, @intCast(@intFromPtr(bytes.ptr) - @intFromPtr(text.ptr))));
                const whitespace = std.mem.trim(u8, bytes, " \t\r\n").len == 0;
                const in_pre = self.html_blocks.items.len > 0 and self.html_blocks.items[self.html_blocks.items.len - 1].element == .pre;
                if (whitespace and self.cur_leaf == none and !in_pre) continue;
                const leaf = try self.htmlBlockLeaf(index, &reuse, at);
                if (leaf != none) {
                    try self.emitHtmlText(bytes, self.cur_style);
                    self.touchHtml(leaf, at + @as(u32, @intCast(bytes.len)));
                    reuse = null;
                }
            },
            .tag => |tag| {
                if (tag.closing) {
                    try self.handleHtmlEnd(&tag, src_base);
                    continue;
                }
                const element = tag.element();
                if (element == .unknown) {
                    if (std.ascii.eqlIgnoreCase(tag.name, "script") or std.ascii.eqlIgnoreCase(tag.name, "style") or
                        std.ascii.eqlIgnoreCase(tag.name, "textarea") or std.ascii.eqlIgnoreCase(tag.name, "title"))
                    {
                        tokenizer.skipRawText(tag.name);
                    }
                    continue;
                }
                if (element.isBlock()) {
                    try self.handleHtmlStart(index, &reuse, &tag, src_base);
                } else {
                    // Inline element: needs a leaf to carry its runs.
                    const leaf = try self.htmlBlockLeaf(index, &reuse, src_base + @as(u32, @intCast(tag.start)));
                    if (leaf == none) continue;
                    if (element == .img) {
                        try self.emitHtmlImage(&tag, self.cur_style);
                    } else if (element == .br) {
                        try self.appendRun(.{ .kind = .hard_break, .text_start = 0, .text_len = 0, .style = self.withHtmlStyle(self.cur_style), .link = self.linkNow() });
                    } else if (element == .picture) {
                        self.picture_open = true;
                        self.picture_count = 0;
                    } else if (element == .source) {
                        try self.openHtmlInline(element, &tag);
                    } else {
                        try self.openHtmlInline(element, &tag);
                    }
                    if (self.cur_leaf != none) self.touchHtml(self.cur_leaf, src_base + @as(u32, @intCast(tag.end)));
                    reuse = null;
                }
            },
        };
    }

    fn touchHtml(self: *Builder, leaf: u32, end_in: u32) void {
        if (leaf == none) return;
        const block = self.doc.blocks.get(leaf);
        const end = @min(end_in, @as(u32, @intCast(self.doc.source.len)));
        if (end > block.src_end) self.setField(leaf, .src_end, end);
    }

    /// The leaf for inline text/tags in an HTML block: the current leaf, a container's own
    /// inline content (a div before its first block child), or a new anonymous paragraph.
    fn htmlBlockLeaf(self: *Builder, index: u32, reuse: *?u32, src_at: u32) !u32 {
        if (self.cur_leaf != none) return self.cur_leaf;
        if (self.html_blocks.items.len > 0) {
            const frame = &self.html_blocks.items[self.html_blocks.items.len - 1];
            return self.htmlLeaf(frame, src_at);
        }
        if (reuse.* != null) {
            self.setField(index, .kind, .html_div);
            self.setField(index, .run_start, @as(u32, @intCast(self.doc.runs.len)));
            self.cur_leaf = index;
            return index;
        }
        // Text after a closed block element in the same raw block: an anonymous paragraph.
        const child = try self.appendHtmlBlock(.paragraph, index, src_at, src_at);
        self.setField(child, .run_start, @as(u32, @intCast(self.doc.runs.len)));
        self.cur_leaf = child;
        return child;
    }

    /// Inline runs in the html block itself become an anonymous paragraph before its first
    /// block child.
    fn splitRootInline(self: *Builder, index: u32, src_at: u32) !void {
        if (self.cur_leaf != index) return;
        const block = self.doc.blocks.get(index);
        if (block.run_len == 0 and block.run_start != none and self.doc.runs.len == block.run_start) {
            self.cur_leaf = none;
            return; // no runs yet: a block element may reuse the block
        }
        if (block.run_start == none) return;
        const start = block.run_start;
        const len: u32 = @as(u32, @intCast(self.doc.runs.len)) - start;
        if (len > 0) {
            const child = try self.appendHtmlBlock(.paragraph, index, block.src_start, src_at);
            self.setField(child, .run_start, start);
            self.setField(child, .run_len, len);
            self.setField(index, .run_len, 0);
        }
        self.cur_leaf = none;
    }

    /// A raw block-level start tag. The first one reuses the `.html` block; the rest append
    /// children of the innermost open container. Leaf block elements of the same container are
    /// auto-closed (HTML's `<p>`/`<li>` rules).
    fn handleHtmlStart(self: *Builder, index: u32, reuse: *?u32, tag: *const html.Tag, src_base: u32) !void {
        const element = tag.element();
        const start: u32 = src_base + @as(u32, @intCast(tag.start));
        const end: u32 = src_base + @as(u32, @intCast(tag.end));

        // Table sections only change the table frame's header state.
        if (element == .thead or element == .tbody or element == .tfoot) {
            if (self.htmlTable()) |table| table.head = element == .thead;
            return;
        }

        // Auto-close the leaf block elements a new block tag implicitly ends.
        while (self.html_blocks.items.len > 0) {
            const top = self.html_blocks.items[self.html_blocks.items.len - 1];
            const closes = switch (element) {
                .li => top.element == .li,
                .tr => top.element == .td or top.element == .th or top.element == .tr,
                .td, .th => top.element == .td or top.element == .th,
                .summary => top.element == .summary,
                else => switch (top.element) {
                    .p, .h1, .h2, .h3, .h4, .h5, .h6, .summary, .td, .th, .tr => true,
                    else => false,
                },
            };
            if (!closes) break;
            _ = self.popHtmlFrame();
        }
        if (self.html_blocks.items.len > 0) {
            const top = &self.html_blocks.items[self.html_blocks.items.len - 1];
            try self.splitInlineRuns(top, start);
        } else {
            try self.splitRootInline(index, start);
        }

        const parent: u32 = if (self.html_blocks.items.len > 0) self.htmlParent() else index;
        const root_run_start = self.doc.blocks.get(index).run_start;
        const first = reuse.* != null and (root_run_start == none or
            root_run_start == @as(u32, @intCast(self.doc.runs.len)));
        const kind: ir.BlockKind = switch (element) {
            .details => .details,
            .summary => .summary,
            .p, .div, .dl, .dt, .dd => .html_div,
            .h1, .h2, .h3, .h4, .h5, .h6 => .heading,
            .blockquote => .quote,
            .ul, .ol => .list,
            .li => .item,
            .pre => .code,
            .hr => .hr,
            .table => .table,
            .tr => .row,
            .td, .th => .cell,
            else => .html_div,
        };
        var block: u32 = undefined;
        if (first) {
            block = reuse.*.?;
            reuse.* = null;
            const source_len: u32 = @intCast(self.doc.source.len);
            self.setField(block, .kind, kind);
            self.setField(block, .src_start, @min(start, source_len));
            self.setField(block, .src_end, @min(end, source_len));
        } else {
            reuse.* = null;
            block = try self.appendHtmlBlock(kind, parent, start, end);
        }

        var frame: HtmlFrame = .{ .element = element, .block = block, .leaf = none };
        switch (kind) {
            .details => {
                const open = if (tag.attr("open")) |value| !std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\r\n"), "false") else false;
                self.setField(block, .attr, @intFromBool(open));
            },
            .summary => {
                self.setField(block, .run_start, @as(u32, @intCast(self.doc.runs.len)));
                frame.leaf = block;
                self.cur_leaf = block;
            },
            .html_div => {
                const margin_bottom: u16 = switch (element) {
                    .p, .dl => 16,
                    else => 0,
                };
                self.setField(block, .attr, try self.htmlAttr(tag, start, 0, margin_bottom));
                self.setField(block, .run_start, @as(u32, @intCast(self.doc.runs.len)));
                frame.leaf = block;
                self.cur_leaf = block;
            },
            .heading => {
                const level: u8 = switch (element) {
                    .h1 => 1,
                    .h2 => 2,
                    .h3 => 3,
                    .h4 => 4,
                    .h5 => 5,
                    else => 6,
                };
                try self.addHtmlHeading(level, block);
                self.setField(block, .run_start, @as(u32, @intCast(self.doc.runs.len)));
                frame.leaf = block;
                self.cur_leaf = block;
            },
            .quote => {
                self.setField(block, .first_child, none);
            },
            .list => {
                const start_number = if (tag.attr("start")) |value| std.fmt.parseInt(u32, std.mem.trim(u8, value, " \t\r\n"), 10) catch 1 else 1;
                try self.addHtmlList(element == .ol, start_number, block);
                frame.is_list = true;
            },
            .item => {
                // The item's text goes into an anonymous paragraph, as GitHub wraps it.
            },
            .code => {
                try self.addHtmlCode(block);
                self.setField(block, .run_start, @as(u32, @intCast(self.doc.runs.len)));
                frame.leaf = block;
                self.cur_leaf = block;
            },
            .hr => {},
            .table => {
                try self.addHtmlTable(block);
                frame.table = block;
            },
            .row => {
                if (self.htmlTable()) |table| {
                    frame.table = table.block;
                    if (table.head) self.setField(block, .attr, 1);
                }
            },
            .cell => {
                if (self.htmlTable()) |table| {
                    frame.table = table.block;
                    const column = self.rowCellCount(block);
                    try self.addHtmlCellAlign(table, tag, column);
                }
                self.setField(block, .run_start, @as(u32, @intCast(self.doc.runs.len)));
                frame.leaf = block;
                self.cur_leaf = block;
                self.setField(block, .attr, try self.htmlAttr(tag, start, 0, 0));
            },
            else => {},
        }
        try self.html_blocks.append(self.gpa, frame);
        // `td`/`th`/`tr` close at the end of the HTML block anyway; sections (`thead`) only
        // change the table frame's state.
        if (element == .thead or element == .tbody or element == .tfoot) {
            if (self.htmlTable()) |table| table.head = element == .thead;
            _ = self.html_blocks.pop();
        }
        if (element == .br or element == .hr) {
            _ = self.html_blocks.pop();
        }
    }

    /// How many cells already precede the row being built (the new cell's column).
    fn rowCellCount(self: *const Builder, row_or_self: u32) u32 {
        // The current row is the last child of the innermost open table frame.
        if (self.htmlTable()) |table| {
            const row = self.lastChildOf(table.block);
            if (row == none) return 0;
            var count: u32 = 0;
            var cell = self.doc.blocks.items(.first_child)[row];
            while (cell != none) : (cell = self.doc.blocks.items(.next_sibling)[cell]) count += 1;
            return if (count > 0) count - 1 else 0; // the new cell was appended already
        }
        _ = row_or_self;
        return 0;
    }

    /// A raw block-level end tag: closes the matching element (and the leaf elements it implicitly
    /// ends), extends the block's source span through the tag, and leaves the rest alone.
    fn handleHtmlEnd(self: *Builder, tag: *const html.Tag, src_base: u32) !void {
        const element = tag.element();
        if (element == .unknown) return;
        if (element == .picture) {
            self.picture_open = false;
            self.picture_count = 0;
            return;
        }
        if (element == .thead or element == .tbody or element == .tfoot) {
            if (self.htmlTable()) |table| table.head = false;
            return;
        }
        if (!element.isBlock()) {
            self.closeHtmlInline(element);
            return;
        }
        const end: u32 = src_base + @as(u32, @intCast(tag.end));
        self.closeHtmlTo(element, end);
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
                if (self.html_enabled) {
                    try self.handleHtmlInline(text);
                } else {
                    try self.emitRun(.html_inline, text, self.cur_style);
                }
            },
            .text, .code => {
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
            // `mdr_math`'s custom inline: its `on_enter` marker says which delimiter pair it was;
            // the TeX is the node's string content (a custom inline has no literal).
            .custom_inline => {
                const text = node.stringContent();
                if (self.alt) |*alt| {
                    try alt.appendSlice(self.gpa, text);
                    return;
                }
                const marker = node.onEnter() orelse "";
                if (marker.len == 0 or marker[0] != '$') {
                    try self.emitText(text, self.cur_style);
                    return;
                }
                var style = self.withHtmlStyle(self.cur_style);
                style.math_display = marker.len == 2 and marker[1] == '$';
                try self.emitRun(.math_inline, text, style);
            },
            .soft_break => {
                if (self.alt) |*alt| {
                    try alt.append(self.gpa, ' ');
                    return;
                }
                try self.appendRun(.{ .kind = .soft_break, .text_start = 0, .text_len = 0, .style = self.withHtmlStyle(self.cur_style), .link = self.linkNow() });
            },
            .hard_break => {
                if (self.alt) |*alt| {
                    try alt.append(self.gpa, '\n');
                    return;
                }
                try self.appendRun(.{ .kind = .hard_break, .text_start = 0, .text_len = 0, .style = self.withHtmlStyle(self.cur_style), .link = self.linkNow() });
            },
            .footnote_reference => {
                const label = node.literal() orelse "";
                if (self.alt) |*alt| {
                    try alt.appendSlice(self.gpa, label);
                    return;
                }
                const ref = try self.copyStrings(label);
                try self.appendRun(.{ .kind = .footnote_ref, .text_start = ref.start, .text_len = ref.len, .style = self.withHtmlStyle(self.cur_style), .link = none });
            },
            .image => {
                if (self.alt != null) {
                    self.alt_depth += 1;
                    return;
                }
                const link = try self.addLink(node);
                const run_index: u32 = @intCast(self.doc.runs.len);
                try self.appendRun(.{ .kind = .image, .text_start = 0, .text_len = 0, .style = self.withHtmlStyle(self.cur_style), .link = self.linkNow() });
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
    fn emitText(self: *Builder, text: []const u8, base: ir.Style) !void {
        const style = self.withHtmlStyle(base);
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
        try self.appendRun(.{ .kind = kind, .text_start = ref.start, .text_len = ref.len, .style = style, .link = self.linkNow() });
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
    h.update(&[_]u8{@backingInt(kind)});
    h.update(doc.source[block.src_start..@min(block.src_end, @as(u32, @intCast(doc.source.len)))]);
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
                h.update(&[_]u8{@backingInt(run.kind)});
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
    return bk == .paragraph or bk == .heading or bk == .cell or bk == .code or bk == .diagram or bk == .math or bk == .html;
}

/// A fenced code block whose info string names `math`: the bridge makes it a display-math block.
fn isMathFence(node: cmark.Node) bool {
    const info = node.fenceInfo();
    const lang = std.mem.sliceTo(info, ' ');
    return std.mem.eql(u8, lang, "math");
}

/// A fenced code block whose info string names `mermaid`: a diagram block (M8).
fn isMermaidFence(node: cmark.Node) bool {
    const info = node.fenceInfo();
    const lang = std.mem.sliceTo(info, ' ');
    return std.mem.eql(u8, lang, "mermaid");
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
