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
    clusters: []const ClusterPlacement = &.{},
};

pub const ClusterPlacement = struct {
    /// Center and border-box size in CSS px.
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
};

const Dummy = enum(u8) { none, edge, edge_label, edge_proxy, self_edge, border, root };
const BorderSide = enum(u8) { none, left, right };

const DagreNode = struct {
    active: bool = true,
    /// The parser node this is, or `none` for a dummy or a cluster.
    orig: u32 = none,
    /// The parser cluster index when this synthetic node is a subgraph container, else `none`.
    orig_cluster: u32 = none,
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
    /// Compound hierarchy (dagre's graphlib parent/children). `parent` is `none` at the top
    /// level; `child_head`/`child_tail`/`sibling_next` chain a node's children.
    parent: u32 = none,
    child_head: u32 = none,
    child_tail: u32 = none,
    sibling_next: u32 = none,
    /// A cluster node's border dummies and its rank span (assigned by `assignRankMinMax`).
    has_rank: bool = false,
    has_min_rank: bool = false,
    min_rank: i32 = 0,
    max_rank: i32 = 0,
    border_top: u32 = none,
    border_bottom: u32 = none,
    border_left_head: u32 = none,
    border_left_tail: u32 = none,
    border_right_head: u32 = none,
    border_right_tail: u32 = none,
    nest_depth: i32 = 0,
    /// Border dummy state: the cluster it belongs to, its rank and side, and the next dummy on
    /// the cluster's left/right chain.
    border_cluster: u32 = none,
    border_rank: i32 = 0,
    border_side: BorderSide = .none,
    border_next: u32 = none,
    /// Postorder numbers of the hierarchy for `parentDummyChains`.
    post_low: i32 = 0,
    post_lim: i32 = 0,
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
    /// A nesting-graph edge (removed by `nestingGraphCleanup`).
    nesting_edge: bool = false,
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

const CgEdge = struct { v: u32, w: u32 };
const RcLink = struct { entry: u32, next: u32 };

/// One movable child of a layer-graph node during compound ordering (dagre's sort entries),
/// plus the linked list of vs elements it has absorbed while resolving constraints.
const SortEntry = struct {
    node: u32 = none,
    i: i32 = 0,
    bary: f64 = 0,
    weight: f64 = 0,
    has_bary: bool = false,
    vs_head: u32 = none,
    vs_tail: u32 = none,
    elem_next: u32 = none,
    merged: bool = false,
    indegree: u32 = 0,
    expanded_len: u32 = 0,
};

const SortResult = struct {
    vs_start: u32 = 0,
    vs_len: u32 = 0,
    bary: f64 = 0,
    weight: f64 = 0,
    has_bary: bool = false,
};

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
    cluster_placements: []ClusterPlacement,
    cluster_nodes: []u32,
    real_node_ids: []u32,
    real_node_count: u32 = 0,
    original_count: u32 = 0,
    cluster_count: u32 = 0,
    points_len: u32 = 0,
    /// The first dummy of each normalized edge, in edge order (dagre's `dummyChains`).
    dummy_chains: []u32,
    dummy_chain_len: u32 = 0,
    /// Constraint graph for compound ordering (compacted edges; the bitset reuses `conflict`).
    cg_edges: []CgEdge,
    cg_edge_len: u32 = 0,
    /// One rank's layer graph, rebuilt per sweep.
    lg_present: []bool,
    lg_parent: []u32,
    lg_child_head: []u32,
    lg_child_tail: []u32,
    lg_sibling_next: []u32,
    lg_border_left: []u32,
    lg_border_right: []u32,
    lg_in_head: []u32,
    lg_in_tail: []u32,
    lg_edge_from: []u32,
    lg_edge_to: []u32,
    lg_edge_weight: []f64,
    lg_edge_next: []u32,
    lg_edge_count: u32 = 0,
    lg_root: u32 = 0,
    /// Compound ordering sort scratch.
    sort_entries: []SortEntry,
    sort_entry_len: u32 = 0,
    sort_vs: []u32,
    sort_vs_len: u32 = 0,
    sort_results: []SortResult,
    sort_result_valid: []bool,
    rc_map: []u32,
    rc_in_head: []u32,
    rc_in_tail: []u32,
    rc_out_head: []u32,
    rc_out_tail: []u32,
    rc_links: []RcLink,
    rc_link_len: u32 = 0,
    rc_stack: []u32,
    rc_entries: []u32,
    rc_reverse: []u32,
    prev_group: []u32,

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
        scratch.cluster_placements = try allocator.alloc(ClusterPlacement, limits.diagram_clusters_max);
        scratch.cluster_nodes = try allocator.alloc(u32, limits.diagram_clusters_max);
        scratch.real_node_ids = try allocator.alloc(u32, limits.diagram_nodes_max);
        scratch.points_len = 0;
        scratch.cluster_count = 0;
        scratch.dummy_chains = try allocator.alloc(u32, limits.diagram_edges_max);
        scratch.dummy_chain_len = 0;
        scratch.cg_edges = try allocator.alloc(CgEdge, limits.diagram_dagre_edges_max);
        scratch.cg_edge_len = 0;
        const nodes_plus_one = @as(usize, n) + 1;
        scratch.lg_present = try allocator.alloc(bool, n);
        scratch.lg_parent = try allocator.alloc(u32, nodes_plus_one);
        scratch.lg_child_head = try allocator.alloc(u32, nodes_plus_one);
        scratch.lg_child_tail = try allocator.alloc(u32, nodes_plus_one);
        scratch.lg_sibling_next = try allocator.alloc(u32, nodes_plus_one);
        scratch.lg_border_left = try allocator.alloc(u32, n);
        scratch.lg_border_right = try allocator.alloc(u32, n);
        scratch.lg_in_head = try allocator.alloc(u32, n);
        scratch.lg_in_tail = try allocator.alloc(u32, n);
        scratch.lg_edge_from = try allocator.alloc(u32, e);
        scratch.lg_edge_to = try allocator.alloc(u32, e);
        scratch.lg_edge_weight = try allocator.alloc(f64, e);
        scratch.lg_edge_next = try allocator.alloc(u32, e);
        scratch.lg_edge_count = 0;
        scratch.sort_entries = try allocator.alloc(SortEntry, n);
        scratch.sort_entry_len = 0;
        scratch.sort_vs = try allocator.alloc(u32, @as(usize, n) * 20);
        scratch.sort_vs_len = 0;
        scratch.sort_results = try allocator.alloc(SortResult, n);
        scratch.sort_result_valid = try allocator.alloc(bool, n);
        scratch.rc_map = try allocator.alloc(u32, n);
        scratch.rc_in_head = try allocator.alloc(u32, n);
        scratch.rc_in_tail = try allocator.alloc(u32, n);
        scratch.rc_out_head = try allocator.alloc(u32, n);
        scratch.rc_out_tail = try allocator.alloc(u32, n);
        scratch.rc_links = try allocator.alloc(RcLink, @as(usize, e) * 2);
        scratch.rc_link_len = 0;
        scratch.rc_stack = try allocator.alloc(u32, n);
        scratch.rc_entries = try allocator.alloc(u32, n);
        scratch.rc_reverse = try allocator.alloc(u32, n);
        scratch.prev_group = try allocator.alloc(u32, nodes_plus_one);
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
        allocator.free(scratch.cluster_placements);
        allocator.free(scratch.cluster_nodes);
        allocator.free(scratch.real_node_ids);
        allocator.free(scratch.dummy_chains);
        allocator.free(scratch.cg_edges);
        allocator.free(scratch.lg_present);
        allocator.free(scratch.lg_parent);
        allocator.free(scratch.lg_child_head);
        allocator.free(scratch.lg_child_tail);
        allocator.free(scratch.lg_sibling_next);
        allocator.free(scratch.lg_border_left);
        allocator.free(scratch.lg_border_right);
        allocator.free(scratch.lg_in_head);
        allocator.free(scratch.lg_in_tail);
        allocator.free(scratch.lg_edge_from);
        allocator.free(scratch.lg_edge_to);
        allocator.free(scratch.lg_edge_weight);
        allocator.free(scratch.lg_edge_next);
        allocator.free(scratch.sort_entries);
        allocator.free(scratch.sort_vs);
        allocator.free(scratch.sort_results);
        allocator.free(scratch.sort_result_valid);
        allocator.free(scratch.rc_map);
        allocator.free(scratch.rc_in_head);
        allocator.free(scratch.rc_in_tail);
        allocator.free(scratch.rc_out_head);
        allocator.free(scratch.rc_out_tail);
        allocator.free(scratch.rc_links);
        allocator.free(scratch.rc_stack);
        allocator.free(scratch.rc_entries);
        allocator.free(scratch.rc_reverse);
        allocator.free(scratch.prev_group);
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
    compound: bool = false,
    nesting_root: u32 = none,
    node_rank_factor: i32 = 1,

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
            .compound = false,
            .nesting_root = none,
            .node_rank_factor = 1,
        };
    }

    fn addNode(g: *Graph, node: DagreNode) !u32 {
        if (g.node_count == g.nodes.len) return error.TooComplex;
        const index = g.node_count;
        g.nodes[index] = node;
        g.nodes[index].parent = none;
        g.nodes[index].child_head = none;
        g.nodes[index].child_tail = none;
        g.nodes[index].sibling_next = none;
        g.out_head[index] = none;
        g.out_tail[index] = none;
        g.in_head[index] = none;
        g.in_tail[index] = none;
        g.node_count += 1;
        return index;
    }

    fn children(g: *const Graph, v: u32) u32 {
        return if (g.nodes[v].child_head != none) 1 else 0;
    }

    fn setParent(g: *Graph, v: u32, parent: u32) void {
        if (g.nodes[v].parent != none) g.unlinkChild(v);
        g.nodes[v].parent = parent;
        if (parent == none) return;
        g.nodes[v].sibling_next = none;
        const p = &g.nodes[parent];
        if (p.child_head == none) {
            p.child_head = v;
            p.child_tail = v;
        } else {
            g.nodes[p.child_tail].sibling_next = v;
            p.child_tail = v;
        }
    }

    fn unlinkChild(g: *Graph, v: u32) void {
        const old = g.nodes[v].parent;
        if (old == none) return;
        var prev: u32 = none;
        var it = g.nodes[old].child_head;
        while (it != none) : (it = g.nodes[it].sibling_next) {
            if (it == v) {
                if (prev == none) {
                    g.nodes[old].child_head = g.nodes[it].sibling_next;
                } else {
                    g.nodes[prev].sibling_next = g.nodes[it].sibling_next;
                }
                if (g.nodes[old].child_tail == it) g.nodes[old].child_tail = prev;
                break;
            }
            prev = it;
        }
        g.nodes[v].parent = none;
        g.nodes[v].sibling_next = none;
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
        if (g.nodes[index].parent != none) g.unlinkChild(index);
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
            if (inRank(node) and node.rank > max) max = node.rank;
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
    if (source.clusters.len > limits.diagram_clusters_max) return error.TooComplex;
    var g = Graph.init(scratch);
    g.ranksep = options.rank_spacing;
    g.nodesep = options.node_spacing;
    g.edgesep = 20;
    const compound = source.clusters.len > 0;
    g.compound = compound;
    scratch.real_node_count = @intCast(source.nodes.len);
    scratch.original_count = @intCast(source.edges.len);
    scratch.cluster_count = @intCast(source.clusters.len);
    if (compound) {
        try addCompoundNodes(&g, source, node_sizes, scratch);
    } else {
        _ = try addRealNodes(&g, source, node_sizes, scratch);
    }
    try addOriginalEdges(&g, source, edge_labels, options, scratch);
    makeSpaceForEdgeLabels(&g);
    removeSelfEdges(&g, scratch);
    try acyclic(&g, scratch);
    if (compound) {
        try nestingGraphRun(&g, scratch);
        // rank() runs on dagre's non-compound view: hide the cluster containers while ranking.
        for (g.nodes[0..g.node_count]) |*node| {
            if (node.orig_cluster != none) node.active = false;
        }
        try assignRanks(&g, scratch);
        for (g.nodes[0..g.node_count]) |*node| {
            if (node.orig_cluster != none) node.active = true;
        }
        try injectEdgeLabelProxies(&g, scratch);
        removeEmptyRanksCompound(&g, scratch);
        nestingGraphCleanup(&g, scratch);
        normalizeRanks(&g);
        assignRankMinMax(&g, scratch);
        removeEdgeLabelProxies(&g);
        try normalize(&g, scratch);
        try parentDummyChains(&g, scratch);
        try addBorderSegments(&g, scratch);
        try order(&g, scratch);
        try insertSelfEdges(&g, scratch);
    } else {
        try assignRanks(&g, scratch);
        try injectEdgeLabelProxies(&g, scratch);
        removeEmptyRanks(&g);
        normalizeRanks(&g);
        removeEdgeLabelProxies(&g);
        try normalize(&g, scratch);
        try order(&g, scratch);
        try insertSelfEdges(&g, scratch);
    }
    const adjusted = options.rankdir == .lr or options.rankdir == .rl;
    if (adjusted) swapWidthHeight(&g);
    position(&g, scratch);
    if (compound) removeBorderNodes(&g, scratch);
    try routeOriginals(&g, scratch);
    if (options.rankdir == .bt or options.rankdir == .rl) reverseY(&g, scratch);
    if (adjusted) {
        swapXY(&g, scratch);
        swapWidthHeight(&g);
    }
    return finishLayout(&g, scratch, options);
}

