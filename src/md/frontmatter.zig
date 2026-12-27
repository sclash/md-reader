//! Leading YAML frontmatter (the metadata card, DESIGN §4.2): a bounded, non-executing scanner.
//! It recognizes `---` … `---` only at byte 0 (optional UTF-8 BOM), parses a small top-level
//! `key: value` YAML subset (nested flow/block mappings and sequences within explicit limits) into
//! normalized text entries, and returns a same-length masked copy of the source (non-newline bytes
//! replaced by spaces) for cmark.
//!
//! Fault model: absent, malformed, unclosed, empty or over-limit frontmatter returns `null` before
//! returning; the caller then parses the original source as ordinary Markdown. Only a valid block
//! allocates (entries, normalized text, masked copy) in the caller's bounded arena. No YAML type
//! coercion, anchors, aliases, tags or evaluation happens here. Nested collections are pretty
//! printed (2-space indentation, flow scalar lists inline, block lists as `- item` lines), and
//! matching surrounding quotes on scalars are stripped without decoding escapes.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");

const assert = std.debug.assert;

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

pub const Parsed = struct {
    src_start: u32,
    src_end: u32,
    entries: []const Entry,
    masked: []const u8,
};

const Error = error{ Malformed, OutOfMemory };

const Field = struct { key: []const u8, value: Node };
const Seq = struct { items: []const Node, flow: bool };
const Map = struct { fields: []const Field, flow: bool };
const Node = union(enum) {
    scalar: []const u8,
    seq: Seq,
    map: Map,
};

const Line = struct {
    start: usize,
    end: usize,
    next: usize,
    indent: usize,
    trimmed: []const u8,
};

fn readLine(source: []const u8, start: usize, limit: usize) Line {
    var i = start;
    while (i < limit and source[i] != '\n' and source[i] != '\r') i += 1;
    const end = i;
    var next = i;
    if (i < limit) {
        if (source[i] == '\r') {
            next = i + 1;
            if (next < limit and source[next] == '\n') next += 1;
        } else {
            next = i + 1;
        }
    }
    const raw = source[start..end];
    var indent: usize = 0;
    while (indent < raw.len and (raw[indent] == ' ' or raw[indent] == '\t')) indent += 1;
    var trimmed_end = raw.len;
    while (trimmed_end > indent and (raw[trimmed_end - 1] == ' ' or raw[trimmed_end - 1] == '\t')) trimmed_end -= 1;
    return .{
        .start = start,
        .end = end,
        .next = next,
        .indent = indent,
        .trimmed = raw[indent..trimmed_end],
    };
}

fn bomLen(source: []const u8) usize {
    return if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) 3 else 0;
}

/// `---` followed only by spaces/tabs on one line (without its line ending).
fn isDelimiter(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "---")) return false;
    for (line[3..]) |byte| if (byte != ' ' and byte != '\t') return false;
    return true;
}

/// True when byte 0 (after an optional UTF-8 BOM) opens a frontmatter delimiter. Does not require
/// a closing delimiter and never allocates; incremental reparse uses it to force a full parse.
pub fn startsWithDelimiter(source: []const u8) bool {
    const start = bomLen(source);
    if (start >= source.len) return false;
    const line = readLine(source, start, source.len);
    return isDelimiter(source[line.start..line.end]);
}

fn trimSpaceTab(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \t");
}

fn isDash(trimmed: []const u8) bool {
    if (trimmed.len == 0 or trimmed[0] != '-') return false;
    return trimmed.len == 1 or trimmed[1] == ' ' or trimmed[1] == '\t';
}

const KeySplit = struct {
    key: []const u8,
    rest_start: usize,
    rest: []const u8,
};

fn splitKey(source: []const u8, trimmed_start: usize, trimmed: []const u8) ?KeySplit {
    if (trimmed.len == 0 or isDash(trimmed)) return null;
    const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return null;
    const key = std.mem.trimEnd(u8, trimmed[0..colon], " \t");
    if (key.len == 0) return null;
    const after = trimmed_start + colon + 1;
    const trimmed_end = trimmed_start + trimmed.len;
    var rest_start = after;
    while (rest_start < trimmed_end and (source[rest_start] == ' ' or source[rest_start] == '\t')) rest_start += 1;
    var rest_end = trimmed_end;
    while (rest_end > rest_start and (source[rest_end - 1] == ' ' or source[rest_end - 1] == '\t')) rest_end -= 1;
    return .{ .key = key, .rest_start = rest_start, .rest = source[rest_start..rest_end] };
}

