//! cmark-gfm wrapper (DESIGN §4.2): the only importer of `c_cmark`. Parses Markdown into
//! cmark's node tree, allocated entirely in a caller-owned `BoundedArena`; the bridge (task 2)
//! converts that tree into our SoA IR and the arena is reset. We never call cmark's renderers.
//!
//! Options are fixed: `SOURCEPOS | FOOTNOTES | VALIDATE_UTF8`. Extensions: table, strikethrough,
//! autolink, tasklist (tagfilter is compiled but never attached: it only affects HTML output).
//!
//! Memory model (ADR-023): `cmark_mem` carries no context pointer, so its three callbacks read
//! the arena from a thread-local set for the duration of each allocating call (`enter`/`leave`).
//! One parse per thread at a time, and **one parse per process at a time**: cmark-gfm's inline
//! parser writes the process-global `SPECIAL_CHARS`/`SKIP_CHARS` tables (inlines.c, through
//! `cmark_manage_extensions_special_characters`, called by `process_inlines` before and after
//! each parse), so two parses on different threads corrupt each other's inlines (measured by
//! the M2 review: 6 482 of 12 000 parses wrong with 4 threads). `parse` holds `parse_mutex`
//! (≈ 1.3 ms for a 57 KB README); the bridge, layout and shaping still run in parallel.
//! Every block carries a 16-byte header holding its size, because `realloc(ptr, new)` gets no old
//! size: it allocates fresh, copies, and leaves the old block dead (the arena reclaims on reset).
//! `free` is a no-op. `calloc` zeroes. Blocks are 16-aligned (≥ max_align_t).
//!
//! Fault model:
//! - cmark does not check its allocator for failure (`cmark_node_new_with_mem_and_ext` writes
//!   through the calloc result; `cmark_strbuf_grow` through the realloc result). Returning null
//!   mid-parse would crash, so an exhausted arena `longjmp`s back to `parse`, which returns
//!   `error.ArenaCapacity` — the explicit "document too complex" limit (ADR-023). This is safe
//!   because every other mutable state a parse touches lives in the arena (parser, nodes,
//!   buffers, maps, extension per-parse data); the global registry is written only by
//!   `registerExtensions`, before any parse. A jump during inline parsing skips cmark's removal
//!   of the extensions' special characters (`~`, `:`, `w`) from the global tables; every parse
//!   attaches the same extensions and adds them again, so the leftover entries are the ones the
//!   next parse sets anyway. `limits.parse_arena_bytes` is sized for realistic
//!   documents (the bench probes measure the expansion); pathological ones hit the limit
//!   cleanly instead of committing gigabytes. Every allocating cmark call (`parse`,
//!   `Iterator.init`) runs under a jump scope; the callbacks return null only when no scope is
//!   set (the unit tests call them directly).
//! - `cmark_strbuf_grow` aborts on a single buffer over INT32_MAX/2 (~1 GiB); no buffer can
//!   grow past the 32 MiB source, so that path is unreachable for accepted sources.
//! - One-time extension registration (`registerExtensions`) allocates a few small structs with
//!   the *system* allocator inside cmark (plugin/registry/extension structs): the accepted,
//!   flagged C-library exception (DESIGN §3). Call it once at startup, before worker threads:
//!   cmark's own `registered` flag is not thread-safe.
//! - `VALIDATE_UTF8` replaces malformed sequences with U+FFFD during feed, so every literal the
//!   tree hands out is valid UTF-8 (the text pipeline's requirement, tested below).
//! - Block-level sourcepos is reliable; inline sourcepos is not (DESIGN §4.2) and is not exposed.
const std = @import("std");
const c = @import("c_cmark");
const core = @import("core");
const limits = @import("limits");

const BoundedArena = core.BoundedArena;
const assert = std.debug.assert;

/// The pinned tarball's version (build.zig `cmark_version`); a test checks they agree.
pub const version_string: []const u8 = c.CMARK_GFM_VERSION_STRING;

/// The fixed parse options (DESIGN §4.2). Names verified against cmark-gfm.h 0.29.0.gfm.14.
const options: c_int = c.CMARK_OPT_SOURCEPOS | c.CMARK_OPT_FOOTNOTES | c.CMARK_OPT_VALIDATE_UTF8;

/// The extensions we attach, by their registered names. `mdr_refs` and `mdr_math` are ours (ADR-044).
const extension_names = [_][:0]const u8{ "table", "strikethrough", "autolink", "tasklist", "mdr_refs", "mdr_math" };

/// Registers the five core extensions and ours with cmark's global registry. Idempotent, but not
/// thread-safe inside cmark: call once at startup (see the fault model).
pub fn registerExtensions() void {
    c.cmark_gfm_core_extensions_ensure_registered();
    if (c.cmark_find_syntax_extension("mdr_refs") == null) c.cmark_register_plugin(registerRefs);
    if (c.cmark_find_syntax_extension("mdr_math") == null) c.cmark_register_plugin(registerMath);
}

// --- mdr_math: GitHub's inline and display math (DESIGN §12) ------------------------------

