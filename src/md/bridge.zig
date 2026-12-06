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
    var doc: ir.Doc = .{ .source = source, .ir_arena = ir_arena, .strings = strings };
    errdefer doc.deinit();
    const gpa = ir_arena.allocator();
    try buildLineStarts(&doc, gpa, source);

    var builder: Builder = .{ .doc = &doc, .gpa = gpa };
    // cmark's getters lazily allocate through the tree's arena, so the walk runs under the
    // same enter/leave + jump scope as a parse (exhaustion → clean error.ArenaCapacity).
    cmark.enter(tree.arena);
    defer cmark.leave();
    var scope: cmark.JmpScope = .{};
    scope.arm();
    defer scope.end();
    if (cmark.setjmp(&scope.env) != 0) return error.ArenaCapacity;
    try builder.walk(tree);
    try builder.finishKeys();
    try passes.run(&doc); // alerts, footnotes, slugs (DESIGN §4.3)
    return doc;
}

fn buildLineStarts(doc: *ir.Doc, gpa: std.mem.Allocator, source: []const u8) !void {
    try doc.line_starts.append(gpa, 0);
    for (source, 0..) |byte, i| {
        if (byte == '\n' and i + 1 < source.len) try doc.line_starts.append(gpa, @intCast(i + 1));
    }
}

