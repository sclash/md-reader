//! The `highlights.scm` pass (DESIGN §11, M6 task 2): parse a code block with its grammar, run the
//! grammar's query, map captures to prettylights classes, and write non-overlapping spans into
//! `ir.Doc.highlights`.
//!
//! One `Highlighter` owns the resident tree-sitter state (parser, cursor, compiled queries) and a
//! scratch arena the tree and match lists live in; the scratch is reset after every block, the
//! resident state lasts for the process. `fill` is called by the parse path, which already runs on
//! workers; a mutex serializes it so the one parser/cursor (and the process-global allocator's
//! thread-local arena) see one block at a time. Task 3 adds per-worker state and the
//! (lang, content hash) cache.
//!
//! Fault model: a missing grammar is silent (DESIGN §11: plain monospace); a query that does not
//! compile, a block past `limits.highlight_block_bytes_max`, or an exhausted arena logs once and
//! leaves that block plain. Highlighting never fails the document: it is colour, not content.
const std = @import("std");
const c = @import("c_ts");
const core = @import("core");
const limits = @import("limits");
const md = @import("md");
const allocator = @import("allocator.zig");
const aliases = @import("aliases.zig");
const captures_mod = @import("captures.zig");
const grammar = @import("grammar.zig");

const ir = md.ir;
const log = std.log.scoped(.highlight);
const SyntaxClass = ir.SyntaxClass;
const BoundedArena = core.BoundedArena;

/// Priorities and orders are i16/u32 so the overlay of a diff line (max) wins over any query
/// `#set! priority`.
const priority_max: i16 = std.math.maxInt(i16);

