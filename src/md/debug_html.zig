//! Debug HTML printer: renders the IR as cmark-gfm's own HTML renderer renders the tree it came
//! from (`html.c` and the table/tasklist/strikethrough extensions, 0.29.0.gfm.14, `UNSAFE`, no
//! sourcepos), so the spec structure tests (`spec_test.zig`, DESIGN §16) can prove the bridge
//! loses nothing. Same tags, attributes, escaping and newlines; the one thing it cannot repeat
//! is inline nesting, because the IR keeps inline styles as bits: each run is wrapped in its own
//! style tags (`<em>a</em><em>b</em>`, fixed order a > strong > em > del > code), and the test
//! flattens both sides before comparing. What the passes add is printed GitHub's way (cmark
//! knows none of it): alerts as `div.markdown-alert`, `g-emoji`, shortcodes as their emoji.
//! Dev-only (`zig build ir-dump -- file.md --html`); allocates through `gpa`.
const std = @import("std");
const ir = @import("ir.zig");

const none = ir.none;
const assert = std.debug.assert;

pub fn write(doc: *const ir.Doc, out: *std.Io.Writer, gpa: std.mem.Allocator) !void {
    var p: Printer = .{ .doc = doc, .out = out };
    // References seen so far per footnote definition: the `-2`, `-3` suffixes of `fnref-` ids.
    const refs_seen = try gpa.alloc(u32, doc.footnote_defs.len);
    defer gpa.free(refs_seen);
    @memset(refs_seen, 0);
    p.refs_seen = refs_seen;
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);

    for (0..doc.blocks.len) |i| {
        const index: u32 = @intCast(i);
        while (stack.items.len > 0 and index >= stack.items[stack.items.len - 1].end) {
            try p.close(stack.pop().?);
        }
        if (try p.open(index)) |frame| try stack.append(gpa, frame);
    }
    while (stack.items.len > 0) try p.close(stack.pop().?);
}

/// A container still open, and how to close it.
const Frame = struct {
    end: u32,
    block: u32,
    close: enum { none, quote, alert, ul, ol, item, table, row, footnotes, footnote_def, front_matter, front_matter_row },
};