const BlockFrame = struct { index: u32, last_child: u32 };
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
        const src_start = self.offset(pos.start_line, pos.start_column, false);
        // cmark can report an HTML block's end column one before its start column on the same
        // line (e.g. a comment-only block); the IR invariant is src_end >= src_start.
        const src_end = @max(src_start, self.offset(pos.end_line, pos.end_column, true));
        if (bk == .footnote_def and self.footnotes == none) try self.openFootnotes(src_start);
        const parent: u32 = if (self.block_stack.items.len > 0) self.block_stack.items[self.block_stack.items.len - 1].index else none;
        // Only definitions go straight into the section's list, and they come last.
        assert((self.footnotes != none and parent == self.footnotes + 1) == (bk == .footnote_def));
        try self.appendBlock(bk, parent, src_start, src_end);
        const index: u32 = @intCast(self.doc.blocks.len - 1);
        // cmark's iterator emits ENTER only (no EXIT) for leaf nodes, so a leaf block is
        // finished here and never pushed; container blocks are pushed and popped on EXIT.
        const cmark_leaf = isCmarkLeafBlock(kind);
        if (!cmark_leaf) try self.block_stack.append(self.gpa, .{ .index = index, .last_child = none });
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
        try self.appendBlock(.footnotes, 0, src_start, src_start);
        try self.block_stack.append(self.gpa, .{ .index = self.footnotes, .last_child = none });
        try self.appendBlock(.list, self.footnotes, src_start, src_start);
        try self.block_stack.append(self.gpa, .{ .index = self.footnotes + 1, .last_child = none });
        const attr: u32 = @intCast(self.doc.lists.len);
        try self.doc.lists.append(self.gpa, .{ .start = 1, .tight = false, .ordered = true, .delim = '.', .depth = 0 });
        self.setField(self.footnotes + 1, .attr, attr);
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
        if (isLeafText(bk)) {
            self.cur_leaf = index;
            self.setField(index, .run_start, @as(u32, @intCast(self.doc.runs.len)));
            if (bk == .paragraph and parent != none and parent == self.task_item) {
                // GitHub puts the checkbox at the start of the item; an item whose first child
                // is not a paragraph (e.g. a code block) gets none (DESIGN §18).
                assert(self.doc.blocks.get(parent).first_child == index);
                const kind_run: ir.RunKind = if (self.task_checked) .checkbox_checked else .checkbox_unchecked;
                try self.appendRun(.{ .kind = kind_run, .text_start = 0, .text_len = 0, .style = .{}, .link = none });
                self.task_item = none;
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
                // Depth = ancestor lists (the current list is already on the stack).
                var depth: u16 = 0;
                for (self.block_stack.items) |f| {
                    if (self.doc.blocks.get(f.index).kind == .list) depth += 1;
                }
                depth -= 1;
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


    /// Copy bytes into the strings arena, returning a flagged reference.
    fn copyStrings(self: *Builder, text: []const u8) !ir.StrRef {
        return self.doc.copyString(text);
    }

    /// sourcepos (1-based line/column) → byte offset. `end` selects the exclusive end convention.
    fn offset(self: *Builder, line: u32, column: u32, end: bool) u32 {
        if (line == 0) return 0;
        const line_index = line - 1;
        if (line_index >= self.doc.line_starts.items.len) return @intCast(self.doc.source.len);
        const base = self.doc.line_starts.items[line_index];
        const col = if (end) column else column -| 1;
        const off = @as(u64, base) + col;
        return @intCast(@min(off, self.doc.source.len));
    }

    // --- keys (DESIGN §4.5) ---

    fn finishKeys(self: *Builder) !void {
        self.doc.defs_hash = self.defsHash();
        // Top-level blocks are the document's children (block 0 is the document).
        if (self.doc.blocks.len == 0) return;
        var child = self.doc.blocks.get(0).first_child;
        while (child != none) {
            const block = self.doc.blocks.get(child);
            const key = self.blockKey(child, block);
            self.setField(child, .key, key);
            child = block.next_sibling;
        }
    }

    fn defsHash(self: *Builder) u64 {
        var h = std.hash.XxHash3.init(0);
        for (0..self.doc.links.len) |i| {
            const l = self.doc.links.get(@intCast(i));
            h.update(self.doc.str(l.href_start, l.href_len));
            h.update(self.doc.str(l.title_start, l.title_len));
        }
        for (0..self.doc.footnote_defs.len) |i| {
            const f = self.doc.footnote_defs.get(@intCast(i));
            h.update(self.doc.str(f.label_start, f.label_len));
        }
        return h.final();
    }

    fn blockKey(self: *Builder, index: u32, block: ir.Block) u64 {
        var h = std.hash.XxHash3.init(0);
        h.update(&[_]u8{@intFromEnum(block.kind)});
        h.update(self.doc.source[block.src_start..block.src_end]);
        if (block.kind == .list and block.attr != none) {
            const la = self.doc.lists.get(block.attr);
            h.update(std.mem.asBytes(&la.start));
            h.update(&[_]u8{@intFromBool(la.tight)});
            h.update(std.mem.asBytes(&la.depth));
        }
        if (self.usesRefs(index)) h.update(std.mem.asBytes(&self.doc.defs_hash));
        return h.final();
    }

    /// A block depends on definitions if any run in its subtree is a link or footnote reference.
    fn usesRefs(self: *Builder, index: u32) bool {
        const end = self.doc.subtreeEnd(index);
        var i = index;
        while (i < end) : (i += 1) {
            const b = self.doc.blocks.get(i);
            if (b.run_len == 0) continue;
            var r = b.run_start;
            const run_end = b.run_start + b.run_len;
            while (r < run_end) : (r += 1) {
                const run = self.doc.runs.get(r);
                if (run.link != none or run.kind == .footnote_ref or run.kind == .image) return true;
            }
        }
        return false;
    }
};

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

/// Link classification (DESIGN §4.4): anchor, local Markdown, local file, or external.
pub fn classifyLink(href: []const u8) ir.LinkKind {
    if (std.mem.startsWith(u8, href, "#")) return .anchor;
    if (std.mem.indexOf(u8, href, "://") != null or std.mem.startsWith(u8, href, "mailto:")) return .external;
    // A scheme-less path: relative (or absolute) file. `.md`/`.markdown` → local_md.
    const path = std.mem.sliceTo(href, '#');
    if (std.mem.endsWith(u8, path, ".md") or std.mem.endsWith(u8, path, ".markdown")) return .local_md;
    return .local_file;
}

test "classifyLink" {
    try std.testing.expectEqual(ir.LinkKind.anchor, classifyLink("#section"));
    try std.testing.expectEqual(ir.LinkKind.external, classifyLink("https://example.com"));
    try std.testing.expectEqual(ir.LinkKind.external, classifyLink("mailto:a@b.c"));
    try std.testing.expectEqual(ir.LinkKind.local_md, classifyLink("other.md"));
    try std.testing.expectEqual(ir.LinkKind.local_md, classifyLink("dir/other.md#x"));
    try std.testing.expectEqual(ir.LinkKind.local_file, classifyLink("image.png"));
    try std.testing.expectEqual(ir.LinkKind.local_file, classifyLink("/abs/path"));
}