//! Test-only reader for the pinned github-markdown-css (build.zig.zon, ADR-025). `theme.zig` and
//! `metrics.zig` keep hand-readable tables; their tests use this file to prove the tables still
//! match the pin, so a pin bump turns every changed value into a named test failure.
//!
//! Only `test` blocks import this file, so the 31 KB stylesheet never reaches `mdr`.
//!
//! It reads just the shapes the generated stylesheet uses, not CSS in general:
//! - custom properties as `--name: value;`, one per line, inside a block that starts at a marker
//!   comment (`/*light */`, `/*dark */`) or at the first `.markdown-body {`, up to the next `}`;
//! - colours as `#rgb`, `#rrggbb` or `#rrggbbaa`, or `var(--other)` naming a property of the same block;
//! - rules as `selector,\nselector {\n  prop: value;\n}`, with no nesting except `@media` wrappers.
//! Fault model: anything else is a test failure (`error.CssShape`), never a guess.
const std = @import("std");
const theme = @import("theme.zig");

const Rgba8 = theme.Rgba8;

pub const text: []const u8 = @embedFile("github-markdown.css");

pub const Error = error{CssShape};

/// The custom properties of one block, as raw text.
pub const Block = struct {
    body: []const u8,

    /// The block that starts at `marker`. The light and dark blocks start at their comment; the
    /// base block (sizes, weights, font stacks) at the first `.markdown-body {`.
    pub fn find(marker: []const u8) Error!Block {
        const start = std.mem.find(u8, text, marker) orelse return error.CssShape;
        const end = std.mem.findScalarPos(u8, text, start, '}') orelse return error.CssShape;
        return .{ .body = text[start + marker.len .. end] };
    }

    /// The raw value of custom property `name` (with its leading `--`), or null if this block
    /// doesn't declare it.
    pub fn value(block: Block, name: []const u8) ?[]const u8 {
        var it = block.properties();
        while (it.next()) |property| {
            if (std.mem.eql(u8, property.name, name)) return property.value;
        }
        return null;
    }

    pub const Resolved = union(enum) {
        color: Rgba8,
        /// The chain ends in `var(--x)` where this block has no `--x`. In CSS the property is then
        /// invalid at computed-value time (`background-color` → transparent).
        undefined_var: []const u8,
    };

    /// Follows `var()` references inside this block, then parses the colour.
    pub fn color(block: Block, name: []const u8) Error!Resolved {
        var current = name;
        for (0..8) |_| {
            const raw = block.value(current) orelse return .{ .undefined_var = current };
            if (varTarget(raw)) |target| {
                current = target;
                continue;
            }
            return .{ .color = try parseHex(raw) };
        }
        return error.CssShape; // a var() cycle or a chain longer than the stylesheet uses
    }

    pub fn properties(block: Block) PropertyIterator {
        return .{ .lines = std.mem.splitScalar(u8, block.body, '\n') };
    }
};

pub const Property = struct { name: []const u8, value: []const u8 };

pub const PropertyIterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn next(it: *PropertyIterator) ?Property {
        while (it.lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (!std.mem.startsWith(u8, line, "--")) continue;
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            const value = std.mem.trim(u8, line[colon + 1 ..], " ;");
            return .{ .name = line[0..colon], .value = value };
        }
        return null;
    }
};

/// `var(--x)` → `--x`; anything else (including a `var()` with a fallback) → null.
fn varTarget(raw: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, raw, "var(--") or raw[raw.len - 1] != ')') return null;
    const inner = raw["var(".len .. raw.len - 1];
    if (std.mem.findScalar(u8, inner, ',') != null) return null;
    return inner;
}

/// `#rgb`, `#rrggbb` or `#rrggbbaa` (case-insensitive) → straight-alpha sRGB bytes.
pub fn parseHex(raw: []const u8) Error!Rgba8 {
    if (raw.len < 1 or raw[0] != '#') return error.CssShape;
    const digits = raw[1..];
    var nibbles: [8]u8 = undefined;
    switch (digits.len) {
        3 => for (digits, 0..) |d, i| {
            nibbles[2 * i] = try nibble(d);
            nibbles[2 * i + 1] = nibbles[2 * i];
        },
        6, 8 => for (digits, 0..) |d, i| {
            nibbles[i] = try nibble(d);
        },
        else => return error.CssShape,
    }
    const byte = struct {
        fn at(n: []const u8, i: usize) u8 {
            return n[2 * i] << 4 | n[2 * i + 1];
        }
    }.at;
    return .{
        .r = byte(&nibbles, 0),
        .g = byte(&nibbles, 1),
        .b = byte(&nibbles, 2),
        .a = if (digits.len == 8) byte(&nibbles, 3) else 255,
    };
}

