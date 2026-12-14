//! dagre's layered flowchart layout (DESIGN §13 steps 2–8), ported from dagre-d3-es 7.0.14 (the
//! version Mermaid 12 bundles; MIT). Acyclic (DFS feedback-arc set) → rank (longest path, feasible
//! tight tree, network simplex) → edge-label proxies → normalize (dummy nodes per rank) → order
//! (DFS init, barycenter sweeps, weighted crossings) → position (Brandes–Köpf, four alignments,
//! balanced) → route (dummy-node centers) → rankdir transform.
//!
//! Input: the parser's graph plus one measured label box per node and edge (CSS px). Output: node
//! centers and sizes, and each original edge's routed points (CSS px, from source to target).
//! Nothing allocates: every array is in `Scratch`, carved once by the document.
const std = @import("std");
const limits = @import("limits");
const parser = @import("parser.zig");

const assert = std.debug.assert;
const none = std.math.maxInt(u32);

pub const Point = struct { x: f64, y: f64 };

pub const LabelBox = struct {
    width: f64 = 0,
    height: f64 = 0,
    lines: u32 = 1,
};

pub const Options = struct {
    rankdir: parser.RankDir = .tb,
    /// Mermaid's flowchart spacing (`flowchart.nodeSpacing`/`rankSpacing`, both 50).
    node_spacing: f64 = 50,
    rank_spacing: f64 = 50,
    /// dagre's diagram margin; Mermaid's SVG viewBox adds another 8 px of padding around it.
    margin: f64 = 8,
    /// A labelled edge's rank span before `makeSpaceForEdgeLabels` doubles it (Mermaid passes
    /// `minlen: 1` for every edge; the label keeps the doubled rank).
    label_minlen: i32 = 1,
    edge_minlen: i32 = 1,
};

pub const NodePlacement = struct {
    /// Center and border-box size in CSS px.
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
};

pub const EdgePlacement = struct {
    /// The routed points (CSS px) in the original edge's direction: the dummy-node centers (a
    /// labelled edge's label point included). The scene adds the shape intersections at both ends.
    points_start: u32 = 0,
    points_len: u32 = 0,
    /// The edge label's center (CSS px); zero when the edge has no label.
    label_x: f64 = 0,
    label_y: f64 = 0,
    label_width: f64 = 0,
    label_height: f64 = 0,
};

pub const Layout = struct {
    width: f64 = 0,
    height: f64 = 0,
    nodes: []const NodePlacement = &.{},
    edges: []const EdgePlacement = &.{},
    points: []const Point = &.{},
};

const Dummy = enum(u8) { none, edge, edge_label, edge_proxy, self_edge };

const DagreNode = struct {
    active: bool = true,
    /// The parser node this is, or `none` for a dummy.
    orig: u32 = none,
    dummy: Dummy = .none,
    /// The original edge a dummy belongs to (`edge`, `edge_label`, `edge_proxy`, `self_edge`).
    edge_obj: u32 = none,
    rank: i32 = 0,
    order: i32 = 0,
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
    /// Feasible-tree state.
    tree_parent: u32 = none,
    tree_low: i32 = 0,
    tree_lim: i32 = 0,
    /// Self-loop dummies chained onto this node's rank (`self_edge_start..+len` in `self_edges`).
    self_edge_start: u32 = 0,
    self_edge_len: u32 = 0,
};

const DagreEdge = struct {
    active: bool = true,
    v: u32,
    w: u32,
    original: u32 = none,
    weight: f64 = 1,
    minlen: i32 = 1,
    label_width: f64 = 0,
    label_height: f64 = 0,
    /// The rank dagre's label-proxy pass assigned to this edge's label, or `none`.
    label_rank: i32 = -1,
    /// The final label point (a dummy node's center).
    label_x: f64 = 0,
    label_y: f64 = 0,
};

/// One parser edge's final geometry.
const OriginalEdge = struct {
    from: u32,
    to: u32,
    label_width: f64 = 0,
    label_height: f64 = 0,
    /// The first dummy in this edge's normalized chain, or `none`.
    chain_start: u32 = none,
    reversed: bool = false,
    points_start: u32 = 0,
    points_len: u32 = 0,
    label_x: f64 = 0,
    label_y: f64 = 0,
};

const TreeEdge = struct { v: u32, w: u32, cutvalue: f64 = 0 };

pub const Scratch = struct {
    nodes: []DagreNode,
    edges: []DagreEdge,
    originals: []OriginalEdge,
    /// Layout edges after `simplify` for the ranker.
    simple_edges: []DagreEdge,
    out_head: []u32,
    out_tail: []u32,
    in_head: []u32,
    in_tail: []u32,
    out_next: []u32,
    in_next: []u32,
    simple_out_head: []u32,
    simple_out_tail: []u32,
    simple_in_head: []u32,
    simple_in_tail: []u32,
    simple_out_next: []u32,
    simple_in_next: []u32,
    points: []Point,
    /// One slot per node for each scratch list.
    layer_start: []u32,
    layer_len: []u32,
    layer_data: []u32,
    order_best: []i32,
    visited: []bool,
    on_stack: []bool,
    mark: []i32,
    neighbor_buf: []u32,
    entry_buf: []Entry,
    entry_unsortable: []Entry,
    cross_buf: []CrossEntry,
    cross_tree: []f64,
    conflict: []u64,
    xs: []f64,
    xss: []f64,
    pos: []i32,
    root: []u32,
    alignments: []u32,
    block_edges: []BlockEdge,
    block_edge_count: u32 = 0,
    block_nodes: []u32,
    block_indegree: []u32,
    block_queue: []u32,
    block_layer: []i32,
    tree_edges: []TreeEdge,
    tree_edges_len: u32 = 0,
    tree_nodes: []u32,
    tree_nodes_len: u32 = 0,
    tree_has: []bool,
    tree_order: []u32,
    self_edges: []u32,
    fas: []u32,
    snapshot: []u32,
    node_placements: []NodePlacement,
    edge_placements: []EdgePlacement,
    real_node_count: u32 = 0,
    original_count: u32 = 0,
    points_len: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        const n = limits.diagram_dagre_nodes_max;
        const e = limits.diagram_dagre_edges_max;
        const orig_n = limits.diagram_edges_max;
        const conflict_words = (@as(usize, n) * n + 63) / 64;
        const cross_capacity = std.math.ceilPowerOfTwoAssert(usize, n + 1);
        var scratch: Scratch = undefined;
        scratch.nodes = try allocator.alloc(DagreNode, n);
        scratch.edges = try allocator.alloc(DagreEdge, e);
        scratch.originals = try allocator.alloc(OriginalEdge, orig_n);
        scratch.simple_edges = try allocator.alloc(DagreEdge, e);
        scratch.out_head = try allocator.alloc(u32, n);
        scratch.out_tail = try allocator.alloc(u32, n);
        scratch.in_head = try allocator.alloc(u32, n);
        scratch.in_tail = try allocator.alloc(u32, n);
        scratch.out_next = try allocator.alloc(u32, e);
        scratch.in_next = try allocator.alloc(u32, e);
        scratch.simple_out_head = try allocator.alloc(u32, n);
        scratch.simple_out_tail = try allocator.alloc(u32, n);
        scratch.simple_in_head = try allocator.alloc(u32, n);
        scratch.simple_in_tail = try allocator.alloc(u32, n);
        scratch.simple_out_next = try allocator.alloc(u32, e);
        scratch.simple_in_next = try allocator.alloc(u32, e);
        scratch.points = try allocator.alloc(Point, limits.diagram_points_max);
        scratch.node_placements = try allocator.alloc(NodePlacement, limits.diagram_nodes_max);
        scratch.edge_placements = try allocator.alloc(EdgePlacement, limits.diagram_edges_max);
        scratch.points_len = 0;
        scratch.layer_start = try allocator.alloc(u32, n + 1);
        scratch.layer_len = try allocator.alloc(u32, n + 1);
        scratch.layer_data = try allocator.alloc(u32, n);
        scratch.order_best = try allocator.alloc(i32, n);
        scratch.visited = try allocator.alloc(bool, n);
        scratch.on_stack = try allocator.alloc(bool, n);
        scratch.mark = try allocator.alloc(i32, n);
        scratch.neighbor_buf = try allocator.alloc(u32, n);
        scratch.entry_buf = try allocator.alloc(Entry, n);
        scratch.entry_unsortable = try allocator.alloc(Entry, n);
        scratch.cross_buf = try allocator.alloc(CrossEntry, e);
        scratch.cross_tree = try allocator.alloc(f64, 2 * cross_capacity);
        scratch.conflict = try allocator.alloc(u64, conflict_words);
        scratch.xs = try allocator.alloc(f64, n);
        scratch.xss = try allocator.alloc(f64, 4 * n);
        scratch.pos = try allocator.alloc(i32, n);
        scratch.root = try allocator.alloc(u32, n);
        scratch.alignments = try allocator.alloc(u32, n);
        scratch.block_edges = try allocator.alloc(BlockEdge, n);
        scratch.block_indegree = try allocator.alloc(u32, n);
        scratch.block_queue = try allocator.alloc(u32, n);
        scratch.block_nodes = try allocator.alloc(u32, n);
        scratch.block_layer = try allocator.alloc(i32, n);
        scratch.tree_edges_len = 0;
        scratch.tree_nodes_len = 0;
        scratch.tree_edges = try allocator.alloc(TreeEdge, n);
        scratch.tree_nodes = try allocator.alloc(u32, n);
        scratch.tree_has = try allocator.alloc(bool, n);
        scratch.tree_order = try allocator.alloc(u32, n);
        scratch.self_edges = try allocator.alloc(u32, e);
        scratch.fas = try allocator.alloc(u32, e);
        scratch.snapshot = try allocator.alloc(u32, e);
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.nodes);
        allocator.free(scratch.edges);
        allocator.free(scratch.originals);
        allocator.free(scratch.simple_edges);
        allocator.free(scratch.out_head);
        allocator.free(scratch.out_tail);
        allocator.free(scratch.in_head);
        allocator.free(scratch.in_tail);
        allocator.free(scratch.out_next);
        allocator.free(scratch.in_next);
        allocator.free(scratch.simple_out_head);
        allocator.free(scratch.simple_out_tail);
        allocator.free(scratch.simple_in_head);
        allocator.free(scratch.simple_in_tail);
        allocator.free(scratch.simple_out_next);
        allocator.free(scratch.simple_in_next);
        allocator.free(scratch.points);
        allocator.free(scratch.layer_start);
        allocator.free(scratch.layer_len);
        allocator.free(scratch.layer_data);
        allocator.free(scratch.order_best);
        allocator.free(scratch.visited);
        allocator.free(scratch.on_stack);
        allocator.free(scratch.mark);
        allocator.free(scratch.neighbor_buf);
        allocator.free(scratch.entry_buf);
        allocator.free(scratch.entry_unsortable);
        allocator.free(scratch.cross_buf);
        allocator.free(scratch.cross_tree);
        allocator.free(scratch.conflict);
        allocator.free(scratch.xs);
        allocator.free(scratch.xss);
        allocator.free(scratch.pos);
        allocator.free(scratch.root);
        allocator.free(scratch.alignments);
        allocator.free(scratch.block_edges);
        allocator.free(scratch.block_indegree);
        allocator.free(scratch.block_queue);
        allocator.free(scratch.block_nodes);
        allocator.free(scratch.block_layer);
        allocator.free(scratch.tree_edges);
        allocator.free(scratch.tree_nodes);
        allocator.free(scratch.tree_has);
        allocator.free(scratch.tree_order);
        allocator.free(scratch.self_edges);
        allocator.free(scratch.fas);
        allocator.free(scratch.snapshot);
        allocator.free(scratch.node_placements);
        allocator.free(scratch.edge_placements);
        scratch.* = undefined;
    }
};

