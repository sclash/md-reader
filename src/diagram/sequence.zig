//! Mermaid sequence diagrams (DESIGN §13, M8 task 8b): the bounded line parser and a Zig port of
//! Mermaid 12's classic sequence layout — participants and actors, every documented arrow kind,
//! activations (explicit and `+`/`-` shorthand), notes, and `loop`/`alt`/`opt`/`par` blocks.
//!
//! CSS px throughout, exactly as Mermaid computes them: 150×65 actor boxes, 50 px actor margins,
//! 10 px box margins, 5 px box text margins, 10 px notes, 10 px activation widths, 50×20 block
//! labels and 50/10 px diagram margins. Text is measured by the document with our shaper; the
//! document lays the labels out again when it draws them, so nothing here allocates or reads
//! colours. Coordinates here start at the top-left actor box; `layout` adds the diagram margins.
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

pub const none = std.math.maxInt(u32);
pub const Error = error{ Unsupported, Syntax, TooComplex };

/// Mermaid's `classic` sequence metrics (v12's schema with `look: classic`, the GitHub look). The
/// font is 16 px; `line_height` is our approximation of Mermaid's ~18 px text box (our shaper's
/// 1.5 line box would make every message 6 px taller than the browser's).
pub const metrics = struct {
    pub const font_css_px: f64 = 16;
    pub const line_height: f64 = 1.2;
    pub const actor_width: f64 = 150;
    pub const actor_height: f64 = 65;
    pub const actor_margin: f64 = 50;
    pub const box_margin: f64 = 10;
    pub const box_text_margin: f64 = 5;
    pub const note_margin: f64 = 10;
    pub const activation_width: f64 = 10;
    pub const label_box_width: f64 = 50;
    pub const label_box_height: f64 = 20;
    pub const diagram_margin_x: f64 = 50;
    pub const diagram_margin_y: f64 = 10;
    pub const bottom_margin_adj: f64 = 1;
    pub const wrap_padding: f64 = 10;
};

pub const ActorKind = enum(u8) { participant, actor };

pub const Placement = enum(u8) { left_of, right_of, over };

pub const BlockKind = enum(u8) { loop, alt, opt, par };

/// The canonical Mermaid sequence arrow operators (`->`, `-->`, `->>`, `-->>`, `-x`, `--x`, `-)`,
/// `--)`, `<<->>`, `<<-->>`).
pub const Arrow = enum(u8) {
    line,
    dotted_line,
    arrow,
    dotted_arrow,
    cross,
    dotted_cross,
    open_arrow,
    dotted_open_arrow,
    both,
    dotted_both,

    pub fn dotted(self: Arrow) bool {
        return switch (self) {
            .dotted_line, .dotted_arrow, .dotted_cross, .dotted_open_arrow, .dotted_both => true,
            .line, .arrow, .cross, .open_arrow, .both => false,
        };
    }

    pub const Head = enum(u8) { none, filled, open, cross };

    /// The head at the arrow's end (the `to` side).
    pub fn endHead(self: Arrow) Head {
        return switch (self) {
            .line, .dotted_line => .none,
            .arrow, .dotted_arrow, .both, .dotted_both => .filled,
            .open_arrow, .dotted_open_arrow => .open,
            .cross, .dotted_cross => .cross,
        };
    }

    /// The head at the arrow's start (only the bidirectional operators have one).
    pub fn startHead(self: Arrow) Head {
        return switch (self) {
            .both, .dotted_both => .filled,
            else => .none,
        };
    }
};

pub const TextRef = struct { start: u32 = 0, len: u32 = 0 };

pub const Actor = struct {
    id: TextRef,
    label: TextRef,
    label_index: u32 = none,
    kind: ActorKind = .participant,
};

pub const EventKind = enum(u8) { message, note, activate, deactivate, block_start, block_section, block_end };

pub const Event = struct {
    kind: EventKind,
    from: u32 = none,
    to: u32 = none,
    /// An index into `Model.labels`; `none` for an empty message label or an event without text.
    label_index: u32 = none,
    arrow: Arrow = .arrow,
    /// `A->>+B`: start an activation on `to` after this message.
    activation: bool = false,
    /// `B->>-A`: end `from`'s innermost activation after this message.
    deactivation: bool = false,
    placement: Placement = .over,
    block: BlockKind = .loop,
    /// The autonumber shown in the circle at this message's source (0 when unnumbered).
    number: f64 = 0,
    numbered: bool = false,
};

/// A parsed sequence diagram: slices into the scratch buffers, in source order. Actors are in
/// first-use order (explicit declarations and message endpoints alike).
pub const Model = struct {
    actors: []const Actor = &.{},
    events: []const Event = &.{},
    /// Every measured label (actor names, message/note text, block titles); the document fills a
    /// `LabelBox` for each, in order.
    labels: []const TextRef = &.{},
    text: []const u8 = &.{},
    title_index: u32 = none,
};

pub const LabelBox = @import("label.zig").LabelBox;

