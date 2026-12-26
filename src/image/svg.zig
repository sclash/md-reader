//! SVG decode (ADR-013): a bounded pre-scan, then the vendored lunasvg renders RGBA8. The only
//! importer of `c_lunasvg`.
//!
//! `prepare` walks the XML before lunasvg sees a byte: it enforces `limits.image_svg_*` (encoded
//! bytes, element depth, element count, text characters, `<use>` graph depth and cycles) and drops
//! the two things lunasvg cannot honour — an element carrying `filter` (shields' blurred shadow
//! copies draw sharp otherwise) and an `<image>` whose `href` is not a `data:` URL (an embedded
//! SVG must not read local files). The result is a copy of the input; the caps apply to the whole
//! input, dropped subtrees included.
//!
//! Fault model: arbitrary bytes are safe. No `<svg>` root is `Unsupported`; a cap, malformed XML,
//! a use cycle, or a failed lunasvg parse is `DecodeFailed`; a declared area past the hard pixel
//! cap is `TooManyPixels`, refused before a pixel is allocated. The render happens at the target
//! size directly (scaled by the matrix), so one allocation of `width × height × 4` is all the
//! bitmap costs; lunasvg's own parse allocations are the flagged C++ exception (ADR-005).
//!
//! Fonts: `registerFont` adds a face as lunasvg's empty-family fallback (any family list that
//! finds nothing reaches it). Called once from `Session.init` before the workers start and, on a
//! live font-stack reload, from the UI thread when the face path changes (`Session` skips an
//! unchanged path). `font_registered` is atomic so image workers' pre-scan sees it safely.
//! Vendor limitation: lunasvg's face cache is append-only (plutovg's font cache prepends every
//! registered face and never frees one), so each distinct registered path keeps one loaded face
//! for the rest of the process; a same-path reload is skipped, a changed path adds one entry.
//!
//! Back-of-envelope: a shields badge (≈1.5 KiB, 88×20) pre-scans in ≈10 µs, lunasvg parses it in
//! ≈0.1–0.3 ms and renders 7 KB in ≈0.05–0.15 ms, all on an image worker (never the frame loop).
//! The worst accepted input is 4 MiB with 65 536 elements: a 4 MiB copy, ≤ 4 MiB of id/use
//! metadata (ids only for elements that carry one), and one `width × height × 4` bitmap ≤ 256 MiB,
//! the same cap as every other image.
const std = @import("std");
const limits = @import("limits");
const c = @import("c_lunasvg");
const bitmap = @import("bitmap.zig");

const assert = std.debug.assert;

pub const Error = bitmap.Error;
pub const Dims = bitmap.Dims;
pub const Bitmap = bitmap.Bitmap;

/// `lunasvg_version()`: 3.5.0 is `3 * 10000 + 5 * 100 + 0`.
pub const version_expected: c_int = 30500;

/// Whether a face is in lunasvg's cache. Written once (false → true) by `registerFont`, which can
/// run at startup or on a live font-stack reload while image workers decode; image workers read it
/// with acquire, so the access is race-free. It guards a vendored bug: lunasvg's font cache calls
/// `bsearch` on a null array when an SVG with `<text>` is laid out before any face is added, which
/// aborts under a null check. Until a face is registered the pre-scan drops text elements, so
/// shapes still render and nothing crashes.
var font_registered: std.atomic.Value(bool) = .init(false);

/// Registers `path` as lunasvg's fallback face. Returns false when the file cannot be read.
/// Never called on the frame loop: at startup, on a live font-stack reload (UI thread) and in
/// tests. Callers that may repeat a path (`Session.registerSvgFont`) skip an unchanged one because
/// lunasvg's face cache is append-only.
pub fn registerFont(path: []const u8) bool {
    if (path.len == 0) return false;
    const registered = c.mdr_svg_add_font_face(path.ptr, path.len);
    if (registered) font_registered.store(true, .release);
    return registered;
}

/// Whether `encoded` starts (after an optional BOM, XML declaration, comments and doctype) with an
/// `<svg>` root. This is how `decode.zig` routes bytes to this module; stb never sees them.
pub fn sniff(encoded: []const u8) bool {
    var i: usize = 0;
    if (std.mem.startsWith(u8, encoded, "\xEF\xBB\xBF")) i = 3;
    skipMisc(encoded, &i) catch return false;
    if (i >= encoded.len or encoded[i] != '<') return false;
    const tag_end = findTagEnd(encoded, i + 1) orelse return false;
    var name_end = i + 1;
    while (name_end < tag_end and !isSpace(encoded[name_end]) and encoded[name_end] != '/' and encoded[name_end] != '>') name_end += 1;
    const name = encoded[i + 1 .. name_end];
    return name.len > 0 and (std.mem.eql(u8, name, "svg") or std.mem.endsWith(u8, name, ":svg"));
}