pub const Highlighter = struct {
    io: std.Io,
    grammars: grammar.GrammarSet,
    /// Queries: never reset, so cached `TSQuery` pointers stay valid.
    resident: BoundedArena,
    /// One block's parser, tree, query cursor and match lists: reset after each block.
    scratch: BoundedArena,
    entries: [limits.highlight_queries_max]Entry = undefined,
    len: u32 = 0,
    mutex: std.Io.Mutex = .init,
    /// The limits below were hit at least once; logged once, not on every block.
    warned_truncated: bool = false,
    warned_arena: bool = false,
    warned_full: bool = false,
    warned_block: bool = false,

    const Failure = enum { missing_query, invalid_query, too_many_captures };

    const Query = struct {
        query: *c.TSQuery,
        /// `@intFromEnum(class) + 1` per capture id; 0: the capture colours nothing.
        capture_class: [limits.highlight_captures_max]u8,
        capture_count: u32,
        /// `#set! priority N` per pattern; extra patterns keep 0.
        priorities: [limits.highlight_patterns_max]i16,
        pattern_count: u32,
    };

    const Entry = struct {
        grammar: *const grammar.Grammar,
        state: union(enum) { query: Query, failed: Failure },
    };

    pub const InitError = BoundedArena.InitError || error{ArenaCapacity};

    /// `search` is built from the environment before any worker exists (DESIGN §11's order).
    pub fn init(io: std.Io, search: grammar.Search) InitError!Highlighter {
        allocator.install(); // Idempotent; no tree-sitter call may precede it.
        var resident = try BoundedArena.init(limits.highlight_resident_bytes);
        errdefer resident.deinit();
        var scratch = try BoundedArena.init(limits.highlight_scratch_bytes);
        errdefer scratch.deinit();
        const highlighter: Highlighter = .{
            .io = io,
            .grammars = grammar.GrammarSet.init(io, search),
            .resident = resident,
            .scratch = scratch,
        };
        return highlighter;
    }

    pub fn deinit(highlighter: *Highlighter) void {
        // tree-sitter's frees are no-ops in the arena, but delete the C objects before it goes.
        allocator.enter(&highlighter.resident);
        defer allocator.leave();
        for (highlighter.entries[0..highlighter.len]) |*entry| switch (entry.state) {
            .query => |*query| c.ts_query_delete(query.query),
            .failed => {},
        };
        highlighter.resident.deinit();
        highlighter.scratch.deinit();
        highlighter.* = undefined;
    }

    /// Adds the classes of every fenced code block in `doc` to `doc.highlights`. Runs on the parse
    /// path; blocks of a language without a grammar stay plain (the documented fallback).
    pub fn fill(highlighter: *Highlighter, doc: *ir.Doc) void {
        highlighter.mutex.lockUncancelable(highlighter.io);
        defer highlighter.mutex.unlock(highlighter.io);
        for (0..doc.blocks.len) |index| {
            const block = doc.blocks.get(index);
            if (block.kind != .code or block.attr == ir.none) continue;
            const attr = doc.codes.get(block.attr);
            const lang = doc.str(attr.lang_start, attr.lang_len);
            if (lang.len == 0) continue;
            const mark = doc.highlights.len;
            highlighter.highlightBlock(doc, @intCast(index), lang) catch |err| switch (err) {
                error.ArenaCapacity => {
                    doc.highlights.shrinkRetainingCapacity(mark);
                    if (!highlighter.warned_arena) {
                        highlighter.warned_arena = true;
                        log.warn("a code block's highlight arena is full; later blocks may stay plain", .{});
                    }
                },
                error.QueryFailed, error.ParseFailed => doc.highlights.shrinkRetainingCapacity(mark),
            };
        }
    }

    const BlockError = error{ ArenaCapacity, QueryFailed, ParseFailed };

    fn highlightBlock(highlighter: *Highlighter, doc: *ir.Doc, block_index: u32, lang: []const u8) BlockError!void {
        const block = doc.blocks.get(block_index);
        if (block.run_len != 1) return; // A code block's literal is one run (no inline markup).
        const run = doc.runs.get(block.run_start);
        if (run.text_len == 0) return;
        if (run.text_len > limits.highlight_block_bytes_max) {
            if (!highlighter.warned_block) {
                highlighter.warned_block = true;
                log.warn("a code block is larger than {d} bytes; it stays plain", .{limits.highlight_block_bytes_max});
            }
            return;
        }
        const text = doc.str(run.text_start, run.text_len);

        const found = highlighter.grammars.get(lang) orelse return; // Missing: plain monospace.
        var lower: [limits.grammar_name_bytes_max]u8 = undefined;
        const canonical = aliases.canonical(lang, &lower) orelse return;
        const query = highlighter.queryFor(found, canonical) orelse return;

        defer highlighter.scratch.reset(@min(highlighter.scratch.usedBytes(), limits.highlight_scratch_retain_bytes));
        allocator.enter(&highlighter.scratch);
        defer allocator.leave();
        var scope: allocator.JmpScope = .{};
        scope.arm();
        defer scope.end();
        if (allocator.setjmp(&scope.env) != 0) return error.ArenaCapacity;

        // A parser per block: its stacks are allocated from the scratch arena and die with it (a
        // parser kept across blocks would point into reset pages). The unit cost is small beside
        // the parse itself, and task 3's (lang, hash) cache skips most calls.
        const parser = c.ts_parser_new() orelse return error.ArenaCapacity;
        defer c.ts_parser_delete(parser);
        _ = c.ts_parser_set_language(parser, found.language);
        const tree = c.ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)) orelse return error.ParseFailed;
        defer c.ts_tree_delete(tree);
        // A cursor per block: it holds stack nodes in the scratch arena, which is reset below, so
        // it must not outlive the block (tree-sitter asserts on a retained node otherwise).
        const cursor = c.ts_query_cursor_new() orelse return error.ArenaCapacity;
        c.ts_query_cursor_set_match_limit(cursor, 4096);
        defer c.ts_query_cursor_delete(cursor);
        c.ts_query_cursor_exec(cursor, query.query, c.ts_tree_root_node(tree));
        try highlighter.collect(doc, block_index, text, query, cursor, canonical);
    }

    /// The compiled query for `grammar`, loaded on first use and cached (a failure too).
    fn queryFor(highlighter: *Highlighter, found: *const grammar.Grammar, canonical: []const u8) ?*Query {
        for (highlighter.entries[0..highlighter.len]) |*entry| {
            if (entry.grammar != found) continue;
            return switch (entry.state) {
                .query => |*query| query,
                .failed => null,
            };
        }
        if (highlighter.len == limits.highlight_queries_max) {
            if (!highlighter.warned_full) {
                highlighter.warned_full = true;
                log.warn("the highlight query table is full ({d})", .{limits.highlight_queries_max});
            }
            return null;
        }
        const entry = &highlighter.entries[highlighter.len];
        highlighter.len += 1;
        entry.* = .{ .grammar = found, .state = .{ .failed = .missing_query } };
        const loaded = highlighter.loadQuery(found, canonical) catch |err| {
            entry.state = .{ .failed = switch (err) {
                error.missing_query => .missing_query,
                error.invalid_query => .invalid_query,
                error.too_many_captures => .too_many_captures,
            } };
            if (err == error.invalid_query) log.warn("grammar {s}: highlights.scm does not compile", .{canonical});
            return null;
        };
        entry.state = .{ .query = loaded };
        return switch (entry.state) {
            .query => |*query| query,
            .failed => null,
        };
    }

    const QueryError = error{ missing_query, invalid_query, too_many_captures };

    fn loadQuery(highlighter: *Highlighter, found: *const grammar.Grammar, canonical: []const u8) QueryError!Query {
        var path_buffer: [limits.grammar_path_bytes_max]u8 = undefined;
        const path = found.queryPath(canonical, &path_buffer) orelse return error.missing_query;
        // The query text lives in the resident arena: it is read once per language, and leaving it
        // there keeps `ts_query_new`'s source stable (a few KB per grammar).
        const source = std.Io.Dir.cwd().readFileAlloc(highlighter.io, path, highlighter.resident.allocator(), .limited(limits.highlight_query_bytes_max)) catch return error.missing_query;

        allocator.enter(&highlighter.resident);
        defer allocator.leave();
        var scope: allocator.JmpScope = .{};
        scope.arm();
        defer scope.end();
        if (allocator.setjmp(&scope.env) != 0) return error.missing_query;
        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = undefined;
        const query = c.ts_query_new(found.language, source.ptr, @intCast(source.len), &error_offset, &error_type) orelse {
            log.warn("{s}: query error {d} at byte {d}", .{ path, error_type, error_offset });
            return error.invalid_query;
        };
        const capture_count = c.ts_query_capture_count(query);
        if (capture_count > limits.highlight_captures_max) {
            log.warn("{s}: {d} captures, the limit is {d}", .{ path, capture_count, limits.highlight_captures_max });
            return error.too_many_captures;
        }
        var loaded: Query = .{
            .query = query,
            .capture_class = undefined,
            .capture_count = capture_count,
            .priorities = undefined,
            .pattern_count = c.ts_query_pattern_count(query),
        };
        @memset(&loaded.capture_class, 0);
        var capture_id: u32 = 0;
        while (capture_id < capture_count) : (capture_id += 1) {
            var name_len: u32 = 0;
            const name_ptr = c.ts_query_capture_name_for_id(query, capture_id, &name_len);
            const name = name_ptr[0..name_len];
            if (captures_mod.classOf(name)) |class| loaded.capture_class[capture_id] = @backingInt(class) + 1;
        }
        // `#set! priority N` per pattern; the rest of each predicate is evaluated per match.
        @memset(&loaded.priorities, 0);
        const kept_patterns = @min(loaded.pattern_count, limits.highlight_patterns_max);
        var pattern: u32 = 0;
        while (pattern < kept_patterns) : (pattern += 1) {
            var step_count: u32 = 0;
            const steps = c.ts_query_predicates_for_pattern(query, pattern, &step_count);
            var step: u32 = 0;
            while (step < step_count) {
                if (steps[step].type != c.TSQueryPredicateStepTypeString) {
                    step += 1;
                    continue;
                }
                const predicate = stringValue(query, steps[step].value_id);
                var end = step + 1;
                while (end < step_count and steps[end].type != c.TSQueryPredicateStepTypeDone) end += 1;
                if (std.mem.eql(u8, predicate, "set!") and end >= step + 3 and
                    steps[step + 1].type == c.TSQueryPredicateStepTypeString and
                    steps[step + 2].type == c.TSQueryPredicateStepTypeString and
                    std.mem.eql(u8, stringValue(query, steps[step + 1].value_id), "priority"))
                {
                    loaded.priorities[pattern] = std.fmt.parseInt(i16, stringValue(query, steps[step + 2].value_id), 10) catch 0;
                }
                step = end + 1;
            }
        }
        return loaded;
    }

    const Capture = struct {
        start: u32,
        end: u32,
        /// `@intFromEnum(class) + 1`; 0 colours nothing (still an event, so it can shadow nothing).
        class: u8,
        priority: i16,
        order: u32,
    };

    /// A boundary of the sweep: at `pos`, `capture` starts or stops colouring.
    const Event = struct {
        pos: u32,
        capture: u32,
        start: bool,
    };

    /// The active colours at one boundary; more nesting than this and the innermost captures are
    /// dropped (the outer ones keep the colour). No real code block nests 64 deep.
    const active_max = 64;

    /// Runs the cursor and folds captures, predicates and (for diff) line classes into one
    /// non-overlapping span per run of equal class.
    fn collect(highlighter: *Highlighter, doc: *ir.Doc, block_index: u32, text: []const u8, query: *const Query, cursor: *c.TSQueryCursor, canonical: []const u8) BlockError!void {
        const gpa = highlighter.scratch.allocator();
        const captures = gpa.alloc(Capture, limits.highlight_captures_per_block_max) catch return error.ArenaCapacity;
        const events = gpa.alloc(Event, 2 * limits.highlight_captures_per_block_max) catch return error.ArenaCapacity;
        var capture_count: u32 = 0;
        var order: u32 = 0;
        var truncated = false;

        // Diff lines first: their class covers the whole line and outranks every query capture, so
        // `+`/`-` content and the marker share one background (GitHub's `pl-mi1`/`pl-md`).
        if (std.mem.eql(u8, canonical, "diff")) {
            var line_start: usize = 0;
            while (line_start < text.len) {
                const newline = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
                var line_end = newline;
                if (line_end > line_start and text[line_end - 1] == '\r') line_end -= 1;
                if (diffLineClass(text[line_start..line_end])) |class| {
                    if (capture_count == limits.highlight_captures_per_block_max) {
                        truncated = true;
                        break;
                    }
                    captures[capture_count] = .{
                        .start = @intCast(line_start),
                        .end = @intCast(line_end),
                        .class = @backingInt(class) + 1,
                        .priority = priority_max,
                        .order = order,
                    };
                    capture_count += 1;
                    order += 1;
                }
                if (newline == text.len) break;
                line_start = newline + 1;
            }
        }

        var match: c.TSQueryMatch = undefined;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            if (!matchPasses(query.query, match, text)) continue;
            const priority = if (match.pattern_index < limits.highlight_patterns_max) query.priorities[match.pattern_index] else 0;
            for (match.captures[0..match.capture_count]) |capture| {
                if (capture.index >= query.capture_count) continue;
                const class = query.capture_class[capture.index];
                if (class == 0) continue;
                const start = c.ts_node_start_byte(capture.node);
                const end = c.ts_node_end_byte(capture.node);
                if (end <= start or start >= text.len) continue;
                if (capture_count == limits.highlight_captures_per_block_max) {
                    truncated = true;
                    break;
                }
                captures[capture_count] = .{
                    .start = start,
                    .end = @min(end, @as(u32, @intCast(text.len))),
                    .class = class,
                    .priority = priority,
                    .order = order,
                };
                capture_count += 1;
                order += 1;
            }
            if (truncated) break;
        }
        if (truncated and !highlighter.warned_truncated) {
            highlighter.warned_truncated = true;
            log.warn("a code block has more than {d} highlights; the rest are dropped", .{limits.highlight_captures_per_block_max});
        }
        try sweep(doc, block_index, @intCast(text.len), captures[0..capture_count], events);
    }

    /// Paints the captures onto the block's byte range: a boundary sweep keeps the innermost
    /// (highest priority, then latest) capture, and writes one span per run of equal class.
    fn sweep(doc: *ir.Doc, block_index: u32, text_len: u32, captures: []const Capture, events: []Event) BlockError!void {
        var event_count: u32 = 0;
        for (captures, 0..) |capture, index| {
            events[event_count] = .{ .pos = capture.start, .capture = @intCast(index), .start = true };
            event_count += 1;
            events[event_count] = .{ .pos = capture.end, .capture = @intCast(index), .start = false };
            event_count += 1;
        }
        std.mem.sort(Event, events[0..event_count], {}, eventBefore);

        var active: [active_max]u32 = undefined;
        var active_len: u32 = 0;
        var position: u32 = 0;
        var event: u32 = 0;
        while (event < event_count) {
            const pos = events[event].pos;
            if (pos > position) try emit(doc, block_index, captures, active[0..active_len], position, pos);
            while (event < event_count and events[event].pos == pos) : (event += 1) {
                const capture_index = events[event].capture;
                if (events[event].start) {
                    if (active_len < active_max) {
                        active[active_len] = capture_index;
                        active_len += 1;
                    }
                } else {
                    var i: u32 = 0;
                    while (i < active_len) : (i += 1) if (active[i] == capture_index) break;
                    if (i < active_len) {
                        active[i] = active[active_len - 1];
                        active_len -= 1;
                    }
                }
            }
            position = pos;
        }
        if (position < text_len) try emit(doc, block_index, captures, active[0..active_len], position, text_len);
    }

    fn emit(doc: *ir.Doc, block_index: u32, captures: []const Capture, active: []const u32, start: u32, end: u32) BlockError!void {
        const best = top(captures, active) orelse return;
        const class: SyntaxClass = @fromBackingInt(@intCast(best.class - 1));
        if (doc.highlights.len > 0) {
            const last = doc.highlights.len - 1;
            if (doc.highlights.items(.block)[last] == block_index and
                doc.highlights.items(.class)[last] == class and
                doc.highlights.items(.end)[last] == start)
            {
                doc.highlights.items(.end)[last] = end;
                return;
            }
        }
        doc.highlights.append(doc.ir_arena.allocator(), .{ .block = block_index, .start = start, .end = end, .class = class }) catch return error.ArenaCapacity;
    }

    /// The capture that paints over the others: highest priority, then the latest in query order.
    fn top(captures: []const Capture, active: []const u32) ?Capture {
        var best: ?Capture = null;
        for (active) |index| {
            const candidate = captures[index];
            if (candidate.end <= candidate.start) continue;
            const current = best orelse {
                best = candidate;
                continue;
            };
            if (candidate.priority > current.priority or (candidate.priority == current.priority and candidate.order > current.order)) best = candidate;
        }
        return best;
    }

    /// GitHub's diff lines (Rouge's `Generic.Heading`/`Subheading` map to `pl-mdr`; `Inserted` and
    /// `Deleted` to `pl-mi1`/`pl-md`). Context lines and everything else keep the query's colours.
    fn diffLineClass(line: []const u8) ?SyntaxClass {
        if (std.mem.startsWith(u8, line, "@@") or
            std.mem.startsWith(u8, line, "diff --git ") or
            std.mem.startsWith(u8, line, "index ") or
            std.mem.startsWith(u8, line, "--- ") or
            std.mem.startsWith(u8, line, "+++ "))
        {
            return .meta_diff_range;
        }
        if (line.len == 0) return null;
        return switch (line[0]) {
            '+' => .markup_inserted,
            '-' => .markup_deleted,
            '!' => .markup_changed,
            else => null,
        };
    }
};