pub const Scratch = struct {
    actors: []Actor,
    events: []Event,
    labels: []TextRef,
    text: []u8,
    /// The measured label boxes, filled by the document before `layout`.
    label_boxes: []LabelBox,
    // Layout output, sized by the event cap.
    placed_actors: []PlacedActor,
    placed_messages: []PlacedMessage,
    placed_notes: []PlacedNote,
    placed_activations: []PlacedActivation,
    placed_blocks: []PlacedBlock,
    placed_sections: []PlacedSection,
    // Layout scratch.
    open_blocks: []OpenBlock,
    open_activations: []OpenActivation,
    actor_widths: []f64,
    actor_x: []f64,
    actor_margins: []f64,
    actor_max_message: []f64,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        var scratch: Scratch = undefined;
        scratch.actors = try allocator.alloc(Actor, limits.diagram_sequence_actors_max);
        errdefer allocator.free(scratch.actors);
        scratch.events = try allocator.alloc(Event, limits.diagram_sequence_events_max);
        errdefer allocator.free(scratch.events);
        scratch.labels = try allocator.alloc(TextRef, limits.diagram_sequence_labels_max);
        errdefer allocator.free(scratch.labels);
        scratch.text = try allocator.alloc(u8, limits.diagram_text_bytes_max);
        errdefer allocator.free(scratch.text);
        scratch.label_boxes = try allocator.alloc(LabelBox, limits.diagram_sequence_labels_max);
        errdefer allocator.free(scratch.label_boxes);
        scratch.placed_actors = try allocator.alloc(PlacedActor, limits.diagram_sequence_actors_max);
        errdefer allocator.free(scratch.placed_actors);
        scratch.placed_messages = try allocator.alloc(PlacedMessage, limits.diagram_sequence_events_max);
        errdefer allocator.free(scratch.placed_messages);
        scratch.placed_notes = try allocator.alloc(PlacedNote, limits.diagram_sequence_events_max);
        errdefer allocator.free(scratch.placed_notes);
        scratch.placed_activations = try allocator.alloc(PlacedActivation, limits.diagram_sequence_events_max);
        errdefer allocator.free(scratch.placed_activations);
        scratch.placed_blocks = try allocator.alloc(PlacedBlock, limits.diagram_sequence_blocks_max);
        errdefer allocator.free(scratch.placed_blocks);
        scratch.placed_sections = try allocator.alloc(PlacedSection, limits.diagram_sequence_events_max);
        errdefer allocator.free(scratch.placed_sections);
        scratch.open_blocks = try allocator.alloc(OpenBlock, limits.diagram_sequence_nesting_max);
        errdefer allocator.free(scratch.open_blocks);
        scratch.open_activations = try allocator.alloc(OpenActivation, limits.diagram_sequence_events_max);
        errdefer allocator.free(scratch.open_activations);
        scratch.actor_widths = try allocator.alloc(f64, limits.diagram_sequence_actors_max);
        errdefer allocator.free(scratch.actor_widths);
        scratch.actor_x = try allocator.alloc(f64, limits.diagram_sequence_actors_max);
        errdefer allocator.free(scratch.actor_x);
        scratch.actor_margins = try allocator.alloc(f64, limits.diagram_sequence_actors_max);
        errdefer allocator.free(scratch.actor_margins);
        scratch.actor_max_message = try allocator.alloc(f64, limits.diagram_sequence_actors_max);
        errdefer allocator.free(scratch.actor_max_message);
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.actors);
        allocator.free(scratch.events);
        allocator.free(scratch.labels);
        allocator.free(scratch.text);
        allocator.free(scratch.label_boxes);
        allocator.free(scratch.placed_actors);
        allocator.free(scratch.placed_messages);
        allocator.free(scratch.placed_notes);
        allocator.free(scratch.placed_activations);
        allocator.free(scratch.placed_blocks);
        allocator.free(scratch.placed_sections);
        allocator.free(scratch.open_blocks);
        allocator.free(scratch.open_activations);
        allocator.free(scratch.actor_widths);
        allocator.free(scratch.actor_x);
        allocator.free(scratch.actor_margins);
        allocator.free(scratch.actor_max_message);
        scratch.* = undefined;
    }
};

pub const Point = struct { x: f64, y: f64 };

pub const PlacedActor = struct {
    actor: u32,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    /// The footer box's top (the lifeline's end); `layout` adds the margins.
    footer_y: f64,
    lifeline_top: f64,
};

pub const PlacedMessage = struct {
    event: u32,
    /// The line's endpoints (after Mermaid's activation and arrowhead adjustments).
    x1: f64,
    x2: f64,
    y: f64,
    /// The label's center and measured box.
    text_x: f64,
    text_y: f64,
    text_width: f64,
    text_height: f64,
    /// The source actor's lifeline center (the autonumber circle sits here) and whether the
    /// number circle is drawn.
    number_x: f64,
    numbered: bool,
    /// The two participants' activation bounds (for enclosing block widths).
    bounds_min: f64,
    bounds_max: f64,
};

pub const PlacedNote = struct { event: u32, x: f64, y: f64, width: f64, height: f64 };

pub const PlacedActivation = struct { actor: u32, x: f64, top: f64, bottom: f64 };

pub const PlacedBlock = struct {
    kind: BlockKind,
    event: u32,
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
    title_index: u32 = none,
};

pub const PlacedSection = struct { block: u32, y: f64, label_index: u32 = none };

pub const Scene = struct {
    width: f64 = 0,
    height: f64 = 0,
    actors: []const PlacedActor = &.{},
    messages: []const PlacedMessage = &.{},
    notes: []const PlacedNote = &.{},
    activations: []const PlacedActivation = &.{},
    blocks: []const PlacedBlock = &.{},
    sections: []const PlacedSection = &.{},
    title_index: u32 = none,
    title_x: f64 = 0,
    title_y: f64 = 0,
};

const OpenActivation = struct { actor: u32, x: f64, top: f64 };

const OpenBlock = struct {
    kind: BlockKind,
    event: u32,
    index: u32,
    x1: f64,
    x2: f64,
    y1: f64,
    content_bottom: f64,
};

