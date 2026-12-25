//! Wire protocol v2 (DESIGN §8): one frame is `u32 LE length | u8 type | payload`, where the
//! length counts the type byte and the payload. Pure: `parse` reads frames out of received bytes,
//! `encode` writes them. Both directions use it (the server parses what clients send, the CLI
//! parses the server's `ERROR`).
//!
//! Fault model: every byte sequence is either a frame, "not enough bytes yet" (null), or one
//! `ParseError`; nothing in the input can make `parse` read out of bounds or loop. A length over
//! `limits.ipc_frame_bytes_max` is refused from the 4-byte header alone, before its payload is
//! read. Fuzzed (tests below): parse never crashes, and every frame it accepts encodes back to the
//! same bytes.
//!
//! Validation rules (Claude's, ADR-041; each has a test below so it can be overruled):
//! - A frame has a type byte (length ≥ 1). An unknown type is refused, so v2 can grow new types
//!   only with a HELLO version bump.
//! - Fixed-size payloads must be exactly their size (HELLO 3, CURSOR's tail 8): trailing bytes
//!   are an error, not ignored, so a v2 field is never silently dropped by a v1 reader.
//! - A path is absolute (starts with `/`), ≤ `limits.ipc_path_bytes_max`, valid UTF-8, has no
//!   NUL. Not normalised: `/a/../b` is a valid path, resolved by the filesystem like any other.
//! - OPEN's reserved flag bits (2–7) must be 0, so they can be given a meaning later.
//! - HELLO's client kind is 0 (cli) or 1 (nvim). CURSOR's line is 1-based (0 is refused).
//! - BUFFER's text and ERROR's message are bytes as sent; ERROR must be valid UTF-8 (it is shown
//!   to a person), BUFFER is not checked (the cmark bridge handles any bytes, ADR-037).
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

pub const header_bytes = 4;

pub const Type = enum(u8) {
    hello = 0x01,
    open = 0x02,
    buffer = 0x03,
    cursor = 0x04,
    close = 0x05,
    focus = 0x06,
    bdelete = 0x07,
    quit = 0x08,
    @"error" = 0x7F,
};

pub const ClientKind = enum(u8) { cli = 0, nvim = 1 };

pub const OpenFlags = packed struct(u8) {
    new_window: bool = false,
    focus: bool = false,
    reserved: u6 = 0,
};

/// A parsed frame. Slices point into the bytes given to `parse`.
pub const Frame = union(Type) {
    hello: struct { version: u16, client: ClientKind },
    open: struct { flags: OpenFlags, path: []const u8 },
    buffer: struct { path: []const u8, changedtick: u32, text: []const u8 },
    cursor: struct { path: []const u8, line: u32, column: u32 },
    close: []const u8,
    focus: []const u8,
    bdelete: []const u8,
    quit: void,
    @"error": []const u8,
};

pub const ParseError = error{
    /// The length field is over `limits.ipc_frame_bytes_max` (known from the header alone).
    FrameTooLarge,
    /// The length field is 0: no type byte.
    FrameEmpty,
    UnknownType,
    /// The payload doesn't have its type's shape (size, flags, client kind, line, UTF-8).
    BadPayload,
    /// A path that isn't absolute, valid UTF-8 and NUL-free, or is too long.
    BadPath,
};

pub const Split = struct {
    frame: Frame,
    /// Bytes this frame took, header included: the next frame starts there.
    size_bytes: usize,
};

/// The first frame in `bytes`, or null when they hold only part of it (read more, then call
/// again with the same bytes plus the new ones).
pub fn parse(bytes: []const u8) ParseError!?Split {
    if (bytes.len < header_bytes) return null;
    const length = std.mem.readInt(u32, bytes[0..header_bytes], .little);
    if (length == 0) return error.FrameEmpty;
    if (@as(u64, length) + header_bytes > limits.ipc_frame_bytes_max) return error.FrameTooLarge;
    const size_bytes = header_bytes + @as(usize, length);
    if (bytes.len < size_bytes) return null;
    const frame = try parseBody(bytes[header_bytes], bytes[header_bytes + 1 .. size_bytes]);
    return .{ .frame = frame, .size_bytes = size_bytes };
}

