//! Mermaid ER diagrams (DESIGN §13, M8 task 8c): entities with typed attributes, keys and
//! comments, relationships with Mermaid's four cardinalities and identifying/non-identifying
//! lines. Mermaid 12's `erBox` geometry: a 25 px diagram padding, 18.75 px entity row padding
//! (the `htmlLabels: false` 1.25 factor), a 100 px minimum entity width, 42.75 px rows and
//! dagre's 140/80 node/rank spacing.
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
    pub const label_font_css_px: f64 = 14;
    pub const line_height: f64 = 1.5;
    pub const padding: f64 = 25;
    /// A no-attribute entity's `drawRect` runs before the `htmlLabels` 1.25 factor, so its
    /// padding is Mermaid's raw `er.diagramPadding` (20) with a 1.5× vertical padding.
    pub const plain_padding: f64 = 20;
    pub const row_padding: f64 = 18.75;
    pub const min_width: f64 = 100;
    pub const stroke_width: f64 = 1.3;
    pub const marker_bar_half: f64 = 9;
};

pub const Cardinality = enum(u8) { only_one, zero_or_one, one_or_more, zero_or_more };
pub const LabelKind = enum(u8) { name, attribute_type, attribute_name, attribute_keys, attribute_comment, relation };

pub const Label = struct { text: TextRef, kind: LabelKind };

pub const Attribute = struct {
    type: u32,
    name: u32,
    keys: u32 = none,
    comment: u32 = none,
};

pub const Entity = struct {
    id: TextRef,
    name: u32,
    attr_start: u32 = 0,
    attr_len: u32 = 0,
    style: Style = .{},
    classes: [4]TextRef = .{ .{}, .{}, .{}, .{} },
    class_count: u8 = 0,
};

pub const Relationship = struct {
    from: u32,
    to: u32,
    label: u32 = none,
    start_card: Cardinality = .only_one,
    end_card: Cardinality = .only_one,
    identifying: bool = true,
};

pub const Model = struct {
    direction: parser.RankDir = .tb,
    entities: []const Entity = &.{},
    attributes: []const Attribute = &.{},
    relationships: []const Relationship = &.{},
    labels: []const Label = &.{},
    text: []const u8 = &.{},
};

pub const ClassDef = struct { name: TextRef, style: Style };

pub const Scratch = struct {
    entities: []Entity,
    attributes: []Attribute,
    relationships: []Relationship,
    labels: []Label,
    text: []u8,
    class_defs: []ClassDef,
    label_boxes: []LabelBox,
    node_sizes: []LabelBox,
    edge_boxes: []LabelBox,
    layout_nodes: []parser.Node,
    layout_edges: []parser.Edge,
    edge_specs: []primitive.EdgeSpec,
    metrics: []EntityMetrics,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        var scratch: Scratch = undefined;
        scratch.entities = try allocator.alloc(Entity, limits.diagram_struct_nodes_max);
        errdefer allocator.free(scratch.entities);
        scratch.attributes = try allocator.alloc(Attribute, limits.diagram_er_attributes_max);
        errdefer allocator.free(scratch.attributes);
        scratch.relationships = try allocator.alloc(Relationship, limits.diagram_struct_edges_max);
        errdefer allocator.free(scratch.relationships);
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
        errdefer allocator.free(scratch.edge_specs);
        scratch.metrics = try allocator.alloc(EntityMetrics, limits.diagram_struct_nodes_max);
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.entities);
        allocator.free(scratch.attributes);
        allocator.free(scratch.relationships);
        allocator.free(scratch.labels);
        allocator.free(scratch.text);
        allocator.free(scratch.class_defs);
        allocator.free(scratch.label_boxes);
        allocator.free(scratch.node_sizes);
        allocator.free(scratch.edge_boxes);
        allocator.free(scratch.layout_nodes);
        allocator.free(scratch.layout_edges);
        allocator.free(scratch.edge_specs);
        allocator.free(scratch.metrics);
        scratch.* = undefined;
    }
};

