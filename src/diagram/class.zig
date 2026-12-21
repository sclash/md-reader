//! Mermaid class diagrams (DESIGN §13, M8 task 8c): the bounded line parser and Mermaid 12's
//! classic class-box geometry. Classes carry an optional `«annotation»`, attribute and method
//! rows, the relation markers (`<|--`, `*--`, `o--`, `-->`, `..>`, `..|>`, `()--`), relation
//! labels and multiplicities. Everything is laid out by the shared dagre port; the output is the
//! primitive scene (boxes, dividers, edge segments, measured texts) the document draws.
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
pub const Rgba8 = parser.Rgba8;
pub const LabelBox = layered.LabelBox;

/// Mermaid's classic class metrics: 16 px labels at line-height 1.5, a 12 px box padding/gap and
/// a 1.3 px outline. The width is Mermaid's `classBox` formula (title/annotation centred, member
/// rows left-aligned, the box widened by the annotation's half-width).
pub const metrics = struct {
    pub const font_css_px: f64 = 16;
    pub const line_height: f64 = 1.5;
    pub const padding: f64 = 12;
    pub const stroke_width: f64 = 1.3;
    pub const terminal_font_css_px: f64 = 11;
    pub const note_padding: f64 = 6;
    /// Mermaid's class-note content width (`max-width: 200px`), the wrap the note is measured at.
    pub const note_wrap: f64 = 200;
};

/// A class relation's end marker. `extension` is the hollow inheritance triangle, `composition`
/// and `aggregation` the filled/hollow diamonds, `dependency` the open arrow and `lollipop` the
/// provided-interface circle.
pub const Marker = enum(u8) { none, extension, composition, aggregation, dependency, lollipop };

pub const LabelKind = enum(u8) { title, annotation, member, method, relation, multiplicity, note };

pub const Label = struct { text: TextRef, kind: LabelKind };
pub const Member = struct { label: u32 };

pub const Class = struct {
    id: TextRef,
    title: u32,
    annotation: u32 = none,
    member_start: u32 = 0,
    member_len: u32 = 0,
    method_start: u32 = 0,
    method_len: u32 = 0,
    style: Style = .{},
    classes: [4]TextRef = .{ .{}, .{}, .{}, .{} },
    class_count: u8 = 0,
};

pub const Relation = struct {
    from: u32,
    to: u32,
    title: u32 = none,
    start_label: u32 = none,
    end_label: u32 = none,
    start_marker: Marker = .none,
    end_marker: Marker = .none,
    dotted: bool = false,
    style: Style = .{},
};

pub const Note = struct { class: u32, label: u32 };

/// A parsed class diagram: slices into the scratch buffers, in source order.
pub const Model = struct {
    direction: parser.RankDir = .tb,
    classes: []const Class = &.{},
    relations: []const Relation = &.{},
    notes: []const Note = &.{},
    members: []const Member = &.{},
    methods: []const Member = &.{},
    labels: []const Label = &.{},
    text: []const u8 = &.{},
};

pub const ClassDef = struct { name: TextRef, style: Style };