fn parseBody(type_byte: u8, payload: []const u8) ParseError!Frame {
    const frame_type = std.enums.fromInt(Type, type_byte) orelse return error.UnknownType;
    switch (frame_type) {
        .hello => {
            if (payload.len != 3) return error.BadPayload;
            const client = std.enums.fromInt(ClientKind, payload[2]) orelse return error.BadPayload;
            return .{ .hello = .{ .version = std.mem.readInt(u16, payload[0..2], .little), .client = client } };
        },
        .open => {
            if (payload.len < 1) return error.BadPayload;
            const flags: OpenFlags = @bitCast(payload[0]);
            if (flags.reserved != 0) return error.BadPayload;
            return .{ .open = .{ .flags = flags, .path = try checkPath(payload[1..]) } };
        },
        .buffer => {
            const split = try splitPath(payload, 4);
            const changedtick = std.mem.readInt(u32, split.tail[0..4], .little);
            return .{ .buffer = .{ .path = split.path, .changedtick = changedtick, .text = split.tail[4..] } };
        },
        .cursor => {
            const split = try splitPath(payload, 8);
            if (split.tail.len != 8) return error.BadPayload;
            const line = std.mem.readInt(u32, split.tail[0..4], .little);
            if (line == 0) return error.BadPayload;
            return .{ .cursor = .{ .path = split.path, .line = line, .column = std.mem.readInt(u32, split.tail[4..8], .little) } };
        },
        .close => return .{ .close = try checkPath(payload) },
        .focus => return .{ .focus = try checkPath(payload) },
        .bdelete => return .{ .bdelete = try checkPath(payload) },
        .quit => {
            if (payload.len != 0) return error.BadPayload;
            return .{ .quit = {} };
        },
        .@"error" => {
            if (!std.unicode.utf8ValidateSlice(payload)) return error.BadPayload;
            return .{ .@"error" = payload };
        },
    }
}

/// `path ‖ 0x00 ‖ tail`, with at least `tail_bytes_min` bytes after the NUL.
fn splitPath(payload: []const u8, tail_bytes_min: usize) ParseError!struct { path: []const u8, tail: []const u8 } {
    const nul = std.mem.indexOfScalar(u8, payload, 0) orelse return error.BadPayload;
    const tail = payload[nul + 1 ..];
    if (tail.len < tail_bytes_min) return error.BadPayload;
    return .{ .path = try checkPath(payload[0..nul]), .tail = tail };
}

fn checkPath(path: []const u8) ParseError![]const u8 {
    if (path.len == 0 or path[0] != '/') return error.BadPath;
    if (path.len > limits.ipc_path_bytes_max) return error.BadPath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPath;
    if (!std.unicode.utf8ValidateSlice(path)) return error.BadPath;
    return path;
}

/// Bytes `frame` takes on the wire, header included.
pub fn encodedBytes(frame: Frame) usize {
    const payload_bytes: usize = switch (frame) {
        .hello => 3,
        .open => |open| 1 + open.path.len,
        .buffer => |buffer| buffer.path.len + 1 + 4 + buffer.text.len,
        .cursor => |cursor| cursor.path.len + 1 + 8,
        .close, .focus, .bdelete, .@"error" => |bytes| bytes.len,
        .quit => 0,
    };
    return header_bytes + 1 + payload_bytes;
}