const Parser = struct {
    pool: scan.Pool,
    entities: []Entity,
    entity_count: u32 = 0,
    attributes: []Attribute,
    attribute_count: u32 = 0,
    relationships: []Relationship,
    relationship_count: u32 = 0,
    labels: []Label,
    label_count: u32 = 0,
    class_defs: []ClassDef,
    class_def_count: u32 = 0,
    direction: parser.RankDir = .tb,
    header_seen: bool = false,
    open_entity: u32 = none,

    fn addLabel(p: *Parser, kind: LabelKind, raw: []const u8) Error!u32 {
        if (p.label_count == p.labels.len) return error.TooComplex;
        const ref = p.pool.append(raw, true) catch return error.TooComplex;
        p.labels[p.label_count] = .{ .text = ref, .kind = kind };
        p.label_count += 1;
        return p.label_count - 1;
    }

    fn findEntity(p: *const Parser, id: []const u8) ?u32 {
        for (p.entities[0..p.entity_count], 0..) |entity, index| {
            if (std.mem.eql(u8, p.pool.slice(entity.id), id)) return @intCast(index);
        }
        return null;
    }

    fn ensureEntity(p: *Parser, raw: []const u8) Error!u32 {
        const id = std.mem.trim(u8, raw, " \t\"`");
        if (id.len == 0) return error.Syntax;
        if (p.findEntity(id)) |existing| return existing;
        if (p.entity_count == p.entities.len or p.label_count == p.labels.len) return error.TooComplex;
        const key = p.pool.append(id, false) catch return error.TooComplex;
        p.entities[p.entity_count] = .{ .id = key, .name = try p.addLabel(.name, id) };
        p.entity_count += 1;
        return p.entity_count - 1;
    }

    fn parseAttribute(p: *Parser, entity: u32, line: []const u8) Error!void {
        const type_word = scan.word(line, 0);
        if (type_word.text.len == 0) return error.Syntax;
        const name_word = scan.word(line, type_word.next);
        if (name_word.text.len == 0) return error.Syntax;
        var i = scan.skipSpace(line, name_word.next);
        var keys: u32 = none;
        var comment: u32 = none;
        if (i < line.len and line[i] != '"' and line[i] != '`') {
            const key_start = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t' and line[i] != '"' and line[i] != '`') i += 1;
            if (i > key_start) {
                var buffer: [limits.diagram_label_bytes_max]u8 = undefined;
                var builder: scan.Builder = .{ .buf = &buffer };
                var first = true;
                var it = std.mem.splitScalar(u8, line[key_start..i], ',');
                while (it.next()) |key| {
                    const trimmed = std.mem.trim(u8, key, " \t");
                    if (trimmed.len == 0) continue;
                    if (!first) builder.writeByte(',') catch return error.TooComplex;
                    builder.write(trimmed) catch return error.TooComplex;
                    first = false;
                }
                if (!first) keys = try p.addLabel(.attribute_keys, builder.slice());
            }
            i = scan.skipSpace(line, i);
        }
        if (i < line.len) {
            const q = scan.quoted(line, i) orelse return error.Syntax;
            comment = try p.addLabel(.attribute_comment, q.text);
            if (scan.skipSpace(line, q.next) != line.len) return error.Syntax;
        }
        const entity_ptr = &p.entities[entity];
        if (entity_ptr.attr_len != 0 and entity_ptr.attr_start + entity_ptr.attr_len != p.attribute_count) return error.Unsupported;
        if (p.attribute_count == p.attributes.len) return error.TooComplex;
        if (entity_ptr.attr_len == 0) entity_ptr.attr_start = p.attribute_count;
        p.attributes[p.attribute_count] = .{
            .type = try p.addLabel(.attribute_type, type_word.text),
            .name = try p.addLabel(.attribute_name, name_word.text),
            .keys = keys,
            .comment = comment,
        };
        p.attribute_count += 1;
        entity_ptr.attr_len += 1;
    }

    fn cardinality(raw: []const u8) ?Cardinality {
        if (raw.len != 2) return null;
        if (std.mem.eql(u8, raw, "||")) return .only_one;
        if (std.mem.eql(u8, raw, "|o") or std.mem.eql(u8, raw, "o|")) return .zero_or_one;
        if (std.mem.eql(u8, raw, "|{") or std.mem.eql(u8, raw, "}|")) return .one_or_more;
        if (std.mem.eql(u8, raw, "o{") or std.mem.eql(u8, raw, "}o")) return .zero_or_more;
        return null;
    }

    fn parseRelationship(p: *Parser, s: []const u8) Error!bool {
        var dotted = false;
        var index: usize = 0;
        var separator: ?usize = null;
        var quote: u8 = 0;
        while (index + 1 < s.len) : (index += 1) {
            const c = s[index];
            if (quote != 0) {
                if (c == quote) quote = 0;
                continue;
            }
            if (c == '"' or c == '`') {
                quote = c;
                continue;
            }
            if (c == '-' and s[index + 1] == '-') {
                separator = index;
                dotted = false;
                break;
            }
            if (c == '.' and s[index + 1] == '.') {
                separator = index;
                dotted = true;
                break;
            }
        }
        const split = separator orelse return false;
        var left = std.mem.trim(u8, s[0..split], " \t");
        var right = std.mem.trim(u8, s[split + 2 ..], " \t");
        if (left.len < 2 or right.len < 2) return error.Syntax;
        const left_card = cardinality(left[left.len - 2 ..]) orelse return error.Syntax;
        left = std.mem.trim(u8, left[0 .. left.len - 2], " \t");
        const right_prefix = right[0..2];
        const right_card = cardinality(right_prefix) orelse return error.Syntax;
        right = std.mem.trim(u8, right[2..], " \t");
        var label: u32 = none;
        if (scan.firstColon(right)) |parts| {
            label = try p.addLabel(.relation, parts.right);
            right = std.mem.trim(u8, parts.left, " \t");
        }
        if (left.len == 0 or right.len == 0) return error.Syntax;
        const from = try p.ensureEntity(left);
        const to = try p.ensureEntity(right);
        if (p.relationship_count == p.relationships.len) return error.TooComplex;
        p.relationships[p.relationship_count] = .{
            .from = from,
            .to = to,
            .label = label,
            .start_card = left_card,
            .end_card = right_card,
            .identifying = !dotted,
        };
        p.relationship_count += 1;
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
            const id = std.mem.trim(u8, raw, " \t");
            if (id.len == 0) continue;
            const entity = try p.ensureEntity(id);
            if (p.entities[entity].class_count == p.entities[entity].classes.len) return error.TooComplex;
            p.entities[entity].classes[p.entities[entity].class_count] = p.pool.append(css.text, true) catch return error.TooComplex;
            p.entities[entity].class_count += 1;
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
            const entity = try p.ensureEntity(id);
            p.entities[entity].style = p.entities[entity].style.merge(style);
        }
    }

    fn resolveStyles(p: *Parser) void {
        for (p.entities[0..p.entity_count]) |*entity| {
            for (entity.classes[0..entity.class_count]) |name| {
                for (p.class_defs[0..p.class_def_count]) |def| {
                    if (!std.mem.eql(u8, p.pool.slice(name), p.pool.slice(def.name))) continue;
                    entity.style = entity.style.merge(def.style);
                }
            }
        }
    }
};

