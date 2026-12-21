//! Shared geometry for the structured Mermaid types (DESIGN §13, M8 task 8c): class, state and
//! ER diagrams. Each parser turns its own source into its own model; this module is the common
//! output — boxes, straight line segments, measured text runs — plus the one dagre adapter they
//! all call. CSS px throughout; the document resolves the paint tags and scales to physical px.
const std = @import("std");
const limits = @import("limits");
const layered = @import("layered.zig");
const parser = @import("parser.zig");
const scene = @import("scene.zig");

const assert = std.debug.assert;

pub const Point = layered.Point;
pub const TextRef = parser.TextRef;
pub const LabelBox = layered.LabelBox;
pub const Rgba8 = parser.Rgba8;
pub const Style = parser.Style;

/// A theme colour a structured diagram refers to. The document maps each to its palette tag, so
/// a theme switch only redraws.
pub const Paint = enum(u8) {
    node_fill,
    node_stroke,
    edge,
    text,
    class_text,
    edge_label_bg,
    node_label_bg,
    note_fill,
    note_stroke,
    note_text,
    row_even,
    row_odd,
    start_fill,
    end_ring,
    end_inner,
    gantt_section0,
    gantt_section1,
    gantt_section2,
    gantt_section3,
    gantt_exclude,
    gantt_grid,
    gantt_text_inside,
    gantt_text_strong,
    gantt_text_outside,
    gantt_text_title,
    gantt_task_fill,
    gantt_task_stroke,
    gantt_active_fill,
    gantt_active_stroke,
    gantt_done_fill,
    gantt_done_stroke,
    gantt_crit_fill,
    gantt_crit_stroke,
};

pub const Shape = enum(u8) { rect, ellipse, triangle, diamond };
pub const Align = enum(u8) { center, left, right };

/// A font a text run is measured and drawn with. Mermaid's classic diagrams use 16 px body text,
/// 11 px multiplicities and 14 px ER relationship labels, all at line-height 1.5.
pub const TextStyle = struct {
    font_css: f64 = 16,
    line_height: f64 = 1.5,
    bold: bool = false,
};

pub const Box = struct {
    /// Top-left corner, CSS px.
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    radius: f64 = 0,
    /// Rotation about the box's centre (radians, y down); zero for regular boxes.
    rotation: f32 = 0,
    shape: Shape = .rect,
    fill: ?Paint = null,
    fill_color: ?Rgba8 = null,
    fill_alpha: u8 = 255,
    border: ?Paint = null,
    border_color: ?Rgba8 = null,
    border_alpha: u8 = 255,
    border_width: f64 = 0,
    /// A dashed border (Mermaid's `stroke-dasharray` class/style); the SDF's own border is solid.
    dash: f64 = 0,
};

pub const Line = struct {
    a: Point,
    b: Point,
    width: f64 = 1,
    /// Dash on/off length in CSS px; zero is a solid line.
    dash: f64 = 0,
    paint: Paint = .edge,
    color: ?Rgba8 = null,
};

pub const Text = struct {
    text: TextRef,
    /// The centre of the text's box; `align` decides where the glyphs sit inside it.
    x: f64,
    y: f64,
    width: f64 = 0,
    height: f64 = 0,
    /// The width the text is laid out at (a wrapping measurement); `width` is what it measured.
    wrap: f64 = 1e9,
    alignment: Align = .center,
    paint: Paint = .text,
    color: ?Rgba8 = null,
    style: TextStyle = .{},
    /// When set, the first line's baseline is placed at this y (CSS px) instead of centring the
    /// measured box (SVG `<text y>` semantics, used by gantt).
    baseline_y: ?f64 = null,
    /// A label background drawn immediately behind the text (Mermaid's `.labelBkg`).
    background: ?Paint = null,
    background_color: ?Rgba8 = null,
};

pub const Scene = struct {
    width: f64 = 0,
    height: f64 = 0,
    boxes: []const Box = &.{},
    lines: []const Line = &.{},
    texts: []const Text = &.{},
};