/// Writes `frame` at the start of `out` and returns the bytes written. The caller sizes `out`
/// with `encodedBytes`; the frame's own fields must be valid (asserted by parsing it back in
/// debug builds would cost a copy, so only the length is asserted here).
pub fn encode(out: []u8, frame: Frame) error{NoSpaceLeft}![]u8 {
    const size_bytes = encodedBytes(frame);
    if (out.len < size_bytes) return error.NoSpaceLeft;
    assert(size_bytes <= limits.ipc_frame_bytes_max);
    std.mem.writeInt(u32, out[0..header_bytes], @intCast(size_bytes - header_bytes), .little);
    out[header_bytes] = @intFromEnum(frame);
    var at: usize = header_bytes + 1;
    switch (frame) {
        .hello => |hello| {
            std.mem.writeInt(u16, out[at..][0..2], hello.version, .little);
            out[at + 2] = @intFromEnum(hello.client);
            at += 3;
        },
        .open => |open| {
            out[at] = @bitCast(open.flags);
            at += 1;
            at += put(out[at..], open.path);
        },
        .buffer => |buffer| {
            at += put(out[at..], buffer.path);
            out[at] = 0;
            std.mem.writeInt(u32, out[at + 1 ..][0..4], buffer.changedtick, .little);
            at += 5;
            at += put(out[at..], buffer.text);
        },
        .cursor => |cursor| {
            at += put(out[at..], cursor.path);
            out[at] = 0;
            std.mem.writeInt(u32, out[at + 1 ..][0..4], cursor.line, .little);
            std.mem.writeInt(u32, out[at + 5 ..][0..4], cursor.column, .little);
            at += 9;
        },
        .close, .focus, .bdelete, .@"error" => |bytes| at += put(out[at..], bytes),
        .quit => {},
    }
    assert(at == size_bytes);
    return out[0..size_bytes];
}

fn put(out: []u8, bytes: []const u8) usize {
    @memcpy(out[0..bytes.len], bytes);
    return bytes.len;
}

const testing = std.testing;

fn expectFrame(expected: Frame, bytes: []const u8) !void {
    const split = (try parse(bytes)).?;
    try testing.expectEqual(bytes.len, split.size_bytes);
    try expectEqualFrames(expected, split.frame);
}

fn expectEqualFrames(expected: Frame, actual: Frame) !void {
    try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .hello => |hello| try testing.expectEqual(hello, actual.hello),
        .open => |open| {
            try testing.expectEqual(open.flags, actual.open.flags);
            try testing.expectEqualStrings(open.path, actual.open.path);
        },
        .buffer => |buffer| {
            try testing.expectEqualStrings(buffer.path, actual.buffer.path);
            try testing.expectEqual(buffer.changedtick, actual.buffer.changedtick);
            try testing.expectEqualStrings(buffer.text, actual.buffer.text);
        },
        .cursor => |cursor| {
            try testing.expectEqualStrings(cursor.path, actual.cursor.path);
            try testing.expectEqual(cursor.line, actual.cursor.line);
            try testing.expectEqual(cursor.column, actual.cursor.column);
        },
        .close => |path| try testing.expectEqualStrings(path, actual.close),
        .focus => |path| try testing.expectEqualStrings(path, actual.focus),
        .bdelete => |path| try testing.expectEqualStrings(path, actual.bdelete),
        .quit => {},
        .@"error" => |message| try testing.expectEqualStrings(message, actual.@"error"),
    }
}

test "parse: every type, byte for byte" {
    try expectFrame(.{ .hello = .{ .version = 1, .client = .nvim } }, "\x04\x00\x00\x00\x01\x01\x00\x01");
    try expectFrame(.{ .open = .{ .flags = .{ .focus = true }, .path = "/a.md" } }, "\x07\x00\x00\x00\x02\x02/a.md");
    try expectFrame(.{ .buffer = .{ .path = "/a.md", .changedtick = 7, .text = "# x\n" } }, "\x0F\x00\x00\x00\x03/a.md\x00\x07\x00\x00\x00# x\n");
    try expectFrame(.{ .cursor = .{ .path = "/a", .line = 3, .column = 0 } }, "\x0C\x00\x00\x00\x04/a\x00\x03\x00\x00\x00\x00\x00\x00\x00");
    try expectFrame(.{ .close = "/a" }, "\x03\x00\x00\x00\x05/a");
    try expectFrame(.{ .focus = "/a" }, "\x03\x00\x00\x00\x06/a");
    try expectFrame(.{ .bdelete = "/a" }, "\x03\x00\x00\x00\x07/a");
    try expectFrame(.{ .quit = {} }, "\x01\x00\x00\x00\x08");
    try expectFrame(.{ .@"error" = "no" }, "\x03\x00\x00\x00\x7Fno");
    // An empty BUFFER (the user deleted everything) and an empty ERROR are frames.
    try expectFrame(.{ .buffer = .{ .path = "/a", .changedtick = 0, .text = "" } }, "\x08\x00\x00\x00\x03/a\x00\x00\x00\x00\x00");
    try expectFrame(.{ .@"error" = "" }, "\x01\x00\x00\x00\x7F");
}