fn eventBefore(_: void, a: Highlighter.Event, b: Highlighter.Event) bool {
    if (a.pos != b.pos) return a.pos < b.pos;
    return !a.start and b.start; // Ends first: a start and an end at one byte leave no span.
}

fn stringValue(query: *const c.TSQuery, id: u32) []const u8 {
    var len: u32 = 0;
    const bytes = c.ts_query_string_value_for_id(query, id, &len);
    return bytes[0..len];
}

/// Evaluates the v1 predicates `#eq?` and `#any-of?` on `match` (DESIGN §11). Every other
/// predicate passes: `#match?`/`#lua-match?` need a regex subset that does not exist yet (noted in
/// §11), `#set!` is read when the query is loaded, and `#is?`/`#contains?` are properties we have no
/// analogue for.
fn matchPasses(query: *const c.TSQuery, match: c.TSQueryMatch, text: []const u8) bool {
    var step_count: u32 = 0;
    const steps = c.ts_query_predicates_for_pattern(query, match.pattern_index, &step_count);
    var step: u32 = 0;
    while (step < step_count) {
        if (steps[step].type != c.TSQueryPredicateStepTypeString) {
            step += 1;
            continue;
        }
        const predicate = stringValue(query, steps[step].value_id);
        var end = step + 1;
        while (end < step_count and steps[end].type != c.TSQueryPredicateStepTypeDone) end += 1;
        const is_eq = std.mem.eql(u8, predicate, "eq?");
        const is_any = std.mem.eql(u8, predicate, "any-of?");
        if ((is_eq or is_any) and step + 2 <= end) {
            if (!eqPredicate(query, match, steps[step + 1 .. end], text)) return false;
        }
        step = end + 1;
    }
    return true;
}