/// Parses one `erDiagram`. Subgraphs and aliases outside the entity block are `error.Unsupported`.
pub fn parse(source: []const u8, scratch: Scratch) Error!Model {
    var p: Parser = .{
        .pool = .{ .buf = scratch.text },
        .entities = scratch.entities,
        .attributes = scratch.attributes,
        .relationships = scratch.relationships,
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
            if (!std.mem.eql(u8, line, "erDiagram")) return error.Unsupported;
            p.header_seen = true;
            continue;
        }
        if (p.open_entity != none) {
            if (line[0] == '}') {
                if (scan.skipSpace(line, 1) != line.len) return error.Unsupported;
                p.open_entity = none;
                continue;
            }
            try p.parseAttribute(p.open_entity, line);
            continue;
        }
        if (std.mem.startsWith(u8, line, "direction ")) {
            const dir = std.mem.trim(u8, line[10..], " \t");
            if (std.mem.eql(u8, dir, "TB")) p.direction = .tb else if (std.mem.eql(u8, dir, "BT")) p.direction = .bt else if (std.mem.eql(u8, dir, "LR")) p.direction = .lr else if (std.mem.eql(u8, dir, "RL")) p.direction = .rl else return error.Syntax;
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
        if (std.mem.startsWith(u8, line, "subgraph ") or std.mem.eql(u8, line, "subgraph")) return error.Unsupported;
        // Relationships first: a cardinality (`o{`, `|{`) contains a brace the block test
        // would otherwise take for an entity body.
        if (try p.parseRelationship(line)) continue;
        if (std.mem.indexOfScalar(u8, line, '{')) |brace| {
            const name = std.mem.trim(u8, line[0..brace], " \t");
            if (name.len == 0 or scan.skipSpace(line, brace + 1) != line.len) return error.Unsupported;
            const entity = try p.ensureEntity(name);
            p.open_entity = entity;
            continue;
        }
        if (std.mem.indexOfScalar(u8, line, '}') != null) return error.Unsupported;
        // A bare entity name declares an entity without attributes.
        if (std.mem.indexOfScalar(u8, line, ' ') == null) {
            _ = try p.ensureEntity(line);
            continue;
        }
        return error.Unsupported;
    }
    if (!p.header_seen or p.open_entity != none) return error.Syntax;
    if (p.entity_count == 0) return error.Unsupported;
    p.resolveStyles();
    return .{
        .direction = p.direction,
        .entities = p.entities[0..p.entity_count],
        .attributes = p.attributes[0..p.attribute_count],
        .relationships = p.relationships[0..p.relationship_count],
        .labels = p.labels[0..p.label_count],
        .text = p.pool.buf[0..p.pool.len],
    };
}