/// The intrinsic size without rendering (the reserved box). `allocator` owns the pre-scan copy.
pub fn info(allocator: std.mem.Allocator, encoded: []const u8) Error!Dims {
    var prepared = try prepare(allocator, encoded);
    defer prepared.deinit();
    const document = c.mdr_svg_load(prepared.bytes.ptr, prepared.bytes.len) orelse return error.DecodeFailed;
    defer c.mdr_svg_destroy(document);
    return intrinsic(document);
}

/// Decodes with the process limits (`src/limits.zig`): at most `image_pixels_max` pixels, and an
/// intrinsic area past `pixels_hard_max` is refused like stb's declared size.
pub fn decode(allocator: std.mem.Allocator, encoded: []const u8) Error!Bitmap {
    return decodeLimited(allocator, encoded, limits.image_pixels_max, bitmap.pixels_hard_max);
}

/// `pixels_max`: the largest accepted area, rendered scaled down to fit. `hard_max`: the largest
/// intrinsic area accepted at all (tests pass small values to exercise both paths cheaply).
pub fn decodeLimited(
    allocator: std.mem.Allocator,
    encoded: []const u8,
    pixels_max: u64,
    hard_max: u64,
) Error!Bitmap {
    assert(pixels_max >= 1 and pixels_max <= hard_max);
    var prepared = try prepare(allocator, encoded);
    defer prepared.deinit();
    const document = c.mdr_svg_load(prepared.bytes.ptr, prepared.bytes.len) orelse return error.DecodeFailed;
    defer c.mdr_svg_destroy(document);
    const full = try intrinsic(document);
    if (bitmap.area(full) > hard_max) return error.TooManyPixels;
    const target = fit(full, pixels_max);
    assert(bitmap.area(target) >= 1 and bitmap.area(target) <= pixels_max);
    const pixels = allocator.alloc(u8, try bytesFor(target)) catch return error.OutOfMemory;
    errdefer allocator.free(pixels);
    if (!c.mdr_svg_render(document, @intCast(target.width), @intCast(target.height), pixels.ptr)) return error.DecodeFailed;
    return .{ .width = target.width, .height = target.height, .pixels = pixels };
}

const Prepared = struct {
    /// The allocation to free; `bytes` is `allocation[0..out_len]`.
    allocation: []u8,
    bytes: []u8,
    allocator: std.mem.Allocator,

    fn deinit(prepared: *Prepared) void {
        prepared.allocator.free(prepared.allocation);
        prepared.* = undefined;
    }
};

/// The caps and the sanitised XML. Always returns a copy, so the caller can free the encoded bytes
/// while lunasvg still holds the string it parsed.
fn prepare(allocator: std.mem.Allocator, encoded: []const u8) Error!Prepared {
    if (encoded.len == 0) return error.Unsupported;
    if (!sniff(encoded)) return error.Unsupported;
    if (encoded.len > limits.image_svg_bytes_max) return error.DecodeFailed;
    const allocation = allocator.alloc(u8, encoded.len) catch return error.OutOfMemory;
    errdefer allocator.free(allocation);
    var scanner: Scanner = .{ .input = encoded, .out = allocation, .allocator = allocator };
    defer scanner.deinit();
    try scanner.run();
    return .{ .allocation = allocation, .bytes = allocation[0..scanner.out_len], .allocator = allocator };
}

fn intrinsic(document: *const c.mdr_svg_document) Error!Dims {
    const width_pt = c.mdr_svg_width(document);
    const height_pt = c.mdr_svg_height(document);
    if (!std.math.isFinite(width_pt) or !std.math.isFinite(height_pt)) return error.DecodeFailed;
    if (width_pt <= 0 or height_pt <= 0) return error.DecodeFailed;
    const width = std.math.ceil(width_pt);
    const height = std.math.ceil(height_pt);
    // `@intFromFloat` would trap past u32; a 4 G px side is a broken document, not a bitmap.
    if (width >= @as(f32, @floatFromInt(std.math.maxInt(u32)))) return error.TooManyPixels;
    if (height >= @as(f32, @floatFromInt(std.math.maxInt(u32)))) return error.TooManyPixels;
    const dims: Dims = .{ .width = @intFromFloat(width), .height = @intFromFloat(height) };
    if (dims.width == 0 or dims.height == 0) return error.DecodeFailed;
    if (bitmap.area(dims) > bitmap.pixels_hard_max) return error.TooManyPixels;
    return dims;
}