fn addRealNodes(g: *Graph, source: parser.Graph, node_sizes: []const LabelBox, scratch: *Scratch) Error!u32 {
    var count: u32 = 0;
    for (source.nodes, 0..) |_, index| {
        const id = try g.addNode(.{
            .orig = @intCast(index),
            .width = node_sizes[index].width,
            .height = node_sizes[index].height,
        });
        scratch.real_node_ids[index] = id;
        count += 1;
    }
    return count;
}

/// Adds the cluster containers first (in reverse close order, matching Mermaid's data-node
/// order) and then the real nodes, wiring each node's compound parent.
fn addCompoundNodes(g: *Graph, source: parser.Graph, node_sizes: []const LabelBox, scratch: *Scratch) Error!void {
    const clusters = source.clusters;
    var slot: usize = 0;
    while (slot < clusters.len) : (slot += 1) {
        const cluster_index: u32 = if (source.cluster_close_order.len == clusters.len)
            source.cluster_close_order[clusters.len - 1 - slot]
        else
            @intCast(slot);
        const id = try g.addNode(.{ .orig_cluster = cluster_index });
        scratch.cluster_nodes[cluster_index] = id;
    }
    for (clusters, 0..) |cluster, cluster_index| {
        const node_id = scratch.cluster_nodes[cluster_index];
        if (cluster.parent != none) {
            if (cluster.parent >= clusters.len) return error.TooComplex;
            g.setParent(node_id, scratch.cluster_nodes[cluster.parent]);
        }
    }
    for (source.nodes, 0..) |node, index| {
        const id = try g.addNode(.{
            .orig = @intCast(index),
            .width = node_sizes[index].width,
            .height = node_sizes[index].height,
        });
        scratch.real_node_ids[index] = id;
        if (node.parent != none) {
            if (node.parent >= clusters.len) return error.TooComplex;
            g.setParent(id, scratch.cluster_nodes[node.parent]);
        }
    }
    _ = source.cluster_close_order;
}