const Parser = struct {
    source: []const u8,
    limit: usize,
    arena: std.mem.Allocator,
    nodes_used: u32 = 0,

    fn makeNode(self: *Parser, node: Node) Error!Node {
        if (self.nodes_used >= limits.frontmatter_nodes_max) return error.Malformed;
        self.nodes_used += 1;
        return node;
    }

    fn normalizeJoined(self: *Parser, pieces: []const []const u8) Error![]const u8 {
        var buf = std.ArrayList(u8).empty;
        var pending_space = false;
        for (pieces) |bytes| {
            for (bytes) |byte| {
                if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r') {
                    if (buf.items.len != 0) pending_space = true;
                    continue;
                }
                if (pending_space) {
                    try buf.append(self.arena, ' ');
                    pending_space = false;
                }
                try buf.append(self.arena, byte);
            }
        }
        var text: []const u8 = buf.items;
        if (text.len >= 2 and (text[0] == '"' or text[0] == '\'') and text[text.len - 1] == text[0]) {
            text = text[1 .. text.len - 1];
        }
        const owned = try self.arena.alloc(u8, text.len);
        @memcpy(owned, text);
        return owned;
    }

    fn normalizeScalar(self: *Parser, bytes: []const u8) Error![]const u8 {
        const pieces = [_][]const u8{bytes};
        return self.normalizeJoined(&pieces);
    }

    fn parseFlowAtStart(self: *Parser, block: *Block, start: usize, depth: u32) Error!Node {
        var flow = FlowParser{ .p = self, .i = start, .limit = self.limit };
        const node = try flow.parseValue(depth);
        var i = flow.i;
        while (i < self.limit and (self.source[i] == ' ' or self.source[i] == '\t')) i += 1;
        if (i < self.limit and self.source[i] == '#') {
            while (i < self.limit and self.source[i] != '\n' and self.source[i] != '\r') i += 1;
        }
        if (i < self.limit and self.source[i] != '\n' and self.source[i] != '\r') return error.Malformed;
        if (i < self.limit and self.source[i] == '\r') {
            i += 1;
            if (i < self.limit and self.source[i] == '\n') i += 1;
        } else if (i < self.limit and self.source[i] == '\n') {
            i += 1;
        }
        block.pos = i;
        return node;
    }

    fn parseEmptyValue(self: *Parser, block: *Block, parent_indent: usize, depth: u32) Error!Node {
        const next = block.peek() orelse return self.makeNode(.{ .scalar = "" });
        if (next.indent > parent_indent) {
            if (next.trimmed[0] == '{' or next.trimmed[0] == '[') {
                return self.parseFlowAtStart(block, next.start + next.indent, depth);
            }
            if (isDash(next.trimmed)) return self.parseBlockSeq(block, next.indent, depth + 1);
            if (splitKey(self.source, next.start + next.indent, next.trimmed) != null) {
                return self.parseBlockMap(block, next.indent, depth + 1);
            }
            var pieces = std.ArrayList([]const u8).empty;
            while (block.peek()) |line| {
                if (line.indent <= parent_indent) break;
                block.take(line);
                try pieces.append(self.arena, line.trimmed);
            }
            const text = try self.normalizeJoined(pieces.items);
            return self.makeNode(.{ .scalar = text });
        }
        if (next.indent == parent_indent and isDash(next.trimmed)) {
            return self.parseBlockSeq(block, next.indent, depth + 1);
        }
        return self.makeNode(.{ .scalar = "" });
    }

    fn parseValueAfterKey(
        self: *Parser,
        block: *Block,
        rest_start: usize,
        rest: []const u8,
        parent_indent: usize,
        depth: u32,
    ) Error!Node {
        if (rest.len > 0) {
            if (rest[0] == '{' or rest[0] == '[') {
                return self.parseFlowAtStart(block, rest_start, depth);
            }
            var pieces = std.ArrayList([]const u8).empty;
            try pieces.append(self.arena, rest);
            while (block.peek()) |line| {
                if (line.indent <= parent_indent) break;
                block.take(line);
                try pieces.append(self.arena, line.trimmed);
            }
            const text = try self.normalizeJoined(pieces.items);
            return self.makeNode(.{ .scalar = text });
        }
        return self.parseEmptyValue(block, parent_indent, depth);
    }

    fn parseBlockMap(self: *Parser, block: *Block, indent: usize, depth: u32) Error!Node {
        if (depth > limits.frontmatter_depth_max) return error.Malformed;
        var fields = std.ArrayList(Field).empty;
        while (block.peek()) |line| {
            if (line.indent < indent) break;
            if (line.indent > indent) return error.Malformed;
            if (isDash(line.trimmed)) break;
            const split = splitKey(self.source, line.start + line.indent, line.trimmed) orelse return error.Malformed;
            block.take(line);
            const key = try self.normalizeScalar(split.key);
            const value = try self.parseValueAfterKey(block, split.rest_start, split.rest, indent, depth);
            try fields.append(self.arena, .{ .key = key, .value = value });
        }
        const nodes = try fields.toOwnedSlice(self.arena);
        return self.makeNode(.{ .map = .{ .fields = nodes, .flow = false } });
    }

    fn parseBlockSeq(self: *Parser, block: *Block, indent: usize, depth: u32) Error!Node {
        if (depth > limits.frontmatter_depth_max) return error.Malformed;
        var items = std.ArrayList(Node).empty;
        while (block.peek()) |line| {
            if (line.indent < indent) break;
            if (line.indent > indent) return error.Malformed;
            if (!isDash(line.trimmed)) break;
            block.take(line);
            var rest_start = line.start + line.indent + 1;
            while (rest_start < line.end and (self.source[rest_start] == ' ' or self.source[rest_start] == '\t')) rest_start += 1;
            var rest_end = line.end;
            while (rest_end > rest_start and (self.source[rest_end - 1] == ' ' or self.source[rest_end - 1] == '\t')) rest_end -= 1;
            const rest = self.source[rest_start..rest_end];
            if (rest.len == 0) {
                const value = try self.parseEmptyValue(block, indent, depth);
                try items.append(self.arena, value);
                continue;
            }
            if (rest[0] == '{' or rest[0] == '[') {
                const value = try self.parseFlowAtStart(block, rest_start, depth);
                try items.append(self.arena, value);
                continue;
            }
            const content_indent = indent + 2;
            if (splitKey(self.source, rest_start, rest)) |split| {
                const key = try self.normalizeScalar(split.key);
                const first = try self.parseValueAfterKey(block, split.rest_start, split.rest, content_indent, depth);
                var fields = std.ArrayList(Field).empty;
                try fields.append(self.arena, .{ .key = key, .value = first });
                while (block.peek()) |next| {
                    if (next.indent < content_indent) break;
                    if (next.indent > content_indent) return error.Malformed;
                    if (isDash(next.trimmed)) break;
                    const next_split = splitKey(self.source, next.start + next.indent, next.trimmed) orelse break;
                    block.take(next);
                    const next_key = try self.normalizeScalar(next_split.key);
                    const next_value = try self.parseValueAfterKey(block, next_split.rest_start, next_split.rest, content_indent, depth);
                    try fields.append(self.arena, .{ .key = next_key, .value = next_value });
                }
                const nodes = try fields.toOwnedSlice(self.arena);
                const map_node = try self.makeNode(.{ .map = .{ .fields = nodes, .flow = false } });
                try items.append(self.arena, map_node);
                continue;
            }
            var pieces = std.ArrayList([]const u8).empty;
            try pieces.append(self.arena, rest);
            while (block.peek()) |next| {
                if (next.indent <= indent) break;
                block.take(next);
                try pieces.append(self.arena, next.trimmed);
            }
            const text = try self.normalizeJoined(pieces.items);
            const scalar = try self.makeNode(.{ .scalar = text });
            try items.append(self.arena, scalar);
        }
        const nodes = try items.toOwnedSlice(self.arena);
        return self.makeNode(.{ .seq = .{ .items = nodes, .flow = false } });
    }
};

