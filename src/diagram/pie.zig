//! Mermaid pie charts (DESIGN §13, M8 task 8b): `pie [showData]`, a title and `"label" : value`
//! sections, laid out exactly as Mermaid's renderer does — a fixed 450×450 chart, radius 185,
//! 40 px margin, d3's labels at 0.75 r, and a right-hand legend. CSS px; the document measures
//! the legend and title text with our shaper and resolves the theme's slice colours.
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

pub const none = std.math.maxInt(u32);
pub const Error = error{ Unsupported, Syntax, TooComplex };

/// Mermaid's pie renderer constants (`pieRenderer.ts` and the `pie` schema defaults).
pub const metrics = struct {
    pub const height: f64 = 450;
    pub const margin: f64 = 40;
    pub const outer_stroke_width: f64 = 2;
    pub const text_position: f64 = 0.75;
    pub const legend_rect_size: f64 = 18;
    pub const legend_spacing: f64 = 4;
    pub const legend_text_css_px: f64 = 17;
    pub const title_css_px: f64 = 25;
    pub const slice_text_css_px: f64 = 17;
    /// `.pieCircle { opacity: 0.7 }` (the fills and strokes share the element's opacity).
    pub const slice_opacity: u8 = 179;
    /// A value whose share rounds below 1 % is not drawn as an arc (Mermaid's own filter).
    pub const min_percent: f64 = 1;
    /// SVG places the percentage text's baseline at the arc centroid; our box is centred, so
    /// lift it by roughly half a 17 px line's x-height to land in the same place.
    pub const slice_label_center_offset: f64 = -6;
};

pub const TextRef = struct { start: u32 = 0, len: u32 = 0 };

pub const Section = struct {
    label: TextRef,
    label_index: u32 = none,
    value: f64 = 0,
};

pub const Model = struct {
    sections: []const Section = &.{},
    labels: []const TextRef = &.{},
    text: []const u8 = &.{},
    show_data: bool = false,
    title_index: u32 = none,
};

pub const LabelBox = @import("label.zig").LabelBox;

pub const Scratch = struct {
    sections: []Section,
    labels: []TextRef,
    text: []u8,
    /// The measured plain labels, filled by the document before `layout`.
    label_boxes: []LabelBox,
    /// The measured legend lines (`label [value]` when `showData`), one per section.
    legend_boxes: []LabelBox,
    slices: []Slice,
    legends: []Legend,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        var scratch: Scratch = undefined;
        scratch.sections = try allocator.alloc(Section, limits.diagram_pie_sections_max);
        errdefer allocator.free(scratch.sections);
        scratch.labels = try allocator.alloc(TextRef, limits.diagram_pie_labels_max);
        errdefer allocator.free(scratch.labels);
        scratch.text = try allocator.alloc(u8, limits.diagram_text_bytes_max);
        errdefer allocator.free(scratch.text);
        scratch.label_boxes = try allocator.alloc(LabelBox, limits.diagram_pie_labels_max);
        errdefer allocator.free(scratch.label_boxes);
        scratch.legend_boxes = try allocator.alloc(LabelBox, limits.diagram_pie_sections_max);
        errdefer allocator.free(scratch.legend_boxes);
        scratch.slices = try allocator.alloc(Slice, limits.diagram_pie_sections_max);
        errdefer allocator.free(scratch.slices);
        scratch.legends = try allocator.alloc(Legend, limits.diagram_pie_sections_max);
        errdefer allocator.free(scratch.legends);
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.sections);
        allocator.free(scratch.labels);
        allocator.free(scratch.text);
        allocator.free(scratch.label_boxes);
        allocator.free(scratch.legend_boxes);
        allocator.free(scratch.slices);
        allocator.free(scratch.legends);
        scratch.* = undefined;
    }
};

pub const Slice = struct {
    section: u32,
    /// Radians clockwise from 12 o'clock.
    start: f64,
    sweep: f64,
    percent: u32,
    /// The percentage label's center.
    label_x: f64,
    label_y: f64,
};

pub const Legend = struct { section: u32, x: f64, y: f64 };

pub const Scene = struct {
    width: f64 = 0,
    height: f64 = 0,
    center_x: f64 = 0,
    center_y: f64 = 0,
    /// The path radius of the slices; the outer circle's stroke reaches `radius + 1`.
    radius: f64 = 0,
    slices: []const Slice = &.{},
    legends: []const Legend = &.{},
    title_index: u32 = none,
    title_x: f64 = 0,
    title_y: f64 = 0,
};

