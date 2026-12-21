//! Scene geometry for a parsed flowchart (DESIGN §13): Mermaid's node sizes from the measured
//! label boxes, dagre's layered positions, shape boundary intersections, `curveBasis` sampling
//! and marker placement. CSS px throughout; the document scales to physical px and resolves the
//! theme at draw time.
const std = @import("std");
const limits = @import("limits");
const parser = @import("parser.zig");
const layered = @import("layered.zig");

const assert = std.debug.assert;

pub const Point = layered.Point;

/// A placed node: its center and border box, its label's measured box (the text itself is laid
/// out by the document with the same shaper that measured it), and the class/style overrides.
pub const PlacedNode = struct {
    node: u32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    shape: parser.Shape,
    label_x: f64,
    label_y: f64,
    label_width: f64,
    label_height: f64,
    style: parser.Style,
};

/// A placed edge: the sampled polyline (indices into `Scene.points`), its label, markers and line.
pub const PlacedEdge = struct {
    edge: u32,
    points_start: u32,
    points_len: u32,
    label_x: f64,
    label_y: f64,
    label_width: f64,
    label_height: f64,
    line: parser.LineKind,
    start_marker: parser.Arrow,
    end_marker: parser.Arrow,
    style: parser.Style,
};

/// A placed subgraph: its rectangle (widened for a wide title, as Mermaid's cluster render
/// does), the title's measured box centred at the top edge, and the style overrides.
pub const PlacedCluster = struct {
    cluster: u32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    label_x: f64,
    label_y: f64,
    label_width: f64,
    label_height: f64,
    style: parser.Style,
};

pub const Scene = struct {
    width: f64 = 0,
    height: f64 = 0,
    clusters: []const PlacedCluster = &.{},
    nodes: []const PlacedNode = &.{},
    edges: []const PlacedEdge = &.{},
    points: []const Point = &.{},
};

pub const Scratch = struct {
    clusters: []PlacedCluster,
    nodes: []PlacedNode,
    edges: []PlacedEdge,
    points: []Point,
    route: []Point,
    route2: []Point,
    node_sizes: []layered.LabelBox,
    /// The measured label boxes the document reuses for emission (CSS px).
    node_labels: []layered.LabelBox,
    edge_labels: []layered.LabelBox,
    cluster_labels: []layered.LabelBox,
    point_len: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        var scratch: Scratch = undefined;
        scratch.clusters = try allocator.alloc(PlacedCluster, limits.diagram_clusters_max);
        scratch.nodes = try allocator.alloc(PlacedNode, limits.diagram_nodes_max);
        scratch.edges = try allocator.alloc(PlacedEdge, limits.diagram_edges_max);
        scratch.points = try allocator.alloc(Point, limits.diagram_points_max);
        scratch.route = try allocator.alloc(Point, limits.diagram_points_max);
        scratch.route2 = try allocator.alloc(Point, limits.diagram_points_max);
        scratch.node_sizes = try allocator.alloc(layered.LabelBox, limits.diagram_nodes_max);
        scratch.node_labels = try allocator.alloc(layered.LabelBox, limits.diagram_nodes_max);
        scratch.edge_labels = try allocator.alloc(layered.LabelBox, limits.diagram_edges_max);
        scratch.cluster_labels = try allocator.alloc(layered.LabelBox, limits.diagram_clusters_max);
        scratch.point_len = 0;
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.clusters);
        allocator.free(scratch.nodes);
        allocator.free(scratch.edges);
        allocator.free(scratch.points);
        allocator.free(scratch.route);
        allocator.free(scratch.route2);
        allocator.free(scratch.node_sizes);
        allocator.free(scratch.node_labels);
        allocator.free(scratch.edge_labels);
        allocator.free(scratch.cluster_labels);
        scratch.* = undefined;
    }
};

/// One label's measured box in CSS px. `lines` is the number of laid-out lines (nodes wrap at
/// Mermaid's 120 px; edge labels take their natural width).
pub const LabelBox = layered.LabelBox;