/// `$…$` (the opening `$` is not followed by whitespace; the closing one is not preceded by
/// whitespace and not followed by a digit), `` $`…`$ `` (code-style escapes), and `$$…$$`.
/// The node is a `CMARK_NODE_CUSTOM_INLINE` whose literal is the inner TeX and whose `on_enter`
/// is the marker (`$`, `$`` or `$$`) the bridge reads. Finding no closing delimiter returns null:
/// the `$` stays text, as GitHub leaves it.
fn registerMath(plugin: ?*c.cmark_plugin) callconv(.c) c_int {
    const ext = c.cmark_syntax_extension_new("mdr_math") orelse return 0;
    const mem = c.cmark_get_default_mem_allocator();
    var chars: ?*c.cmark_llist = null;
    chars = c.cmark_llist_append(mem, chars, @ptrFromInt('$'));
    c.cmark_syntax_extension_set_special_inline_chars(ext, chars);
    c.cmark_syntax_extension_set_match_inline_func(ext, matchMath);
    return c.cmark_plugin_register_syntax_extension(plugin, ext);
}

fn matchMath(ext: ?*c.cmark_syntax_extension, parser: ?*c.cmark_parser, parent: ?*c.cmark_node, character: u8, inline_parser: ?*c.cmark_inline_parser) callconv(.c) ?*c.cmark_node {
    _ = parent;
    _ = ext;
    if (character != '$') return null;
    const chunk = c.cmark_inline_parser_get_chunk(inline_parser) orelse return null;
    if (chunk.*.len <= 0) return null;
    const raw = chunk.*.data orelse return null;
    const text: []const u8 = raw[0..@intCast(chunk.*.len)];
    const start: usize = @intCast(c.cmark_inline_parser_get_offset(inline_parser));
    if (start >= text.len or text[start] != '$') return null;

    const display = start + 1 < text.len and text[start + 1] == '$';
    const code = !display and start + 1 < text.len and text[start + 1] == '`';
    var body_start: usize = start + 1;
    var body_end: usize = 0;
    var end: usize = 0; // first byte after the closing delimiter
    if (display) {
        body_start = start + 2;
        var i = body_start;
        while (i + 1 < text.len) : (i += 1) {
            if (text[i] == '\\') {
                i += 1;
                continue;
            }
            if (text[i] == '$' and text[i + 1] == '$') {
                body_end = i;
                end = i + 2;
                break;
            }
        }
        if (end == 0) return null;
    } else if (code) {
        body_start = start + 2;
        var i = body_start;
        while (i + 1 < text.len) : (i += 1) {
            if (text[i] == '`' and text[i + 1] == '$') {
                body_end = i;
                end = i + 2;
                break;
            }
        }
        if (end == 0) return null;
    } else {
        // Inline math: no whitespace right after the opening `$`.
        if (body_start == text.len or isSpace(text[body_start])) return null;
        var i = body_start;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\') {
                i += 1;
                continue;
            }
            if (text[i] != '$') continue;
            const before_ok = i > body_start and !isSpace(text[i - 1]);
            const after_ok = i + 1 == text.len or !isAsciiDigit(text[i + 1]);
            if (!before_ok or !after_ok) continue;
            body_end = i;
            end = i + 1;
            break;
        }
        if (end == 0) return null;
    }

    const mem = parser.?.mem orelse return null;
    const literal = allocCString(mem, text[body_start..body_end]) orelse return null;
    const node = c.cmark_node_new_with_mem(c.CMARK_NODE_CUSTOM_INLINE, mem) orelse return null;
    // A custom inline has no literal (`cmark_node_get_literal` ignores the type): the TeX goes in
    // its string content, which every node type carries and copies.
    _ = c.cmark_node_set_string_content(node, literal);
    const marker: [*:0]const u8 = if (display) "$$" else if (code) "$`" else "$";
    _ = c.cmark_node_set_on_enter(node, marker);
    c.cmark_inline_parser_set_offset(inline_parser, @intCast(end));
    return node;
}

