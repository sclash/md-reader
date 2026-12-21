//! Mermaid flowchart parser (DESIGN §13 step 1): `flowchart`/`graph` statements, node shapes and
//! labels, edge operators and labels, `classDef`/`class`/`style`/`linkStyle` subsets.
//!
//! Grammar handled (all whitespace-insensitive, `;` or a newline between statements):
//!   flowchart TD | graph LR
//!   A[Start] --> B{Is it?} -->|Yes| C((Done))
//!   A & B -. label .-> C & D
//!   A --- B === C ~~~ D
//!   classDef warn fill:#f9f,stroke:#333,stroke-width:4px
//!   class A,B warn
//!   A:::warn
//!   style A fill:#f9f,stroke:#333
//!   linkStyle 0,1 stroke:#f00 ; linkStyle default stroke-width:2px
//! Anything else (`subgraph`, sequence diagrams, …) is `error.Unsupported`: the caller draws the
//! fence's source as a code block, as DESIGN §13 says. Nothing here allocates or recurses.
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

pub const none = std.math.maxInt(u32);

pub const Error = error{ Unsupported, Syntax, TooComplex };

pub const RankDir = enum { tb, bt, lr, rl };

pub const Shape = enum(u8) {
    rect,
    round,
    stadium,
    subroutine,
    cylinder,
    circle,
    double_circle,
    diamond,
    hexagon,
    parallelogram,
    parallelogram_alt,
    trapezoid,
    trapezoid_alt,
    asymmetric,
};

/// An edge's end decoration (`-->`, `--o`, `--x`, `<-->`).
pub const Arrow = enum(u8) { none, arrow, circle, cross };

/// Mermaid's link types: `-->`/`---` solid, `-.->` dotted, `==>` thick, `~~~` invisible.
pub const LineKind = enum(u8) { solid, dotted, thick, invisible };

/// An sRGB-encoded colour with straight alpha; a diagram class/style may name one.
pub const Rgba8 = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn withAlpha(color: Rgba8, alpha: u8) Rgba8 {
        return .{ .r = color.r, .g = color.g, .b = color.b, .a = @intCast(@as(u32, color.a) * alpha / 255) };
    }
};

/// A class or inline style's overrides (Mermaid's `classDef`/`style` properties we support).
pub const Style = struct {
    fill: ?Rgba8 = null,
    stroke: ?Rgba8 = null,
    color: ?Rgba8 = null,
    stroke_width: ?f64 = null,
    /// `stroke-dasharray` on a class/style: a dashed node outline or edge. `dash_len` is the
    /// first dash length in CSS px (3 when the declaration gives no number).
    dashed: ?bool = null,
    dash_len: ?f32 = null,
    /// `fill-opacity`/`stroke-opacity`/`opacity` (0..255, multiplied into the colour's alpha).
    fill_alpha: ?u8 = null,
    stroke_alpha: ?u8 = null,
    /// `font-weight: bold` (or a numeric weight ≥ 600) on the label.
    bold: ?bool = null,

    pub fn merge(base: Style, over: Style) Style {
        return .{
            .fill = over.fill orelse base.fill,
            .stroke = over.stroke orelse base.stroke,
            .color = over.color orelse base.color,
            .stroke_width = over.stroke_width orelse base.stroke_width,
            .dashed = over.dashed orelse base.dashed,
            .dash_len = over.dash_len orelse base.dash_len,
            .fill_alpha = over.fill_alpha orelse base.fill_alpha,
            .stroke_alpha = over.stroke_alpha orelse base.stroke_alpha,
            .bold = over.bold orelse base.bold,
        };
    }
};

/// A range in the parser's text pool.
pub const TextRef = struct { start: u32 = 0, len: u32 = 0 };

/// One node: its id and label in the text pool, its shape, and the class/style overrides applied
/// to it. A node created by an edge reference has `label` equal to its id and shape `.rect`.
/// `parent` is the index of the flowchart subgraph (cluster) the node belongs to, or `none`.
pub const Node = struct {
    id: TextRef,
    label: TextRef,
    shape: Shape = .rect,
    style: Style = .{},
    classes: [4]TextRef = .{ .{}, .{}, .{}, .{} },
    class_count: u8 = 0,
    parent: u32 = none,
};

/// One edge between node indices. `label` is empty when the edge has none. When an endpoint in
/// the source named a subgraph id, `from_cluster`/`to_cluster` hold that cluster and `from`/`to`
/// the anchor leaf the layout connects (Mermaid's `adjustClustersAndEdges`).
pub const Edge = struct {
    from: u32,
    to: u32,
    label: TextRef = .{},
    line: LineKind = .solid,
    start_marker: Arrow = .none,
    end_marker: Arrow = .arrow,
    style: Style = .{},
    from_cluster: u32 = none,
    to_cluster: u32 = none,
};

/// One flowchart subgraph: its id (also addressable by `class`/`style`), title, parent cluster,
/// nesting depth and the style/class overrides applied to it.
pub const Cluster = struct {
    id: TextRef,
    title: TextRef,
    parent: u32 = none,
    depth: u16 = 0,
    style: Style = .{},
    classes: [4]TextRef = .{ .{}, .{}, .{}, .{} },
    class_count: u8 = 0,
};

/// A parsed diagram: slices into the scratch buffers, in source order.
pub const Graph = struct {
    rankdir: RankDir = .tb,
    nodes: []const Node = &.{},
    edges: []const Edge = &.{},
    clusters: []const Cluster = &.{},
    /// The clusters in close order (Mermaid's subgraph declaration order at `end`); the layered
    /// layout adds cluster nodes to its graph in reverse close order to match Mermaid's tie-breaks.
    cluster_close_order: []const u32 = &.{},
    text: []const u8 = &.{},
    /// Set when the header is a diagram type this module doesn't draw (its first keyword, in the
    /// text pool) — `error.Unsupported` with the type available for a status line.
    unsupported: TextRef = .{},
};

pub const ClassDef = struct { name: TextRef, style: Style };
pub const NodeStyle = struct { node: u32, style: Style };
pub const ClusterStyle = struct { cluster: u32, style: Style };
pub const LinkStyle = struct { edge: ?u32, style: Style };

/// Caller-owned arrays. Sized by `limits.diagram_*`; `parse` never allocates or grows them.
pub const Scratch = struct {
    nodes: []Node,
    edges: []Edge,
    text: []u8,
    class_defs: []ClassDef,
    node_styles: []NodeStyle,
    cluster_styles: []ClusterStyle = &.{},
    link_styles: []LinkStyle,
    clusters: []Cluster = &.{},
    cluster_close_order: []u32 = &.{},
};