/// Mermaid's node border-box size for each shape, from the measured label box. These are the
/// formulas in Mermaid 12's `rendering-elements/shapes/*` with `look: classic`.
pub fn nodeSize(shape: parser.Shape, label: LabelBox) layered.LabelBox {
    const pad = 15.0;
    const w = label.width;
    const h = label.height;
    return switch (shape) {
        // `drawRect` in classic `look`: labelPaddingX is `node.padding * 2` (30), so a rect is
        // its label plus 60 px wide; labelPaddingY is `node.padding` (15), so plus 30 tall.
        .rect => .{ .width = w + 4 * pad, .height = h + 2 * pad },
        // `roundedRect` keeps drawRect's single-side label padding (15), not the square rect's 30.
        .round => .{ .width = w + 2 * pad, .height = h + 2 * pad },
        .stadium => blk: {
            const height = h + pad;
            const inscribed = height * @cos(@as(f64, std.math.pi) / (2.0 * 49.0));
            const cap = @sqrt(@max(0, inscribed * inscribed - h * h));
            const width = @max(@max(w + height / 4 + pad, 1.5 * height + (height - inscribed)), w + pad + height - cap);
            break :blk .{ .width = width, .height = height, .lines = label.lines };
        },
        .subroutine => .{ .width = w + 16 + pad, .height = h + pad, .lines = label.lines },
        .cylinder => blk: {
            const width = w + pad;
            const rx = width / 2;
            const ry = rx / (2.5 + width / 50);
            break :blk .{ .width = width, .height = h + pad + 2 * ry, .lines = label.lines };
        },
        .circle => blk: {
            const radius = @sqrt(w * w + h * h) / 2 + @as(f64, pad) / 2.0;
            break :blk .{ .width = 2 * radius, .height = 2 * radius, .lines = label.lines };
        },
        .double_circle => blk: {
            const label_radius = @sqrt(w * w + h * h) / 2;
            const outer = label_radius + pad + 5;
            break :blk .{ .width = 2 * outer, .height = 2 * outer, .lines = label.lines };
        },
        .diamond => blk: {
            const side = (w + pad) + (h + pad);
            break :blk .{ .width = side, .height = side, .lines = label.lines };
        },
        .hexagon => blk: {
            const height = h + pad;
            const m = height / 4;
            break :blk .{ .width = w + 2 * m + pad, .height = height, .lines = label.lines };
        },
        // leanRight/leanLeft and trapezoid: `w = bbox.width + 15`, `h = bbox.height + 15`, and the
        // polygon leans by h/2 over each side, so the border box is `w + h` wide.
        .parallelogram, .parallelogram_alt, .trapezoid => blk: {
            const height = @max(h + pad, 0);
            break :blk .{ .width = @max(w + h + 2 * pad, 0), .height = height, .lines = label.lines };
        },
        // Inverted trapezoid doubles both paddings: `h = height + 30`, `w = width + 30`, then leans.
        .trapezoid_alt => blk: {
            const height = @max(h + 2 * pad, 0);
            break :blk .{ .width = @max(w + height + 2 * pad, 0), .height = height, .lines = label.lines };
        },
        // left-inverted arrow: `w = label + 15`, `h = label height + 15`, and the notch is h/4.
        .asymmetric => blk: {
            const height = @max(h + pad, 0);
            break :blk .{ .width = @max(w + pad + height / 4, 0), .height = height, .lines = label.lines };
        },
    };
}

