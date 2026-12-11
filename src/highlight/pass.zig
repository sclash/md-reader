//! The `highlights.scm` pass (DESIGN §11, M6 task 2, cached by M6 task 3): parse a code block with
//! its grammar, run the grammar's query, map captures to prettylights classes, and write
//! non-overlapping spans into `ir.Doc.highlights`.
//!
//! One `Highlighter` owns the tree-sitter state of one thread: a resident arena for compiled
//! queries and a scratch arena the tree and match lists live in. The scratch is reset after every
//! block; the resident state lasts for the process. Parse workers each own one, so no mutex
//! serialises the pass; the only shared state is the bounded `cache.Cache`, whose lookups and
//! inserts are short critical sections. Each `Highlighter` has its own thread-safe `GrammarSet`
//! over the same search roots.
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
const cache_mod = @import("cache.zig");
const captures_mod = @import("captures.zig");
const grammar = @import("grammar.zig");
const regex = @import("regex.zig");

const ir = md.ir;
const log = std.log.scoped(.highlight);
const SyntaxClass = ir.SyntaxClass;
const BoundedArena = core.BoundedArena;
const Span = cache_mod.Span;
const Cache = cache_mod.Cache;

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
    /// The shared (lang, content hash) span cache. Null: every block runs the pass (tools that
    /// do not set one up).
    cache: ?*Cache = null,
    /// The limits below were hit at least once; logged once, not on every block.
    warned_truncated: bool = false,
    warned_arena: bool = false,
    warned_full: bool = false,
    warned_block: bool = false,
    warned_regex: bool = false,
    warned_active: bool = false,
    warned_match: bool = false,

    const Failure = enum { missing_query, invalid_query, too_many_captures, query_arena };

    const Query = struct {
        query: *c.TSQuery,
        /// `@intFromEnum(class) + 1` per capture id; 0: the capture colours nothing. All slices
        /// live in `resident`.
        capture_class: []u8,
        /// 1 for a key capture (`string.special.key`, YAML `property`), so it beats a generic
        /// `(string) @string` on the same node; 0 otherwise.
        capture_boost: []u8,
        capture_count: u32,
        /// `#set! priority N` per pattern; patterns past `limits.highlight_patterns_max` keep 0.
        priorities: []i16,
        pattern_count: u32,
        /// Compiled `#match?`/`#lua-match?` patterns, keyed by tree-sitter's string-table id.
        /// `compiled == null`: outside the supported subset; the predicate fails closed.
        regexes: []RegexEntry,
        regex_count: u32,

        const RegexEntry = struct { value_id: u32, lua: bool, compiled: ?*regex.Regex };

        fn findRegex(query: *const Query, value_id: u32, lua: bool) ?*const RegexEntry {
            for (query.regexes[0..query.regex_count]) |*entry| {
                if (entry.value_id == value_id and entry.lua == lua) return entry;
            }
            return null;
        }
    };

    const Entry = struct {
        grammar: *const grammar.Grammar,
        state: union(enum) { query: Query, failed: Failure },
    };

    pub const InitError = BoundedArena.InitError || error{ArenaCapacity};

    /// `search` is built from the environment before any worker exists (DESIGN §11's order).
    /// `cache` is the process's shared span cache (null: no caching).
    pub fn init(io: std.Io, search: grammar.Search, cache: ?*Cache) InitError!Highlighter {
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
            .cache = cache,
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
    /// path (a worker owns this `Highlighter`); blocks of a language without a grammar stay plain
    /// (the documented fallback).
    pub fn fill(highlighter: *Highlighter, doc: *ir.Doc) void {
        // `fill` may run twice on the same document (a re-layout, a cache test); the spans are a
        // pure function of the block text, so a second run replaces rather than appends them.
        doc.highlights.clearRetainingCapacity();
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

        var lower: [limits.grammar_name_bytes_max]u8 = undefined;
        const canonical = aliases.canonical(lang, &lower) orelse return;
        const content_hash = std.hash.Wyhash.hash(0, text);

        defer highlighter.scratch.reset(@min(highlighter.scratch.usedBytes(), limits.highlight_scratch_retain_bytes));
        // The pass's spans (and a cache hit's copy) live in the scratch arena; `appendSpans`
        // copies what survives into the IR.
        var spans: std.ArrayList(Span) = .empty;
        const gpa = highlighter.scratch.allocator();

        // An unchanged block replays its cached spans and never reaches tree-sitter. An empty
        // cached list is a hit too: the block is plain but still skips the pass.
        if (highlighter.cache) |cache| {
            if (cache.fetch(canonical, content_hash, &spans, gpa)) {
                try appendSpans(doc, block_index, spans.items);
                return;
            }
        }

        const found = highlighter.grammars.get(canonical) orelse return; // Missing: plain monospace.
        const query = highlighter.queryFor(found, canonical) orelse return;
        try highlighter.runPass(&spans, found, text, query, canonical);
        if (highlighter.cache) |cache| _ = cache.put(canonical, content_hash, spans.items);
        try appendSpans(doc, block_index, spans.items);
    }

    /// Parses one block and fills `spans`. The tree-sitter arena is thread-local, so `enter` makes
    /// this thread's scratch arena the one the C callbacks see; the scratch is reset by the caller.
    fn runPass(
        highlighter: *Highlighter,
        spans: *std.ArrayList(Span),
        found: *const grammar.Grammar,
        text: []const u8,
        query: *const Query,
        canonical: []const u8,
    ) BlockError!void {
        const gpa = highlighter.scratch.allocator();
        allocator.enter(&highlighter.scratch);
        defer allocator.leave();
        var scope: allocator.JmpScope = .{};
        scope.arm();
        defer scope.end();
        if (allocator.setjmp(&scope.env) != 0) return error.ArenaCapacity;

        // A parser per block: its stacks are allocated from the scratch arena and die with it (a
        // parser kept across blocks would point into reset pages). The unit cost is small beside
        // the parse itself, and the (lang, hash) cache skips most calls.
        const parser = c.ts_parser_new() orelse return error.ArenaCapacity;
        defer c.ts_parser_delete(parser);
        _ = c.ts_parser_set_language(parser, found.language);
        const tree = c.ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)) orelse return error.ParseFailed;
        defer c.ts_tree_delete(tree);
        // A cursor per block: it holds stack nodes in the scratch arena, which is reset below, so
        // it must not outlive the block (tree-sitter asserts on a retained node otherwise).
        const cursor = c.ts_query_cursor_new() orelse return error.ArenaCapacity;
        c.ts_query_cursor_set_match_limit(cursor, limits.highlight_match_limit);
        defer c.ts_query_cursor_delete(cursor);
        c.ts_query_cursor_exec(cursor, query.query, c.ts_tree_root_node(tree));
        try highlighter.collect(gpa, spans, text, query, cursor, canonical);
    }

    /// Appends one block's spans to `doc.highlights` (sorted by block, then start because `fill`
    /// walks blocks in order).
    fn appendSpans(doc: *ir.Doc, block_index: u32, spans: []const Span) BlockError!void {
        const gpa = doc.ir_arena.allocator();
        for (spans) |span| {
            doc.highlights.append(gpa, .{
                .block = block_index,
                .start = span.start,
                .end = span.end,
                .class = span.class,
            }) catch return error.ArenaCapacity;
        }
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
                error.ArenaCapacity => .query_arena,
            } };
            if (err == error.invalid_query) log.warn("grammar {s}: highlights.scm does not compile", .{canonical});
            if (err == error.ArenaCapacity) log.warn("grammar {s}: the query arena is full", .{canonical});
            return null;
        };
        entry.state = .{ .query = loaded };
        return switch (entry.state) {
            .query => |*query| query,
            .failed => null,
        };
    }

    const QueryError = error{ missing_query, invalid_query, too_many_captures, ArenaCapacity };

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
        if (allocator.setjmp(&scope.env) != 0) return error.ArenaCapacity;
        var error_offset: u32 = 0;
        var error_type: c.TSQueryError = undefined;
        const query = c.ts_query_new(found.language, source.ptr, @intCast(source.len), &error_offset, &error_type) orelse {
            log.warn("{s}: query error {d} at byte {d}", .{ path, error_type, error_offset });
            return error.invalid_query;
        };
        errdefer c.ts_query_delete(query); // A failed load leaves no C query behind.
        const capture_count = c.ts_query_capture_count(query);
        if (capture_count > limits.highlight_captures_max) {
            log.warn("{s}: {d} captures, the limit is {d}", .{ path, capture_count, limits.highlight_captures_max });
            return error.too_many_captures;
        }
        const period_count = c.ts_query_pattern_count(query);
        const kept_patterns = @min(period_count, limits.highlight_patterns_max);
        if (period_count > limits.highlight_patterns_max) {
            log.warn("{s}: {d} patterns; priorities past {d} are 0", .{ path, period_count, limits.highlight_patterns_max });
        }
        // The per-capture and per-pattern tables live in the resident arena beside the query, so a
        // cached `Query` holds two slices and two counts, not a few KB per grammar.
        const gpa = highlighter.resident.allocator();
        const capture_class = gpa.alloc(u8, capture_count) catch return error.ArenaCapacity;
        const capture_boost = gpa.alloc(u8, capture_count) catch return error.ArenaCapacity;
        const priorities = gpa.alloc(i16, kept_patterns) catch return error.ArenaCapacity;
        const regexes = gpa.alloc(Query.RegexEntry, limits.highlight_regexes_max) catch return error.ArenaCapacity;
        var loaded: Query = .{
            .query = query,
            .capture_class = capture_class,
            .capture_boost = capture_boost,
            .capture_count = capture_count,
            .priorities = priorities,
            .pattern_count = period_count,
            .regexes = regexes,
            .regex_count = 0,
        };
        @memset(loaded.capture_class, 0);
        @memset(loaded.capture_boost, 0);
        var capture_id: u32 = 0;
        while (capture_id < capture_count) : (capture_id += 1) {
            var name_len: u32 = 0;
            const name_ptr = c.ts_query_capture_name_for_id(query, capture_id, &name_len);
            const name = name_ptr[0..name_len];
            if (captures_mod.classOf(canonical, name)) |class| loaded.capture_class[capture_id] = @backingInt(class) + 1;
            if (captures_mod.isKeyCapture(canonical, name)) loaded.capture_boost[capture_id] = 1;
        }
        // `#set! priority N` per pattern; the rest of each predicate is evaluated per match.
        @memset(loaded.priorities, 0);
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
                const is_regex = std.mem.eql(u8, predicate, "match?") or std.mem.eql(u8, predicate, "lua-match?");
                if (is_regex and end >= step + 3 and
                    steps[step + 1].type == c.TSQueryPredicateStepTypeCapture and
                    steps[step + 2].type == c.TSQueryPredicateStepTypeString)
                {
                    try highlighter.compileRegex(&loaded, stringValue(query, steps[step + 2].value_id), steps[step + 2].value_id, std.mem.eql(u8, predicate, "lua-match?"));
                }
                step = end + 1;
            }
        }
        return loaded;
    }

    /// Compiles one `#match?`/`#lua-match?` pattern into the resident arena, once per string id.
    /// A pattern outside `regex.zig`'s subset is stored as a null entry: the predicate fails
    /// closed (that capture keeps the block's colour) instead of passing every identifier.
    fn compileRegex(highlighter: *Highlighter, query: *Query, pattern: []const u8, value_id: u32, lua: bool) QueryError!void {
        if (query.findRegex(value_id, lua) != null) return;
        if (query.regex_count == limits.highlight_regexes_max) {
            if (!highlighter.warned_regex) {
                highlighter.warned_regex = true;
                log.warn("a query uses more than {d} regex predicates; later ones fail closed", .{limits.highlight_regexes_max});
            }
            return;
        }
        const compiled: ?*regex.Regex = blk: {
            const parsed = regex.Regex.init(pattern, lua) orelse {
                if (!highlighter.warned_regex) {
                    highlighter.warned_regex = true;
                    log.warn("a predicate pattern is outside the regex subset; its captures stay plain", .{});
                }
                break :blk null;
            };
            const copy = highlighter.resident.allocator().create(regex.Regex) catch return error.ArenaCapacity;
            copy.* = parsed;
            break :blk copy;
        };
        query.regexes[query.regex_count] = .{ .value_id = value_id, .lua = lua, .compiled = compiled };
        query.regex_count += 1;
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
    /// dropped (the outer ones keep the colour).
    const active_max = limits.highlight_active_max;

    /// Runs the cursor and folds captures, predicates and (for diff) line classes into one
    /// non-overlapping span per run of equal class.
    fn collect(highlighter: *Highlighter, gpa: std.mem.Allocator, spans: *std.ArrayList(Span), text: []const u8, query: *const Query, cursor: *c.TSQueryCursor, canonical: []const u8) BlockError!void {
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
                const line = text[line_start..line_end];
                if (diffLineClass(line)) |class| {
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
                } else if (std.mem.startsWith(u8, line, "index ")) {
                    // GitHub leaves the `index` line plain; a class-0 capture at max priority
                    // shadows the query's keyword/number captures (emit skips it).
                    if (capture_count == limits.highlight_captures_per_block_max) {
                        truncated = true;
                        break;
                    }
                    captures[capture_count] = .{
                        .start = @intCast(line_start),
                        .end = @intCast(line_end),
                        .class = 0,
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
        var match_count: u32 = 0;
        while (c.ts_query_cursor_next_match(cursor, &match)) {
            match_count += 1;
            if (!matchPasses(query, match, text)) continue;
            const base_priority = if (match.pattern_index < limits.highlight_patterns_max) query.priorities[match.pattern_index] else 0;
            for (match.captures[0..match.capture_count]) |capture| {
                if (capture.index >= query.capture_count) continue;
                const priority = priorityWithBoost(base_priority, query.capture_boost[capture.index]);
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
        if (match_count >= limits.highlight_match_limit and !highlighter.warned_match) {
            highlighter.warned_match = true;
            log.warn("a code block reaches the {d}-match cursor limit; the cursor may drop later matches", .{limits.highlight_match_limit});
        }
        const overflowed = try sweep(gpa, spans, @intCast(text.len), captures[0..capture_count], events);
        if (overflowed and !highlighter.warned_active) {
            highlighter.warned_active = true;
            log.warn("a code block nests more than {d} highlights; the innermost are dropped", .{limits.highlight_active_max});
        }
    }

    /// Paints the captures onto the block's byte range: a boundary sweep keeps the innermost
    /// (highest priority, then latest) capture, and writes one span per run of equal class.
    /// Returns true when the active stack was full and a capture was dropped.
    fn sweep(gpa: std.mem.Allocator, spans: *std.ArrayList(Span), text_len: u32, captures: []const Capture, events: []Event) BlockError!bool {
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
        var overflowed = false;
        while (event < event_count) {
            const pos = events[event].pos;
            if (pos > position) try emit(gpa, spans, captures, active[0..active_len], position, pos);
            while (event < event_count and events[event].pos == pos) : (event += 1) {
                const capture_index = events[event].capture;
                if (events[event].start) {
                    if (active_len < active_max) {
                        active[active_len] = capture_index;
                        active_len += 1;
                    } else {
                        overflowed = true;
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
        if (position < text_len) try emit(gpa, spans, captures, active[0..active_len], position, text_len);
        return overflowed;
    }

    fn emit(gpa: std.mem.Allocator, spans: *std.ArrayList(Span), captures: []const Capture, active: []const u32, start: u32, end: u32) BlockError!void {
        const best = top(captures, active) orelse return;
        if (best.class == 0) return; // A plain override (the diff `index` line): shadow, paint nothing.
        const class: SyntaxClass = @fromBackingInt(@intCast(best.class - 1));
        if (spans.items.len > 0) {
            const last = spans.items.len - 1;
            if (spans.items[last].class == class and spans.items[last].end == start) {
                spans.items[last].end = end;
                return;
            }
        }
        spans.append(gpa, .{ .start = start, .end = end, .class = class }) catch return error.ArenaCapacity;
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

    /// GitHub's diff lines (checked against the `m6-code` reference, ADR-074/ADR-076): `diff --git`
    /// is `pl-c1`, `@@` is `pl-mdr`, and the `---`/`+++` file headers take the deleted/inserted
    /// background (`pl-md`/`pl-mi1`). `index` is handled in `collect` as a plain (class 0) line.
    /// Context lines and everything else keep the query's colours.
    fn diffLineClass(line: []const u8) ?SyntaxClass {
        if (std.mem.startsWith(u8, line, "@@")) return .meta_diff_range;
        if (std.mem.startsWith(u8, line, "diff --git ")) return .constant;
        if (std.mem.startsWith(u8, line, "--- ")) return .markup_deleted;
        if (std.mem.startsWith(u8, line, "+++ ")) return .markup_inserted;
        if (line.len == 0) return null;
        return switch (line[0]) {
            '+' => .markup_inserted,
            '-' => .markup_deleted,
            '!' => .markup_changed,
            else => null,
        };
    }
};

/// A key capture's +1 boost saturates, so `#set! priority 32767` cannot overflow an i16.
fn priorityWithBoost(base: i16, boost: u8) i16 {
    return base +| @as(i16, boost);
}

fn eventBefore(_: void, a: Highlighter.Event, b: Highlighter.Event) bool {
    if (a.pos != b.pos) return a.pos < b.pos;
    return !a.start and b.start; // Ends first: a start and an end at one byte leave no span.
}

fn stringValue(query: *const c.TSQuery, id: u32) []const u8 {
    var len: u32 = 0;
    const bytes = c.ts_query_string_value_for_id(query, id, &len);
    return bytes[0..len];
}

/// Evaluates the predicates on `match` (DESIGN §11): `#eq?`, `#any-of?`, and `#match?`/
/// `#lua-match?` through the compiled subset in `regex.zig`. A match pattern outside that subset
/// fails closed. `#set!` is read when the query is loaded; `#is?`/`#is-not?` are properties we
/// have no analogue for, so they pass (documented in §11).
fn matchPasses(query: *const Highlighter.Query, match: c.TSQueryMatch, text: []const u8) bool {
    var step_count: u32 = 0;
    const steps = c.ts_query_predicates_for_pattern(query.query, match.pattern_index, &step_count);
    var step: u32 = 0;
    while (step < step_count) {
        if (steps[step].type != c.TSQueryPredicateStepTypeString) {
            step += 1;
            continue;
        }
        const predicate = stringValue(query.query, steps[step].value_id);
        var end = step + 1;
        while (end < step_count and steps[end].type != c.TSQueryPredicateStepTypeDone) end += 1;
        const is_eq = std.mem.eql(u8, predicate, "eq?");
        const is_any = std.mem.eql(u8, predicate, "any-of?");
        const is_lua = std.mem.eql(u8, predicate, "lua-match?");
        const is_regex = std.mem.eql(u8, predicate, "match?") or is_lua;
        if (is_regex) {
            if (!regexPredicate(query, match, steps[step + 1 .. end], text, is_lua)) return false;
        } else if ((is_eq or is_any) and step + 2 <= end) {
            if (!eqPredicate(query.query, match, steps[step + 1 .. end], text)) return false;
        }
        step = end + 1;
    }
    return true;
}

/// `(#match? @capture "pattern")`: true when the captured node's text matches. A missing capture
/// means the predicate does not apply (matching `eqPredicate`); a malformed step or an
/// uncompiled pattern fails closed.
fn regexPredicate(query: *const Highlighter.Query, match: c.TSQueryMatch, steps: []const c.TSQueryPredicateStep, text: []const u8, lua: bool) bool {
    if (steps.len < 2 or steps[0].type != c.TSQueryPredicateStepTypeCapture or steps[1].type != c.TSQueryPredicateStepTypeString) return false;
    const entry = query.findRegex(steps[1].value_id, lua) orelse return false;
    const compiled = entry.compiled orelse return false;
    for (match.captures[0..match.capture_count]) |capture| {
        if (capture.index != steps[0].value_id) continue;
        return compiled.matches(nodeText(text, capture.node));
    }
    return true; // The capture is optional and did not match: the predicate doesn't apply.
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
    // Values checked against the `m6-code` reference HTML (ADR-074).
    try testing.expectEqual(SyntaxClass.meta_diff_range, Highlighter.diffLineClass("@@ -1,3 +1,3 @@").?);
    try testing.expectEqual(SyntaxClass.constant, Highlighter.diffLineClass("diff --git a/x b/x").?);
    try testing.expectEqual(null, Highlighter.diffLineClass("index 123..456 100644"));
    try testing.expectEqual(SyntaxClass.markup_deleted, Highlighter.diffLineClass("--- a/x").?);
    try testing.expectEqual(SyntaxClass.markup_inserted, Highlighter.diffLineClass("+++ b/x").?);
    try testing.expectEqual(SyntaxClass.markup_inserted, Highlighter.diffLineClass("+added").?);
    try testing.expectEqual(SyntaxClass.markup_deleted, Highlighter.diffLineClass("-gone").?);
    try testing.expectEqual(SyntaxClass.markup_changed, Highlighter.diffLineClass("!changed").?);
    try testing.expectEqual(null, Highlighter.diffLineClass(" context"));
    try testing.expectEqual(null, Highlighter.diffLineClass(""));
}

test "highlight: regex entries are keyed by string id and dialect" {
    // The same pattern text can be used by `#match?` and `#lua-match?`; the compiled engines
    // differ (`%` classes, literals), so a lookup must not reuse the other dialect.
    var entries = [_]Highlighter.Query.RegexEntry{
        .{ .value_id = 7, .lua = false, .compiled = null },
    };
    var query: Highlighter.Query = undefined;
    query.regexes = &entries;
    query.regex_count = 1;
    try testing.expect(query.findRegex(7, false) != null);
    try testing.expect(query.findRegex(7, true) == null);
    try testing.expect(query.findRegex(8, false) == null);
}

test "highlight: a plain class-0 capture shadows without painting" {
    const captures = [_]Highlighter.Capture{
        .{ .start = 0, .end = 6, .class = 0, .priority = priority_max, .order = 0 },
    };
    var events: [2 * captures.len]Highlighter.Event = undefined;
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(testing.allocator);
    try testing.expect(!try Highlighter.sweep(testing.allocator, &spans, 6, &captures, &events));
    try testing.expectEqual(@as(usize, 0), spans.items.len);
    try testing.expectEqual(std.math.maxInt(i16), priorityWithBoost(std.math.maxInt(i16), 1));
}

test "highlight: sweep keeps the highest priority, then the latest, and merges" {
    const captures = [_]Highlighter.Capture{
        .{ .start = 0, .end = 5, .class = @backingInt(SyntaxClass.keyword) + 1, .priority = 0, .order = 0 },
        .{ .start = 1, .end = 3, .class = @backingInt(SyntaxClass.string) + 1, .priority = 1, .order = 1 },
        .{ .start = 3, .end = 4, .class = @backingInt(SyntaxClass.comment) + 1, .priority = 0, .order = 2 },
    };
    var events: [2 * captures.len]Highlighter.Event = undefined;
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(testing.allocator);
    try testing.expect(!try Highlighter.sweep(testing.allocator, &spans, 5, &captures, &events));
    // [0,1) keyword; [1,3) string (higher priority); [3,4) comment (later order); [4,5) keyword.
    try testing.expectEqual(@as(usize, 4), spans.items.len);
    try testing.expectEqual(@as(u32, 0), spans.items[0].start);
    try testing.expectEqual(@as(u32, 1), spans.items[0].end);
    try testing.expectEqual(SyntaxClass.keyword, spans.items[0].class);
    try testing.expectEqual(@as(u32, 1), spans.items[1].start);
    try testing.expectEqual(@as(u32, 3), spans.items[1].end);
    try testing.expectEqual(SyntaxClass.string, spans.items[1].class);
    try testing.expectEqual(@as(u32, 3), spans.items[2].start);
    try testing.expectEqual(SyntaxClass.comment, spans.items[2].class);
    try testing.expectEqual(@as(u32, 4), spans.items[3].start);
    try testing.expectEqual(@as(u32, 5), spans.items[3].end);
    try testing.expectEqual(SyntaxClass.keyword, spans.items[3].class);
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

    var cache: Cache = .init(testing.io);
    var highlighter = try Highlighter.init(testing.io, grammar.Search.init(null, null, std.mem.span(dir_c)), &cache);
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

    // A second fill of the same text is served by the cache: no grammar parse, same spans (not
    // the old spans plus a second copy).
    const before = cache.stats();
    const span_count = doc.highlights.len;
    try testing.expectEqual(@as(u64, 1), before.misses);
    highlighter.fill(&doc);
    try testing.expectEqual(@as(u64, 1), cache.stats().misses);
    try testing.expectEqual(@as(u64, 1), cache.stats().hits);
    try testing.expectEqual(span_count, doc.highlights.len);
}

test "highlight: #match? predicates gate constants by name" {
    const dir_c = std.c.getenv("MDR_GRAMMAR_DIR") orelse return error.SkipZigTest;
    const source = "```zig\nconst answer = 1;\nconst ANSWER = 2;\n```\n";
    md.cmark.registerExtensions();

    var parse_arena: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena.deinit();
    var ir_arena: BoundedArena = try .init(limits.ir_arena_bytes);
    defer ir_arena.deinit();
    var strings: BoundedArena = try .init(limits.ir_strings_bytes);
    defer strings.deinit();
    const tree = try md.cmark.parse(testing.io, &parse_arena, source);
    var doc = try md.bridge.build(&ir_arena, &strings, source, tree);
    defer doc.deinit();

    var cache: Cache = .init(testing.io);
    var highlighter = try Highlighter.init(testing.io, grammar.Search.init(null, null, std.mem.span(dir_c)), &cache);
    defer highlighter.deinit();
    highlighter.fill(&doc);

    var code_index: u32 = 0;
    while (code_index < doc.blocks.len and doc.blocks.items(.kind)[code_index] != .code) code_index += 1;
    try testing.expect(code_index < doc.blocks.len);
    const run = doc.runs.get(doc.blocks.items(.run_start)[code_index]);
    const text = doc.str(run.text_start, run.text_len);
    const lower_at = std.mem.indexOf(u8, text, "answer").?;
    const upper_at = std.mem.indexOf(u8, text, "ANSWER").?;
    var lower_constant = false;
    var upper_constant = false;
    const spans = doc.highlightRange(code_index);
    for (spans.start, spans.end, spans.class) |start, end, class| {
        if (class != .constant) continue;
        if (start <= lower_at and end >= lower_at + "answer".len) lower_constant = true;
        if (start <= upper_at and end >= upper_at + "ANSWER".len) upper_constant = true;
    }
    // The zig query's `#lua-match? "^[A-Z][A-Z_0-9]+$"` rule must fire for ANSWER only; when the
    // predicate was treated as passing, every identifier became a constant.
    try testing.expect(!lower_constant);
    try testing.expect(upper_constant);
}

test "highlight: a cached block is replayed at its new block index" {
    const dir_c = std.c.getenv("MDR_GRAMMAR_DIR") orelse return error.SkipZigTest;
    // The same code block moves from top-level index 1 to index 2: the cache is keyed by content,
    // and its spans are block-relative, so the hit must rebase onto the new index.
    const before = "intro\n\n```zig\nconst x = 1;\n```\n";
    const after = "new intro\n\nsecond\n\n```zig\nconst x = 1;\n```\n";
    md.cmark.registerExtensions();

    var parse_arena_a: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena_a.deinit();
    var parse_arena_b: BoundedArena = try .init(limits.parse_arena_bytes);
    defer parse_arena_b.deinit();
    var ir_a: BoundedArena = try .init(limits.ir_arena_bytes);
    defer ir_a.deinit();
    var ir_b: BoundedArena = try .init(limits.ir_arena_bytes);
    defer ir_b.deinit();
    var strings_a: BoundedArena = try .init(limits.ir_strings_bytes);
    defer strings_a.deinit();
    var strings_b: BoundedArena = try .init(limits.ir_strings_bytes);
    defer strings_b.deinit();
    var doc_a = try md.bridge.build(&ir_a, &strings_a, before, try md.cmark.parse(testing.io, &parse_arena_a, before));
    defer doc_a.deinit();
    var doc_b = try md.bridge.build(&ir_b, &strings_b, after, try md.cmark.parse(testing.io, &parse_arena_b, after));
    defer doc_b.deinit();

    var cache: Cache = .init(testing.io);
    var highlighter = try Highlighter.init(testing.io, grammar.Search.init(null, null, std.mem.span(dir_c)), &cache);
    defer highlighter.deinit();
    highlighter.fill(&doc_a);
    try testing.expectEqual(@as(u64, 1), cache.stats().misses);

    highlighter.fill(&doc_b);
    try testing.expectEqual(@as(u64, 1), cache.stats().misses); // The pass did not run again.
    try testing.expectEqual(@as(u64, 1), cache.stats().hits);
    var code_a: u32 = 0;
    while (code_a < doc_a.blocks.len and doc_a.blocks.items(.kind)[code_a] != .code) code_a += 1;
    var code_b: u32 = 0;
    while (code_b < doc_b.blocks.len and doc_b.blocks.items(.kind)[code_b] != .code) code_b += 1;
    try testing.expect(code_a < doc_a.blocks.len and code_b < doc_b.blocks.len);
    try testing.expect(code_a != code_b);
    const spans_a = doc_a.highlightRange(code_a);
    const spans_b = doc_b.highlightRange(code_b);
    try testing.expect(spans_a.len() > 0);
    try testing.expectEqualSlices(u32, spans_a.start, spans_b.start);
    try testing.expectEqualSlices(u32, spans_a.end, spans_b.end);
    try testing.expectEqualSlices(SyntaxClass, spans_a.class, spans_b.class);
}