const Parser = struct {
    source: []const u8,
    offset: usize = 0,
    sections: []Section,
    section_count: u32 = 0,
    labels: []TextRef,
    label_count: u32 = 0,
    text: []u8,
    text_len: u32 = 0,
    title_index: u32 = none,
    show_data: bool = false,

    fn model(parser: *const Parser) Model {
        return .{
            .sections = parser.sections[0..parser.section_count],
            .labels = parser.labels[0..parser.label_count],
            .text = parser.text[0..parser.text_len],
            .show_data = parser.show_data,
            .title_index = parser.title_index,
        };
    }

    fn refText(parser: *const Parser, ref: TextRef) []const u8 {
        return parser.text[ref.start..][0..ref.len];
    }

    fn addText(parser: *Parser, bytes: []const u8) Error!TextRef {
        if (parser.text_len + bytes.len > parser.text.len) return error.TooComplex;
        const start = parser.text_len;
        @memcpy(parser.text[start..][0..bytes.len], bytes);
        parser.text_len += @intCast(bytes.len);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    fn addLabel(parser: *Parser, bytes: []const u8) Error!u32 {
        if (bytes.len == 0) return none;
        if (parser.label_count == parser.labels.len) return error.TooComplex;
        parser.labels[parser.label_count] = try parser.addText(bytes);
        parser.label_count += 1;
        return parser.label_count - 1;
    }

    fn addSection(parser: *Parser, label: []const u8, value: f64) Error!void {
        for (parser.sections[0..parser.section_count]) |section| {
            if (std.mem.eql(u8, parser.refText(section.label), label)) return; // Mermaid ignores duplicates
        }
        if (parser.section_count == parser.sections.len) return error.TooComplex;
        parser.sections[parser.section_count] = .{
            .label = try parser.addText(label),
            .label_index = try parser.addLabel(label),
            .value = value,
        };
        parser.section_count += 1;
    }
};

/// The first non-empty line must start with `pie`; `showData` may follow it or stand alone.
pub fn parse(source: []const u8, scratch: Scratch) Error!Model {
    var parser: Parser = .{ .source = source, .sections = scratch.sections, .labels = scratch.labels, .text = scratch.text };
    var saw_header = false;
    while (nextLine(&parser)) |raw| {
        const line = trimComment(raw);
        if (line.len == 0) continue;
        if (!saw_header) {
            const rest = restAfter(line, "pie") orelse return error.Unsupported;
            saw_header = true;
            if (rest.len > 0) {
                if (!showDataKeyword(rest)) return error.Syntax;
                parser.show_data = true;
            }
            continue;
        }
        if (showDataKeyword(line)) {
            parser.show_data = true;
            continue;
        }
        if (restAfter(line, "title")) |title| {
            parser.title_index = try parser.addLabel(std.mem.trim(u8, title, " \t"));
            continue;
        }
        try parseSection(&parser, line);
    }
    if (!saw_header or parser.section_count == 0) return error.Syntax;
    var total: f64 = 0;
    for (parser.sections[0..parser.section_count]) |section| total += section.value;
    if (!(total > 0) or !std.math.isFinite(total)) return error.Syntax;
    return parser.model();
}

fn nextLine(parser: *Parser) ?[]const u8 {
    if (parser.offset >= parser.source.len) return null;
    const start = parser.offset;
    const end = std.mem.indexOfScalarPos(u8, parser.source, start, '\n') orelse parser.source.len;
    parser.offset = end + 1;
    var line = parser.source[start..end];
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    return line;
}

fn trimComment(raw: []const u8) []const u8 {
    const line = std.mem.trim(u8, raw, " \t");
    if (line.len >= 2 and line[0] == '%' and line[1] == '%') return "";
    if (line.len > 0 and line[0] == '#') return "";
    if (std.mem.indexOf(u8, line, "%%")) |comment| return std.mem.trim(u8, line[0..comment], " \t");
    return line;
}

fn restAfter(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, keyword)) return null;
    if (line.len > keyword.len and line[keyword.len] != ' ' and line[keyword.len] != '\t') return null;
    return std.mem.trim(u8, line[keyword.len..], " \t");
}

fn showDataKeyword(line: []const u8) bool {
    return std.ascii.eqlIgnoreCase(line, "showdata");
}

