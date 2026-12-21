//! Mermaid diagrams (DESIGN §13): the flowchart parser, dagre's layered layout, and the scene
//! geometry the document lays out. Data plane: pure functions over caller-owned buffers and the
//! diagram's source bytes; nothing here allocates or reads colours.
//!
//! Coordinates are CSS px, exactly as Mermaid computes them (`flowchart: 16 px labels, 40 px
//! node/rank spacing, 8 px diagram padding`). Layout scales them to physical px and resolves the
//! theme's paints, so a theme switch only redraws.
const std = @import("std");
const limits = @import("limits");

pub const parser = @import("parser.zig");
pub const layered = @import("layered.zig");
pub const scene = @import("scene.zig");
pub const sequence = @import("sequence.zig");
pub const pie = @import("pie.zig");
pub const primitive = @import("primitive.zig");
pub const class = @import("class.zig");
pub const state = @import("state.zig");
pub const er = @import("er.zig");
pub const gantt = @import("gantt.zig");

pub const Graph = parser.Graph;
pub const Node = parser.Node;
pub const Edge = parser.Edge;
pub const Shape = parser.Shape;
pub const Arrow = parser.Arrow;
pub const LineKind = parser.LineKind;
pub const RankDir = parser.RankDir;
pub const Style = parser.Style;
pub const Rgba8 = parser.Rgba8;

pub const Point = struct { x: f64, y: f64 };
pub const Size = struct { width: f64, height: f64 };
pub const LabelBox = @import("label.zig").LabelBox;

/// Every scratch array a document needs for diagram layout, carved once by `Document.init`.
pub const Workspace = struct {
    parser: parser.Scratch,
    layered: layered.Scratch,
    scene: scene.Scratch,
    sequence: sequence.Scratch,
    pie: pie.Scratch,
    primitive: primitive.Scratch,
    class: class.Scratch,
    state: state.Scratch,
    er: er.Scratch,
    gantt: gantt.Scratch,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Workspace {
        return .{
            .parser = .{
                .nodes = try allocator.alloc(parser.Node, limits.diagram_nodes_max),
                .edges = try allocator.alloc(parser.Edge, limits.diagram_edges_max),
                .text = try allocator.alloc(u8, limits.diagram_text_bytes_max),
                .class_defs = try allocator.alloc(parser.ClassDef, limits.diagram_classes_max),
                .node_styles = try allocator.alloc(parser.NodeStyle, limits.diagram_styles_max),
                .cluster_styles = try allocator.alloc(parser.ClusterStyle, limits.diagram_styles_max),
                .link_styles = try allocator.alloc(parser.LinkStyle, limits.diagram_styles_max),
                .clusters = try allocator.alloc(parser.Cluster, limits.diagram_clusters_max),
                .cluster_close_order = try allocator.alloc(u32, limits.diagram_clusters_max),
            },
            .layered = try layered.Scratch.init(allocator),
            .scene = try scene.Scratch.init(allocator),
            .sequence = try sequence.Scratch.init(allocator),
            .pie = try pie.Scratch.init(allocator),
            .primitive = try primitive.Scratch.init(allocator),
            .class = try class.Scratch.init(allocator),
            .state = try state.Scratch.init(allocator),
            .er = try er.Scratch.init(allocator),
            .gantt = try gantt.Scratch.init(allocator),
        };
    }

    pub fn deinit(workspace: *Workspace, allocator: std.mem.Allocator) void {
        allocator.free(workspace.parser.nodes);
        allocator.free(workspace.parser.edges);
        allocator.free(workspace.parser.text);
        allocator.free(workspace.parser.class_defs);
        allocator.free(workspace.parser.node_styles);
        allocator.free(workspace.parser.cluster_styles);
        allocator.free(workspace.parser.link_styles);
        allocator.free(workspace.parser.clusters);
        allocator.free(workspace.parser.cluster_close_order);
        workspace.layered.deinit(allocator);
        workspace.scene.deinit(allocator);
        workspace.sequence.deinit(allocator);
        workspace.pie.deinit(allocator);
        workspace.primitive.deinit(allocator);
        workspace.class.deinit(allocator);
        workspace.state.deinit(allocator);
        workspace.er.deinit(allocator);
        workspace.gantt.deinit(allocator);
        workspace.* = undefined;
    }
};