pub const EntityMetrics = struct {
    width: f64 = 0,
    height: f64 = 0,
    name_section: f64 = 0,
    type_width: f64 = 0,
    name_width: f64 = 0,
    keys_width: f64 = 0,
    comment_width: f64 = 0,
    keys_present: bool = false,
    comment_present: bool = false,
    attributes: bool = false,
};

fn entityMetrics(model: Model, boxes: []const LabelBox, index: u32) EntityMetrics {
    const entity = model.entities[index];
    const name = boxes[entity.name];
    if (entity.attr_len == 0) {
        return .{
            .width = @max(metrics.min_width, name.width + 2 * metrics.plain_padding),
            .height = name.height + 3 * metrics.plain_padding,
            .name_section = name.height,
        };
    }
    var max_type: f64 = 0;
    var max_name: f64 = 0;
    var max_keys: f64 = 0;
    var max_comment: f64 = 0;
    var keys_present = false;
    var comment_present = false;
    for (model.attributes[entity.attr_start..][0..entity.attr_len]) |attribute| {
        max_type = @max(max_type, boxes[attribute.type].width + metrics.padding);
        max_name = @max(max_name, boxes[attribute.name].width + metrics.padding);
        if (attribute.keys != none) {
            keys_present = true;
            max_keys = @max(max_keys, boxes[attribute.keys].width + metrics.padding);
        }
        if (attribute.comment != none) {
            comment_present = true;
            max_comment = @max(max_comment, boxes[attribute.comment].width + metrics.padding);
        }
    }
    if (!keys_present) max_keys = 0;
    if (!comment_present) max_comment = 0;
    const sections: f64 = 2 + @as(f64, if (keys_present) 1 else 0) + @as(f64, if (comment_present) 1 else 0);
    const sum = max_type + max_name + max_keys + max_comment;
    const wanted = name.width + 2 * metrics.padding;
    if (wanted > sum) {
        const difference = wanted - sum;
        max_type += difference / sections;
        max_name += difference / sections;
        if (keys_present) max_keys += difference / sections;
        if (comment_present) max_comment += difference / sections;
    }
    var rows_height: f64 = 0;
    for (model.attributes[entity.attr_start..][0..entity.attr_len]) |attribute| {
        var row = boxes[attribute.type].height;
        row = @max(row, boxes[attribute.name].height);
        if (attribute.keys != none) row = @max(row, boxes[attribute.keys].height);
        if (attribute.comment != none) row = @max(row, boxes[attribute.comment].height);
        rows_height += row + metrics.row_padding;
    }
    const name_section = name.height + metrics.row_padding;
    return .{
        .width = @max(@max(sum, wanted), metrics.min_width),
        .height = name_section + rows_height,
        .name_section = name_section,
        .type_width = max_type,
        .name_width = max_name,
        .keys_width = max_keys,
        .comment_width = max_comment,
        .keys_present = keys_present,
        .comment_present = comment_present,
        .attributes = true,
    };
}

fn rowHeight(boxes: []const LabelBox, attribute: Attribute) f64 {
    var row = boxes[attribute.type].height;
    row = @max(row, boxes[attribute.name].height);
    if (attribute.keys != none) row = @max(row, boxes[attribute.keys].height);
    if (attribute.comment != none) row = @max(row, boxes[attribute.comment].height);
    return row + metrics.row_padding;
}

