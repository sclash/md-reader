//! Mermaid state diagrams, v2 (DESIGN §13, M8 task 8c): `[*]` start/end pseudo-states, states
//! with descriptions, `-->` transitions with labels, and left/right notes. Composite states,
//! forks/choices and `--` dividers need the compound layout of 8d and are `error.Unsupported`.
//! Mermaid 12's classic geometry: a 120 px minimum label box, 8 px padding, radius 5, 14 px
//! pseudo-state circles and 50 px node/rank spacing.
const std = @import("std");
const limits = @import("limits");
const parser = @import("parser.zig");
const layered = @import("layered.zig");
const primitive = @import("primitive.zig");
const scan = @import("scan.zig");
const scene = @import("scene.zig");

const assert = std.debug.assert;
const none = std.math.maxInt(u32);

pub const Error = error{ Unsupported, Syntax, TooComplex };
pub const TextRef = parser.TextRef;
pub const Style = parser.Style;
pub const LabelBox = layered.LabelBox;

pub const metrics = struct {
    pub const font_css_px: f64 = 16;
    pub const line_height: f64 = 1.5;
    pub const min_width: f64 = 120;
    pub const padding: f64 = 8;
    pub const radius: f64 = 5;
    pub const pseudo_size: f64 = 14;
    pub const end_inner_size: f64 = 5;
    pub const note_padding: f64 = 15;
    pub const note_gap: f64 = 25;
    pub const stroke_width: f64 = 1;
};

pub const Kind = enum(u8) { normal, start, end };
pub const Position = enum(u8) { left, right };
pub const LabelKind = enum(u8) { state, transition, note };

pub const Label = struct { text: TextRef, kind: LabelKind };
pub const Transition = struct { from: u32, to: u32, label: u32 = none };
pub const Note = struct { state: u32, position: Position, label: u32 };

pub const StateNode = struct {
    id: TextRef,
    label: u32 = none,
    kind: Kind = .normal,
    style: Style = .{},
    classes: [4]TextRef = .{ .{}, .{}, .{}, .{} },
    class_count: u8 = 0,
};

pub const Model = struct {
    direction: parser.RankDir = .tb,
    states: []const StateNode = &.{},
    transitions: []const Transition = &.{},
    notes: []const Note = &.{},
    labels: []const Label = &.{},
    text: []const u8 = &.{},
};

pub const ClassDef = struct { name: TextRef, style: Style };

pub const Scratch = struct {
    states: []StateNode,
    transitions: []Transition,
    notes: []Note,
    labels: []Label,
    text: []u8,
    class_defs: []ClassDef,
    label_boxes: []LabelBox,
    node_sizes: []LabelBox,
    edge_boxes: []LabelBox,
    layout_nodes: []parser.Node,
    layout_edges: []parser.Edge,
    edge_specs: []primitive.EdgeSpec,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        var scratch: Scratch = undefined;
        scratch.states = try allocator.alloc(StateNode, limits.diagram_struct_nodes_max);
        errdefer allocator.free(scratch.states);
        scratch.transitions = try allocator.alloc(Transition, limits.diagram_struct_edges_max);
        errdefer allocator.free(scratch.transitions);
        scratch.notes = try allocator.alloc(Note, limits.diagram_struct_notes_max);
        errdefer allocator.free(scratch.notes);
        scratch.labels = try allocator.alloc(Label, limits.diagram_struct_labels_max);
        errdefer allocator.free(scratch.labels);
        scratch.text = try allocator.alloc(u8, limits.diagram_text_bytes_max);
        errdefer allocator.free(scratch.text);
        scratch.class_defs = try allocator.alloc(ClassDef, limits.diagram_classes_max);
        errdefer allocator.free(scratch.class_defs);
        scratch.label_boxes = try allocator.alloc(LabelBox, limits.diagram_struct_labels_max);
        errdefer allocator.free(scratch.label_boxes);
        scratch.node_sizes = try allocator.alloc(LabelBox, limits.diagram_struct_nodes_max);
        errdefer allocator.free(scratch.node_sizes);
        scratch.edge_boxes = try allocator.alloc(LabelBox, limits.diagram_struct_edges_max);
        errdefer allocator.free(scratch.edge_boxes);
        scratch.layout_nodes = try allocator.alloc(parser.Node, limits.diagram_struct_nodes_max);
        errdefer allocator.free(scratch.layout_nodes);
        scratch.layout_edges = try allocator.alloc(parser.Edge, limits.diagram_struct_edges_max);
        errdefer allocator.free(scratch.layout_edges);
        scratch.edge_specs = try allocator.alloc(primitive.EdgeSpec, limits.diagram_struct_edges_max);
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.states);
        allocator.free(scratch.transitions);
        allocator.free(scratch.notes);
        allocator.free(scratch.labels);
        allocator.free(scratch.text);
        allocator.free(scratch.class_defs);
        allocator.free(scratch.label_boxes);
        allocator.free(scratch.node_sizes);
        allocator.free(scratch.edge_boxes);
        allocator.free(scratch.layout_nodes);
        allocator.free(scratch.layout_edges);
        allocator.free(scratch.edge_specs);
        scratch.* = undefined;
    }
};

