//! Debug HTML printer: renders the IR to plain structural HTML so a human (or a browser) can
//! eyeball the bridge output. NOT the GitHub renderer — no CSS, no syntax colours; it exists to
//! make the IR reviewable and to diff against GitHub's structure. Dev-only. Raw HTML blocks are
//! emitted verbatim; inline raw HTML stays escaped text until M5. The first table row is treated
//! as the header (GFM tables always lead with one).
const std = @import("std");
const ir = @import("ir.zig");

const none = ir.none;

pub fn write(doc: *const ir.Doc, out: *std.Io.Writer, gpa: std.mem.Allocator) !void {
    const Frame = struct { end: u32, close: []const u8 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);

    for (0..doc.blocks.len) |i| {
        const index: u32 = @intCast(i);
        while (stack.items.len > 0 and index >= stack.items[stack.items.len - 1].end) {
            try out.print("{s}", .{stack.pop().?.close});
        }
        const b = doc.blocks.get(index);
        const end = doc.subtreeEnd(index);
        switch (b.kind) {
            .document => {},
            .heading => {
                const level = doc.headings.get(b.attr).level;
                try out.print("<h{d}>", .{level});
                try renderRuns(doc, b, out);
                try out.print("</h{d}>\n", .{level});
            },
            .paragraph => {
                if (b.run_len == 0) continue; // an alert's marker-only first paragraph
                try out.print("<p>", .{});
                try renderRuns(doc, b, out);
                try out.print("</p>\n", .{});
            },
            .alert => {
                const kind: ir.AlertKind = @enumFromInt(b.attr);
                const titles = [_][]const u8{ "Note", "Tip", "Important", "Warning", "Caution" };
                try out.print("<div class=\"markdown-alert markdown-alert-{t}\"><p class=\"markdown-alert-title\">{s}</p>\n", .{ kind, titles[@intFromEnum(kind)] });
                try stack.append(gpa, .{ .end = end, .close = "</div>\n" });
            },
            .quote => {
                try out.print("<blockquote>\n", .{});
                try stack.append(gpa, .{ .end = end, .close = "</blockquote>\n" });
            },
            .list => {
                const l = doc.lists.get(b.attr);
                if (l.ordered) {
                    try out.print("<ol start=\"{d}\">\n", .{l.start});
                    try stack.append(gpa, .{ .end = end, .close = "</ol>\n" });
                } else {
                    try out.print("<ul>\n", .{});
                    try stack.append(gpa, .{ .end = end, .close = "</ul>\n" });
                }
            },
            .item => {
                try out.print("<li>", .{});
                try stack.append(gpa, .{ .end = end, .close = "</li>\n" });
            },
            .code => {
                const c = doc.codes.get(b.attr);
                try out.print("<pre><code", .{});
                if (c.lang_len > 0) try out.print(" class=\"language-{s}\"", .{doc.str(c.lang_start, c.lang_len)});
                try out.print(">", .{});
                try escape(out, doc.runText(b.run_start));
                try out.print("</code></pre>\n", .{});
            },
            .html => {
                if (b.run_len > 0) try out.print("{s}", .{doc.runText(b.run_start)});
            },
            .hr => try out.print("<hr>\n", .{}),
            .table => {
                try out.print("<table>\n", .{});
                try stack.append(gpa, .{ .end = end, .close = "</table>\n" });
            },
            .row => {
                try out.print("<tr>", .{});
                try stack.append(gpa, .{ .end = end, .close = "</tr>\n" });
            },
            .cell => {
                const header = isHeaderCell(doc, index);
                const tag = if (header) "th" else "td";
                try out.print("<{s}>", .{tag});
                try renderRuns(doc, b, out);
                try out.print("</{s}>", .{tag});
            },
            // GitHub's `<section class="footnotes"><ol><li id="user-content-fn-…">` (its `h2` is
            // `sr-only`; back-links are layout's, from `ref_count`).
            .footnotes => {
                try out.print("<section class=\"footnotes\">\n", .{});
                try stack.append(gpa, .{ .end = end, .close = "</section>\n" });
            },
            .footnote_def => {
                const f = doc.footnote_defs.get(b.attr);
                try out.print("<li id=\"fn-{s}\">\n", .{doc.str(f.label_start, f.label_len)});
                try stack.append(gpa, .{ .end = end, .close = "</li>\n" });
            },
            else => {
                try out.print("<p>", .{});
                try renderRuns(doc, b, out);
                try out.print("</p>\n", .{});
            },
        }
    }
    while (stack.items.len > 0) try out.print("{s}", .{stack.pop().?.close});
}

/// GFM tables lead with a header row: a cell is a header cell when its row is the table's first.
fn isHeaderCell(doc: *const ir.Doc, cell: u32) bool {
    const row = doc.blocks.get(cell).parent;
    if (row == none) return false;
    const table = doc.blocks.get(row).parent;
    if (table == none) return false;
    return doc.blocks.get(table).first_child == row;
}

fn renderRuns(doc: *const ir.Doc, b: ir.Block, out: *std.Io.Writer) !void {
    for (b.run_start..b.run_start + b.run_len) |r| {
        const run = doc.runs.get(@intCast(r));
        switch (run.kind) {
            .soft_break => try out.print("\n", .{}),
            .hard_break => try out.print("<br>\n", .{}),
            .image => {
                try out.print("<img src=\"", .{});
                try escape(out, doc.linkHref(run.link));
                try out.print("\" alt=\"", .{});
                try escape(out, doc.runText(@intCast(r)));
                try out.print("\">", .{});
            },
            .footnote_ref => {
                try out.print("<sup class=\"footnote-ref\">{s}</sup>", .{doc.runText(@intCast(r))});
            },
            .checkbox_unchecked => try out.print("<input type=\"checkbox\" disabled> ", .{}),
            .checkbox_checked => try out.print("<input type=\"checkbox\" disabled checked> ", .{}),
            .text => try renderText(doc, run, out),
            else => try renderText(doc, run, out),
        }
    }
}

fn renderText(doc: *const ir.Doc, run: ir.Run, out: *std.Io.Writer) !void {
    const s = run.style;
    if (run.link != none) {
        try out.print("<a href=\"", .{});
        try escape(out, doc.linkHref(run.link));
        try out.print("\">", .{});
    }
    if (s.bold) try out.print("<strong>", .{});
    if (s.italic) try out.print("<em>", .{});
    if (s.strike) try out.print("<del>", .{});
    if (s.code) try out.print("<code>", .{});
    if (s.g_emoji) try out.print("<g-emoji>", .{});
    try escape(out, doc.str(run.text_start, run.text_len));
    if (s.g_emoji) try out.print("</g-emoji>", .{});
    if (s.code) try out.print("</code>", .{});
    if (s.strike) try out.print("</del>", .{});
    if (s.italic) try out.print("</em>", .{});
    if (s.bold) try out.print("</strong>", .{});
    if (run.link != none) try out.print("</a>", .{});
}

fn escape(out: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| {
        switch (byte) {
            '&' => try out.print("&amp;", .{}),
            '<' => try out.print("&lt;", .{}),
            '>' => try out.print("&gt;", .{}),
            '"' => try out.print("&quot;", .{}),
            else => try out.writeByte(byte),
        }
    }
}