const Entry = struct { node: u32 = 0, i: i32 = 0, barycenter: f64 = 0, weight: f64 = 0, sortable: bool = false };
const CrossEntry = struct { pos: i32, weight: f64 };
const BlockEdge = struct { u: u32, v: u32, weight: f64 };

/// The mutable layout graph: active nodes and edges in insertion order, with adjacency lists.
const Graph = struct {
    nodes: []DagreNode,
    node_count: u32 = 0,
    edges: []DagreEdge,
    edge_count: u32 = 0,
    out_head: []u32,
    out_tail: []u32,
    in_head: []u32,
    in_tail: []u32,
    out_next: []u32,
    in_next: []u32,
    ranksep: f64,
    nodesep: f64,
    edgesep: f64,

    fn init(scratch: *Scratch) Graph {
        return .{
            .nodes = scratch.nodes,
            .edges = scratch.edges,
            .out_head = scratch.out_head,
            .out_tail = scratch.out_tail,
            .in_head = scratch.in_head,
            .in_tail = scratch.in_tail,
            .out_next = scratch.out_next,
            .in_next = scratch.in_next,
            .ranksep = 0,
            .nodesep = 0,
            .edgesep = 0,
        };
    }

    fn addNode(g: *Graph, node: DagreNode) !u32 {
        if (g.node_count == g.nodes.len) return error.TooComplex;
        const index = g.node_count;
        g.nodes[index] = node;
        g.out_head[index] = none;
        g.out_tail[index] = none;
        g.in_head[index] = none;
        g.in_tail[index] = none;
        g.node_count += 1;
        return index;
    }

    fn addDummy(g: *Graph, dummy: Dummy, rank: i32, edge_obj: u32) !u32 {
        return g.addNode(.{ .dummy = dummy, .rank = rank, .edge_obj = edge_obj });
    }

    fn linkOut(g: *Graph, edge_index: u32) void {
        const v = g.edges[edge_index].v;
        g.out_next[edge_index] = none;
        if (g.out_tail[v] == none) {
            g.out_head[v] = edge_index;
        } else {
            g.out_next[g.out_tail[v]] = edge_index;
        }
        g.out_tail[v] = edge_index;
    }

    fn linkIn(g: *Graph, edge_index: u32) void {
        const w = g.edges[edge_index].w;
        g.in_next[edge_index] = none;
        if (g.in_tail[w] == none) {
            g.in_head[w] = edge_index;
        } else {
            g.in_next[g.in_tail[w]] = edge_index;
        }
        g.in_tail[w] = edge_index;
    }

    fn addEdge(g: *Graph, v: u32, w: u32, weight: f64, minlen: i32, original: u32) !u32 {
        if (g.edge_count == g.edges.len) return error.TooComplex;
        const index = g.edge_count;
        g.edges[index] = .{ .v = v, .w = w, .weight = weight, .minlen = minlen, .original = original };
        g.edge_count += 1;
        g.linkOut(index);
        g.linkIn(index);
        return index;
    }

    fn unlinkOut(g: *Graph, edge_index: u32) void {
        const v = g.edges[edge_index].v;
        var prev: u32 = none;
        var it = g.out_head[v];
        while (it != none) : (it = g.out_next[it]) {
            if (it == edge_index) {
                if (prev == none) g.out_head[v] = g.out_next[it] else g.out_next[prev] = g.out_next[it];
                if (g.out_tail[v] == it) g.out_tail[v] = prev;
                return;
            }
            prev = it;
        }
    }

    fn unlinkIn(g: *Graph, edge_index: u32) void {
        const w = g.edges[edge_index].w;
        var prev: u32 = none;
        var it = g.in_head[w];
        while (it != none) : (it = g.in_next[it]) {
            if (it == edge_index) {
                if (prev == none) g.in_head[w] = g.in_next[it] else g.in_next[prev] = g.in_next[it];
                if (g.in_tail[w] == it) g.in_tail[w] = prev;
                return;
            }
            prev = it;
        }
    }

    fn removeEdge(g: *Graph, edge_index: u32) void {
        if (!g.edges[edge_index].active) return;
        g.unlinkOut(edge_index);
        g.unlinkIn(edge_index);
        g.edges[edge_index].active = false;
    }

    fn removeNode(g: *Graph, index: u32) void {
        if (!g.nodes[index].active) return;
        var e = g.out_head[index];
        while (e != none) {
            const next = g.out_next[e];
            g.removeEdge(e);
            e = next;
        }
        e = g.in_head[index];
        while (e != none) {
            const next = g.in_next[e];
            g.removeEdge(e);
            e = next;
        }
        g.nodes[index].active = false;
    }

    fn edgeBetween(g: *const Graph, v: u32, w: u32) ?u32 {
        var e = g.out_head[v];
        while (e != none) : (e = g.out_next[e]) {
            if (g.edges[e].active and g.edges[e].w == w) return e;
        }
        return null;
    }

    fn successors(g: *const Graph, v: u32, out: []u32) u32 {
        var count: u32 = 0;
        var e = g.out_head[v];
        while (e != none) : (e = g.out_next[e]) {
            if (!g.edges[e].active) continue;
            var seen = false;
            for (out[0..count]) |existing| {
                if (existing == g.edges[e].w) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                out[count] = g.edges[e].w;
                count += 1;
            }
        }
        return count;
    }

    fn predecessors(g: *const Graph, v: u32, out: []u32) u32 {
        var count: u32 = 0;
        var e = g.in_head[v];
        while (e != none) : (e = g.in_next[e]) {
            if (!g.edges[e].active) continue;
            var seen = false;
            for (out[0..count]) |existing| {
                if (existing == g.edges[e].v) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                out[count] = g.edges[e].v;
                count += 1;
            }
        }
        return count;
    }

    fn maxRank(g: *const Graph) i32 {
        var max: i32 = 0;
        for (g.nodes[0..g.node_count]) |node| {
            if (node.active and node.rank > max) max = node.rank;
        }
        return max;
    }

    fn activeNodes(g: *const Graph, out: []u32) u32 {
        var count: u32 = 0;
        for (g.nodes[0..g.node_count], 0..) |node, index| {
            if (node.active) {
                out[count] = @intCast(index);
                count += 1;
            }
        }
        return count;
    }

    fn ranksepAfterHalving(g: *const Graph) f64 {
        return g.ranksep;
    }
};

pub const Error = error{TooComplex};

/// Lays out one parsed flowchart. `node_sizes` and `edge_labels` are the measured label boxes,
/// already turned into node border boxes by `scene` (CSS px), in the parser's node/edge order.
pub fn layout(
    source: parser.Graph,
    node_sizes: []const LabelBox,
    edge_labels: []const LabelBox,
    options: Options,
    scratch: *Scratch,
) Error!Layout {
    assert(node_sizes.len == source.nodes.len and edge_labels.len == source.edges.len);
    if (source.nodes.len > limits.diagram_nodes_max or source.edges.len > limits.diagram_edges_max) return error.TooComplex;
    var g = Graph.init(scratch);
    g.ranksep = options.rank_spacing;
    g.nodesep = options.node_spacing;
    g.edgesep = 20;
    scratch.real_node_count = @intCast(source.nodes.len);
    scratch.original_count = @intCast(source.edges.len);
    _ = try addRealNodes(&g, source, node_sizes);
    try addOriginalEdges(&g, source, edge_labels, options, scratch);
    makeSpaceForEdgeLabels(&g);
    removeSelfEdges(&g, scratch);
    try acyclic(&g, scratch);
    try assignRanks(&g, scratch);
    try injectEdgeLabelProxies(&g, scratch);
    removeEmptyRanks(&g);
    normalizeRanks(&g);
    removeEdgeLabelProxies(&g);
    try normalize(&g, scratch);
    try order(&g, scratch);
    try insertSelfEdges(&g, scratch);
    const adjusted = options.rankdir == .lr or options.rankdir == .rl;
    if (adjusted) swapWidthHeight(&g);
    position(&g, scratch);
    try routeOriginals(&g, scratch);
    if (options.rankdir == .bt or options.rankdir == .rl) reverseY(&g, scratch);
    if (adjusted) {
        swapXY(&g, scratch);
        swapWidthHeight(&g);
    }
    return finishLayout(&g, scratch, options);
}