const Parser = struct {
    source: []const u8,
    nodes: []Node,
    node_count: u32 = 0,
    edges: []Edge,
    edge_count: u32 = 0,
    text: []u8,
    text_len: u32 = 0,
    class_defs: []ClassDef,
    class_count: u32 = 0,
    node_styles: []NodeStyle,
    node_style_count: u32 = 0,
    cluster_styles: []ClusterStyle,
    cluster_style_count: u32 = 0,
    link_styles: []LinkStyle,
    link_style_count: u32 = 0,
    clusters: []Cluster,
    cluster_count: u32 = 0,
    cluster_close_order: []u32,
    close_order_count: u32 = 0,
    cluster_stack: [limits.diagram_cluster_nesting_max]u32 = undefined,
    cluster_depth: u32 = 0,
    rankdir: RankDir = .tb,
    seen_header: bool = false,

    fn appendText(p: *Parser, raw: []const u8, quote_strip: bool) Error!TextRef {
        var s = std.mem.trim(u8, raw, " \t\r\n");
        if (quote_strip and s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '`' and s[s.len - 1] == '`'))) {
            s = s[1 .. s.len - 1];
        }
        const start = p.text_len;
        var i: usize = 0;
        while (i < s.len) {
            if (p.text_len == p.text.len) return error.TooComplex;
            if (p.text_len - start >= limits.diagram_label_bytes_max) return error.TooComplex;
            // `<br>`, `<br/>`, `<br />`: a hard line break, as Mermaid's HTML labels have.
            if (std.mem.startsWith(u8, s[i..], "<br>")) {
                p.text[p.text_len] = '\n';
                p.text_len += 1;
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, s[i..], "<br/>")) {
                p.text[p.text_len] = '\n';
                p.text_len += 1;
                i += 5;
                continue;
            }
            if (std.mem.startsWith(u8, s[i..], "<br />")) {
                p.text[p.text_len] = '\n';
                p.text_len += 1;
                i += 6;
                continue;
            }
            if (s[i] == '&' or (s[i] == '#' and i + 1 < s.len)) {
                if (decodeEntity(s[i..])) |decoded| {
                    p.text[p.text_len] = decoded.cp;
                    p.text_len += 1;
                    i += decoded.len;
                    continue;
                }
            }
            if (s[i] == '\\' and i + 1 < s.len) {
                p.text[p.text_len] = s[i + 1];
                p.text_len += 1;
                i += 2;
                continue;
            }
            p.text[p.text_len] = s[i];
            p.text_len += 1;
            i += 1;
        }
        return .{ .start = start, .len = p.text_len - start };
    }

    fn findNode(p: *const Parser, id: []const u8) ?u32 {
        for (p.nodes[0..p.node_count], 0..) |node, index| {
            if (std.mem.eql(u8, p.text[node.id.start..][0..node.id.len], id)) return @intCast(index);
        }
        return null;
    }

    fn findCluster(p: *const Parser, id: []const u8) ?u32 {
        for (p.clusters[0..p.cluster_count], 0..) |cluster, index| {
            if (std.mem.eql(u8, p.text[cluster.id.start..][0..cluster.id.len], id)) return @intCast(index);
        }
        return null;
    }

    fn addMembership(p: *Parser, node_index: u32) void {
        if (p.cluster_depth == 0) return;
        const current = p.cluster_stack[p.cluster_depth - 1];
        const node = &p.nodes[node_index];
        if (node.parent == none) {
            node.parent = current;
            return;
        }
        // The innermost subgraph that mentions a node owns it (Mermaid's makeUniq).
        if (p.clusters[current].depth > p.clusters[node.parent].depth) node.parent = current;
    }

    fn addClusterClass(p: *Parser, cluster_index: u32, ref: TextRef) Error!void {
        const cluster = &p.clusters[cluster_index];
        if (cluster.class_count == cluster.classes.len) return error.TooComplex;
        cluster.classes[cluster.class_count] = ref;
        cluster.class_count += 1;
    }

    fn parseSubgraph(p: *Parser, s: []const u8) Error!void {
        if (p.cluster_depth == limits.diagram_cluster_nesting_max) return error.TooComplex;
        if (p.cluster_count == p.clusters.len) return error.TooComplex;
        var rest = std.mem.trim(u8, s, " \t");
        var id_raw: []const u8 = "";
        var title_raw: []const u8 = rest;
        // `subgraph id [title]`: the id is the word(s) before a bracketed title.
        if (std.mem.indexOfScalar(u8, rest, '[')) |open| {
            if (std.mem.lastIndexOfScalar(u8, rest, ']')) |close| {
                if (close > open) {
                    const id_part = std.mem.trim(u8, rest[0..open], " \t");
                    if (id_part.len > 0) {
                        id_raw = id_part;
                        title_raw = std.mem.trim(u8, rest[open + 1 .. close], " \t");
                        rest = "";
                    }
                }
            }
        }
        if (rest.len > 0) {
            // A bare `subgraph title`: a single word is both id and title; whitespace (or a
            // quoted title) makes the id automatic.
            if (rest.len >= 2 and rest[0] == '"' and rest[rest.len - 1] == '"') {
                title_raw = std.mem.trim(u8, rest[1 .. rest.len - 1], " \t");
                const has_space = std.mem.indexOfAny(u8, title_raw, " \t") != null;
                if (!has_space) id_raw = title_raw;
            } else if (std.mem.indexOfAny(u8, rest, " \t") != null) {
                title_raw = rest;
            } else {
                id_raw = rest;
                title_raw = rest;
            }
        }
        var id_buf: [24]u8 = undefined;
        if (id_raw.len == 0) {
            id_raw = std.fmt.bufPrint(&id_buf, "subGraph{d}", .{p.cluster_count}) catch "subGraph";
        }
        const id = try p.appendText(id_raw, false);
        const title = try p.appendText(title_raw, true);
        const index = p.cluster_count;
        p.clusters[index] = .{
            .id = id,
            .title = title,
            .parent = if (p.cluster_depth > 0) p.cluster_stack[p.cluster_depth - 1] else none,
            .depth = @intCast(p.cluster_depth),
        };
        p.cluster_count += 1;
        p.cluster_stack[p.cluster_depth] = index;
        p.cluster_depth += 1;
    }

    fn parseEnd(p: *Parser) Error!void {
        if (p.cluster_depth == 0) return error.Syntax;
        p.cluster_depth -= 1;
        if (p.close_order_count == p.cluster_close_order.len) return error.TooComplex;
        p.cluster_close_order[p.close_order_count] = p.cluster_stack[p.cluster_depth];
        p.close_order_count += 1;
    }

    fn ensureNode(p: *Parser, id: []const u8) Error!u32 {
        if (p.findNode(id)) |index| return index;
        if (p.node_count == p.nodes.len) return error.TooComplex;
        const id_ref = try p.appendText(id, false);
        const index = p.node_count;
        p.nodes[index] = .{ .id = id_ref, .label = id_ref };
        p.node_count += 1;
        return index;
    }

    fn setLabel(p: *Parser, index: u32, raw: []const u8) Error!void {
        p.nodes[index].label = try p.appendText(raw, true);
    }

    fn addClass(p: *Parser, index: u32, ref: TextRef) Error!void {
        var node = &p.nodes[index];
        if (node.class_count == node.classes.len) return error.TooComplex;
        node.classes[node.class_count] = ref;
        node.class_count += 1;
    }

    fn parseNode(p: *Parser, s: []const u8, pos: usize) Error!struct { node: u32, next: usize } {
        var i = skipSpace(s, pos);
        const id_start = i;
        i = scanId(s, i);
        if (i == id_start) return error.Syntax;
        const index = try p.ensureNode(s[id_start..i]);
        p.addMembership(index);
        i = skipSpace(s, i);
        if (i < s.len) {
            if (shapeAt(s, i)) |shape| {
                const found = findShapeClose(s, i, shape) orelse return error.Syntax;
                const label = s[found.inner_start..found.inner_end];
                var resolved = shape.shape;
                if (resolved == .parallelogram and s[found.inner_end] == '\\') resolved = .trapezoid;
                if (resolved == .parallelogram_alt and s[found.inner_end] == '/') resolved = .trapezoid_alt;
                p.nodes[index].shape = resolved;
                try p.setLabel(index, label);
                i = found.next;
                i = skipSpace(s, i);
            }
        }
        // `:::className` (one or more, comma-separated), Mermaid's inline class assignment.
        while (std.mem.startsWith(u8, s[i..], ":::")) {
            i += 3;
            const classes_start = i;
            while (i < s.len and isClassChar(s[i])) i += 1;
            var it = std.mem.splitScalar(u8, s[classes_start..i], ',');
            while (it.next()) |name| {
                const trimmed = std.mem.trim(u8, name, " \t");
                if (trimmed.len == 0) continue;
                const ref = try p.appendText(trimmed, false);
                try p.addClass(index, ref);
            }
            i = skipSpace(s, i);
        }
        return .{ .node = index, .next = i };
    }

    fn parseNodeGroup(p: *Parser, s: []const u8, pos: usize, out: []u32) Error!struct { count: u32, next: usize } {
        var count: u32 = 0;
        var i = pos;
        while (true) {
            const parsed = try p.parseNode(s, i);
            if (count == out.len) return error.TooComplex;
            out[count] = parsed.node;
            count += 1;
            i = skipSpace(s, parsed.next);
            if (i < s.len and s[i] == '&') {
                i += 1;
                continue;
            }
            break;
        }
        return .{ .count = count, .next = i };
    }

    fn addEdge(p: *Parser, from: u32, to: u32, link: Link) Error!void {
        if (p.edge_count == p.edges.len) return error.TooComplex;
        var edge: Edge = .{ .from = from, .to = to, .line = link.line, .start_marker = link.start_marker, .end_marker = link.end_marker };
        if (link.label) |label| edge.label = try p.appendText(label, true);
        p.edges[p.edge_count] = edge;
        p.edge_count += 1;
    }

    fn parseGraphStatement(p: *Parser, s: []const u8) Error!void {
        var sources: [64]u32 = undefined;
        const first = try p.parseNodeGroup(s, 0, &sources);
        var i = first.next;
        var left = sources;
        var left_count = first.count;
        while (true) {
            const link = parseLink(s, i) orelse break;
            var right: [64]u32 = undefined;
            const targets = try p.parseNodeGroup(s, link.next, &right);
            for (left[0..left_count]) |from| {
                for (right[0..targets.count]) |to| {
                    try p.addEdge(from, to, link);
                }
            }
            i = targets.next;
            @memcpy(left[0..targets.count], right[0..targets.count]);
            left_count = targets.count;
            if (i >= s.len) break;
        }
        if (skipSpace(s, i) < s.len) return error.Syntax;
    }

    fn parseStyleList(s: []const u8) Error!Style {
        var style: Style = .{};
        var it = std.mem.tokenizeAny(u8, s, ",;");
        while (it.next()) |part| {
            const colon = std.mem.indexOfScalar(u8, part, ':') orelse continue;
            const key = std.mem.trim(u8, part[0..colon], " \t");
            const value = std.mem.trim(u8, part[colon + 1 ..], " \t;");
            if (std.mem.eql(u8, key, "fill")) {
                style.fill = parseColor(value) orelse style.fill;
            } else if (std.mem.eql(u8, key, "stroke")) {
                style.stroke = parseColor(value) orelse style.stroke;
            } else if (std.mem.eql(u8, key, "color")) {
                style.color = parseColor(value) orelse style.color;
            } else if (std.mem.eql(u8, key, "stroke-width")) {
                style.stroke_width = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, value, "px")) catch style.stroke_width;
            } else if (std.mem.eql(u8, key, "stroke-dasharray")) {
                const dash = parseDash(value);
                style.dashed = dash.dashed;
                style.dash_len = dash.len;
            } else if (std.mem.eql(u8, key, "fill-opacity") or std.mem.eql(u8, key, "opacity")) {
                if (parseOpacity(value)) |alpha| {
                    style.fill_alpha = alpha;
                    if (std.mem.eql(u8, key, "opacity")) style.stroke_alpha = alpha;
                }
            } else if (std.mem.eql(u8, key, "stroke-opacity")) {
                style.stroke_alpha = parseOpacity(value) orelse style.stroke_alpha;
            } else if (std.mem.eql(u8, key, "font-weight")) {
                if (std.ascii.eqlIgnoreCase(value, "bold") or std.ascii.eqlIgnoreCase(value, "bolder")) {
                    style.bold = true;
                } else if (std.ascii.eqlIgnoreCase(value, "normal") or std.ascii.eqlIgnoreCase(value, "lighter")) {
                    style.bold = false;
                } else if (std.fmt.parseFloat(f64, value)) |weight| {
                    style.bold = weight >= 600;
                } else |_| {}
            }
        }
        return style;
    }

    fn parseClassDef(p: *Parser, s: []const u8) Error!void {
        const names_start = skipSpace(s, 0);
        var i = names_start;
        while (i < s.len and !std.ascii.isWhitespace(s[i])) i += 1;
        if (i == names_start) return error.Syntax;
        const style = try Parser.parseStyleList(s[i..]);
        var it = std.mem.splitScalar(u8, s[names_start..i], ',');
        var any = false;
        while (it.next()) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t");
            if (trimmed.len == 0) continue;
            if (p.class_count == p.class_defs.len) return error.TooComplex;
            const name = try p.appendText(trimmed, false);
            p.class_defs[p.class_count] = .{ .name = name, .style = style };
            p.class_count += 1;
            any = true;
        }
        if (!any) return error.Syntax;
    }

    fn parseClassAssign(p: *Parser, s: []const u8) Error!void {
        var i = skipSpace(s, 0);
        var targets: [limits.diagram_nodes_max]TextRef = undefined;
        var target_count: u32 = 0;
        while (i < s.len) {
            const start = i;
            while (i < s.len and !std.ascii.isWhitespace(s[i]) and s[i] != ',') i += 1;
            if (i == start) break;
            if (target_count == targets.len) return error.TooComplex;
            targets[target_count] = try p.appendText(s[start..i], false);
            target_count += 1;
            if (i < s.len and s[i] == ',') {
                i += 1;
                continue;
            }
            break;
        }
        i = skipSpace(s, i);
        var classes: [16]TextRef = undefined;
        var class_count: u32 = 0;
        while (i < s.len) {
            const start = i;
            while (i < s.len and !std.ascii.isWhitespace(s[i]) and s[i] != ',') i += 1;
            if (i == start) break;
            if (class_count == classes.len) return error.TooComplex;
            classes[class_count] = try p.appendText(s[start..i], false);
            class_count += 1;
            if (i < s.len and s[i] == ',') {
                i += 1;
                continue;
            }
            break;
        }
        if (class_count == 0) return error.Syntax;
        for (targets[0..target_count]) |target| {
            const id = p.text[target.start..][0..target.len];
            if (p.findCluster(id)) |cluster_index| {
                for (classes[0..class_count]) |class| try p.addClusterClass(cluster_index, class);
                continue;
            }
            const node = try p.ensureNode(id);
            for (classes[0..class_count]) |class| try p.addClass(node, class);
        }
    }

    fn parseStyleStatement(p: *Parser, s: []const u8) Error!void {
        var i = skipSpace(s, 0);
        const targets_start = i;
        while (i < s.len and !std.ascii.isWhitespace(s[i])) i += 1;
        if (i == targets_start) return error.Syntax;
        const style = try Parser.parseStyleList(s[i..]);
        var it = std.mem.splitScalar(u8, s[targets_start..i], ',');
        while (it.next()) |id_raw| {
            const id = std.mem.trim(u8, id_raw, " \t");
            if (id.len == 0) continue;
            if (p.findCluster(id)) |cluster_index| {
                if (p.cluster_style_count == p.cluster_styles.len) return error.TooComplex;
                p.cluster_styles[p.cluster_style_count] = .{ .cluster = cluster_index, .style = style };
                p.cluster_style_count += 1;
                continue;
            }
            const node = try p.ensureNode(id);
            if (p.node_style_count == p.node_styles.len) return error.TooComplex;
            p.node_styles[p.node_style_count] = .{ .node = node, .style = style };
            p.node_style_count += 1;
        }
    }

    fn parseLinkStyle(p: *Parser, s: []const u8) Error!void {
        var i = skipSpace(s, 0);
        const target_start = i;
        while (i < s.len and !std.ascii.isWhitespace(s[i])) i += 1;
        if (i == target_start) return error.Syntax;
        const style = try Parser.parseStyleList(s[i..]);
        if (p.link_style_count == p.link_styles.len) return error.TooComplex;
        if (std.mem.eql(u8, s[target_start..i], "default")) {
            p.link_styles[p.link_style_count] = .{ .edge = null, .style = style };
        } else {
            // `linkStyle 0`, `linkStyle 0,1` (Mermaid's comma list applies to each ordinal).
            var it = std.mem.splitScalar(u8, s[target_start..i], ',');
            p.link_styles[p.link_style_count] = .{ .edge = 0, .style = style };
            var first = true;
            while (it.next()) |ordinal_raw| {
                const ordinal = std.fmt.parseInt(u32, std.mem.trim(u8, ordinal_raw, " \t"), 10) catch continue;
                if (ordinal >= p.edge_count) continue;
                if (first) {
                    p.link_styles[p.link_style_count].edge = ordinal;
                    first = false;
                } else {
                    if (p.link_style_count + 1 == p.link_styles.len) return error.TooComplex;
                    p.link_style_count += 1;
                    p.link_styles[p.link_style_count] = .{ .edge = ordinal, .style = style };
                }
            }
            if (first) return; // No valid ordinal: the statement is ignored, as Mermaid does.
        }
        p.link_style_count += 1;
    }

    fn resolveStyles(p: *Parser) void {
        // Mermaid's compiled node styles are ['default', 'node', ...vertex.classes], in that
        // order; then `style` statements, in source order, so an explicit style wins over a
        // class, as Mermaid's renderer applies them.
        for (p.nodes[0..p.node_count]) |*node| {
            const builtin = [_][]const u8{ "default", "node" };
            for (builtin) |name| {
                for (p.class_defs[0..p.class_count]) |def| {
                    if (!std.mem.eql(u8, name, p.text[def.name.start..][0..def.name.len])) continue;
                    node.style = node.style.merge(def.style);
                }
            }
            for (node.classes[0..node.class_count]) |class| {
                for (p.class_defs[0..p.class_count]) |def| {
                    if (!std.mem.eql(u8, p.text[class.start..][0..class.len], p.text[def.name.start..][0..def.name.len])) continue;
                    node.style = node.style.merge(def.style);
                }
            }
        }
        for (p.node_styles[0..p.node_style_count]) |decl| {
            p.nodes[decl.node].style = p.nodes[decl.node].style.merge(decl.style);
        }
        for (p.clusters[0..p.cluster_count]) |*cluster| {
            for (cluster.classes[0..cluster.class_count]) |class| {
                for (p.class_defs[0..p.class_count]) |def| {
                    if (!std.mem.eql(u8, p.text[class.start..][0..class.len], p.text[def.name.start..][0..def.name.len])) continue;
                    cluster.style = cluster.style.merge(def.style);
                }
            }
        }
        for (p.cluster_styles[0..p.cluster_style_count]) |decl| {
            p.clusters[decl.cluster].style = p.clusters[decl.cluster].style.merge(decl.style);
        }
        for (p.link_styles[0..p.link_style_count]) |decl| {
            if (decl.edge) |ordinal| {
                if (ordinal < p.edge_count) p.edges[ordinal].style = p.edges[ordinal].style.merge(decl.style);
            } else {
                for (p.edges[0..p.edge_count]) |*edge| edge.style = edge.style.merge(decl.style);
            }
        }
    }

    /// Resolves references to subgraph ids: edges naming a subgraph connect its first leaf (the
    /// anchor Mermaid's `findNonClusterChild` picks) and remember the cluster for boundary
    /// clipping; shadow vertices created for those ids are removed.
    fn resolveClusters(p: *Parser) Error!void {
        if (p.cluster_count == 0) return;
        var shadow: [limits.diagram_nodes_max]bool = undefined;
        var shadow_cluster: [limits.diagram_nodes_max]u32 = undefined;
        for (p.nodes[0..p.node_count], 0..) |*node, index| {
            shadow[index] = false;
            shadow_cluster[index] = none;
            if (node.class_count > 0 or node.label.len > 0) {
                // A shadow vertex may have been created by an edge inside a subgraph; only its
                // classes can matter (the group node's own label/title wins).
            }
            const id = p.text[node.id.start..][0..node.id.len];
            if (p.findCluster(id)) |cluster_index| {
                shadow[index] = true;
                shadow_cluster[index] = cluster_index;
                for (node.classes[0..node.class_count]) |class| try p.addClusterClass(cluster_index, class);
            }
        }
        const anchor = struct {
            fn find(parser: *Parser, shadows: []const bool, cluster_index: u32, guard: u32) ?u32 {
                if (guard > limits.diagram_cluster_nesting_max) return null;
                for (parser.clusters[0..parser.cluster_count], 0..) |cluster, c| {
                    if (cluster.parent != cluster_index) continue;
                    if (find(parser, shadows, @intCast(c), guard + 1)) |found| return found;
                }
                for (parser.nodes[0..parser.node_count], 0..) |node, index| {
                    if (!shadows[index] and node.parent == cluster_index) return @intCast(index);
                }
                return null;
            }
        }.find;
        // Redirect edges whose endpoints name a cluster.
        for (p.edges[0..p.edge_count]) |*edge| {
            if (edge.from < p.node_count and shadow[edge.from]) {
                const cluster_index = shadow_cluster[edge.from];
                const found = anchor(p, &shadow, cluster_index, 0) orelse {
                    edge.from = none;
                    continue;
                };
                edge.from = found;
                edge.from_cluster = cluster_index;
            }
            if (edge.to < p.node_count and shadow[edge.to]) {
                const cluster_index = shadow_cluster[edge.to];
                const found = anchor(p, &shadow, cluster_index, 0) orelse {
                    edge.to = none;
                    continue;
                };
                edge.to = found;
                edge.to_cluster = cluster_index;
            }
        }
        // Compact nodes, dropping shadow vertices.
        var remap: [limits.diagram_nodes_max]u32 = undefined;
        var new_count: u32 = 0;
        for (0..p.node_count) |old| {
            if (shadow[old]) continue;
            remap[old] = new_count;
            p.nodes[new_count] = p.nodes[old];
            new_count += 1;
        }
        var edge_new: u32 = 0;
        for (p.edges[0..p.edge_count]) |edge_const| {
            var edge = edge_const;
            if (edge.from == none or edge.to == none) continue;
            if (edge.from >= p.node_count or edge.to >= p.node_count) continue;
            if (shadow[edge.from] or shadow[edge.to]) continue;
            edge.from = remap[edge.from];
            edge.to = remap[edge.to];
            p.edges[edge_new] = edge;
            edge_new += 1;
        }
        // Remap node styles; a style aimed at a shadow vertex becomes a cluster style.
        var style_new: u32 = 0;
        for (p.node_styles[0..p.node_style_count]) |decl| {
            if (decl.node < p.node_count and shadow[decl.node]) {
                if (p.cluster_style_count == p.cluster_styles.len) return error.TooComplex;
                p.cluster_styles[p.cluster_style_count] = .{ .cluster = shadow_cluster[decl.node], .style = decl.style };
                p.cluster_style_count += 1;
                continue;
            }
            var mapped = decl;
            if (decl.node < p.node_count) mapped.node = remap[decl.node];
            p.node_styles[style_new] = mapped;
            style_new += 1;
        }
        p.node_count = new_count;
        p.edge_count = edge_new;
        p.node_style_count = style_new;
    }

    /// Iterates statements: a newline or a `;` outside quotes and brackets ends one. `%%` starts a
    /// comment that runs to the end of its line.
    fn statements(p: *const Parser, callback: anytype) !void {
        var i: usize = 0;
        while (i < p.source.len) {
            while (i < p.source.len and (p.source[i] == '\n' or p.source[i] == '\r' or p.source[i] == ';')) i += 1;
            const start = i;
            var quote: u8 = 0;
            var depth: i32 = 0;
            while (i < p.source.len) : (i += 1) {
                const c = p.source[i];
                if (quote != 0) {
                    if (c == '\\') {
                        i += 1;
                        if (i >= p.source.len) break;
                        continue;
                    }
                    if (c == quote) quote = 0;
                    continue;
                }
                if (c == '"' or c == '`') {
                    quote = c;
                    continue;
                }
                if (c == '[' or c == '(' or c == '{') depth += 1;
                if (c == ']' or c == ')' or c == '}') depth -= 1;
                if (depth < 0) depth = 0;
                if (depth == 0 and (c == '\n' or c == '\r' or c == ';')) break;
                if (c == '%' and i + 1 < p.source.len and p.source[i + 1] == '%') {
                    // A comment: skip to the end of the line.
                    while (i < p.source.len and p.source[i] != '\n') i += 1;
                    break;
                }
            }
            const statement = std.mem.trim(u8, p.source[start..i], " \t\r\n");
            if (statement.len > 0) try callback.call(statement);
            if (i < p.source.len) i += 1;
        }
    }

    fn parseOne(p: *Parser, statement: []const u8) Error!void {
        if (!p.seen_header) {
            const keyword_end = scanId(statement, 0);
            const keyword = statement[0..keyword_end];
            if (std.mem.eql(u8, keyword, "flowchart") or std.mem.eql(u8, keyword, "graph")) {
                p.seen_header = true;
                const dir = std.mem.trim(u8, statement[keyword_end..], " \t\r\n;");
                p.rankdir = parseRankDir(dir);
                return;
            }
            if (isMermaidType(keyword)) return error.Unsupported;
            return error.Syntax;
        }
        if (std.mem.startsWith(u8, statement, "subgraph") and
            (statement.len == 8 or statement[8] == ' ' or statement[8] == '\t' or statement[8] == '['))
        {
            return p.parseSubgraph(statement[8..]);
        }
        if (std.mem.eql(u8, statement, "end")) return p.parseEnd();
        if (std.mem.startsWith(u8, statement, "classDef") and (statement.len == 8 or statement[8] == ' ' or statement[8] == '\t')) {
            return p.parseClassDef(statement[8..]);
        }
        if (std.mem.startsWith(u8, statement, "class ")) return p.parseClassAssign(statement[6..]);
        if (std.mem.startsWith(u8, statement, "style ")) return p.parseStyleStatement(statement[6..]);
        if (std.mem.startsWith(u8, statement, "linkStyle")) return p.parseLinkStyle(statement[9..]);
        if (std.mem.startsWith(u8, statement, "click ") or
            std.mem.startsWith(u8, statement, "accTitle") or
            std.mem.startsWith(u8, statement, "accDescr") or
            std.mem.startsWith(u8, statement, "direction ") or
            std.mem.startsWith(u8, statement, "title "))
        {
            return; // Presentation-only or interactive statements: no geometry.
        }
        try p.parseGraphStatement(statement);
    }
};