/// The largest bitmap with `full`'s aspect ratio whose area fits `pixels_max`.
fn fit(full: Dims, pixels_max: u64) Dims {
    const full_area = bitmap.area(full);
    if (full_area <= pixels_max) return full;
    const scale = std.math.sqrt(@as(f64, @floatFromInt(pixels_max)) / @as(f64, @floatFromInt(full_area)));
    var width: u64 = @intFromFloat(@max(1.0, @floor(@as(f64, @floatFromInt(full.width)) * scale)));
    var height: u64 = @intFromFloat(@max(1.0, @floor(@as(f64, @floatFromInt(full.height)) * scale)));
    width = @min(width, full.width);
    height = @min(height, full.height);
    while (width * height > pixels_max) {
        if (width >= height) width -= 1 else height -= 1;
        if (width == 0 or height == 0) return .{ .width = 1, .height = 1 };
    }
    return .{ .width = @intCast(width), .height = @intCast(height) };
}

fn bytesFor(dims: Dims) Error!usize {
    const pixels = bitmap.area(dims);
    const bytes = std.math.mul(u64, pixels, 4) catch return error.TooManyPixels;
    return std.math.cast(usize, bytes) orelse error.TooManyPixels;
}

const StackEntry = struct {
    /// The `id` attribute of this element, a slice of the input, or null.
    id: ?[]const u8,
    /// `uses.items.len` when the element opened; on close, its subtree's references end here.
    uses_start: u32,
};

const Id = struct {
    name: []const u8,
    uses_start: u32,
    uses_end: u32,
};