fn addRealNodes(g: *Graph, source: parser.Graph, node_sizes: []const LabelBox) Error!u32 {
    var count: u32 = 0;
    for (source.nodes, 0..) |_, index| {
        _ = try g.addNode(.{
            .orig = @intCast(index),
            .width = node_sizes[index].width,
            .height = node_sizes[index].height,
        });
        count += 1;
    }
    return count;
}

fn addOriginalEdges(g: *Graph, source: parser.Graph, edge_labels: []const LabelBox, options: Options, scratch: *Scratch) Error!void {
    for (source.edges, 0..) |edge, index| {
        const label = edge_labels[index];
        const has_label = label.width > 0 and label.height > 0;
        const minlen: i32 = if (has_label) options.label_minlen else options.edge_minlen;
        scratch.originals[index] = .{
            .from = edge.from,
            .to = edge.to,
            .label_width = label.width,
            .label_height = label.height,
        };
        if (edge.from == edge.to) continue; // Self-loops are inserted after ordering.
        const layout_edge = try g.addEdge(edge.from, edge.to, 1, minlen, @intCast(index));
        g.edges[layout_edge].label_width = label.width;
        g.edges[layout_edge].label_height = label.height;
    }
}

fn makeSpaceForEdgeLabels(g: *Graph) void {
    g.ranksep /= 2;
    for (g.edges[0..g.edge_count]) |*edge| {
        if (!edge.active) continue;
        edge.minlen *= 2;
        // Mermaid sets `labelpos: 'c'`: no labeloffset is added to the width.
    }
}

fn removeSelfEdges(g: *Graph, scratch: *Scratch) void {
    var self_len: u32 = 0;
    for (g.edges[0..g.edge_count], 0..) |*edge, index| {
        if (!edge.active or edge.v != edge.w) continue;
        const node = &g.nodes[edge.v];
        if (node.self_edge_len == 0) node.self_edge_start = self_len;
        if (self_len == scratch.self_edges.len) continue;
        scratch.self_edges[self_len] = edge.original;
        self_len += 1;
        node.self_edge_len += 1;
        g.removeEdge(@intCast(index));
    }
}

fn acyclic(g: *Graph, scratch: *Scratch) Error!void {
    // DFS feedback-arc set, in dagre's insertion order.
    @memset(scratch.visited[0..g.node_count], false);
    @memset(scratch.on_stack[0..g.node_count], false);
    var fas_len: u32 = 0;
    for (0..g.node_count) |index| {
        if (g.nodes[index].active) dfsFas(g, @intCast(index), scratch, &fas_len);
    }
    for (scratch.fas[0..fas_len]) |edge_index| {
        const edge = g.edges[edge_index];
        if (!edge.active) continue;
        const original = edge.original;
        g.removeEdge(edge_index);
        if (scratch.originals[original].reversed) continue;
        const new_edge = try g.addEdge(edge.w, edge.v, edge.weight, edge.minlen, original);
        g.edges[new_edge].label_width = edge.label_width;
        g.edges[new_edge].label_height = edge.label_height;
        scratch.originals[original].reversed = true;
    }
}

fn dfsFas(g: *Graph, v: u32, scratch: *Scratch, fas_len: *u32) void {
    if (scratch.visited[v]) return;
    scratch.visited[v] = true;
    scratch.on_stack[v] = true;
    var e = g.out_head[v];
    while (e != none) : (e = g.out_next[e]) {
        if (!g.edges[e].active) continue;
        const w = g.edges[e].w;
        if (scratch.on_stack[w]) {
            if (fas_len.* < scratch.fas.len) {
                scratch.fas[fas_len.*] = e;
                fas_len.* += 1;
            }
        } else {
            dfsFas(g, w, scratch, fas_len);
        }
    }
    scratch.on_stack[v] = false;
}

fn simplify(source: *const Graph, simple: *Graph, scratch: *Scratch) void {
    @memset(simple.out_head[0..source.node_count], none);
    @memset(simple.out_tail[0..source.node_count], none);
    @memset(simple.in_head[0..source.node_count], none);
    @memset(simple.in_tail[0..source.node_count], none);
    simple.node_count = source.node_count;
    simple.edge_count = 0;
    simple.ranksep = source.ranksep;
    simple.nodesep = source.nodesep;
    simple.edgesep = source.edgesep;
    for (0..source.edge_count) |index| {
        const edge = source.edges[index];
        if (!edge.active) continue;
        var existing: ?u32 = null;
        var it = simple.out_head[edge.v];
        while (it != none) : (it = simple.out_next[it]) {
            if (simple.edges[it].w == edge.w) {
                existing = it;
                break;
            }
        }
        if (existing) |found| {
            simple.edges[found].weight += edge.weight;
            simple.edges[found].minlen = @max(simple.edges[found].minlen, edge.minlen);
        } else {
            if (simple.edge_count == simple.edges.len) continue;
            const at = simple.edge_count;
            simple.edges[at] = .{ .v = edge.v, .w = edge.w, .weight = edge.weight, .minlen = edge.minlen };
            simple.edge_count += 1;
            simple.linkOut(at);
            simple.linkIn(at);
        }
    }
    _ = scratch;
}

fn assignRanks(g: *Graph, scratch: *Scratch) Error!void {
    var simple = Graph{
        .nodes = g.nodes,
        .node_count = g.node_count,
        .edges = scratch.simple_edges,
        .out_head = scratch.simple_out_head,
        .out_tail = scratch.simple_out_tail,
        .in_head = scratch.simple_in_head,
        .in_tail = scratch.simple_in_tail,
        .out_next = scratch.simple_out_next,
        .in_next = scratch.simple_in_next,
        .ranksep = g.ranksep,
        .nodesep = g.nodesep,
        .edgesep = g.edgesep,
    };
    simplify(g, &simple, scratch);
    longestPath(&simple, scratch);
    if (!feasibleTree(g, &simple, scratch)) return;
    initLowLimValues(g, scratch);
    initCutValues(g, scratch);
    var exchanges: u32 = 0;
    while (leaveEdge(scratch)) |e| {
        if (exchanges >= 1024) break;
        exchanges += 1;
        const f = enterEdge(&simple, e, scratch) orelse break;
        exchangeEdges(&simple, e, f, scratch);
    }
}

fn longestPath(g: *Graph, scratch: *Scratch) void {
    @memset(scratch.visited[0..g.node_count], false);
    for (0..g.node_count) |index| {
        if (g.nodes[index].active and !scratch.visited[index]) _ = dfsLongest(g, @intCast(index), scratch);
    }
}

fn dfsLongest(g: *Graph, v: u32, scratch: *Scratch) i32 {
    if (scratch.visited[v]) return g.nodes[v].rank;
    scratch.visited[v] = true;
    var rank: i32 = std.math.maxInt(i32);
    var e = g.out_head[v];
    while (e != none) : (e = g.out_next[e]) {
        if (!g.edges[e].active) continue;
        const candidate = dfsLongest(g, g.edges[e].w, scratch) - g.edges[e].minlen;
        if (candidate < rank) rank = candidate;
    }
    if (rank == std.math.maxInt(i32)) rank = 0;
    g.nodes[v].rank = rank;
    return rank;
}

fn slack(g: *const Graph, e: u32) f64 {
    return @as(f64, @floatFromInt(g.nodes[g.edges[e].w].rank - g.nodes[g.edges[e].v].rank - g.edges[e].minlen));
}

