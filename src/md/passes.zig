//! Passes over the IR after the bridge (DESIGN §4.3): alerts, footnote resolution, heading
//! slugs. (Task checkboxes and emoji shortcodes are emitted by the bridge itself, because
//! one needs the cmark tree and the other splits runs.) Pure over `doc`; allocations: the slug
//! dedupe map and scratch buffer in `ir_arena`, the slugs in the strings arena.
//!
//! The passes leave memo keys alone, but one: alert-ness is a function of the block's own source
//! and footnote resolution of `defs_hash`, both already in the key (§4.5), but the footnotes
//! section draws a back-link per reference, so `footnotes` folds the counts into its key (a second
//! reference elsewhere adds `↩²` without touching the section's source). Slugs depend on earlier
//! headings (dedupe), so two `# Foo` share a key but not a slug; that's fine because keys index
//! the layout cache and a slug is never drawn (it is navigation data, read from `headings`).
const std = @import("std");
const ir = @import("ir.zig");
const slug = @import("slug.zig");

const assert = std.debug.assert;
const none = ir.none;

pub const Error = error{ DocumentTooComplex, OutOfMemory };

pub fn run(doc: *ir.Doc) Error!void {
    alerts(doc);
    footnotes(doc);
    try slugs(doc);
}

/// The raw-HTML tree's invariants the layout relies on (M5 task 4): every `details` block is
/// listed once, in document order (`Doc.details`, a view's toggles index it), and a container's
/// source span reaches its last child (a `<details>`'s memo key must cover the Markdown inside
/// it, not just its opening tag).
pub fn structureHtml(doc: *ir.Doc) Error!void {
    const gpa = doc.ir_arena.allocator();
    const blocks = doc.blocks.slice();
    const source_len: u32 = @intCast(doc.source.len);
    // Reverse pre-order: every child is after its parent, so one pass gives each container the
    // largest end below it.
    var i = blocks.len;
    while (i > 0) {
        i -= 1;
        const children_end = blk: {
            var end = blocks.items(.src_end)[i];
            var child = blocks.items(.first_child)[i];
            while (child != none) : (child = blocks.items(.next_sibling)[child]) {
                end = @max(end, blocks.items(.src_end)[child]);
            }
            break :blk end;
        };
        blocks.items(.src_end)[i] = @min(children_end, source_len);
    }
    doc.details.clearRetainingCapacity();
    for (blocks.items(.kind), 0..) |kind, index| {
        if (kind != .details) continue;
        try doc.details.append(gpa, @intCast(index));
    }
}

/// `> [!NOTE]` + content → `alert`. Rules measured on GitHub (gh api markdown, 2026-12-01):
/// top-level blockquotes only (one inside a list item stays a quote); the marker is the whole
/// first line, unstyled, any case; something must follow it: either more lines in the same
/// paragraph (after a soft or hard break) or more blocks. `> [!NOTE] text` on one line, a bare
/// `> [!WARNING]`, and `> **[!NOTE]**` all stay blockquotes.
pub fn alerts(doc: *ir.Doc) void {
    if (doc.blocks.len == 0) return;
    const blocks = doc.blocks.slice();
    const kinds = blocks.items(.kind);
    assert(kinds[0] == .document);
    var quote = blocks.items(.first_child)[0];
    while (quote != none) : (quote = blocks.items(.next_sibling)[quote]) {
        if (kinds[quote] != .quote) continue;
        const para = blocks.items(.first_child)[quote];
        if (para == none or kinds[para] != .paragraph) continue;
        const run_start = blocks.items(.run_start)[para];
        const run_len = blocks.items(.run_len)[para];
        if (run_len == 0) continue;
        const marker = doc.runs.get(run_start);
        if (marker.kind != .text or @as(u16, @bitCast(marker.style)) != 0 or marker.link != none) continue;
        const kind = alertKind(doc.str(marker.text_start, marker.text_len)) orelse continue;
        if (run_len >= 3 and isBreak(doc.runs.items(.kind)[run_start + 1])) {
            // Narrow the paragraph past marker + break: no run moves (the two stay unreferenced).
            blocks.items(.run_start)[para] = run_start + 2;
            blocks.items(.run_len)[para] = run_len - 2;
        } else if (run_len == 1 and blocks.items(.next_sibling)[para] != none) {
            blocks.items(.run_len)[para] = 0; // an empty paragraph renders nothing
        } else continue;
        kinds[quote] = .alert;
        blocks.items(.attr)[quote] = @intFromEnum(kind);
    }
}

fn isBreak(kind: ir.RunKind) bool {
    return kind == .soft_break or kind == .hard_break;
}