const Parser = struct {
    pool: scan.Pool,
    states: []StateNode,
    state_count: u32 = 0,
    transitions: []Transition,
    transition_count: u32 = 0,
    notes: []Note,
    note_count: u32 = 0,
    labels: []Label,
    label_count: u32 = 0,
    class_defs: []ClassDef,
    class_def_count: u32 = 0,
    direction: parser.RankDir = .tb,
    header_seen: bool = false,
    open_note: ?struct { state: u32, position: Position } = null,
    note_buffer: [limits.diagram_label_bytes_max]u8 = undefined,
    note_len: usize = 0,

    fn addLabel(p: *Parser, kind: LabelKind, raw: []const u8) Error!u32 {
        if (p.label_count == p.labels.len) return error.TooComplex;
        const ref = p.pool.append(raw, true) catch return error.TooComplex;
        p.labels[p.label_count] = .{ .text = ref, .kind = kind };
        p.label_count += 1;
        return p.label_count - 1;
    }

    fn findState(p: *const Parser, id: []const u8) ?u32 {
        for (p.states[0..p.state_count], 0..) |state, index| {
            if (std.mem.eql(u8, p.pool.slice(state.id), id)) return @intCast(index);
        }
        return null;
    }

    fn appendState(p: *Parser, id: []const u8, kind: Kind) Error!u32 {
        if (p.state_count == p.states.len or p.label_count == p.labels.len) return error.TooComplex;
        const key = p.pool.append(id, true) catch return error.TooComplex;
        p.states[p.state_count] = .{ .id = key, .kind = kind };
        if (kind == .normal) {
            p.states[p.state_count].label = try p.addLabel(.state, id);
        }
        p.state_count += 1;
        return p.state_count - 1;
    }

    fn ensureState(p: *Parser, raw: []const u8, kind: Kind) Error!u32 {
        const id = std.mem.trim(u8, raw, " \t\"`");
        if (id.len == 0) return error.Syntax;
        if (p.findState(id)) |existing| {
            if (kind != .normal and p.states[existing].kind == .normal) return error.Syntax;
            return existing;
        }
        return p.appendState(id, kind);
    }

    fn startState(p: *Parser) Error!u32 {
        return p.ensureState("[*]start", .start);
    }

    fn endState(p: *Parser) Error!u32 {
        return p.ensureState("[*]end", .end);
    }

    fn parseEndpoint(p: *Parser, raw: []const u8, source: bool) Error!u32 {
        const id = std.mem.trim(u8, raw, " \t");
        if (id.len == 0) return error.Syntax;
        if (std.mem.eql(u8, id, "[*]")) return if (source) p.startState() else p.endState();
        return p.ensureState(id, .normal);
    }

    fn setDescription(p: *Parser, state: u32, raw: []const u8) Error!void {
        const text = std.mem.trim(u8, raw, " \t\r");
        if (text.len == 0) return error.Syntax;
        if (p.states[state].kind != .normal) return error.Syntax;
        p.states[state].label = try p.addLabel(.state, text);
    }

    fn parseStateStatement(p: *Parser, s: []const u8) Error!void {
        var i = scan.skipSpace(s, 0);
        if (i < s.len and (s[i] == '"' or s[i] == '`')) {
            const q = scan.quoted(s, i) orelse return error.Syntax;
            i = scan.skipSpace(s, q.next);
            if (!std.mem.startsWith(u8, s[i..], "as ")) return error.Unsupported;
            const id = std.mem.trim(u8, s[i + 3 ..], " \t");
            if (id.len == 0) return error.Syntax;
            const state = try p.ensureState(id, .normal);
            p.states[state].label = try p.addLabel(.state, q.text);
            return;
        }
        const id = scan.word(s, i);
        if (id.text.len == 0) return error.Syntax;
        if (std.mem.indexOfScalar(u8, id.text, '~') != null) return error.Unsupported;
        const rest = scan.skipSpace(s, id.next);
        if (rest < s.len) {
            if (s[rest] == '{' or std.mem.startsWith(u8, s[rest..], "<<")) return error.Unsupported;
            return error.Syntax;
        }
        _ = try p.ensureState(id.text, .normal);
    }

    fn parseNote(p: *Parser, s: []const u8) Error!void {
        var i = scan.skipSpace(s, 0);
        var position: Position = .right;
        if (std.mem.startsWith(u8, s[i..], "left of ")) {
            position = .left;
            i += 8;
        } else if (std.mem.startsWith(u8, s[i..], "right of ")) {
            position = .right;
            i += 9;
        } else {
            return error.Unsupported;
        }
        const target = scan.word(s, i);
        if (target.text.len == 0) return error.Syntax;
        if (std.mem.eql(u8, target.text, "[*]")) return error.Unsupported;
        const state = try p.ensureState(target.text, .normal);
        i = scan.skipSpace(s, target.next);
        if (i < s.len and s[i] == ':') {
            const text = std.mem.trim(u8, s[i + 1 ..], " \t");
            if (p.note_count == p.notes.len) return error.TooComplex;
            p.notes[p.note_count] = .{ .state = state, .position = position, .label = try p.addLabel(.note, text) };
            p.note_count += 1;
            return;
        }
        // A multi-line note: the following lines are gathered until `end note`.
        p.open_note = .{ .state = state, .position = position };
        p.note_len = 0;
    }

    fn closeNote(p: *Parser) Error!void {
        const open = p.open_note orelse return error.Syntax;
        if (p.note_count == p.notes.len) return error.TooComplex;
        p.notes[p.note_count] = .{
            .state = open.state,
            .position = open.position,
            .label = try p.addLabel(.note, p.note_buffer[0..p.note_len]),
        };
        p.note_count += 1;
        p.open_note = null;
        p.note_len = 0;
    }

    fn parseRelation(p: *Parser, s: []const u8) Error!bool {
        const arrow = std.mem.indexOf(u8, s, "-->") orelse return false;
        const left = std.mem.trim(u8, s[0..arrow], " \t");
        var right = std.mem.trim(u8, s[arrow + 3 ..], " \t");
        var label: u32 = none;
        if (scan.firstColon(right)) |parts| {
            right = std.mem.trim(u8, parts.left, " \t");
            label = try p.addLabel(.transition, parts.right);
        }
        const from = try p.parseEndpoint(left, true);
        const to = try p.parseEndpoint(right, false);
        if (p.transition_count == p.transitions.len) return error.TooComplex;
        p.transitions[p.transition_count] = .{ .from = from, .to = to, .label = label };
        p.transition_count += 1;
        return true;
    }

    fn parseClassDef(p: *Parser, s: []const u8) Error!void {
        const name = scan.word(s, 0);
        if (name.text.len == 0 or p.class_def_count == p.class_defs.len) return error.TooComplex;
        p.class_defs[p.class_def_count] = .{
            .name = p.pool.append(name.text, false) catch return error.TooComplex,
            .style = parser.parseStyleList(s[name.next..]) catch return error.Syntax,
        };
        p.class_def_count += 1;
    }

    fn parseClassAssign(p: *Parser, s: []const u8) Error!void {
        const names = scan.word(s, 0);
        const css = scan.word(s, names.next);
        if (names.text.len == 0 or css.text.len == 0) return error.Syntax;
        var it = std.mem.splitScalar(u8, names.text, ',');
        while (it.next()) |raw| {
            const id = std.mem.trim(u8, raw, " \t\"`");
            if (id.len == 0) continue;
            const state = try p.ensureState(id, .normal);
            if (p.states[state].class_count == p.states[state].classes.len) return error.TooComplex;
            p.states[state].classes[p.states[state].class_count] = p.pool.append(css.text, true) catch return error.TooComplex;
            p.states[state].class_count += 1;
        }
    }

    fn parseStyle(p: *Parser, s: []const u8) Error!void {
        const names = scan.word(s, 0);
        if (names.text.len == 0) return error.Syntax;
        const style = parser.parseStyleList(s[names.next..]) catch return error.Syntax;
        var it = std.mem.splitScalar(u8, names.text, ',');
        while (it.next()) |raw| {
            const id = std.mem.trim(u8, raw, " \t");
            if (id.len == 0) continue;
            const state = try p.ensureState(id, .normal);
            p.states[state].style = p.states[state].style.merge(style);
        }
    }

    fn resolveStyles(p: *Parser) void {
        for (p.states[0..p.state_count]) |*state| {
            for (state.classes[0..state.class_count]) |name| {
                for (p.class_defs[0..p.class_def_count]) |def| {
                    if (!std.mem.eql(u8, p.pool.slice(name), p.pool.slice(def.name))) continue;
                    state.style = state.style.merge(def.style);
                }
            }
        }
    }
};