fn feasibleTree(g: *Graph, simple: *Graph, scratch: *Scratch) bool {
    _ = g;
    @memset(scratch.tree_has[0..simple.node_count], false);
    var tree_edges_len: u32 = 0;
    var tree_nodes_len: u32 = 0;
    // Start at the first active node.
    var start: u32 = none;
    for (0..simple.node_count) |index| {
        if (simple.nodes[index].active) {
            start = @intCast(index);
            break;
        }
    }
    if (start == none) return true;
    scratch.tree_has[start] = true;
    scratch.tree_nodes[0] = start;
    tree_nodes_len = 1;
    var total: u32 = 0;
    for (0..simple.node_count) |index| if (simple.nodes[index].active) {
        total += 1;
    };
    var guard: u32 = 0;
    while (tree_nodes_len < total) {
        guard += 1;
        if (guard > 2 * simple.node_count + 16) return false;
        // Grow the tight tree.
        var i: u32 = 0;
        while (i < tree_nodes_len) : (i += 1) {
            const v = scratch.tree_nodes[i];
            var e = simple.out_head[v];
            while (e != none) : (e = simple.out_next[e]) {
                if (!simple.edges[e].active) continue;
                const w = simple.edges[e].w;
                if (!scratch.tree_has[w] and slack(simple, e) == 0) {
                    scratch.tree_has[w] = true;
                    scratch.tree_nodes[tree_nodes_len] = w;
                    tree_nodes_len += 1;
                    if (tree_edges_len < scratch.tree_edges.len) {
                        scratch.tree_edges[tree_edges_len] = .{ .v = v, .w = w };
                        tree_edges_len += 1;
                    }
                }
            }
            e = simple.in_head[v];
            while (e != none) : (e = simple.in_next[e]) {
                if (!simple.edges[e].active) continue;
                const u = simple.edges[e].v;
                if (!scratch.tree_has[u] and slack(simple, e) == 0) {
                    scratch.tree_has[u] = true;
                    scratch.tree_nodes[tree_nodes_len] = u;
                    tree_nodes_len += 1;
                    if (tree_edges_len < scratch.tree_edges.len) {
                        scratch.tree_edges[tree_edges_len] = .{ .v = v, .w = u };
                        tree_edges_len += 1;
                    }
                }
            }
        }
        if (tree_nodes_len >= total) break;
        // Find the minimum-slack edge with exactly one endpoint in the tree.
        var best: ?u32 = null;
        var best_slack: f64 = std.math.inf(f64);
        for (0..simple.edge_count) |index| {
            const edge = simple.edges[index];
            if (!edge.active) continue;
            if (scratch.tree_has[edge.v] == scratch.tree_has[edge.w]) continue;
            const s = slack(simple, @intCast(index));
            if (s < best_slack) {
                best_slack = s;
                best = @intCast(index);
            }
        }
        const edge_index = best orelse return false; // Disconnected: longest-path ranks stay.
        const edge = simple.edges[edge_index];
        const delta: f64 = if (scratch.tree_has[edge.v]) best_slack else -best_slack;
        var j: u32 = 0;
        while (j < tree_nodes_len) : (j += 1) {
            // Ranks are integers; best_slack is an integer difference.
            simple.nodes[scratch.tree_nodes[j]].rank += @intFromFloat(delta);
        }
    }
    scratch.tree_edges_len = tree_edges_len;
    scratch.tree_nodes_len = tree_nodes_len;
    return true;
}

fn treeHasEdge(scratch: *const Scratch, u: u32, v: u32) bool {
    for (scratch.tree_edges[0..scratch.tree_edges_len]) |edge| {
        if ((edge.v == u and edge.w == v) or (edge.v == v and edge.w == u)) return true;
    }
    return false;
}

fn treeEdgeOf(scratch: *const Scratch, u: u32, v: u32) ?*TreeEdge {
    for (scratch.tree_edges[0..scratch.tree_edges_len]) |*edge| {
        if ((edge.v == u and edge.w == v) or (edge.v == v and edge.w == u)) return edge;
    }
    return null;
}

fn treeAddEdge(scratch: *Scratch, u: u32, v: u32) void {
    if (scratch.tree_edges_len == scratch.tree_edges.len) return;
    scratch.tree_edges[scratch.tree_edges_len] = .{ .v = u, .w = v };
    scratch.tree_edges_len += 1;
}

fn treeRemoveEdge(scratch: *Scratch, u: u32, v: u32) void {
    for (scratch.tree_edges[0..scratch.tree_edges_len], 0..) |edge, index| {
        if ((edge.v == u and edge.w == v) or (edge.v == v and edge.w == u)) {
            scratch.tree_edges[index] = scratch.tree_edges[scratch.tree_edges_len - 1];
            scratch.tree_edges_len -= 1;
            return;
        }
    }
}

fn initLowLimValues(g: *Graph, scratch: *Scratch) void {
    @memset(scratch.visited[0..g.node_count], false);
    const root = if (scratch.tree_nodes_len > 0) scratch.tree_nodes[0] else 0;
    var next_lim: i32 = 1;
    dfsLowLim(g, scratch, root, none, &next_lim);
}

fn dfsLowLim(g: *Graph, scratch: *Scratch, v: u32, parent: u32, next_lim: *i32) void {
    const low = next_lim.*;
    scratch.visited[v] = true;
    // Walk the tree edges (undirected).
    for (scratch.tree_edges[0..scratch.tree_edges_len]) |edge| {
        const w = if (edge.v == v) edge.w else if (edge.w == v) edge.v else continue;
        if (!scratch.visited[w]) dfsLowLim(g, scratch, w, v, next_lim);
    }
    g.nodes[v].tree_low = low;
    g.nodes[v].tree_lim = next_lim.*;
    next_lim.* += 1;
    g.nodes[v].tree_parent = parent;
}

fn initCutValues(g: *Graph, scratch: *Scratch) void {
    // Postorder: children have smaller `lim` than their parent.
    var count: u32 = 0;
    for (scratch.tree_nodes[0..scratch.tree_nodes_len]) |v| {
        scratch.tree_order[count] = v;
        count += 1;
    }
    std.mem.sort(u32, scratch.tree_order[0..count], g, lessByLim);
    if (count == 0) return;
    var i: u32 = 0;
    while (i + 1 < count) : (i += 1) assignCutValue(g, scratch, scratch.tree_order[i]);
}

fn lessByLim(t: *Graph, a: u32, b: u32) bool {
    return t.nodes[a].tree_lim < t.nodes[b].tree_lim;
}

fn assignCutValue(g: *Graph, scratch: *Scratch, child: u32) void {
    const parent = g.nodes[child].tree_parent;
    if (parent == none) return;
    if (treeEdgeOf(scratch, child, parent)) |edge| edge.cutvalue = calcCutValue(g, scratch, child, parent);
}

fn calcCutValue(g: *Graph, scratch: *Scratch, child: u32, parent: u32) f64 {
    var child_is_tail = true;
    var graph_edge = g.edgeBetween(child, parent);
    if (graph_edge == null) {
        child_is_tail = false;
        graph_edge = g.edgeBetween(parent, child);
    }
    const edge_index = graph_edge orelse return 0;
    var cut_value = g.edges[edge_index].weight;
    var e = g.out_head[child];
    while (e != none) : (e = g.out_next[e]) {
        if (!g.edges[e].active) continue;
        const other = g.edges[e].w;
        if (other == parent) continue;
        const points_to_head = true == child_is_tail;
        const other_weight = g.edges[e].weight;
        cut_value += if (points_to_head) other_weight else -other_weight;
        if (treeHasEdge(scratch, child, other)) {
            const other_cut = treeEdgeOf(scratch, child, other).?.cutvalue;
            cut_value += if (points_to_head) -other_cut else other_cut;
        }
    }
    e = g.in_head[child];
    while (e != none) : (e = g.in_next[e]) {
        if (!g.edges[e].active) continue;
        const other = g.edges[e].v;
        if (other == parent) continue;
        const points_to_head = false == child_is_tail;
        const other_weight = g.edges[e].weight;
        cut_value += if (points_to_head) other_weight else -other_weight;
        if (treeHasEdge(scratch, child, other)) {
            const other_cut = treeEdgeOf(scratch, child, other).?.cutvalue;
            cut_value += if (points_to_head) -other_cut else other_cut;
        }
    }
    return cut_value;
}

fn leaveEdge(scratch: *Scratch) ?u32 {
    for (scratch.tree_edges[0..scratch.tree_edges_len], 0..) |edge, index| {
        if (edge.cutvalue < 0) return @intCast(index);
    }
    return null;
}

fn enterEdge(g: *Graph, edge_index: u32, scratch: *Scratch) ?u32 {
    const tree_edge = scratch.tree_edges[edge_index];
    var v = tree_edge.v;
    var w = tree_edge.w;
    if (g.edgeBetween(v, w) == null) {
        v = tree_edge.w;
        w = tree_edge.v;
    }
    const v_label = g.nodes[v];
    const w_label = g.nodes[w];
    var tail = v;
    var flip = false;
    if (v_label.tree_lim > w_label.tree_lim) {
        tail = w;
        flip = true;
    }
    var best: ?u32 = null;
    var best_slack: f64 = std.math.inf(f64);
    for (0..g.edge_count) |index| {
        const edge = g.edges[index];
        if (!edge.active) continue;
        const vv = isDescendant(g.nodes[edge.v], g.nodes[tail]);
        const ww = isDescendant(g.nodes[edge.w], g.nodes[tail]);
        if (flip == vv and flip != ww) {
            const s = slack(g, @intCast(index));
            if (s < best_slack) {
                best_slack = s;
                best = @intCast(index);
            }
        }
    }
    return best;
}

fn isDescendant(v: DagreNode, root: DagreNode) bool {
    return root.tree_low <= v.tree_lim and v.tree_lim <= root.tree_lim;
}

fn exchangeEdges(g: *Graph, e_index: u32, f_index: u32, scratch: *Scratch) void {
    const e = scratch.tree_edges[e_index];
    treeRemoveEdge(scratch, e.v, e.w);
    const f = g.edges[f_index];
    treeAddEdge(scratch, f.v, f.w);
    initLowLimValues(g, scratch);
    initCutValues(g, scratch);
    updateRanks(g, scratch);
}

fn updateRanks(g: *Graph, scratch: *Scratch) void {
    var root: u32 = none;
    for (scratch.tree_nodes[0..scratch.tree_nodes_len]) |v| {
        if (g.nodes[v].tree_parent == none) {
            root = v;
            break;
        }
    }
    if (root == none) return;
    var count: u32 = 0;
    for (scratch.tree_nodes[0..scratch.tree_nodes_len]) |v| {
        scratch.tree_order[count] = v;
        count += 1;
    }
    std.mem.sort(u32, scratch.tree_order[0..count], g, lessByLow);
    var i: u32 = 1;
    while (i < count) : (i += 1) {
        const v = scratch.tree_order[i];
        const parent = g.nodes[v].tree_parent;
        if (parent == none) continue;
        var edge_index = g.edgeBetween(v, parent);
        var flipped = false;
        if (edge_index == null) {
            edge_index = g.edgeBetween(parent, v);
            flipped = true;
        }
        const edge = g.edges[edge_index orelse continue];
        g.nodes[v].rank = g.nodes[parent].rank + (if (flipped) edge.minlen else -edge.minlen);
    }
}