const Scanner = struct {
    input: []const u8,
    out: []u8,
    out_len: usize = 0,
    allocator: std.mem.Allocator,
    depth: u32 = 0,
    elements: u32 = 0,
    text_chars: u64 = 0,
    /// Depth of the filtered/external element being dropped; 0 when rendering everything.
    drop_at: u32 = 0,
    stack: [limits.image_svg_depth_max]StackEntry = undefined,
    stack_len: u32 = 0,
    ids: std.ArrayListUnmanaged(Id) = .empty,
    /// Each `<use>`'s target id (the part after `#`), in document order.
    uses: std.ArrayListUnmanaged([]const u8) = .empty,

    fn deinit(scanner: *Scanner) void {
        scanner.ids.deinit(scanner.allocator);
        scanner.uses.deinit(scanner.allocator);
    }

    fn run(scanner: *Scanner) Error!void {
        var i: usize = 0;
        while (i < scanner.input.len) {
            if (scanner.input[i] != '<') {
                const end = findFrom(scanner.input, i, "<") orelse scanner.input.len;
                const text = scanner.input[i..end];
                try scanner.countText(text);
                if (scanner.drop_at == 0) scanner.copy(text);
                i = end;
                continue;
            }
            const rest = scanner.input[i..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                const end = findFrom(scanner.input, i + 4, "-->") orelse return error.DecodeFailed;
                if (scanner.drop_at == 0) scanner.copy(scanner.input[i .. end + 3]);
                i = end + 3;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                const end = findFrom(scanner.input, i + 9, "]]>") orelse return error.DecodeFailed;
                try scanner.countText(scanner.input[i + 9 .. end]);
                if (scanner.drop_at == 0) scanner.copy(scanner.input[i .. end + 3]);
                i = end + 3;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<?")) {
                const end = findFrom(scanner.input, i + 2, "?>") orelse return error.DecodeFailed;
                if (scanner.drop_at == 0) scanner.copy(scanner.input[i .. end + 2]);
                i = end + 2;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<!")) {
                const end = try miscEnd(scanner.input, i);
                if (scanner.drop_at == 0) scanner.copy(scanner.input[i .. end + 1]);
                i = end + 1;
                continue;
            }
            const tag_end = findTagEnd(scanner.input, i + 1) orelse return error.DecodeFailed;
            if (i + 1 < scanner.input.len and scanner.input[i + 1] == '/') {
                try scanner.endTag(i, tag_end);
            } else {
                var name_end = i + 1;
                while (name_end < tag_end and !isSpace(scanner.input[name_end]) and scanner.input[name_end] != '/' and scanner.input[name_end] != '>') name_end += 1;
                var before_end = tag_end;
                while (before_end > i + 1 and isSpace(scanner.input[before_end - 1])) before_end -= 1;
                const self_closing = before_end > i + 1 and scanner.input[before_end - 1] == '/';
                try scanner.startTag(i, tag_end, name_end, scanner.input[i + 1 .. name_end], self_closing);
            }
            i = tag_end + 1;
        }
        if (scanner.depth != 0 or scanner.drop_at != 0) return error.DecodeFailed;
        if (scanner.elements == 0) return error.Unsupported;
        try scanner.checkUseGraph();
    }

    fn startTag(
        scanner: *Scanner,
        start: usize,
        tag_end: usize,
        name_end: usize,
        name: []const u8,
        self_closing: bool,
    ) Error!void {
        scanner.depth += 1;
        if (scanner.depth > limits.image_svg_depth_max) return error.DecodeFailed;
        scanner.elements += 1;
        if (scanner.elements > limits.image_svg_elements_max) return error.DecodeFailed;
        if (scanner.elements == 1 and scanner.depth == 1 and !std.mem.eql(u8, name, "svg") and !std.mem.endsWith(u8, name, ":svg")) {
            return error.Unsupported;
        }
        if (scanner.drop_at != 0) {
            if (self_closing) scanner.depth -= 1;
            return;
        }
        const attrs = try parseAttrs(scanner.input, name_end, tag_end);
        if (shouldDrop(name, attrs)) {
            if (self_closing) {
                scanner.depth -= 1;
                return;
            }
            scanner.drop_at = scanner.depth;
            return;
        }
        scanner.copy(scanner.input[start .. tag_end + 1]);
        if (scanner.stack_len >= limits.image_svg_depth_max) return error.DecodeFailed;
        scanner.stack[scanner.stack_len] = .{
            .id = attrs.id,
            .uses_start = std.math.cast(u32, scanner.uses.items.len) orelse return error.DecodeFailed,
        };
        scanner.stack_len += 1;
        if (std.mem.eql(u8, name, "use")) {
            if (attrs.href) |href| {
                if (href.len > 1 and href[0] == '#') {
                    if (scanner.uses.items.len >= limits.image_svg_use_refs_max) return error.DecodeFailed;
                    scanner.uses.append(scanner.allocator, href[1..]) catch return error.OutOfMemory;
                }
            }
        }
        if (self_closing) {
            try scanner.finishElement();
            scanner.depth -= 1;
        }
    }

    fn endTag(scanner: *Scanner, start: usize, tag_end: usize) Error!void {
        if (scanner.depth == 0) return;
        if (scanner.drop_at == 0) scanner.copy(scanner.input[start .. tag_end + 1]);
        scanner.depth -= 1;
        if (scanner.drop_at != 0) {
            if (scanner.depth < scanner.drop_at) scanner.drop_at = 0;
            return;
        }
        try scanner.finishElement();
    }

    fn finishElement(scanner: *Scanner) Error!void {
        if (scanner.stack_len == 0) return;
        scanner.stack_len -= 1;
        const entry = scanner.stack[scanner.stack_len];
        if (entry.id) |name| {
            const end = std.math.cast(u32, scanner.uses.items.len) orelse return error.DecodeFailed;
            scanner.ids.append(scanner.allocator, .{ .name = name, .uses_start = entry.uses_start, .uses_end = end }) catch
                return error.OutOfMemory;
        }
    }

    fn copy(scanner: *Scanner, bytes: []const u8) void {
        assert(scanner.out_len + bytes.len <= scanner.out.len);
        @memcpy(scanner.out[scanner.out_len..][0..bytes.len], bytes);
        scanner.out_len += bytes.len;
    }

    fn countText(scanner: *Scanner, text: []const u8) Error!void {
        var chars: u64 = 0;
        for (text) |byte| {
            if (byte & 0xC0 != 0x80) chars += 1; // UTF-8 continuation bytes are not characters.
        }
        scanner.text_chars += chars;
        if (scanner.text_chars > limits.image_svg_text_chars_max) return error.DecodeFailed;
    }

    /// Resolves every `<use>` edge and rejects a graph deeper than
    /// `limits.image_svg_use_depth_max` or a cycle. The walk is memoised and capped, so even the
    /// worst graph costs O(ids + uses) and recursion stays ≤ 9 frames.
    fn checkUseGraph(scanner: *Scanner) Error!void {
        if (scanner.ids.items.len == 0 or scanner.uses.items.len == 0) return;
        var table_len: usize = 8;
        while (table_len < scanner.ids.items.len * 2) table_len *= 2;
        const table = scanner.allocator.alloc(u32, table_len) catch return error.OutOfMemory;
        defer scanner.allocator.free(table);
        @memset(table, 0);
        for (scanner.ids.items, 0..) |id, index| {
            const slot = idSlot(table, scanner.ids.items, id.name);
            if (table[slot] == 0) table[slot] = @intCast(index + 1);
        }
        const state = scanner.allocator.alloc(u8, scanner.ids.items.len) catch return error.OutOfMemory;
        defer scanner.allocator.free(state);
        @memset(state, 0);
        const memo = scanner.allocator.alloc(u8, scanner.ids.items.len) catch return error.OutOfMemory;
        defer scanner.allocator.free(memo);
        @memset(memo, 0);

        for (0..scanner.ids.items.len) |index| {
            _ = try useDepth(scanner, table, state, memo, index, 0);
        }
        // A use that sits outside every id still adds one edge to its target's chain.
        for (scanner.uses.items) |target| {
            const index = findId(table, scanner.ids.items, target) orelse continue;
            const depth = try useDepth(scanner, table, state, memo, index, 0);
            if (depth >= limits.image_svg_use_depth_max) return error.DecodeFailed;
        }
    }
};