fn addOriginalEdges(g: *Graph, source: parser.Graph, edge_labels: []const LabelBox, options: Options, scratch: *Scratch) Error!void {
    for (source.edges, 0..) |edge, index| {
        const label = edge_labels[index];
        const has_label = label.width > 0 and label.height > 0;
        const minlen: i32 = if (has_label) options.label_minlen else options.edge_minlen;
        const from = scratch.real_node_ids[edge.from];
        const to = scratch.real_node_ids[edge.to];
        scratch.originals[index] = .{
            .from = from,
            .to = to,
            .label_width = label.width,
            .label_height = label.height,
        };
        if (from == to) continue; // Self-loops are inserted after ordering.
        const layout_edge = try g.addEdge(from, to, 1, minlen, @intCast(index));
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

fn inRank(node: anytype) bool {
    return node.active and node.child_head == none;
}

fn normalizeRanks(g: *Graph) void {
    var min: i32 = std.math.maxInt(i32);
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (inRank(g.nodes[index]) and node.rank < min) min = node.rank;
    }
    if (min == std.math.maxInt(i32)) return;
    for (g.nodes[0..g.node_count], 0..) |*node, index| {
        if (inRank(g.nodes[index])) node.rank -= min;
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
    scratch.dummy_chain_len = 0;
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
        if (first != none) {
            if (scratch.dummy_chain_len == scratch.dummy_chains.len) return error.TooComplex;
            scratch.dummy_chains[scratch.dummy_chain_len] = first;
            scratch.dummy_chain_len += 1;
        }
    }
}

fn treeDepths(g: *Graph) i32 {
    var max_depth: i32 = 0;
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active or node.parent != none) continue;
        dfsTreeDepth(g, @intCast(index), 1);
    }
    for (g.nodes[0..g.node_count]) |node| {
        if (node.active and node.nest_depth > max_depth) max_depth = node.nest_depth;
    }
    return max_depth;
}

fn dfsTreeDepth(g: *Graph, v: u32, depth: i32) void {
    var child = g.nodes[v].child_head;
    while (child != none) : (child = g.nodes[child].sibling_next) {
        dfsTreeDepth(g, child, depth + 1);
    }
    g.nodes[v].nest_depth = depth;
}

fn nestingGraphRun(g: *Graph, scratch: *Scratch) Error!void {
    _ = scratch;
    const max_depth = treeDepths(g);
    const height = max_depth - 1;
    const node_sep = 2 * height + 1;
    g.node_rank_factor = node_sep;
    var weight: f64 = 1;
    for (g.edges[0..g.edge_count]) |*edge| {
        if (!edge.active) continue;
        edge.minlen *= node_sep;
        weight += edge.weight;
    }
    const root = try g.addDummy(.root, 0, none);
    g.nesting_root = root;
    // Top-level nodes are the existing nodes with no parent (the new root came last).
    var index: u32 = 0;
    while (index < root) : (index += 1) {
        const node = g.nodes[index];
        if (node.active and node.parent == none) {
            try nestingDfs(g, root, node_sep, weight, height, index);
        }
    }
}

fn nestingDfs(g: *Graph, root: u32, node_sep: i32, weight: f64, height: i32, v: u32) Error!void {
    if (g.nodes[v].child_head == none) {
        if (v != root) {
            const e = try g.addEdge(root, v, 0, node_sep, none);
            g.edges[e].nesting_edge = false;
        }
        return;
    }
    const old_tail = g.nodes[v].child_tail;
    const top = try g.addNode(.{ .dummy = .border, .border_cluster = v });
    const bottom = try g.addNode(.{ .dummy = .border, .border_cluster = v });
    g.setParent(top, v);
    g.nodes[v].border_top = top;
    g.setParent(bottom, v);
    g.nodes[v].border_bottom = bottom;
    var child = g.nodes[v].child_head;
    while (child != none) {
        const next = g.nodes[child].sibling_next;
        try nestingDfs(g, root, node_sep, weight, height, child);
        const child_node = g.nodes[child];
        const child_top = if (child_node.border_top != none) child_node.border_top else child;
        const child_bottom = if (child_node.border_bottom != none) child_node.border_bottom else child;
        const this_weight = if (child_node.border_top != none) weight else 2 * weight;
        const minlen: i32 = if (child_top != child_bottom) 1 else height - g.nodes[v].nest_depth + 1;
        const e1 = try g.addEdge(top, child_top, this_weight, minlen, none);
        g.edges[e1].nesting_edge = true;
        const e2 = try g.addEdge(child_bottom, bottom, this_weight, minlen, none);
        g.edges[e2].nesting_edge = true;
        if (child == old_tail) break;
        child = next;
    }
    if (g.nodes[v].parent == none) {
        const e = try g.addEdge(root, top, 0, height + g.nodes[v].nest_depth, none);
        g.edges[e].nesting_edge = false;
    }
}

fn nestingGraphCleanup(g: *Graph, scratch: *Scratch) void {
    _ = scratch;
    if (g.nesting_root != none) g.removeNode(g.nesting_root);
    g.nesting_root = none;
    for (0..g.edge_count) |index| {
        if (g.edges[index].active and g.edges[index].nesting_edge) g.removeEdge(@intCast(index));
    }
}

fn lessByRankOnly(g: *Graph, a: u32, b: u32) bool {
    return g.nodes[a].rank < g.nodes[b].rank;
}

fn removeEmptyRanksCompound(g: *Graph, scratch: *Scratch) void {
    const factor = g.node_rank_factor;
    if (factor <= 1) return;
    var count: u32 = 0;
    var offset: i32 = std.math.maxInt(i32);
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!inRank(node)) continue;
        if (node.rank < offset) offset = node.rank;
        if (count == scratch.tree_order.len) break;
        scratch.tree_order[count] = @intCast(index);
        count += 1;
    }
    if (count == 0) return;
    std.mem.sort(u32, scratch.tree_order[0..count], g, lessByRankOnly);
    var delta: i32 = 0;
    var prev_rank: i32 = -1;
    for (scratch.tree_order[0..count]) |v| {
        const rel = g.nodes[v].rank - offset;
        if (rel != prev_rank) {
            var idx = prev_rank + 1;
            while (idx < rel) : (idx += 1) {
                if (@rem(idx, factor) != 0) delta -= 1;
            }
            prev_rank = rel;
        }
        g.nodes[v].rank += delta;
    }
}

fn assignRankMinMax(g: *Graph, scratch: *Scratch) void {
    _ = scratch;
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active or node.child_head == none) continue;
        if (node.border_top == none or node.border_bottom == none) continue;
        g.nodes[index].min_rank = g.nodes[node.border_top].rank;
        g.nodes[index].max_rank = g.nodes[node.border_bottom].rank;
        g.nodes[index].has_min_rank = true;
    }
}

fn postorderDfs(g: *Graph, v: u32, lim: *i32) void {
    const low = lim.*;
    var child = g.nodes[v].child_head;
    while (child != none) : (child = g.nodes[child].sibling_next) {
        postorderDfs(g, child, lim);
    }
    g.nodes[v].post_low = low;
    g.nodes[v].post_lim = lim.*;
    lim.* += 1;
}