fn lessByLow(t: *Graph, a: u32, b: u32) bool {
    return t.nodes[a].tree_low < t.nodes[b].tree_low;
}

fn injectEdgeLabelProxies(g: *Graph, scratch: *Scratch) Error!void {
    const edge_count = g.edge_count;
    var index: u32 = 0;
    while (index < edge_count) : (index += 1) {
        const edge = g.edges[index];
        if (!edge.active or edge.label_width <= 0 or edge.label_height <= 0) continue;
        const v_rank = g.nodes[edge.v].rank;
        const w_rank = g.nodes[edge.w].rank;
        const proxy = try g.addDummy(.edge_proxy, @divTrunc(w_rank - v_rank, 2) + v_rank, index);
        g.nodes[proxy].width = edge.label_width;
        g.nodes[proxy].height = edge.label_height;
        _ = scratch;
    }
}

fn removeEmptyRanks(g: *Graph) void {
    // dagre's nesting graph sets `nodeRankFactor = nodeSep = 1`, and `i % 1 == 0` for every
    // layer: empty ranks are kept. Keeping them is what makes an edge's `minlen` visible in
    // positionY (a labelled edge keeps its label dummy and both spacer ranks).
    _ = g;
}

fn normalizeRanks(g: *Graph) void {
    var min: i32 = std.math.maxInt(i32);
    for (g.nodes[0..g.node_count]) |node| {
        if (node.active and node.rank < min) min = node.rank;
    }
    if (min == std.math.maxInt(i32)) return;
    for (g.nodes[0..g.node_count]) |*node| {
        if (node.active) node.rank -= min;
    }
}

fn removeEdgeLabelProxies(g: *Graph) void {
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active or node.dummy != .edge_proxy) continue;
        if (node.edge_obj < g.edge_count) g.edges[node.edge_obj].label_rank = node.rank;
        g.removeNode(@intCast(index));
    }
}

fn normalize(g: *Graph, scratch: *Scratch) Error!void {
    const start = g.edge_count;
    for (0..start) |index| {
        if (!g.edges[index].active) continue;
        const edge = g.edges[index];
        const v_rank = g.nodes[edge.v].rank;
        const w_rank = g.nodes[edge.w].rank;
        if (w_rank == v_rank + 1) continue;
        if (w_rank <= v_rank) {
            g.removeEdge(@intCast(index));
            continue;
        }
        g.removeEdge(@intCast(index));
        var v = edge.v;
        var rank = v_rank + 1;
        var first: u32 = none;
        while (rank < w_rank) : (rank += 1) {
            const dummy = try g.addDummy(.edge, rank, edge.original);
            const dummy_node = &g.nodes[dummy];
            if (rank == edge.label_rank) {
                dummy_node.dummy = .edge_label;
                dummy_node.width = edge.label_width;
                dummy_node.height = edge.label_height;
            }
            const sub = try g.addEdge(v, dummy, edge.weight, 1, edge.original);
            g.edges[sub].label_width = 0;
            g.edges[sub].label_height = 0;
            if (first == none) first = dummy;
            v = dummy;
        }
        _ = try g.addEdge(v, edge.w, edge.weight, 1, edge.original);
        scratch.originals[edge.original].chain_start = first;
    }
}

fn buildLayers(g: *Graph, scratch: *Scratch) i32 {
    const max_rank = g.maxRank();
    @memset(scratch.layer_len[0..@intCast(max_rank + 1)], 0);
    for (g.nodes[0..g.node_count]) |node| {
        if (!node.active) continue;
        assert(node.rank >= 0 and node.rank <= max_rank);
        scratch.layer_len[@intCast(node.rank)] += 1;
    }
    var start: u32 = 0;
    var rank: i32 = 0;
    while (rank <= max_rank) : (rank += 1) {
        scratch.layer_start[@intCast(rank)] = start;
        scratch.mark[@intCast(rank)] = @intCast(start);
        start += scratch.layer_len[@intCast(rank)];
    }
    scratch.layer_start[@intCast(max_rank + 1)] = start;
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active) continue;
        const at: u32 = @intCast(scratch.mark[@intCast(node.rank)]);
        scratch.layer_data[at] = @intCast(index);
        scratch.mark[@intCast(node.rank)] += 1;
    }
    rank = 0;
    while (rank <= max_rank) : (rank += 1) {
        const from = scratch.layer_start[@intCast(rank)];
        const to = scratch.layer_start[@intCast(rank + 1)];
        std.mem.sort(u32, scratch.layer_data[from..to], g, lessByOrder);
    }
    return max_rank;
}

fn lessByOrder(g: *Graph, a: u32, b: u32) bool {
    return g.nodes[a].order < g.nodes[b].order;
}

fn initOrder(g: *Graph, scratch: *Scratch) void {
    const max_rank = g.maxRank();
    @memset(scratch.layer_len[0..@intCast(max_rank + 1)], 0);
    var count: u32 = 0;
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active) continue;
        scratch.layer_len[@intCast(node.rank)] += 1;
        scratch.tree_order[count] = @intCast(index);
        count += 1;
    }
    var start: u32 = 0;
    var rank: i32 = 0;
    while (rank <= max_rank) : (rank += 1) {
        scratch.layer_start[@intCast(rank)] = start;
        scratch.mark[@intCast(rank)] = @intCast(start);
        start += scratch.layer_len[@intCast(rank)];
    }
    scratch.layer_start[@intCast(max_rank + 1)] = start;
    std.mem.sort(u32, scratch.tree_order[0..count], g, lessByRankStable);
    @memset(scratch.visited[0..g.node_count], false);
    for (scratch.tree_order[0..count]) |v| initOrderDfs(g, v, scratch);
    rank = 0;
    while (rank <= max_rank) : (rank += 1) {
        const from = scratch.layer_start[@intCast(rank)];
        const to = scratch.layer_start[@intCast(rank + 1)];
        for (scratch.layer_data[from..to], 0..) |v, i| g.nodes[v].order = @intCast(i);
    }
}

fn lessByRankStable(g: *Graph, a: u32, b: u32) bool {
    if (g.nodes[a].rank != g.nodes[b].rank) return g.nodes[a].rank < g.nodes[b].rank;
    return a < b;
}

fn initOrderDfs(g: *Graph, v: u32, scratch: *Scratch) void {
    if (scratch.visited[v]) return;
    scratch.visited[v] = true;
    const at: u32 = @intCast(scratch.mark[@intCast(g.nodes[v].rank)]);
    scratch.layer_data[at] = v;
    scratch.mark[@intCast(g.nodes[v].rank)] += 1;
    var e = g.out_head[v];
    while (e != none) : (e = g.out_next[e]) {
        if (!g.edges[e].active) continue;
        initOrderDfs(g, g.edges[e].w, scratch);
    }
}

fn order(g: *Graph, scratch: *Scratch) !void {
    initOrder(g, scratch);
    const max_rank = g.maxRank();
    var best_cross: f64 = std.math.inf(f64);
    var last_best: u32 = 0;
    var iteration: u32 = 0;
    while (last_best < 4 and iteration < 64) : (iteration += 1) {
        const bias_right = iteration % 4 >= 2;
        if (iteration % 2 == 0) {
            var rank: i32 = max_rank - 1;
            while (rank >= 0) : (rank -= 1) sweepRank(g, rank, false, bias_right, scratch);
        } else {
            var rank: i32 = 1;
            while (rank <= max_rank) : (rank += 1) sweepRank(g, rank, true, bias_right, scratch);
        }
        _ = buildLayers(g, scratch);
        const cross = crossCount(g, scratch);
        if (cross < best_cross) {
            best_cross = cross;
            last_best = 0;
            for (g.nodes[0..g.node_count], 0..) |node, index| {
                if (node.active) scratch.order_best[index] = node.order;
            }
        } else {
            last_best += 1;
        }
    }
    for (g.nodes[0..g.node_count], 0..) |*node, index| {
        if (node.active) node.order = scratch.order_best[index];
    }
    _ = buildLayers(g, scratch);
}

fn sweepRank(g: *Graph, rank: i32, down: bool, bias_right: bool, scratch: *Scratch) void {
    if (rank < 0 or rank > g.maxRank()) return;
    const from = scratch.layer_start[@intCast(rank)];
    const to = scratch.layer_start[@intCast(rank + 1)];
    var sortable_len: u32 = 0;
    var unsortable_len: u32 = 0;
    for (scratch.layer_data[from..to], 0..) |v, i| {
        var entry: Entry = .{ .node = v, .i = @intCast(i) };
        var sum: f64 = 0;
        var weight: f64 = 0;
        const edges = if (down) g.in_head[v] else g.out_head[v];
        var e = edges;
        while (e != none) : (e = if (down) g.in_next[e] else g.out_next[e]) {
            if (!g.edges[e].active) continue;
            const neighbor = if (down) g.edges[e].v else g.edges[e].w;
            const w = g.edges[e].weight;
            sum += w * @as(f64, @floatFromInt(g.nodes[neighbor].order));
            weight += w;
        }
        if (weight > 0) {
            entry.sortable = true;
            entry.barycenter = sum / weight;
            entry.weight = weight;
            scratch.entry_buf[sortable_len] = entry;
            sortable_len += 1;
        } else {
            scratch.entry_unsortable[unsortable_len] = entry;
            unsortable_len += 1;
        }
    }
    const context: EntrySortContext = .{ .bias_right = bias_right };
    std.mem.sort(Entry, scratch.entry_buf[0..sortable_len], context, entryLess);
    std.mem.sort(Entry, scratch.entry_unsortable[0..unsortable_len], {}, entryUnsortableLess);
    var result: [limits.diagram_dagre_nodes_max]u32 = undefined;
    var result_len: u32 = 0;
    var unsortable_index: u32 = 0;
    while (unsortable_index < unsortable_len and scratch.entry_unsortable[unsortable_index].i <= 0) : (unsortable_index += 1) {
        result[result_len] = scratch.entry_unsortable[unsortable_index].node;
        result_len += 1;
    }
    var vs_index: i32 = @intCast(result_len);
    for (scratch.entry_buf[0..sortable_len]) |entry| {
        vs_index += 1;
        result[result_len] = entry.node;
        result_len += 1;
        while (unsortable_index < unsortable_len and scratch.entry_unsortable[unsortable_index].i <= vs_index) : (unsortable_index += 1) {
            result[result_len] = scratch.entry_unsortable[unsortable_index].node;
            result_len += 1;
        }
    }
    while (unsortable_index < unsortable_len) : (unsortable_index += 1) {
        result[result_len] = scratch.entry_unsortable[unsortable_index].node;
        result_len += 1;
    }
    for (result[0..result_len], 0..) |v, i| g.nodes[v].order = @intCast(i);
}