const StatementCall = struct {
    parser: *Parser,
    fn call(self: *StatementCall, statement: []const u8) Error!void {
        return self.parser.parseOne(statement);
    }
};

/// A `classDef`/`style` declaration's properties. Shared with the class, state and ER parsers,
/// which use the same Mermaid style subset as flowcharts.
pub fn parseStyleList(s: []const u8) Error!Style {
    return Parser.parseStyleList(s);
}

/// Parses one Mermaid diagram's source into `scratch`. The returned `Graph` borrows the scratch
/// arrays; a parse error leaves them partially written but never read.
pub fn parse(source: []const u8, scratch: Scratch) Error!Graph {
    var p: Parser = .{
        .source = source,
        .nodes = scratch.nodes,
        .edges = scratch.edges,
        .text = scratch.text,
        .class_defs = scratch.class_defs,
        .node_styles = scratch.node_styles,
        .cluster_styles = scratch.cluster_styles,
        .link_styles = scratch.link_styles,
        .clusters = scratch.clusters,
        .cluster_close_order = scratch.cluster_close_order,
    };
    var callback: StatementCall = .{ .parser = &p };
    try p.statements(&callback);
    if (!p.seen_header) return error.Syntax;
    if (p.cluster_depth != 0) return error.Syntax;
    try p.resolveClusters();
    p.resolveStyles();
    return .{
        .rankdir = p.rankdir,
        .nodes = p.nodes[0..p.node_count],
        .edges = p.edges[0..p.edge_count],
        .clusters = p.clusters[0..p.cluster_count],
        .cluster_close_order = p.cluster_close_order[0..p.close_order_count],
        .text = p.text[0..p.text_len],
    };
}