/// Caller-owned arrays. Sized by `limits.diagram_struct_*`; `parse` and `layout` never allocate.
pub const Scratch = struct {
    classes: []Class,
    relations: []Relation,
    notes: []Note,
    members: []Member,
    methods: []Member,
    labels: []Label,
    text: []u8,
    class_defs: []ClassDef,
    /// Every label's measured box, filled by the document before `layout`.
    label_boxes: []LabelBox,
    /// The dagre node and edge labels (relation titles; a note edge has none).
    node_sizes: []LabelBox,
    edge_boxes: []LabelBox,
    layout_nodes: []parser.Node,
    layout_edges: []parser.Edge,
    edge_specs: []primitive.EdgeSpec,
    metrics: []ClassMetrics,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        var scratch: Scratch = undefined;
        scratch.classes = try allocator.alloc(Class, limits.diagram_struct_nodes_max);
        errdefer allocator.free(scratch.classes);
        scratch.relations = try allocator.alloc(Relation, limits.diagram_struct_edges_max);
        errdefer allocator.free(scratch.relations);
        scratch.notes = try allocator.alloc(Note, limits.diagram_struct_notes_max);
        errdefer allocator.free(scratch.notes);
        scratch.members = try allocator.alloc(Member, limits.diagram_struct_rows_max);
        errdefer allocator.free(scratch.members);
        scratch.methods = try allocator.alloc(Member, limits.diagram_struct_rows_max);
        errdefer allocator.free(scratch.methods);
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
        scratch.metrics = try allocator.alloc(ClassMetrics, limits.diagram_struct_nodes_max);
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.classes);
        allocator.free(scratch.relations);
        allocator.free(scratch.notes);
        allocator.free(scratch.members);
        allocator.free(scratch.methods);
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
    source: []const u8,
    pool: scan.Pool,
    classes: []Class,
    class_count: u32 = 0,
    relations: []Relation,
    relation_count: u32 = 0,
    notes: []Note,
    note_count: u32 = 0,
    members: []Member,
    member_count: u32 = 0,
    methods: []Member,
    method_count: u32 = 0,
    labels: []Label,
    label_count: u32 = 0,
    class_defs: []ClassDef,
    class_def_count: u32 = 0,
    direction: parser.RankDir = .tb,
    header_seen: bool = false,
    open_class: u32 = none,

    fn addLabel(p: *Parser, kind: LabelKind, raw: []const u8) Error!u32 {
        if (p.label_count == p.labels.len) return error.TooComplex;
        const ref = p.pool.append(raw, true) catch return error.TooComplex;
        p.labels[p.label_count] = .{ .text = ref, .kind = kind };
        p.label_count += 1;
        return p.label_count - 1;
    }

    fn addGenericLabel(p: *Parser, kind: LabelKind, raw: []const u8) Error!u32 {
        if (p.label_count == p.labels.len) return error.TooComplex;
        const ref = p.pool.appendGeneric(raw) catch return error.TooComplex;
        p.labels[p.label_count] = .{ .text = ref, .kind = kind };
        p.label_count += 1;
        return p.label_count - 1;
    }

    fn findClass(p: *const Parser, id: []const u8) ?u32 {
        for (p.classes[0..p.class_count], 0..) |class, index| {
            const existing = p.pool.slice(class.id);
            if (std.mem.eql(u8, existing, id)) return @intCast(index);
        }
        return null;
    }

    /// The class key is the name before `~`; the title keeps the generic suffix as `<T>`.
    fn ensureClass(p: *Parser, raw_id: []const u8) Error!u32 {
        const id = std.mem.trim(u8, raw_id, " \t\r");
        if (id.len == 0) return error.Syntax;
        const tilde = std.mem.indexOfScalar(u8, id, '~');
        const base = std.mem.trim(u8, if (tilde) |index| id[0..index] else id, " \t");
        if (base.len == 0) return error.Syntax;
        if (p.findClass(base)) |existing| return existing;
        if (p.class_count == p.classes.len or p.label_count == p.labels.len) return error.TooComplex;
        const key = p.pool.append(base, false) catch return error.TooComplex;
        const title = try p.addGenericLabel(.title, id);
        p.classes[p.class_count] = .{ .id = key, .title = title };
        p.class_count += 1;
        return p.class_count - 1;
    }

    fn addRow(p: *Parser, class_index: u32, label: u32, method: bool) Error!void {
        const class = &p.classes[class_index];
        if (method) {
            if (class.method_len != 0 and class.method_start + class.method_len != p.method_count) return error.Unsupported;
            if (p.method_count == p.methods.len) return error.TooComplex;
            if (class.method_len == 0) class.method_start = p.method_count;
            p.methods[p.method_count] = .{ .label = label };
            p.method_count += 1;
            class.method_len += 1;
        } else {
            if (class.member_len != 0 and class.member_start + class.member_len != p.member_count) return error.Unsupported;
            if (p.member_count == p.members.len) return error.TooComplex;
            if (class.member_len == 0) class.member_start = p.member_count;
            p.members[p.member_count] = .{ .label = label };
            p.member_count += 1;
            class.member_len += 1;
        }
    }

    /// One class-body line: `+type name`, `+method(params) return`, `<<annotation>>`.
    fn addMemberLine(p: *Parser, class_index: u32, raw: []const u8) Error!void {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) return;
        if (line[0] == '<' and line.len >= 4 and line[line.len - 1] == '>') {
            var inner = std.mem.trim(u8, line, "<>");
            inner = std.mem.trim(u8, inner, " \t");
            var buffer: [limits.diagram_label_bytes_max]u8 = undefined;
            var builder: scan.Builder = .{ .buf = &buffer };
            builder.write("«") catch return error.TooComplex;
            builder.write(inner) catch return error.TooComplex;
            builder.write("»") catch return error.TooComplex;
            p.classes[class_index].annotation = try p.addLabel(.annotation, builder.slice());
            return;
        }
        var s = line;
        var visible_prefix: []const u8 = "";
        if (s.len > 0 and (s[0] == '+' or s[0] == '-' or s[0] == '#' or s[0] == '~')) {
            visible_prefix = s[0..1];
            s = std.mem.trim(u8, s[1..], " \t");
        }
        const paren = std.mem.indexOfScalar(u8, s, '(');
        const is_method = paren != null and std.mem.indexOfScalarPos(u8, s, paren.?, ')') != null;
        var buffer: [limits.diagram_label_bytes_max]u8 = undefined;
        var builder: scan.Builder = .{ .buf = &buffer };
        builder.write(visible_prefix) catch return error.TooComplex;
        if (is_method) {
            const open = paren.?;
            const close = std.mem.lastIndexOfScalar(u8, s, ')') orelse return error.Syntax;
            if (close < open) return error.Syntax;
            const name = std.mem.trim(u8, s[0..open], " \t");
            const params = std.mem.trim(u8, s[open + 1 .. close], " \t");
            var tail = std.mem.trim(u8, s[close + 1 ..], " \t");
            if (tail.len > 0 and (tail[tail.len - 1] == '*' or tail[tail.len - 1] == '$')) tail = std.mem.trim(u8, tail[0 .. tail.len - 1], " \t");
            if (params.len > 0 and (params[0] == '+' or params[0] == '-') and std.mem.indexOfScalar(u8, params, ',') == null) {
                // `-`/`+` before a parameter is a visibility in Mermaid's regex only at the start;
                // keep the character as written.
            }
            builder.writeGeneric(name) catch return error.TooComplex;
            builder.writeByte('(') catch return error.TooComplex;
            builder.writeGeneric(params) catch return error.TooComplex;
            builder.writeByte(')') catch return error.TooComplex;
            if (tail.len > 0) {
                builder.write(" : ") catch return error.TooComplex;
                builder.writeGeneric(tail) catch return error.TooComplex;
            }
        } else {
            s = std.mem.trim(u8, s, " \t");
            if (s.len > 0 and (s[s.len - 1] == '*' or s[s.len - 1] == '$')) s = std.mem.trim(u8, s[0 .. s.len - 1], " \t");
            builder.writeGeneric(s) catch return error.TooComplex;
        }
        const label = try p.addLabel(if (is_method) .method else .member, builder.slice());
        try p.addRow(class_index, label, is_method);
    }

    fn parseClassStatement(p: *Parser, s: []const u8) Error!void {
        var i = scan.skipSpace(s, 0);
        const name_start = i;
        while (i < s.len and s[i] != ' ' and s[i] != '\t' and s[i] != '[' and s[i] != '{' and s[i] != ':') i += 1;
        if (i == name_start) return error.Syntax;
        const name = s[name_start..i];
        if (std.mem.indexOfScalar(u8, name, ',') != null) {
            // `class A,B cssClass`: an assignment to existing names.
            const rest = scan.word(s, i);
            if (rest.text.len == 0) return error.Syntax;
            try p.assignClassList(name, rest.text);
            if (scan.skipSpace(s, rest.next) != s.len) return error.Syntax;
            return;
        }
        const class_index = try p.ensureClass(name);
        i = scan.skipSpace(s, i);
        if (i < s.len and s[i] == '[') {
            const q = scan.quoted(s, i + 1) orelse return error.Syntax;
            p.classes[class_index].title = try p.addLabel(.title, q.text);
            i = scan.skipSpace(s, q.next);
            if (i >= s.len or s[i] != ']') return error.Syntax;
            i = scan.skipSpace(s, i + 1);
        }
        while (i < s.len) {
            if (std.mem.startsWith(u8, s[i..], ":::")) {
                i = scan.skipSpace(s, i + 3);
                const css = scan.word(s, i);
                if (css.text.len == 0) return error.Syntax;
                try p.addClassTo(class_index, css.text);
                i = scan.skipSpace(s, css.next);
            } else if (std.mem.startsWith(u8, s[i..], "<<")) {
                const end = std.mem.indexOfPos(u8, s, i + 2, ">>") orelse return error.Syntax;
                var buffer: [limits.diagram_label_bytes_max]u8 = undefined;
                var builder: scan.Builder = .{ .buf = &buffer };
                builder.write("«") catch return error.TooComplex;
                builder.write(std.mem.trim(u8, s[i + 2 .. end], " \t")) catch return error.TooComplex;
                builder.write("»") catch return error.TooComplex;
                p.classes[class_index].annotation = try p.addLabel(.annotation, builder.slice());
                i = scan.skipSpace(s, end + 2);
            } else if (s[i] == '{') {
                if (scan.skipSpace(s, i + 1) != s.len) return error.Unsupported;
                p.open_class = class_index;
                return;
            } else {
                return error.Unsupported;
            }
        }
    }

    fn addClassTo(p: *Parser, class_index: u32, css: []const u8) Error!void {
        const class = &p.classes[class_index];
        if (class.class_count == class.classes.len) return error.TooComplex;
        class.classes[class.class_count] = p.pool.append(css, true) catch return error.TooComplex;
        class.class_count += 1;
    }

    fn assignClassList(p: *Parser, names: []const u8, css: []const u8) Error!void {
        var it = std.mem.splitScalar(u8, names, ',');
        while (it.next()) |name| {
            const trimmed = std.mem.trim(u8, name, " \t");
            if (trimmed.len == 0) continue;
            const class_index = try p.ensureClass(trimmed);
            try p.addClassTo(class_index, css);
        }
    }

    fn parseClassDef(p: *Parser, s: []const u8) Error!void {
        const name = scan.word(s, 0);
        if (name.text.len == 0) return error.Syntax;
        if (p.class_def_count == p.class_defs.len) return error.TooComplex;
        p.class_defs[p.class_def_count] = .{
            .name = p.pool.append(name.text, false) catch return error.TooComplex,
            .style = parser.parseStyleList(s[name.next..]) catch return error.Syntax,
        };
        p.class_def_count += 1;
    }

    fn parseStyleStatement(p: *Parser, s: []const u8) Error!void {
        const targets = scan.word(s, 0);
        if (targets.text.len == 0) return error.Syntax;
        const style = parser.parseStyleList(s[targets.next..]) catch return error.Syntax;
        var it = std.mem.splitScalar(u8, targets.text, ',');
        while (it.next()) |raw| {
            const id = std.mem.trim(u8, raw, " \t\"`");
            if (id.len == 0) continue;
            const class_index = try p.ensureClass(id);
            p.classes[class_index].style = p.classes[class_index].style.merge(style);
        }
    }

    fn parseNote(p: *Parser, s: []const u8) Error!void {
        var i = scan.skipSpace(s, 0);
        if (std.mem.startsWith(u8, s[i..], "for ")) {
            const target = scan.word(s, i + 4);
            if (target.text.len == 0) return error.Syntax;
            const q = scan.quoted(s, target.next) orelse return error.Syntax;
            if (scan.skipSpace(s, q.next) != s.len) return error.Syntax;
            const class_index = try p.ensureClass(target.text);
            if (p.note_count == p.notes.len) return error.TooComplex;
            p.notes[p.note_count] = .{ .class = class_index, .label = try p.addLabel(.note, q.text) };
            p.note_count += 1;
            return;
        }
        const q = scan.quoted(s, i) orelse return error.Syntax;
        i = scan.skipSpace(s, q.next);
        if (!std.mem.startsWith(u8, s[i..], "for ")) return error.Syntax;
        const target = scan.word(s, i + 4);
        if (target.text.len == 0 or scan.skipSpace(s, target.next) != s.len) return error.Syntax;
        const class_index = try p.ensureClass(target.text);
        if (p.note_count == p.notes.len) return error.TooComplex;
        p.notes[p.note_count] = .{ .class = class_index, .label = try p.addLabel(.note, q.text) };
        p.note_count += 1;
    }

    fn relationSide(p: *Parser, raw: []const u8, prefix: bool) Error!struct { class: u32, multi: u32 } {
        var s = std.mem.trim(u8, raw, " \t\r");
        var multi: u32 = none;
        if (prefix) {
            if (scan.quoted(s, 0)) |q| {
                multi = try p.addLabel(.multiplicity, q.text);
                s = std.mem.trim(u8, s[q.next..], " \t");
            }
        } else if (s.len > 0 and (s[s.len - 1] == '"' or s[s.len - 1] == '`')) {
            const quote = s[s.len - 1];
            var open: usize = s.len - 1;
            while (open > 0) : (open -= 1) {
                if (s[open - 1] == quote) break;
            }
            if (open > 0) {
                multi = try p.addLabel(.multiplicity, s[open .. s.len - 1]);
                s = std.mem.trim(u8, s[0 .. open - 1], " \t");
            }
        }
        if (s.len == 0) return error.Syntax;
        return .{ .class = try p.ensureClass(s), .multi = multi };
    }

    fn parseRelation(p: *Parser, s: []const u8) Error!bool {
        const split = scan.relationLine(s) orelse return false;
        var left = std.mem.trim(u8, split.left, " \t\r");
        var right = std.mem.trim(u8, split.right, " \t\r");
        var start_marker: Marker = .none;
        var end_marker: Marker = .none;
        // Markers only count when whitespace separates them from the name (Mermaid's `\s*`).
        const left_marker = struct {
            fn at(text: []const u8, marker: []const u8) bool {
                if (text.len < marker.len or !std.mem.endsWith(u8, text, marker)) return false;
                const before = text[0 .. text.len - marker.len];
                return before.len == 0 or std.ascii.isWhitespace(before[before.len - 1]);
            }
        }.at;
        if (left_marker(left, "()")) {
            start_marker = .lollipop;
            left = std.mem.trim(u8, left[0 .. left.len - 2], " \t");
        } else if (left_marker(left, "<|")) {
            start_marker = .extension;
            left = std.mem.trim(u8, left[0 .. left.len - 2], " \t");
        } else if (left_marker(left, "<")) {
            start_marker = .dependency;
            left = std.mem.trim(u8, left[0 .. left.len - 1], " \t");
        } else if (left_marker(left, "*")) {
            start_marker = .composition;
            left = std.mem.trim(u8, left[0 .. left.len - 1], " \t");
        } else if (left_marker(left, "o")) {
            start_marker = .aggregation;
            left = std.mem.trim(u8, left[0 .. left.len - 1], " \t");
        }
        const right_marker = struct {
            fn at(text: []const u8, marker: []const u8) bool {
                if (!std.mem.startsWith(u8, text, marker)) return false;
                const after = text[marker.len..];
                return after.len == 0 or std.ascii.isWhitespace(after[0]);
            }
        }.at;
        if (right_marker(right, "|>")) {
            end_marker = .extension;
            right = std.mem.trim(u8, right[2..], " \t");
        } else if (right_marker(right, ">")) {
            end_marker = .dependency;
            right = std.mem.trim(u8, right[1..], " \t");
        } else if (right_marker(right, "*")) {
            end_marker = .composition;
            right = std.mem.trim(u8, right[1..], " \t");
        } else if (right_marker(right, "o")) {
            end_marker = .aggregation;
            right = std.mem.trim(u8, right[1..], " \t");
        }
        // Split the relation title from the target. `firstColon` stays quote-aware.
        var title: u32 = none;
        if (scan.firstColon(right)) |parts| {
            title = try p.addLabel(.relation, parts.right);
            right = std.mem.trim(u8, parts.left, " \t");
        }
        const from = try p.relationSide(left, false);
        const to = try p.relationSide(right, true);
        if (p.relation_count == p.relations.len) return error.TooComplex;
        p.relations[p.relation_count] = .{
            .from = from.class,
            .to = to.class,
            .title = title,
            .start_label = from.multi,
            .end_label = to.multi,
            .start_marker = start_marker,
            .end_marker = end_marker,
            .dotted = split.dotted,
        };
        p.relation_count += 1;
        return true;
    }

    fn resolveStyles(p: *Parser) void {
        for (p.classes[0..p.class_count]) |*class| {
            for (class.classes[0..class.class_count]) |name| {
                for (p.class_defs[0..p.class_def_count]) |def| {
                    if (!std.mem.eql(u8, p.pool.slice(name), p.pool.slice(def.name))) continue;
                    class.style = class.style.merge(def.style);
                }
            }
        }
    }
};