/// Parses one `stateDiagram-v2`. Composite states, forks/choices and dividers are
/// `error.Unsupported` (8d's compound layout); the document shows the fence as source.
pub fn parse(source: []const u8, scratch: Scratch) Error!Model {
    var p: Parser = .{
        .pool = .{ .buf = scratch.text },
        .states = scratch.states,
        .transitions = scratch.transitions,
        .notes = scratch.notes,
        .labels = scratch.labels,
        .class_defs = scratch.class_defs,
    };
    var offset: usize = 0;
    while (offset < source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, offset, '\n') orelse source.len;
        const raw_line = source[offset..end];
        offset = end + 1;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or scan.isComment(line)) continue;
        if (!p.header_seen) {
            if (!std.mem.eql(u8, line, "stateDiagram-v2") and !std.mem.eql(u8, line, "stateDiagram")) return error.Unsupported;
            p.header_seen = true;
            continue;
        }
        if (p.open_note != null) {
            if (std.mem.eql(u8, line, "end note")) {
                try p.closeNote();
                continue;
            }
            // Append one line, separated by a space (Mermaid's markdown note text).
            var writable: scan.Builder = .{ .buf = p.note_buffer[0..], .len = p.note_len };
            if (writable.len > 0) writable.write(" ") catch return error.TooComplex;
            writable.write(line) catch return error.TooComplex;
            p.note_len = writable.len;
            continue;
        }
        if (std.mem.startsWith(u8, line, "direction ")) {
            const dir = std.mem.trim(u8, line[10..], " \t");
            if (std.mem.eql(u8, dir, "TB")) p.direction = .tb else if (std.mem.eql(u8, dir, "BT")) p.direction = .bt else if (std.mem.eql(u8, dir, "LR")) p.direction = .lr else if (std.mem.eql(u8, dir, "RL")) p.direction = .rl else return error.Syntax;
            continue;
        }
        if (std.mem.startsWith(u8, line, "state ")) {
            try p.parseStateStatement(line[6..]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "note ")) {
            try p.parseNote(line[5..]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "classDef ")) {
            try p.parseClassDef(line[9..]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "class ")) {
            try p.parseClassAssign(line[6..]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "style ")) {
            try p.parseStyle(line[6..]);
            continue;
        }
        if (std.mem.eql(u8, line, "--") or std.mem.eql(u8, line, "-")) return error.Unsupported;
        if (try p.parseRelation(line)) continue;
        if (scan.firstColon(line)) |parts| {
            const id = std.mem.trim(u8, parts.left, " \t");
            if (id.len > 0 and std.mem.indexOfScalar(u8, id, ' ') == null and std.mem.indexOfScalar(u8, id, '[') == null) {
                const state = try p.ensureState(id, .normal);
                try p.setDescription(state, parts.right);
                continue;
            }
        }
        return error.Unsupported;
    }
    if (!p.header_seen or p.open_note != null) return error.Syntax;
    if (p.state_count == 0) return error.Unsupported;
    p.resolveStyles();
    return .{
        .direction = p.direction,
        .states = p.states[0..p.state_count],
        .transitions = p.transitions[0..p.transition_count],
        .notes = p.notes[0..p.note_count],
        .labels = p.labels[0..p.label_count],
        .text = p.pool.buf[0..p.pool.len],
    };
}