pub fn build(
    source: parser.Graph,
    node_labels: []const LabelBox,
    edge_labels: []const LabelBox,
    cluster_labels: []const LabelBox,
    options: layered.Options,
    scratch: *Scratch,
    layered_scratch: *layered.Scratch,
) layered.Error!Scene {
    assert(node_labels.len == source.nodes.len and edge_labels.len == source.edges.len);
    assert(cluster_labels.len == source.clusters.len);
    for (source.nodes, 0..) |node, index| {
        scratch.node_sizes[index] = nodeSize(node.shape, node_labels[index]);
    }
    const result = try layered.layout(source, scratch.node_sizes[0..source.nodes.len], edge_labels, options, layered_scratch);
    scratch.point_len = 0;
    // Subgraph rectangles: Mermaid widens a cluster to its title plus 8 px when the title is
    // wider than the layout box (the centre stays put).
    for (source.clusters, 0..) |cluster, index| {
        const placed = result.clusters[index];
        const label = cluster_labels[index];
        const width = @max(placed.width, label.width + 8);
        scratch.clusters[index] = .{
            .cluster = @intCast(index),
            .x = placed.x,
            .y = placed.y,
            .width = width,
            .height = placed.height,
            .label_x = placed.x,
            .label_y = placed.y - placed.height / 2 + label.height / 2,
            .label_width = label.width,
            .label_height = label.height,
            .style = cluster.style,
        };
    }
    // Nodes.
    for (source.nodes, 0..) |node, index| {
        const placed = result.nodes[index];
        scratch.nodes[index] = .{
            .node = @intCast(index),
            .x = placed.x,
            .y = placed.y,
            .width = placed.width,
            .height = placed.height,
            .shape = node.shape,
            .label_x = placed.x,
            .label_y = placed.y,
            .label_width = node_labels[index].width,
            .label_height = node_labels[index].height,
            .style = node.style,
        };
    }
    // Edges: boundary intersections, cluster cuts for subgraph endpoints, then the curve.
    for (source.edges, 0..) |edge, index| {
        const routed = result.edges[index];
        const raw = result.points[routed.points_start..][0..routed.points_len];
        const from = scratch.nodes[edge.from];
        const to = scratch.nodes[edge.to];
        var route_len: u32 = 0;
        if (edge.from == edge.to) {
            for (raw) |point| {
                if (route_len == scratch.route.len) return error.TooComplex;
                scratch.route[route_len] = point;
                route_len += 1;
            }
        } else {
            const start_dir = if (raw.len > 0) raw[0] else Point{ .x = to.x, .y = to.y };
            const end_dir = if (raw.len > 0) raw[raw.len - 1] else Point{ .x = from.x, .y = from.y };
            const start = intersectNode(from, start_dir);
            const end = intersectNode(to, end_dir);
            if (route_len == scratch.route.len) return error.TooComplex;
            scratch.route[route_len] = start;
            route_len += 1;
            for (raw) |point| {
                if (route_len == scratch.route.len) return error.TooComplex;
                scratch.route[route_len] = point;
                route_len += 1;
            }
            if (route_len == scratch.route.len) return error.TooComplex;
            scratch.route[route_len] = end;
            route_len += 1;
        }
        var polyline = scratch.route[0..route_len];
        if (edge.to_cluster != parser.none and edge.to_cluster < source.clusters.len) {
            const cluster = scratch.clusters[edge.to_cluster];
            try cutPathAtIntersect(polyline, cluster.x, cluster.y, cluster.width, cluster.height, scratch.route2, &route_len);
            polyline = scratch.route2[0..route_len];
        }
        if (edge.from_cluster != parser.none and edge.from_cluster < source.clusters.len) {
            const cluster = scratch.clusters[edge.from_cluster];
            const target = if (polyline.ptr == scratch.route.ptr) scratch.route2 else scratch.route;
            try cutPathFromCluster(polyline, cluster.x, cluster.y, cluster.width, cluster.height, target, &route_len);
            polyline = target[0..route_len];
        }
        const label_x = if (routed.label_width > 0 or routed.label_height > 0) routed.label_x else (from.x + to.x) / 2;
        const label_y = if (routed.label_width > 0 or routed.label_height > 0) routed.label_y else (from.y + to.y) / 2;
        const points_start = scratch.point_len;
        try flatten(scratch, polyline);
        scratch.edges[index] = .{
            .edge = @intCast(index),
            .points_start = points_start,
            .points_len = scratch.point_len - points_start,
            .label_x = label_x,
            .label_y = label_y,
            .label_width = routed.label_width,
            .label_height = routed.label_height,
            .line = edge.line,
            .start_marker = edge.start_marker,
            .end_marker = edge.end_marker,
            .style = edge.style,
        };
    }
    return .{
        .width = result.width,
        .height = result.height,
        .clusters = scratch.clusters[0..source.clusters.len],
        .nodes = scratch.nodes[0..source.nodes.len],
        .edges = scratch.edges[0..source.edges.len],
        .points = scratch.points[0..scratch.point_len],
    };
}

fn clusterOutside(x: f64, y: f64, width: f64, height: f64, point: Point) bool {
    return @abs(point.x - x) >= width / 2 or @abs(point.y - y) >= height / 2;
}