const Parser = struct {
    source: []const u8,
    offset: usize = 0,
    actors: []Actor,
    actor_count: u32 = 0,
    events: []Event,
    event_count: u32 = 0,
    labels: []TextRef,
    label_count: u32 = 0,
    text: []u8,
    text_len: u32 = 0,
    title_index: u32 = none,
    blocks: [limits.diagram_sequence_nesting_max]BlockKind = undefined,
    block_count: u32 = 0,
    autonumber: bool = false,
    next_number: f64 = 1,
    number_step: f64 = 1,

    fn model(parser: *const Parser) Model {
        return .{
            .actors = parser.actors[0..parser.actor_count],
            .events = parser.events[0..parser.event_count],
            .labels = parser.labels[0..parser.label_count],
            .text = parser.text[0..parser.text_len],
            .title_index = parser.title_index,
        };
    }

    fn eventBytes(parser: *const Parser, ref: TextRef) []const u8 {
        return parser.text[ref.start..][0..ref.len];
    }

    fn addText(parser: *Parser, bytes: []const u8) Error!TextRef {
        if (parser.text_len + bytes.len > parser.text.len) return error.TooComplex;
        const start = parser.text_len;
        @memcpy(parser.text[start..][0..bytes.len], bytes);
        parser.text_len += @intCast(bytes.len);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    fn addLabel(parser: *Parser, bytes: []const u8) Error!u32 {
        if (bytes.len == 0) return none;
        if (parser.label_count == parser.labels.len) return error.TooComplex;
        parser.labels[parser.label_count] = try parser.addText(bytes);
        parser.label_count += 1;
        return parser.label_count - 1;
    }

    fn findActor(parser: *const Parser, id: []const u8) ?u32 {
        for (parser.actors[0..parser.actor_count], 0..) |actor, index| {
            if (std.mem.eql(u8, parser.eventBytes(actor.id), id)) return @intCast(index);
        }
        return null;
    }

    fn addActor(parser: *Parser, id: []const u8, kind: ?ActorKind, alias: ?[]const u8) Error!u32 {
        if (parser.findActor(id)) |index| {
            const actor = &parser.actors[index];
            if (kind) |k| actor.kind = k;
            if (alias) |name| {
                actor.label = try parser.addText(name);
                actor.label_index = try parser.addLabel(name);
            }
            return index;
        }
        if (parser.actor_count == parser.actors.len) return error.TooComplex;
        const label_bytes = alias orelse id;
        parser.actors[parser.actor_count] = .{
            .id = try parser.addText(id),
            .label = try parser.addText(label_bytes),
            .label_index = try parser.addLabel(label_bytes),
            .kind = kind orelse .participant,
        };
        parser.actor_count += 1;
        return parser.actor_count - 1;
    }

    fn addEvent(parser: *Parser, event: Event) Error!u32 {
        if (parser.event_count == parser.events.len) return error.TooComplex;
        parser.events[parser.event_count] = event;
        parser.event_count += 1;
        return parser.event_count - 1;
    }

    fn numberMessage(parser: *Parser, event: *Event) void {
        if (!parser.autonumber) return;
        event.numbered = true;
        event.number = parser.next_number;
        parser.next_number += parser.number_step;
    }
};

/// The first non-empty, non-comment line must be `sequenceDiagram`; anything else is
/// `error.Unsupported` (the caller draws the fence's source).
pub fn parse(source: []const u8, scratch: Scratch) Error!Model {
    var parser: Parser = .{ .source = source, .actors = scratch.actors, .events = scratch.events, .labels = scratch.labels, .text = scratch.text };
    var saw_header = false;
    while (nextLine(&parser)) |raw| {
        const line = trimComment(raw);
        if (line.len == 0) continue;
        if (!saw_header) {
            if (!std.ascii.startsWithIgnoreCase(line, "sequencediagram")) return error.Unsupported;
            saw_header = true;
            continue;
        }
        try parseLine(&parser, line);
    }
    if (!saw_header) return error.Unsupported;
    if (parser.block_count != 0) return error.Syntax;
    if (parser.actor_count == 0) return error.Syntax;
    return parser.model();
}

fn nextLine(parser: *Parser) ?[]const u8 {
    if (parser.offset >= parser.source.len) return null;
    const start = parser.offset;
    const end = std.mem.indexOfScalarPos(u8, parser.source, start, '\n') orelse parser.source.len;
    parser.offset = end + 1;
    var line = parser.source[start..end];
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    return line;
}

fn trimComment(raw: []const u8) []const u8 {
    const line = std.mem.trim(u8, raw, " \t");
    if (line.len >= 2 and line[0] == '%' and line[1] == '%') return "";
    if (line.len > 0 and line[0] == '#') return "";
    if (std.mem.indexOf(u8, line, "%%")) |comment| return std.mem.trim(u8, line[0..comment], " \t");
    return line;
}

/// `rest` without its first `keyword` (ASCII case-insensitive), when the keyword is a whole word.
fn restAfter(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, keyword)) return null;
    if (line.len > keyword.len and line[keyword.len] != ' ' and line[keyword.len] != '\t') return null;
    return std.mem.trim(u8, line[keyword.len..], " \t");
}

fn parseLine(parser: *Parser, line: []const u8) Error!void {
    if (restAfter(line, "participant")) |rest| return parseParticipant(parser, rest, .participant);
    if (restAfter(line, "actor")) |rest| return parseParticipant(parser, rest, .actor);
    if (restAfter(line, "note")) |rest| return parseNote(parser, rest);
    if (restAfter(line, "activate")) |rest| return parseActivation(parser, rest, .activate);
    if (restAfter(line, "deactivate")) |rest| return parseActivation(parser, rest, .deactivate);
    if (restAfter(line, "autonumber")) |rest| return parseAutonumber(parser, rest);
    if (restAfter(line, "title")) |rest| {
        parser.title_index = try parser.addLabel(rest);
        return;
    }
    if (restAfter(line, "loop")) |rest| return blockStart(parser, .loop, rest);
    if (restAfter(line, "alt")) |rest| return blockStart(parser, .alt, rest);
    if (restAfter(line, "opt")) |rest| return blockStart(parser, .opt, rest);
    if (restAfter(line, "par")) |rest| return blockStart(parser, .par, rest);
    if (restAfter(line, "par_over")) |_| return error.Unsupported;
    if (restAfter(line, "else")) |rest| return blockSection(parser, .alt, rest);
    if (restAfter(line, "and")) |rest| return blockSection(parser, .par, rest);
    if (restAfter(line, "end")) |_| {
        if (parser.block_count == 0) return error.Syntax;
        parser.block_count -= 1;
        _ = try parser.addEvent(.{ .kind = .block_end });
        return;
    }
    // Diagram features task 8d owns, or types this renderer doesn't draw: the source is shown.
    for ([_][]const u8{ "box", "rect", "critical", "break", "option", "create", "destroy", "links", "link", "properties", "details", "theme" }) |keyword| {
        if (restAfter(line, keyword) != null) return error.Unsupported;
    }
    return parseMessage(parser, line);
}

fn parseParticipant(parser: *Parser, rest: []const u8, kind: ActorKind) Error!void {
    var id_end: usize = 0;
    while (id_end < rest.len and rest[id_end] != ' ' and rest[id_end] != '\t') id_end += 1;
    if (id_end == 0) return error.Syntax;
    const id = rest[0..id_end];
    const after = std.mem.trim(u8, rest[id_end..], " \t");
    var alias: ?[]const u8 = null;
    if (after.len > 0) {
        const name = restAfter(after, "as") orelse return error.Syntax;
        if (name.len == 0) return error.Syntax;
        alias = name;
    }
    _ = try parser.addActor(id, kind, alias);
}

fn parseActivation(parser: *Parser, rest: []const u8, kind: EventKind) Error!void {
    const id = firstToken(rest);
    if (id.len == 0) return error.Syntax;
    const index = try parser.addActor(id, null, null);
    _ = try parser.addEvent(.{ .kind = kind, .from = index, .to = index });
}

fn parseAutonumber(parser: *Parser, rest: []const u8) Error!void {
    if (rest.len == 0) {
        parser.autonumber = true;
        return;
    }
    if (std.ascii.eqlIgnoreCase(firstToken(rest), "off")) {
        parser.autonumber = false;
        return;
    }
    var it = std.mem.tokenizeAny(u8, rest, " \t");
    const start = it.next() orelse return error.Syntax;
    parser.next_number = parseNumber(start) orelse return error.Syntax;
    if (it.next()) |step| parser.number_step = parseNumber(step) orelse return error.Syntax;
    parser.autonumber = true;
}

fn parseNumber(text: []const u8) ?f64 {
    const value = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(value) or value < -1e9 or value > 1e9) return null;
    return value;
}