const ShapeAt = struct { shape: Shape, open_len: usize, close: []const u8 };
const ShapeClose = struct { inner_start: usize, inner_end: usize, next: usize };

fn shapeAt(s: []const u8, i: usize) ?ShapeAt {
    if (std.mem.startsWith(u8, s[i..], "(((")) return .{ .shape = .double_circle, .open_len = 3, .close = ")))" };
    if (std.mem.startsWith(u8, s[i..], "((")) return .{ .shape = .circle, .open_len = 2, .close = "))" };
    if (std.mem.startsWith(u8, s[i..], "([")) return .{ .shape = .stadium, .open_len = 2, .close = "])" };
    if (std.mem.startsWith(u8, s[i..], "[(")) return .{ .shape = .cylinder, .open_len = 2, .close = ")]" };
    if (std.mem.startsWith(u8, s[i..], "[[")) return .{ .shape = .subroutine, .open_len = 2, .close = "]]" };
    if (std.mem.startsWith(u8, s[i..], "{{")) return .{ .shape = .hexagon, .open_len = 2, .close = "}}" };
    if (std.mem.startsWith(u8, s[i..], "[/")) return .{ .shape = .parallelogram, .open_len = 2, .close = "/]" };
    if (std.mem.startsWith(u8, s[i..], "[\\")) return .{ .shape = .parallelogram_alt, .open_len = 2, .close = "\\]" };
    if (std.mem.startsWith(u8, s[i..], "(")) return .{ .shape = .round, .open_len = 1, .close = ")" };
    if (std.mem.startsWith(u8, s[i..], "[")) return .{ .shape = .rect, .open_len = 1, .close = "]" };
    if (std.mem.startsWith(u8, s[i..], "{")) return .{ .shape = .diamond, .open_len = 1, .close = "}" };
    if (std.mem.startsWith(u8, s[i..], ">")) return .{ .shape = .asymmetric, .open_len = 1, .close = "]" };
    return null;
}