fn parseSection(parser: *Parser, line: []const u8) Error!void {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.Syntax;
    var label = std.mem.trim(u8, line[0..colon], " \t");
    if (label.len >= 2 and label[0] == '"' and label[label.len - 1] == '"') label = label[1 .. label.len - 1];
    if (label.len == 0) return error.Syntax;
    if (label.len > limits.diagram_label_bytes_max) return error.TooComplex;
    const value_text = std.mem.trim(u8, line[colon + 1 ..], " \t");
    if (value_text.len == 0) return error.Syntax;
    const value = std.fmt.parseFloat(f64, value_text) catch return error.Syntax;
    if (!std.math.isFinite(value) or value < 0) return error.Syntax;
    try parser.addSection(label, value);
}

/// The text of one legend entry: the plain label, or `label [value]` with `showData` (Mermaid's
/// `${label} [${value}]`). `buffer` must hold a label plus the value (the parser caps a label at
/// `limits.diagram_label_bytes_max`).
pub fn composeLegend(model: Model, index: u32, buffer: []u8) []const u8 {
    assert(index < model.sections.len);
    const section = model.sections[index];
    const label = model.text[section.label.start..][0..section.label.len];
    if (!model.show_data) return label;
    var value_buffer: [32]u8 = undefined;
    const value = formatValue(&value_buffer, section.value);
    return std.fmt.bufPrint(buffer, "{s} [{s}]", .{ label, value }) catch label;
}

/// A section value as JavaScript's number-to-string would show it (integers without `.0`).
pub fn formatValue(buffer: []u8, value: f64) []const u8 {
    if (value == @floor(value) and @abs(value) < 1e15) {
        return std.fmt.bufPrint(buffer, "{d}", .{@as(i64, @intFromFloat(value))}) catch buffer[0..0];
    }
    return std.fmt.bufPrint(buffer, "{d}", .{value}) catch buffer[0..0];
}

/// Lays a parsed pie out. `boxes` are the measured plain labels; `legend_boxes` the measured
/// legend lines, one per section (the document composes them with `showData`).
pub fn layout(model: Model, boxes: []const LabelBox, legend_boxes: []const LabelBox, scratch: *Scratch) Error!Scene {
    assert(boxes.len == model.labels.len);
    assert(legend_boxes.len == model.sections.len);
    var total: f64 = 0;
    for (model.sections) |section| total += section.value;
    if (!(total > 0)) return error.Syntax;
    var filtered_total: f64 = 0;
    for (model.sections) |section| {
        if (section.value / total * 100 >= metrics.min_percent) filtered_total += section.value;
    }
    if (!(filtered_total > 0)) return error.Syntax;
    const pie_width = metrics.height;
    const radius = @min(pie_width, metrics.height) / 2 - metrics.margin;
    const title_box = if (model.title_index != none) boxes[model.title_index] else LabelBox{};
    var longest_legend: f64 = 0;
    for (legend_boxes) |box| longest_legend = @max(longest_legend, box.width);
    // The chart group is at (225, 225); the right-hand legend starts at 12×18 px and the diagram
    // grows to fit it (and a title wider than the chart).
    var width = pie_width + metrics.margin + metrics.legend_rect_size + metrics.legend_spacing + longest_legend;
    const title_left = pie_width / 2 - title_box.width / 2;
    const shift: f64 = if (title_left < 0) -title_left else 0;
    width += shift;
    const center_x = pie_width / 2 + shift;
    const center_y = metrics.height / 2;
    var angle: f64 = 0;
    var slice_count: usize = 0;
    for (model.sections, 0..) |section, index| {
        const share = section.value / total * 100;
        if (share < metrics.min_percent) continue;
        const sweep = section.value / filtered_total * 2 * std.math.pi;
        const mid = angle + sweep / 2;
        const label_radius = radius * metrics.text_position;
        scratch.slices[slice_count] = .{
            .section = @intCast(index),
            .start = angle,
            .sweep = sweep,
            .percent = @intFromFloat(@round(share)),
            .label_x = center_x + @sin(mid) * label_radius,
            .label_y = center_y - @cos(mid) * label_radius,
        };
        slice_count += 1;
        angle += sweep;
    }
    const legend_height = metrics.legend_rect_size + metrics.legend_spacing;
    const legend_x = center_x + 12 * metrics.legend_rect_size;
    for (model.sections, 0..) |_, index| {
        const offset = legend_height * @as(f64, @floatFromInt(model.sections.len)) / 2;
        scratch.legends[index] = .{
            .section = @intCast(index),
            .x = legend_x,
            .y = center_y + @as(f64, @floatFromInt(index)) * legend_height - offset,
        };
    }
    return .{
        .width = width,
        .height = metrics.height,
        .center_x = center_x,
        .center_y = center_y,
        .radius = radius,
        .slices = scratch.slices[0..slice_count],
        .legends = scratch.legends[0..model.sections.len],
        .title_index = model.title_index,
        .title_x = center_x,
        // The SVG title's baseline is at `-(height - 50) / 2`; centre our measured box so its
        // bottom lands on that line.
        .title_y = center_y - (metrics.height - 50) / 2 - title_box.height / 2,
    };
}

