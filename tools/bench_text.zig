//! `zig build bench`, text section: each stage of the text pipeline (DESIGN §5) timed over the
//! text of every leaf block of a document (assembled from the IR as layout does, set as body
//! text), then the whole block layout (`layout.Document`) at a fixed content width, so the
//! numbers don't depend on a window. Each row is the median of
//! `passes` passes over the document. No budgets: the rows track the estimates in each module's
//! header comment (AGENTS.md budgets cover cold start and frames, in bench_frame.zig).
//! Dev-only, never shipped.
const std = @import("std");
const core = @import("core");
const text = @import("text");
const fonts = @import("fonts");
const layout = @import("layout");
const md = @import("md");
const app = @import("app");
const limits = @import("limits");

const TextSystem = app.document_view.TextSystem;
const DocumentView = app.document_view.DocumentView;
const assert = std.debug.assert;

/// Odd, so the median is one pass.
const passes = 21;
/// The content width (physical px at 1×) DESIGN §5's README numbers were measured at.
const content_width_px = 830;

pub fn run(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, source: []const u8) !void {
    var system: TextSystem = undefined;
    try system.init();
    defer system.deinit();
    const view = try arena.create(DocumentView);
    try view.initFromSource(io, source);
    defer view.deinit();
    const paragraphs = try leafTexts(arena, view, &system.faces);
    var longest: u32 = 1;
    var bytes: usize = 0;
    for (paragraphs) |paragraph| {
        longest = @max(longest, @as(u32, @intCast(paragraph.len)));
        bytes += paragraph.len;
    }
    var scratch_buffers: text.lines.Buffers = try .init(arena, longest, 2 * longest + limits.shape_glyphs_max);
    const scratch = &scratch_buffers;
    const share = asciiShare(paragraphs, bytes);
    try out.print("text pipeline: {d} leaf blocks, {d} bytes after collapsing ({d:.1} % ASCII, {d:.1} % in all-ASCII " ++
        "blocks), at {d} px; median of {d} passes\n", .{
        paragraphs.len, bytes, share.ascii_percent, share.all_ascii_percent, content_width_px, passes,
    });

    // The first layout pays for opening fallback faces and shaping every distinct word.
    var stage: Layout = .{ .system = &system, .view = view, .scale = 1 };
    const cold_ns = try once(io, &stage);
    const glyphs = view.shown().document.counts.glyphs;
    const shapes = &system.shapes;
    try row(out, "layout, cold (fresh caches)", ms(cold_ns), "ms", try note(arena, "shape cache: {d} words, {d:.2} MiB of ring", .{
        shapes.stats.misses, @as(f64, @floatFromInt(shapes.head - shapes.tail)) / (1024 * 1024),
    }));

    const graphemes_ns = try median(io, Graphemes{ .paragraphs = paragraphs, .out = scratch.graphemes, .find = text.unibreak.graphemeBreaks });
    try row(out, "graphemes (ASCII fast path)", perByte(graphemes_ns, bytes), "ns/byte", "");
    const uax_ns = try median(io, Graphemes{ .paragraphs = paragraphs, .out = scratch.graphemes, .find = text.unibreak.graphemeBreaksUax });
    try row(out, "graphemes (libunibreak alone, reference)", perByte(uax_ns, bytes), "ns/byte", "");
    const breaks_ns = try median(io, LineBreaks{ .paragraphs = paragraphs, .out = scratch.line_breaks });
    try row(out, "break opportunities (Chrome rules)", perByte(breaks_ns, bytes), "ns/byte", "");
    const itemize_ns = try median(io, Itemize{ .system = &system, .paragraphs = paragraphs, .scratch = scratch });
    try row(out, "itemize (graphemes + faces + words)", perByte(itemize_ns, bytes), "ns/byte", "");

    const words = try collectWords(arena, &system, paragraphs, scratch);
    var word_bytes: usize = 0;
    for (words) |word| word_bytes += word.word.end - word.word.start;
    const shape_ns = try median(io, ShapeUncached{ .system = &system, .words = words, .out = scratch.shaped });
    try row(out, "shaping, HarfBuzz (no cache)", mbPerS(word_bytes, shape_ns), "MB/s", try note(arena, "{d} words, {d:.2} ms", .{ words.len, ms(shape_ns) }));
    const cached_ns = try median(io, ShapeCached{ .system = &system, .words = words, .out = scratch.shaped });
    try row(out, "shaping, ShapeCache hits", mbPerS(word_bytes, cached_ns), "MB/s", try note(arena, "{d:.1} ns per word", .{perUnit(cached_ns, words.len)}));

    // Blocks, margins and inline assembly included: the whole `layout.Document.layout`. At 1.25×
    // the same CSS width (the same lines) with subpixel advances. One unmeasured pass first, in
    // case the new sizes need anything the cold pass didn't (shapes are cached in design units).
    stage.scale = 1.25;
    _ = try once(io, &stage);
    const subpixel_ns = try median(io, &stage);
    stage.scale = 1;
    const whole_ns = try median(io, &stage);
    const blocks = view.shown().doc.blocks.len;
    try row(out, "layout, warm (1×: whole-pixel advances)", ms(whole_ns), "ms", try note(arena, "{d:.1} ns/byte, {d} glyphs, {d:.2} µs per block", .{
        perByte(whole_ns, bytes), glyphs, perUnit(whole_ns, blocks) / 1000,
    }));
    try row(out, "layout, warm (1.25×: subpixel advances)", ms(subpixel_ns), "ms", try note(arena, "{d:.1} ns/byte; whole-pixel costs {d:.1} ns/glyph more", .{
        perByte(subpixel_ns, bytes),
        (@as(f64, @floatFromInt(whole_ns)) - @as(f64, @floatFromInt(subpixel_ns))) / @as(f64, @floatFromInt(glyphs)),
    }));
    // Hinted advances (ADR-031): the same 1× layout with the advance cache emptied first, so every
    // distinct (face, size, glyph) loads a hinted glyph once: what a cold start pays.
    const misses_before = system.advances.stats.misses;
    const cold_advances_ns = try median(io, ColdAdvances{ .layout = &stage });
    const misses = (system.advances.stats.misses - misses_before) / passes;
    const fill_ns = @as(f64, @floatFromInt(cold_advances_ns)) - @as(f64, @floatFromInt(whole_ns));
    try row(out, "layout, 1× with hinted advances cold", ms(cold_advances_ns), "ms", try note(arena, "{d} misses: +{d:.2} ms, {d:.2} µs per miss", .{
        misses, fill_ns / 1e6, fill_ns / 1e3 / @as(f64, @floatFromInt(@max(misses, 1))),
    }));
    // The same with freshly opened faces: FreeType's autohinter computes each face's global
    // metrics on its first hinted load. Faces reopen outside the timed span.
    var fresh_samples: [passes]u64 = undefined;
    for (&fresh_samples) |*sample| {
        system.faces.deinit();
        try system.faces.init(&system.set);
        sample.* = try once(io, ColdAdvances{ .layout = &stage });
    }
    std.mem.sortUnstable(u64, &fresh_samples, {}, std.sort.asc(u64));
    const fresh_ns = fresh_samples[passes / 2];
    try row(out, "layout, 1× hinted cold, faces just opened", ms(fresh_ns), "ms", try note(arena, "+{d:.2} ms over warm faces", .{
        (@as(f64, @floatFromInt(fresh_ns)) - @as(f64, @floatFromInt(cold_advances_ns))) / 1e6,
    }));
    // M3's memo (DESIGN §4.5): the README with one paragraph edited, laid out reusing the shown
    // layout's unchanged blocks (it is at 1× here). Its own parse arena: a back generation is filled
    // by a worker in the app.
    const middle_gap = std.mem.indexOfPos(u8, source, source.len / 2, "\n\n") orelse source.len;
    const edited = try std.mem.concat(arena, u8, &.{ source[0..middle_gap], " edited", source[middle_gap..] });
    var parse_arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    try view.back().loadBytes(io, edited, &parse_arena);
    var relayout: Relayout = .{ .system = &system, .view = view };
    const relayout_ns = try median(io, &relayout);
    const back = &view.back().document;
    try row(out, "re-layout, one paragraph edited (memo, 1×)", ms(relayout_ns), "ms", try note(arena, "{d} of {d} top-level blocks copied, {d:.0}× faster than whole", .{
        back.memo_hits,                                                           back.laid_count,
        @as(f64, @floatFromInt(whole_ns)) / @as(f64, @floatFromInt(relayout_ns)),
    }));
    // M4 task 5d-1 (ADR-060): the same edit in a second layout lane, as a second window at 1.25×
    // (1125 px) lays it out. A version shown in both windows costs the two rows' sum.
    view.selectLane(1);
    _ = try view.ensureLayout(&system, 1125, 1.25);
    try view.back().sizeLane(1);
    var relayout_lane: RelayoutLane = .{ .system = &system, .view = view, .lane = 1 };
    const relayout_lane_ns = try median(io, &relayout_lane);
    const back_lane = view.back().laneDocument(1);
    try row(out, "re-layout, the same edit in a 2nd lane (memo, 1.25×)", ms(relayout_lane_ns), "ms", try note(arena, "{d} of {d} blocks copied; both windows' layouts: {d:.2} ms", .{
        back_lane.memo_hits, back_lane.laid_count, ms(relayout_ns + relayout_lane_ns),
    }));
    view.selectLane(0); // The rows below read lane 0's layout.
    // M4 task 2b (ADR-052): `layout.search.findAll` over the shown layout's kept text, as each `/`
    // keystroke runs it. Dense ("e"), a word, exact case (a byte search) and a miss (a full scan).
    const shown = &view.shown().document;
    const matches = try arena.alloc(layout.search.Match, limits.search_matches_max);
    for ([_][]const u8{ "e", "nixpkgs", "NixOS", "zzzq" }) |pattern| {
        const search: Search = .{ .document = shown, .pattern = .init(pattern), .out = matches };
        const search_ns = try median(io, &search);
        const found = try search.run();
        try row(out, try note(arena, "search \"{s}\" (all matches)", .{pattern}), ms(search_ns), "ms", try note(arena, "{d:.2} ns/byte of {d} kept bytes, {d} matches{s}", .{
            perByte(search_ns, shown.counts.chars), shown.counts.chars, found.count, if (search.pattern.ignore_case) ", case folded" else ", exact",
        }));
    }
    // M4 task 3a: `layout.hints.collect` on the densest 4K screen (2160 px at 1×) of the README,
    // as each `f` runs it (estimate: 10–30 µs).
    const targets = try arena.alloc(layout.hints.Target, limits.hint_targets_max);
    var densest: Hints = .{ .document = shown, .doc = &view.shown().doc, .view = .{ .top_64 = 0, .bottom_64 = 2160 * 64 }, .out = targets };
    var densest_count: u32 = 0;
    var top_64: i32 = 0;
    while (top_64 < shown.height_64) : (top_64 += 540 * 64) {
        const candidate: Hints = .{ .document = shown, .doc = densest.doc, .view = .{ .top_64 = top_64, .bottom_64 = top_64 + 2160 * 64 }, .out = targets };
        const count = (try candidate.run()).count;
        if (count > densest_count) {
            densest = candidate;
            densest_count = count;
        }
    }
    const hints_ns = try median(io, &densest);
    try row(out, "hint targets, densest 4K screen (1×)", ms(hints_ns), "ms", try note(arena, "{d} targets, {d:.0} ns each", .{
        densest_count, @as(f64, @floatFromInt(hints_ns)) / @as(f64, @floatFromInt(@max(densest_count, 1))),
    }));
    // M4 task 4a (ADR-055): caret motions, as each key in caret mode runs one (estimate: ≪ 0.1 ms
    // a key). `j` from the first stop to the last line, and `w` through every word.
    for ([_]Caret.Walk{ .lines, .words }) |walk| {
        const caret: Caret = .{ .document = shown, .walk = walk };
        const caret_ns = try median(io, &caret);
        const walked = try caret.run();
        const keys = walked.keys;
        if (!walked.at_end) return error.CaretStuck;
        try row(out, if (walk == .lines) "caret: j through the README (1×)" else "caret: w through the README (1×)", ms(caret_ns), "ms", try note(arena, "{d} keys, {d:.2} µs each", .{
            keys, @as(f64, @floatFromInt(caret_ns)) / 1e3 / @as(f64, @floatFromInt(@max(keys, 1))),
        }));
    }
    // M4 task 4b (ADR-056): `y` over the whole README, as a select-all yank or the primary
    // selection's rebuild after a visual key runs it (estimate: 50–100 µs).
    const yank: Yank = .{ .document = shown, .doc = &view.shown().doc, .out = try arena.alloc(u8, limits.clipboard_bytes_max) };
    const yank_ns = try median(io, &yank);
    const yanked = try yank.run();
    try row(out, "yank: the whole README's text (1×)", ms(yank_ns), "ms", try note(arena, "{d} bytes, {d:.2} ns/byte", .{ yanked, perByte(yank_ns, @intCast(yanked)) }));
    var spaces: Spaces = try .init(arena, &system);
    const spaces_ns = try median(io, &spaces);
    try row(out, "layout, 64 000 hanging spaces in one line", ms(spaces_ns), "ms", "linear since the M1 review (quadratic: 2 s)");
    try out.flush();
}