fn addArrow(scratch: *primitive.Scratch, tip: primitive.Point, toward_node: primitive.Point) Error!void {
    const rotation: f32 = @floatCast(std.math.atan2(toward_node.y, toward_node.x));
    try scratch.addBox(.{
        .x = tip.x - toward_node.x * 5 - 5,
        .y = tip.y - toward_node.y * 5 - 6,
        .width = 10,
        .height = 12,
        .rotation = rotation,
        .shape = .triangle,
        .fill = .edge,
    });
}

/// Lays out a state diagram: state boxes through dagre, then transitions, labels, pseudo-state
/// circles and the manually placed left/right notes.
pub fn layout(
    model: Model,
    label_boxes: []const LabelBox,
    scratch: *Scratch,
    prim: *primitive.Scratch,
    scene_scratch: *scene.Scratch,
    layered_scratch: *layered.Scratch,
) Error!primitive.Scene {
    assert(label_boxes.len == model.labels.len);
    if (model.states.len > scratch.node_sizes.len or model.transitions.len > scratch.edge_boxes.len) return error.TooComplex;
    prim.reset();
    for (model.states, 0..) |state, index| {
        const box = if (state.label != none) label_boxes[state.label] else LabelBox{};
        scratch.node_sizes[index] = switch (state.kind) {
            .start, .end => .{ .width = metrics.pseudo_size, .height = metrics.pseudo_size },
            .normal => .{
                .width = @max(box.width, metrics.min_width) + 2 * metrics.padding,
                .height = box.height + 2 * metrics.padding,
            },
        };
    }
    for (model.transitions, 0..) |transition, index| {
        scratch.edge_specs[index] = .{ .from = transition.from, .to = transition.to };
        scratch.edge_boxes[index] = if (transition.label != none) label_boxes[transition.label] else .{};
    }
    const result = primitive.runLayered(
        scratch.node_sizes[0..model.states.len],
        scratch.edge_specs[0..model.transitions.len],
        scratch.edge_boxes[0..model.transitions.len],
        .{ .rankdir = model.direction, .node_spacing = 50, .rank_spacing = 50, .margin = 8 },
        scratch.layout_nodes,
        scratch.layout_edges,
        layered_scratch,
    ) catch return error.TooComplex;
    // Edges first: Mermaid paints transitions below the state boxes.
    for (model.transitions, 0..) |transition, index| {
        const routed = result.edges[index];
        const from = result.nodes[transition.from];
        const to = result.nodes[transition.to];
        const raw = result.points[routed.points_start..][0..routed.points_len];
        var route_len: u32 = 0;
        if (transition.from == transition.to) {
            for (raw) |point| {
                if (route_len == scene_scratch.route.len) return error.TooComplex;
                scene_scratch.route[route_len] = point;
                route_len += 1;
            }
        } else {
            const start_toward = if (raw.len > 0) raw[0] else primitive.Point{ .x = to.x, .y = to.y };
            const end_toward = if (raw.len > 0) raw[raw.len - 1] else primitive.Point{ .x = from.x, .y = from.y };
            const from_circle = model.states[transition.from].kind != .normal;
            const to_circle = model.states[transition.to].kind != .normal;
            const start = if (from_circle) primitive.clipCircle(.{ .x = from.x, .y = from.y }, from.width / 2, start_toward) else primitive.clipRect(from.x, from.y, from.width, from.height, start_toward);
            const end = if (to_circle) primitive.clipCircle(.{ .x = to.x, .y = to.y }, to.width / 2, end_toward) else primitive.clipRect(to.x, to.y, to.width, to.height, end_toward);
            scene_scratch.route[0] = start;
            route_len = 1;
            for (raw) |point| {
                if (route_len == scene_scratch.route.len) return error.TooComplex;
                scene_scratch.route[route_len] = point;
                route_len += 1;
            }
            if (route_len == scene_scratch.route.len) return error.TooComplex;
            scene_scratch.route[route_len] = end;
            route_len += 1;
        }
        scene_scratch.point_len = 0;
        scene.flattenRoute(scene_scratch.points, &scene_scratch.point_len, scene_scratch.route[0..route_len]) catch return error.TooComplex;
        const points = scene_scratch.points[0..scene_scratch.point_len];
        try primitive.addPolyline(prim, points, metrics.stroke_width, 0, .edge, null);
        if (points.len >= 2) {
            const dx = points[points.len - 1].x - points[points.len - 2].x;
            const dy = points[points.len - 1].y - points[points.len - 2].y;
            const len = @sqrt(dx * dx + dy * dy);
            // The tip points into the target: from the previous sample toward the endpoint.
            const toward = if (len > 0) primitive.Point{ .x = dx / len, .y = dy / len } else primitive.Point{ .x = 0, .y = 1 };
            try addArrow(prim, points[points.len - 1], toward);
        }
        if (transition.label != none) {
            try prim.addText(.{
                .text = model.labels[transition.label].text,
                .x = routed.label_x,
                .y = routed.label_y,
                .width = routed.label_width,
                .height = routed.label_height,
                .paint = .text,
                .background = .edge_label_bg,
            });
        }
    }
    // State boxes and pseudo-states.
    for (model.states, 0..) |state, index| {
        const placed = result.nodes[index];
        switch (state.kind) {
            .start => try prim.addBox(.{
                .x = placed.x - 7,
                .y = placed.y - 7,
                .width = 14,
                .height = 14,
                .shape = .ellipse,
                .fill = .start_fill,
            }),
            .end => {
                try prim.addBox(.{
                    .x = placed.x - 7,
                    .y = placed.y - 7,
                    .width = 14,
                    .height = 14,
                    .shape = .ellipse,
                    .fill = .node_fill,
                    .border = .end_ring,
                    .border_width = 1.5,
                });
                try prim.addBox(.{
                    .x = placed.x - metrics.end_inner_size / 2,
                    .y = placed.y - metrics.end_inner_size / 2,
                    .width = metrics.end_inner_size,
                    .height = metrics.end_inner_size,
                    .shape = .ellipse,
                    .fill = .end_inner,
                });
            },
            .normal => {
                const fill = state.style.fill;
                const stroke = state.style.stroke;
                const color = state.style.color;
                const dashed = state.style.dashed orelse false;
                const border_width = if (state.style.stroke_width) |width| width else metrics.stroke_width;
                const stroke_color = if (stroke) |c| c.withAlpha(state.style.stroke_alpha orelse 255) else null;
                try prim.addBox(.{
                    .x = placed.x - placed.width / 2,
                    .y = placed.y - placed.height / 2,
                    .width = placed.width,
                    .height = placed.height,
                    .radius = metrics.radius,
                    .fill = .node_fill,
                    .fill_color = fill,
                    .fill_alpha = state.style.fill_alpha orelse 255,
                    .border = .node_stroke,
                    .border_color = stroke,
                    .border_alpha = state.style.stroke_alpha orelse 255,
                    .border_width = if (dashed) 0 else border_width,
                });
                if (dashed) {
                    const left = placed.x - placed.width / 2;
                    const top = placed.y - placed.height / 2;
                    const dash_len = state.style.dash_len orelse 3.0;
                    const corners = [_]primitive.Point{
                        .{ .x = left, .y = top },
                        .{ .x = left + placed.width, .y = top },
                        .{ .x = left + placed.width, .y = top + placed.height },
                        .{ .x = left, .y = top + placed.height },
                    };
                    for (corners, 0..) |corner, corner_index| {
                        try prim.addLine(.{ .a = corner, .b = corners[(corner_index + 1) % corners.len], .width = border_width, .paint = .node_stroke, .color = stroke_color, .dash = dash_len });
                    }
                }
                if (state.label != none) {
                    const box = label_boxes[state.label];
                    try prim.addText(.{
                        .text = model.labels[state.label].text,
                        .x = placed.x,
                        .y = placed.y,
                        .width = box.width,
                        .height = box.height,
                        .wrap = box.width,
                        .paint = .class_text,
                        .color = color,
                        .style = .{ .bold = state.style.bold orelse false },
                    });
                }
            },
        }
    }
    // Notes sit beside their state (Mermaid's note group); the edge is a plain solid line.
    for (model.notes) |note| {
        const state = result.nodes[note.state];
        const box = label_boxes[note.label];
        const width = box.width + 2 * metrics.note_padding;
        const height = box.height + 2 * metrics.note_padding;
        const note_x = switch (note.position) {
            .right => state.x + state.width / 2 + metrics.note_gap + width / 2,
            .left => state.x - state.width / 2 - metrics.note_gap - width / 2,
        };
        const note_y = state.y;
        try prim.addBox(.{
            .x = note_x - width / 2,
            .y = note_y - height / 2,
            .width = width,
            .height = height,
            .fill = .note_fill,
            .border = .note_stroke,
            .border_width = 1,
        });
        try prim.addText(.{
            .text = model.labels[note.label].text,
            .x = note_x,
            .y = note_y,
            .width = box.width,
            .height = box.height,
            .wrap = metrics.min_width,
            .paint = .note_text,
        });
        const from_x = switch (note.position) {
            .right => note_x - width / 2,
            .left => note_x + width / 2,
        };
        const to_x = switch (note.position) {
            .right => state.x + state.width / 2,
            .left => state.x - state.width / 2,
        };
        try prim.addLine(.{ .a = .{ .x = from_x, .y = note_y }, .b = .{ .x = to_x, .y = note_y }, .width = 1, .dash = 3, .paint = .edge });
    }
    return primitive.finish(prim, 8);
}