/// Finds the shape's closing delimiter, skipping quoted text. `[/a\]` and `[\a/]` decide between
/// the two trapezoid/parallelogram orientations.
fn findShapeClose(s: []const u8, i: usize, shape: ShapeAt) ?ShapeClose {
    var pos = i + shape.open_len;
    const inner_start = pos;
    var quote: u8 = 0;
    while (pos < s.len) : (pos += 1) {
        const c = s[pos];
        if (quote != 0) {
            if (c == '\\') {
                pos += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '`') {
            quote = c;
            continue;
        }
        if (shape.shape == .parallelogram or shape.shape == .parallelogram_alt) {
            if (std.mem.startsWith(u8, s[pos..], "/]")) {
                return .{ .inner_start = inner_start, .inner_end = pos, .next = pos + 2 };
            }
            if (std.mem.startsWith(u8, s[pos..], "\\]")) {
                return .{ .inner_start = inner_start, .inner_end = pos, .next = pos + 2 };
            }
            continue;
        }
        if (std.mem.startsWith(u8, s[pos..], shape.close)) {
            return .{ .inner_start = inner_start, .inner_end = pos, .next = pos + shape.close.len };
        }
    }
    return null;
}

const Link = struct {
    next: usize,
    line: LineKind,
    start_marker: Arrow,
    end_marker: Arrow,
    label: ?[]const u8 = null,
};

/// One run of link characters (`--`, `-.`, `==`, `~~~`) and its optional end marker.
const LinkRun = struct { start: usize, line: LineKind, next: usize, end_marker: Arrow, run_len: usize };

fn matchLinkRun(s: []const u8, pos: usize) ?LinkRun {
    var i = pos;
    if (i >= s.len) return null;
    var line: LineKind = undefined;
    if (s[i] == '~') {
        const start = i;
        while (i < s.len and s[i] == '~') i += 1;
        if (i - start < 2) return null;
        return .{ .start = start, .line = .invisible, .next = i, .end_marker = .none, .run_len = @intCast(i - start) };
    }
    if (s[i] == '=') {
        line = .thick;
        const start = i;
        while (i < s.len and s[i] == '=') i += 1;
        if (i - start < 2) return null;
    } else if (s[i] == '-' or s[i] == '.') {
        const start = i;
        var has_dot = false;
        var has_dash = false;
        while (i < s.len and (s[i] == '-' or s[i] == '.')) : (i += 1) {
            if (s[i] == '.') has_dot = true;
            if (s[i] == '-') has_dash = true;
        }
        if (i - start < 2) return null;
        line = if (has_dot and has_dash) .dotted else if (has_dot) .dotted else .solid;
    } else {
        return null;
    }
    var end_marker: Arrow = .none;
    if (i < s.len) {
        end_marker = switch (s[i]) {
            '>' => .arrow,
            'o' => .circle,
            'x' => .cross,
            else => .none,
        };
        if (end_marker != .none) i += 1;
    }
    return .{ .start = pos, .line = line, .next = i, .end_marker = end_marker, .run_len = @intCast(i - pos) };
}

fn parseLink(s: []const u8, pos: usize) ?Link {
    var i = skipSpace(s, pos);
    var start_marker: Arrow = .none;
    if (i < s.len) {
        start_marker = switch (s[i]) {
            '<' => .arrow,
            'o' => .circle,
            'x' => .cross,
            else => .none,
        };
        if (start_marker != .none) i += 1;
    }
    const run = matchLinkRun(s, i) orelse return null;
    i = run.next;
    var line = run.line;
    var end_marker = run.end_marker;
    var label: ?[]const u8 = null;
    if (end_marker == .none and run.line != .invisible and run.run_len == 2 and run.line != .dotted) {
        // Label-before-arrow: `-- text -->`, `== text ===`. (A 3+ run is `---`, and a dotted
        // `-.` with no dot after it is `-.-`; neither carries a label.)
        if (i < s.len and isSpace(s[i])) {
            if (findClosingLink(s, i)) |close| {
                const text = std.mem.trim(u8, s[i..close.start], " \t");
                if (text.len > 0) {
                    label = text;
                    i = close.next;
                    line = close.line;
                    end_marker = close.end_marker;
                }
            }
        }
    }
    if (end_marker == .none and line == .dotted and run.run_len == 2 and i < s.len and isSpace(s[i])) {
        // `-. text .->`: the start run is `-.`; the closing run starts with `.`.
        if (findClosingLink(s, i)) |close| {
            const text = std.mem.trim(u8, s[i..close.start], " \t");
            if (text.len > 0) {
                label = text;
                i = close.next;
                line = close.line;
                end_marker = close.end_marker;
            }
        }
    }
    i = skipSpace(s, i);
    if (i < s.len and s[i] == '|') {
        const end = std.mem.indexOfScalarPos(u8, s, i + 1, '|') orelse return null;
        label = s[i + 1 .. end];
        i = end + 1;
    }
    return .{ .next = skipSpace(s, i), .line = line, .start_marker = start_marker, .end_marker = end_marker, .label = label };
}

fn findClosingLink(s: []const u8, from: usize) ?LinkRun {
    var i = from;
    while (i < s.len) : (i += 1) {
        // A closing run cannot start in the middle of a word: `---` in "a---b" is text, but
        // Mermaid only allows spaces around a link label.
        if (i > from and !isSpace(s[i - 1])) continue;
        if (matchLinkRun(s, i)) |run| {
            if (run.run_len >= 2 and (run.end_marker != .none or run.line == .solid or run.line == .dotted or run.line == .thick)) {
                // `-.` (no feature dot) is not a closing link; `-.-` and `.->` are.
                if (run.line == .dotted and run.end_marker == .none and !hasDot(s[i .. i + run.run_len])) continue;
                return run;
            }
        }
    }
    return null;
}

fn hasDot(s: []const u8) bool {
    for (s) |c| if (c == '.') return true;
    return false;
}

fn parseRankDir(dir: []const u8) RankDir {
    if (std.ascii.eqlIgnoreCase(dir, "BT")) return .bt;
    if (std.ascii.eqlIgnoreCase(dir, "LR")) return .lr;
    if (std.ascii.eqlIgnoreCase(dir, "RL")) return .rl;
    return .tb;
}

/// Mermaid diagram types this milestone doesn't draw: the fence falls back to its source.
fn isMermaidType(keyword: []const u8) bool {
    const types = [_][]const u8{
        "sequenceDiagram", "classDiagram", "classDiagram-v2", "stateDiagram",       "stateDiagram-v2",
        "erDiagram",       "journey",      "gantt",           "pie",                "gitGraph",
        "mindmap",         "timeline",     "quadrantChart",   "requirementDiagram", "C4Context",
        "C4Container",     "C4Component",  "C4Dynamic",       "C4Deployment",       "sankey-beta",
        "xychart-beta",    "block-beta",   "packet-beta",     "architecture-beta",  "radar-beta",
        "zenuml",
    };
    for (types) |name| if (std.mem.eql(u8, keyword, name)) return true;
    return false;
}

fn skipSpace(s: []const u8, pos: usize) usize {
    var i = pos;
    while (i < s.len and isSpace(s[i])) i += 1;
    return i;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isClassChar(c: u8) bool {
    return !isSpace(c) and c != ';' and c != ',' and c != ':';
}

/// An id: letters, digits, `_`, `.`, `-`, and Mermaid's other id characters, stopping before a
/// link operator, shape opener or class separator.
fn scanId(s: []const u8, pos: usize) usize {
    var i = pos;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (isSpace(c) or c == '[' or c == '(' or c == '{' or c == '}' or c == ')' or c == ']' or c == '&' or c == ';' or c == ':' or c == '|' or c == '>' or c == '<' or c == '"' or c == '`') break;
        if (c == '=') break;
        if (c == '-') {
            if (i + 1 < s.len and (s[i + 1] == '-' or s[i + 1] == '.' or s[i + 1] == '=' or s[i + 1] == '>')) break;
            continue;
        }
        if (c == '.') {
            if (i + 1 < s.len and (s[i + 1] == '-' or s[i + 1] == '>' or s[i + 1] == '.')) break;
            continue;
        }
    }
    return i;
}

const Decoded = struct { cp: u8, len: usize };

/// The HTML entities Mermaid's labels use (`&amp;`, `#quot;`, `&#35;`, `&#x22;`).
fn decodeEntity(s: []const u8) ?Decoded {
    const named = [_]struct { []const u8, u8 }{
        .{ "&amp;", '&' },   .{ "&lt;", '<' },   .{ "&gt;", '>' },   .{ "&quot;", '"' },
        .{ "&apos;", '\'' }, .{ "&nbsp;", ' ' }, .{ "#quot;", '"' }, .{ "#amp;", '&' },
        .{ "#lt;", '<' },    .{ "#gt;", '>' },   .{ "#35;", '#' },   .{ "#39;", '\'' },
    };
    for (named) |entry| {
        if (std.mem.startsWith(u8, s, entry[0])) return .{ .cp = entry[1], .len = @intCast(entry[0].len) };
    }
    if (std.mem.startsWith(u8, s, "&#")) {
        var i: usize = 2;
        var hex = false;
        if (i < s.len and (s[i] == 'x' or s[i] == 'X')) {
            hex = true;
            i += 1;
        }
        const start = i;
        while (i < s.len and (if (hex) std.ascii.isHex(s[i]) else std.ascii.isDigit(s[i]))) i += 1;
        if (i == start or i >= s.len or s[i] != ';') return null;
        const value = std.fmt.parseInt(u21, s[start..i], if (hex) 16 else 10) catch return null;
        if (value > 0x7f) return null; // Labels are copied byte by byte here; non-ASCII entities
        return .{ .cp = @intCast(value), .len = i + 1 };
    }
    return null;
}

/// `stroke-dasharray`: a comma/space list; `0`/`none` is a solid line, else dashed with the
/// first number as the dash length (3 px when no number is given).
fn parseDash(value: []const u8) struct { dashed: bool, len: ?f32 } {
    if (value.len == 0 or std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "none")) return .{ .dashed = false, .len = null };
    const first = std.mem.trim(u8, value[0..(std.mem.indexOfAny(u8, value, " ,\t") orelse value.len)], " \t");
    const length = std.fmt.parseFloat(f32, first) catch 0;
    if (length <= 0) return .{ .dashed = false, .len = null };
    return .{ .dashed = true, .len = length };
}