fn useDepth(
    scanner: *Scanner,
    table: []const u32,
    state: []u8,
    memo: []u8,
    index: usize,
    level: u8,
) Error!u8 {
    if (level > limits.image_svg_use_depth_max) return error.DecodeFailed;
    switch (state[index]) {
        2 => return memo[index],
        1 => return error.DecodeFailed, // A cycle: <use> would expand forever.
        else => {},
    }
    state[index] = 1;
    const id = scanner.ids.items[index];
    var deepest: u8 = 0;
    for (scanner.uses.items[id.uses_start..id.uses_end]) |target| {
        const child = findId(table, scanner.ids.items, target) orelse continue;
        const child_depth = try useDepth(scanner, table, state, memo, child, level + 1);
        const through: u8 = child_depth + 1;
        if (through > deepest) deepest = through;
        if (deepest > limits.image_svg_use_depth_max) return error.DecodeFailed;
    }
    state[index] = 2;
    memo[index] = deepest;
    return deepest;
}

/// Open addressing: the table is at least 2× the ids, so it never fills. Slots hold index + 1.
fn idSlot(table: []const u32, ids: []const Id, name: []const u8) usize {
    assert(table.len >= 8 and std.math.isPowerOfTwo(table.len));
    assert(table.len >= ids.len * 2);
    var slot: usize = @intCast(std.hash.Wyhash.hash(0, name) & (table.len - 1));
    while (table[slot] != 0) {
        const entry = ids[table[slot] - 1];
        if (std.mem.eql(u8, entry.name, name)) return slot;
        slot = (slot + 1) & (table.len - 1);
    }
    return slot;
}

fn findId(table: []const u32, ids: []const Id, name: []const u8) ?usize {
    var slot: usize = @intCast(std.hash.Wyhash.hash(0, name) & (table.len - 1));
    while (table[slot] != 0) {
        const index = table[slot] - 1;
        if (std.mem.eql(u8, ids[index].name, name)) return index;
        slot = (slot + 1) & (table.len - 1);
    }
    return null;
}

const Attrs = struct {
    id: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    href: ?[]const u8 = null,
};

fn parseAttrs(input: []const u8, after_name: usize, tag_end: usize) Error!Attrs {
    var attrs: Attrs = .{};
    var p = after_name;
    while (p < tag_end) {
        while (p < tag_end and isSpace(input[p])) p += 1;
        if (p >= tag_end or input[p] == '/') break;
        const name_start = p;
        while (p < tag_end and !isSpace(input[p]) and input[p] != '=' and input[p] != '/') p += 1;
        const name = input[name_start..p];
        while (p < tag_end and isSpace(input[p])) p += 1;
        var value: []const u8 = "";
        if (p < tag_end and input[p] == '=') {
            p += 1;
            while (p < tag_end and isSpace(input[p])) p += 1;
            if (p < tag_end and (input[p] == '"' or input[p] == '\'')) {
                const quote = input[p];
                p += 1;
                const value_start = p;
                while (p < tag_end and input[p] != quote) p += 1;
                if (p >= tag_end) return error.DecodeFailed;
                value = input[value_start..p];
                p += 1;
            } else {
                const value_start = p;
                while (p < tag_end and !isSpace(input[p]) and input[p] != '/') p += 1;
                value = input[value_start..p];
            }
        }
        if (std.mem.eql(u8, name, "id")) {
            attrs.id = value;
        } else if (std.mem.eql(u8, name, "filter")) {
            attrs.filter = value;
        } else if (std.mem.eql(u8, name, "href") or std.mem.eql(u8, name, "xlink:href")) {
            attrs.href = value;
        }
    }
    return attrs;
}