const Block = struct {
    p: *Parser,
    pos: usize,

    fn peek(self: *Block) ?Line {
        var at = self.pos;
        while (at < self.p.limit) {
            const line = readLine(self.p.source, at, self.p.limit);
            if (line.trimmed.len != 0 and line.trimmed[0] != '#') return line;
            at = line.next;
        }
        return null;
    }

    fn take(self: *Block, line: Line) void {
        self.pos = line.next;
    }
};

const FlowParser = struct {
    p: *Parser,
    i: usize,
    limit: usize,

    fn skipSpace(self: *FlowParser) void {
        while (self.i < self.limit) {
            const byte = self.p.source[self.i];
            if (byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n') {
                self.i += 1;
                continue;
            }
            if (byte == '#') {
                while (self.i < self.limit and self.p.source[self.i] != '\n' and self.p.source[self.i] != '\r') self.i += 1;
                continue;
            }
            break;
        }
    }

    fn parseQuoted(self: *FlowParser) Error![]const u8 {
        const quote = self.p.source[self.i];
        self.i += 1;
        const start = self.i;
        while (self.i < self.limit) {
            const byte = self.p.source[self.i];
            if (quote == '"' and byte == '\\') {
                self.i += 2;
                continue;
            }
            if (byte == quote) {
                if (quote == '\'' and self.i + 1 < self.limit and self.p.source[self.i + 1] == '\'') {
                    self.i += 2;
                    continue;
                }
                const inner = self.p.source[start..self.i];
                self.i += 1;
                return self.p.normalizeScalar(inner);
            }
            self.i += 1;
        }
        return error.Malformed;
    }

    fn parsePlain(self: *FlowParser) Error![]const u8 {
        const start = self.i;
        while (self.i < self.limit) {
            const byte = self.p.source[self.i];
            if (byte == ',' or byte == ']' or byte == '}' or byte == ':') break;
            self.i += 1;
        }
        if (self.i == start) return error.Malformed;
        return self.p.normalizeScalar(self.p.source[start..self.i]);
    }

    fn parseKey(self: *FlowParser) Error![]const u8 {
        self.skipSpace();
        if (self.i >= self.limit) return error.Malformed;
        const byte = self.p.source[self.i];
        if (byte == '"' or byte == '\'') return self.parseQuoted();
        return self.parsePlain();
    }

    fn parseValue(self: *FlowParser, depth: u32) Error!Node {
        self.skipSpace();
        if (self.i >= self.limit) return error.Malformed;
        const byte = self.p.source[self.i];
        return switch (byte) {
            '{' => self.parseMap(depth),
            '[' => self.parseSeq(depth),
            '"', '\'' => self.p.makeNode(.{ .scalar = try self.parseQuoted() }),
            else => self.p.makeNode(.{ .scalar = try self.parsePlain() }),
        };
    }

    fn parseMap(self: *FlowParser, depth: u32) Error!Node {
        if (depth >= limits.frontmatter_depth_max) return error.Malformed;
        self.i += 1;
        var fields = std.ArrayList(Field).empty;
        self.skipSpace();
        if (self.i < self.limit and self.p.source[self.i] == '}') {
            self.i += 1;
            return self.p.makeNode(.{ .map = .{ .fields = &.{}, .flow = true } });
        }
        while (true) {
            self.skipSpace();
            if (self.i < self.limit and self.p.source[self.i] == '}') {
                self.i += 1;
                break;
            }
            const key = try self.parseKey();
            self.skipSpace();
            if (self.i >= self.limit or self.p.source[self.i] != ':') return error.Malformed;
            self.i += 1;
            const value = try self.parseValue(depth + 1);
            try fields.append(self.p.arena, .{ .key = key, .value = value });
            self.skipSpace();
            if (self.i >= self.limit) return error.Malformed;
            const byte = self.p.source[self.i];
            if (byte == ',') {
                self.i += 1;
                continue;
            }
            if (byte == '}') {
                self.i += 1;
                break;
            }
            return error.Malformed;
        }
        const owned = try fields.toOwnedSlice(self.p.arena);
        return self.p.makeNode(.{ .map = .{ .fields = owned, .flow = true } });
    }

    fn parseSeq(self: *FlowParser, depth: u32) Error!Node {
        if (depth >= limits.frontmatter_depth_max) return error.Malformed;
        self.i += 1;
        var items = std.ArrayList(Node).empty;
        self.skipSpace();
        if (self.i < self.limit and self.p.source[self.i] == ']') {
            self.i += 1;
            return self.p.makeNode(.{ .seq = .{ .items = &.{}, .flow = true } });
        }
        while (true) {
            self.skipSpace();
            if (self.i < self.limit and self.p.source[self.i] == ']') {
                self.i += 1;
                break;
            }
            const item = try self.parseValue(depth + 1);
            try items.append(self.p.arena, item);
            self.skipSpace();
            if (self.i >= self.limit) return error.Malformed;
            const byte = self.p.source[self.i];
            if (byte == ',') {
                self.i += 1;
                continue;
            }
            if (byte == ']') {
                self.i += 1;
                break;
            }
            return error.Malformed;
        }
        const owned = try items.toOwnedSlice(self.p.arena);
        return self.p.makeNode(.{ .seq = .{ .items = owned, .flow = true } });
    }
};