const Search = struct {
    document: *const layout.Document,
    pattern: layout.search.Pattern,
    out: []layout.search.Match,

    fn run(search: *const Search) !layout.search.Found {
        return layout.search.findAll(search.document, &search.pattern, search.out);
    }
};

const Hints = struct {
    document: *const layout.Document,
    doc: *const md.ir.Doc,
    view: layout.hints.View,
    out: []layout.hints.Target,

    fn run(hints: *const Hints) error{}!layout.hints.Collected {
        return layout.hints.collect(hints.document, hints.doc, hints.view, hints.out);
    }
};

/// Caret keys from the document's first stop to its end: returns how many keys moved it.
const Caret = struct {
    document: *const layout.Document,
    walk: Walk,

    const Walk = enum { lines, words };

    /// Keys, and whether the walk reached the last text (it never sticks on the way).
    fn run(c: *const Caret) error{}!struct { keys: u32, at_end: bool } {
        const caret = layout.caret;
        var pos = caret.documentEdge(c.document, true).?;
        const want_64 = caret.screenX(c.document, pos, &.{});
        var keys: u32 = 0;
        while (true) {
            const next = switch (c.walk) {
                .lines => caret.vertical(c.document, pos, want_64, true, &.{}) orelse break,
                .words => caret.word(c.document, pos, .next, false, 1),
            };
            if (std.meta.eql(next, pos)) break;
            pos = next;
            keys += 1;
        }
        return .{ .keys = keys, .at_end = caret.nextText(c.document, pos.text, true) == null };
    }
};