fn addBar(scratch: *primitive.Scratch, tip: primitive.Point, toward_node: primitive.Point, distance: f64) Error!void {
    const dir = primitive.Point{ .x = -toward_node.x, .y = -toward_node.y };
    const side = primitive.Point{ .x = -dir.y, .y = dir.x };
    const center = primitive.Point{ .x = tip.x + dir.x * distance, .y = tip.y + dir.y * distance };
    try scratch.addLine(.{
        .a = .{ .x = center.x + side.x * metrics.marker_bar_half, .y = center.y + side.y * metrics.marker_bar_half },
        .b = .{ .x = center.x - side.x * metrics.marker_bar_half, .y = center.y - side.y * metrics.marker_bar_half },
        .width = 1,
        .paint = .edge,
    });
}

fn addCrowFoot(scratch: *primitive.Scratch, tip: primitive.Point, toward_node: primitive.Point) Error!void {
    const dir = primitive.Point{ .x = -toward_node.x, .y = -toward_node.y };
    const side = primitive.Point{ .x = -dir.y, .y = dir.x };
    const apex = primitive.Point{ .x = tip.x + dir.x * 12, .y = tip.y + dir.y * 12 };
    const toes = [_]primitive.Point{
        tip,
        .{ .x = tip.x + side.x * 6, .y = tip.y + side.y * 6 },
        .{ .x = tip.x - side.x * 6, .y = tip.y - side.y * 6 },
    };
    for (toes) |toe| {
        try scratch.addLine(.{ .a = apex, .b = toe, .width = 1, .paint = .edge });
    }
}

fn addCardinality(scratch: *primitive.Scratch, tip: primitive.Point, toward_node: primitive.Point, card: Cardinality) Error!void {
    const dir = primitive.Point{ .x = -toward_node.x, .y = -toward_node.y };
    switch (card) {
        .only_one => {
            try addBar(scratch, tip, toward_node, 5);
            try addBar(scratch, tip, toward_node, 11);
        },
        .zero_or_one => {
            try addBar(scratch, tip, toward_node, 5);
            const center = primitive.Point{ .x = tip.x + dir.x * 16, .y = tip.y + dir.y * 16 };
            try scratch.addBox(.{
                .x = center.x - 6,
                .y = center.y - 6,
                .width = 12,
                .height = 12,
                .shape = .ellipse,
                .fill = .node_fill,
                .border = .edge,
                .border_width = 1,
            });
        },
        .one_or_more => {
            try addCrowFoot(scratch, tip, toward_node);
            try addBar(scratch, tip, toward_node, 18);
        },
        .zero_or_more => {
            const center = primitive.Point{ .x = tip.x + dir.x * 20, .y = tip.y + dir.y * 20 };
            try scratch.addBox(.{
                .x = center.x - 6,
                .y = center.y - 6,
                .width = 12,
                .height = 12,
                .shape = .ellipse,
                .fill = .node_fill,
                .border = .edge,
                .border_width = 1,
            });
            try addCrowFoot(scratch, tip, toward_node);
        },
    }
}