fn eqPredicate(query: *const c.TSQuery, match: c.TSQueryMatch, steps: []const c.TSQueryPredicateStep, text: []const u8) bool {
    if (steps.len == 0 or steps[0].type != c.TSQueryPredicateStepTypeCapture) return true;
    const wanted = steps[0].value_id;
    for (match.captures[0..match.capture_count]) |capture| {
        if (capture.index != wanted) continue;
        const node_text = nodeText(text, capture.node);
        for (steps[1..]) |step| {
            if (step.type != c.TSQueryPredicateStepTypeString) continue;
            if (std.mem.eql(u8, node_text, stringValue(query, step.value_id))) return true;
        }
        return false;
    }
    return true; // The capture is optional and did not match: the predicate doesn't apply.
}

fn nodeText(text: []const u8, node: c.TSNode) []const u8 {
    const start = @min(c.ts_node_start_byte(node), @as(u32, @intCast(text.len)));
    const end = @min(c.ts_node_end_byte(node), @as(u32, @intCast(text.len)));
    if (end <= start) return &.{};
    return text[start..end];
}

const testing = std.testing;

test "highlight: diff lines take GitHub's line classes" {
    try testing.expectEqual(SyntaxClass.meta_diff_range, Highlighter.diffLineClass("@@ -1,3 +1,3 @@").?);
    try testing.expectEqual(SyntaxClass.meta_diff_range, Highlighter.diffLineClass("diff --git a/x b/x").?);
    try testing.expectEqual(SyntaxClass.meta_diff_range, Highlighter.diffLineClass("index 123..456 100644").?);
    try testing.expectEqual(SyntaxClass.meta_diff_range, Highlighter.diffLineClass("--- a/x").?);
    try testing.expectEqual(SyntaxClass.meta_diff_range, Highlighter.diffLineClass("+++ b/x").?);
    try testing.expectEqual(SyntaxClass.markup_inserted, Highlighter.diffLineClass("+added").?);
    try testing.expectEqual(SyntaxClass.markup_deleted, Highlighter.diffLineClass("-gone").?);
    try testing.expectEqual(SyntaxClass.markup_changed, Highlighter.diffLineClass("!changed").?);
    try testing.expectEqual(null, Highlighter.diffLineClass(" context"));
    try testing.expectEqual(null, Highlighter.diffLineClass(""));
}