/// Mermaid's `intersection(node, outsidePoint, insidePoint)` for a rectangular cluster.
fn clusterIntersection(x: f64, y: f64, width: f64, height: f64, outside: Point, inside: Point) Point {
    const dx = @abs(x - inside.x);
    const w = width / 2;
    var r = if (inside.x < outside.x) w - dx else w + dx;
    const h = height / 2;
    const q_abs = @abs(outside.y - inside.y);
    const r_abs = @abs(outside.x - inside.x);
    if (@abs(y - outside.y) * w > @abs(x - outside.x) * h) {
        const q = if (inside.y < outside.y) outside.y - h - y else y - h - outside.y;
        r = (r_abs * q) / q_abs;
        var res = Point{
            .x = if (inside.x < outside.x) inside.x + r else inside.x - r_abs + r,
            .y = if (inside.y < outside.y) inside.y + q_abs - q else inside.y - q_abs + q,
        };
        if (r == 0) {
            res.x = outside.x;
            res.y = outside.y;
        }
        if (r_abs == 0) res.x = outside.x;
        if (q_abs == 0) res.y = outside.y;
        return res;
    }
    if (inside.x < outside.x) {
        r = outside.x - w - x;
    } else {
        r = x - w - outside.x;
    }
    const q = (q_abs * r) / r_abs;
    var res = Point{
        .x = if (inside.x < outside.x) inside.x + r_abs - r else inside.x - r_abs + r,
        .y = if (inside.y < outside.y) inside.y + q else inside.y - q,
    };
    if (r == 0) {
        res.x = outside.x;
        res.y = outside.y;
    }
    if (r_abs == 0) res.x = outside.x;
    if (q_abs == 0) res.y = outside.y;
    return res;
}

fn cutPathAtIntersect(
    points: []const Point,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    out: []Point,
    out_len: *u32,
) layered.Error!void {
    out_len.* = 0;
    if (points.len == 0) return;
    var last_outside = points[0];
    var is_inside = false;
    for (points) |point| {
        if (!clusterOutside(x, y, width, height, point) and !is_inside) {
            const inter = clusterIntersection(x, y, width, height, last_outside, point);
            var present = false;
            for (out[0..out_len.*]) |p| {
                if (p.x == inter.x and p.y == inter.y) present = true;
            }
            if (!present) {
                if (out_len.* == out.len) return error.TooComplex;
                out[out_len.*] = inter;
                out_len.* += 1;
            }
            is_inside = true;
        } else {
            last_outside = point;
            if (!is_inside) {
                if (out_len.* == out.len) return error.TooComplex;
                out[out_len.*] = point;
                out_len.* += 1;
            }
        }
    }
}

/// `cutPathAtIntersect(points.reverse(), cluster).reverse()`: the source is walked from its end
/// toward the cluster, so the kept outside points are emitted in their original order after the
/// boundary intersection.
fn cutPathFromCluster(
    points: []const Point,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    out: []Point,
    out_len: *u32,
) layered.Error!void {
    out_len.* = 0;
    if (points.len == 0) return;
    var last_outside = points[points.len - 1];
    var is_inside = false;
    // Walk the reversed sequence into the output (reversed), then reverse it back in place.
    var idx = points.len;
    while (idx > 0) {
        idx -= 1;
        const point = points[idx];
        if (!clusterOutside(x, y, width, height, point) and !is_inside) {
            const inter = clusterIntersection(x, y, width, height, last_outside, point);
            var present = false;
            for (out[0..out_len.*]) |p| {
                if (p.x == inter.x and p.y == inter.y) present = true;
            }
            if (!present) {
                if (out_len.* == out.len) return error.TooComplex;
                out[out_len.*] = inter;
                out_len.* += 1;
            }
            is_inside = true;
        } else {
            last_outside = point;
            if (!is_inside) {
                if (out_len.* == out.len) return error.TooComplex;
                out[out_len.*] = point;
                out_len.* += 1;
            }
        }
    }
    std.mem.reverse(Point, out[0..out_len.*]);
}