/// A CSS opacity value (0..1): the multiplier as an 8-bit alpha.
fn parseOpacity(value: []const u8) ?u8 {
    const parsed = std.fmt.parseFloat(f64, value) catch return null;
    if (std.math.isNan(parsed)) return null;
    const clamped = std.math.clamp(parsed, 0, 1);
    return @intFromFloat(@round(clamped * 255));
}

/// A colour: `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, `rgb(r,g,b)`, or the CSS names Mermaid's
/// examples use. `none`/`transparent` are fully transparent; an unknown value is no override.
pub fn parseColor(raw: []const u8) ?Rgba8 {
    const s = std.mem.trim(u8, raw, " \t;");
    if (std.mem.eql(u8, s, "none") or std.mem.eql(u8, s, "transparent")) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    if (s.len > 1 and s[0] == '#') {
        const digits = s[1..];
        const hex_parse = struct {
            fn hex(d: []const u8) ?u8 {
                return std.fmt.parseInt(u8, d, 16) catch null;
            }
        };
        switch (digits.len) {
            3 => {
                const r = hex_parse.hex(digits[0..1]) orelse return null;
                const g = hex_parse.hex(digits[1..2]) orelse return null;
                const b = hex_parse.hex(digits[2..3]) orelse return null;
                return .{ .r = r * 17, .g = g * 17, .b = b * 17 };
            },
            4 => {
                const r = hex_parse.hex(digits[0..1]) orelse return null;
                const g = hex_parse.hex(digits[1..2]) orelse return null;
                const b = hex_parse.hex(digits[2..3]) orelse return null;
                const a = hex_parse.hex(digits[3..4]) orelse return null;
                return .{ .r = r * 17, .g = g * 17, .b = b * 17, .a = a * 17 };
            },
            6, 8 => {
                const r = hex_parse.hex(digits[0..2]) orelse return null;
                const g = hex_parse.hex(digits[2..4]) orelse return null;
                const b = hex_parse.hex(digits[4..6]) orelse return null;
                const a = if (digits.len == 8) hex_parse.hex(digits[6..8]) orelse return null else 255;
                return .{ .r = r, .g = g, .b = b, .a = a };
            },
            else => return null,
        }
    }
    if ((std.mem.startsWith(u8, s, "rgb(") or std.mem.startsWith(u8, s, "rgba(")) and s[s.len - 1] == ')') {
        const is_rgba = std.mem.startsWith(u8, s, "rgba(");
        const start: usize = if (is_rgba) 5 else 4;
        var it = std.mem.splitScalar(u8, s[start .. s.len - 1], ',');
        var values: [4]u8 = undefined;
        var count: usize = 0;
        const expected: usize = if (is_rgba) 4 else 3;
        while (it.next()) |part| {
            if (count == expected) return null;
            const trimmed = std.mem.trim(u8, part, " \t");
            if (is_rgba and count == 3) {
                const alpha = std.fmt.parseFloat(f64, trimmed) catch return null;
                const scaled = if (alpha <= 1.0) alpha * 255.0 else alpha;
                values[3] = @intFromFloat(@min(@max(std.math.round(scaled), 0.0), 255.0));
            } else {
                values[count] = std.fmt.parseInt(u8, trimmed, 10) catch return null;
            }
            count += 1;
        }
        if (count != expected) return null;
        return .{ .r = values[0], .g = values[1], .b = values[2], .a = if (is_rgba) values[3] else 255 };
    }
    const named = [_]struct { []const u8, Rgba8 }{
        .{ "black", .{ .r = 0, .g = 0, .b = 0 } },
        .{ "white", .{ .r = 255, .g = 255, .b = 255 } },
        .{ "red", .{ .r = 255, .g = 0, .b = 0 } },
        .{ "green", .{ .r = 0, .g = 128, .b = 0 } },
        .{ "blue", .{ .r = 0, .g = 0, .b = 255 } },
        .{ "yellow", .{ .r = 255, .g = 255, .b = 0 } },
        .{ "orange", .{ .r = 255, .g = 165, .b = 0 } },
        .{ "purple", .{ .r = 128, .g = 0, .b = 128 } },
        .{ "gray", .{ .r = 128, .g = 128, .b = 128 } },
        .{ "grey", .{ .r = 128, .g = 128, .b = 128 } },
        .{ "lightgray", .{ .r = 211, .g = 211, .b = 211 } },
        .{ "lightgrey", .{ .r = 211, .g = 211, .b = 211 } },
        .{ "darkgray", .{ .r = 169, .g = 169, .b = 169 } },
        .{ "darkgrey", .{ .r = 169, .g = 169, .b = 169 } },
        .{ "lightblue", .{ .r = 173, .g = 216, .b = 230 } },
        .{ "lightgreen", .{ .r = 144, .g = 238, .b = 144 } },
    };
    for (named) |entry| if (std.ascii.eqlIgnoreCase(s, entry[0])) return entry[1];
    return null;
}