fn allocCString(mem: *c.cmark_mem, bytes: []const u8) ?[*:0]const u8 {
    const realloc = mem.realloc orelse return null;
    const raw = realloc(null, bytes.len + 1) orelse return null;
    const out: [*]u8 = @ptrCast(raw);
    @memcpy(out[0..bytes.len], bytes);
    out[bytes.len] = 0;
    return @ptrCast(out);
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn isAsciiDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

// --- mdr_refs: the link reference definitions of a parse (ADR-044) ------------------------

/// A link reference definition as cmark keeps it: the normalized label (case-folded, whitespace
/// collapsed), and the destination and title after unescaping. In the parse's arena.
pub const Definition = struct {
    label: []const u8,
    url: []const u8,
    title: []const u8,
};

/// Every definition of a parse, in document order (duplicates too: cmark uses the first).
/// `complete` is false when the parse may have refused a reference (cmark caps the text that
/// references expand to at the document's size, min 100 000 bytes): a reparse of part of the
/// document could then resolve one the full parse didn't. Also false if the copy didn't fit.
pub const Definitions = struct {
    list: []const Definition = &.{},
    complete: bool = false,
};

/// Where `postprocessRefs` writes, for the parse running on this thread (set by `parse`).
threadlocal var definitions_out: ?*Definitions = null;

fn registerRefs(plugin: ?*c.cmark_plugin) callconv(.c) c_int {
    const ext = c.cmark_syntax_extension_new("mdr_refs") orelse return 0;
    c.cmark_syntax_extension_set_postprocess_func(ext, postprocessRefs);
    return c.cmark_plugin_register_syntax_extension(plugin, ext);
}

/// cmark calls this after resolving every inline and before freeing its reference map: copies
/// the map into the arena. Returns the root unchanged.
fn postprocessRefs(ext: ?*c.cmark_syntax_extension, parser: ?*c.cmark_parser, root: ?*c.cmark_node) callconv(.c) ?*c.cmark_node {
    _ = ext;
    const out = definitions_out orelse return root;
    const map: *c.cmark_map = parser.?.refmap orelse return root;
    out.* = copyDefinitions(map, current_arena.?) catch .{};
    return root;
}

fn copyDefinitions(map: *c.cmark_map, arena: *BoundedArena) error{ArenaCapacity}!Definitions {
    var count: usize = 0;
    var size_max: usize = 0;
    var entry = map.refs;
    while (entry) |e| : (entry = e.*.next) {
        count += 1;
        size_max = @max(size_max, e.*.size);
    }
    const list = try arena.allocSlice(Definition, count);
    // The list is newest first (`cmark_reference_create` prepends): fill from the back.
    var index = count;
    entry = map.refs;
    while (entry) |e| : (entry = e.*.next) {
        index -= 1;
        const reference: *c.cmark_reference = @ptrCast(@alignCast(e));
        list[index] = .{
            .label = try copyBytes(arena, std.mem.span(@as([*:0]const u8, @ptrCast(e.*.label)))),
            .url = try copyBytes(arena, chunkBytes(reference.url)),
            .title = try copyBytes(arena, chunkBytes(reference.title)),
        };
    }
    assert(index == 0);
    const refused_possible = map.max_ref_size != 0 and size_max > map.max_ref_size -| map.ref_size;
    return .{ .list = list, .complete = !refused_possible };
}

fn chunkBytes(chunk: c.cmark_chunk) []const u8 {
    if (chunk.len <= 0) return "";
    return chunk.data[0..@intCast(chunk.len)];
}

fn copyBytes(arena: *BoundedArena, bytes: []const u8) error{ArenaCapacity}![]const u8 {
    const copy = try arena.allocSlice(u8, bytes.len);
    @memcpy(copy, bytes);
    return copy;
}

// --- arena-backed cmark_mem ---------------------------------------------------------------

/// The arena whose parse is running on this thread. Set only inside `enter`/`leave`.
threadlocal var current_arena: ?*BoundedArena = null;

/// Where an exhausted arena jumps back to (set by `parse` and `Iterator.init`). glibc's jmp_buf
/// is 200 bytes on x86_64 and 320 on aarch64; 512 covers both. Linux-first (AGENTS.md); revisit
/// on a new libc.
pub const JmpBuf = extern struct { bytes: [512]u8 align(16) };
pub extern "c" fn setjmp(env: *JmpBuf) c_int;
extern "c" fn longjmp(env: *JmpBuf, val: c_int) noreturn;

threadlocal var current_jmp: ?*JmpBuf = null;

/// The getters that may allocate run only where an exhausted arena has somewhere to jump.
fn assertAllocScope() void {
    assert(current_arena != null and current_jmp != null);
}

/// Serialises `parse` across threads: cmark-gfm's inline tables are process-global (see the
/// header). The one deliberate global in this module; it guards C state, not ours.
var parse_mutex: std.Io.Mutex = .init;

/// One jump scope per allocating cmark call: an exhausted arena jumps back to the `setjmp`
/// in the caller's own frame. `arm`/`end` only manage the thread-local; **setjmp must be
/// invoked directly in the frame that handles the jump** — a wrapper that returns before the
/// jump is undefined behaviour (the C standard requires the setjmp frame to still be active).
/// The caller registers `defer scope.end()` before calling setjmp, so it runs on both paths.
/// Nesting is a bug (asserted).
pub const JmpScope = struct {
    env: JmpBuf = undefined,

    pub fn arm(self: *JmpScope) void {
        assert(current_jmp == null);
        current_jmp = &self.env;
    }

    pub fn end(self: *JmpScope) void {
        assert(current_jmp == &self.env);
        current_jmp = null;
    }
};

/// Set the arena for the duration of a run of allocating cmark calls. cmark's getters
/// (`url`, `title`, footnote labels, …) lazily allocate a null-terminated copy through the
/// arena, so any tree walk that calls them must run inside `enter`/`leave` (and a jump scope).
pub fn enter(arena: *BoundedArena) void {
    assert(current_arena == null); // one parse per thread at a time
    current_arena = arena;
}

pub fn leave() void {
    assert(current_arena != null);
    current_arena = null;
}

/// Size header in front of every block: 8 bytes of size + 8 of padding, so the user pointer
/// stays 16-aligned. `realloc` reads the old size from it.
const header_bytes = 16;

/// The one `cmark_mem` every parser points at: three static callbacks, no per-parse state.
const arena_mem: c.cmark_mem = .{
    .calloc = callocCallback,
    .realloc = reallocCallback,
    .free = freeCallback,
};

fn callocCallback(count: usize, size: usize) callconv(.c) ?*anyopaque {
    const total = std.math.mul(usize, count, size) catch return fail();
    return allocBlock(total, true);
}

fn reallocCallback(ptr: ?*anyopaque, new_size: usize) callconv(.c) ?*anyopaque {
    const old: [*]u8 = @ptrCast(ptr orelse return allocBlock(new_size, false));
    const old_size = std.mem.readInt(usize, (old - header_bytes)[0..8], .little);
    const new = allocBlock(new_size, false) orelse return null;
    const copy_bytes = @min(old_size, new_size);
    @memcpy(new[0..copy_bytes], old[0..copy_bytes]);
    return new;
}

/// The arena reclaims whole on reset; cmark's frees are no-ops. Reads no thread-local, so it
/// is safe to call outside a parse (e.g. `cmark_iter_free` after `leave`).
fn freeCallback(_: ?*anyopaque) callconv(.c) void {}

/// Allocation failure: under a jump scope (every allocating cmark call), jump back to it —
/// cmark would crash on a null result. With no scope (direct callback tests), return null.
fn fail() ?[*]u8 {
    if (current_jmp) |env| longjmp(env, 1);
    return null;
}

/// On failure the arena is unchanged (BoundedArena's contract).
fn allocBlock(size_bytes: usize, zero: bool) ?[*]u8 {
    const arena = current_arena orelse unreachable; // proven: every allocating call is inside enter/leave
    const total = std.math.add(usize, size_bytes, header_bytes) catch return fail();
    const bytes = arena.alloc(total, .@"16") catch return fail();
    std.mem.writeInt(usize, bytes[0..8], size_bytes, .little);
    const user = bytes.ptr + header_bytes;
    if (zero) @memset(user[0..size_bytes], 0);
    assert(std.mem.Alignment.@"16".check(@intFromPtr(user)));
    return user;
}

// --- node tree ----------------------------------------------------------------------------

/// A node in the parsed tree. Borrows the parse arena: valid until the arena is reset.
/// Most accessors are pure; `literal`, `url`, `title` and the footnote label may allocate a
/// null-terminated copy through the arena (`cmark_chunk_to_cstr`), so they must run inside
/// `enter`/`leave` and a jump scope (asserted).
pub const Node = struct {
    raw: *c.cmark_node,

    pub fn kind(self: Node) Kind {
        const t = c.cmark_node_get_type(self.raw);
        return switch (t) {
            c.CMARK_NODE_DOCUMENT => .document,
            c.CMARK_NODE_BLOCK_QUOTE => .block_quote,
            c.CMARK_NODE_LIST => .list,
            c.CMARK_NODE_ITEM => .item,
            c.CMARK_NODE_CODE_BLOCK => .code_block,
            c.CMARK_NODE_HTML_BLOCK => .html_block,
            c.CMARK_NODE_CUSTOM_BLOCK => .custom_block,
            c.CMARK_NODE_PARAGRAPH => .paragraph,
            c.CMARK_NODE_HEADING => .heading,
            c.CMARK_NODE_THEMATIC_BREAK => .thematic_break,
            c.CMARK_NODE_FOOTNOTE_DEFINITION => .footnote_definition,
            c.CMARK_NODE_TEXT => .text,
            c.CMARK_NODE_SOFTBREAK => .soft_break,
            c.CMARK_NODE_LINEBREAK => .hard_break,
            c.CMARK_NODE_CODE => .code,
            c.CMARK_NODE_HTML_INLINE => .html_inline,
            c.CMARK_NODE_CUSTOM_INLINE => .custom_inline,
            c.CMARK_NODE_EMPH => .emph,
            c.CMARK_NODE_STRONG => .strong,
            c.CMARK_NODE_LINK => .link,
            c.CMARK_NODE_IMAGE => .image,
            c.CMARK_NODE_FOOTNOTE_REFERENCE => .footnote_reference,
            c.CMARK_NODE_NONE => .none,
            // Extension node types are assigned at registration, so they are runtime values.
            else => if (t == c.CMARK_NODE_TABLE)
                .table
            else if (t == c.CMARK_NODE_TABLE_ROW)
                .table_row
            else if (t == c.CMARK_NODE_TABLE_CELL)
                .table_cell
            else if (t == c.CMARK_NODE_STRIKETHROUGH)
                .strikethrough
            else
                .unknown,
        };
    }

    pub fn firstChild(self: Node) ?Node {
        return .{ .raw = c.cmark_node_first_child(self.raw) orelse return null };
    }

    pub fn next(self: Node) ?Node {
        return .{ .raw = c.cmark_node_next(self.raw) orelse return null };
    }

    /// The node's literal content (text, code, HTML, fence info is separate), or null for
    /// non-leaf nodes. Valid UTF-8 (VALIDATE_UTF8). Borrows the arena.
    pub fn literal(self: Node) ?[]const u8 {
        assertAllocScope(); // may allocate (`cmark_chunk_to_cstr`)
        const ptr = c.cmark_node_get_literal(self.raw) orelse return null;
        return std.mem.span(ptr);
    }

    /// A custom inline's `on_enter` marker (the math extension stores `$`, `$`` or `$$`), else
    /// null. Borrows the arena.
    pub fn onEnter(self: Node) ?[]const u8 {
        const ptr = c.cmark_node_get_on_enter(self.raw) orelse return null;
        return std.mem.span(ptr);
    }

    /// The node's string content (`cmark_node_set_string_content`); the math extension keeps the
    /// TeX there because a custom inline has no literal. Borrows the arena.
    pub fn stringContent(self: Node) []const u8 {
        const ptr = c.cmark_node_get_string_content(self.raw) orelse return "";
        return std.mem.span(ptr);
    }

    /// Block sourcepos, 1-based lines and byte columns; zeroes when unset. Only block-level
    /// sourcepos is reliable (DESIGN §4.2).
    pub fn sourcepos(self: Node) SourcePos {
        return .{
            .start_line = @intCast(c.cmark_node_get_start_line(self.raw)),
            .start_column = @intCast(c.cmark_node_get_start_column(self.raw)),
            .end_line = @intCast(c.cmark_node_get_end_line(self.raw)),
            .end_column = @intCast(c.cmark_node_get_end_column(self.raw)),
        };
    }

    pub fn headingLevel(self: Node) u8 {
        assert(self.kind() == .heading);
        const level = c.cmark_node_get_heading_level(self.raw);
        assert(level >= 1 and level <= 6);
        return @intCast(level);
    }

    /// Table node: number of columns.
    pub fn tableColumns(self: Node) u16 {
        assert(self.kind() == .table);
        return c.cmark_gfm_extensions_get_table_columns(self.raw);
    }

    /// Table node: one alignment per column: 0 (none), 'l', 'c' or 'r'. Borrows the arena.
    pub fn tableAlignments(self: Node) []const u8 {
        assert(self.kind() == .table);
        const ptr = c.cmark_gfm_extensions_get_table_alignments(self.raw) orelse return &.{};
        return ptr[0..self.tableColumns()];
    }

    /// Table-row node: whether it is the header row.
    pub fn tableRowIsHeader(self: Node) bool {
        assert(self.kind() == .table_row);
        return c.cmark_gfm_extensions_get_table_row_is_header(self.raw) != 0;
    }

    /// Item node: whether the tasklist extension claimed it (`- [ ] …`). The type string is a
    /// static C string ("tasklist" for task items, "item" otherwise): no allocation.
    pub fn isTaskItem(self: Node) bool {
        assert(self.kind() == .item);
        const name = c.cmark_node_get_type_string(self.raw) orelse return false;
        return std.mem.eql(u8, std.mem.span(name), "tasklist");
    }

    /// Item node of a task list: whether its checkbox is checked.
    pub fn tasklistChecked(self: Node) bool {
        assert(self.kind() == .item);
        return c.cmark_gfm_extensions_get_tasklist_item_checked(self.raw);
    }

    /// Link/image node: the (resolved, unescaped) destination. Borrows the arena.
    pub fn url(self: Node) []const u8 {
        assertAllocScope(); // may allocate (`cmark_chunk_to_cstr`)
        const ptr = c.cmark_node_get_url(self.raw) orelse return "";
        return std.mem.span(ptr);
    }

    /// Link/image node: the title, or empty. Borrows the arena.
    pub fn title(self: Node) []const u8 {
        assertAllocScope(); // may allocate (`cmark_chunk_to_cstr`)
        const ptr = c.cmark_node_get_title(self.raw) orelse return "";
        return std.mem.span(ptr);
    }

    /// Code-block node: the fence info string (empty for indented code). Borrows the arena.
    pub fn fenceInfo(self: Node) []const u8 {
        assert(self.kind() == .code_block);
        assertAllocScope(); // `cmark_chunk_to_cstr` too (the info chunk is owned today, so it doesn't allocate)
        const ptr = c.cmark_node_get_fence_info(self.raw) orelse return "";
        return std.mem.span(ptr);
    }

    /// List node: start ordinal, tightness, ordered/bullet, delimiter.
    pub fn listInfo(self: Node) ListInfo {
        assert(self.kind() == .list);
        const ordered = c.cmark_node_get_list_type(self.raw) == c.CMARK_ORDERED_LIST;
        const delim: u8 = switch (c.cmark_node_get_list_delim(self.raw)) {
            c.CMARK_PERIOD_DELIM => '.',
            c.CMARK_PAREN_DELIM => ')',
            else => 0,
        };
        return .{
            .start = @intCast(@max(0, c.cmark_node_get_list_start(self.raw))),
            .tight = c.cmark_node_get_list_tight(self.raw) != 0,
            .ordered = ordered,
            .delim = delim,
        };
    }
};

pub const ListInfo = struct {
    start: u32,
    tight: bool,
    ordered: bool,
    delim: u8,
};

pub const Kind = enum {
    document,
    block_quote,
    list,
    item,
    code_block,
    html_block,
    custom_block,
    paragraph,
    heading,
    thematic_break,
    footnote_definition,
    text,
    soft_break,
    hard_break,
    code,
    html_inline,
    custom_inline,
    emph,
    strong,
    link,
    image,
    footnote_reference,
    table,
    table_row,
    table_cell,
    strikethrough,
    none,
    /// A node type this wrapper doesn't know (a future extension): the bridge degrades it.
    unknown,
};

pub const SourcePos = struct {
    start_line: u32,
    start_column: u32,
    end_line: u32,
    end_column: u32,
};

/// A parsed document: the root node plus the arena its tree lives in.
pub const Tree = struct {
    root: Node,
    arena: *BoundedArena,
    /// The parse's link reference definitions (`mdr_refs`), in the arena.
    definitions: Definitions = .{},

    /// Pre-order walker (ENTER/EXIT events). Allocates one small iterator block in the arena.
    pub fn iterator(self: Tree) error{ArenaCapacity}!Iterator {
        return Iterator.init(self.arena, self.root);
    }

    /// cmark-gfm's own HTML for this tree, with the attached extensions' renderers: the oracle
    /// of the spec structure tests (DESIGN §16). Raw HTML is passed through (`UNSAFE`), as our
    /// IR keeps it; no `data-sourcepos`. The string lives in the tree's arena. Dev/test only:
    /// `mdr` never calls it, so the linker drops cmark's renderer.
    pub fn renderHtml(self: Tree) error{ArenaCapacity}![]const u8 {
        enter(self.arena);
        defer leave();
        var scope: JmpScope = .{};
        scope.arm();
        defer scope.end();
        if (setjmp(&scope.env) != 0) return error.ArenaCapacity;
        const mem = @constCast(&arena_mem);
        var list: ?*c.cmark_llist = null;
        for (extension_names) |name| {
            const ext = c.cmark_find_syntax_extension(name) orelse unreachable; // parse registered them
            list = c.cmark_llist_append(mem, list, ext);
        }
        const render_options = (options & ~c.CMARK_OPT_SOURCEPOS) | c.CMARK_OPT_UNSAFE;
        const html = c.cmark_render_html_with_mem(self.root.raw, render_options, list, mem) orelse
            return error.ArenaCapacity;
        return std.mem.span(html);
    }
};

pub const Iterator = struct {
    raw: *c.cmark_iter,

    pub const Step = struct {
        event: enum { enter, exit },
        node: Node,
    };

    pub fn init(arena: *BoundedArena, root: Node) error{ArenaCapacity}!Iterator {
        // Reuse an active arena/scope (e.g. the bridge walk) instead of nesting a new one.
        const nested = current_arena != null;
        if (!nested) enter(arena);
        defer if (!nested) leave();
        var scope: JmpScope = .{};
        const scoped = current_jmp != null;
        if (!scoped) scope.arm();
        defer if (!scoped) scope.end();
        // setjmp in this frame (see JmpScope); iter_new writes through a null calloc too.
        if (!scoped and setjmp(&scope.env) != 0) return error.ArenaCapacity;
        const raw = c.cmark_iter_new(root.raw) orelse return error.ArenaCapacity;
        return .{ .raw = raw };
    }

    /// The next event, or null when the walk is done.
    pub fn next(self: Iterator) ?Step {
        const event = c.cmark_iter_next(self.raw);
        return switch (event) {
            // After ENTER/EXIT the iterator's node is non-null (cmark's contract).
            c.CMARK_EVENT_ENTER => .{ .event = .enter, .node = .{ .raw = c.cmark_iter_get_node(self.raw).? } },
            c.CMARK_EVENT_EXIT => .{ .event = .exit, .node = .{ .raw = c.cmark_iter_get_node(self.raw).? } },
            else => null, // CMARK_EVENT_DONE (and NONE before the first next: never returned)
        };
    }

    pub fn deinit(self: Iterator) void {
        c.cmark_iter_free(self.raw); // mem->free is a no-op; safe outside enter/leave
    }
};

/// Parses `source` (whole document) into a tree in `arena`. The arena must be empty or reset
/// since the last parse whose tree is still wanted: trees borrow it. `error.ArenaCapacity`
/// means the document is too complex for `limits.parse_arena_bytes` (the fault model): show
/// it to the user; the arena is left as-is and reusable. Register extensions once at startup
/// before calling this from workers (`registerExtensions`).
pub fn parse(io: std.Io, arena: *BoundedArena, source: []const u8) error{ArenaCapacity}!Tree {
    assert(source.len <= limits.doc_bytes_max); // the loader refuses larger files
    registerExtensions(); // idempotent; startup has usually done it already
    parse_mutex.lockUncancelable(io);
    defer parse_mutex.unlock(io); // after `scope.end` and `leave` (defers run in reverse)
    enter(arena);
    defer leave();
    var scope: JmpScope = .{};
    scope.arm();
    defer scope.end();
    // setjmp in this frame (see JmpScope): an exhausted arena jumps back here. The jump path
    // reads no local written after setjmp, so the non-volatile locals are safe.
    if (setjmp(&scope.env) != 0) return error.ArenaCapacity;
    const parser = c.cmark_parser_new_with_mem(options, @constCast(&arena_mem)) orelse return error.ArenaCapacity;
    defer c.cmark_parser_free(parser); // frees through our mem: no-ops (skipped on the jump path)
    for (extension_names) |name| {
        const ext = c.cmark_find_syntax_extension(name) orelse unreachable; // registered above
        if (c.cmark_parser_attach_syntax_extension(parser, ext) == 0) return error.ArenaCapacity;
    }
    c.cmark_parser_feed(parser, source.ptr, source.len);
    var definitions: Definitions = .{};
    definitions_out = &definitions;
    defer definitions_out = null;
    const root = c.cmark_parser_finish(parser) orelse return error.ArenaCapacity;
    return .{ .root = .{ .raw = root }, .arena = arena, .definitions = definitions };
}

// --- tests --------------------------------------------------------------------------------

const testing = std.testing;

test "arena mem: calloc zeroes, realloc grows and preserves, free is a no-op" {
    var arena = try BoundedArena.init(64 * 1024);
    defer arena.deinit();
    enter(&arena);
    defer leave();

    const p = callocCallback(3, 8).?;
    const bytes: [*]u8 = @ptrCast(p);
    try testing.expectEqualSlices(u8, &std.mem.zeroes([24]u8), bytes[0..24]);
    try testing.expect(std.mem.Alignment.@"16".check(@intFromPtr(p)));
    @memcpy(bytes[0..24], "abcdefghijklmnopqrstuvwx");

    const grown = reallocCallback(p, 100).?;
    const grown_bytes: [*]u8 = @ptrCast(grown);
    try testing.expectEqualSlices(u8, "abcdefghijklmnopqrstuvwx", grown_bytes[0..24]);
    try testing.expect(std.mem.Alignment.@"16".check(@intFromPtr(grown)));
    // The old block is dead but intact (the arena reclaims on reset, not on free).
    try testing.expectEqualSlices(u8, "abcdefghijklmnopqrstuvwx", bytes[0..24]);

    const shrunk = reallocCallback(grown, 4).?;
    try testing.expectEqualSlices(u8, "abcd", (@as([*]u8, @ptrCast(shrunk)))[0..4]);

    freeCallback(shrunk);
    try testing.expectEqualSlices(u8, "abcd", (@as([*]u8, @ptrCast(shrunk)))[0..4]);

    // realloc(NULL, n) behaves like malloc (no zeroing requirement).
    const fresh = reallocCallback(null, 8).?;
    try testing.expect(fresh != p);
}

test "arena mem: overflow and exhaustion return null and leave the arena unchanged" {
    var arena = try BoundedArena.init(std.heap.pageSize());
    defer arena.deinit();
    enter(&arena);
    defer leave();
    try testing.expect(callocCallback(std.math.maxInt(usize), 2) == null);
    try testing.expect(callocCallback(2, std.math.maxInt(usize)) == null);
    const used = arena.usedBytes();
    _ = try arena.alloc(arena.capacityBytes() - used, .@"1"); // fill exactly to the end
    try testing.expect(callocCallback(1, 1) == null);
    try testing.expect(reallocCallback(null, 1) == null);
    try testing.expectEqual(arena.capacityBytes(), arena.usedBytes());
}

test "arena mem: random realloc sequences match a reference model" {
    var arena = try BoundedArena.init(1 << 20);
    defer arena.deinit();
    enter(&arena);
    defer leave();
    var prng: std.Random.DefaultPrng = .init(0x636d61726b); // fixed seed: reproducible
    const random = prng.random();
    const Model = struct { ptr: ?[*]u8, bytes: std.ArrayList(u8) };
    var models: [16]Model = undefined;
    for (&models) |*model| model.* = .{ .ptr = null, .bytes = .empty };
    defer for (&models) |*model| model.bytes.deinit(testing.allocator);
    for (0..2000) |_| {
        const i = random.uintLessThan(usize, models.len);
        const model = &models[i];
        const new_size = random.uintLessThan(usize, 512);
        const ptr = reallocCallback(model.ptr, new_size).?;
        const bytes: [*]u8 = @ptrCast(ptr);
        const keep = @min(model.bytes.items.len, new_size);
        try testing.expectEqualSlices(u8, model.bytes.items[0..keep], bytes[0..keep]);
        // Fill the new block with a recognisable pattern and update the model.
        for (bytes[0..new_size], 0..) |*byte, j| byte.* = @truncate(j *% 31 +% i);
        model.bytes.clearRetainingCapacity();
        try model.bytes.appendSlice(testing.allocator, bytes[0..new_size]);
        model.ptr = @ptrCast(ptr);
    }
}

test "version matches the pinned tarball" {
    try testing.expectEqualStrings("0.29.0.gfm.14", version_string);
}

test "parse: GFM extensions produce their node types" {
    var arena = try BoundedArena.init(1 << 20);
    defer arena.deinit();
    const source =
        \\# Heading
        \\
        \\| a | b |
        \\| :-- | --: |
        \\| 1 | 2 |
        \\
        \\~~struck~~ and www.example.com and [link](https://example.com)
        \\
        \\- [ ] todo
        \\- [x] done
        \\
        \\Text with a footnote[^1].
        \\
        \\[^1]: the note
    ;
    const tree = try parse(testing.io, &arena, source);
    var counts = std.EnumArray(Kind, u32).initFill(0);
    var iter = try tree.iterator();
    defer iter.deinit();
    var table: ?Node = null;
    var header_row: ?Node = null;
    var items: [2]?Node = .{ null, null };
    var item_count: usize = 0;
    while (iter.next()) |step| {
        if (step.event != .enter) continue;
        counts.set(step.node.kind(), counts.get(step.node.kind()) + 1);
        switch (step.node.kind()) {
            .table => table = step.node,
            .table_row => if (header_row == null) {
                header_row = step.node;
            },
            .item => {
                if (item_count < items.len) items[item_count] = step.node;
                item_count += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(u32, 1), counts.get(.heading));
    try testing.expectEqual(@as(u32, 1), counts.get(.table));
    try testing.expectEqual(@as(u32, 2), counts.get(.table_row));
    try testing.expectEqual(@as(u32, 4), counts.get(.table_cell));
    try testing.expectEqual(@as(u32, 1), counts.get(.strikethrough));
    try testing.expectEqual(@as(u32, 2), counts.get(.link)); // explicit link + autolink
    try testing.expectEqual(@as(u32, 1), counts.get(.footnote_reference));
    try testing.expectEqual(@as(u32, 1), counts.get(.footnote_definition));
    try testing.expectEqual(@as(u32, 0), counts.get(.unknown));
    try testing.expectEqual(@as(u32, 0), counts.get(.none));

    try testing.expectEqual(@as(u16, 2), table.?.tableColumns());
    try testing.expectEqualSlices(u8, &.{ 'l', 'r' }, table.?.tableAlignments());
    try testing.expect(header_row.?.tableRowIsHeader());
    try testing.expect(!items[0].?.tasklistChecked());
    try testing.expect(items[1].?.tasklistChecked());
}

test "parse: sourcepos is set on blocks, literals are valid UTF-8 even on malformed input" {
    var arena = try BoundedArena.init(1 << 20);
    defer arena.deinit();
    const tree = try parse(testing.io, &arena, "first paragraph\n\nsecond \xFF\xFE paragraph\n");
    var iter = try tree.iterator();
    defer iter.deinit();
    // `literal` may allocate: the walk runs in an arena + jump scope, as the bridge's does.
    enter(&arena);
    defer leave();
    var scope: JmpScope = .{};
    scope.arm();
    defer scope.end();
    if (setjmp(&scope.env) != 0) return error.ArenaCapacity;
    var paragraphs: u32 = 0;
    while (iter.next()) |step| {
        if (step.event != .enter) continue;
        if (step.node.kind() == .paragraph) {
            paragraphs += 1;
            const pos = step.node.sourcepos();
            try testing.expect(pos.start_line > 0 and pos.end_line >= pos.start_line);
            try testing.expect(pos.start_column > 0 and pos.end_column > 0);
        }
        if (step.node.literal()) |literal| {
            _ = try std.unicode.utf8CountCodepoints(literal); // errors on any malformed sequence
        }
    }
    try testing.expectEqual(@as(u32, 2), paragraphs);
    // The malformed bytes became U+FFFD.
    const second = tree.root.firstChild().?.next().?;
    const text = second.firstChild().?;
    try testing.expect(std.mem.indexOf(u8, text.literal().?, "\u{FFFD}") != null);
}

test "parse: parallel parses don't corrupt each other (cmark's global inline tables)" {
    // M2 review: without `parse_mutex`, 4 threads got 6 482 of 12 000 parses wrong.
    registerExtensions(); // before the threads (cmark's registry isn't thread-safe)
    const line = "a ~~b~~ c ~~d~~ e ~~f~~ g ~~h~~\n";
    const source = comptime blk: { // one paragraph, 160 strikethroughs (`**` is gone in 0.17)
        var text: []const u8 = "";
        for (0..40) |_| text = text ++ line;
        break :blk text;
    };
    const Racer = struct {
        wrong: u32 = 0,
        fn run(racer: *@This()) void {
            var arena = BoundedArena.init(1 << 20) catch return;
            defer arena.deinit();
            for (0..200) |_| {
                arena.reset(0);
                const tree = parse(testing.io, &arena, source) catch return;
                var iter = tree.iterator() catch return;
                defer iter.deinit();
                var count: u32 = 0;
                while (iter.next()) |step| {
                    if (step.event == .enter and step.node.kind() == .strikethrough) count += 1;
                }
                if (count != 160) racer.wrong += 1;
            }
        }
    };
    var racers: [4]Racer = @splat(.{});
    var threads: [4]std.Thread = undefined;
    for (&threads, &racers) |*t, *r| t.* = try std.Thread.spawn(.{}, Racer.run, .{r});
    for (threads) |t| t.join();
    for (racers) |r| try testing.expectEqual(@as(u32, 0), r.wrong);
}

test "parse: deep nesting walks without recursion limits" {
    var arena = try BoundedArena.init(8 << 20);
    defer arena.deinit();
    // 2 000 nested blockquotes: a recursive walker would overflow the stack.
    const depth = 2000;
    const source = try testing.allocator.alloc(u8, depth * 2 + 2);
    defer testing.allocator.free(source);
    for (0..depth) |i| {
        source[i * 2] = '>';
        source[i * 2 + 1] = ' ';
    }
    source[depth * 2] = 'x';
    source[depth * 2 + 1] = '\n';
    const tree = try parse(testing.io, &arena, source);
    var iter = try tree.iterator();
    defer iter.deinit();
    var quotes: u32 = 0;
    while (iter.next()) |step| {
        if (step.event == .enter and step.node.kind() == .block_quote) quotes += 1;
    }
    try testing.expectEqual(@as(u32, depth), quotes);
}

test "parse: arena exhaustion is a clean error, not a crash (longjmp fault model)" {
    // A 1 MiB of 3-byte paragraphs expands ~165x (zig build bench probes): far past this
    // arena. cmark never checks its allocator, so the wrapper must longjmp out and report
    // the limit. (Pipe rows without a header row are NOT a table: they stay compact.)
    var arena = try BoundedArena.init(256 * 1024);
    defer arena.deinit();
    const source = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(source);
    const unit = "a\n\n";
    for (0..source.len / unit.len) |i| @memcpy(source[i * unit.len ..][0..unit.len], unit);
    try testing.expectError(error.ArenaCapacity, parse(testing.io, &arena, source));
    // The thread-local is cleared: a fresh parse on a big arena still works afterwards.
    var big = try BoundedArena.init(64 << 20);
    defer big.deinit();
    const tree = try parse(testing.io, &big, "# still works\n");
    try testing.expectEqual(Kind.heading, tree.root.firstChild().?.kind());
}

test "iterator: exhaustion on a spent arena is a clean error" {
    var arena = try BoundedArena.init(std.heap.pageSize());
    defer arena.deinit();
    const tree = try parse(testing.io, &arena, "x\n");
    _ = try arena.alloc(arena.capacityBytes() - arena.usedBytes(), .@"1"); // spend the rest
    try testing.expectError(error.ArenaCapacity, tree.iterator());
}

test "parse: two parses reuse the arena after reset" {
    var arena = try BoundedArena.init(1 << 20);
    defer arena.deinit();
    const first = try parse(testing.io, &arena, "# one\n");
    const first_used = arena.usedBytes();
    try testing.expect(first_used > 0);
    try testing.expectEqual(@as(u8, 1), first.root.firstChild().?.headingLevel());
    arena.reset(std.math.maxInt(usize));
    const second = try parse(testing.io, &arena, "## two\n");
    try testing.expectEqual(@as(u8, 2), second.root.firstChild().?.headingLevel());
    // Warm pages: the second parse costs no new commits (used stays in the same ballpark).
    try testing.expect(arena.usedBytes() <= first_used * 2);
}