const Yank = struct {
    document: *const layout.Document,
    doc: *const md.ir.Doc,
    out: []u8,

    /// The bytes `y` copies with every text selected.
    fn run(y: *const Yank) layout.yank.Error!usize {
        const last = y.document.counts.texts - 1;
        const all: layout.selection.Range = .{ .start = .{ .text = 0, .byte = 0 }, .end = .{ .text = last, .byte = @intCast(y.document.textBytes(last).len) } };
        return (try layout.yank.renderedText(y.doc, y.document, all, y.out)).len;
    }
};

/// Pathological input that a collapsing document can't produce (M2's `pre` blocks can): a
/// paragraph of one letter, 64 000 spaces and one letter, at a narrow width. Every space is a
/// cut, and they all hang.
const Spaces = struct {
    system: *TextSystem,
    text: []const u8,
    buffers: text.lines.Buffers,
    spans: [1]text.lines.Span,

    const count = 64_000;

    fn init(arena: std.mem.Allocator, system: *TextSystem) !Spaces {
        const bytes = try arena.alloc(u8, count + 2);
        @memset(bytes, ' ');
        bytes[0] = 'a';
        bytes[bytes.len - 1] = 'b';
        const length: u32 = @intCast(bytes.len);
        return .{
            .system = system,
            .text = bytes,
            .buffers = try .init(arena, length, 2 * length + limits.shape_glyphs_max),
            .spans = .{.{ .end = length, .format = body, .size_64 = 16 * 64 }},
        };
    }

    fn run(stage: *Spaces) !u64 {
        const strut: text.lines.Strut = .init(stage.system.faces.font(fonts.FontSet.primaryId(.body, .regular)), 16 * 64, 24 * 64, .subpixel);
        const paragraph = try text.lines.layout(stage.system.pipeline(), &stage.buffers, stage.text, &stage.spans, 100 * 64, strut, .subpixel);
        return paragraph.lines.len;
    }
};