/// Mermaid's default flowchart metrics (v12's schema defaults with `look: classic`, which is
/// what GitHub's diagrams look like): 16 px labels, 15 px node padding, 120 px wrapping width,
/// 50 px node and rank spacing, 8 px diagram margin, 10 px edge-label offset.
pub const metrics = struct {
    pub const font_css_px: f64 = 16;
    pub const line_height_css_px: f64 = 24;
    pub const node_padding: f64 = 15;
    pub const wrapping_width: f64 = 120;
    pub const node_spacing: f64 = 50;
    pub const rank_spacing: f64 = 50;
    pub const diagram_padding: f64 = 8;
    pub const edge_label_offset: f64 = 10;
    pub const edge_label_max_width: f64 = 200;
};

/// Which diagram the fence's first keyword names. `other` is drawn as its source, as DESIGN §13
/// says (a later diagram type, or a misspelling).
pub const Header = enum { flowchart, sequence, pie, class, state, er, gantt, other };

/// The first non-empty, non-comment line's keyword. Mermaid's `%%{init:…}%%` directives start
/// with a comment marker and are skipped too.
pub fn headerKind(source: []const u8) Header {
    var offset: usize = 0;
    while (offset < source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, offset, '\n') orelse source.len;
        const raw = source[offset..end];
        offset = end + 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or (line.len >= 2 and line[0] == '%' and line[1] == '%')) continue;
        var word_end: usize = 0;
        while (word_end < line.len and line[word_end] != ' ' and line[word_end] != '\t') word_end += 1;
        const word = line[0..word_end];
        if (std.ascii.eqlIgnoreCase(word, "flowchart") or std.ascii.eqlIgnoreCase(word, "graph")) return .flowchart;
        if (std.ascii.eqlIgnoreCase(word, "sequenceDiagram")) return .sequence;
        if (std.ascii.eqlIgnoreCase(word, "pie")) return .pie;
        if (std.ascii.eqlIgnoreCase(word, "classDiagram") or std.ascii.eqlIgnoreCase(word, "classDiagram-v2")) return .class;
        if (std.ascii.eqlIgnoreCase(word, "stateDiagram") or std.ascii.eqlIgnoreCase(word, "stateDiagram-v2")) return .state;
        if (std.ascii.eqlIgnoreCase(word, "erDiagram")) return .er;
        if (std.ascii.eqlIgnoreCase(word, "gantt")) return .gantt;
        return .other;
    }
    return .other;
}

test "diagram: the fence's first keyword selects the parser" {
    const testing = std.testing;
    try testing.expectEqual(Header.flowchart, headerKind("flowchart TD\nA-->B\n"));
    try testing.expectEqual(Header.flowchart, headerKind("graph LR\nA-->B\n"));
    try testing.expectEqual(Header.sequence, headerKind("\n%%{init: {}}%%\nsequenceDiagram\nA->>B: x\n"));
    try testing.expectEqual(Header.pie, headerKind("pie showData\n\"A\": 1\n"));
    try testing.expectEqual(Header.class, headerKind("classDiagram\nA <|-- B\n"));
    try testing.expectEqual(Header.class, headerKind("classDiagram-v2\n"));
    try testing.expectEqual(Header.state, headerKind("stateDiagram-v2\n[*] --> A\n"));
    try testing.expectEqual(Header.state, headerKind("stateDiagram\n"));
    try testing.expectEqual(Header.er, headerKind("erDiagram\nA ||--|| B : x\n"));
    try testing.expectEqual(Header.gantt, headerKind("gantt\n"));
    try testing.expectEqual(Header.other, headerKind(""));
}

test {
    _ = parser;
    _ = layered;
    _ = scene;
    _ = sequence;
    _ = pie;
    _ = primitive;
    _ = class;
    _ = state;
    _ = er;
    _ = gantt;
}