const Out = struct {
    list: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    fn write(self: *Out, bytes: []const u8) Error!void {
        if (self.list.items.len + bytes.len > limits.frontmatter_output_bytes_max) return error.Malformed;
        try self.list.appendSlice(self.allocator, bytes);
    }

    fn writeByte(self: *Out, byte: u8) Error!void {
        if (self.list.items.len >= limits.frontmatter_output_bytes_max) return error.Malformed;
        try self.list.append(self.allocator, byte);
    }
};

const spaces_32 = "                                ";

fn writeSpaces(out: *Out, count: usize) Error!void {
    var left = count;
    while (left > 0) {
        const n = @min(left, spaces_32.len);
        try out.write(spaces_32[0..n]);
        left -= n;
    }
}

fn canInline(node: Node) bool {
    return switch (node) {
        .scalar => true,
        .seq => |seq| seq.items.len == 0 or (seq.flow and allScalars(seq.items)),
        .map => |map| map.fields.len == 0,
    };
}

fn allScalars(items: []const Node) bool {
    for (items) |item| if (item != .scalar) return false;
    return true;
}

fn emitInline(node: Node, out: *Out) Error!void {
    switch (node) {
        .scalar => |text| try out.write(text),
        .seq => |seq| {
            if (seq.items.len == 0) {
                try out.write("[]");
                return;
            }
            try out.writeByte('[');
            for (seq.items, 0..) |item, i| {
                if (i > 0) try out.write(", ");
                try out.write(item.scalar);
            }
            try out.writeByte(']');
        },
        .map => |map| {
            if (map.fields.len == 0) try out.write("{}");
        },
    }
}