fn blockStart(parser: *Parser, kind: BlockKind, title: []const u8) Error!void {
    if (parser.block_count >= parser.blocks.len) return error.TooComplex;
    parser.blocks[parser.block_count] = kind;
    parser.block_count += 1;
    _ = try parser.addEvent(.{ .kind = .block_start, .block = kind, .label_index = try parser.addLabel(std.mem.trim(u8, title, " \t")) });
}

fn blockSection(parser: *Parser, kind: BlockKind, title: []const u8) Error!void {
    if (parser.block_count == 0 or parser.blocks[parser.block_count - 1] != kind) return error.Syntax;
    _ = try parser.addEvent(.{ .kind = .block_section, .block = kind, .label_index = try parser.addLabel(std.mem.trim(u8, title, " \t")) });
}

fn parseNote(parser: *Parser, rest: []const u8) Error!void {
    var placement: Placement = .over;
    var remainder: []const u8 = undefined;
    if (restAfter(rest, "left of")) |after| {
        placement = .left_of;
        remainder = after;
    } else if (restAfter(rest, "right of")) |after| {
        placement = .right_of;
        remainder = after;
    } else if (restAfter(rest, "over")) |after| {
        placement = .over;
        remainder = after;
    } else return error.Syntax;
    const colon = std.mem.indexOfScalar(u8, remainder, ':') orelse return error.Syntax;
    const names = std.mem.trim(u8, remainder[0..colon], " \t");
    const label = std.mem.trim(u8, remainder[colon + 1 ..], " \t");
    var it = std.mem.splitScalar(u8, names, ',');
    const first = std.mem.trim(u8, it.next() orelse return error.Syntax, " \t");
    const second = std.mem.trim(u8, it.next() orelse first, " \t");
    if (first.len == 0 or second.len == 0) return error.Syntax;
    if (it.next() != null) return error.Syntax;
    const from = try parser.addActor(first, null, null);
    const to = if (placement == .over) try parser.addActor(second, null, null) else from;
    _ = try parser.addEvent(.{
        .kind = .note,
        .from = from,
        .to = to,
        .placement = placement,
        .label_index = try parser.addLabel(label),
    });
}

const arrow_ops = [_]struct { text: []const u8, arrow: Arrow }{
    .{ .text = "<<-->>", .arrow = .dotted_both },
    .{ .text = "<<->>", .arrow = .both },
    .{ .text = "-->>", .arrow = .dotted_arrow },
    .{ .text = "->>", .arrow = .arrow },
    .{ .text = "--x", .arrow = .dotted_cross },
    .{ .text = "-x", .arrow = .cross },
    .{ .text = "--)", .arrow = .dotted_open_arrow },
    .{ .text = "-)", .arrow = .open_arrow },
    .{ .text = "-->", .arrow = .dotted_line },
    .{ .text = "->", .arrow = .line },
};

fn parseMessage(parser: *Parser, line: []const u8) Error!void {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse line.len;
    const head = line[0..colon];
    const label = if (colon < line.len) std.mem.trim(u8, line[colon + 1 ..], " \t") else "";
    var position: usize = 0;
    var operator: []const u8 = "";
    var arrow: Arrow = .line;
    outer: while (position < head.len) : (position += 1) {
        for (arrow_ops) |op| {
            if (std.mem.startsWith(u8, head[position..], op.text)) {
                operator = op.text;
                arrow = op.arrow;
                break :outer;
            }
        }
    }
    if (operator.len == 0) return error.Unsupported;
    const from_id = std.mem.trim(u8, head[0..position], " \t");
    var rest = std.mem.trim(u8, head[position + operator.len ..], " \t");
    if (from_id.len == 0 or std.mem.indexOfAny(u8, from_id, " \t") != null) return error.Syntax;
    var activation = false;
    var deactivation = false;
    if (rest.len > 0 and rest[0] == '+') {
        activation = true;
        rest = std.mem.trim(u8, rest[1..], " \t");
    } else if (rest.len > 0 and rest[0] == '-') {
        deactivation = true;
        rest = std.mem.trim(u8, rest[1..], " \t");
    }
    const to_id = firstToken(rest);
    if (to_id.len == 0 or to_id.len != rest.len) return error.Syntax;
    const from = try parser.addActor(from_id, null, null);
    const to = try parser.addActor(to_id, null, null);
    var event: Event = .{
        .kind = .message,
        .from = from,
        .to = to,
        .arrow = arrow,
        .activation = activation,
        .deactivation = deactivation,
        .label_index = try parser.addLabel(label),
    };
    parser.numberMessage(&event);
    _ = try parser.addEvent(event);
}

fn firstToken(text: []const u8) []const u8 {
    var end: usize = 0;
    while (end < text.len and text[end] != ' ' and text[end] != '\t') end += 1;
    return text[0..end];
}

