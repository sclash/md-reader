//! `zig build bench`, parse section: cmark-gfm (DESIGN §4.2) timed over the whole document,
//! plus adversarial probes that measure the arena's expansion (arena bytes per source byte).
//! The probes inform `limits.parse_arena_bytes`: an exhausted arena is a clean error (the
//! longjmp fault model in src/md/cmark.zig), so the limit sizes what parses, not a proof of
//! worst-case coverage. No budgets: the rows track the estimates in the module headers.
//! Dev-only, never shipped.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const md = @import("md");

const cmark = md.cmark;
const assert = std.debug.assert;

/// Odd, so the median is one pass.
const passes = 21;

pub fn run(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, source: []const u8) !void {
    var parse_arena = try core.BoundedArena.init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    cmark.registerExtensions();

    const Parse = struct {
        io: std.Io,
        arena: *core.BoundedArena,
        source: []const u8,

        fn stage_run(stage: @This()) !u64 {
            const tree = try cmark.parse(stage.io, stage.arena, stage.source);
            var iter = try tree.iterator();
            defer iter.deinit();
            var nodes: u64 = 0;
            while (iter.next()) |step| {
                if (step.event == .enter) nodes += 1;
            }
            return nodes;
        }
    };
    var stage: Parse = .{ .io = io, .arena = &parse_arena, .source = source };
    // The first pass commits pages; the median over warm passes measures the parser.
    _ = try stage.stage_run();
    parse_arena.reset(std.math.maxInt(usize));
    var samples: [passes]u64 = undefined;
    var used_bytes: usize = 0;
    for (&samples) |*sample| {
        const start_ns = core.trace.nowNs(io);
        std.mem.doNotOptimizeAway(try stage.stage_run());
        sample.* = core.trace.nowNs(io) - start_ns;
        used_bytes = parse_arena.usedBytes();
        parse_arena.reset(std.math.maxInt(usize));
    }
    std.mem.sortUnstable(u64, &samples, {}, std.sort.asc(u64));
    const median_ns = samples[passes / 2];
    try out.print("parse (cmark-gfm {s}): median of {d} passes\n", .{ cmark.version_string, passes });
    try row(out, "parse + walk, warm", ms(median_ns), "ms", try note(arena, "{d:.1} MB/s, arena {d:.2} MiB ({d:.1}x source)", .{
        mbPerS(source.len, median_ns),
        @as(f64, @floatFromInt(used_bytes)) / (1024 * 1024),
        @as(f64, @floatFromInt(used_bytes)) / @as(f64, @floatFromInt(source.len)),
    }));

    // Full parse → SoA IR bridge (what layout will consume).
    var ir_arena = try core.BoundedArena.init(limits.ir_arena_bytes);
    defer ir_arena.deinit();
    var strings = try core.BoundedArena.init(limits.ir_strings_bytes);
    defer strings.deinit();
    const Bridge = struct {
        io: std.Io,
        pa: *core.BoundedArena,
        ia: *core.BoundedArena,
        sa: *core.BoundedArena,
        source: []const u8,
        blocks: usize = 0,
        runs: usize = 0,

        fn stage_run(s: *@This()) !u64 {
            s.pa.reset(std.math.maxInt(usize));
            const tree = try cmark.parse(s.io, s.pa, s.source);
            var doc = try md.bridge.build(s.ia, s.sa, s.source, tree);
            s.blocks = doc.blocks.len;
            s.runs = doc.runs.len;
            const n = doc.blocks.len + doc.runs.len;
            doc.deinit();
            s.ia.reset(std.math.maxInt(usize));
            s.sa.reset(std.math.maxInt(usize));
            return n;
        }
    };
    var bstage: Bridge = .{ .io = io, .pa = &parse_arena, .ia = &ir_arena, .sa = &strings, .source = source };
    _ = try bstage.stage_run();
    var bsamples: [passes]u64 = undefined;
    for (&bsamples) |*sample| {
        const start_ns = core.trace.nowNs(io);
        std.mem.doNotOptimizeAway(try bstage.stage_run());
        sample.* = core.trace.nowNs(io) - start_ns;
    }
    std.mem.sortUnstable(u64, &bsamples, {}, std.sort.asc(u64));
    try row(out, "parse + bridge → IR, warm", ms(bsamples[passes / 2]), "ms", try note(arena, "{d} blocks, {d} runs, {d:.1} MB/s", .{
        bstage.blocks, bstage.runs, mbPerS(source.len, bsamples[passes / 2]),
    }));

    try reparseRow(io, arena, out, source, &parse_arena);

    // Worst-case expansion probes: ~1 MiB each, one cold parse apiece. The largest factor
    // times doc_bytes_max, with margin, is what parse_arena_bytes must reserve.
    try out.print("parse expansion probes (arena bytes per source byte, cold):\n", .{});
    const probe_bytes = 1 << 20;
    var worst: f64 = 0;
    inline for (probes) |probe| {
        const text = try probe.generate(arena, probe_bytes);
        parse_arena.reset(0);
        const tree = try cmark.parse(io, &parse_arena, text);
        var iter = try tree.iterator();
        defer iter.deinit();
        var nodes: u64 = 0;
        while (iter.next()) |step| {
            if (step.event == .enter) nodes += 1;
        }
        const factor = @as(f64, @floatFromInt(parse_arena.usedBytes())) / @as(f64, @floatFromInt(text.len));
        worst = @max(worst, factor);
        try row(out, probe.name, factor, "x source", try note(arena, "{d} nodes, {d:.2} MiB arena", .{
            nodes, @as(f64, @floatFromInt(parse_arena.usedBytes())) / (1024 * 1024),
        }));
    }
    try out.print("worst probe expansion: {d:.1}x; the {d} MiB arena refuses that density past {d:.1} MiB of source (clean error, ADR-023)\n", .{
        worst,
        limits.parse_arena_bytes / (1024 * 1024),
        @as(f64, @floatFromInt(limits.parse_arena_bytes)) / worst / (1024 * 1024),
    });
    try out.flush();
}