test "highlight: sweep keeps the highest priority, then the latest, and merges" {
    var arena: BoundedArena = try .init(limits.ir_arena_bytes);
    defer arena.deinit();
    var doc: ir.Doc = .{ .source = "", .ir_arena = &arena, .strings = undefined };
    defer doc.deinit();
    const captures = [_]Highlighter.Capture{
        .{ .start = 0, .end = 5, .class = @backingInt(SyntaxClass.keyword) + 1, .priority = 0, .order = 0 },
        .{ .start = 1, .end = 3, .class = @backingInt(SyntaxClass.string) + 1, .priority = 1, .order = 1 },
        .{ .start = 3, .end = 4, .class = @backingInt(SyntaxClass.comment) + 1, .priority = 0, .order = 2 },
    };
    var events: [2 * captures.len]Highlighter.Event = undefined;
    try Highlighter.sweep(&doc, 0, 5, &captures, &events);
    const spans = doc.highlightRange(0);
    // [0,1) keyword; [1,3) string (higher priority); [3,4) comment (later order); [4,5) keyword.
    try testing.expectEqualSlices(u32, &.{ 0, 1, 3, 4 }, spans.start);
    try testing.expectEqualSlices(u32, &.{ 1, 3, 4, 5 }, spans.end);
    try testing.expectEqualSlices(SyntaxClass, &.{ .keyword, .string, .comment, .keyword }, spans.class);
}