/// Parses one class diagram. Unknown statements (namespaces, `click`, interactions) are
/// `error.Unsupported`; the document then shows the fence as source.
pub fn parse(source: []const u8, scratch: Scratch) Error!Model {
    var p: Parser = .{
        .source = source,
        .pool = .{ .buf = scratch.text },
        .classes = scratch.classes,
        .relations = scratch.relations,
        .notes = scratch.notes,
        .members = scratch.members,
        .methods = scratch.methods,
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
            if (!std.mem.eql(u8, line, "classDiagram") and !std.mem.eql(u8, line, "classDiagram-v2")) return error.Unsupported;
            p.header_seen = true;
            continue;
        }
        if (p.open_class != none) {
            if (line[0] == '}') {
                if (scan.skipSpace(line, 1) != line.len) return error.Unsupported;
                p.open_class = none;
                continue;
            }
            if (line[0] == '{') return error.Unsupported;
            try p.addMemberLine(p.open_class, line);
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
            try p.parseClassStatement(line[6..]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "style ")) {
            try p.parseStyleStatement(line[6..]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "note ")) {
            try p.parseNote(line[5..]);
            continue;
        }
        if (std.mem.startsWith(u8, line, "namespace ") or std.mem.startsWith(u8, line, "cssClass ")) return error.Unsupported;
        if (try p.parseRelation(line)) continue;
        // A bare `Class : member` adds one member (Mermaid's shorthand).
        if (scan.firstColon(line)) |parts| {
            const id = std.mem.trim(u8, parts.left, " \t");
            if (id.len > 0 and std.mem.indexOfScalar(u8, id, ' ') == null) {
                const class_index = try p.ensureClass(id);
                try p.addMemberLine(class_index, parts.right);
                continue;
            }
        }
        return error.Unsupported;
    }
    if (!p.header_seen) return error.Unsupported;
    if (p.open_class != none) return error.Syntax;
    p.resolveStyles();
    if (p.class_count == 0) return error.Unsupported;
    return .{
        .direction = p.direction,
        .classes = p.classes[0..p.class_count],
        .relations = p.relations[0..p.relation_count],
        .notes = p.notes[0..p.note_count],
        .members = p.members[0..p.member_count],
        .methods = p.methods[0..p.method_count],
        .labels = p.labels[0..p.label_count],
        .text = p.pool.buf[0..p.pool.len],
    };
}