test "parse: partial frames ask for more, two frames come out one at a time" {
    const two = "\x03\x00\x00\x00\x06/a" ++ "\x03\x00\x00\x00\x05/b";
    for (0..7) |len| try testing.expectEqual(null, try parse(two[0..len]));
    const first = (try parse(two)).?;
    try testing.expectEqual(7, first.size_bytes);
    try testing.expectEqualStrings("/a", first.frame.focus);
    try testing.expectEqualStrings("/b", (try parse(two[first.size_bytes..])).?.frame.close);
}

test "parse: the length is checked from the header alone" {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(limits.ipc_frame_bytes_max - header_bytes + 1), .little);
    try testing.expectError(error.FrameTooLarge, parse(&header));
    std.mem.writeInt(u32, &header, std.math.maxInt(u32), .little);
    try testing.expectError(error.FrameTooLarge, parse(&header));
    try testing.expectError(error.FrameEmpty, parse("\x00\x00\x00\x00"));
    // The largest allowed length only waits for its bytes.
    std.mem.writeInt(u32, &header, @intCast(limits.ipc_frame_bytes_max - header_bytes), .little);
    try testing.expectEqual(null, try parse(&header));
}

test "parse: each validation rule" {
    const cases = [_]struct { []const u8, ParseError }{
        .{ "\x01\x00\x00\x00\x09", error.UnknownType },
        .{ "\x01\x00\x00\x00\x00", error.UnknownType },
        // HELLO: exact size, known client kind.
        .{ "\x03\x00\x00\x00\x01\x01\x00", error.BadPayload },
        .{ "\x05\x00\x00\x00\x01\x01\x00\x00\x00", error.BadPayload },
        .{ "\x04\x00\x00\x00\x01\x01\x00\x02", error.BadPayload },
        // OPEN: a flags byte, reserved bits clear, an absolute path.
        .{ "\x01\x00\x00\x00\x02", error.BadPayload },
        .{ "\x04\x00\x00\x00\x02\x04/a", error.BadPayload },
        .{ "\x02\x00\x00\x00\x02\x00", error.BadPath },
        .{ "\x06\x00\x00\x00\x02\x00a.md", error.BadPath },
        .{ "\x05\x00\x00\x00\x02\x00/\x00b", error.BadPath },
        .{ "\x04\x00\x00\x00\x02\x00/\xFF", error.BadPath },
        // BUFFER: a NUL after the path, then 4 bytes of changedtick.
        .{ "\x03\x00\x00\x00\x03/a", error.BadPayload },
        .{ "\x07\x00\x00\x00\x03/a\x00\x01\x00\x00", error.BadPayload },
        .{ "\x06\x00\x00\x00\x03\x00\x01\x00\x00\x00", error.BadPath },
        // CURSOR: exactly 8 bytes after the NUL, line ≥ 1.
        .{ "\x0B\x00\x00\x00\x04/a\x00\x01\x00\x00\x00\x00\x00\x00", error.BadPayload },
        .{ "\x0D\x00\x00\x00\x04/a\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00", error.BadPayload },
        .{ "\x0C\x00\x00\x00\x04/a\x00\x00\x00\x00\x00\x00\x00\x00\x00", error.BadPayload },
        // CLOSE, FOCUS, BDELETE: the whole payload is the path.
        .{ "\x01\x00\x00\x00\x05", error.BadPath },
        .{ "\x02\x00\x00\x00\x06a", error.BadPath },
        .{ "\x01\x00\x00\x00\x07", error.BadPath },
        .{ "\x02\x00\x00\x00\x07a", error.BadPath },
        // QUIT: an empty payload.
        .{ "\x02\x00\x00\x00\x08\x00", error.BadPayload },
        // ERROR: valid UTF-8.
        .{ "\x02\x00\x00\x00\x7F\xC3", error.BadPayload },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {any}\n", .{case[0]});
        try testing.expectError(case[1], parse(case[0]));
    }
    // A path of exactly the limit is accepted, one byte more is not.
    var long: [header_bytes + 2 + limits.ipc_path_bytes_max + 1]u8 = undefined;
    @memset(&long, 'a');
    long[header_bytes + 1] = '/';
    std.mem.writeInt(u32, long[0..4], 1 + limits.ipc_path_bytes_max, .little);
    long[header_bytes] = @intFromEnum(Type.focus);
    try testing.expectEqual(limits.ipc_path_bytes_max, (try parse(long[0 .. long.len - 1])).?.frame.focus.len);
    std.mem.writeInt(u32, long[0..4], 2 + limits.ipc_path_bytes_max, .little);
    try testing.expectError(error.BadPath, parse(&long));
}