pub const Scratch = struct {
    boxes: []Box,
    lines: []Line,
    texts: []Text,
    box_len: u32 = 0,
    line_len: u32 = 0,
    text_len: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        var scratch: Scratch = undefined;
        scratch.boxes = try allocator.alloc(Box, limits.diagram_boxes_max);
        errdefer allocator.free(scratch.boxes);
        scratch.lines = try allocator.alloc(Line, limits.diagram_box_lines_max);
        errdefer allocator.free(scratch.lines);
        scratch.texts = try allocator.alloc(Text, limits.diagram_box_texts_max);
        scratch.box_len = 0;
        scratch.line_len = 0;
        scratch.text_len = 0;
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.boxes);
        allocator.free(scratch.lines);
        allocator.free(scratch.texts);
        scratch.* = undefined;
    }

    pub fn reset(scratch: *Scratch) void {
        scratch.box_len = 0;
        scratch.line_len = 0;
        scratch.text_len = 0;
    }

    pub fn addBox(scratch: *Scratch, box: Box) error{TooComplex}!void {
        if (scratch.box_len == scratch.boxes.len) return error.TooComplex;
        scratch.boxes[scratch.box_len] = box;
        scratch.box_len += 1;
    }

    pub fn addLine(scratch: *Scratch, line: Line) error{TooComplex}!void {
        if (scratch.line_len == scratch.lines.len) return error.TooComplex;
        scratch.lines[scratch.line_len] = line;
        scratch.line_len += 1;
    }

    pub fn addText(scratch: *Scratch, text: Text) error{TooComplex}!void {
        if (scratch.text_len == scratch.texts.len) return error.TooComplex;
        scratch.texts[scratch.text_len] = text;
        scratch.text_len += 1;
    }
};

/// One edge of the synthetic flowchart graph the layered layout consumes.
pub const EdgeSpec = struct { from: u32, to: u32 };

/// Runs dagre's layered layout over a structured diagram. `nodes` and `parser_edges` are the
/// caller's reusable arrays; only their count and the edge endpoints are read by `layered`.
pub fn runLayered(
    node_sizes: []const LabelBox,
    edges: []const EdgeSpec,
    edge_labels: []const LabelBox,
    options: layered.Options,
    nodes: []parser.Node,
    parser_edges: []parser.Edge,
    scratch: *layered.Scratch,
) layered.Error!layered.Layout {
    assert(edge_labels.len == edges.len);
    if (node_sizes.len > nodes.len or edges.len > parser_edges.len) return error.TooComplex;
    for (nodes[0..node_sizes.len]) |*node| node.* = .{ .id = .{}, .label = .{} };
    for (edges, 0..) |edge, index| parser_edges[index] = .{ .from = edge.from, .to = edge.to };
    const graph: parser.Graph = .{
        .rankdir = options.rankdir,
        .nodes = nodes[0..node_sizes.len],
        .edges = parser_edges[0..edges.len],
        .text = "",
    };
    return layered.layout(graph, node_sizes, edge_labels, options, scratch);
}

/// Where a ray from a box's centre toward `toward` leaves the box (dagre's rect intersection).
pub fn clipRect(center_x: f64, center_y: f64, width: f64, height: f64, toward: Point) Point {
    const dx = toward.x - center_x;
    const dy = toward.y - center_y;
    if (dx == 0 and dy == 0) return .{ .x = center_x, .y = center_y + height / 2 };
    var w = width / 2;
    var h = height / 2;
    if (@abs(dy) * w > @abs(dx) * h) {
        if (dy < 0) h = -h;
        return .{ .x = center_x + h * dx / dy, .y = center_y + h };
    }
    if (dx < 0) w = -w;
    return .{ .x = center_x + w, .y = center_y + w * dy / dx };
}

/// Where a ray from a circle's centre toward `toward` leaves the circle.
pub fn clipCircle(center: Point, radius: f64, toward: Point) Point {
    const dx = toward.x - center.x;
    const dy = toward.y - center.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 1e-9) return .{ .x = center.x, .y = center.y + radius };
    return .{ .x = center.x + dx / len * radius, .y = center.y + dy / len * radius };
}

