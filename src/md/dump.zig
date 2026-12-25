//! Deterministic text dump of the IR (DESIGN §4.4), for snapshot tests and the dev `ir-dump`
//! tool. Pre-order blocks with indentation, side-table summaries, memo keys, and the flattened
//! runs under each leaf block. Pure; allocates nothing (depth is recomputed by walking parents).
const std = @import("std");
const ir = @import("ir.zig");

const none = ir.none;

pub fn write(doc: *const ir.Doc, out: *std.Io.Writer) !void {
    for (0..doc.blocks.len) |i| {
        const index: u32 = @intCast(i);
        const b = doc.blocks.get(index);
        try indent(out, depth(doc, index));
        try out.print("{t} [{d}..{d}]", .{ b.kind, b.src_start, b.src_end });
        try sideSummary(doc, b, out);
        if (b.parent == 0 and b.kind != .document) try out.print(" key={x:0>16}", .{b.key});
        try out.print("\n", .{});
        if (b.run_len > 0) {
            for (b.run_start..b.run_start + b.run_len) |r| {
                const run = doc.runs.get(@intCast(r));
                try indent(out, depth(doc, index) + 1);
                try out.print("{t}", .{run.kind});
                try styleSummary(run.style, out);
                if (run.kind == .footnote_ref) {
                    if (run.link != none) try out.print(" def={d}", .{run.link}); // into footnote_defs
                } else if (run.link != none) try out.print(" link={d}({t})", .{ run.link, doc.links.get(run.link).kind });
                if (run.kind == .image) {
                    const src = doc.imageSrc(@intCast(r));
                    try out.print(" src={d}({t})", .{ src, doc.links.get(src).kind });
                }
                if (run.text_len > 0) try out.print(" \"{s}\"", .{doc.runText(@intCast(r))});
                try out.print("\n", .{});
            }
        }
    }
}

fn depth(doc: *const ir.Doc, index: u32) u32 {
    var d: u32 = 0;
    var p = doc.blocks.get(index).parent;
    while (p != none) : (p = doc.blocks.get(p).parent) d += 1;
    return d;
}

fn indent(out: *std.Io.Writer, n: u32) !void {
    for (0..n) |_| try out.print("  ", .{});
}

fn sideSummary(doc: *const ir.Doc, b: ir.Block, out: *std.Io.Writer) !void {
    if (b.attr == none) return;
    switch (b.kind) {
        .heading => {
            const h = doc.headings.get(b.attr);
            try out.print(" level={d}", .{h.level});
            if (h.slug_len > 0) try out.print(" slug=\"{s}\"", .{doc.str(h.slug_start, h.slug_len)});
        },
        .list => {
            const l = doc.lists.get(b.attr);
            try out.print(" {s} start={d} tight={} depth={d}", .{ if (l.ordered) "ordered" else "bullet", l.start, l.tight, l.depth });
        },
        .code => {
            const c = doc.codes.get(b.attr);
            try out.print(" {s} lang=\"{s}\"", .{ if (c.fenced) "fenced" else "indented", doc.str(c.lang_start, c.lang_len) });
        },
        .table => {
            const t = doc.tables.get(b.attr);
            try out.print(" columns={d} aligns=\"{s}\"", .{ t.columns, doc.table_aligns.items[t.aligns_start..][0..t.aligns_len] });
        },
        .footnote_def => {
            const f = doc.footnote_defs.get(b.attr);
            try out.print(" label=\"{s}\" ordinal={d} refs={d}", .{ doc.str(f.label_start, f.label_len), f.ordinal, f.ref_count });
        },
        .alert => try out.print(" kind={t}", .{@as(ir.AlertKind, @enumFromInt(b.attr))}),
        .front_matter => try out.print(" entries={d}", .{b.attr}),
        else => {},
    }
}

fn styleSummary(style: ir.Style, out: *std.Io.Writer) !void {
    const bits = [_]struct { []const u8, bool }{
        .{ "bold", style.bold },   .{ "italic", style.italic }, .{ "strike", style.strike },
        .{ "code", style.code },   .{ "sup", style.sup },       .{ "sub", style.sub },
        .{ "mark", style.mark },   .{ "kbd", style.kbd },       .{ "underline", style.underline },
        .{ "link", style.link },   .{ "g-emoji", style.g_emoji },
        .{ "strike-in-link", style.strike_in_link },
        .{ "code-in-del", style.code_parent == .del },
        .{ "code-in-a", style.code_parent == .link },
    };
    var first = true;
    for (bits) |bit| {
        if (!bit[1]) continue;
        try out.print("{s}{s}", .{ if (first) " +" else ",", bit[0] });
        first = false;
    }
}