/// Lays the parsed messages out. `boxes` has one measured box per `Model.labels` entry; the
/// document fills it. Returns scene slices into `scratch`, in CSS px with Mermaid's diagram
/// margins added.
pub fn layout(model: Model, boxes: []const LabelBox, scratch: *Scratch) Error!Scene {
    assert(boxes.len == model.labels.len);
    assert(model.actors.len <= scratch.actors.len);
    if (model.actors.len == 0) return error.Syntax;
    try measureActors(model, boxes, scratch);
    const x_offset = metrics.diagram_margin_x;
    const y_offset = metrics.diagram_margin_y;
    const title_extra: f64 = if (model.title_index != none) boxes[model.title_index].height + 8 else 0;
    var cursor = Cursor{ .model = model, .boxes = boxes, .scratch = scratch, .vertical = metrics.actor_height + title_extra };
    try cursor.run();
    const bottom_y = cursor.vertical + 2 * metrics.box_margin;
    const content_bottom = bottom_y + metrics.actor_height;
    const content_width = scratch.actor_x[model.actors.len - 1] + scratch.actor_widths[model.actors.len - 1];
    // A `Note left of` the first actor reaches left of the origin: Mermaid widens the viewBox to
    // the left, so the scene shifts right by the overflow and grows by it.
    var content_min: f64 = 0;
    var content_max: f64 = content_width;
    for (scratch.placed_messages[0..cursor.message_count]) |message| {
        content_min = @min(content_min, @min(message.x1, message.x2));
        content_max = @max(content_max, @max(message.x1, message.x2));
    }
    for (scratch.placed_notes[0..cursor.note_count]) |note| {
        content_min = @min(content_min, note.x);
        content_max = @max(content_max, note.x + note.width);
    }
    for (scratch.placed_blocks[0..cursor.block_count]) |block| {
        content_min = @min(content_min, block.x1);
        content_max = @max(content_max, block.x2);
    }
    for (scratch.placed_activations[0..cursor.activation_count]) |activation| {
        content_min = @min(content_min, activation.x);
        content_max = @max(content_max, activation.x + metrics.activation_width);
    }
    const shift_x = x_offset - content_min;
    // Mermaid's mirrored-actor height: the content, the top margin, then both margins less one
    // box margin plus the one-pixel bottom adjustment (the reference is 1088 + 21 = 1109).
    const bottom_padding = 2 * metrics.diagram_margin_y - metrics.box_margin + metrics.bottom_margin_adj;
    const scene_width = content_max - content_min + 2 * x_offset;
    const scene_height = content_bottom + metrics.diagram_margin_y + bottom_padding;
    const actors = scratch.placed_actors[0..model.actors.len];
    for (actors, 0..) |*actor, i| {
        actor.* = .{
            .actor = @intCast(i),
            .x = scratch.actor_x[i] + shift_x,
            .y = y_offset + title_extra,
            .width = scratch.actor_widths[i],
            .height = metrics.actor_height,
            .footer_y = bottom_y + y_offset,
            .lifeline_top = y_offset + title_extra + if (model.actors[i].kind == .actor) 80 else metrics.actor_height,
        };
    }
    for (scratch.placed_messages[0..cursor.message_count]) |*message| {
        message.x1 += shift_x;
        message.x2 += shift_x;
        message.y += y_offset;
        message.text_x += shift_x;
        message.text_y += y_offset;
        message.number_x += shift_x;
        message.bounds_min += shift_x;
        message.bounds_max += shift_x;
    }
    for (scratch.placed_notes[0..cursor.note_count]) |*note| {
        note.x += shift_x;
        note.y += y_offset;
    }
    for (scratch.placed_activations[0..cursor.activation_count]) |*activation| {
        activation.x += shift_x;
        activation.top += y_offset;
        activation.bottom += y_offset;
    }
    for (scratch.placed_blocks[0..cursor.block_count]) |*block| {
        block.x1 += shift_x;
        block.x2 += shift_x;
        block.y1 += y_offset;
        block.y2 += y_offset;
    }
    for (scratch.placed_sections[0..cursor.section_count]) |*section| section.y += y_offset;
    const title_x = scene_width / 2;
    const title_y = y_offset + 2;
    return .{
        .width = scene_width,
        .height = scene_height,
        .actors = actors,
        .messages = scratch.placed_messages[0..cursor.message_count],
        .notes = scratch.placed_notes[0..cursor.note_count],
        .activations = scratch.placed_activations[0..cursor.activation_count],
        .blocks = scratch.placed_blocks[0..cursor.block_count],
        .sections = scratch.placed_sections[0..cursor.section_count],
        .title_index = model.title_index,
        .title_x = title_x,
        .title_y = title_y,
    };
}

fn measureActors(model: Model, boxes: []const LabelBox, scratch: *Scratch) Error!void {
    for (model.actors, 0..) |actor, i| {
        const box = if (actor.label_index != none) boxes[actor.label_index] else LabelBox{};
        scratch.actor_widths[i] = @max(metrics.actor_width, box.width + 2 * metrics.wrap_padding);
        scratch.actor_x[i] = 0;
        scratch.actor_margins[i] = metrics.actor_margin;
        scratch.actor_max_message[i] = 0;
    }
    for (model.events) |event| {
        const box = if (event.label_index != none) boxes[event.label_index] else LabelBox{};
        const text_width = box.width + 2 * metrics.wrap_padding;
        switch (event.kind) {
            .message => {
                if (event.from == event.to) {
                    scratch.actor_max_message[event.from] = @max(scratch.actor_max_message[event.from], text_width / 2);
                } else {
                    const left = @min(event.from, event.to);
                    scratch.actor_max_message[left] = @max(scratch.actor_max_message[left], text_width);
                }
            },
            .note => switch (event.placement) {
                .right_of => scratch.actor_max_message[event.from] = @max(scratch.actor_max_message[event.from], text_width),
                .left_of => if (event.from > 0) {
                    scratch.actor_max_message[event.from - 1] = @max(scratch.actor_max_message[event.from - 1], text_width);
                },
                .over => {
                    if (event.from == event.to) {
                        // Mermaid seeds the note's half width into the margins of the actor's
                        // neighbours, not the actor itself (the box is centred on the actor).
                        if (event.from > 0) {
                            scratch.actor_max_message[event.from - 1] = @max(scratch.actor_max_message[event.from - 1], text_width / 2);
                        }
                        if (event.from + 1 < model.actors.len) {
                            scratch.actor_max_message[event.from] = @max(scratch.actor_max_message[event.from], text_width / 2);
                        }
                    } else {
                        if (event.to > 0) {
                            scratch.actor_max_message[event.to - 1] = @max(scratch.actor_max_message[event.to - 1], text_width / 2);
                        }
                        if (event.to + 1 < model.actors.len) {
                            scratch.actor_max_message[event.from] = @max(scratch.actor_max_message[event.from], text_width / 2);
                        }
                    }
                },
            },
            else => {},
        }
    }
    var x: f64 = 0;
    for (model.actors, 0..) |_, i| {
        scratch.actor_x[i] = x;
        const width = scratch.actor_widths[i];
        const next_width = if (i + 1 < model.actors.len) scratch.actor_widths[i + 1] else 0;
        // Mermaid keeps at least `actorMargin` between two boxes, and widens it when a message
        // needs more room than the two half-boxes already provide.
        const margin = if (i + 1 < model.actors.len)
            @max(scratch.actor_max_message[i] + metrics.actor_margin - width / 2 - next_width / 2, metrics.actor_margin)
        else
            @max(scratch.actor_max_message[i] + metrics.actor_margin - width / 2, metrics.actor_margin);
        scratch.actor_margins[i] = margin;
        x += width + margin;
    }
}