const EntrySortContext = struct { bias_right: bool };

fn entryLess(context: EntrySortContext, a: Entry, b: Entry) bool {
    if (a.barycenter < b.barycenter) return true;
    if (a.barycenter > b.barycenter) return false;
    return if (!context.bias_right) a.i < b.i else a.i > b.i;
}

fn entryUnsortableLess(_: void, a: Entry, b: Entry) bool {
    return a.i > b.i;
}

fn crossCount(g: *Graph, scratch: *Scratch) f64 {
    const max_rank = g.maxRank();
    if (max_rank <= 0) return 0;
    var total: f64 = 0;
    var rank: i32 = 1;
    while (rank <= max_rank) : (rank += 1) {
        total += twoLayerCrossCount(g, @intCast(rank - 1), @intCast(rank), scratch);
    }
    return total;
}

fn twoLayerCrossCount(g: *Graph, north: u32, south: u32, scratch: *Scratch) f64 {
    const south_from = scratch.layer_start[south];
    const south_to = scratch.layer_start[south + 1];
    const south_len = south_to - south_from;
    @memset(scratch.mark[0..g.node_count], -1);
    for (scratch.layer_data[south_from..south_to], 0..) |v, i| scratch.mark[v] = @intCast(i);
    var entries_len: u32 = 0;
    const north_from = scratch.layer_start[north];
    const north_to = scratch.layer_start[north + 1];
    for (scratch.layer_data[north_from..north_to]) |v| {
        var e = g.out_head[v];
        while (e != none) : (e = g.out_next[e]) {
            if (!g.edges[e].active) continue;
            const pos = scratch.mark[g.edges[e].w];
            if (pos < 0) continue;
            if (entries_len < scratch.cross_buf.len) {
                scratch.cross_buf[entries_len] = .{ .pos = pos, .weight = g.edges[e].weight };
                entries_len += 1;
            }
        }
    }
    std.mem.sort(CrossEntry, scratch.cross_buf[0..entries_len], {}, crossEntryLess);
    var first_index: u32 = 1;
    while (first_index < south_len) first_index <<= 1;
    const tree_size = 2 * first_index;
    @memset(scratch.cross_tree[0..tree_size], 0);
    const base = first_index - 1;
    var cc: f64 = 0;
    for (scratch.cross_buf[0..entries_len]) |entry| {
        var index: u32 = @as(u32, @intCast(entry.pos)) + base;
        scratch.cross_tree[index] += entry.weight;
        var weight_sum: f64 = 0;
        while (index > 0) {
            if (index % 2 == 1) weight_sum += scratch.cross_tree[index + 1];
            index = (index - 1) >> 1;
            scratch.cross_tree[index] += entry.weight;
        }
        cc += entry.weight * weight_sum;
    }
    return cc;
}

fn crossEntryLess(_: void, a: CrossEntry, b: CrossEntry) bool {
    return a.pos < b.pos;
}

fn position(g: *Graph, scratch: *Scratch) void {
    positionY(g, scratch);
    positionX(g, scratch);
}

fn positionY(g: *Graph, scratch: *Scratch) void {
    _ = buildLayers(g, scratch);
    const max_rank = g.maxRank();
    var prev: f64 = 0;
    var rank: i32 = 0;
    while (rank <= max_rank) : (rank += 1) {
        const from = scratch.layer_start[@intCast(rank)];
        const to = scratch.layer_start[@intCast(rank + 1)];
        var max_height: f64 = 0;
        for (scratch.layer_data[from..to]) |v| max_height = @max(max_height, g.nodes[v].height);
        for (scratch.layer_data[from..to]) |v| g.nodes[v].y = prev + max_height / 2;
        prev += max_height + g.ranksep;
    }
}

fn conflictIndex(g: *Graph, a: u32, b: u32) usize {
    const v = @min(a, b);
    const w = @max(a, b);
    return @as(usize, v) * g.node_count + w;
}

fn addConflict(g: *Graph, scratch: *Scratch, a: u32, b: u32) void {
    const index = conflictIndex(g, a, b);
    scratch.conflict[index / 64] |= @as(u64, 1) << @intCast(index % 64);
}

fn hasConflict(g: *Graph, scratch: *const Scratch, a: u32, b: u32) bool {
    const index = conflictIndex(g, a, b);
    return (scratch.conflict[index / 64] & (@as(u64, 1) << @intCast(index % 64))) != 0;
}

fn findType1Conflicts(g: *Graph, scratch: *Scratch) void {
    @memset(scratch.conflict[0 .. (@as(usize, g.node_count) * g.node_count + 63) / 64], 0);
    const max_rank = g.maxRank();
    var rank: i32 = 1;
    while (rank <= max_rank) : (rank += 1) {
        const prev_from = scratch.layer_start[@intCast(rank - 1)];
        const prev_to = scratch.layer_start[@intCast(rank)];
        const layer_from = scratch.layer_start[@intCast(rank)];
        const layer_to = scratch.layer_start[@intCast(rank + 1)];
        const prev_layer_len: i32 = @intCast(prev_to - prev_from);
        var k0: i32 = 0;
        var scan_pos: usize = 0;
        const last_node = if (layer_to > layer_from) scratch.layer_data[layer_to - 1] else none;
        for (scratch.layer_data[layer_from..layer_to], 0..) |v, i| {
            var w: u32 = none;
            if (g.nodes[v].dummy != .none) {
                var e = g.in_head[v];
                while (e != none) : (e = g.in_next[e]) {
                    if (!g.edges[e].active) continue;
                    if (g.nodes[g.edges[e].v].dummy != .none) {
                        w = g.edges[e].v;
                        break;
                    }
                }
            }
            const k1: i32 = if (w != none) g.nodes[w].order else prev_layer_len;
            if (w != none or v == last_node) {
                var scan_index = scan_pos;
                while (scan_index <= i and layer_from + scan_index < layer_to) : (scan_index += 1) {
                    const scan_node = scratch.layer_data[layer_from + scan_index];
                    var e = g.in_head[scan_node];
                    while (e != none) : (e = g.in_next[e]) {
                        if (!g.edges[e].active) continue;
                        const u = g.edges[e].v;
                        const u_pos = g.nodes[u].order;
                        if ((u_pos < k0 or k1 < u_pos) and !(g.nodes[u].dummy != .none and g.nodes[scan_node].dummy != .none)) {
                            addConflict(g, scratch, u, scan_node);
                        }
                    }
                }
                scan_pos = i + 1;
                k0 = k1;
            }
        }
    }
}

const Align = struct { vert_up: bool, horiz_left: bool };

fn positionX(g: *Graph, scratch: *Scratch) void {
    _ = buildLayers(g, scratch);
    findType1Conflicts(g, scratch);
    const n: usize = g.node_count;
    const alignments = [_]Align{
        .{ .vert_up = true, .horiz_left = true },
        .{ .vert_up = true, .horiz_left = false },
        .{ .vert_up = false, .horiz_left = true },
        .{ .vert_up = false, .horiz_left = false },
    };
    for (alignments, 0..) |alignment, alignment_index| {
        verticalAlignment(g, scratch, alignment);
        horizontalCompaction(g, scratch, alignment, alignment_index);
    }
    // Align the four candidates and balance each node's x.
    const best = findSmallestWidthAlignment(g, scratch);
    const best_min = alignmentMin(g, scratch, best);
    const best_max = alignmentMax(g, scratch, best);
    for (alignments, 0..) |alignment, alignment_index| {
        const xs = scratch.xss[alignment_index * n ..][0..n];
        const min = alignmentMin(g, scratch, alignment_index);
        const max = alignmentMax(g, scratch, alignment_index);
        const delta: f64 = if (alignment.horiz_left) best_min - min else best_max - max;
        if (delta != 0) for (xs) |*x| {
            x.* += delta;
        };
    }
    for (g.nodes[0..g.node_count], 0..) |*node, index| {
        if (!node.active) continue;
        var values: [4]f64 = undefined;
        for (0..4) |a| values[a] = scratch.xss[a * n + index];
        std.mem.sort(f64, &values, {}, std.sort.asc(f64));
        node.x = (values[1] + values[2]) / 2;
    }
}

fn layerRankRange(g: *Graph, alignment: Align) struct { from: i32, to: i32 } {
    const max_rank = g.maxRank();
    if (alignment.vert_up) return .{ .from = 0, .to = max_rank };
    return .{ .from = max_rank, .to = 0 };
}