/// How much of the text the ASCII fast paths cover: bytes, and bytes in paragraphs that are all ASCII.
fn asciiShare(paragraphs: []const []const u8, bytes: usize) struct { ascii_percent: f64, all_ascii_percent: f64 } {
    var ascii: usize = 0;
    var all_ascii: usize = 0;
    for (paragraphs) |paragraph| {
        var count: usize = 0;
        for (paragraph) |byte| count += @intFromBool(byte < 0x80);
        ascii += count;
        if (count == paragraph.len) all_ascii += count;
    }
    const total: f64 = @floatFromInt(bytes);
    return .{ .ascii_percent = 100 * @as(f64, @floatFromInt(ascii)) / total, .all_ascii_percent = 100 * @as(f64, @floatFromInt(all_ascii)) / total };
}

/// A word with the paragraph it was cut from (`shapeWord` takes both).
const WordRef = struct { paragraph: []const u8, word: text.itemize.Word };

fn collectWords(arena: std.mem.Allocator, system: *TextSystem, paragraphs: []const []const u8, scratch: *text.lines.Buffers) ![]WordRef {
    var words: std.ArrayList(WordRef) = .empty;
    for (paragraphs) |paragraph| {
        for (text.itemize.itemize(&system.memo, &system.set, body, paragraph, scratch.graphemes, scratch.words)) |word| {
            try words.append(arena, .{ .paragraph = paragraph, .word = word });
        }
    }
    return words.items;
}