fn nibble(d: u8) Error!u8 {
    return switch (d) {
        '0'...'9' => d - '0',
        'a'...'f' => d - 'a' + 10,
        'A'...'F' => d - 'A' + 10,
        else => error.CssShape,
    };
}

/// True if some rule lists exactly `selector` (one of its comma-separated selectors) and declares
/// `declaration` (`prop: value`, without the `;`). Other rules for the same selector may override
/// it: callers transcribe the declaration that wins the cascade and say so where it isn't obvious.
pub fn hasDeclaration(selector: []const u8, declaration: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, text, pos, '{')) |open| : (pos = open + 1) {
        const close = std.mem.findScalarPos(u8, text, open, '}') orelse return false;
        if (!listsSelector(text[lastBoundary(open)..open], selector)) continue;
        var decls = std.mem.splitScalar(u8, text[open + 1 .. close], ';');
        while (decls.next()) |decl| {
            if (std.mem.eql(u8, std.mem.trim(u8, decl, " \t\r\n"), declaration)) return true;
        }
    }
    return false;
}

/// Start of the selector list ending at `open`: just after the previous `}`, `{` or `;`.
fn lastBoundary(open: usize) usize {
    var i = open;
    while (i > 0) : (i -= 1) {
        switch (text[i - 1]) {
            '}', '{', ';' => return i,
            else => {},
        }
    }
    return 0;
}

fn listsSelector(head: []const u8, selector: []const u8) bool {
    var it = std.mem.splitScalar(u8, head, ',');
    while (it.next()) |candidate| {
        if (std.mem.eql(u8, std.mem.trim(u8, candidate, " \t\r\n"), selector)) return true;
    }
    return false;
}

test parseHex {
    try std.testing.expectEqual(Rgba8{ .r = 0xff, .g = 0xff, .b = 0xff }, try parseHex("#fff"));
    try std.testing.expectEqual(Rgba8{ .r = 0x1f, .g = 0x23, .b = 0x28 }, try parseHex("#1F2328"));
    try std.testing.expectEqual(Rgba8{ .r = 0xd1, .g = 0xd9, .b = 0xe0, .a = 0xb3 }, try parseHex("#d1d9e0b3"));
    try std.testing.expectError(error.CssShape, parseHex("Highlight"));
    try std.testing.expectError(error.CssShape, parseHex("#12345"));
    try std.testing.expectError(error.CssShape, parseHex("#ggg"));
}

test "Block resolves var() chains and reports undefined targets" {
    const light = try Block.find("/*light */");
    // `--focus-outlineColor: var(--borderColor-accent-emphasis)` → `#0969da`.
    try std.testing.expectEqual(Block.Resolved{ .color = .{ .r = 0x09, .g = 0x69, .b = 0xda } }, try light.color("--focus-outlineColor"));
    // The stylesheet never defines `--bgColor-danger-muted` (ADR-025 fills it from GitHub.com).
    const illegal = try light.color("--color-prettylights-syntax-invalid-illegal-bg");
    try std.testing.expectEqualStrings("--bgColor-danger-muted", illegal.undefined_var);
    // The dark block is a different block: same name, different value.
    const dark = try Block.find("/*dark */");
    try std.testing.expectEqual(Block.Resolved{ .color = .{ .r = 0x0d, .g = 0x11, .b = 0x17 } }, try dark.color("--bgColor-default"));
}

test hasDeclaration {
    try std.testing.expect(hasDeclaration(".markdown-body h1", "font-size: 2em"));
    // A selector inside a multi-line selector list.
    try std.testing.expect(hasDeclaration(".markdown-body h3", "line-height: 1.25"));
    try std.testing.expect(!hasDeclaration(".markdown-body h1", "font-size: 3em"));
    try std.testing.expect(!hasDeclaration(".markdown-body h", "font-size: 2em"));
}