fn addEntity(model: Model, entity: Entity, placed: layered.NodePlacement, entity_metrics: EntityMetrics, boxes: []const LabelBox, scratch: *primitive.Scratch) Error!void {
    const left = placed.x - placed.width / 2;
    const top = placed.y - placed.height / 2;
    const fill = entity.style.fill;
    const stroke = entity.style.stroke;
    const border_width = if (entity.style.stroke_width) |width| width else metrics.stroke_width;
    const dashed = entity.style.dashed orelse false;
    const stroke_color = if (stroke) |c| c.withAlpha(entity.style.stroke_alpha orelse 255) else null;
    // The fill first, the alternating rows above it, and a border-only box last: the rows and
    // the border must paint over the relationship lines that end at the entity.
    try scratch.addBox(.{
        .x = left,
        .y = top,
        .width = placed.width,
        .height = placed.height,
        .fill = .node_fill,
        .fill_color = fill,
        .fill_alpha = entity.style.fill_alpha orelse 255,
    });
    if (dashed) {
        const dash_len = entity.style.dash_len orelse 3.0;
        const corners = [_]primitive.Point{
            .{ .x = left, .y = top },
            .{ .x = left + placed.width, .y = top },
            .{ .x = left + placed.width, .y = top + placed.height },
            .{ .x = left, .y = top + placed.height },
        };
        for (corners, 0..) |corner, corner_index| {
            try scratch.addLine(.{ .a = corner, .b = corners[(corner_index + 1) % corners.len], .width = border_width, .paint = .node_stroke, .color = stroke_color, .dash = dash_len });
        }
    }
    if (!entity_metrics.attributes) {
        if (!dashed) try scratch.addBox(.{
            .x = left,
            .y = top,
            .width = placed.width,
            .height = placed.height,
            .border = .node_stroke,
            .border_color = stroke,
            .border_alpha = entity.style.stroke_alpha orelse 255,
            .border_width = border_width,
        });
        const name = boxes[entity.name];
        try scratch.addText(.{
            .text = model.labels[entity.name].text,
            .x = placed.x,
            .y = placed.y,
            .width = name.width,
            .height = name.height,
            .paint = .text,
            .color = entity.style.color,
            .style = .{ .bold = entity.style.bold orelse false },
        });
        return;
    }
    const name = boxes[entity.name];
    try scratch.addText(.{
        .text = model.labels[entity.name].text,
        .x = placed.x,
        .y = top + metrics.row_padding / 2 + name.height / 2,
        .width = name.width,
        .height = name.height,
        .paint = .text,
        .color = entity.style.color,
        .style = .{ .bold = entity.style.bold orelse false },
    });
    var y = top + entity_metrics.name_section;
    for (model.attributes[entity.attr_start..][0..entity.attr_len], 0..) |attribute, row_index| {
        const height = rowHeight(boxes, attribute);
        try scratch.addBox(.{
            .x = left,
            .y = y,
            .width = placed.width,
            .height = height,
            .fill = if (row_index % 2 == 0) .row_odd else .row_even,
        });
        const text_top = y + metrics.row_padding / 2;
        const column = struct {
            fn add(out: *primitive.Scratch, graph: Model, label: u32, label_boxes: []const LabelBox, x: f64, row_top: f64, color: ?primitive.Rgba8, bold: bool) Error!void {
                if (label == none) return;
                const box = label_boxes[label];
                try out.addText(.{
                    .text = graph.labels[label].text,
                    .x = x + box.width / 2,
                    .y = row_top + box.height / 2,
                    .width = box.width,
                    .height = box.height,
                    .alignment = .left,
                    .paint = .text,
                    .color = color,
                    .style = .{ .bold = bold },
                });
            }
        }.add;
        const text_color = entity.style.color;
        const text_bold = entity.style.bold orelse false;
        var x = left + metrics.padding / 2;
        try column(scratch, model, attribute.type, boxes, x, text_top, text_color, text_bold);
        x += entity_metrics.type_width;
        try column(scratch, model, attribute.name, boxes, x, text_top, text_color, text_bold);
        x += entity_metrics.name_width;
        if (entity_metrics.keys_present) {
            try column(scratch, model, attribute.keys, boxes, x, text_top, text_color, text_bold);
            x += entity_metrics.keys_width;
        }
        if (entity_metrics.comment_present) {
            try column(scratch, model, attribute.comment, boxes, x, text_top, text_color, text_bold);
        }
        y += height;
    }
    // Dividers: under the name, then the column separators.
    try scratch.addLine(.{
        .a = .{ .x = left, .y = top + entity_metrics.name_section },
        .b = .{ .x = left + placed.width, .y = top + entity_metrics.name_section },
        .width = border_width,
        .paint = .node_stroke,
        .color = stroke_color,
    });
    var divider_x = left + entity_metrics.type_width;
    try scratch.addLine(.{
        .a = .{ .x = divider_x, .y = top + entity_metrics.name_section },
        .b = .{ .x = divider_x, .y = top + placed.height },
        .width = border_width,
        .paint = .node_stroke,
        .color = stroke_color,
    });
    divider_x += entity_metrics.name_width;
    try scratch.addLine(.{
        .a = .{ .x = divider_x, .y = top + entity_metrics.name_section },
        .b = .{ .x = divider_x, .y = top + placed.height },
        .width = border_width,
        .paint = .node_stroke,
        .color = stroke_color,
    });
    if (entity_metrics.keys_present) {
        divider_x += entity_metrics.keys_width;
        try scratch.addLine(.{
            .a = .{ .x = divider_x, .y = top + entity_metrics.name_section },
            .b = .{ .x = divider_x, .y = top + placed.height },
            .width = border_width,
            .paint = .node_stroke,
            .color = stroke_color,
        });
    }
    if (!dashed) try scratch.addBox(.{
        .x = left,
        .y = top,
        .width = placed.width,
        .height = placed.height,
        .border = .node_stroke,
        .border_color = stroke,
        .border_alpha = entity.style.stroke_alpha orelse 255,
        .border_width = border_width,
    });
}