const body: text.itemize.Format = .{ .family = .body, .style = .regular };

const Graphemes = struct {
    paragraphs: []const []const u8,
    out: []u8,
    find: *const fn (text: []const u8, out: []u8) void,

    fn run(stage: Graphemes) !u64 {
        var checksum: u64 = 0;
        for (stage.paragraphs) |paragraph| {
            stage.find(paragraph, stage.out[0..paragraph.len]);
            checksum +%= stage.out[paragraph.len / 2];
        }
        return checksum;
    }
};

const LineBreaks = struct {
    paragraphs: []const []const u8,
    out: []text.unibreak.LineBreak,

    fn run(stage: LineBreaks) !u64 {
        var checksum: u64 = 0;
        for (stage.paragraphs) |paragraph| {
            text.line_breaks.find(paragraph, stage.out[0..paragraph.len]);
            checksum +%= @backingInt(stage.out[paragraph.len / 2]);
        }
        return checksum;
    }
};

const Itemize = struct {
    system: *TextSystem,
    paragraphs: []const []const u8,
    scratch: *text.lines.Buffers,

    fn run(stage: Itemize) !u64 {
        var checksum: u64 = 0;
        for (stage.paragraphs) |paragraph| {
            checksum +%= text.itemize.itemize(&stage.system.memo, &stage.system.set, body, paragraph, stage.scratch.graphemes, stage.scratch.words).len;
        }
        return checksum;
    }
};

const ShapeUncached = struct {
    system: *TextSystem,
    words: []const WordRef,
    out: []text.hb.Glyph,

    fn run(stage: ShapeUncached) !u64 {
        var checksum: u64 = 0;
        for (stage.words) |ref| {
            const word_text = ref.paragraph[ref.word.start..ref.word.end];
            checksum +%= (try stage.system.shaper.shape(stage.system.faces.font(ref.word.face), ref.word.script, word_text, stage.out)).len;
        }
        return checksum;
    }
};

const ShapeCached = struct {
    system: *TextSystem,
    words: []const WordRef,
    out: []text.hb.Glyph,

    fn run(stage: ShapeCached) !u64 {
        var checksum: u64 = 0;
        for (stage.words) |ref| {
            const system = stage.system;
            checksum +%= (try text.itemize.shapeWord(&system.shapes, &system.shaper, &system.faces, ref.paragraph, ref.word, stage.out)).len;
        }
        return checksum;
    }
};

const ColdAdvances = struct {
    layout: *Layout,

    fn run(stage: ColdAdvances) !u64 {
        assert(stage.layout.scale == 1);
        stage.layout.system.advances.clear();
        return stage.layout.run();
    }
};

const Layout = struct {
    system: *TextSystem,
    view: *DocumentView,
    scale: f32,

    fn run(stage: *Layout) !u64 {
        const width_64: i32 = @intFromFloat(@as(f32, content_width_px * 64) * stage.scale);
        try stage.view.shown().document.layout(&stage.view.shown().doc, stage.system.pipeline(), width_64, stage.scale);
        return @intCast(stage.view.shown().document.height_64);
    }
};