fn verticalAlignment(g: *Graph, scratch: *Scratch, alignment: Align) void {
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active) continue;
        scratch.root[index] = @intCast(index);
        scratch.alignments[index] = @intCast(index);
    }
    // Position of each node in the adjusted layering.
    const range = layerRankRange(g, alignment);
    const step: i32 = if (alignment.vert_up) 1 else -1;
    var rank = range.from;
    while (true) {
        const from = scratch.layer_start[@intCast(rank)];
        const to = scratch.layer_start[@intCast(rank + 1)];
        const len = to - from;
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            const pos_index = if (alignment.horiz_left) i else len - 1 - i;
            const v = scratch.layer_data[from + pos_index];
            scratch.pos[v] = @intCast(i);
        }
        if (rank == range.to) break;
        rank += step;
    }
    rank = range.from;
    while (true) {
        const from = scratch.layer_start[@intCast(rank)];
        const to = scratch.layer_start[@intCast(rank + 1)];
        const len = to - from;
        var prev_pos: i32 = -1;
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            const pos_index = if (alignment.horiz_left) i else len - 1 - i;
            const v = scratch.layer_data[from + pos_index];
            var count: u32 = 0;
            if (alignment.vert_up) {
                count = g.predecessors(v, scratch.neighbor_buf);
            } else {
                count = g.successors(v, scratch.neighbor_buf);
            }
            if (count == 0) continue;
            std.mem.sort(u32, scratch.neighbor_buf[0..count], scratch, neighborLess);
            const mp: f64 = @as(f64, @floatFromInt(count - 1)) / 2;
            var j: u32 = @intFromFloat(@floor(mp));
            const last: u32 = @intFromFloat(@ceil(mp));
            while (j <= last) : (j += 1) {
                const w = scratch.neighbor_buf[j];
                if (scratch.alignments[v] == v and prev_pos < scratch.pos[w] and !hasConflict(g, scratch, v, w)) {
                    scratch.alignments[w] = v;
                    scratch.alignments[v] = scratch.root[w];
                    scratch.root[v] = scratch.root[w];
                    prev_pos = scratch.pos[w];
                }
            }
        }
        if (rank == range.to) break;
        rank += step;
    }
}

fn neighborLess(scratch: *Scratch, a: u32, b: u32) bool {
    return scratch.pos[a] < scratch.pos[b];
}

fn horizontalCompaction(g: *Graph, scratch: *Scratch, alignment: Align, alignment_index: usize) void {
    const n: usize = g.node_count;
    @memset(scratch.block_layer[0..n], std.math.maxInt(i32));
    var block_count: u32 = 0;
    scratch.block_edge_count = 0;
    // Build the block graph from adjacent nodes in each layer, in adjusted order.
    const range = layerRankRange(g, alignment);
    const step: i32 = if (alignment.vert_up) 1 else -1;
    var rank = range.from;
    while (true) {
        const from = scratch.layer_start[@intCast(rank)];
        const to = scratch.layer_start[@intCast(rank + 1)];
        const len = to - from;
        var previous: u32 = none;
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            const pos_index = if (alignment.horiz_left) i else len - 1 - i;
            const v = scratch.layer_data[from + pos_index];
            const v_root = scratch.root[v];
            if (scratch.block_layer[v_root] == std.math.maxInt(i32)) {
                scratch.block_layer[v_root] = @intCast(block_count);
                scratch.block_nodes[block_count] = v_root;
                block_count += 1;
            }
            if (previous != none) {
                const u = previous;
                const u_root = scratch.root[u];
                const weight = sep(g, v, u, !alignment.horiz_left);
                var found = false;
                for (scratch.block_edges[0..scratch.block_edge_count]) |*edge| {
                    if (edge.u == u_root and edge.v == v_root) {
                        edge.weight = @max(edge.weight, weight);
                        found = true;
                        break;
                    }
                }
                if (!found and scratch.block_edge_count < scratch.block_edges.len) {
                    scratch.block_edges[scratch.block_edge_count] = .{ .u = u_root, .v = v_root, .weight = weight };
                    scratch.block_edge_count += 1;
                }
            }
            previous = v;
        }
        if (rank == range.to) break;
        rank += step;
    }
    // Kahn topological order (the block graph is a DAG: edges go forward through the layers).
    for (scratch.block_indegree[0..block_count]) |*degree| degree.* = 0;
    for (scratch.block_edges[0..scratch.block_edge_count]) |edge| {
        // Find the edge target's slot in block_nodes.
        for (scratch.block_nodes[0..block_count], 0..) |node, index| {
            if (node == edge.v) {
                scratch.block_indegree[index] += 1;
                break;
            }
        }
    }
    var queue_len: u32 = 0;
    for (scratch.block_nodes[0..block_count], 0..) |node, index| {
        if (scratch.block_indegree[index] == 0) {
            scratch.block_queue[queue_len] = node;
            queue_len += 1;
        }
    }
    var topo: [limits.diagram_dagre_nodes_max]u32 = undefined;
    var topo_len: u32 = 0;
    var head: u32 = 0;
    while (head < queue_len) : (head += 1) {
        const node = scratch.block_queue[head];
        topo[topo_len] = node;
        topo_len += 1;
        for (scratch.block_edges[0..scratch.block_edge_count]) |edge| {
            if (edge.u != node) continue;
            const target_index = blockIndex(scratch, block_count, edge.v) orelse continue;
            scratch.block_indegree[target_index] -= 1;
            if (scratch.block_indegree[target_index] == 0) {
                if (queue_len < scratch.block_queue.len) {
                    scratch.block_queue[queue_len] = edge.v;
                    queue_len += 1;
                }
            }
        }
    }
    if (topo_len < block_count) {
        // A cycle should be impossible; append the rest in block order.
        for (scratch.block_nodes[0..block_count]) |node| {
            if (blockIndex(scratch, block_count, node) != null and !contains(topo[0..topo_len], node)) {
                topo[topo_len] = node;
                topo_len += 1;
            }
        }
    }
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (node.active) scratch.xs[index] = 0;
    }
    // Pass 1: smallest coordinates (longest paths from the sources).
    for (topo[0..topo_len]) |u_root| {
        for (scratch.block_edges[0..scratch.block_edge_count]) |edge| {
            if (edge.u == u_root) scratch.xs[edge.v] = @max(scratch.xs[edge.v], scratch.xs[u_root] + edge.weight);
        }
    }
    // Pass 2: remove unused space (latest coordinates from the sinks).
    var i: u32 = topo_len;
    while (i > 0) {
        i -= 1;
        const v_root = topo[i];
        var min: f64 = std.math.inf(f64);
        for (scratch.block_edges[0..scratch.block_edge_count]) |edge| {
            if (edge.u == v_root) min = @min(min, scratch.xs[edge.v] - edge.weight);
        }
        if (min != std.math.inf(f64)) scratch.xs[v_root] = @max(scratch.xs[v_root], min);
    }
    const xs_out = scratch.xss[alignment_index * n ..][0..n];
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active) continue;
        var x = scratch.xs[scratch.root[index]];
        if (!alignment.horiz_left) x = -x;
        xs_out[index] = x;
    }
}

fn blockIndex(scratch: *const Scratch, block_count: u32, node: u32) ?u32 {
    for (scratch.block_nodes[0..block_count], 0..) |candidate, index| {
        if (candidate == node) return @intCast(index);
    }
    return null;
}

fn contains(items: []const u32, value: u32) bool {
    for (items) |item| if (item == value) return true;
    return false;
}

fn sep(g: *const Graph, v: u32, u: u32, reverse_sep: bool) f64 {
    _ = reverse_sep; // `labelpos: 'c'` has no label offset.
    var sum: f64 = 0;
    sum += g.nodes[v].width / 2;
    sum += (if (g.nodes[v].dummy != .none) g.edgesep else g.nodesep) / 2;
    sum += (if (g.nodes[u].dummy != .none) g.edgesep else g.nodesep) / 2;
    sum += g.nodes[u].width / 2;
    return sum;
}

fn alignmentMin(g: *const Graph, scratch: *const Scratch, alignment_index: usize) f64 {
    const n: usize = g.node_count;
    const xs = scratch.xss[alignment_index * n ..][0..n];
    var min: f64 = std.math.inf(f64);
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active) continue;
        min = @min(min, xs[index] - node.width / 2);
    }
    return min;
}

fn alignmentMax(g: *const Graph, scratch: *const Scratch, alignment_index: usize) f64 {
    const n: usize = g.node_count;
    const xs = scratch.xss[alignment_index * n ..][0..n];
    var max: f64 = -std.math.inf(f64);
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active) continue;
        max = @max(max, xs[index] + node.width / 2);
    }
    return max;
}

fn findSmallestWidthAlignment(g: *Graph, scratch: *const Scratch) usize {
    var best: usize = 0;
    var best_width: f64 = std.math.inf(f64);
    for (0..4) |alignment| {
        const width = alignmentMax(g, scratch, alignment) - alignmentMin(g, scratch, alignment);
        if (width < best_width) {
            best_width = width;
            best = alignment;
        }
    }
    return best;
}

fn insertSelfEdges(g: *Graph, scratch: *Scratch) Error!void {
    _ = buildLayers(g, scratch);
    const max_rank = g.maxRank();
    var rank: i32 = 0;
    while (rank <= max_rank) : (rank += 1) {
        const from = scratch.layer_start[@intCast(rank)];
        const to = scratch.layer_start[@intCast(rank + 1)];
        var order_shift: u32 = 0;
        var i: u32 = 0;
        while (i < to - from) : (i += 1) {
            const v = scratch.layer_data[from + i];
            const node = &g.nodes[v];
            node.order = @intCast(i + order_shift);
            var s: u32 = 0;
            while (s < node.self_edge_len) : (s += 1) {
                const original_index = scratch.self_edges[node.self_edge_start + s];
                const original = scratch.originals[original_index];
                order_shift += 1;
                const dummy = try g.addDummy(.self_edge, rank, original_index);
                g.nodes[dummy].width = original.label_width;
                g.nodes[dummy].height = original.label_height;
                g.nodes[dummy].order = @intCast(i + order_shift);
            }
        }
    }
}