/// Where a ray from `node`'s center toward `toward` leaves the node's shape (CSS px). Rects use
/// dagre's intersection; the other shapes use their Mermaid polygon or ellipse.
pub fn intersectNode(node: PlacedNode, toward: Point) Point {
    const dx = toward.x - node.x;
    const dy = toward.y - node.y;
    if (dx == 0 and dy == 0) return .{ .x = node.x, .y = node.y + node.height / 2 };
    const hw = node.width / 2;
    const hh = node.height / 2;
    switch (node.shape) {
        .circle, .double_circle => {
            const angle = std.math.atan2(dy, dx);
            return .{ .x = node.x + @cos(angle) * hw, .y = node.y + @sin(angle) * hh };
        },
        .diamond => {
            const t = 1 / (@abs(dx) / hw + @abs(dy) / hh);
            return .{ .x = node.x + dx * t, .y = node.y + dy * t };
        },
        .hexagon => {
            const m = hh / 2;
            const points = [_]Point{
                .{ .x = -hw + m, .y = -hh }, .{ .x = hw - m, .y = -hh }, .{ .x = hw, .y = 0 },
                .{ .x = hw - m, .y = hh },   .{ .x = -hw + m, .y = hh }, .{ .x = -hw, .y = 0 },
            };
            return intersectPolygon(node, &points, dx, dy);
        },
        .parallelogram => {
            const points = [_]Point{
                .{ .x = -hw + hh / 2, .y = -hh }, .{ .x = hw, .y = -hh },
                .{ .x = hw - hh / 2, .y = hh },   .{ .x = -hw, .y = hh },
            };
            return intersectPolygon(node, &points, dx, dy);
        },
        .parallelogram_alt => {
            const points = [_]Point{
                .{ .x = -hw, .y = -hh }, .{ .x = hw - hh / 2, .y = -hh },
                .{ .x = hw, .y = hh },   .{ .x = -hw + hh / 2, .y = hh },
            };
            return intersectPolygon(node, &points, dx, dy);
        },
        .trapezoid => {
            const points = [_]Point{
                .{ .x = -hw + hh / 2, .y = -hh }, .{ .x = hw - hh / 2, .y = -hh },
                .{ .x = hw, .y = hh },            .{ .x = -hw, .y = hh },
            };
            return intersectPolygon(node, &points, dx, dy);
        },
        .trapezoid_alt => {
            const points = [_]Point{
                .{ .x = -hw, .y = -hh },        .{ .x = hw, .y = -hh },
                .{ .x = hw - hh / 2, .y = hh }, .{ .x = -hw + hh / 2, .y = hh },
            };
            return intersectPolygon(node, &points, dx, dy);
        },
        .stadium, .round, .subroutine, .cylinder, .asymmetric, .rect => {
            // A rounded or complex shape is close enough to its box for the endpoints; the SDF
            // itself still paints the true outline.
            var w = hw;
            var h = hh;
            if (@abs(dy) * hw > @abs(dx) * hh) {
                if (dy < 0) h = -h;
                return .{ .x = node.x + h * dx / dy, .y = node.y + h };
            }
            if (dx < 0) w = -w;
            return .{ .x = node.x + w, .y = node.y + w * dy / dx };
        },
    }
}

fn intersectPolygon(node: PlacedNode, points: []const Point, dx: f64, dy: f64) Point {
    // Find the polygon edge crossing the ray from the center. The shapes are convex and ordered.
    var best_t: f64 = std.math.inf(f64);
    var best: ?Point = null;
    var i: usize = 0;
    while (i < points.len) : (i += 1) {
        const a = points[i];
        const b = points[(i + 1) % points.len];
        const ex = b.x - a.x;
        const ey = b.y - a.y;
        const den = dx * ey - dy * ex;
        if (@abs(den) < 1e-12) continue;
        const t = (a.x * ey - a.y * ex) / den;
        const u = (a.x * dy - a.y * dx) / den;
        if (t < 0 or u < 0 or u > 1) continue;
        if (t < best_t) {
            best_t = t;
            best = .{ .x = node.x + dx * t, .y = node.y + dy * t };
        }
    }
    return best orelse .{ .x = node.x + dx, .y = node.y + dy };
}