fn parentDummyChains(g: *Graph, scratch: *Scratch) Error!void {
    var lim: i32 = 0;
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active or node.parent != none) continue;
        postorderDfs(g, @intCast(index), &lim);
    }
    for (scratch.dummy_chains[0..scratch.dummy_chain_len]) |chain_start| {
        const orig_index = g.nodes[chain_start].edge_obj;
        if (orig_index == none or orig_index >= scratch.original_count) continue;
        const original = scratch.originals[orig_index];
        const edge_v = if (original.reversed) original.to else original.from;
        const edge_w = if (original.reversed) original.from else original.to;
        if (g.nodes[chain_start].rank > g.nodes[edge_w].rank) continue;
        const path_data = try findChainPath(g, edge_v, edge_w, chain_start);
        const path = path_data.path;
        var path_idx: u32 = 0;
        var path_v: u32 = path[0];
        var ascending = true;
        var v = chain_start;
        var guard: u32 = 0;
        while (v != edge_w) {
            if (v == none or v >= g.node_count or guard > g.node_count) return error.TooComplex;
            guard += 1;
            const rank = g.nodes[v].rank;
            if (ascending) {
                while (path_v != path_data.lca and (path_v == none or g.nodes[path_v].max_rank < rank)) {
                    path_idx += 1;
                    if (path_idx >= path_data.len) {
                        path_v = path_data.lca;
                        break;
                    }
                    path_v = path[path_idx];
                }
                if (path_v == path_data.lca) ascending = false;
            }
            if (!ascending) {
                while (path_idx + 1 < path_data.len) {
                    const next = path[path_idx + 1];
                    if (!g.nodes[next].has_min_rank or g.nodes[next].min_rank > rank) break;
                    path_idx += 1;
                    path_v = next;
                }
                path_v = path[path_idx];
            }
            g.setParent(v, path_v);
            var next_v: u32 = none;
            var e = g.out_head[v];
            while (e != none) : (e = g.out_next[e]) {
                if (g.edges[e].active) {
                    next_v = g.edges[e].w;
                    break;
                }
            }
            v = next_v;
        }
    }
}

const ChainPath = struct { path: [80]u32 = undefined, len: u32 = 0, lca: u32 = none };

fn findChainPath(g: *Graph, edge_v: u32, edge_w: u32, fallback: u32) Error!ChainPath {
    _ = fallback;
    var result = ChainPath{};
    var v_path: [40]u32 = undefined;
    var w_path: [40]u32 = undefined;
    var v_len: u32 = 0;
    var w_len: u32 = 0;
    const low = @min(g.nodes[edge_v].post_low, g.nodes[edge_w].post_low);
    const lim = @max(g.nodes[edge_v].post_lim, g.nodes[edge_w].post_lim);
    var parent: u32 = edge_v;
    while (true) {
        parent = g.nodes[parent].parent;
        if (v_len == v_path.len) return error.TooComplex;
        v_path[v_len] = parent;
        v_len += 1;
        if (parent == none) break;
        if (!(g.nodes[parent].post_low > low or lim > g.nodes[parent].post_lim)) break;
    }
    const lca = parent;
    parent = edge_w;
    while (true) {
        parent = g.nodes[parent].parent;
        if (parent == lca) break;
        if (w_len == w_path.len or parent == none) break;
        w_path[w_len] = parent;
        w_len += 1;
    }
    var len: u32 = 0;
    for (v_path[0..v_len]) |p| {
        if (len == result.path.len) return error.TooComplex;
        result.path[len] = p;
        len += 1;
    }
    var i = w_len;
    while (i > 0) {
        i -= 1;
        if (len == result.path.len) return error.TooComplex;
        result.path[len] = w_path[i];
        len += 1;
    }
    result.len = len;
    result.lca = lca;
    return result;
}

fn borderAt(g: *const Graph, cluster: u32, rank: i32, left: bool) u32 {
    var cur = if (left) g.nodes[cluster].border_left_head else g.nodes[cluster].border_right_head;
    var step: i32 = 0;
    const target = rank - g.nodes[cluster].min_rank;
    while (cur != none and step < target) : (step += 1) {
        cur = g.nodes[cur].border_next;
    }
    return cur;
}

fn addBorderSegments(g: *Graph, scratch: *Scratch) Error!void {
    _ = scratch;
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active or node.parent != none) continue;
        try addBorderSegmentsDfs(g, @intCast(index));
    }
}

fn addBorderSegmentsDfs(g: *Graph, v: u32) Error!void {
    var child = g.nodes[v].child_head;
    while (child != none) : (child = g.nodes[child].sibling_next) {
        try addBorderSegmentsDfs(g, child);
    }
    if (!g.nodes[v].has_min_rank) return;
    const min_rank = g.nodes[v].min_rank;
    const max_rank = g.nodes[v].max_rank;
    var rank = min_rank;
    while (rank <= max_rank) : (rank += 1) {
        const prev_left = g.nodes[v].border_left_tail;
        const left = try g.addNode(.{
            .dummy = .border,
            .rank = rank,
            .border_cluster = v,
            .border_rank = rank,
            .border_side = .left,
        });
        g.setParent(left, v);
        appendBorder(g, v, left, true);
        if (prev_left != none) _ = try g.addEdge(prev_left, left, 1, 1, none);
        const prev_right = g.nodes[v].border_right_tail;
        const right = try g.addNode(.{
            .dummy = .border,
            .rank = rank,
            .border_cluster = v,
            .border_rank = rank,
            .border_side = .right,
        });
        g.setParent(right, v);
        appendBorder(g, v, right, false);
        if (prev_right != none) _ = try g.addEdge(prev_right, right, 1, 1, none);
    }
}

fn appendBorder(g: *Graph, cluster: u32, node: u32, left: bool) void {
    const tail_ptr = if (left) &g.nodes[cluster].border_left_tail else &g.nodes[cluster].border_right_tail;
    if (tail_ptr.* == none) {
        if (left) {
            g.nodes[cluster].border_left_head = node;
        } else {
            g.nodes[cluster].border_right_head = node;
        }
        tail_ptr.* = node;
    } else {
        g.nodes[tail_ptr.*].border_next = node;
        tail_ptr.* = node;
    }
    g.nodes[node].border_next = none;
}

fn removeBorderNodes(g: *Graph, scratch: *Scratch) void {
    _ = scratch;
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!node.active or node.child_head == none) continue;
        const t = node.border_top;
        const b = node.border_bottom;
        const l = node.border_left_tail;
        const r = node.border_right_tail;
        if (t == none or b == none or l == none or r == none) continue;
        const width = @abs(g.nodes[r].x - g.nodes[l].x);
        const height = @abs(g.nodes[b].y - g.nodes[t].y);
        g.nodes[index].width = width;
        g.nodes[index].height = height;
        g.nodes[index].x = g.nodes[l].x + width / 2;
        g.nodes[index].y = g.nodes[t].y + height / 2;
    }
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (node.active and node.dummy == .border) g.removeNode(@intCast(index));
    }
}

