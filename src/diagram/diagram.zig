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

/// Every scratch array a document needs for diagram layout, carved once by `Document.init`.
pub const Workspace = struct {
    parser: parser.Scratch,
    layered: layered.Scratch,
    scene: scene.Scratch,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Workspace {
        return .{
            .parser = .{
                .nodes = try allocator.alloc(parser.Node, limits.diagram_nodes_max),
                .edges = try allocator.alloc(parser.Edge, limits.diagram_edges_max),
                .text = try allocator.alloc(u8, limits.diagram_text_bytes_max),
                .class_defs = try allocator.alloc(parser.ClassDef, limits.diagram_classes_max),
                .node_styles = try allocator.alloc(parser.NodeStyle, limits.diagram_styles_max),
                .link_styles = try allocator.alloc(parser.LinkStyle, limits.diagram_styles_max),
            },
            .layered = try layered.Scratch.init(allocator),
            .scene = try scene.Scratch.init(allocator),
        };
    }

    pub fn deinit(workspace: *Workspace, allocator: std.mem.Allocator) void {
        allocator.free(workspace.parser.nodes);
        allocator.free(workspace.parser.edges);
        allocator.free(workspace.parser.text);
        allocator.free(workspace.parser.class_defs);
        allocator.free(workspace.parser.node_styles);
        allocator.free(workspace.parser.link_styles);
        workspace.layered.deinit(allocator);
        workspace.scene.deinit(allocator);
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

test {
    _ = parser;
    _ = layered;
    _ = scene;
}