/// Lays out an ER diagram: entity boxes through dagre, then the rows, the relationship curves
/// with crow's-foot cardinalities and the role labels.
pub fn layout(
    model: Model,
    label_boxes: []const LabelBox,
    scratch: *Scratch,
    prim: *primitive.Scratch,
    scene_scratch: *scene.Scratch,
    layered_scratch: *layered.Scratch,
) Error!primitive.Scene {
    assert(label_boxes.len == model.labels.len);
    if (model.entities.len > scratch.node_sizes.len or model.relationships.len > scratch.edge_boxes.len) return error.TooComplex;
    prim.reset();
    for (model.entities, 0..) |_, index| {
        const entity_metrics = entityMetrics(model, label_boxes, @intCast(index));
        scratch.metrics[index] = entity_metrics;
        scratch.node_sizes[index] = .{ .width = entity_metrics.width, .height = entity_metrics.height };
    }
    for (model.relationships, 0..) |relationship, index| {
        scratch.edge_specs[index] = .{ .from = relationship.from, .to = relationship.to };
        scratch.edge_boxes[index] = if (relationship.label != none) label_boxes[relationship.label] else .{};
    }
    const result = primitive.runLayered(
        scratch.node_sizes[0..model.entities.len],
        scratch.edge_specs[0..model.relationships.len],
        scratch.edge_boxes[0..model.relationships.len],
        .{ .rankdir = model.direction, .node_spacing = 140, .rank_spacing = 80, .margin = 8 },
        scratch.layout_nodes,
        scratch.layout_edges,
        layered_scratch,
    ) catch return error.TooComplex;
    for (model.entities, 0..) |entity, index| {
        try addEntity(model, entity, result.nodes[index], scratch.metrics[index], label_boxes, prim);
    }
    for (model.relationships, 0..) |relationship, index| {
        const routed = result.edges[index];
        const from = result.nodes[relationship.from];
        const to = result.nodes[relationship.to];
        const raw = result.points[routed.points_start..][0..routed.points_len];
        var route_len: u32 = 0;
        if (relationship.from == relationship.to) {
            for (raw) |point| {
                if (route_len == scene_scratch.route.len) return error.TooComplex;
                scene_scratch.route[route_len] = point;
                route_len += 1;
            }
        } else {
            const start_toward = if (raw.len > 0) raw[0] else primitive.Point{ .x = to.x, .y = to.y };
            const end_toward = if (raw.len > 0) raw[raw.len - 1] else primitive.Point{ .x = from.x, .y = from.y };
            const start = primitive.clipRect(from.x, from.y, from.width, from.height, start_toward);
            const end = primitive.clipRect(to.x, to.y, to.width, to.height, end_toward);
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
        try primitive.addPolyline(prim, points, 1, if (relationship.identifying) 0 else 3, .edge, null);
        if (points.len >= 2) {
            const dx = points[0].x - points[1].x;
            const dy = points[0].y - points[1].y;
            const len = @sqrt(dx * dx + dy * dy);
            const start_toward = if (len > 0) primitive.Point{ .x = dx / len, .y = dy / len } else primitive.Point{ .x = 0, .y = -1 };
            try addCardinality(prim, points[0], start_toward, relationship.start_card);
            const edx = points[points.len - 1].x - points[points.len - 2].x;
            const edy = points[points.len - 1].y - points[points.len - 2].y;
            const elen = @sqrt(edx * edx + edy * edy);
            const end_toward = if (elen > 0) primitive.Point{ .x = edx / elen, .y = edy / elen } else primitive.Point{ .x = 0, .y = 1 };
            try addCardinality(prim, points[points.len - 1], end_toward, relationship.end_card);
        }
        if (relationship.label != none) {
            try prim.addText(.{
                .text = model.labels[relationship.label].text,
                .x = routed.label_x,
                .y = routed.label_y,
                .width = routed.label_width,
                .height = routed.label_height,
                .paint = .text,
                .style = .{ .font_css = metrics.label_font_css_px },
                .background = .edge_label_bg,
            });
        }
    }
    return primitive.finish(prim, 8);
}

test "er: the reference fixture parses entities, attributes and relationships" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const source =
        "erDiagram\n" ++
        "    CUSTOMER ||--o{ ORDER : places\n" ++
        "    ORDER ||--|{ LINE_ITEM : contains\n" ++
        "    CUSTOMER {\n" ++
        "        string name\n" ++
        "        string custNumber PK\n" ++
        "    }\n" ++
        "    ORDER {\n" ++
        "        int orderNumber PK\n" ++
        "        date orderedAt\n" ++
        "    }\n" ++
        "    LINE_ITEM {\n" ++
        "        int quantity\n" ++
        "        float price\n" ++
        "    }\n";
    const model = try parse(source, scratch);
    try testing.expectEqual(@as(usize, 3), model.entities.len);
    try testing.expectEqual(@as(usize, 6), model.attributes.len);
    try testing.expectEqual(@as(usize, 2), model.relationships.len);
    try testing.expectEqual(Cardinality.only_one, model.relationships[0].start_card);
    try testing.expectEqual(Cardinality.zero_or_more, model.relationships[0].end_card);
    try testing.expect(model.relationships[0].identifying);
    const role = model.labels[model.relationships[0].label].text;
    try testing.expectEqualStrings("places", model.text[role.start..][0..role.len]);
    const key = model.labels[model.attributes[1].keys].text;
    try testing.expectEqualStrings("PK", model.text[key.start..][0..key.len]);
}