fn routeOriginals(g: *Graph, scratch: *Scratch) Error!void {
    scratch.points_len = 0;
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active or node.dummy != .self_edge) continue;
        const original_index = node.edge_obj;
        const original = &scratch.originals[original_index];
        const from = g.nodes[original.from];
        const x = from.x + from.width / 2;
        const y = from.y;
        const dx = node.x - x;
        const dy = from.height / 2;
        const start = scratch.points_len;
        const pts = [_]Point{
            .{ .x = x + 2 * dx / 3, .y = y - dy },
            .{ .x = x + 5 * dx / 6, .y = y - dy },
            .{ .x = x + dx, .y = y },
            .{ .x = x + 5 * dx / 6, .y = y + dy },
            .{ .x = x + 2 * dx / 3, .y = y + dy },
        };
        for (pts) |point| {
            if (scratch.points_len == scratch.points.len) return error.TooComplex;
            scratch.points[scratch.points_len] = point;
            scratch.points_len += 1;
        }
        original.points_start = start;
        original.points_len = 5;
        original.label_x = node.x;
        original.label_y = node.y;
        g.removeNode(@intCast(index));
    }
    for (scratch.originals[0..scratch.original_count]) |*original| {
        if (original.from == original.to) continue;
        if (original.chain_start == none) continue;
        const start = scratch.points_len;
        var v = original.chain_start;
        var guard: u32 = 0;
        while (v != none and guard < g.node_count + 1) : (guard += 1) {
            const node = g.nodes[v];
            if (node.dummy == .none) break;
            if (scratch.points_len == scratch.points.len) return error.TooComplex;
            scratch.points[scratch.points_len] = .{ .x = node.x, .y = node.y };
            scratch.points_len += 1;
            if (node.dummy == .edge_label) {
                original.label_x = node.x;
                original.label_y = node.y;
            }
            var next: u32 = none;
            var e = g.out_head[v];
            while (e != none) : (e = g.out_next[e]) {
                if (g.edges[e].active) {
                    next = g.edges[e].w;
                    break;
                }
            }
            v = next;
        }
        original.points_start = start;
        original.points_len = scratch.points_len - start;
        if (original.reversed) std.mem.reverse(Point, scratch.points[start..scratch.points_len]);
    }
}

fn swapWidthHeight(g: *Graph) void {
    for (g.nodes[0..g.node_count]) |*node| {
        if (!node.active) continue;
        const width = node.width;
        node.width = node.height;
        node.height = width;
    }
}

fn swapXY(g: *Graph, scratch: *Scratch) void {
    for (g.nodes[0..g.node_count]) |*node| {
        if (!node.active) continue;
        const x = node.x;
        node.x = node.y;
        node.y = x;
    }
    for (scratch.points[0..scratch.points_len]) |*point| {
        const x = point.x;
        point.x = point.y;
        point.y = x;
    }
    for (scratch.originals[0..scratch.original_count]) |*original| {
        const x = original.label_x;
        original.label_x = original.label_y;
        original.label_y = x;
    }
}

fn reverseY(g: *Graph, scratch: *Scratch) void {
    for (g.nodes[0..g.node_count]) |*node| {
        if (!node.active) continue;
        node.y = -node.y;
    }
    for (scratch.points[0..scratch.points_len]) |*point| point.y = -point.y;
    for (scratch.originals[0..scratch.original_count]) |*original| original.label_y = -original.label_y;
}

fn finishLayout(g: *Graph, scratch: *Scratch, options: Options) Layout {
    var min_x: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    var min_y: f64 = std.math.inf(f64);
    var max_y: f64 = -std.math.inf(f64);
    for (g.nodes[0..g.node_count]) |node| {
        if (!node.active) continue;
        min_x = @min(min_x, node.x - node.width / 2);
        max_x = @max(max_x, node.x + node.width / 2);
        min_y = @min(min_y, node.y - node.height / 2);
        max_y = @max(max_y, node.y + node.height / 2);
    }
    for (scratch.points[0..scratch.points_len]) |point| {
        min_x = @min(min_x, point.x);
        max_x = @max(max_x, point.x);
        min_y = @min(min_y, point.y);
        max_y = @max(max_y, point.y);
    }
    for (scratch.originals[0..scratch.original_count]) |original| {
        if (original.label_width <= 0 and original.label_height <= 0) continue;
        if (original.from == original.to or original.points_len > 0) {
            min_x = @min(min_x, original.label_x - original.label_width / 2);
            max_x = @max(max_x, original.label_x + original.label_width / 2);
            min_y = @min(min_y, original.label_y - original.label_height / 2);
            max_y = @max(max_y, original.label_y + original.label_height / 2);
        }
    }
    if (min_x == std.math.inf(f64)) return .{};
    const offset_x = options.margin - min_x;
    const offset_y = options.margin - min_y;
    for (g.nodes[0..g.node_count]) |*node| {
        if (!node.active) continue;
        node.x += offset_x;
        node.y += offset_y;
    }
    for (scratch.points[0..scratch.points_len]) |*point| {
        point.x += offset_x;
        point.y += offset_y;
    }
    for (scratch.originals[0..scratch.original_count], 0..) |*original, index| {
        original.label_x += offset_x;
        original.label_y += offset_y;
        scratch.edge_placements[index] = .{
            .points_start = original.points_start,
            .points_len = original.points_len,
            .label_x = original.label_x,
            .label_y = original.label_y,
            .label_width = original.label_width,
            .label_height = original.label_height,
        };
    }
    for (g.nodes[0..g.node_count]) |node| {
        if (!node.active or node.orig == none) continue;
        scratch.node_placements[node.orig] = .{ .x = node.x, .y = node.y, .width = node.width, .height = node.height };
    }
    return .{
        .width = max_x - min_x + 2 * options.margin,
        .height = max_y - min_y + 2 * options.margin,
        .nodes = scratch.node_placements[0..scratch.real_node_count],
        .edges = scratch.edge_placements[0..scratch.original_count],
        .points = scratch.points[0..scratch.points_len],
    };
}

test "dagre: reference flowchart positions and edge label" {
    const testing = std.testing;
    var node_buf: [32]parser.Node = undefined;
    var edge_buf: [32]parser.Edge = undefined;
    var text_buf: [4096]u8 = undefined;
    var class_defs: [8]parser.ClassDef = undefined;
    var node_styles: [8]parser.NodeStyle = undefined;
    var link_styles: [8]parser.LinkStyle = undefined;
    const graph = try parser.parse(
        "flowchart TD\n A[Start] --> B{Is it?}\n B -->|Yes| C[OK]\n B -->|No| D[End]\n C --> E((Done))\n",
        .{ .nodes = &node_buf, .edges = &edge_buf, .text = &text_buf, .class_defs = &class_defs, .node_styles = &node_styles, .link_styles = &link_styles },
    );
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const sizes = [_]LabelBox{
        .{ .width = 180, .height = 54 },
        .{ .width = 174, .height = 174 },
        .{ .width = 180, .height = 54 },
        .{ .width = 180, .height = 54 },
        .{ .width = 137.376, .height = 137.376 },
    };
    const labels = [_]LabelBox{
        .{},
        .{ .width = 30, .height = 24, .lines = 1 },
        .{ .width = 20, .height = 24, .lines = 1 },
        .{},
    };
    const result = try layout(graph, &sizes, &labels, .{}, &scratch);
    try testing.expectApproxEqAbs(@as(f64, 426), result.width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 609.376), result.height, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 213), result.nodes[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 35), result.nodes[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 199), result.nodes[1].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 387), result.nodes[2].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 98), result.nodes[2].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 328), result.nodes[3].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 532.688), result.nodes[4].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 98), result.edges[1].label_x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 323), result.edges[1].label_y, 0.01);
    try testing.expect(result.edges[1].points_len >= 1);
}

test "dagre: rankdir LR rotates the same graph" {
    const testing = std.testing;
    var node_buf: [8]parser.Node = undefined;
    var edge_buf: [8]parser.Edge = undefined;
    var text_buf: [1024]u8 = undefined;
    var class_defs: [4]parser.ClassDef = undefined;
    var node_styles: [4]parser.NodeStyle = undefined;
    var link_styles: [4]parser.LinkStyle = undefined;
    const graph = try parser.parse(
        "graph LR\n A[Alpha] --> B[Beta]\n B --> C[Gamma]\n",
        .{ .nodes = &node_buf, .edges = &edge_buf, .text = &text_buf, .class_defs = &class_defs, .node_styles = &node_styles, .link_styles = &link_styles },
    );
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const sizes = [_]LabelBox{ .{ .width = 180, .height = 54 }, .{ .width = 180, .height = 54 }, .{ .width = 180, .height = 54 } };
    const labels = [_]LabelBox{ .{}, .{} };
    const result = try layout(graph, &sizes, &labels, .{ .rankdir = .lr }, &scratch);
    try testing.expectApproxEqAbs(@as(f64, 180), result.nodes[0].width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 54), result.nodes[0].height, 0.01);
    try testing.expect(result.nodes[1].x > result.nodes[0].x);
    try testing.expectApproxEqAbs(result.nodes[0].y, result.nodes[1].y, 0.01);
}