/// One class's box geometry in CSS px, relative to the box's top-left corner. The four cases
/// (no rows, members only, methods only, both) are Mermaid's `classBox` branches.
pub const ClassMetrics = struct {
    width: f64 = 0,
    height: f64 = 0,
    annotation_y: f64 = 0,
    title_y: f64 = 0,
    divider1: f64 = 0,
    divider2: f64 = 0,
    members_top: f64 = 0,
    methods_top: f64 = 0,
    body_left: f64 = 0,
};

fn classMetrics(model: Model, boxes: []const LabelBox, index: u32) ClassMetrics {
    const class = model.classes[index];
    const title = boxes[class.title];
    const annotation = if (class.annotation != none) boxes[class.annotation] else LabelBox{};
    const pad = metrics.padding;
    const a = annotation.height;
    var body_width: f64 = 0;
    var members_height: f64 = 0;
    var methods_height: f64 = 0;
    for (model.members[class.member_start..][0..class.member_len]) |row| {
        const box = boxes[row.label];
        body_width = @max(body_width, box.width);
        members_height += box.height;
    }
    for (model.methods[class.method_start..][0..class.method_len]) |row| {
        const box = boxes[row.label];
        body_width = @max(body_width, box.width);
        methods_height += box.height;
    }
    // The union of the centred annotation/title and the left-aligned body: the title alone is
    // as wide as its text, while a body row is left-aligned at the box's centre.
    const centred_half = @max(annotation.width / 2, title.width / 2);
    const bbox_width = @max(centred_half, body_width) + centred_half;
    const has_members = class.member_len > 0;
    const has_methods = class.method_len > 0;
    var result: ClassMetrics = .{
        .width = bbox_width + 2 * pad,
        .body_left = pad,
        .annotation_y = pad + a / 2,
        .title_y = pad + a + title.height / 2,
    };
    if (!has_members and !has_methods) {
        result.height = a + title.height + 60;
        result.divider1 = pad + a + title.height + pad;
        result.divider2 = result.divider1 + 18;
    } else if (has_members and !has_methods) {
        result.height = a + title.height + members_height + 72;
        result.divider1 = pad + a + title.height + pad;
        result.members_top = result.divider1 + pad;
        result.divider2 = result.members_top + members_height + pad;
    } else if (!has_members and has_methods) {
        result.height = a + title.height + methods_height + 78;
        result.divider1 = pad + a + title.height + pad;
        result.divider2 = result.divider1 + 24;
        result.methods_top = result.divider2 + 18;
    } else {
        result.height = a + title.height + members_height + methods_height + 72;
        result.divider1 = pad + a + title.height + pad;
        result.members_top = result.divider1 + pad;
        result.divider2 = result.members_top + members_height + pad;
        result.methods_top = result.divider2 + pad;
    }
    return result;
}