/// Offsets every primitive so the scene starts at `margin` and returns its bounds. Markers and
/// notes may reach past dagre's own margin; this is where the viewBox accounts for them.
pub fn finish(scratch: *Scratch, margin: f64) Scene {
    var min_x: f64 = std.math.inf(f64);
    var min_y: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    var max_y: f64 = -std.math.inf(f64);
    for (scratch.boxes[0..scratch.box_len]) |box| {
        growBox(&min_x, &min_y, &max_x, &max_y, box);
    }
    for (scratch.lines[0..scratch.line_len]) |line| {
        min_x = @min(min_x, @min(line.a.x, line.b.x));
        max_x = @max(max_x, @max(line.a.x, line.b.x));
        min_y = @min(min_y, @min(line.a.y, line.b.y));
        max_y = @max(max_y, @max(line.a.y, line.b.y));
    }
    for (scratch.texts[0..scratch.text_len]) |text| {
        min_x = @min(min_x, text.x - text.width / 2);
        max_x = @max(max_x, text.x + text.width / 2);
        min_y = @min(min_y, text.y - text.height / 2);
        max_y = @max(max_y, text.y + text.height / 2);
    }
    if (min_x == std.math.inf(f64)) return .{};
    const offset_x = margin - min_x;
    const offset_y = margin - min_y;
    for (scratch.boxes[0..scratch.box_len]) |*box| {
        box.x += offset_x;
        box.y += offset_y;
    }
    for (scratch.lines[0..scratch.line_len]) |*line| {
        line.a.x += offset_x;
        line.a.y += offset_y;
        line.b.x += offset_x;
        line.b.y += offset_y;
    }
    for (scratch.texts[0..scratch.text_len]) |*text| {
        text.x += offset_x;
        text.y += offset_y;
    }
    return .{
        .width = max_x - min_x + 2 * margin,
        .height = max_y - min_y + 2 * margin,
        .boxes = scratch.boxes[0..scratch.box_len],
        .lines = scratch.lines[0..scratch.line_len],
        .texts = scratch.texts[0..scratch.text_len],
    };
}

fn growBox(min_x: *f64, min_y: *f64, max_x: *f64, max_y: *f64, box: Box) void {
    if (box.rotation == 0) {
        min_x.* = @min(min_x.*, box.x);
        min_y.* = @min(min_y.*, box.y);
        max_x.* = @max(max_x.*, box.x + box.width);
        max_y.* = @max(max_y.*, box.y + box.height);
        return;
    }
    const cx = box.x + box.width / 2;
    const cy = box.y + box.height / 2;
    const hw = box.width / 2;
    const hh = box.height / 2;
    const cos = @cos(box.rotation);
    const sin = @sin(box.rotation);
    const corners = [_]Point{
        .{ .x = -hw, .y = -hh }, .{ .x = hw, .y = -hh },
        .{ .x = hw, .y = hh },   .{ .x = -hw, .y = hh },
    };
    for (corners) |corner| {
        const x = cx + corner.x * cos - corner.y * sin;
        const y = cy + corner.x * sin + corner.y * cos;
        min_x.* = @min(min_x.*, x);
        min_y.* = @min(min_y.*, y);
        max_x.* = @max(max_x.*, x);
        max_y.* = @max(max_y.*, y);
    }
}

/// A straight polyline's samples as line primitives, one per segment.
pub fn addPolyline(scratch: *Scratch, points: []const Point, width: f64, dash: f64, paint: Paint, color: ?Rgba8) error{TooComplex}!void {
    for (points[1..], 1..) |point, index| {
        const previous = points[index - 1];
        const dx = point.x - previous.x;
        const dy = point.y - previous.y;
        if (dx * dx + dy * dy < 1e-6) continue;
        try scratch.addLine(.{ .a = previous, .b = point, .width = width, .dash = dash, .paint = paint, .color = color });
    }
}

test "primitive: rect and circle clips reach the border" {
    const testing = std.testing;
    const rect = clipRect(10, 10, 20, 10, .{ .x = 10, .y = 100 });
    try testing.expectApproxEqAbs(@as(f64, 10), rect.x, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 15), rect.y, 1e-9);
    const circle = clipCircle(.{ .x = 0, .y = 0 }, 7, .{ .x = 100, .y = 0 });
    try testing.expectApproxEqAbs(@as(f64, 7), circle.x, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0), circle.y, 1e-9);
}

test "primitive: finish offsets a scene to the margin" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    try scratch.addBox(.{ .x = 10, .y = 20, .width = 30, .height = 40, .fill = .node_fill });
    const result = finish(&scratch, 8);
    try testing.expectApproxEqAbs(@as(f64, 8), scratch.boxes[0].x, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 8), scratch.boxes[0].y, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 46), result.width, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 56), result.height, 1e-9);
}