test "encode: round-trips through parse" {
    const frames = [_]Frame{
        .{ .hello = .{ .version = 1, .client = .cli } },
        .{ .open = .{ .flags = .{ .new_window = true, .focus = true }, .path = "/home/x/ü.md" } },
        .{ .buffer = .{ .path = "/x.md", .changedtick = 0xDEADBEEF, .text = "a\x00b" } },
        .{ .cursor = .{ .path = "/x.md", .line = 1, .column = 99 } },
        .{ .close = "/x.md" },
        .{ .focus = "/x.md" },
        .{ .bdelete = "/x.md" },
        .{ .quit = {} },
        .{ .@"error" = "protocol version 1 is not supported" },
    };
    var out: [256]u8 = undefined;
    for (frames) |frame| {
        const bytes = try encode(&out, frame);
        try testing.expectEqual(encodedBytes(frame), bytes.len);
        try expectFrame(frame, bytes);
    }
    try testing.expectError(error.NoSpaceLeft, encode(out[0..5], frames[0]));
}

/// Parses `input` as a stream of frames, the way the server does: each accepted frame must encode
/// back to the exact bytes it came from, and the walk must end (each frame takes ≥ 5 bytes).
fn checkStream(input: []const u8) !void {
    var rest = input;
    var out: [512]u8 = undefined;
    while (true) {
        const split = (parse(rest) catch return) orelse return;
        assert(split.size_bytes >= header_bytes + 1 and split.size_bytes <= rest.len);
        if (split.size_bytes <= out.len) {
            const bytes = try encode(&out, split.frame);
            try testing.expectEqualSlices(u8, rest[0..split.size_bytes], bytes);
        }
        rest = rest[split.size_bytes..];
    }
}

test "fuzz: parse never crashes, and what it accepts encodes back to the same bytes" {
    const Context = struct {
        fn testOne(_: @This(), smith: *testing.Smith) anyerror!void {
            var buffer: [512]u8 = undefined;
            const len = smith.slice(&buffer);
            try checkStream(buffer[0..len]);
        }
    };
    try testing.fuzz(Context{}, Context.testOne, .{ .corpus = &.{
        "\x04\x00\x00\x00\x01\x01\x00\x01\x07\x00\x00\x00\x02\x02/a.md",
        "\x0F\x00\x00\x00\x03/a.md\x00\x07\x00\x00\x00# x\n",
        "\x0C\x00\x00\x00\x04/a\x00\x03\x00\x00\x00\x00\x00\x00\x00",
        "\x03\x00\x00\x00\x05/a",
        "\x03\x00\x00\x00\x07/a",
        "\x01\x00\x00\x00\x08",
        "\x03\x00\x00\x00\x7Fno",
    } });
}

test "random streams: parse never crashes (runs in every `zig build test`)" {
    // The fuzzer above runs its corpus only, unless `zig build test --fuzz`. This walks 200 000
    // random streams biased toward valid headers and types, so each rule's branches are reached.
    var prng: std.Random.DefaultPrng = .init(0x1d_c0de);
    const random = prng.random();
    var buffer: [96]u8 = undefined;
    for (0..200_000) |_| {
        const len = random.uintAtMost(usize, buffer.len);
        random.bytes(buffer[0..len]);
        if (len >= 5 and random.boolean()) {
            std.mem.writeInt(u32, buffer[0..4], random.uintAtMost(u32, @intCast(len - 4)), .little);
            const types = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x7F };
            buffer[4] = types[random.uintLessThan(usize, types.len)];
            if (len >= 6 and random.boolean()) buffer[5] = '/';
        }
        try checkStream(buffer[0..len]);
    }
}