test "parser: flowchart header, nodes and labels" {
    var nodes: [32]Node = undefined;
    var edges: [32]Edge = undefined;
    var text: [4096]u8 = undefined;
    var class_defs: [8]ClassDef = undefined;
    var node_styles: [8]NodeStyle = undefined;
    var link_styles: [8]LinkStyle = undefined;
    const graph = try parse(
        "flowchart TD\n A[Start] --> B{Is it?}\n B -->|Yes| C((Done))\n",
        .{ .nodes = &nodes, .edges = &edges, .text = &text, .class_defs = &class_defs, .node_styles = &node_styles, .link_styles = &link_styles },
    );
    try std.testing.expectEqual(RankDir.tb, graph.rankdir);
    try std.testing.expectEqual(@as(usize, 3), graph.nodes.len);
    try std.testing.expectEqual(@as(usize, 2), graph.edges.len);
    try std.testing.expectEqualStrings("A", graph.text[graph.nodes[0].id.start..][0..graph.nodes[0].id.len]);
    try std.testing.expectEqualStrings("Start", graph.text[graph.nodes[0].label.start..][0..graph.nodes[0].label.len]);
    try std.testing.expectEqual(Shape.rect, graph.nodes[0].shape);
    try std.testing.expectEqual(Shape.diamond, graph.nodes[1].shape);
    try std.testing.expectEqual(Shape.circle, graph.nodes[2].shape);
    try std.testing.expectEqualStrings("Yes", graph.text[graph.edges[1].label.start..][0..graph.edges[1].label.len]);
    try std.testing.expectEqual(Arrow.arrow, graph.edges[1].end_marker);
}