const Cursor = struct {
    model: Model,
    boxes: []const LabelBox,
    scratch: *Scratch,
    vertical: f64,
    message_count: u32 = 0,
    note_count: u32 = 0,
    activation_count: u32 = 0,
    block_count: u32 = 0,
    section_count: u32 = 0,
    open_block_len: u32 = 0,
    open_activation_len: u32 = 0,

    fn labelBox(self: *const Cursor, event: Event) LabelBox {
        return if (event.label_index != none) self.boxes[event.label_index] else .{};
    }

    fn centerOf(self: *const Cursor, actor: u32) f64 {
        return self.scratch.actor_x[actor] + self.scratch.actor_widths[actor] / 2;
    }

    fn run(self: *Cursor) Error!void {
        for (self.model.events, 0..) |event, index| {
            switch (event.kind) {
                .message => try self.message(event, @intCast(index)),
                .note => try self.note(event, @intCast(index)),
                .activate => try self.activate(event.to, self.vertical),
                .deactivate => try self.deactivate(event.from, self.vertical),
                .block_start => self.blockStart(event, @intCast(index)),
                .block_section => self.blockSection(event),
                .block_end => self.blockEnd(),
            }
        }
        // An activation without a `deactivate` ends at the last event.
        while (self.open_activation_len > 0) {
            self.open_activation_len -= 1;
            try self.placeActivation(self.scratch.open_activations[self.open_activation_len], self.vertical);
        }
    }

    fn activationBounds(self: *const Cursor, actor: u32) [2]f64 {
        var left = self.centerOf(actor) - 1;
        var right = self.centerOf(actor) + 1;
        for (self.scratch.open_activations[0..self.open_activation_len]) |activation| {
            if (activation.actor != actor) continue;
            left = @min(left, activation.x);
            right = @max(right, activation.x + metrics.activation_width);
        }
        return .{ left, right };
    }

    fn activationIndex(self: *const Cursor, actor: u32) ?u32 {
        var i = self.open_activation_len;
        while (i > 0) {
            i -= 1;
            if (self.scratch.open_activations[i].actor == actor) return i;
        }
        return null;
    }

    fn placeActivation(self: *Cursor, activation: OpenActivation, bottom: f64) Error!void {
        if (self.activation_count == self.scratch.placed_activations.len) return error.TooComplex;
        self.scratch.placed_activations[self.activation_count] = .{
            .actor = activation.actor,
            .x = activation.x,
            .top = activation.top,
            .bottom = @max(bottom, activation.top + 10),
        };
        self.activation_count += 1;
    }

    fn activate(self: *Cursor, actor: u32, top: f64) Error!void {
        if (self.open_activation_len == self.scratch.open_activations.len) return error.TooComplex;
        var count: u32 = 0;
        for (self.scratch.open_activations[0..self.open_activation_len]) |activation| {
            if (activation.actor == actor) count += 1;
        }
        const x = self.centerOf(actor) + (@as(f64, @floatFromInt(count)) - 1) * metrics.activation_width / 2;
        self.scratch.open_activations[self.open_activation_len] = .{ .actor = actor, .x = x, .top = top };
        self.open_activation_len += 1;
    }

    fn deactivate(self: *Cursor, actor: u32, bottom: f64) Error!void {
        const index = self.activationIndex(actor) orelse return;
        self.open_activation_len -= 1;
        const activation = self.scratch.open_activations[index];
        self.scratch.open_activations[index] = self.scratch.open_activations[self.open_activation_len];
        try self.placeActivation(activation, bottom);
    }

    fn message(self: *Cursor, event: Event, event_index: u32) Error!void {
        if (self.message_count == self.scratch.placed_messages.len) return error.TooComplex;
        const box = self.labelBox(event);
        const from_bounds = self.activationBounds(event.from);
        const to_bounds = self.activationBounds(event.to);
        const rightward = from_bounds[0] <= to_bounds[0];
        var x1 = if (rightward) from_bounds[1] else from_bounds[0];
        var x2 = if (rightward) to_bounds[0] else to_bounds[1];
        if (event.from == event.to) x2 = x1;
        const is_open = event.activation and @abs(to_bounds[1] - to_bounds[0]) <= 2;
        if (event.from != event.to) {
            if (is_open) x2 += if (rightward) -(metrics.activation_width / 2 - 1) else metrics.activation_width / 2 - 1;
            if (event.arrow.endHead() != .none) x2 += if (rightward) -3 else 3;
            if (event.arrow.startHead() != .none) x1 += if (rightward) 3 else -3;
        }
        const starty = self.vertical;
        const is_self = event.from == event.to;
        const line_y = if (is_self)
            starty + 2 * box.height + metrics.box_margin
        else
            starty + metrics.box_margin + 2 * box.height;
        const bottom = if (is_self) starty + 2 * box.height + 4 * metrics.box_margin else line_y;
        const bounds_min = @min(@min(from_bounds[0], from_bounds[1]), @min(to_bounds[0], to_bounds[1]));
        const bounds_max = @max(@max(from_bounds[0], from_bounds[1]), @max(to_bounds[0], to_bounds[1]));
        self.scratch.placed_messages[self.message_count] = .{
            .event = event_index,
            .x1 = x1,
            .x2 = x2,
            .y = line_y,
            .text_x = if (is_self) x1 else (x1 + x2) / 2,
            .text_y = line_y - (metrics.box_margin + metrics.box_text_margin),
            .text_width = box.width,
            .text_height = box.height,
            .number_x = self.centerOf(event.from),
            .numbered = event.numbered,
            .bounds_min = bounds_min,
            .bounds_max = bounds_max,
        };
        self.message_count += 1;
        self.expandX(bounds_min, bounds_max);
        self.expandBottom(bottom);
        self.vertical = bottom;
        if (event.activation) try self.activate(event.to, line_y);
        if (event.deactivation) try self.deactivate(event.from, line_y);
    }

    fn note(self: *Cursor, event: Event, event_index: u32) Error!void {
        if (self.note_count == self.scratch.placed_notes.len) return error.TooComplex;
        const box = self.labelBox(event);
        const from = event.from;
        const to = event.to;
        const from_width = self.scratch.actor_widths[from];
        const to_width = self.scratch.actor_widths[to];
        const from_x = self.scratch.actor_x[from];
        const to_x = self.scratch.actor_x[to];
        const text_width = box.width + 2 * metrics.note_margin;
        var width: f64 = undefined;
        var x: f64 = undefined;
        switch (event.placement) {
            .right_of => {
                width = @max(from_width, text_width);
                x = from_x + (from_width + metrics.actor_margin) / 2;
            },
            .left_of => {
                width = @max(from_width, text_width);
                x = from_x - width + (from_width - metrics.actor_margin) / 2;
            },
            .over => {
                if (from == to) {
                    width = @max(@max(from_width, metrics.actor_width), text_width);
                    x = from_x + (from_width - width) / 2;
                } else {
                    const from_center = from_x + from_width / 2;
                    const to_center = to_x + to_width / 2;
                    width = @abs(from_center - to_center) + metrics.actor_margin;
                    x = if (from_x < to_x)
                        from_center - metrics.actor_margin / 2
                    else
                        to_center - metrics.actor_margin / 2;
                }
            },
        }
        self.vertical += metrics.box_margin;
        const height = box.height + 2 * metrics.note_margin;
        self.scratch.placed_notes[self.note_count] = .{ .event = event_index, .x = x, .y = self.vertical, .width = width, .height = height };
        self.note_count += 1;
        self.expandX(x, x + width);
        self.expandBottom(self.vertical + height);
        self.vertical += height;
    }

    fn blockStart(self: *Cursor, event: Event, event_index: u32) void {
        const box = self.labelBox(event);
        self.vertical += metrics.box_margin;
        const title_height = @max(box.height, metrics.label_box_height);
        if (self.block_count < self.scratch.placed_blocks.len) {
            self.scratch.placed_blocks[self.block_count] = .{
                .kind = event.block,
                .event = event_index,
                .x1 = 0,
                .y1 = self.vertical,
                .x2 = 0,
                .y2 = 0,
                .title_index = event.label_index,
            };
            if (self.open_block_len < self.scratch.open_blocks.len) {
                self.scratch.open_blocks[self.open_block_len] = .{
                    .kind = event.block,
                    .event = event_index,
                    .index = self.block_count,
                    .x1 = std.math.inf(f64),
                    .x2 = -std.math.inf(f64),
                    .y1 = self.vertical,
                    .content_bottom = -std.math.inf(f64),
                };
                self.open_block_len += 1;
            }
        }
        self.block_count += 1;
        self.vertical += metrics.box_text_margin + metrics.box_margin + if (event.label_index != none) title_height else 0;
    }

    fn blockSection(self: *Cursor, event: Event) void {
        const box = self.labelBox(event);
        self.vertical += metrics.box_text_margin + metrics.box_margin;
        if (self.open_block_len > 0 and self.section_count < self.scratch.placed_sections.len) {
            const block = self.scratch.open_blocks[self.open_block_len - 1];
            self.scratch.placed_sections[self.section_count] = .{
                .block = block.index,
                .y = self.vertical,
                .label_index = event.label_index,
            };
            self.section_count += 1;
        }
        self.vertical += metrics.box_margin;
        if (event.label_index != none) self.vertical += @max(box.height, metrics.label_box_height);
    }

    fn blockEnd(self: *Cursor) void {
        if (self.open_block_len == 0) return;
        self.open_block_len -= 1;
        const block = self.scratch.open_blocks[self.open_block_len];
        if (block.index >= self.scratch.placed_blocks.len or block.index >= self.block_count) return;
        var placed = &self.scratch.placed_blocks[block.index];
        placed.y1 = block.y1;
        placed.x1 = if (std.math.isFinite(block.x1)) block.x1 else 0;
        placed.x2 = if (std.math.isFinite(block.x2)) block.x2 else 0;
        placed.y2 = if (std.math.isFinite(block.content_bottom))
            @max(block.content_bottom, self.vertical)
        else
            self.vertical + metrics.box_margin;
        self.vertical = @max(self.vertical, placed.y2);
    }

    /// Every open block grows by one box margin per nesting level: the innermost by 10 px, its
    /// parent by 20, and so on (Mermaid's `updateBounds`).
    fn expandX(self: *Cursor, x1: f64, x2: f64) void {
        var level: u32 = 0;
        for (self.scratch.open_blocks[0..self.open_block_len]) |*block| {
            const margin = metrics.box_margin * @as(f64, @floatFromInt(self.open_block_len - level));
            block.x1 = @min(block.x1, x1 - margin);
            block.x2 = @max(block.x2, x2 + margin);
            level += 1;
        }
    }

    fn expandBottom(self: *Cursor, bottom: f64) void {
        var level: u32 = 0;
        for (self.scratch.open_blocks[0..self.open_block_len]) |*block| {
            const margin = metrics.box_margin * @as(f64, @floatFromInt(self.open_block_len - level));
            block.content_bottom = @max(block.content_bottom, bottom + margin);
            level += 1;
        }
    }
};