fn emitMapBody(map: Map, indent: usize, skip_first_indent: bool, out: *Out) Error!void {
    for (map.fields, 0..) |field, i| {
        if (i > 0) {
            try out.writeByte('\n');
            try writeSpaces(out, indent);
        } else if (!skip_first_indent) {
            try writeSpaces(out, indent);
        }
        try out.write(field.key);
        try out.writeByte(':');
        if (canInline(field.value)) {
            try out.writeByte(' ');
            try emitInline(field.value, out);
        } else {
            try out.writeByte('\n');
            try emitBlockLines(field.value, indent + 2, out);
        }
    }
}

fn emitBlockLines(node: Node, indent: usize, out: *Out) Error!void {
    if (canInline(node)) {
        try writeSpaces(out, indent);
        try emitInline(node, out);
        return;
    }
    switch (node) {
        .scalar => |text| {
            try writeSpaces(out, indent);
            try out.write(text);
        },
        .map => |map| try emitMapBody(map, indent, false, out),
        .seq => |seq| {
            for (seq.items, 0..) |item, i| {
                if (i > 0) try out.writeByte('\n');
                if (canInline(item)) {
                    try writeSpaces(out, indent);
                    try out.write("- ");
                    try emitInline(item, out);
                    continue;
                }
                switch (item) {
                    .map => |map| {
                        try writeSpaces(out, indent);
                        try out.write("- ");
                        try emitMapBody(map, indent + 2, true, out);
                    },
                    .seq => {
                        try writeSpaces(out, indent);
                        try out.write("-\n");
                        try emitBlockLines(item, indent + 2, out);
                    },
                    .scalar => unreachable,
                }
            }
        },
    }
}