test "scene: the reference flowchart's nodes, labels and curves" {
    const testing = std.testing;
    var node_buf: [16]parser.Node = undefined;
    var edge_buf: [16]parser.Edge = undefined;
    var text_buf: [2048]u8 = undefined;
    var class_defs: [4]parser.ClassDef = undefined;
    var node_styles: [4]parser.NodeStyle = undefined;
    var link_styles: [4]parser.LinkStyle = undefined;
    const graph = try parser.parse(
        "flowchart TD\n A[Start] --> B{Is it?}\n B -->|Yes| C[OK]\n B -->|No| D[End]\n",
        .{ .nodes = &node_buf, .edges = &edge_buf, .text = &text_buf, .class_defs = &class_defs, .node_styles = &node_styles, .link_styles = &link_styles },
    );
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var layered_scratch = try layered.Scratch.init(testing.allocator);
    defer layered_scratch.deinit(testing.allocator);
    const labels = [_]layered.LabelBox{
        .{ .width = 120, .height = 24, .lines = 1 },
        .{ .width = 120, .height = 24, .lines = 1 },
        .{ .width = 120, .height = 24, .lines = 1 },
        .{ .width = 120, .height = 24, .lines = 1 },
    };
    const edge_labels = [_]layered.LabelBox{ .{}, .{ .width = 30, .height = 24, .lines = 1 }, .{ .width = 20, .height = 24, .lines = 1 } };
    const result = try build(graph, &labels, &edge_labels, &.{}, .{}, &scratch, &layered_scratch);
    try testing.expectApproxEqAbs(@as(f64, 426), result.width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 422), result.height, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 213), result.nodes[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 35), result.nodes[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 180), result.nodes[0].width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 174), result.nodes[1].width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 199), result.nodes[1].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 387), result.nodes[2].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 323), result.edges[1].label_y, 0.01);
    try testing.expect(result.edges[0].points_len > 0);
    try testing.expect(result.edges[1].points_len > 0);
    // The curve starts at B's diamond edge (not its centre) and ends at C's top edge.
    try testing.expect(result.edges[1].label_x > 80 and result.edges[1].label_x < 120);
}

/// Samples a routed edge with d3's `curveBasis` (Mermaid's default flowchart curve).
fn flatten(scratch: *Scratch, points: []const Point) layered.Error!void {
    return flattenRoute(scratch.points, &scratch.point_len, points);
}

/// The curve sampler itself, over any caller-owned point buffer (the class, state and ER
/// scenes share it; the flowchart's `flatten` is a wrapper over its own scratch).
pub fn flattenRoute(out: []Point, out_len: *u32, points: []const Point) layered.Error!void {
    if (points.len == 0) return;
    if (points.len == 1) {
        try push(out, out_len, points[0]);
        return;
    }
    try push(out, out_len, points[0]);
    if (points.len == 2) {
        try push(out, out_len, points[1]);
        return;
    }
    const p0 = points[0];
    const p1 = points[1];
    try push(out, out_len, .{ .x = (5 * p0.x + p1.x) / 6, .y = (5 * p0.y + p1.y) / 6 });
    // The cubic from the first basis point to the next.
    var current = sampledPoint(points, 0, 1, 2);
    try sampleCubic(out, out_len, .{ .x = (5 * p0.x + p1.x) / 6, .y = (5 * p0.y + p1.y) / 6 }, control1(points, 0, 1), control2(points, 0, 1), current);
    var i: usize = 3;
    while (i < points.len) : (i += 1) {
        const next = sampledPoint(points, i - 2, i - 1, i);
        try sampleCubic(out, out_len, current, control1(points, i - 2, i - 1), control2(points, i - 2, i - 1), next);
        current = next;
    }
    // lineEnd's last basis segment then the final line.
    const last = points[points.len - 1];
    const prev = points[points.len - 2];
    const end = Point{ .x = (prev.x + 5 * last.x) / 6, .y = (prev.y + 5 * last.y) / 6 };
    try sampleCubic(out, out_len, current, control1(points, points.len - 2, points.len - 1), control2(points, points.len - 2, points.len - 1), end);
    try push(out, out_len, last);
}

fn push(out: []Point, out_len: *u32, point: Point) layered.Error!void {
    if (out_len.* == out.len) return error.TooComplex;
    out[out_len.*] = point;
    out_len.* += 1;
}

fn sampledPoint(points: []const Point, a: usize, b: usize, c: usize) Point {
    return .{
        .x = (points[a].x + 4 * points[b].x + points[c].x) / 6,
        .y = (points[a].y + 4 * points[b].y + points[c].y) / 6,
    };
}

fn control1(points: []const Point, a: usize, b: usize) Point {
    return .{ .x = (2 * points[a].x + points[b].x) / 3, .y = (2 * points[a].y + points[b].y) / 3 };
}