fn boxBytes(model: Model, ref: TextRef) []const u8 {
    return model.text[ref.start..][0..ref.len];
}

test "sequence parser: actors, arrows, activation shorthand and autonumber" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const model = try parse(
        \\sequenceDiagram
        \\  autonumber
        \\  participant A as Alice
        \\  actor B as Bob
        \\  A->>+B: Hello
        \\  B-->>-A: Hi
        \\  A-)B: async
        \\  A-xB: lost
        \\  A<<->>B: both
        \\
    , scratch);
    try testing.expectEqual(@as(usize, 2), model.actors.len);
    try testing.expectEqual(ActorKind.actor, model.actors[1].kind);
    try testing.expectEqualStrings("Alice", boxBytes(model, model.actors[0].label));
    try testing.expectEqual(@as(usize, 5), model.events.len);
    try testing.expect(model.events[0].activation);
    try testing.expect(model.events[0].numbered);
    try testing.expectEqual(@as(f64, 1), model.events[0].number);
    try testing.expect(model.events[1].deactivation);
    try testing.expectEqual(@as(f64, 2), model.events[1].number);
    try testing.expectEqual(Arrow.open_arrow, model.events[2].arrow);
    try testing.expectEqual(Arrow.cross, model.events[3].arrow);
    try testing.expectEqual(Arrow.both, model.events[4].arrow);
}

test "sequence parser: all ten documented arrow operators" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const model = try parse(
        \\sequenceDiagram
        \\  A->B: solid open
        \\  A-->B: dotted open
        \\  A->>B: solid arrow
        \\  A-->>B: dotted arrow
        \\  A-xB: solid cross
        \\  A--xB: dotted cross
        \\  A-)B: solid point
        \\  A--)B: dotted point
        \\  A<<->>B: bidirectional
        \\  A<<-->>B: bidirectional dotted
        \\
    , scratch);
    const expected = [_]Arrow{ .line, .dotted_line, .arrow, .dotted_arrow, .cross, .dotted_cross, .open_arrow, .dotted_open_arrow, .both, .dotted_both };
    try testing.expectEqual(expected.len, model.events.len);
    for (model.events, expected) |event, arrow| try testing.expectEqual(arrow, event.arrow);
    try testing.expectEqual(Arrow.Head.filled, model.events[8].arrow.startHead());
    try testing.expect(model.events[9].arrow.dotted());
}