/// `filter` is unsupported by lunasvg (ADR-013): its blurred shadow copies would draw sharp, so
/// the subtree is removed. An `<image>` may only carry a `data:` URL: SVG has no network stack
/// here and must not read local files on a remote document's behalf.
fn shouldDrop(name: []const u8, attrs: Attrs) bool {
    // See `font_registered`: a `<text>` without a face would abort inside lunasvg's font cache.
    if ((std.mem.eql(u8, name, "text") or std.mem.eql(u8, name, "tspan")) and !font_registered.load(.acquire)) return true;
    if (attrs.filter) |value| {
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\r\n"), "none")) return true;
    }
    if (std.mem.eql(u8, name, "image")) {
        if (attrs.href) |href| {
            const trimmed = std.mem.trim(u8, href, " \t\r\n");
            if (!std.ascii.startsWithIgnoreCase(trimmed, "data:")) return true;
        }
    }
    return false;
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn findFrom(input: []const u8, from: usize, needle: []const u8) ?usize {
    if (from >= input.len) return null;
    const found = std.mem.indexOf(u8, input[from..], needle) orelse return null;
    return from + found;
}

/// The `>` ending a start or end tag, skipping quoted attribute values.
fn findTagEnd(input: []const u8, from: usize) ?usize {
    var quote: u8 = 0;
    var i = from;
    while (i < input.len) : (i += 1) {
        const byte = input[i];
        if (quote != 0) {
            if (byte == quote) quote = 0;
        } else switch (byte) {
            '"', '\'' => quote = byte,
            '>' => return i,
            else => {},
        }
    }
    return null;
}

/// The `>` ending `<!DOCTYPE ...>`, also skipping a quoted or bracketed internal subset.
fn miscEnd(input: []const u8, start: usize) Error!usize {
    var quote: u8 = 0;
    var brackets: u32 = 0;
    var i = start + 2;
    while (i < input.len) : (i += 1) {
        const byte = input[i];
        if (quote != 0) {
            if (byte == quote) quote = 0;
        } else switch (byte) {
            '"', '\'' => quote = byte,
            '[' => brackets += 1,
            ']' => if (brackets > 0) {
                brackets -= 1;
            },
            '>' => if (brackets == 0) return i,
            else => {},
        }
    }
    return error.DecodeFailed;
}

/// Advances `i` past whitespace, an XML declaration, comments and a doctype; false on malformed
/// input. Shared by `sniff`, which must not pay for a full pre-scan.
fn skipMisc(input: []const u8, i: *usize) Error!void {
    while (true) {
        while (i.* < input.len and isSpace(input[i.*])) i.* += 1;
        const rest = input[i.*..];
        if (std.mem.startsWith(u8, rest, "<?")) {
            i.* = (findFrom(input, i.* + 2, "?>") orelse return error.DecodeFailed) + 2;
        } else if (std.mem.startsWith(u8, rest, "<!--")) {
            i.* = (findFrom(input, i.* + 4, "-->") orelse return error.DecodeFailed) + 3;
        } else if (std.mem.startsWith(u8, rest, "<!")) {
            i.* = try miscEnd(input, i.*) + 1;
        } else return;
    }
}

const testing = std.testing;

test "sniff accepts prologues and rejects non-SVG roots" {
    try testing.expect(sniff("<svg xmlns=\"http://www.w3.org/2000/svg\"/>"));
    try testing.expect(sniff("\n\t<?xml version=\"1.0\"?>\n<!-- x --><svg/>"));
    try testing.expect(sniff("\xEF\xBB\xBF<svg/>"));
    try testing.expect(!sniff(""));
    try testing.expect(!sniff("<!DOCTYPE html><html><svg/></html>"));
    try testing.expect(!sniff("<html/>"));
    try testing.expect(!sniff("not xml"));
}

test "a filtered subtree is dropped and the rest is kept" {
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10">
        \\<rect width="10" height="10" fill="#f00" filter="url(#blur)"/>
        \\<rect x="0" y="0" width="5" height="10" fill="#0f0"/>
        \\</svg>
    ;
    var prepared = try prepare(testing.allocator, source);
    defer prepared.deinit();
    try testing.expect(std.mem.indexOf(u8, prepared.bytes, "filter=") == null);
    try testing.expect(std.mem.indexOf(u8, prepared.bytes, "#0f0") != null);
}

test "non-data image hrefs are dropped" {
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10">
        \\<image href="/etc/passwd" width="10" height="10"/>
        \\<image href="data:image/png;base64,AA==" width="1" height="1"/>
        \\</svg>
    ;
    var prepared = try prepare(testing.allocator, source);
    defer prepared.deinit();
    try testing.expect(std.mem.indexOf(u8, prepared.bytes, "/etc/passwd") == null);
    try testing.expect(std.mem.indexOf(u8, prepared.bytes, "data:image/png") != null);
}

test "the caps refuse before lunasvg: bytes, depth, elements, text, use chain and cycle" {
    const too_big = try testing.allocator.alloc(u8, limits.image_svg_bytes_max + 1);
    defer testing.allocator.free(too_big);
    @memset(too_big, ' ');
    @memcpy(too_big[0.."<svg width=\"1\" height=\"1\"/>".len], "<svg width=\"1\" height=\"1\"/>");
    try testing.expectError(error.DecodeFailed, prepare(testing.allocator, too_big));

    var deep = std.ArrayList(u8).empty;
    defer deep.deinit(testing.allocator);
    try deep.appendSlice(testing.allocator, "<svg>");
    for (0..limits.image_svg_depth_max) |_| try deep.appendSlice(testing.allocator, "<g>");
    try deep.appendSlice(testing.allocator, "<rect/></svg>");
    try testing.expectError(error.DecodeFailed, prepare(testing.allocator, deep.items));

    var many = std.ArrayList(u8).empty;
    defer many.deinit(testing.allocator);
    try many.appendSlice(testing.allocator, "<svg>");
    for (0..limits.image_svg_elements_max) |_| try many.appendSlice(testing.allocator, "<g/>");
    try many.appendSlice(testing.allocator, "</svg>");
    try testing.expectError(error.DecodeFailed, prepare(testing.allocator, many.items));

    var text = std.ArrayList(u8).empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "<svg><text>");
    for (0..limits.image_svg_text_chars_max + 1) |_| try text.append(testing.allocator, 'a');
    try text.appendSlice(testing.allocator, "</text></svg>");
    try testing.expectError(error.DecodeFailed, prepare(testing.allocator, text.items));

    // Nine <use> edges in one chain: the cap is eight.
    var chain = std.ArrayList(u8).empty;
    defer chain.deinit(testing.allocator);
    try chain.appendSlice(testing.allocator, "<svg><defs><g id=\"n0\"><rect width=\"1\" height=\"1\"/></g>");
    for (1..10) |n| {
        var line_buffer: [96]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buffer, "<g id=\"n{d}\"><use href=\"#n{d}\"/></g>", .{ n, n - 1 });
        try chain.appendSlice(testing.allocator, line);
    }
    try chain.appendSlice(testing.allocator, "</defs><use href=\"#n9\"/></svg>");
    try testing.expectError(error.DecodeFailed, prepare(testing.allocator, chain.items));

    const cycle = "<svg><defs><g id=\"a\"><use href=\"#a\"/></g></defs><use href=\"#a\"/></svg>";
    try testing.expectError(error.DecodeFailed, prepare(testing.allocator, cycle));
}