fn noteMetrics(box: LabelBox) LabelBox {
    return .{
        .width = box.width + 2 * metrics.note_padding,
        .height = box.height + 2 * metrics.note_padding,
        .lines = box.lines,
    };
}

fn unit(from: primitive.Point, to: primitive.Point) primitive.Point {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 1e-9) return .{ .x = 0, .y = 1 };
    return .{ .x = dx / len, .y = dy / len };
}

/// Mermaid's `calcTerminalLabelPosition`: 35 px along the edge, 15 px to one side, then the
/// midpoint with the endpoint (end labels also shift by Mermaid's -5,-5).
fn terminalLabel(points: []const primitive.Point, from_end: bool) primitive.Point {
    assert(points.len >= 2);
    const origin = if (from_end) points[points.len - 1] else points[0];
    var travelled: f64 = 0;
    var index: usize = if (from_end) points.len - 1 else 0;
    var previous = origin;
    var center = origin;
    const target: f64 = 35;
    while (true) {
        if (from_end and index == 0) break;
        if (!from_end and index + 1 >= points.len) break;
        const next = if (from_end) index - 1 else index + 1;
        const dx = points[next].x - previous.x;
        const dy = points[next].y - previous.y;
        const segment = @sqrt(dx * dx + dy * dy);
        if (travelled + segment >= target) {
            const t = if (segment > 0) (target - travelled) / segment else 0;
            center = .{ .x = previous.x + dx * t, .y = previous.y + dy * t };
            break;
        }
        travelled += segment;
        index = next;
        previous = points[index];
        center = previous;
    }
    const angle = std.math.atan2(origin.y - center.y, origin.x - center.x);
    const d: f64 = 15;
    var x = @sin(angle) * d + (origin.x + center.x) / 2;
    var y = -@cos(angle) * d + (origin.y + center.y) / 2;
    if (from_end) {
        x -= 5;
        y -= 5;
    }
    return .{ .x = x, .y = y };
}

fn addMarker(scratch: *primitive.Scratch, tip: primitive.Point, toward_node: primitive.Point, marker: Marker) Error!void {
    if (marker == .none) return;
    const rotation: f32 = @floatCast(std.math.atan2(toward_node.y, toward_node.x));
    const length: f64 = if (marker == .dependency) 9 else 17;
    const center = primitive.Point{ .x = tip.x - toward_node.x * length / 2, .y = tip.y - toward_node.y * length / 2 };
    switch (marker) {
        .none => {},
        .extension => try scratch.addBox(.{
            .x = center.x - length / 2,
            .y = center.y - 6,
            .width = length,
            .height = 12,
            .rotation = rotation,
            .shape = .triangle,
            .fill_alpha = 0,
            .border = .edge,
            .border_width = 1,
        }),
        .composition => try scratch.addBox(.{
            .x = center.x - length / 2,
            .y = center.y - 6,
            .width = length,
            .height = 12,
            .rotation = rotation,
            .shape = .diamond,
            .fill = .edge,
        }),
        .aggregation => try scratch.addBox(.{
            .x = center.x - length / 2,
            .y = center.y - 6,
            .width = length,
            .height = 12,
            .rotation = rotation,
            .shape = .diamond,
            .fill_alpha = 0,
            .border = .edge,
            .border_width = 1,
        }),
        .lollipop => try scratch.addBox(.{
            .x = tip.x - toward_node.x * 6 - 6,
            .y = tip.y - toward_node.y * 6 - 6,
            .width = 12,
            .height = 12,
            .shape = .ellipse,
            .fill = .node_fill,
            .border = .edge,
            .border_width = 1,
        }),
        .dependency => {
            const side = primitive.Point{ .x = -toward_node.y, .y = toward_node.x };
            const wing = primitive.Point{
                .x = tip.x - toward_node.x * length,
                .y = tip.y - toward_node.y * length,
            };
            try scratch.addLine(.{
                .a = tip,
                .b = .{ .x = wing.x + side.x * 6, .y = wing.y + side.y * 6 },
                .width = 1.3,
                .paint = .edge,
            });
            try scratch.addLine(.{
                .a = tip,
                .b = .{ .x = wing.x - side.x * 6, .y = wing.y - side.y * 6 },
                .width = 1.3,
                .paint = .edge,
            });
        },
    }
}