test "state: the reference fixture parses its states and transitions" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const source =
        "stateDiagram-v2\n" ++
        "    [*] --> Idle\n" ++
        "    Idle --> Running : start\n" ++
        "    Running --> Idle : stop\n" ++
        "    Running --> Done : finish\n" ++
        "    Done --> [*]\n";
    const model = try parse(source, scratch);
    try testing.expectEqual(@as(usize, 5), model.states.len);
    try testing.expectEqual(@as(usize, 5), model.transitions.len);
    try testing.expectEqual(Kind.start, model.states[0].kind);
    try testing.expectEqual(Kind.end, model.states[4].kind);
    try testing.expectEqual(@as(u32, 0), model.transitions[0].from);
    try testing.expectEqual(@as(u32, 4), model.transitions[4].to);
    const label = model.labels[model.transitions[1].label].text;
    try testing.expectEqualStrings("start", model.text[label.start..][0..label.len]);
}

test "state: descriptions and notes" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const source =
        "stateDiagram-v2\n" ++
        "    direction LR\n" ++
        "    state \"Waiting for input\" as Wait\n" ++
        "    [*] --> Wait\n" ++
        "    Wait --> Busy : submit\n" ++
        "    note right of Busy : keeps the queue moving\n";
    const model = try parse(source, scratch);
    try testing.expectEqual(parser.RankDir.lr, model.direction);
    try testing.expectEqual(@as(usize, 1), model.notes.len);
    try testing.expectEqual(Position.right, model.notes[0].position);
    const wait = model.states[0];
    const label = model.labels[wait.label].text;
    try testing.expectEqualStrings("Waiting for input", model.text[label.start..][0..label.len]);
    const note = model.labels[model.notes[0].label].text;
    try testing.expectEqualStrings("keeps the queue moving", model.text[note.start..][0..note.len]);
}