/// The back generation (the edited document) laid out reusing the shown one's layout.
const Relayout = struct {
    system: *TextSystem,
    view: *DocumentView,

    fn run(stage: *Relayout) !u64 {
        const shown = &stage.view.shown().document;
        assert(shown.scale == 1);
        const back = stage.view.back();
        try back.document.layoutReusing(&back.doc, stage.system.pipeline(), shown.width_64, 1, shown);
        return @intCast(back.document.height_64);
    }
};

/// `Relayout` in another layout lane (ADR-060), at that lane's width and scale.
const RelayoutLane = struct {
    system: *TextSystem,
    view: *DocumentView,
    lane: app.document_view.Lane,

    fn run(stage: *RelayoutLane) !u64 {
        const shown = stage.view.shownConst().laneDocument(stage.lane);
        const back = stage.view.back();
        try back.laneMut(stage.lane).layoutReusing(&back.doc, stage.system.pipeline(), shown.width_64, shown.scale, shown);
        return @intCast(back.laneDocument(stage.lane).height_64);
    }
};

/// Every leaf block's text as layout assembles it (white space collapsed, breaks as spaces and
/// line feeds), set as body text: the input of the text stages.
fn leafTexts(arena: std.mem.Allocator, view: *const DocumentView, faces: *text.FaceTable) ![]const []const u8 {
    const doc = &view.shownConst().doc;
    const inline_text = layout.inline_text;
    var longest: u32 = 1;
    var count: usize = 0;
    for (0..doc.blocks.len) |index| {
        const block = doc.blocks.get(index);
        if (block.run_len == 0) continue;
        longest = @max(longest, inline_text.bytesMax(doc, block));
        count += 1;
    }
    const scratch: inline_text.Scratch = .{
        .text = try arena.alloc(u8, longest),
        .spans = try arena.alloc(text.lines.Span, longest),
        .infos = try arena.alloc(inline_text.Info, longest),
        .math_errors = try arena.alloc(inline_text.MathErrorRange, 1),
    };
    const fonts_in: inline_text.Fonts = .{ .faces = faces, .positioning = .whole_pixel };
    const style: inline_text.Style = .{ .font_css_px = 16, .line_height = 1.5, .family = .body, .paint = .fg_default };
    var texts: std.ArrayList([]const u8) = try .initCapacity(arena, count);
    for (0..doc.blocks.len) |index| {
        const block = doc.blocks.get(index);
        if (block.run_len == 0) continue;
        const assembled = inline_text.assemble(doc, block, @intCast(index), style, layout.Units.init(1), fonts_in, scratch, 0);
        if (assembled.text.len == 0) continue;
        texts.appendAssumeCapacity(try arena.dupe(u8, assembled.text));
    }
    return texts.items;
}

/// The median of `passes` runs of `stage.run()`, in ns.
fn median(io: std.Io, stage: anytype) !u64 {
    var samples: [passes]u64 = undefined;
    for (&samples) |*sample| sample.* = try once(io, stage);
    std.mem.sortUnstable(u64, &samples, {}, std.sort.asc(u64));
    return samples[passes / 2];
}

fn once(io: std.Io, stage: anytype) !u64 {
    const start_ns = core.trace.nowNs(io);
    std.mem.doNotOptimizeAway(try stage.run());
    return core.trace.nowNs(io) - start_ns;
}

fn row(out: *std.Io.Writer, name: []const u8, value: f64, unit: []const u8, extra: []const u8) !void {
    try out.print("  {s:<44} {d:>9.2} {s:<9} {s}\n", .{ name, value, unit, extra });
}

fn note(arena: std.mem.Allocator, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(arena, format, args);
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn perByte(ns: u64, bytes: usize) f64 {
    return perUnit(ns, bytes);
}

fn perUnit(ns: u64, units: usize) f64 {
    assert(units > 0);
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(units));
}

fn mbPerS(bytes: usize, ns: u64) f64 {
    assert(ns > 0);
    return @as(f64, @floatFromInt(bytes)) * 1e3 / @as(f64, @floatFromInt(ns));
}