const RawEntry = struct { key: []const u8, value: Node };
const RawEntrySpec = struct { key_start: usize, key_len: usize, value_start: usize, value_len: usize };

fn parseBody(p: *Parser, open_next: usize) Error!ParsedPartial {
    var block = Block{ .p = p, .pos = open_next };
    var raw = std.ArrayList(RawEntry).empty;
    while (block.peek()) |line| {
        if (line.indent != 0) return error.Malformed;
        const split = splitKey(p.source, line.start, line.trimmed) orelse return error.Malformed;
        block.take(line);
        if (raw.items.len >= limits.frontmatter_entries_max) return error.Malformed;
        const key = try p.normalizeScalar(split.key);
        const value = try p.parseValueAfterKey(&block, split.rest_start, split.rest, 0, 0);
        try raw.append(p.arena, .{ .key = key, .value = value });
    }
    if (raw.items.len == 0) return error.Malformed;

    var out = Out{ .allocator = p.arena };
    var specs = try p.arena.alloc(RawEntrySpec, raw.items.len);
    for (raw.items, 0..) |entry, i| {
        const key_start = out.list.items.len;
        try out.write(entry.key);
        const key_len = out.list.items.len - key_start;
        const value_start = out.list.items.len;
        try emitBlockLines(entry.value, 0, &out);
        const value_len = out.list.items.len - value_start;
        specs[i] = .{
            .key_start = key_start,
            .key_len = key_len,
            .value_start = value_start,
            .value_len = value_len,
        };
    }
    return .{ .specs = specs, .normalized = try out.list.toOwnedSlice(p.arena) };
}

const ParsedPartial = struct {
    specs: []const RawEntrySpec,
    normalized: []const u8,
};

/// Parses leading YAML frontmatter. Returns null before allocating for anything that is not a
/// valid, bounded block; a valid block allocates its entries, normalized text and masked source in
/// `arena` (`error.ArenaCapacity` on exhaustion).
pub fn parse(source: []const u8, arena: *core.BoundedArena) error{ArenaCapacity}!?Parsed {
    const start = bomLen(source);
    if (start >= source.len) return null;
    const open = readLine(source, start, source.len);
    if (!isDelimiter(source[open.start..open.end])) return null;
    if (open.next >= source.len) return null;

    // Locate the closing delimiter first, within both limits.
    var pos = open.next;
    var line_count: u32 = 1; // opener
    var close: ?Line = null;
    while (pos < source.len) {
        if (line_count >= limits.frontmatter_lines_max) return null;
        if (pos >= limits.frontmatter_bytes_max) return null;
        const line = readLine(source, pos, source.len);
        line_count += 1;
        if (line.end > limits.frontmatter_bytes_max) return null;
        if (isDelimiter(source[line.start..line.end])) {
            close = line;
            break;
        }
        pos = line.next;
    }
    const closing = close orelse return null;
    const src_end = closing.end;
    if (src_end > limits.frontmatter_bytes_max) return null;
    if (closing.start <= open.next) return null; // empty frontmatter (no body lines)

    const allocator = arena.allocator();
    var parser = Parser{
        .source = source[0..closing.start],
        .limit = closing.start,
        .arena = allocator,
    };
    const partial = parseBody(&parser, open.next) catch |err| switch (err) {
        error.Malformed => return null,
        error.OutOfMemory => return error.ArenaCapacity,
    };

    const entries = allocator.alloc(Entry, partial.specs.len) catch return error.ArenaCapacity;
    for (partial.specs, 0..) |spec, i| {
        const normalized = partial.normalized;
        entries[i] = .{
            .key = normalized[spec.key_start..][0..spec.key_len],
            .value = normalized[spec.value_start..][0..spec.value_len],
        };
    }

    const masked = allocator.alloc(u8, source.len) catch return error.ArenaCapacity;
    @memcpy(masked, source);
    for (masked[0..src_end]) |*byte| {
        if (byte.* != '\r' and byte.* != '\n') byte.* = ' ';
    }

    assert(entries.len > 0);
    return .{
        .src_start = 0,
        .src_end = @intCast(src_end),
        .entries = entries,
        .masked = masked,
    };
}