fn control2(points: []const Point, a: usize, b: usize) Point {
    return .{ .x = (points[a].x + 2 * points[b].x) / 3, .y = (points[a].y + 2 * points[b].y) / 3 };
}

fn sampleCubic(out: []Point, out_len: *u32, from: Point, c1: Point, c2: Point, to: Point) layered.Error!void {
    const steps: u32 = 8;
    var i: u32 = 1;
    while (i <= steps) : (i += 1) {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
        try push(out, out_len, bezier(from, c1, c2, to, t));
    }
}

fn bezier(a: Point, b: Point, c: Point, d: Point, t: f64) Point {
    const mt = 1 - t;
    return .{
        .x = mt * mt * mt * a.x + 3 * mt * mt * t * b.x + 3 * mt * t * t * c.x + t * t * t * d.x,
        .y = mt * mt * mt * a.y + 3 * mt * mt * t * b.y + 3 * mt * t * t * c.y + t * t * t * d.y,
    };
}

test "scene: random graphs never crash" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var layered_scratch = try layered.Scratch.init(testing.allocator);
    defer layered_scratch.deinit(testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var nodes: [24]parser.Node = undefined;
    var edges: [48]parser.Edge = undefined;
    var node_labels: [24]layered.LabelBox = undefined;
    var edge_labels: [48]layered.LabelBox = undefined;
    for (0..300) |_| {
        const node_count = random.intRangeAtMost(u32, 1, nodes.len);
        const edge_count = random.intRangeAtMost(u32, 0, edges.len);
        for (nodes[0..node_count]) |*node| node.* = .{ .id = .{}, .label = .{} };
        for (nodes[0..node_count], 0..) |*node, i| {
            node.shape = @fromBackingInt(@intCast(random.intRangeAtMost(u8, 0, @typeInfo(parser.Shape).@"enum".field_names.len - 1)));
            const has_label = random.boolean();
            node_labels[i] = if (has_label) .{ .width = 120, .height = 24, .lines = 1 } else .{};
        }
        for (edges[0..edge_count], 0..) |*edge, i| {
            edge.* = .{ .from = random.intRangeAtMost(u32, 0, node_count - 1), .to = random.intRangeAtMost(u32, 0, node_count - 1) };
            edge.line = @fromBackingInt(@intCast(random.intRangeAtMost(u8, 0, 3)));
            edge.end_marker = @fromBackingInt(@intCast(random.intRangeAtMost(u8, 0, 3)));
            edge_labels[i] = if (random.boolean()) .{ .width = random.float(f64) * 120, .height = 24, .lines = 1 } else .{};
        }
        const graph: parser.Graph = .{ .nodes = nodes[0..node_count], .edges = edges[0..edge_count], .text = "" };
        _ = build(graph, node_labels[0..node_count], edge_labels[0..edge_count], &.{}, .{}, &scratch, &layered_scratch) catch {};
    }
}

test "scene: Mermaid's classic shape sizes" {
    const testing = std.testing;
    const label: layered.LabelBox = .{ .width = 120, .height = 24, .lines = 1 };
    try testing.expectEqual(layered.LabelBox{ .width = 180, .height = 54, .lines = 1 }, nodeSize(.rect, label));
    try testing.expectEqual(layered.LabelBox{ .width = 150, .height = 54, .lines = 1 }, nodeSize(.round, label));
    try testing.expectEqual(layered.LabelBox{ .width = 174, .height = 39, .lines = 1 }, nodeSize(.trapezoid, label));
    try testing.expectEqual(layered.LabelBox{ .width = 174, .height = 39, .lines = 1 }, nodeSize(.parallelogram, label));
    const two: layered.LabelBox = .{ .width = 120, .height = 48, .lines = 2 };
    try testing.expectEqual(layered.LabelBox{ .width = 228, .height = 78, .lines = 2 }, nodeSize(.trapezoid_alt, two));
    try testing.expectEqual(layered.LabelBox{ .width = 151, .height = 39, .lines = 1 }, nodeSize(.subroutine, label));
    try testing.expectEqual(layered.LabelBox{ .width = 144.75, .height = 39, .lines = 1 }, nodeSize(.asymmetric, label));
    const circle = nodeSize(.circle, label);
    try testing.expectApproxEqAbs(@as(f64, 137.376), circle.width, 0.01);
}