fn buildLayers(g: *Graph, scratch: *Scratch) i32 {
    const max_rank = g.maxRank();
    @memset(scratch.layer_len[0..@intCast(max_rank + 1)], 0);
    for (g.nodes[0..g.node_count], 0..) |_, index| {
        if (!inRank(g.nodes[index])) continue;
        const node = g.nodes[index];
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
        if (!inRank(g.nodes[index])) continue;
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
        if (!inRank(node)) continue;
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

fn clearCg(g: *Graph, scratch: *Scratch) void {
    @memset(scratch.conflict[0 .. (@as(usize, g.node_count) * g.node_count + 63) / 64], 0);
    scratch.cg_edge_len = 0;
}

fn cgAdd(g: *Graph, scratch: *Scratch, a: u32, b: u32) void {
    if (a == b or a >= g.node_count or b >= g.node_count) return;
    const index = @as(usize, a) * g.node_count + b;
    const mask = @as(u64, 1) << @intCast(index % 64);
    if ((scratch.conflict[index / 64] & mask) != 0) return;
    scratch.conflict[index / 64] |= mask;
    if (scratch.cg_edge_len == scratch.cg_edges.len) return;
    scratch.cg_edges[scratch.cg_edge_len] = .{ .v = a, .w = b };
    scratch.cg_edge_len += 1;
}

/// One rank's layer graph for compound ordering (dagre's buildLayerGraph).
fn layerGraphBuild(g: *Graph, scratch: *Scratch, rank: i32, out_edges: bool) Error!void {
    const n = g.node_count;
    const root_id: u32 = @intCast(n);
    scratch.lg_root = root_id;
    @memset(scratch.lg_child_head[0 .. n + 1], none);
    @memset(scratch.lg_child_tail[0 .. n + 1], none);
    @memset(scratch.lg_sibling_next[0 .. n + 1], none);
    @memset(scratch.lg_parent[0 .. n + 1], none);
    @memset(scratch.lg_in_head[0..n], none);
    @memset(scratch.lg_in_tail[0..n], none);
    @memset(scratch.lg_present[0..n], false);
    scratch.lg_edge_count = 0;
    for (0..n) |idx| {
        const v: u32 = @intCast(idx);
        const node = g.nodes[v];
        if (!node.active) continue;
        if (node.child_head != none) {
            if (node.has_min_rank and node.min_rank <= rank and rank <= node.max_rank) scratch.lg_present[v] = true;
        } else if (node.rank == rank) {
            scratch.lg_present[v] = true;
        }
    }
    for (0..n) |idx| {
        const v: u32 = @intCast(idx);
        if (!scratch.lg_present[v]) continue;
        const node = g.nodes[v];
        var parent = node.parent;
        if (parent == none or !scratch.lg_present[parent]) parent = root_id;
        scratch.lg_parent[v] = parent;
        scratch.lg_sibling_next[v] = none;
        if (scratch.lg_child_head[parent] == none) {
            scratch.lg_child_head[parent] = v;
            scratch.lg_child_tail[parent] = v;
        } else {
            scratch.lg_sibling_next[scratch.lg_child_tail[parent]] = v;
            scratch.lg_child_tail[parent] = v;
        }
        if (node.child_head != none) {
            scratch.lg_border_left[v] = borderAt(g, v, rank, true);
            scratch.lg_border_right[v] = borderAt(g, v, rank, false);
        } else {
            scratch.lg_border_left[v] = none;
            scratch.lg_border_right[v] = none;
        }
    }
    for (0..n) |idx| {
        const v: u32 = @intCast(idx);
        if (!scratch.lg_present[v]) continue;
        var e = if (out_edges) g.out_head[v] else g.in_head[v];
        while (e != none) : (e = if (out_edges) g.out_next[e] else g.in_next[e]) {
            if (!g.edges[e].active) continue;
            const other = if (out_edges) g.edges[e].w else g.edges[e].v;
            var found: u32 = none;
            var scan = scratch.lg_in_head[v];
            while (scan != none) : (scan = scratch.lg_edge_next[scan]) {
                if (scratch.lg_edge_from[scan] == other) {
                    found = scan;
                    break;
                }
            }
            if (found != none) {
                scratch.lg_edge_weight[found] += g.edges[e].weight;
            } else {
                if (scratch.lg_edge_count == scratch.lg_edge_from.len) return error.TooComplex;
                const le = scratch.lg_edge_count;
                scratch.lg_edge_count += 1;
                scratch.lg_edge_from[le] = other;
                scratch.lg_edge_to[le] = v;
                scratch.lg_edge_weight[le] = g.edges[e].weight;
                scratch.lg_edge_next[le] = none;
                if (scratch.lg_in_tail[v] == none) {
                    scratch.lg_in_head[v] = le;
                } else {
                    scratch.lg_edge_next[scratch.lg_in_tail[v]] = le;
                }
                scratch.lg_in_tail[v] = le;
            }
        }
    }
}

fn mergeSortEntries(entries: []SortEntry, target_idx: u32, source_idx: u32) void {
    const source = entries[source_idx];
    if (source.merged) return;
    var target = &entries[target_idx];
    var sum: f64 = 0;
    var weight: f64 = 0;
    if (target.weight != 0) {
        sum += target.bary * target.weight;
        weight += target.weight;
    }
    if (source.weight != 0) {
        sum += source.bary * source.weight;
        weight += source.weight;
    }
    if (source.vs_head != none) {
        if (target.vs_head == none) {
            target.vs_head = source.vs_head;
            target.vs_tail = source.vs_tail;
        } else {
            entries[source.vs_tail].elem_next = target.vs_head;
            target.vs_head = source.vs_head;
        }
    }
    target.bary = if (weight != 0) sum / weight else std.math.nan(f64);
    target.weight = weight;
    target.has_bary = true;
    if (source.i < target.i) target.i = source.i;
    entries[source_idx].merged = true;
}

fn resolveSortEntries(scratch: *Scratch, base: u32, k: u32) Error!u32 {
    const entries = scratch.sort_entries;
    scratch.rc_link_len = 0;
    for (0..k) |t| {
        const idx = base + @as(u32, @intCast(t));
        const node = entries[idx].node;
        entries[idx].indegree = 0;
        entries[idx].merged = false;
        entries[idx].vs_head = idx;
        entries[idx].vs_tail = idx;
        entries[idx].elem_next = none;
        scratch.rc_map[node] = idx;
        scratch.rc_in_head[node] = none;
        scratch.rc_in_tail[node] = none;
        scratch.rc_out_head[node] = none;
        scratch.rc_out_tail[node] = none;
    }
    for (scratch.cg_edges[0..scratch.cg_edge_len]) |cg| {
        const u = scratch.rc_map[cg.v];
        const j = scratch.rc_map[cg.w];
        if (u == none or j == none) continue;
        if (u < base or u >= base + k or j < base or j >= base + k) continue;
        if (scratch.rc_link_len == scratch.rc_links.len) return error.TooComplex;
        const li = scratch.rc_link_len;
        scratch.rc_link_len += 1;
        scratch.rc_links[li] = .{ .entry = j, .next = none };
        if (scratch.rc_out_tail[cg.v] == none) {
            scratch.rc_out_head[cg.v] = li;
        } else {
            scratch.rc_links[scratch.rc_out_tail[cg.v]].next = li;
        }
        scratch.rc_out_tail[cg.v] = li;
        entries[j].indegree += 1;
    }
    var stack_len: u32 = 0;
    for (0..k) |t| {
        const idx = base + @as(u32, @intCast(t));
        if (entries[idx].indegree == 0) {
            scratch.rc_stack[stack_len] = idx;
            stack_len += 1;
        }
    }
    var result_len: u32 = 0;
    while (stack_len > 0) {
        stack_len -= 1;
        const idx = scratch.rc_stack[stack_len];
        if (result_len == scratch.rc_entries.len) return error.TooComplex;
        scratch.rc_entries[result_len] = idx;
        result_len += 1;
        const v_node = entries[idx].node;
        var rev_len: u32 = 0;
        var link = scratch.rc_in_head[v_node];
        while (link != none) : (link = scratch.rc_links[link].next) {
            if (rev_len == scratch.rc_reverse.len) return error.TooComplex;
            scratch.rc_reverse[rev_len] = scratch.rc_links[link].entry;
            rev_len += 1;
        }
        while (rev_len > 0) {
            rev_len -= 1;
            const u_idx = scratch.rc_reverse[rev_len];
            if (entries[u_idx].merged) continue;
            const u = entries[u_idx];
            const v_entry = entries[idx];
            if (!u.has_bary or !v_entry.has_bary or u.bary >= v_entry.bary) {
                mergeSortEntries(entries, idx, u_idx);
            }
        }
        link = scratch.rc_out_head[v_node];
        while (link != none) {
            const next_link = scratch.rc_links[link].next;
            const w_idx = scratch.rc_links[link].entry;
            const w_node = entries[w_idx].node;
            if (scratch.rc_link_len == scratch.rc_links.len) return error.TooComplex;
            const li = scratch.rc_link_len;
            scratch.rc_link_len += 1;
            scratch.rc_links[li] = .{ .entry = idx, .next = none };
            if (scratch.rc_in_tail[w_node] == none) {
                scratch.rc_in_head[w_node] = li;
            } else {
                scratch.rc_links[scratch.rc_in_tail[w_node]].next = li;
            }
            scratch.rc_in_tail[w_node] = li;
            entries[w_idx].indegree -= 1;
            if (entries[w_idx].indegree == 0) {
                if (stack_len == scratch.rc_stack.len) return error.TooComplex;
                scratch.rc_stack[stack_len] = w_idx;
                stack_len += 1;
            }
            link = next_link;
        }
    }
    for (0..k) |t| {
        const idx = base + @as(u32, @intCast(t));
        scratch.rc_map[entries[idx].node] = none;
    }
    var out_len: u32 = 0;
    for (scratch.rc_entries[0..result_len]) |idx| {
        if (!entries[idx].merged) {
            scratch.rc_reverse[out_len] = idx;
            out_len += 1;
        }
    }
    return out_len;
}

const SortCtx = struct { entries: []SortEntry, bias_right: bool };

fn sortableEntryLess(ctx: SortCtx, a: u32, b: u32) bool {
    const ea = ctx.entries[a];
    const eb = ctx.entries[b];
    if (ea.bary < eb.bary) return true;
    if (ea.bary > eb.bary) return false;
    return if (!ctx.bias_right) ea.i < eb.i else ea.i > eb.i;
}

fn unsortableEntryLess(ctx: SortCtx, a: u32, b: u32) bool {
    return ctx.entries[a].i > ctx.entries[b].i;
}

fn appendExpandedEntry(g: *Graph, scratch: *Scratch, eidx: u32) Error!void {
    const entries = scratch.sort_entries;
    var elem = entries[eidx].vs_head;
    var guard: u32 = 0;
    while (elem != none) {
        guard += 1;
        if (guard > scratch.sort_entries.len) return error.TooComplex;
        const node = entries[elem].node;
        if (node < g.node_count and scratch.sort_result_valid[node]) {
            const child = scratch.sort_results[node];
            if (scratch.sort_vs_len + child.vs_len > scratch.sort_vs.len) return error.TooComplex;
            const dst = scratch.sort_vs[scratch.sort_vs_len..][0..child.vs_len];
            const src = scratch.sort_vs[child.vs_start..][0..child.vs_len];
            @memcpy(dst, src);
            scratch.sort_vs_len += child.vs_len;
        } else {
            if (scratch.sort_vs_len == scratch.sort_vs.len) return error.TooComplex;
            scratch.sort_vs[scratch.sort_vs_len] = node;
            scratch.sort_vs_len += 1;
        }
        elem = entries[elem].elem_next;
    }
}

fn sortSubgraph(
    g: *Graph,
    scratch: *Scratch,
    v: u32,
    bias_right: bool,
    border_left: u32,
    border_right: u32,
) Error!SortResult {
    const entries = scratch.sort_entries;
    const n = g.node_count;
    const base = scratch.sort_entry_len;
    var k: u32 = 0;
    var child = scratch.lg_child_head[v];
    while (child != none) : (child = scratch.lg_sibling_next[child]) {
        if (border_left != none and (child == border_left or child == border_right)) continue;
        if (base + k >= entries.len) return error.TooComplex;
        const idx = base + k;
        entries[idx] = .{ .node = child, .i = @intCast(k), .vs_head = idx, .vs_tail = idx };
        k += 1;
    }
    scratch.sort_entry_len = base + k;
    for (0..k) |t| {
        const idx = base + @as(u32, @intCast(t));
        const node_id = entries[idx].node;
        var sum: f64 = 0;
        var weight: f64 = 0;
        var has_edge = false;
        var le = scratch.lg_in_head[node_id];
        while (le != none) : (le = scratch.lg_edge_next[le]) {
            has_edge = true;
            const pred = scratch.lg_edge_from[le];
            const w = scratch.lg_edge_weight[le];
            sum += w * @as(f64, @floatFromInt(g.nodes[pred].order));
            weight += w;
        }
        if (has_edge and weight != 0) {
            entries[idx].has_bary = true;
            entries[idx].bary = sum / weight;
            entries[idx].weight = weight;
        }
    }
    for (0..k) |t| {
        const idx = base + @as(u32, @intCast(t));
        const node_id = entries[idx].node;
        if (scratch.lg_child_head[node_id] == none) continue;
        const mark = scratch.sort_entry_len;
        const child_result = try sortSubgraph(
            g,
            scratch,
            node_id,
            bias_right,
            scratch.lg_border_left[node_id],
            scratch.lg_border_right[node_id],
        );
        scratch.sort_entry_len = mark;
        if (child_result.has_bary) {
            const entry = &entries[idx];
            if (entry.has_bary) {
                const total = entry.weight + child_result.weight;
                entry.bary = if (total != 0)
                    (entry.bary * entry.weight + child_result.bary * child_result.weight) / total
                else
                    std.math.nan(f64);
                entry.weight = total;
            } else {
                entry.bary = child_result.bary;
                entry.weight = child_result.weight;
                entry.has_bary = true;
            }
        }
    }
    const out_len = try resolveSortEntries(scratch, base, k);
    const entries_list = scratch.rc_reverse[0..out_len];
    for (entries_list) |eidx| {
        var len: u32 = 0;
        var elem = entries[eidx].vs_head;
        var guard: u32 = 0;
        while (elem != none) {
            guard += 1;
            if (guard > entries.len) return error.TooComplex;
            const node = entries[elem].node;
            if (node < n and scratch.sort_result_valid[node]) {
                len += scratch.sort_results[node].vs_len;
            } else {
                len += 1;
            }
            elem = entries[elem].elem_next;
        }
        entries[eidx].expanded_len = len;
    }
    var sortable_len: u32 = 0;
    var unsortable_len: u32 = 0;
    for (entries_list) |eidx| {
        if (entries[eidx].has_bary) {
            if (sortable_len == scratch.rc_stack.len) return error.TooComplex;
            scratch.rc_stack[sortable_len] = eidx;
            sortable_len += 1;
        } else {
            if (unsortable_len == scratch.rc_entries.len) return error.TooComplex;
            scratch.rc_entries[unsortable_len] = eidx;
            unsortable_len += 1;
        }
    }
    const ctx = SortCtx{ .entries = entries, .bias_right = bias_right };
    std.mem.sort(u32, scratch.rc_stack[0..sortable_len], ctx, sortableEntryLess);
    std.mem.sort(u32, scratch.rc_entries[0..unsortable_len], ctx, unsortableEntryLess);

    const result_start = scratch.sort_vs_len;
    var sum: f64 = 0;
    var weight: f64 = 0;
    for (scratch.rc_stack[0..sortable_len]) |eidx| {
        sum += entries[eidx].bary * entries[eidx].weight;
        weight += entries[eidx].weight;
    }
    var unsortable_ptr = unsortable_len;
    var vs_index: i64 = 0;
    while (unsortable_ptr > 0 and entries[scratch.rc_entries[unsortable_ptr - 1]].i <= vs_index) {
        unsortable_ptr -= 1;
        try appendExpandedEntry(g, scratch, scratch.rc_entries[unsortable_ptr]);
        vs_index += 1;
    }
    for (scratch.rc_stack[0..sortable_len]) |eidx| {
        vs_index += @intCast(entries[eidx].expanded_len);
        try appendExpandedEntry(g, scratch, eidx);
        while (unsortable_ptr > 0 and entries[scratch.rc_entries[unsortable_ptr - 1]].i <= vs_index) {
            unsortable_ptr -= 1;
            try appendExpandedEntry(g, scratch, scratch.rc_entries[unsortable_ptr]);
            vs_index += 1;
        }
    }
    var result = SortResult{
        .vs_start = result_start,
        .vs_len = scratch.sort_vs_len - result_start,
    };
    if (weight != 0) {
        result.has_bary = true;
        result.bary = sum / weight;
        result.weight = weight;
    }
    if (border_left != none) {
        const old_start = result.vs_start;
        const old_len = result.vs_len;
        const new_start = scratch.sort_vs_len;
        if (new_start + 2 + old_len > scratch.sort_vs.len) return error.TooComplex;
        scratch.sort_vs[new_start] = border_left;
        @memcpy(scratch.sort_vs[new_start + 1 ..][0..old_len], scratch.sort_vs[old_start..][0..old_len]);
        scratch.sort_vs[new_start + 1 + old_len] = border_right;
        scratch.sort_vs_len = new_start + 2 + old_len;
        result.vs_start = new_start;
        result.vs_len = old_len + 2;
        const bl_in = scratch.lg_in_head[border_left];
        const br_in = if (border_right != none) scratch.lg_in_head[border_right] else none;
        if (bl_in != none and br_in != none) {
            const bl_pred = g.nodes[scratch.lg_edge_from[bl_in]].order;
            const br_pred = g.nodes[scratch.lg_edge_from[br_in]].order;
            if (!result.has_bary) {
                result.has_bary = true;
                result.bary = 0;
                result.weight = 0;
            }
            result.bary = (result.bary * result.weight + @as(f64, @floatFromInt(bl_pred)) + @as(f64, @floatFromInt(br_pred))) / (result.weight + 2);
            result.weight += 2;
        }
    }
    if (v < n) {
        scratch.sort_results[v] = result;
        scratch.sort_result_valid[v] = true;
    }
    return result;
}

fn addSubgraphConstraints(g: *Graph, scratch: *Scratch, vs: []const u32) void {
    @memset(scratch.prev_group[0 .. g.node_count + 1], none);
    var root_prev: u32 = none;
    for (vs) |v| {
        var child = scratch.lg_parent[v];
        var guard: u32 = 0;
        while (child != none and guard <= g.node_count + 1) : (guard += 1) {
            const parent = if (child <= g.node_count) scratch.lg_parent[child] else none;
            var prev_child: u32 = none;
            if (parent != none) {
                prev_child = scratch.prev_group[parent];
                scratch.prev_group[parent] = child;
            } else {
                prev_child = root_prev;
                root_prev = child;
            }
            if (prev_child != none and prev_child != child) {
                cgAdd(g, scratch, prev_child, child);
                break;
            }
            child = parent;
        }
    }
}

fn sweepRankCompound(g: *Graph, scratch: *Scratch, rank: i32, out_edges: bool, bias_right: bool) Error!void {
    try layerGraphBuild(g, scratch, rank, out_edges);
    scratch.sort_entry_len = 0;
    scratch.sort_vs_len = 0;
    @memset(scratch.sort_result_valid[0..g.node_count], false);
    const root = scratch.lg_root;
    const bl = if (root < g.node_count) scratch.lg_border_left[root] else none;
    const br = if (root < g.node_count) scratch.lg_border_right[root] else none;
    const sorted = try sortSubgraph(g, scratch, root, bias_right, bl, br);
    const vs = scratch.sort_vs[sorted.vs_start..][0..sorted.vs_len];
    for (vs, 0..) |v, i| {
        if (v >= g.node_count) return error.TooComplex;
        g.nodes[v].order = @intCast(i);
    }
    addSubgraphConstraints(g, scratch, vs);
}

fn orderCompound(g: *Graph, scratch: *Scratch) Error!void {
    initOrder(g, scratch);
    const max_rank = g.maxRank();
    var best_cross: f64 = std.math.inf(f64);
    var last_best: u32 = 0;
    var iteration: u32 = 0;
    while (last_best < 4 and iteration < 64) : (iteration += 1) {
        const bias_right = iteration % 4 >= 2;
        clearCg(g, scratch);
        const out_edges = iteration % 2 == 0;
        if (out_edges) {
            var rank: i32 = max_rank - 1;
            while (rank >= 0) : (rank -= 1) try sweepRankCompound(g, scratch, rank, true, bias_right);
        } else {
            var rank: i32 = 1;
            while (rank <= max_rank) : (rank += 1) try sweepRankCompound(g, scratch, rank, false, bias_right);
        }
        _ = buildLayers(g, scratch);
        const cross = crossCount(g, scratch);
        if (cross < best_cross) {
            best_cross = cross;
            last_best = 0;
            for (g.nodes[0..g.node_count], 0..) |node, index| {
                if (inRank(node)) scratch.order_best[index] = node.order;
            }
        } else {
            last_best += 1;
        }
    }
    for (g.nodes[0..g.node_count], 0..) |*node, index| {
        if (inRank(node.*)) node.order = scratch.order_best[index];
    }
    _ = buildLayers(g, scratch);
}

fn order(g: *Graph, scratch: *Scratch) !void {
    if (g.compound) return orderCompound(g, scratch);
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

fn findType2Scan(
    g: *Graph,
    scratch: *Scratch,
    south_from: u32,
    south_pos: usize,
    south_end: usize,
    prev_north_border: i32,
    next_north_border: i32,
) void {
    var pos = south_pos;
    while (pos < south_end) : (pos += 1) {
        const v = scratch.layer_data[south_from + @as(u32, @intCast(pos))];
        if (g.nodes[v].dummy == .none) continue;
        var e = g.in_head[v];
        while (e != none) : (e = g.in_next[e]) {
            if (!g.edges[e].active) continue;
            const u = g.edges[e].v;
            if (g.nodes[u].dummy == .none) continue;
            const u_order = g.nodes[u].order;
            if (u_order < prev_north_border or u_order > next_north_border) addConflict(g, scratch, u, v);
        }
    }
}

fn findType2Conflicts(g: *Graph, scratch: *Scratch) void {
    const max_rank = g.maxRank();
    var rank: i32 = 1;
    while (rank <= max_rank) : (rank += 1) {
        const north_from = scratch.layer_start[@intCast(rank - 1)];
        const north_to = scratch.layer_start[@intCast(rank)];
        const south_from = scratch.layer_start[@intCast(rank)];
        const south_to = scratch.layer_start[@intCast(rank + 1)];
        const south_len: usize = south_to - south_from;
        const north_len: i32 = @intCast(north_to - north_from);
        var prev_north_pos: i32 = -1;
        var next_north_pos: i32 = 0;
        var has_next = false;
        var south_pos: usize = 0;
        var look: usize = 0;
        while (look < south_len) : (look += 1) {
            const v = scratch.layer_data[south_from + @as(u32, @intCast(look))];
            if (g.nodes[v].dummy == .border) {
                var pred: u32 = none;
                var e = g.in_head[v];
                while (e != none) : (e = g.in_next[e]) {
                    if (g.edges[e].active) {
                        pred = g.edges[e].v;
                        break;
                    }
                }
                if (pred != none) {
                    next_north_pos = g.nodes[pred].order;
                    has_next = true;
                    findType2Scan(g, scratch, south_from, south_pos, look, prev_north_pos, next_north_pos);
                    south_pos = look;
                    prev_north_pos = next_north_pos;
                }
            }
            if (has_next) {
                findType2Scan(g, scratch, south_from, south_pos, south_len, next_north_pos, north_len);
            }
        }
    }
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
    if (g.compound) findType2Conflicts(g, scratch);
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
        if (!inRank(node.*)) continue;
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
        if (!inRank(node)) continue;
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
        if (inRank(node)) scratch.xs[index] = 0;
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
        if (min != std.math.inf(f64)) {
            var skip_border = false;
            if (g.compound) {
                const node = g.nodes[v_root];
                if (node.dummy == .border) {
                    const border_type: BorderSide = if (alignment.horiz_left) .right else .left;
                    if (node.border_side == border_type) skip_border = true;
                }
            }
            if (!skip_border) scratch.xs[v_root] = @max(scratch.xs[v_root], min);
        }
    }
    const xs_out = scratch.xss[alignment_index * n ..][0..n];
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!inRank(node)) continue;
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
        if (!inRank(node)) continue;
        min = @min(min, xs[index] - node.width / 2);
    }
    return min;
}