const Probe = struct {
    name: []const u8,
    generate: *const fn (arena: std.mem.Allocator, target_bytes: usize) anyerror![]const u8,
};

/// Repeats `unit` until `target_bytes` is reached (a whole number of units).
fn repeat(arena: std.mem.Allocator, target_bytes: usize, unit: []const u8) ![]const u8 {
    const count = target_bytes / unit.len;
    const text = try arena.alloc(u8, count * unit.len);
    for (0..count) |i| @memcpy(text[i * unit.len ..][0..unit.len], unit);
    return text;
}

fn genParagraphs(arena: std.mem.Allocator, n: usize) ![]const u8 {
    return repeat(arena, n, "a\n\n");
}
fn genTightList(arena: std.mem.Allocator, n: usize) ![]const u8 {
    return repeat(arena, n, "- a\n");
}
fn genEmphasis(arena: std.mem.Allocator, n: usize) ![]const u8 {
    return repeat(arena, n, "*a* ");
}
fn genStrong(arena: std.mem.Allocator, n: usize) ![]const u8 {
    return repeat(arena, n, "**a** ");
}
fn genLinks(arena: std.mem.Allocator, n: usize) ![]const u8 {
    return repeat(arena, n, "[a](b) ");
}
fn genTaskList(arena: std.mem.Allocator, n: usize) ![]const u8 {
    return repeat(arena, n, "- [ ] a\n");
}
fn genTable(arena: std.mem.Allocator, n: usize) ![]const u8 {
    const rows = (n - 16) / 8;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "|a|b|\n|-|-|\n");
    for (0..rows) |_| try text.appendSlice(arena, "|1|2|\n");
    return text.items;
}
fn genLongParagraph(arena: std.mem.Allocator, n: usize) ![]const u8 {
    return repeat(arena, n, "word ");
}
fn genFencedCode(arena: std.mem.Allocator, n: usize) ![]const u8 {
    const lines = (n - 8) / 5;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "```\n");
    for (0..lines) |_| try text.appendSlice(arena, "line\n");
    try text.appendSlice(arena, "```\n");
    return text.items;
}
/// 1 000 nested blockquotes around one letter: the deepest nesting per byte.
fn genNestedQuotes(arena: std.mem.Allocator, n: usize) ![]const u8 {
    _ = n;
    const depth = 1000;
    const text = try arena.alloc(u8, depth * 2 + 2);
    for (0..depth) |i| {
        text[i * 2] = '>';
        text[i * 2 + 1] = ' ';
    }
    text[depth * 2] = 'x';
    text[depth * 2 + 1] = '\n';
    return text;
}