fn addRelation(
    model: Model,
    relation: Relation,
    routed: layered.EdgePlacement,
    placed_layout: layered.Layout,
    scratch: *primitive.Scratch,
    scene_scratch: *scene.Scratch,
) Error!void {
    const from = placed_layout.nodes[relation.from];
    const to = placed_layout.nodes[relation.to];
    const raw = placed_layout.points[routed.points_start..][0..routed.points_len];
    var route_len: u32 = 0;
    if (relation.from == relation.to) {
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
    const color = if (relation.style.stroke) |stroke| stroke.withAlpha(relation.style.stroke_alpha orelse 255) else null;
    const dash: f64 = if (relation.style.dashed) |dashed|
        (if (dashed) relation.style.dash_len orelse 3 else 0)
    else if (relation.dotted)
        3
    else
        0;
    primitive.addPolyline(scratch, points, if (relation.style.stroke_width) |width| width else metrics.stroke_width, dash, .edge, color) catch return error.TooComplex;
    if (points.len >= 2) {
        const start_toward = unit(points[1], points[0]);
        const end_toward = unit(points[points.len - 2], points[points.len - 1]);
        try addMarker(scratch, points[0], start_toward, relation.start_marker);
        try addMarker(scratch, points[points.len - 1], end_toward, relation.end_marker);
    }
    if (relation.title != none) {
        const title = model.labels[relation.title];
        try scratch.addText(.{
            .text = title.text,
            .x = routed.label_x,
            .y = routed.label_y,
            .width = routed.label_width,
            .height = routed.label_height,
            .paint = .class_text,
            .color = relation.style.color,
            .style = .{ .bold = relation.style.bold orelse false },
            .background = .node_label_bg,
        });
    }
    if (points.len >= 2) {
        const terminals = [_]struct { label: u32, end: bool }{
            .{ .label = relation.start_label, .end = false },
            .{ .label = relation.end_label, .end = true },
        };
        for (terminals) |terminal| {
            if (terminal.label == none) continue;
            const point = terminalLabel(points, terminal.end);
            try scratch.addText(.{
                .text = model.labels[terminal.label].text,
                .x = point.x,
                .y = point.y,
                .width = 0,
                .height = 0,
                .paint = .class_text,
                .style = .{ .font_css = metrics.terminal_font_css_px },
            });
        }
    }
}

fn addNoteEdge(routed: layered.EdgePlacement, placed_layout: layered.Layout, from_note: u32, class_index: u32, scratch: *primitive.Scratch, scene_scratch: *scene.Scratch) Error!void {
    const note = placed_layout.nodes[from_note];
    const class = placed_layout.nodes[class_index];
    const raw = placed_layout.points[routed.points_start..][0..routed.points_len];
    var route_len: u32 = 0;
    const start_toward = if (raw.len > 0) raw[0] else primitive.Point{ .x = class.x, .y = class.y };
    const end_toward = if (raw.len > 0) raw[raw.len - 1] else primitive.Point{ .x = note.x, .y = note.y };
    scene_scratch.route[0] = primitive.clipRect(note.x, note.y, note.width, note.height, start_toward);
    route_len = 1;
    for (raw) |point| {
        if (route_len == scene_scratch.route.len) return error.TooComplex;
        scene_scratch.route[route_len] = point;
        route_len += 1;
    }
    if (route_len == scene_scratch.route.len) return error.TooComplex;
    scene_scratch.route[route_len] = primitive.clipRect(class.x, class.y, class.width, class.height, end_toward);
    route_len += 1;
    scene_scratch.point_len = 0;
    scene.flattenRoute(scene_scratch.points, &scene_scratch.point_len, scene_scratch.route[0..route_len]) catch return error.TooComplex;
    primitive.addPolyline(scratch, scene_scratch.points[0..scene_scratch.point_len], metrics.stroke_width, 3, .edge, null) catch return error.TooComplex;
}

fn addClass(
    model: Model,
    class_index: u32,
    placed: layered.NodePlacement,
    class_metrics: ClassMetrics,
    boxes: []const LabelBox,
    scratch: *primitive.Scratch,
) Error!void {
    const class = model.classes[class_index];
    const left = placed.x - placed.width / 2;
    const top = placed.y - placed.height / 2;
    const fill = class.style.fill;
    const stroke = class.style.stroke;
    const color = class.style.color;
    const border_width = if (class.style.stroke_width) |width| width else metrics.stroke_width;
    const dashed = class.style.dashed orelse false;
    const dash_len = class.style.dash_len orelse 3.0;
    const stroke_color = if (stroke) |c| c.withAlpha(class.style.stroke_alpha orelse 255) else null;
    try scratch.addBox(.{
        .x = left,
        .y = top,
        .width = placed.width,
        .height = placed.height,
        .fill = .node_fill,
        .fill_color = fill,
        .fill_alpha = class.style.fill_alpha orelse 255,
        .border = .node_stroke,
        .border_color = stroke,
        .border_alpha = class.style.stroke_alpha orelse 255,
        .border_width = if (dashed) 0 else border_width,
        .dash = if (dashed) dash_len else 0,
    });
    if (dashed) {
        const corners = [_]primitive.Point{
            .{ .x = left, .y = top },
            .{ .x = left + placed.width, .y = top },
            .{ .x = left + placed.width, .y = top + placed.height },
            .{ .x = left, .y = top + placed.height },
        };
        for (corners, 0..) |corner, index| {
            try scratch.addLine(.{ .a = corner, .b = corners[(index + 1) % corners.len], .width = border_width, .paint = .node_stroke, .color = stroke_color, .dash = dash_len });
        }
    }
    try scratch.addLine(.{ .a = .{ .x = left, .y = top + class_metrics.divider1 }, .b = .{ .x = left + placed.width, .y = top + class_metrics.divider1 }, .width = border_width, .paint = .node_stroke, .color = stroke_color });
    if (class_metrics.divider2 > 0) {
        try scratch.addLine(.{ .a = .{ .x = left, .y = top + class_metrics.divider2 }, .b = .{ .x = left + placed.width, .y = top + class_metrics.divider2 }, .width = border_width, .paint = .node_stroke, .color = stroke_color });
    }
    if (class.annotation != none) {
        const label = model.labels[class.annotation];
        try scratch.addText(.{
            .text = label.text,
            .x = placed.x,
            .y = top + class_metrics.annotation_y,
            .width = boxes[class.annotation].width,
            .height = boxes[class.annotation].height,
            .paint = .class_text,
            .color = color,
            .style = .{ .bold = class.style.bold orelse false },
        });
    }
    try scratch.addText(.{
        .text = model.labels[class.title].text,
        .x = placed.x,
        .y = top + class_metrics.title_y,
        .width = boxes[class.title].width,
        .height = boxes[class.title].height,
        .paint = .class_text,
        .color = color,
        .style = .{ .bold = if (class.style.bold) |bold| bold else true },
    });
    var y = top + class_metrics.members_top;
    for (model.members[class.member_start..][0..class.member_len]) |row| {
        const box = boxes[row.label];
        try scratch.addText(.{
            .text = model.labels[row.label].text,
            .x = left + class_metrics.body_left + box.width / 2,
            .y = y + box.height / 2,
            .width = box.width,
            .height = box.height,
            .alignment = .left,
            .paint = .class_text,
            .color = color,
            .style = .{ .bold = class.style.bold orelse false },
        });
        y += box.height;
    }
    y = top + class_metrics.methods_top;
    for (model.methods[class.method_start..][0..class.method_len]) |row| {
        const box = boxes[row.label];
        try scratch.addText(.{
            .text = model.labels[row.label].text,
            .x = left + class_metrics.body_left + box.width / 2,
            .y = y + box.height / 2,
            .width = box.width,
            .height = box.height,
            .alignment = .left,
            .paint = .class_text,
            .color = color,
            .style = .{ .bold = class.style.bold orelse false },
        });
        y += box.height;
    }
}

fn addNote(model: Model, note: Note, placed: layered.NodePlacement, boxes: []const LabelBox, scratch: *primitive.Scratch) Error!void {
    const left = placed.x - placed.width / 2;
    const top = placed.y - placed.height / 2;
    try scratch.addBox(.{
        .x = left,
        .y = top,
        .width = placed.width,
        .height = placed.height,
        .fill = .note_fill,
        .border = .note_stroke,
        .border_width = 1,
    });
    const box = boxes[note.label];
    try scratch.addText(.{
        .text = model.labels[note.label].text,
        .x = placed.x,
        .y = placed.y,
        .width = box.width,
        .height = box.height,
        .wrap = metrics.note_wrap,
        .paint = .note_text,
    });
}

/// Lays out a class diagram: measured class boxes and relation labels through dagre, then the
/// classic box geometry, relation curves and markers, multiplicities and notes.
pub fn layout(
    model: Model,
    label_boxes: []const LabelBox,
    scratch: *Scratch,
    prim: *primitive.Scratch,
    scene_scratch: *scene.Scratch,
    layered_scratch: *layered.Scratch,
) Error!primitive.Scene {
    assert(label_boxes.len == model.labels.len);
    if (model.classes.len > scratch.node_sizes.len or model.relations.len + model.notes.len > scratch.edge_boxes.len) return error.TooComplex;
    prim.reset();
    const node_count = model.classes.len + model.notes.len;
    for (model.classes, 0..) |_, index| {
        const class_metrics = classMetrics(model, label_boxes, @intCast(index));
        scratch.metrics[index] = class_metrics;
        scratch.node_sizes[index] = .{ .width = class_metrics.width, .height = class_metrics.height };
    }
    for (model.notes, 0..) |note, index| {
        scratch.node_sizes[model.classes.len + index] = noteMetrics(label_boxes[note.label]);
    }
    var edge_count: u32 = 0;
    for (model.relations) |relation| {
        scratch.edge_specs[edge_count] = .{ .from = relation.from, .to = relation.to };
        scratch.edge_boxes[edge_count] = if (relation.title != none) label_boxes[relation.title] else .{};
        edge_count += 1;
    }
    for (model.notes, 0..) |note, index| {
        scratch.edge_specs[edge_count] = .{ .from = @intCast(model.classes.len + index), .to = note.class };
        scratch.edge_boxes[edge_count] = .{};
        edge_count += 1;
    }
    const result = primitive.runLayered(
        scratch.node_sizes[0..node_count],
        scratch.edge_specs[0..edge_count],
        scratch.edge_boxes[0..edge_count],
        .{ .rankdir = model.direction, .node_spacing = 50, .rank_spacing = 50, .margin = 8 },
        scratch.layout_nodes,
        scratch.layout_edges,
        layered_scratch,
    ) catch return error.TooComplex;
    for (model.classes, 0..) |_, index| {
        try addClass(model, @intCast(index), result.nodes[index], scratch.metrics[index], label_boxes, prim);
    }
    for (model.relations, 0..) |relation, index| {
        try addRelation(model, relation, result.edges[index], result, prim, scene_scratch);
    }
    var edge_index: u32 = @intCast(model.relations.len);
    for (model.notes, 0..) |note, index| {
        try addNoteEdge(result.edges[edge_index], result, @intCast(model.classes.len + index), note.class, prim, scene_scratch);
        edge_index += 1;
    }
    for (model.notes, 0..) |note, index| {
        try addNote(model, note, result.nodes[model.classes.len + index], label_boxes, prim);
    }
    return primitive.finish(prim, 8);
}

test "class: the reference fixture parses its classes, relations and note" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const source =
        "classDiagram\n" ++
        "    class Animal {\n" ++
        "        +String name\n" ++
        "        +int age\n" ++
        "        +makeSound() void\n" ++
        "    }\n" ++
        "    class Dog {\n" ++
        "        +String breed\n" ++
        "        +bark()\n" ++
        "    }\n" ++
        "    class Cat\n" ++
        "    Animal <|-- Dog\n" ++
        "    Animal <|-- Cat\n" ++
        "    Dog *-- Tail : has\n" ++
        "    Animal o-- Food : eats\n" ++
        "    Cat \"1\" -- \"many\" Dog : chases\n" ++
        "    note for Cat \"independent\"\n";
    const model = try parse(source, scratch);
    try testing.expectEqual(@as(usize, 5), model.classes.len);
    try testing.expectEqual(@as(usize, 5), model.relations.len);
    try testing.expectEqual(@as(usize, 1), model.notes.len);
    try testing.expectEqual(Marker.extension, model.relations[0].start_marker);
    try testing.expectEqual(Marker.composition, model.relations[2].start_marker);
    try testing.expectEqual(Marker.aggregation, model.relations[3].start_marker);
    try testing.expect(model.relations[4].start_label != none);
    try testing.expect(model.relations[4].end_label != none);
    const title = model.labels[model.relations[2].title].text;
    try testing.expectEqualStrings("has", model.text[title.start..][0..title.len]);
    // The member labels are the canonical Mermaid text: `+makeSound() : void`.
    const animal = model.classes[0];
    try testing.expectEqual(@as(u32, 2), animal.member_len);
    try testing.expectEqual(@as(u32, 1), animal.method_len);
    const method = model.labels[model.methods[animal.method_start].label].text;
    try testing.expectEqualStrings("+makeSound() : void", model.text[method.start..][0..method.len]);
}