fn alignmentMax(g: *const Graph, scratch: *const Scratch, alignment_index: usize) f64 {
    const n: usize = g.node_count;
    const xs = scratch.xss[alignment_index * n ..][0..n];
    var max: f64 = -std.math.inf(f64);
    for (g.nodes[0..g.node_count], 0..) |node, index| {
        if (!inRank(node)) continue;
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
        if (!node.active) continue;
        if (node.orig != none) {
            scratch.node_placements[node.orig] = .{ .x = node.x, .y = node.y, .width = node.width, .height = node.height };
        }
        if (node.orig_cluster != none) {
            scratch.cluster_placements[node.orig_cluster] = .{ .x = node.x, .y = node.y, .width = node.width, .height = node.height };
        }
    }
    return .{
        .width = max_x - min_x + 2 * options.margin,
        .height = max_y - min_y + 2 * options.margin,
        .nodes = scratch.node_placements[0..scratch.real_node_count],
        .edges = scratch.edge_placements[0..scratch.original_count],
        .clusters = scratch.cluster_placements[0..scratch.cluster_count],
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

test "dagre: compound subgraph geometry" {
    const testing = std.testing;
    var node_buf: [32]parser.Node = undefined;
    var edge_buf: [32]parser.Edge = undefined;
    var text_buf: [4096]u8 = undefined;
    var class_defs: [8]parser.ClassDef = undefined;
    var node_styles: [8]parser.NodeStyle = undefined;
    var link_styles: [8]parser.LinkStyle = undefined;
    var cluster_buf: [8]parser.Cluster = undefined;
    var cluster_close_order: [8]u32 = undefined;
    var cluster_styles: [8]parser.ClusterStyle = undefined;
    const source =
        "flowchart TB\n" ++
        "  subgraph one\n    A --> B\n  end\n" ++
        "  subgraph two\n    C --> D\n  end\n" ++
        "  one --> two\n  A --> D\n";
    const graph = try parser.parse(source, .{
        .nodes = &node_buf,
        .edges = &edge_buf,
        .text = &text_buf,
        .class_defs = &class_defs,
        .node_styles = &node_styles,
        .link_styles = &link_styles,
        .clusters = &cluster_buf,
        .cluster_close_order = &cluster_close_order,
        .cluster_styles = &cluster_styles,
    });
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const sizes = [_]LabelBox{
        .{ .width = 180, .height = 54 },
        .{ .width = 180, .height = 54 },
        .{ .width = 180, .height = 54 },
        .{ .width = 180, .height = 54 },
    };
    const labels = [_]LabelBox{ .{}, .{}, .{}, .{} };
    const result = try layout(graph, &sizes, &labels, .{}, &scratch);
    try testing.expectApproxEqAbs(@as(f64, 566), result.width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 378), result.height, 0.01);
    try testing.expectEqual(@as(usize, 2), result.clusters.len);
    try testing.expectApproxEqAbs(@as(f64, 413), result.nodes[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 60), result.nodes[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 413), result.nodes[1].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 189), result.nodes[1].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 133), result.nodes[2].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 189), result.nodes[2].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 143), result.nodes[3].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 318), result.nodes[3].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 423), result.clusters[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 124.5), result.clusters[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 270), result.clusters[0].width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 233), result.clusters[0].height, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 138), result.clusters[1].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 253.5), result.clusters[1].y, 0.01);
}