test "a shallow use chain survives the pre-scan" {
    const chain = "<svg><defs><g id=\"a\"><rect width=\"1\" height=\"1\"/></g><g id=\"b\"><use href=\"#a\"/></g></defs><use href=\"#b\"/></svg>";
    var prepared = try prepare(testing.allocator, chain);
    defer prepared.deinit();
    try testing.expect(std.mem.indexOf(u8, prepared.bytes, "<use") != null);
}

test "the vendored lunasvg is the pinned version" {
    try testing.expectEqual(version_expected, c.mdr_svg_version());
}

test "a shape-only SVG decodes to exact pixels and fits a pixel budget" {
    const source =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="4" height="2">
        \\<rect width="4" height="2" fill="#ff0000"/>
        \\<rect x="0" y="0" width="2" height="2" fill="#00ff00"/>
        \\</svg>
    ;
    const dims = try info(testing.allocator, source);
    try testing.expectEqual(@as(u32, 4), dims.width);
    try testing.expectEqual(@as(u32, 2), dims.height);
    var decoded = try decodeLimited(testing.allocator, source, 4, 8);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), decoded.width);
    try testing.expectEqual(@as(u32, 1), decoded.height);
    const left = decoded.pixels[0..4];
    try testing.expect(left[1] > 200 and left[0] < 40);
    try testing.expectError(error.TooManyPixels, decodeLimited(testing.allocator, source, 4, 4));
}