test "state: layout draws the pseudo-states and a 120 px state box" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prim = try primitive.Scratch.init(testing.allocator);
    defer prim.deinit(testing.allocator);
    var scene_scratch = try scene.Scratch.init(testing.allocator);
    defer scene_scratch.deinit(testing.allocator);
    var layered_scratch = try layered.Scratch.init(testing.allocator);
    defer layered_scratch.deinit(testing.allocator);
    const model = try parse("stateDiagram-v2\n[*] --> Idle\nIdle --> [*]\n", scratch);
    for (model.labels, 0..) |_, index| scratch.label_boxes[index] = .{ .width = 120, .height = 24 };
    const result = try layout(model, scratch.label_boxes[0..model.labels.len], &scratch, &prim, &scene_scratch, &layered_scratch);
    try testing.expect(result.width > 0 and result.height > 0);
    // start circle, state box, end outer + inner.
    try testing.expect(result.boxes.len >= 4);
    try testing.expectApproxEqAbs(@as(f64, 136), scratch.node_sizes[1].width, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 40), scratch.node_sizes[1].height, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 14), scratch.node_sizes[0].width, 1e-9);
}

test "state: node and note labels carry their wrap width" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prim = try primitive.Scratch.init(testing.allocator);
    defer prim.deinit(testing.allocator);
    var scene_scratch = try scene.Scratch.init(testing.allocator);
    defer scene_scratch.deinit(testing.allocator);
    var layered_scratch = try layered.Scratch.init(testing.allocator);
    defer layered_scratch.deinit(testing.allocator);
    const source =
        "stateDiagram-v2\n" ++
        "state \"Waiting for input\" as Wait\n" ++
        "[*] --> Wait\n" ++
        "note right of Wait : keeps the queue moving\n";
    const model = try parse(source, scratch);
    for (model.labels, 0..) |_, index| scratch.label_boxes[index] = .{ .width = 120, .height = 48, .lines = 2 };
    const result = try layout(model, scratch.label_boxes[0..model.labels.len], &scratch, &prim, &scene_scratch, &layered_scratch);
    var wrapped: usize = 0;
    for (result.texts) |run| {
        if (run.wrap == metrics.min_width) wrapped += 1;
    }
    try testing.expectEqual(@as(usize, 2), wrapped);
}

test "state: arbitrary input never crashes the parser" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x57a7e);
    const random = prng.random();
    var buffer: [512]u8 = undefined;
    for (0..500) |_| {
        const len = random.intRangeAtMost(usize, 0, buffer.len);
        random.bytes(buffer[0..len]);
        _ = parse(buffer[0..len], scratch) catch {};
    }
    const snippets = [_][]const u8{
        "stateDiagram-v2\nstate A {\n",
        "stateDiagram-v2\nA -->\n",
        "stateDiagram-v2\nnote left of\n",
        "stateDiagram-v2\n[*] --> [*]\n",
    };
    for (snippets) |snippet| _ = parse(snippet, scratch) catch {};
}