test "class: Mermaid's classic box geometry" {
    const testing = std.testing;
    var labels = [_]Label{
        .{ .text = .{}, .kind = .title },
        .{ .text = .{}, .kind = .member },
        .{ .text = .{}, .kind = .member },
        .{ .text = .{}, .kind = .method },
    };
    var members = [_]Member{ .{ .label = 1 }, .{ .label = 2 } };
    var methods = [_]Member{.{ .label = 3 }};
    var classes = [_]Class{.{
        .id = .{},
        .title = 0,
        .member_start = 0,
        .member_len = 2,
        .method_start = 0,
        .method_len = 1,
    }};
    const model: Model = .{
        .classes = &classes,
        .members = &members,
        .methods = &methods,
        .labels = &labels,
    };
    const boxes = [_]LabelBox{
        .{ .width = 60, .height = 24 },
        .{ .width = 120, .height = 24 },
        .{ .width = 80, .height = 24 },
        .{ .width = 190, .height = 24 },
    };
    const full = classMetrics(model, &boxes, 0);
    try testing.expectApproxEqAbs(@as(f64, 244), full.width, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 168), full.height, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 48), full.divider1, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 120), full.divider2, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 60), full.members_top, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 132), full.methods_top, 1e-9);
    // A title-only box is the title-wide extra-members box (30 + 24 = 54 wide, 84 tall).
    const title_only_boxes = [_]LabelBox{.{ .width = 30, .height = 24 }};
    classes[0] = .{ .id = .{}, .title = 0 };
    const title_only = classMetrics(model, &title_only_boxes, 0);
    try testing.expectApproxEqAbs(@as(f64, 54), title_only.width, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 84), title_only.height, 1e-9);
}