test "sequence parser: notes and blocks, balanced" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const model = try parse(
        \\sequenceDiagram
        \\  participant A as Alice
        \\  participant B as Bob
        \\  Note right of A: solo
        \\  Note over A,B: shared
        \\  loop Every minute
        \\    A->>B: ping
        \\  end
        \\  alt Success
        \\    B->>A: 200
        \\  else Failure
        \\    B->>A: 500
        \\  end
        \\  par One
        \\    A->>B: x
        \\  and
        \\    A->>B: y
        \\  end
        \\
    , scratch);
    try testing.expectEqual(@as(usize, 15), model.events.len);
    try testing.expectEqual(Placement.right_of, model.events[0].placement);
    try testing.expectEqual(Placement.over, model.events[1].placement);
    try testing.expectEqual(EventKind.block_start, model.events[2].kind);
    try testing.expectEqual(EventKind.block_end, model.events[4].kind);
    try testing.expectEqual(EventKind.block_section, model.events[7].kind);
    try testing.expectEqual(EventKind.block_section, model.events[12].kind);
    try testing.expectError(error.Syntax, parse("sequenceDiagram\nloop x\n", scratch));
}

test "sequence parser: unsupported forms and garbage never crash" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    try testing.expectError(error.Unsupported, parse("flowchart TD\nA-->B\n", scratch));
    try testing.expectError(error.Unsupported, parse("sequenceDiagram\nbox Aqua\nparticipant A\nend\n", scratch));
    try testing.expectError(error.Unsupported, parse("sequenceDiagram\nA--|B: x\n", scratch));
    try testing.expectError(error.Syntax, parse("sequenceDiagram\nparticipant A\nend\n", scratch));
    try testing.expectError(error.Syntax, parse("sequenceDiagram\n", scratch));
    try testing.expectError(error.Syntax, parse("sequenceDiagram\nnote A: x\n", scratch));
}

test "sequence layout: Mermaid's classic reference geometry" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const model = try parse(
        \\sequenceDiagram
        \\  participant A as Alice
        \\  participant B as Bob
        \\  actor C as Carol
        \\  A->>B: Hello Bob
        \\  B-->>A: Hi Alice
        \\  A-)B: async call
        \\  B--)A: async reply
        \\  A->>+B: request
        \\  B->>-A: response
        \\  Note right of A: Alice note
        \\  Note over A,B: Shared note
        \\  loop Every minute
        \\    A->>B: ping
        \\  end
        \\  alt Success
        \\    B->>A: 200
        \\  else Failure
        \\    B->>A: 500
        \\  end
        \\  opt Optional
        \\    A->>C: hey
        \\  end
        \\  par Parallel
        \\    A->>B: one
        \\  and
        \\    A->>C: two
        \\  end
        \\
    , scratch);
    for (scratch.label_boxes[0..model.labels.len]) |*box| box.* = .{ .width = 40, .height = 18, .lines = 1 };
    const scene = try layout(model, scratch.label_boxes[0..model.labels.len], &scratch);
    // Mermaid's mermaid-cli 12 reference (look classic): actors at 0/200/400, lines at
    // 111/157/203/249/295/341, notes at 351 and 399, loop at 447–538, alt at 548–730,
    // opt at 740–831, par at 841–1003 and the footer at 1023, plus the 50/10 diagram margins.
    try testing.expectEqual(@as(usize, 3), scene.actors.len);
    try testing.expectApproxEqAbs(@as(f64, 50), scene.actors[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 250), scene.actors[1].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 450), scene.actors[2].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 111 + 10), scene.messages[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 341 + 10), scene.messages[5].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 361), scene.notes[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 250), scene.notes[1].width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 447 + 10), scene.blocks[0].y1, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 538 + 10), scene.blocks[0].y2, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 644 + 10), scene.sections[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 1003 + 10), scene.blocks[3].y2, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 650), scene.width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 1109), scene.height, 0.01);
    // The activation opened on B by `+` spans the request and response lines.
    try testing.expectEqual(@as(usize, 1), scene.activations.len);
    try testing.expectApproxEqAbs(@as(f64, 295 + 10), scene.activations[0].top, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 341 + 10), scene.activations[0].bottom, 0.01);
}

test "sequence layout: a left note widens the viewBox and a self message loops" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const model = try parse(
        \\sequenceDiagram
        \\  participant Web
        \\  participant API
        \\  Note left of Web: client
        \\  Web->API: open
        \\  API-->Web: dotted open
        \\  Web->>API: GET /items
        \\  activate API
        \\  API-->>Web: 200 OK
        \\  deactivate API
        \\  Web->>Web: retry
        \\  Web<<->>API: sync
        \\  Web-xAPI: abandoned
        \\
    , scratch);
    for (scratch.label_boxes[0..model.labels.len]) |*box| box.* = .{ .width = 40, .height = 18, .lines = 1 };
    const scene = try layout(model, scratch.label_boxes[0..model.labels.len], &scratch);
    // The mermaid-cli reference: viewBox -150 -10 550 571, so the scene shifts by 150 px.
    try testing.expectApproxEqAbs(@as(f64, 550), scene.width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 571), scene.height, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 50), scene.notes[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 150), scene.actors[0].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 350), scene.actors[1].x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 159 + 10), scene.messages[0].y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 465 + 10), scene.messages[6].y, 0.01);
    try testing.expectEqual(scene.messages[4].event, 7);
    try testing.expectEqual(@as(usize, 1), scene.activations.len);
    try testing.expectApproxEqAbs(@as(f64, 251 + 10), scene.activations[0].top, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 297 + 10), scene.activations[0].bottom, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 485 + 10), scene.actors[0].footer_y, 0.01);
}

test "sequence parser and layout: truncations and mutations never crash" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    const source =
        \\sequenceDiagram
        \\  autonumber
        \\  participant A as Alice
        \\  actor B as Bob
        \\  A->>+B: Hello
        \\  B-->>-A: Hi
        \\  Note over A,B: shared
        \\  loop x
        \\    A-)B: ping
        \\  end
        \\  alt y
        \\    A-xB: lost
        \\  else z
        \\    A<<->>B: both
        \\  end
        \\
    ;
    var length: usize = 0;
    while (length <= source.len) : (length += 1) {
        const model = parse(source[0..length], scratch) catch continue;
        for (scratch.label_boxes[0..model.labels.len]) |*box| box.* = .{ .width = 1, .height = 1, .lines = 1 };
        _ = layout(model, scratch.label_boxes[0..model.labels.len], &scratch) catch continue;
    }
    var buffer: [1024]u8 = undefined;
    @memcpy(buffer[0..source.len], source);
    var state: u32 = 0x12345678;
    var round: u32 = 0;
    while (round < 256) : (round += 1) {
        state = state *% 1664525 +% 1013904223;
        const at = state % source.len;
        buffer[at] = @truncate(state >> 8);
        const model = parse(buffer[0..source.len], scratch) catch continue;
        for (scratch.label_boxes[0..model.labels.len]) |*box| box.* = .{ .width = 1, .height = 1, .lines = 1 };
        _ = layout(model, scratch.label_boxes[0..model.labels.len], &scratch) catch continue;
    }
}