/// `[!NOTE]` … `[!CAUTION]`, ASCII case-insensitive, exact.
pub fn alertKind(text: []const u8) ?ir.AlertKind {
    if (text.len < 4 or !std.mem.startsWith(u8, text, "[!") or text[text.len - 1] != ']') return null;
    const name = text[2 .. text.len - 1];
    const info = @typeInfo(ir.AlertKind).@"enum"; // 0.17: field_names / field_values
    inline for (info.field_names, info.field_values) |field_name, value| {
        if (std.ascii.eqlIgnoreCase(name, field_name)) return @enumFromInt(value);
    }
    return null;
}

/// Ordinals and back-link counts. cmark-gfm already numbered each reference by first use
/// (the run's text is "1", "2", …), moved the definitions into that order and dropped
/// unreferenced ones, so definition k has ordinal k + 1. Each `footnote_ref` run gets
/// `link` = its definition's index. A reference whose number doesn't name a definition (not
/// produced by cmark, but the IR is not trusted here) keeps `link = none`.
pub fn footnotes(doc: *ir.Doc) void {
    const defs = doc.footnote_defs.slice();
    for (defs.items(.ordinal), defs.items(.ref_count), 0..) |*ordinal, *count, k| {
        ordinal.* = @intCast(k + 1);
        count.* = 0;
    }
    const runs = doc.runs.slice();
    for (runs.items(.kind), runs.items(.link), 0..) |kind, *link, i| {
        if (kind != .footnote_ref) continue;
        const r = runs.get(i);
        const number = std.fmt.parseInt(u32, doc.str(r.text_start, r.text_len), 10) catch continue;
        if (number == 0 or number > defs.len) continue;
        link.* = number - 1;
        defs.items(.ref_count)[number - 1] += 1;
    }
    if (defs.len == 0) return;
    const section = doc.blocks.items(.parent)[doc.blocks.items(.parent)[defs.items(.block)[0]]];
    assert(doc.blocks.items(.kind)[section] == .footnotes);
    const key = &doc.blocks.items(.key)[section];
    key.* = std.hash.XxHash3.hash(key.*, std.mem.sliceAsBytes(defs.items(.ref_count)));
    // The section's span hash covers the definitions' text, not their order, which cmark sets by
    // first reference: `x[^a] y[^b]` and `x[^b] y[^a]` reorder it (M2 review). Fold in each
    // definition's source start, in section order.
    const src_starts = doc.blocks.items(.src_start);
    for (defs.items(.block)) |block| {
        key.* = std.hash.XxHash3.hash(key.*, std.mem.asBytes(&src_starts[block]));
    }
}

/// Slug for every heading, deduplicated like GitHub: the n-th repeat of a base slug gets
/// `-n`, counted per base only (so `Foo`, `Foo`, `Foo 1` → foo, foo-1, foo-1, as on GitHub).
/// Text comes from text, emoji, and footnote-ref runs (an image's alt is not heading text).
pub fn slugs(doc: *ir.Doc) Error!void {
    const n_headings: u32 = @intCast(doc.headings.len);
    if (n_headings == 0) return;
    const gpa = doc.ir_arena.allocator();
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    defer seen.deinit(gpa);
    try seen.ensureTotalCapacity(gpa, n_headings); // bounded by limits.ir_headings_max
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    for (0..n_headings) |h| {
        const block = doc.blocks.get(doc.headings.items(.block)[h]);
        assert(block.kind == .heading);
        buf.clearRetainingCapacity();
        for (block.run_start..block.run_start + block.run_len) |i| {
            const r = doc.runs.get(i);
            if (r.kind != .text and r.kind != .emoji and r.kind != .footnote_ref and r.kind != .html_inline) continue; // html_inline: as before it had its own kind (GitHub's slug of tags unverified, §18)
            try slug.appendBase(&buf, gpa, doc.str(r.text_start, r.text_len));
        }
        const gop = seen.getOrPutAssumeCapacity(buf.items);
        if (gop.found_existing) {
            gop.value_ptr.* += 1;
            var suffix: [11]u8 = undefined;
            try buf.appendSlice(gpa, std.fmt.bufPrint(&suffix, "-{d}", .{gop.value_ptr.*}) catch unreachable); // ≤ "-" + 10 digits
        } else gop.value_ptr.* = 0;
        // A spliced IR (incremental reparse, ADR-044) still holds the unchanged headings' slugs:
        // keep one that is the same, so each edit doesn't copy every slug again.
        const current = doc.str(doc.headings.items(.slug_start)[h], doc.headings.items(.slug_len)[h]);
        const ref: ir.StrRef = if (current.len > 0 and std.mem.eql(u8, current, buf.items))
            .{ .start = doc.headings.items(.slug_start)[h], .len = doc.headings.items(.slug_len)[h] }
        else
            try doc.copyString(buf.items);
        // The scratch buffer is reused: key a base by the stored slug, never by the buffer.
        if (!gop.found_existing) gop.key_ptr.* = doc.str(ref.start, ref.len);
        doc.headings.items(.slug_start)[h] = ref.start;
        doc.headings.items(.slug_len)[h] = ref.len;
    }
}