test "er: Mermaid's classic entity geometry" {
    const testing = std.testing;
    var labels = [_]Label{
        .{ .text = .{}, .kind = .name },
        .{ .text = .{}, .kind = .attribute_type },
        .{ .text = .{}, .kind = .attribute_name },
        .{ .text = .{}, .kind = .attribute_keys },
    };
    var attributes = [_]Attribute{
        .{ .type = 1, .name = 2, .keys = 3 },
    };
    var entities = [_]Entity{.{ .id = .{}, .name = 0, .attr_start = 0, .attr_len = 1 }};
    const model: Model = .{
        .entities = &entities,
        .attributes = &attributes,
        .labels = &labels,
    };
    const boxes = [_]LabelBox{
        .{ .width = 80, .height = 24 },
        .{ .width = 60, .height = 24 },
        .{ .width = 100, .height = 24 },
        .{ .width = 20, .height = 24 },
    };
    const result = entityMetrics(model, &boxes, 0);
    try testing.expectApproxEqAbs(@as(f64, 255), result.width, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 85.5), result.height, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 42.75), result.name_section, 1e-9);
    // No attributes: drawRect's raw padding (20, 1.5× vertically), 100 px minimum.
    entities[0] = .{ .id = .{}, .name = 0 };
    const plain_boxes = [_]LabelBox{.{ .width = 10, .height = 24 }};
    const plain = entityMetrics(model, &plain_boxes, 0);
    try testing.expectApproxEqAbs(@as(f64, 100), plain.width, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 84), plain.height, 1e-9);
}

test "er: layout draws the entity rows and cardinality markers" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prim = try primitive.Scratch.init(testing.allocator);
    defer prim.deinit(testing.allocator);
    var scene_scratch = try scene.Scratch.init(testing.allocator);
    defer scene_scratch.deinit(testing.allocator);
    var layered_scratch = try layered.Scratch.init(testing.allocator);
    defer layered_scratch.deinit(testing.allocator);
    const model = try parse(
        "erDiagram\n A ||--o{ B : link\n A {\n int id\n }\n",
        scratch,
    );
    for (model.labels, 0..) |label, index| {
        const text = model.text[label.text.start..][0..label.text.len];
        scratch.label_boxes[index] = .{ .width = @floatFromInt(10 + text.len * 8), .height = 24 };
    }
    const result = try layout(model, scratch.label_boxes[0..model.labels.len], &scratch, &prim, &scene_scratch, &layered_scratch);
    try testing.expect(result.width > 0 and result.height > 0);
    try testing.expect(result.boxes.len >= 4);
    try testing.expect(result.lines.len >= 4);
}

test "er: arbitrary input never crashes the parser" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prng = std.Random.DefaultPrng.init(0xeeaa);
    const random = prng.random();
    var buffer: [512]u8 = undefined;
    for (0..500) |_| {
        const len = random.intRangeAtMost(usize, 0, buffer.len);
        random.bytes(buffer[0..len]);
        _ = parse(buffer[0..len], scratch) catch {};
    }
    const snippets = [_][]const u8{
        "erDiagram\nA {\n",
        "erDiagram\nA ||--\n",
        "erDiagram\nA \"x\" : y\n",
        "erDiagram\nsubgraph A\n",
    };
    for (snippets) |snippet| _ = parse(snippet, scratch) catch {};
}