test "class: layout places boxes, markers and a note" {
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
        "classDiagram\n" ++
        "    class A\n" ++
        "    class B\n" ++
        "    A <|-- B\n" ++
        "    note for A \"hello\"\n";
    const model = try parse(source, scratch);
    for (model.labels, 0..) |label, index| {
        const text = model.text[label.text.start..][0..label.text.len];
        scratch.label_boxes[index] = .{
            .width = @floatFromInt(10 + text.len * 8),
            .height = switch (label.kind) {
                .multiplicity => 16.5,
                else => 24,
            },
        };
    }
    const result = try layout(model, scratch.label_boxes[0..model.labels.len], &scratch, &prim, &scene_scratch, &layered_scratch);
    try testing.expect(result.width > 0 and result.height > 0);
    var note_wrapped = false;
    for (result.texts) |run| {
        if (run.wrap == metrics.note_wrap) note_wrapped = true;
    }
    try testing.expect(note_wrapped);
    try testing.expect(result.boxes.len >= 3);
    try testing.expect(result.texts.len >= 3);
}

test "class: arbitrary input never crashes the parser" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prng = std.Random.DefaultPrng.init(0xc1a55);
    const random = prng.random();
    var buffer: [512]u8 = undefined;
    for (0..500) |_| {
        const len = random.intRangeAtMost(usize, 0, buffer.len);
        random.bytes(buffer[0..len]);
        _ = parse(buffer[0..len], scratch) catch {};
    }
    const snippets = [_][]const u8{
        "classDiagram\nclass A {\n",
        "classDiagram\nA <|--\n",
        "classDiagram\n\n",
        "classDiagram\nclassDef x\n",
        "classDiagram\nA \"x\" -- B\n",
        "classDiagram\nnote for\n",
    };
    for (snippets) |snippet| _ = parse(snippet, scratch) catch {};
}

test "class: a ::: style applies without creating a class" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const source =
        "classDiagram\n" ++
        "class Service {\n+run()\n}\n" ++
        "class Plugin {\n+start()\n}\n" ++
        "class Cache {\n+get()\n}\n" ++
        "Service ()-- Plugin : implements\n" ++
        "Service ..> Cache : uses\n" ++
        "Cache --* Plugin : owns\n" ++
        "classDef hot fill:#ffe0e0,stroke:#c00000,color:#900000\n" ++
        "class Service:::hot\n";
    const model = try parse(source, scratch);
    try testing.expectEqual(@as(usize, 3), model.classes.len);
    try testing.expectEqual(@as(usize, 1), model.classes[0].class_count);
    try testing.expect(model.classes[0].style.fill != null);
    try testing.expectEqual(@as(u8, 0xC0), model.classes[0].style.stroke.?.r);
    try testing.expect(model.classes[1].style.fill == null);
}