const probes = [_]Probe{
    .{ .name = "paragraphs 'a\\n\\n'", .generate = genParagraphs },
    .{ .name = "tight list '- a\\n'", .generate = genTightList },
    .{ .name = "emphasis '*a* '", .generate = genEmphasis },
    .{ .name = "strong '**a** '", .generate = genStrong },
    .{ .name = "links '[a](b) '", .generate = genLinks },
    .{ .name = "task list '- [ ] a\\n'", .generate = genTaskList },
    .{ .name = "table rows", .generate = genTable },
    .{ .name = "one long paragraph", .generate = genLongParagraph },
    .{ .name = "fenced code block", .generate = genFencedCode },
    .{ .name = "1 000 nested blockquotes", .generate = genNestedQuotes },
};

/// Incremental reparse (ADR-044), warm: the live bench's edit (one character typed at the end of
/// a paragraph mid-document, the README repeated past 200 KB) against a full parse of the same.
fn reparseRow(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, readme: []const u8, parse_arena: *core.BoundedArena) !void {
    var big: std.ArrayList(u8) = .empty;
    while (big.items.len < 200_000) {
        try big.appendSlice(arena, readme);
        try big.appendSlice(arena, "\n\n");
    }
    const old_text = big.items[0 .. std.mem.indexOfPos(u8, big.items, 200_000, "\n\n") orelse big.items.len];
    var at = old_text.len / 2;
    const end = while (std.mem.indexOfPos(u8, old_text, at, "\n\n")) |gap| : (at = gap + 2) {
        if (gap + 2 < old_text.len and std.ascii.isAlphabetic(old_text[gap + 2])) break std.mem.indexOfPos(u8, old_text, gap + 2, "\n\n").?;
    } else return error.NoParagraph;
    const new_text = try std.mem.concat(arena, u8, &.{ old_text[0..end], "x", old_text[end..] });

    var arenas: [4]core.BoundedArena = undefined;
    for (&arenas, 0..) |*a, i| a.* = try .init(if (i % 2 == 0) limits.ir_arena_bytes else limits.ir_strings_bytes);
    defer for (&arenas) |*a| a.deinit();
    parse_arena.reset(std.math.maxInt(usize));
    var old = try md.bridge.build(&arenas[0], &arenas[1], old_text, try cmark.parse(io, parse_arena, old_text));
    defer old.deinit();
    var samples: [passes]u64 = undefined;
    var finish_samples: [passes]u64 = undefined;
    var spliced: bool = false;
    for (0..passes + 1) |i| {
        parse_arena.reset(std.math.maxInt(usize));
        arenas[2].reset(std.math.maxInt(usize));
        arenas[3].reset(std.math.maxInt(usize));
        const start_ns = core.trace.nowNs(io);
        const outcome = try md.incremental.reparse(io, parse_arena, &arenas[2], &arenas[3], &old, new_text);
        const done_ns = core.trace.nowNs(io);
        spliced = outcome == .spliced;
        if (outcome == .spliced) {
            var doc = outcome.spliced;
            // `finish` again on the spliced IR: what keying every block and the passes would cost.
            const finish_ns = core.trace.nowNs(io);
            try md.bridge.finish(&doc);
            if (i > 0) finish_samples[i - 1] = core.trace.nowNs(io) - finish_ns;
            doc.deinit();
        }
        if (i > 0) samples[i - 1] = done_ns - start_ns; // the first pass commits pages
    }
    std.mem.sortUnstable(u64, &samples, {}, std.sort.asc(u64));
    std.mem.sortUnstable(u64, &finish_samples, {}, std.sort.asc(u64));
    try row(out, "reparse, one char typed, 200 KB (window)", ms(samples[passes / 2]), "ms", try note(arena, "{s}; a whole-document finish would add {d:.2} ms", .{
        if (spliced) "spliced" else "FULL PARSE", ms(finish_samples[passes / 2]),
    }));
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

fn mbPerS(bytes: usize, ns: u64) f64 {
    assert(ns > 0);
    return @as(f64, @floatFromInt(bytes)) * 1e3 / @as(f64, @floatFromInt(ns));
}