test "highlight: the dev shell's zig grammar colours a code block" {
    const dir_c = std.c.getenv("MDR_GRAMMAR_DIR") orelse return error.SkipZigTest;
    const source = "```zig\n// hi\nconst x = \"s\";\n```\n";
    var parse_arena: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var ir_arena: BoundedArena = try .init(limits.ir_arena_bytes);
    defer ir_arena.deinit();
    var strings: BoundedArena = try .init(limits.ir_strings_bytes);
    defer strings.deinit();
    md.cmark.registerExtensions();
    const tree = try md.cmark.parse(testing.io, &parse_arena, source);
    var doc = try md.bridge.build(&ir_arena, &strings, source, tree);
    defer doc.deinit();

    var highlighter = try Highlighter.init(testing.io, grammar.Search.init(null, null, std.mem.span(dir_c)));
    defer highlighter.deinit();
    highlighter.fill(&doc);

    var code_index: u32 = 0;
    while (code_index < doc.blocks.len and doc.blocks.items(.kind)[code_index] != .code) code_index += 1;
    try testing.expect(code_index < doc.blocks.len);
    const spans = doc.highlightRange(code_index);
    try testing.expect(spans.len() > 0);
    var saw_comment = false;
    var saw_keyword = false;
    var saw_string = false;
    const run = doc.runs.get(doc.blocks.items(.run_start)[code_index]);
    for (spans.start, spans.end, spans.class) |start, end, class| {
        try testing.expect(start < end and end <= run.text_len);
        switch (class) {
            .comment => saw_comment = true,
            .keyword => saw_keyword = true,
            .string => saw_string = true,
            else => {},
        }
    }
    try testing.expect(saw_comment and saw_keyword and saw_string);
}