test "pie parser: sections, title and showData" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const model = try parse(
        \\pie showData
        \\  title Pets
        \\  "Dogs" : 386
        \\  "Cats" : 85
        \\  "Rats" : 15
        \\  "Dogs" : 1
        \\
    , scratch);
    try testing.expect(model.show_data);
    try testing.expect(model.title_index != none);
    try testing.expectEqual(@as(usize, 3), model.sections.len);
    try testing.expectEqual(@as(f64, 386), model.sections[0].value);
    try testing.expectEqualStrings("Dogs", model.text[model.sections[0].label.start..][0..model.sections[0].label.len]);
    try testing.expectError(error.Syntax, parse("pie\n\"A\" : -1\n", scratch));
    try testing.expectError(error.Unsupported, parse("sequenceDiagram\nA->>B: x\n", scratch));
}

test "pie: section values format like JavaScript numbers" {
    const testing = std.testing;
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("386", formatValue(&buffer, 386));
    try testing.expectEqualStrings("0", formatValue(&buffer, 0));
    try testing.expectEqualStrings("1.5", formatValue(&buffer, 1.5));
}

test "pie layout: Mermaid's reference chart" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const model = try parse(
        \\pie showData
        \\  title Pets
        \\  "Dogs" : 386
        \\  "Cats" : 85
        \\  "Rats" : 15
        \\
    , scratch);
    for (scratch.label_boxes[0..model.labels.len], 0..) |*box, index| {
        box.* = if (index == model.title_index) .{ .width = 40, .height = 25, .lines = 1 } else .{ .width = 90, .height = 20, .lines = 1 };
    }
    for (scratch.legend_boxes[0..model.sections.len]) |*box| box.* = .{ .width = 100, .height = 20, .lines = 1 };
    const scene = try layout(model, scratch.label_boxes[0..model.labels.len], scratch.legend_boxes[0..model.sections.len], &scratch);
    // Mermaid: 612×450 for this chart (490 px chart + 22 px + 100 px legend), centre (225,225).
    try testing.expectApproxEqAbs(@as(f64, 612), scene.width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 450), scene.height, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 225), scene.center_x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 185), scene.radius, 0.01);
    try testing.expectEqual(@as(usize, 3), scene.slices.len);
    try testing.expectApproxEqAbs(@as(f64, 0), scene.slices[0].start, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 386.0 / 486.0 * 2 * std.math.pi), scene.slices[0].sweep, 1e-9);
    try testing.expectEqual(@as(u32, 79), scene.slices[0].percent);
    try testing.expectApproxEqAbs(@as(f64, 441), scene.legends[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 192), scene.legends[0].y, 0.01);
}

test "pie parser and layout: truncations and mutations never crash" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const source =
        \\pie showData
        \\  title Pets
        \\  "Dogs" : 386
        \\  "Cats" : 85
        \\  "Rats" : 15
        \\
    ;
    var length: usize = 0;
    while (length <= source.len) : (length += 1) {
        const model = parse(source[0..length], scratch) catch continue;
        for (scratch.label_boxes[0..model.labels.len]) |*box| box.* = .{ .width = 1, .height = 1, .lines = 1 };
        for (scratch.legend_boxes[0..model.sections.len]) |*box| box.* = .{ .width = 1, .height = 1, .lines = 1 };
        _ = layout(model, scratch.label_boxes[0..model.labels.len], scratch.legend_boxes[0..model.sections.len], &scratch) catch continue;
    }
    var buffer: [1024]u8 = undefined;
    @memcpy(buffer[0..source.len], source);
    var state: u32 = 0x87654321;
    var round: u32 = 0;
    while (round < 256) : (round += 1) {
        state = state *% 1664525 +% 1013904223;
        const at = state % source.len;
        buffer[at] = @truncate(state >> 8);
        const model = parse(buffer[0..source.len], scratch) catch continue;
        for (scratch.label_boxes[0..model.labels.len]) |*box| box.* = .{ .width = 1, .height = 1, .lines = 1 };
        for (scratch.legend_boxes[0..model.sections.len]) |*box| box.* = .{ .width = 1, .height = 1, .lines = 1 };
        _ = layout(model, scratch.label_boxes[0..model.labels.len], scratch.legend_boxes[0..model.sections.len], &scratch) catch continue;
    }
}