const Printer = struct {
    doc: *const ir.Doc,
    out: *std.Io.Writer,
    /// The last byte written: cmark's `cr()` adds a line feed only after a byte that isn't one.
    /// '\n' at the start, as cmark's empty buffer gets none.
    last: u8 = '\n',
    refs_seen: []u32 = &.{},
    /// Table state, as cmark's `html_table_state` (GFM tables don't nest).
    tbody_open: bool = false,
    column: u32 = 0,
    /// Definitions whose back-links are written (cmark's `written_footnote_ix`).
    footnotes_seen: u32 = 0,
    backrefs_written: u32 = 0,

    fn put(p: *Printer, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        try p.out.writeAll(bytes);
        p.last = bytes[bytes.len - 1];
    }

    fn cr(p: *Printer) !void {
        if (p.last != '\n') try p.put("\n");
    }

    fn putInt(p: *Printer, value: u32) !void {
        var buf: [10]u8 = undefined;
        try p.put(std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable); // 10 digits fit any u32
    }

    /// cmark's `escape_html` (not secure mode): `"`, `&`, `<`, `>`.
    fn escape(p: *Printer, text: []const u8) !void {
        for (text) |byte| switch (byte) {
            '&' => try p.put("&amp;"),
            '<' => try p.put("&lt;"),
            '>' => try p.put("&gt;"),
            '"' => try p.put("&quot;"),
            else => try p.put(&.{byte}),
        };
    }

    /// cmark's `houdini_escape_href`: `&` and `'` as entities, everything outside its safe set
    /// (alphanumerics and ``!#$%()*+,-./:;=?@_~``) as `%XX`.
    fn escapeHref(p: *Printer, text: []const u8) !void {
        for (text) |byte| {
            if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "!#$%()*+,-./:;=?@_~", byte) != null) {
                try p.put(&.{byte});
            } else if (byte == '&') {
                try p.put("&amp;");
            } else if (byte == '\'') {
                try p.put("&#x27;");
            } else {
                const hex = "0123456789ABCDEF";
                try p.put(&.{ '%', hex[byte >> 4], hex[byte & 0xF] });
            }
        }
    }

    fn parentKind(p: *const Printer, b: ir.Block) ?ir.BlockKind {
        if (b.parent == none) return null;
        return p.doc.blocks.items(.kind)[b.parent];
    }

    fn inFrontMatterCell(doc: *const ir.Doc, b: ir.Block) bool {
        if (b.kind != .cell or b.parent == none) return false;
        const row = doc.blocks.get(b.parent);
        if (row.kind != .row or row.parent == none) return false;
        return doc.blocks.items(.kind)[row.parent] == .front_matter;
    }

    /// Prints a block's opening (or all of a leaf) and returns the frame to close it, if any.
    fn open(p: *Printer, index: u32) !?Frame {
        const doc = p.doc;
        const b = doc.blocks.get(index);
        const end = doc.subtreeEnd(index);
        switch (b.kind) {
            .document => return null,
            .heading => {
                const level = doc.headings.get(b.attr).level;
                const tag = [_]u8{ '0' + level };
                try p.cr();
                try p.put("<h");
                try p.put(&tag);
                try p.put(">");
                try p.runs(b, 0);
                try p.put("</h");
                try p.put(&tag);
                try p.put(">\n");
            },
            .paragraph => try p.paragraph(b),
            .alert => {
                const kind: ir.AlertKind = @enumFromInt(b.attr);
                const titles = [_][]const u8{ "Note", "Tip", "Important", "Warning", "Caution" };
                try p.cr();
                try p.put("<div class=\"markdown-alert markdown-alert-");
                try p.put(@tagName(kind));
                try p.put("\">\n<p class=\"markdown-alert-title\">");
                try p.put(titles[@intFromEnum(kind)]);
                try p.put("</p>\n");
                return .{ .end = end, .block = index, .close = .alert };
            },
            .quote => {
                try p.cr();
                try p.put("<blockquote>\n");
                return .{ .end = end, .block = index, .close = .quote };
            },
            .list => {
                // The footnotes section's synthetic list: the section prints its `<ol>`.
                if (p.parentKind(b) == .footnotes) return .{ .end = end, .block = index, .close = .none };
                const l = doc.lists.get(b.attr);
                try p.cr();
                if (!l.ordered) {
                    try p.put("<ul>\n");
                    return .{ .end = end, .block = index, .close = .ul };
                }
                if (l.start == 1) {
                    try p.put("<ol>\n");
                } else {
                    try p.put("<ol start=\"");
                    try p.putInt(l.start);
                    try p.put("\">\n");
                }
                return .{ .end = end, .block = index, .close = .ol };
            },
            .item => {
                try p.cr();
                try p.put("<li>");
                // The tasklist extension prints the checkbox at the item (our first run).
                if (checkboxRun(doc, b)) |checked| {
                    try p.put(if (checked)
                        "<input type=\"checkbox\" checked=\"\" disabled=\"\" /> "
                    else
                        "<input type=\"checkbox\" disabled=\"\" /> ");
                }
                return .{ .end = end, .block = index, .close = .item };
            },
            .code => try p.codeBlock(b),
            .html => {
                try p.cr();
                if (b.run_len > 0) try p.put(doc.runText(b.run_start));
                try p.cr();
            },
            .hr => {
                try p.cr();
                try p.put("<hr />\n");
            },
            .table => {
                try p.cr();
                try p.put("<table>");
                p.tbody_open = false;
                return .{ .end = end, .block = index, .close = .table };
            },
            .front_matter => {
                try p.cr();
                try p.put("<div class=\"front-matter\">\n");
                return .{ .end = end, .block = index, .close = .front_matter };
            },
            .row => {
                if (p.parentKind(b) == .front_matter) {
                    try p.cr();
                    try p.put("<div class=\"front-matter-row\">\n");
                    return .{ .end = end, .block = index, .close = .front_matter_row };
                }
                try p.cr();
                if (isHeaderRow(doc, index)) {
                    try p.put("<thead>");
                    try p.cr();
                } else if (!p.tbody_open) {
                    try p.put("<tbody>");
                    try p.cr();
                    p.tbody_open = true;
                }
                try p.put("<tr>");
                p.column = 0;
                return .{ .end = end, .block = index, .close = .row };
            },
            .cell => {
                if (inFrontMatterCell(doc, b)) {
                    try p.cr();
                    try p.put("<span>");
                    try p.runs(b, 0);
                    try p.put("</span>\n");
                } else try p.cell(b);
            },
            .footnotes => {
                try p.put("<section class=\"footnotes\" data-footnotes>\n<ol>\n");
                return .{ .end = end, .block = index, .close = .footnotes };
            },
            .footnote_def => {
                const f = doc.footnote_defs.get(b.attr);
                p.footnotes_seen += 1;
                try p.put("<li id=\"fn-");
                try p.escapeHref(doc.str(f.label_start, f.label_len));
                try p.put("\">\n");
                return .{ .end = end, .block = index, .close = .footnote_def };
            },
            else => {
                try p.cr();
                try p.put("<p>");
                try p.runs(b, 0);
                try p.put("</p>\n");
            },
        }
        return null;
    }

    fn close(p: *Printer, frame: Frame) !void {
        switch (frame.close) {
            .none => {},
            .quote => {
                try p.cr();
                try p.put("</blockquote>\n");
            },
            .alert => {
                try p.cr();
                try p.put("</div>\n");
            },
            .ul => try p.put("</ul>\n"),
            .ol => try p.put("</ol>\n"),
            .item => try p.put("</li>\n"),
            .table => {
                if (p.tbody_open) {
                    try p.cr();
                    try p.put("</tbody>");
                    try p.cr();
                }
                p.tbody_open = false;
                try p.cr();
                try p.put("</table>");
                try p.cr();
            },
            .row => {
                try p.cr();
                try p.put("</tr>");
                if (isHeaderRow(p.doc, frame.block)) {
                    try p.cr();
                    try p.put("</thead>");
                }
            },
            .footnotes => try p.put("</ol>\n</section>\n"),
            .footnote_def => {
                if (p.backrefs_written < p.footnotes_seen) {
                    try p.backref(p.doc.blocks.items(.attr)[frame.block]);
                    try p.put("\n");
                }
                try p.put("</li>\n");
            },
            .front_matter, .front_matter_row => {
                try p.cr();
                try p.put("</div>\n");
            },
        }
    }

    /// cmark omits `<p>` in a tight list's items; a definition's last paragraph carries its
    /// back-links.
    fn paragraph(p: *Printer, b: ir.Block) !void {
        const doc = p.doc;
        if (b.run_len == 0 and p.parentKind(b) == .alert) return; // an alert's marker-only first paragraph
        // The checkbox was printed with the item.
        const skip: u32 = if (b.run_len > 0 and isCheckbox(doc.runs.items(.kind)[b.run_start])) 1 else 0;
        var tight = false;
        if (b.parent != none and p.parentKind(b) == .item) {
            const list = doc.blocks.get(b.parent).parent;
            if (list != none and doc.blocks.items(.kind)[list] == .list) {
                tight = doc.lists.items(.tight)[doc.blocks.items(.attr)[list]];
            }
        }
        if (tight) return p.runs(b, skip);
        try p.cr();
        try p.put("<p>");
        try p.runs(b, skip);
        if (p.parentKind(b) == .footnote_def and b.next_sibling == none) {
            try p.put(" ");
            try p.backref(doc.blocks.items(.attr)[b.parent]);
        }
        try p.put("</p>\n");
    }

    fn codeBlock(p: *Printer, b: ir.Block) !void {
        const doc = p.doc;
        const c = doc.codes.get(b.attr);
        try p.cr();
        if (c.info_len == 0) {
            try p.put("<pre><code>");
        } else {
            const info = doc.str(c.info_start, c.info_len);
            const first = std.mem.indexOfAny(u8, info, " \t\n\x0b\x0c\r") orelse info.len;
            try p.put("<pre><code class=\"language-");
            try p.escape(info[0..first]);
            try p.put("\">");
        }
        if (b.run_len > 0) try p.escape(doc.runText(b.run_start));
        try p.put("</code></pre>\n");
    }

    fn cell(p: *Printer, b: ir.Block) !void {
        const doc = p.doc;
        const header = isHeaderRow(doc, b.parent);
        const row = doc.blocks.get(b.parent);
        const t = doc.tables.get(doc.blocks.items(.attr)[row.parent]);
        const aligns = doc.table_aligns.items[t.aligns_start..][0..t.aligns_len];
        const column = p.column;
        p.column += 1;
        try p.cr();
        try p.put(if (header) "<th" else "<td");
        if (column < aligns.len) switch (aligns[column]) {
            'l' => try p.put(" align=\"left\""),
            'c' => try p.put(" align=\"center\""),
            'r' => try p.put(" align=\"right\""),
            else => {},
        };
        try p.put(">");
        try p.runs(b, 0);
        try p.put(if (header) "</th>" else "</td>");
    }

    /// cmark's `S_put_footnote_backref`: `↩`, then `↩²`… for every further reference.
    fn backref(p: *Printer, def: u32) !void {
        if (p.backrefs_written >= p.footnotes_seen) return;
        p.backrefs_written = p.footnotes_seen;
        const f = p.doc.footnote_defs.get(def);
        const label = p.doc.str(f.label_start, f.label_len);
        const m = p.footnotes_seen;
        try p.put("<a href=\"#fnref-");
        try p.escapeHref(label);
        try p.put("\" class=\"footnote-backref\" data-footnote-backref data-footnote-backref-idx=\"");
        try p.putInt(m);
        try p.put("\" aria-label=\"Back to reference ");
        try p.putInt(m);
        try p.put("\">↩</a>");
        var n: u32 = 2;
        while (n <= f.ref_count) : (n += 1) {
            try p.put(" <a href=\"#fnref-");
            try p.escapeHref(label);
            try p.put("-");
            try p.putInt(n);
            try p.put("\" class=\"footnote-backref\" data-footnote-backref data-footnote-backref-idx=\"");
            try p.putInt(m);
            try p.put("-");
            try p.putInt(n);
            try p.put("\" aria-label=\"Back to reference ");
            try p.putInt(m);
            try p.put("-");
            try p.putInt(n);
            try p.put("\">↩<sup class=\"footnote-ref\">");
            try p.putInt(n);
            try p.put("</sup></a>");
        }
    }

    /// A leaf's runs from `skip` on, each in its own style tags.
    fn runs(p: *Printer, b: ir.Block, skip: u32) !void {
        assert(skip <= b.run_len);
        for (b.run_start + skip..b.run_start + b.run_len) |r| {
            const run = p.doc.runs.get(@intCast(r));
            if (isCheckbox(run.kind)) continue; // printed with the item
            try p.openStyle(run);
            try p.runBody(@intCast(r), run);
            try p.closeStyle(run);
        }
    }

    fn runBody(p: *Printer, index: u32, run: ir.Run) !void {
        const doc = p.doc;
        switch (run.kind) {
            .soft_break => try p.put("\n"),
            .hard_break => try p.put("<br />\n"),
            .html_inline => try p.put(doc.runText(index)),
            .image => {
                try p.put("<img src=\"");
                const src = doc.imageSrc(index);
                try p.escapeHref(doc.linkHref(src));
                try p.put("\" alt=\"");
                try p.escape(doc.runText(index));
                const title = doc.linkTitle(src);
                if (title.len > 0) {
                    try p.put("\" title=\"");
                    try p.escape(title);
                }
                try p.put("\" />");
            },
            .footnote_ref => {
                assert(run.link != none); // the footnote pass resolved it (cmark only makes resolved refs)
                const f = doc.footnote_defs.get(run.link);
                const label = doc.str(f.label_start, f.label_len);
                p.refs_seen[run.link] += 1;
                try p.put("<sup class=\"footnote-ref\"><a href=\"#fn-");
                try p.escapeHref(label);
                try p.put("\" id=\"fnref-");
                try p.escapeHref(label);
                if (p.refs_seen[run.link] > 1) {
                    try p.put("-");
                    try p.putInt(p.refs_seen[run.link]);
                }
                try p.put("\" data-footnote-ref>");
                try p.escapeHref(doc.runText(index));
                try p.put("</a></sup>");
            },
            .checkbox_unchecked, .checkbox_checked => unreachable, // skipped by `runs`
            .text, .emoji, .math_inline => try p.escape(doc.str(run.text_start, run.text_len)),
        }
    }

    /// A footnote reference's `link` is its definition, not a link (the sup holds its own `a`).
    fn hasLink(run: ir.Run) bool {
        return run.link != none and run.kind != .footnote_ref;
    }

    fn openStyle(p: *Printer, run: ir.Run) !void {
        const s = run.style;
        if (hasLink(run)) {
            try p.put("<a href=\"");
            try p.escapeHref(p.doc.linkHref(run.link));
            const title = p.doc.linkTitle(run.link);
            if (title.len > 0) {
                try p.put("\" title=\"");
                try p.escape(title);
            }
            try p.put("\">");
        }
        if (s.bold) try p.put("<strong>");
        if (s.italic) try p.put("<em>");
        if (s.strike) try p.put("<del>");
        if (s.code) try p.put("<code>");
        if (s.g_emoji) try p.put("<g-emoji>");
    }

    fn closeStyle(p: *Printer, run: ir.Run) !void {
        const s = run.style;
        if (s.g_emoji) try p.put("</g-emoji>");
        if (s.code) try p.put("</code>");
        if (s.strike) try p.put("</del>");
        if (s.italic) try p.put("</em>");
        if (s.bold) try p.put("</strong>");
        if (hasLink(run)) try p.put("</a>");
    }
};

fn isCheckbox(kind: ir.RunKind) bool {
    return kind == .checkbox_unchecked or kind == .checkbox_checked;
}

/// The checkbox of a task item (the first run of its first paragraph), or null.
fn checkboxRun(doc: *const ir.Doc, item: ir.Block) ?bool {
    if (item.first_child == none) return null;
    const first = doc.blocks.get(item.first_child);
    if (first.kind != .paragraph or first.run_len == 0) return null;
    const kind = doc.runs.items(.kind)[first.run_start];
    if (!isCheckbox(kind)) return null;
    return kind == .checkbox_checked;
}

/// GFM tables lead with a header row: a row is the header when it is its table's first.
fn isHeaderRow(doc: *const ir.Doc, row: u32) bool {
    if (row == none) return false;
    const table = doc.blocks.get(row).parent;
    if (table == none) return false;
    return doc.blocks.get(table).first_child == row;
}