test "parser: edge forms, shapes and chaining" {
    var nodes: [32]Node = undefined;
    var edges: [32]Edge = undefined;
    var text: [4096]u8 = undefined;
    var class_defs: [8]ClassDef = undefined;
    var node_styles: [8]NodeStyle = undefined;
    var link_styles: [8]LinkStyle = undefined;
    const graph = try parse(
        "graph LR\n" ++
            "  A & B --> C & D\n" ++
            "  A -. text .-> E\n" ++
            "  B == thick ==> F\n" ++
            "  C --o G\n" ++
            "  D --x H\n" ++
            "  E <--> I\n" ++
            "  F --- J\n" ++
            "  G ~~~ K\n" ++
            "  H[(DB)] --> L([stadium])\n" ++
            "  I{{Hex}} --> M[[sub]]\n" ++
            "  J[/para/] --> N[\\alt\\]\n" ++
            "  K[/trap\\] --> O[\\trap2/]\n" ++
            "  L(((double))) --> P>asym]\n",
        .{ .nodes = &nodes, .edges = &edges, .text = &text, .class_defs = &class_defs, .node_styles = &node_styles, .link_styles = &link_styles },
    );
    try std.testing.expectEqual(RankDir.lr, graph.rankdir);
    try std.testing.expectEqual(@as(usize, 16), graph.edges.len);
    try std.testing.expectEqual(LineKind.dotted, graph.edges[4].line);
    try std.testing.expectEqualStrings("text", graph.text[graph.edges[4].label.start..][0..graph.edges[4].label.len]);
    try std.testing.expectEqual(LineKind.thick, graph.edges[5].line);
    try std.testing.expectEqual(Arrow.circle, graph.edges[6].end_marker);
    try std.testing.expectEqual(Arrow.cross, graph.edges[7].end_marker);
    try std.testing.expectEqual(Arrow.arrow, graph.edges[8].start_marker);
    try std.testing.expectEqual(LineKind.invisible, graph.edges[10].line);
    try std.testing.expectEqual(Shape.cylinder, graph.nodes[7].shape);
    try std.testing.expectEqual(Shape.hexagon, graph.nodes[8].shape);
    try std.testing.expectEqual(Shape.subroutine, graph.nodes[12].shape);
    try std.testing.expectEqual(Shape.parallelogram, graph.nodes[9].shape);
    try std.testing.expectEqual(Shape.parallelogram_alt, graph.nodes[13].shape);
    try std.testing.expectEqual(Shape.trapezoid, graph.nodes[10].shape);
    try std.testing.expectEqual(Shape.trapezoid_alt, graph.nodes[14].shape);
    try std.testing.expectEqual(Shape.double_circle, graph.nodes[11].shape);
    try std.testing.expectEqual(Shape.asymmetric, graph.nodes[15].shape);
}

test "parser: classDef, class and styles" {
    var nodes: [16]Node = undefined;
    var edges: [16]Edge = undefined;
    var text: [4096]u8 = undefined;
    var class_defs: [8]ClassDef = undefined;
    var node_styles: [8]NodeStyle = undefined;
    var link_styles: [8]LinkStyle = undefined;
    const graph = try parse(
        "flowchart TD\n" ++
            "A[Alarm]:::warn --> B\n" ++
            "classDef warn fill:#f96,stroke:#333,stroke-width:4px,color:#fff\n" ++
            "class B warn\n" ++
            "style A fill:#0f0,stroke:#00f\n" ++
            "linkStyle 0 stroke:#f00,stroke-dasharray:5 5\n",
        .{ .nodes = &nodes, .edges = &edges, .text = &text, .class_defs = &class_defs, .node_styles = &node_styles, .link_styles = &link_styles },
    );
    try std.testing.expectEqual(@as(u8, 0), graph.nodes[0].style.fill.?.r);
    try std.testing.expectEqual(@as(u8, 0xff), graph.nodes[0].style.fill.?.g);
    try std.testing.expectEqual(@as(u8, 0), graph.nodes[0].style.stroke.?.r);
    try std.testing.expectEqual(@as(u8, 0xff), graph.nodes[0].style.stroke.?.b);
    try std.testing.expectEqual(@as(u16, 4), @as(u16, @intFromFloat(graph.nodes[0].style.stroke_width.?)));
    try std.testing.expectEqual(@as(u8, 0xff), graph.nodes[0].style.color.?.r);
    try std.testing.expectEqual(@as(u8, 0xff), graph.nodes[0].style.color.?.g);
    try std.testing.expectEqual(@as(u8, 0xff), graph.nodes[1].style.fill.?.r);
    try std.testing.expectEqual(@as(u8, 0x99), graph.nodes[1].style.fill.?.g);
    try std.testing.expectEqual(@as(u8, 0xff), graph.edges[0].style.stroke.?.r);
    try std.testing.expectEqual(true, graph.edges[0].style.dashed.?);
}

test "parser: unsupported diagrams and garbage never crash" {
    var nodes: [16]Node = undefined;
    var edges: [16]Edge = undefined;
    var text: [4096]u8 = undefined;
    var class_defs: [8]ClassDef = undefined;
    var node_styles: [8]NodeStyle = undefined;
    var link_styles: [8]LinkStyle = undefined;
    var cluster_styles: [8]ClusterStyle = undefined;
    var clusters: [8]Cluster = undefined;
    var cluster_close_order: [8]u32 = undefined;
    const scratch: Scratch = .{
        .nodes = &nodes,
        .edges = &edges,
        .text = &text,
        .class_defs = &class_defs,
        .node_styles = &node_styles,
        .cluster_styles = &cluster_styles,
        .link_styles = &link_styles,
        .clusters = &clusters,
        .cluster_close_order = &cluster_close_order,
    };
    try std.testing.expectError(error.Unsupported, parse("sequenceDiagram\nA->>B: hi", scratch));
    try std.testing.expectError(error.Syntax, parse("not a diagram", scratch));
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var buffer: [512]u8 = undefined;
    for (0..2000) |_| {
        const len = random.intRangeAtMost(usize, 0, 512);
        random.bytes(buffer[0..len]);
        _ = parse(buffer[0..len], scratch) catch {};
    }
}