test "dagre: compound nested subgraph geometry" {
    const testing = std.testing;
    var node_buf: [32]parser.Node = undefined;
    var edge_buf: [32]parser.Edge = undefined;
    var text_buf: [4096]u8 = undefined;
    var class_defs: [8]parser.ClassDef = undefined;
    var node_styles: [8]parser.NodeStyle = undefined;
    var link_styles: [8]parser.LinkStyle = undefined;
    var cluster_buf: [8]parser.Cluster = undefined;
    var cluster_close_order: [8]u32 = undefined;
    var cluster_styles: [8]parser.ClusterStyle = undefined;
    const source =
        "flowchart TB\n" ++
        "  subgraph outer\n" ++
        "    A[Alpha] --> B[Beta]\n" ++
        "    subgraph inner\n      C[Gamma] --> D[Delta]\n    end\n" ++
        "    B --> C\n" ++
        "  end\n" ++
        "  E[Epsilon] --> outer\n" ++
        "  E --> A\n" ++
        "  style outer fill:#ffe0e0,stroke:#c00000,stroke-width:2px\n" ++
        "  style inner fill:#e0f0ff,stroke:#0050c0\n";
    const graph = try parser.parse(source, .{
        .nodes = &node_buf,
        .edges = &edge_buf,
        .text = &text_buf,
        .class_defs = &class_defs,
        .node_styles = &node_styles,
        .link_styles = &link_styles,
        .clusters = &cluster_buf,
        .cluster_close_order = &cluster_close_order,
        .cluster_styles = &cluster_styles,
    });
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const sizes = [_]LabelBox{
        .{ .width = 180, .height = 54 },
        .{ .width = 180, .height = 54 },
        .{ .width = 180, .height = 54 },
        .{ .width = 180, .height = 54 },
        .{ .width = 180, .height = 54 },
    };
    const labels = [_]LabelBox{ .{}, .{}, .{}, .{}, .{} };
    const result = try layout(graph, &sizes, &labels, .{}, &scratch);
    try testing.expectApproxEqAbs(@as(f64, 368.5), result.width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 586), result.height, 0.01);
    try testing.expectEqual(@as(usize, 2), result.clusters.len);
    try testing.expectApproxEqAbs(@as(f64, 143), result.nodes[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 164), result.nodes[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 143), result.nodes[1].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 268), result.nodes[1].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 205.5), result.nodes[2].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 397), result.nodes[2].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 205.5), result.nodes[3].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 501), result.nodes[3].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 205.5), result.nodes[4].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 35), result.nodes[4].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 184.25), result.clusters[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 345), result.clusters[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 352.5), result.clusters[0].width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 466), result.clusters[0].height, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 200.5), result.clusters[1].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 449), result.clusters[1].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 280), result.clusters[1].width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 208), result.clusters[1].height, 0.01);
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