test "an absurd intrinsic area is refused before rendering" {
    try testing.expectError(error.TooManyPixels, info(testing.allocator, "<svg width=\"100000\" height=\"100000\"/>"));
}

test "mutated badges neither crash nor exceed the pixel budget" {
    var prng: std.Random.DefaultPrng = .init(0x5a17_0b6d);
    const random = prng.random();
    const base = @embedFile("svg:build-passing-brightgreen.svg");
    var buffer: [4096]u8 = undefined;
    var round: usize = 0;
    while (round < 1500) : (round += 1) {
        const len = random.uintLessThan(usize, buffer.len);
        random.bytes(buffer[0..len]);
        var sample = buffer[0..len];
        if (round % 2 == 0) {
            const copy_len = @min(base.len, buffer.len);
            @memcpy(buffer[0..copy_len], base[0..copy_len]);
            const flips = random.uintLessThan(usize, 9);
            for (0..flips) |_| buffer[random.uintLessThan(usize, copy_len)] = random.int(u8);
            sample = buffer[0..random.uintLessThan(usize, copy_len + 1)];
        }
        if (decodeLimited(testing.allocator, sample, 512, 4096)) |decoded_const| {
            var decoded = decoded_const;
            defer decoded.deinit(testing.allocator);
            try testing.expect(bitmap.area(.{ .width = decoded.width, .height = decoded.height }) <= 512);
            try testing.expect(decoded.pixels.len == @as(usize, decoded.width) * decoded.height * 4);
        } else |err| switch (err) {
            error.Unsupported, error.DecodeFailed, error.TooManyPixels => {},
            error.OutOfMemory => return err,
        }
    }
}

const Corpus = struct {
    name: []const u8,
    width: u32,
    height: u32,
};

/// The acceptance corpus (tests/fixtures/svg/README.md): real shields.io badges with text. Intrinsic
/// sizes are exact; with the pinned DejaVu Sans, every one must carry white text pixels.
const corpus = [_]Corpus{
    .{ .name = "build-passing-brightgreen.svg", .width = 88, .height = 20 },
    .{ .name = "chat-on-discord-7289da.svg", .width = 100, .height = 20 },
    .{ .name = "for-the-badge.svg", .width = 90, .height = 20 },
    .{ .name = "license-MIT-yellow.svg", .width = 78, .height = 20 },
    .{ .name = "logo-github.svg", .width = 88, .height = 20 },
    .{ .name = "npm-v1.2.3-blue.svg", .width = 80, .height = 20 },
    .{ .name = "stars.svg", .width = 88, .height = 20 },
    .{ .name = "tests-42pct-green.svg", .width = 72, .height = 20 },
    .{ .name = "unicode.svg", .width = 54, .height = 20 },
};

test "svg: registerFont refuses an empty path and an unreadable file" {
    try testing.expect(!registerFont(""));
    try testing.expect(!registerFont("/no/such/svg-fallback-face.ttf"));
}

test "the badge corpus decodes at its exact size and draws its text" {
    // The dev shell pins MDR_SVG_FONT. Outside it the sizes still hold; only the text check needs
    // a face (lunasvg has no system-font loading here, ADR-013).
    const font = std.c.getenv("MDR_SVG_FONT");
    const have_font = if (font) |path| registerFont(std.mem.span(path)) else false;
    inline for (corpus) |entry| {
        const source = @embedFile("svg:" ++ entry.name);
        const dims = try info(testing.allocator, source);
        try testing.expectEqual(entry.width, dims.width);
        try testing.expectEqual(entry.height, dims.height);

        var decoded = try decode(testing.allocator, source);
        defer decoded.deinit(testing.allocator);
        try testing.expectEqual(entry.width, decoded.width);
        try testing.expectEqual(entry.height, decoded.height);
        if (have_font) {
            var white: usize = 0;
            var i: usize = 0;
            while (i < decoded.pixels.len) : (i += 4) {
                if (decoded.pixels[i] > 180 and decoded.pixels[i + 1] > 180 and decoded.pixels[i + 2] > 180 and decoded.pixels[i + 3] > 180) white += 1;
            }
            testing.expect(white > 20) catch |err| {
                std.debug.print("{s}: only {d} white pixels (text is missing)\n", .{ entry.name, white });
                return err;
            };
        }
    }
}
