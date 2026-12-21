//! Mermaid gantt charts (M8 task 8d, DESIGN §13): the bounded line parser (dateFormat
//! `YYYY-MM-DD`, title, axisFormat, excludes/includes, sections and tasks with the
//! active/done/crit/milestone tags, explicit dates, durations, `after`/`until`), Mermaid 12's
//! classic gantt timeline layout and its light/dark theme tokens.
//!
//! Dates are UTC day numbers (fractional for sub-day durations). Excluded days extend a task's
//! fixed end time exactly as Mermaid's `fixTaskDates` does, and the bar itself draws to
//! `renderEndTime`. The today marker is omitted: it depends on the wall clock and would make a
//! pure layout non-deterministic (recorded as a known difference in DESIGN §13).
const std = @import("std");
const limits = @import("limits");
const layered = @import("layered.zig");
const parser = @import("parser.zig");
const primitive = @import("primitive.zig");

const assert = std.debug.assert;

pub const Error = error{ Unsupported, Syntax, TooComplex };
pub const LabelBox = layered.LabelBox;
pub const TextRef = parser.TextRef;

pub const metrics = struct {
    pub const title_top_margin: f64 = 25;
    pub const bar_height: f64 = 20;
    pub const bar_gap: f64 = 4;
    pub const top_padding: f64 = 50;
    pub const right_padding: f64 = 75;
    pub const left_padding: f64 = 75;
    pub const grid_line_start_padding: f64 = 35;
    pub const font_css_px: f64 = 11;
    pub const section_font_css_px: f64 = 11;
    pub const title_font_css_px: f64 = 18;
    pub const tick_font_css_px: f64 = 10;
    pub const number_section_styles: u32 = 4;
};

pub const LabelKind = enum(u8) { title, section, task };
pub const Label = struct { text: TextRef, kind: LabelKind };

pub const Flags = struct {
    active: bool = false,
    done: bool = false,
    crit: bool = false,
    milestone: bool = false,
};

pub const Task = struct {
    label_index: u32,
    category: u32,
    start: f64,
    end: f64,
    render_end: f64,
    flags: Flags,
    order: u32,
};

pub const Category = struct {
    text: TextRef,
    label_index: u32,
    height: u32 = 0,
};

pub const Model = struct {
    text: []const u8 = &.{},
    labels: []const Label = &.{},
    tasks: []const Task = &.{},
    categories: []const Category = &.{},
    title_label: u32 = parser.none,
    axis_format: []const u8 = "%Y-%m-%d",
    excludes: []const []const u8 = &.{},
    includes: []const []const u8 = &.{},
    weekend_start: u8 = 6,
    min_day: f64 = 0,
    max_day: f64 = 0,
};

pub const Tick = struct { day: f64, text: TextRef };

const StartKind = enum { prev_end, after, date };

const RawTask = struct {
    label: TextRef,
    category: u32,
    id: []const u8,
    prev_index: i32 = -1,
    start_kind: StartKind,
    start_text: []const u8 = &.{},
    end_text: []const u8 = &.{},
    flags: Flags = .{},
};

pub const Scratch = struct {
    tasks: []Task,
    categories: []Category,
    labels: []Label,
    label_boxes: []LabelBox,
    raw_tasks: []RawTask,
    excludes: [][]const u8,
    includes: [][]const u8,
    text_pool: []u8,
    text_len: u32 = 0,
    ticks: []Tick,
    tick_boxes: []LabelBox,
    tick_count: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!Scratch {
        var scratch: Scratch = undefined;
        scratch.tasks = try allocator.alloc(Task, limits.diagram_gantt_tasks_max);
        scratch.categories = try allocator.alloc(Category, limits.diagram_gantt_sections_max + 1);
        scratch.labels = try allocator.alloc(Label, limits.diagram_gantt_labels_max);
        scratch.label_boxes = try allocator.alloc(LabelBox, limits.diagram_gantt_labels_max);
        scratch.raw_tasks = try allocator.alloc(RawTask, limits.diagram_gantt_tasks_max);
        scratch.excludes = try allocator.alloc([]const u8, limits.diagram_gantt_excludes_max);
        scratch.includes = try allocator.alloc([]const u8, limits.diagram_gantt_excludes_max);
        scratch.text_pool = try allocator.alloc(u8, limits.diagram_gantt_text_bytes_max);
        scratch.text_len = 0;
        scratch.ticks = try allocator.alloc(Tick, limits.diagram_gantt_ticks_max);
        scratch.tick_boxes = try allocator.alloc(LabelBox, limits.diagram_gantt_ticks_max);
        scratch.tick_count = 0;
        return scratch;
    }

    pub fn deinit(scratch: *Scratch, allocator: std.mem.Allocator) void {
        allocator.free(scratch.tasks);
        allocator.free(scratch.categories);
        allocator.free(scratch.labels);
        allocator.free(scratch.label_boxes);
        allocator.free(scratch.raw_tasks);
        allocator.free(scratch.excludes);
        allocator.free(scratch.includes);
        allocator.free(scratch.text_pool);
        allocator.free(scratch.ticks);
        allocator.free(scratch.tick_boxes);
        scratch.* = undefined;
    }

    fn appendText(scratch: *Scratch, bytes: []const u8) Error!TextRef {
        if (scratch.text_len + bytes.len > scratch.text_pool.len) return error.TooComplex;
        const start = scratch.text_len;
        @memcpy(scratch.text_pool[start..][0..bytes.len], bytes);
        scratch.text_len += @intCast(bytes.len);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    fn textSlice(scratch: *const Scratch, ref: TextRef) []const u8 {
        return scratch.text_pool[ref.start..][0..ref.len];
    }
};

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

fn firstWordEnd(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and !std.ascii.isWhitespace(line[i])) i += 1;
    return i;
}

fn appendToken(tokens: [][]const u8, count: *u32, token: []const u8) Error!void {
    if (token.len == 0) return;
    if (count.* == tokens.len) return error.TooComplex;
    // Mermaid's mergeTokens lowercases and deduplicates.
    for (tokens[0..count.*]) |existing| {
        if (std.ascii.eqlIgnoreCase(existing, token)) return;
    }
    tokens[count.*] = token;
    count.* += 1;
}

// ---- Calendar helpers (Howard Hinnant's civil algorithms), days since 1970-01-01 ----

fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    var y = year_in;
    if (month <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = if (month > 2) month - 3 else month + 9;
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const Civil = struct { year: i64, month: i64, day: i64 };

fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{ .year = if (month <= 2) year + 1 else year, .month = month, .day = day };
}

fn isLeapYear(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

fn daysInMonth(year: i64, month: i64) i64 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

fn parseDigits(s: []const u8) ?i64 {
    if (s.len == 0) return null;
    var value: i64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

/// `YYYY-MM-DD` (the one dateFormat subset we draw; anything else is `error.Unsupported`).
fn parseDate(text: []const u8) ?i64 {
    const s = trim(text);
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    const year = parseDigits(s[0..4]) orelse return null;
    const month = parseDigits(s[5..7]) orelse return null;
    const day = parseDigits(s[8..10]) orelse return null;
    if (month < 1 or month > 12) return null;
    if (day < 1 or day > daysInMonth(year, month)) return null;
    return daysFromCivil(year, month, day);
}

fn isoWeekdayFromDay(days: i64) u8 {
    // 1970-01-01 was a Thursday (ISO 4).
    return @intCast(@mod(days + 3, 7) + 1);
}

const weekday_names = [_][]const u8{ "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday" };

const span_days_max: f64 = @floatFromInt(limits.diagram_gantt_span_days_max);

/// Formats a day number as `YYYY-MM-DD`, or null if the year doesn't fit the buffer (a date
/// outside the span the parser accepts; callers treat it as an invalid day).
fn formatDateFixed(buf: *[16]u8, days: i64) ?[]const u8 {
    const civil = civilFromDays(days);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ civil.year, civil.month, civil.day }) catch null;
}

fn tokensContain(tokens: []const []const u8, needle: []const u8) bool {
    for (tokens) |token| {
        if (std.ascii.eqlIgnoreCase(token, needle)) return true;
    }
    return false;
}

fn isInvalidDay(model: Model, day: f64) bool {
    const floored = @floor(day);
    if (!std.math.isFinite(floored) or floored < -9.0e15 or floored > 9.0e15) return true;
    const days: i64 = @intFromFloat(floored);
    var buf: [16]u8 = undefined;
    const date_str = formatDateFixed(&buf, days);
    if (date_str) |s| {
        if (tokensContain(model.includes, s)) return false;
    }
    const iso = isoWeekdayFromDay(days);
    if (tokensContain(model.excludes, "weekends")) {
        if (iso == model.weekend_start or iso == model.weekend_start + 1) return true;
    }
    if (tokensContain(model.excludes, weekday_names[iso - 1])) return true;
    if (date_str) |s| {
        if (tokensContain(model.excludes, s)) return true;
    }
    return false;
}

const State = struct {
    scratch: *Scratch,
    source: []const u8,
    seen_header: bool = false,
    date_format: []const u8 = "",
    axis_format: []const u8 = "%Y-%m-%d",
    inclusive: bool = false,
    weekend_start: u8 = 6,
    current_section: []const u8 = "",
    title: TextRef = .{},
    has_title: bool = false,
    category_count: u32 = 0,
    raw_count: u32 = 0,
    excludes_len: u32 = 0,
    includes_len: u32 = 0,
    last_task: i32 = -1,
    task_cnt: u32 = 0,

    fn findCategory(state: *State, text: []const u8) Error!u32 {
        for (state.scratch.categories[0..state.category_count], 0..) |category, index| {
            if (std.mem.eql(u8, state.scratch.textSlice(category.text), text)) return @intCast(index);
        }
        if (state.category_count == state.scratch.categories.len) return error.TooComplex;
        const ref = try state.scratch.appendText(text);
        const index = state.category_count;
        state.scratch.categories[index] = .{ .text = ref, .label_index = 0 };
        state.category_count += 1;
        return index;
    }

    fn autoId(state: *State) Error![]const u8 {
        state.task_cnt += 1;
        var tmp: [24]u8 = undefined;
        const raw = std.fmt.bufPrint(&tmp, "task{d}", .{state.task_cnt}) catch return error.TooComplex;
        const ref = try state.scratch.appendText(raw);
        return state.scratch.textSlice(ref);
    }
};

fn parseTaskLine(state: *State, head: []const u8, colon: usize, line: []const u8) Error!void {
    const label_text = trim(head[0..colon]);
    var data = line[colon + 1 ..];
    if (std.mem.indexOfScalar(u8, data, ';')) |semi| data = data[0..semi];
    var fields: [8][]const u8 = undefined;
    var field_count: usize = 0;
    var it = std.mem.splitScalar(u8, data, ',');
    while (it.next()) |raw_field| {
        if (field_count == fields.len) return error.Syntax;
        fields[field_count] = trim(raw_field);
        field_count += 1;
    }
    var flags = Flags{};
    var first: usize = 0;
    while (first < field_count) : (first += 1) {
        const tag = fields[first];
        if (std.mem.eql(u8, tag, "active")) {
            flags.active = true;
        } else if (std.mem.eql(u8, tag, "done")) {
            flags.done = true;
        } else if (std.mem.eql(u8, tag, "crit")) {
            flags.crit = true;
        } else if (std.mem.eql(u8, tag, "milestone")) {
            flags.milestone = true;
        } else if (std.mem.eql(u8, tag, "vert")) {
            return error.Unsupported;
        } else {
            break;
        }
    }
    const remaining = field_count - first;
    if (remaining == 0 or remaining > 3) return error.Syntax;
    var id: []const u8 = undefined;
    var start_kind: StartKind = .date;
    var start_text: []const u8 = &.{};
    var end_text: []const u8 = undefined;
    var prev_index: i32 = -1;
    switch (remaining) {
        1 => {
            const prev = state.last_task;
            if (prev < 0) return error.Syntax;
            prev_index = prev;
            start_kind = .prev_end;
            end_text = fields[first];
            id = try state.autoId();
        },
        2 => {
            start_kind = .date;
            start_text = fields[first];
            end_text = fields[first + 1];
            id = try state.autoId();
        },
        3 => {
            id = fields[first];
            start_text = fields[first + 1];
            end_text = fields[first + 2];
        },
        else => return error.Syntax,
    }
    if (remaining >= 2 and std.mem.startsWith(u8, trim(start_text), "after ")) start_kind = .after;
    if (std.mem.eql(u8, id, "")) return error.Syntax;
    const raw_index = state.raw_count;
    if (raw_index == state.scratch.raw_tasks.len) return error.TooComplex;
    const label_ref = try state.scratch.appendText(label_text);
    const category = try state.findCategory(state.current_section);
    state.scratch.raw_tasks[raw_index] = .{
        .label = label_ref,
        .category = category,
        .id = id,
        .prev_index = prev_index,
        .start_kind = start_kind,
        .start_text = start_text,
        .end_text = end_text,
        .flags = flags,
    };
    state.raw_count += 1;
    state.last_task = @intCast(raw_index);
}

fn parseDirective(state: *State, line: []const u8) Error!?bool {
    const word_end = firstWordEnd(line);
    const word = line[0..word_end];
    const rest = trim(line[word_end..]);
    if (std.ascii.eqlIgnoreCase(word, "dateformat")) {
        if (!std.mem.eql(u8, rest, "YYYY-MM-DD")) return error.Unsupported;
        state.date_format = rest;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(word, "axisformat")) {
        if (rest.len == 0) return error.Unsupported;
        state.axis_format = rest;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(word, "excludes")) {
        var it = std.mem.tokenizeAny(u8, rest, " \t,");
        while (it.next()) |token| try appendToken(state.scratch.excludes, &state.excludes_len, token);
        if (state.excludes_len == 0) return error.Syntax;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(word, "includes")) {
        var it = std.mem.tokenizeAny(u8, rest, " \t,");
        while (it.next()) |token| try appendToken(state.scratch.includes, &state.includes_len, token);
        if (state.includes_len == 0) return error.Syntax;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(word, "inclusiveenddates")) {
        if (rest.len != 0) return error.Unsupported;
        state.inclusive = true;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(word, "todaymarker")) return true; // omitted (known difference)
    if (std.ascii.eqlIgnoreCase(word, "weekend")) {
        if (std.ascii.eqlIgnoreCase(rest, "saturday")) {
            state.weekend_start = 6;
        } else if (std.ascii.eqlIgnoreCase(rest, "friday")) {
            state.weekend_start = 5;
        } else {
            return error.Unsupported;
        }
        return true;
    }
    if (std.ascii.eqlIgnoreCase(word, "weekday")) return true;
    if (std.ascii.eqlIgnoreCase(word, "title")) {
        const ref = try state.scratch.appendText(rest);
        state.title = ref;
        state.has_title = rest.len > 0;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(word, "section")) {
        state.current_section = rest;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(word, "acctitle") or std.ascii.eqlIgnoreCase(word, "accdescr")) return true;
    if (std.ascii.eqlIgnoreCase(word, "tickinterval") or
        std.ascii.eqlIgnoreCase(word, "topaxis") or
        std.ascii.eqlIgnoreCase(word, "click") or
        std.ascii.eqlIgnoreCase(word, "href") or
        std.ascii.eqlIgnoreCase(word, "call") or
        std.ascii.eqlIgnoreCase(word, "displaymode"))
    {
        return error.Unsupported;
    }
    return null;
}

fn parseDurationDays(text: []const u8) Error!?f64 {
    const s = trim(text);
    if (s.len == 0) return null;
    var i: usize = 0;
    while (i < s.len and ((s[i] >= '0' and s[i] <= '9') or s[i] == '.')) i += 1;
    if (i == 0 or i == s.len) return null;
    const number = std.fmt.parseFloat(f64, s[0..i]) catch return null;
    if (!std.math.isFinite(number) or number < 0) return null;
    const unit = s[i..];
    const days: f64 = if (std.mem.eql(u8, unit, "ms"))
        number / 86400000.0
    else if (std.mem.eql(u8, unit, "s"))
        number / 86400.0
    else if (std.mem.eql(u8, unit, "m"))
        number / 1440.0
    else if (std.mem.eql(u8, unit, "h"))
        number / 24.0
    else if (std.mem.eql(u8, unit, "d"))
        number
    else if (std.mem.eql(u8, unit, "w"))
        number * 7.0
    else if (std.mem.eql(u8, unit, "M") or std.mem.eql(u8, unit, "y"))
        // Months and years need calendar arithmetic; outside the subset.
        return error.Unsupported
    else
        return null;
    if (!std.math.isFinite(days) or days > span_days_max) return error.TooComplex;
    return days;
}

fn resolveAfter(state: *const State, text: []const u8, uses_until: bool, processed: *const [limits.diagram_gantt_tasks_max]bool) Error!?f64 {
    const prefix = if (uses_until) "until " else "after ";
    const s = trim(text);
    if (!std.mem.startsWith(u8, s, prefix)) return error.Syntax;
    var ids = std.mem.tokenizeAny(u8, s[prefix.len..], " \t");
    var found = false;
    var pending = false;
    var value: ?f64 = null;
    while (ids.next()) |id| {
        if (id.len == 0) continue;
        var matched = false;
        for (state.scratch.raw_tasks[0..state.raw_count], 0..) |raw, index| {
            if (!std.mem.eql(u8, raw.id, id)) continue;
            matched = true;
            if (!processed[index]) {
                pending = true;
                continue;
            }
            const task = state.scratch.tasks[index];
            const time = if (uses_until) task.start else task.end;
            if (uses_until) {
                if (value == null or time < value.?) value = time;
            } else {
                if (value == null or time > value.?) value = time;
            }
        }
        if (!matched) continue;
        found = true;
    }
    if (pending) return null;
    if (!found) return error.Unsupported;
    return value;
}

fn checkTaskDates(cfg: Model, start: f64, end_initial: f64, render_end: *f64) Error!f64 {
    if (!std.math.isFinite(start) or !(end_initial - start <= span_days_max)) return error.TooComplex;
    if (cfg.excludes.len == 0 and cfg.includes.len == 0) {
        render_end.* = end_initial;
        return end_initial;
    }
    var end = end_initial;
    var check = start + 1.0;
    var invalid = false;
    var render: ?f64 = null;
    const max_end = end_initial + 10000.0;
    while (check <= end) {
        if (!invalid) render = end;
        invalid = isInvalidDay(cfg, check);
        if (invalid) {
            end += 1.0;
            if (end > max_end) return error.TooComplex;
        }
        check += 1.0;
    }
    render_end.* = render orelse end;
    return end;
}

pub fn parse(source: []const u8, scratch: *Scratch) Error!Model {
    scratch.text_len = 0;
    scratch.tick_count = 0;
    var state = State{ .scratch = scratch, .source = source };
    var line_start: usize = 0;
    while (line_start < source.len) {
        const line_end = std.mem.indexOfScalarPos(u8, source, line_start, '\n') orelse source.len;
        const line = trim(source[line_start..line_end]);
        line_start = line_end + 1;
        if (line.len == 0 or std.mem.startsWith(u8, line, "%%")) continue;
        if (!state.seen_header) {
            const head_end = firstWordEnd(line);
            if (!std.ascii.eqlIgnoreCase(line[0..head_end], "gantt")) return error.Syntax;
            const after_header = trim(line[head_end..]);
            if (after_header.len != 0) return error.Unsupported;
            state.seen_header = true;
            continue;
        }
        if (try parseDirective(&state, line)) |handled| {
            _ = handled;
            continue;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.Unsupported;
        try parseTaskLine(&state, line[0..colon], colon, line);
    }
    if (!state.seen_header or state.raw_count == 0) return error.Syntax;
    if (state.date_format.len == 0) return error.Unsupported;
    if (state.raw_count > limits.diagram_gantt_tasks_max) return error.TooComplex;

    const cfg = Model{
        .excludes = scratch.excludes[0..state.excludes_len],
        .includes = scratch.includes[0..state.includes_len],
        .weekend_start = state.weekend_start,
        .axis_format = state.axis_format,
    };
    var processed: [limits.diagram_gantt_tasks_max]bool = undefined;
    @memset(processed[0..state.raw_count], false);
    const raw_count = state.raw_count;
    var min_day: f64 = std.math.inf(f64);
    var max_day: f64 = -std.math.inf(f64);
    var pass: u32 = 0;
    while (pass < 11) : (pass += 1) {
        var all_processed = true;
        for (0..raw_count) |index| {
            if (processed[index]) continue;
            const raw = scratch.raw_tasks[index];
            var start: f64 = undefined;
            switch (raw.start_kind) {
                .prev_end => {
                    if (raw.prev_index < 0 or !processed[@intCast(raw.prev_index)]) {
                        all_processed = false;
                        continue;
                    }
                    start = scratch.tasks[@intCast(raw.prev_index)].end;
                },
                .after => {
                    const found = try resolveAfter(&state, raw.start_text, false, &processed);
                    if (found == null) {
                        all_processed = false;
                        continue;
                    }
                    start = found.?;
                },
                .date => {
                    const day = parseDate(raw.start_text) orelse return error.Unsupported;
                    start = @floatFromInt(day);
                },
            }
            const end_text = trim(raw.end_text);
            var end: f64 = undefined;
            var render_end: f64 = undefined;
            if (std.mem.startsWith(u8, end_text, "until ")) {
                const found = try resolveAfter(&state, end_text, true, &processed);
                if (found == null) {
                    all_processed = false;
                    continue;
                }
                end = found.?;
                render_end = end;
            } else if (parseDate(end_text)) |end_day| {
                end = @floatFromInt(end_day + @as(i64, if (state.inclusive) 1 else 0));
                render_end = end;
            } else {
                const delta = try parseDurationDays(end_text);
                const duration_end = start + (delta orelse 0);
                end = try checkTaskDates(cfg, start, duration_end, &render_end);
            }
            if (@abs(end - start) > span_days_max) return error.TooComplex;
            min_day = @min(min_day, start);
            max_day = @max(max_day, end);
            if (max_day - min_day > span_days_max) return error.TooComplex;
            scratch.tasks[index] = .{
                .label_index = 0,
                .category = raw.category,
                .start = start,
                .end = end,
                .render_end = render_end,
                .flags = raw.flags,
                .order = @intCast(index),
            };
            processed[index] = true;
        }
        if (all_processed) break;
    }
    for (processed[0..raw_count]) |done| {
        if (!done) return error.Unsupported;
    }

    // Categories and label boxes, in Mermaid's data order: first by first task appearance, then
    // the labels (title + unique section titles + tasks).
    var label_count: u32 = 0;
    var title_label: u32 = parser.none;
    if (state.has_title) {
        if (label_count == scratch.labels.len) return error.TooComplex;
        scratch.labels[label_count] = .{ .text = state.title, .kind = .title };
        title_label = label_count;
        label_count += 1;
    }
    for (scratch.categories[0..state.category_count]) |*category| {
        if (label_count == scratch.labels.len) return error.TooComplex;
        category.label_index = label_count;
        scratch.labels[label_count] = .{ .text = category.text, .kind = .section };
        label_count += 1;
    }
    for (0..raw_count) |index| {
        const raw = scratch.raw_tasks[index];
        if (label_count == scratch.labels.len) return error.TooComplex;
        scratch.tasks[index].label_index = label_count;
        scratch.labels[label_count] = .{ .text = raw.label, .kind = .task };
        label_count += 1;
        scratch.categories[scratch.tasks[index].category].height += 1;
    }
    var min_day_check: f64 = std.math.inf(f64);
    var max_day_check: f64 = -std.math.inf(f64);
    for (scratch.tasks[0..raw_count]) |task| {
        min_day_check = @min(min_day_check, task.start);
        max_day_check = @max(max_day_check, task.end);
    }
    assert(min_day_check == min_day and max_day_check == max_day);
    return .{
        .text = scratch.text_pool[0..scratch.text_len],
        .labels = scratch.labels[0..label_count],
        .tasks = scratch.tasks[0..raw_count],
        .categories = scratch.categories[0..state.category_count],
        .title_label = title_label,
        .axis_format = state.axis_format,
        .excludes = scratch.excludes[0..state.excludes_len],
        .includes = scratch.includes[0..state.includes_len],
        .weekend_start = state.weekend_start,
        .min_day = min_day,
        .max_day = max_day,
    };
}

// ---- Time scale, d3-time ticks and axis formatting ----

fn timeScale(model: Model, width_css: f64, t: f64) f64 {
    const range = width_css - metrics.left_padding - metrics.right_padding;
    const span = model.max_day - model.min_day;
    if (range <= 0 or span <= 0) return 0;
    const rel = (t - model.min_day) / span;
    return @floor(rel * range + 0.5);
}

const IntervalKind = enum { day, week, month, year };
const Interval = struct { kind: IntervalKind, step: u32, duration: f64 };

const tick_intervals = [_]Interval{
    .{ .kind = .day, .step = 1, .duration = 1 },
    .{ .kind = .day, .step = 2, .duration = 2 },
    .{ .kind = .week, .step = 1, .duration = 7 },
    .{ .kind = .month, .step = 1, .duration = 30 },
    .{ .kind = .month, .step = 3, .duration = 90 },
    .{ .kind = .year, .step = 1, .duration = 365 },
};

fn niceTickStep(raw: f64) u32 {
    if (!(raw > 1) or !std.math.isFinite(raw)) return 1;
    const power = std.math.pow(f64, 10, @floor(std.math.log10(raw)));
    const error_value = raw / power;
    const factor: f64 = if (error_value >= 7.07) 10 else if (error_value >= 3.16) 5 else if (error_value >= 1.41) 2 else 1;
    const step = factor * power;
    // A span-bound guarantee keeps this small; clamp anyway so no float can reach the cast out of range.
    if (!std.math.isFinite(step) or step >= 1_000_000.0) return 1_000_000;
    return @intFromFloat(step);
}

fn chooseInterval(span_days: f64) Interval {
    const target = span_days / 10.0;
    var i: usize = 0;
    while (i < tick_intervals.len and tick_intervals[i].duration <= target) i += 1;
    if (i == 0) return tick_intervals[0];
    if (i == tick_intervals.len) {
        const years = span_days / 365.0;
        return .{ .kind = .year, .step = niceTickStep(years / 10.0), .duration = 365 };
    }
    const a = tick_intervals[i - 1];
    const b = tick_intervals[i];
    return if (target < (a.duration + b.duration) / 2.0) a else b;
}

const month_abbrev = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const month_full = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

fn appendBytes(out: []u8, index: *usize, bytes: []const u8) Error!void {
    if (index.* + bytes.len > out.len) return error.TooComplex;
    @memcpy(out[index.*..][0..bytes.len], bytes);
    index.* += bytes.len;
}

fn appendPadded(out: []u8, index: *usize, value: i64, width: usize) Error!void {
    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return error.TooComplex;
    if (text.len < width) {
        var pad = width - text.len;
        while (pad > 0) : (pad -= 1) try appendBytes(out, index, "0");
    }
    try appendBytes(out, index, text);
}

fn formatAxisTick(out: []u8, index: *usize, day: f64, fmt: []const u8) Error!void {
    const civil = civilFromDays(@intFromFloat(@floor(day)));
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try appendBytes(out, index, fmt[i .. i + 1]);
            continue;
        }
        i += 1;
        switch (fmt[i]) {
            'Y' => try appendPadded(out, index, civil.year, 4),
            'm' => try appendPadded(out, index, civil.month, 2),
            'd' => try appendPadded(out, index, civil.day, 2),
            'y' => try appendPadded(out, index, @mod(civil.year, 100), 2),
            'b' => try appendBytes(out, index, month_abbrev[@intCast(civil.month - 1)]),
            'B' => try appendBytes(out, index, month_full[@intCast(civil.month - 1)]),
            else => return error.Unsupported,
        }
    }
}

fn appendTick(scratch: *Scratch, model: Model, day: f64) Error!void {
    if (scratch.tick_count == scratch.ticks.len) return error.TooComplex;
    const start_index = scratch.text_len;
    var index: usize = start_index;
    try formatAxisTick(scratch.text_pool, &index, day, model.axis_format);
    scratch.text_len = @intCast(index);
    scratch.ticks[scratch.tick_count] = .{ .day = day, .text = .{ .start = start_index, .len = @intCast(index - start_index) } };
    scratch.tick_count += 1;
}

fn nextMonth(year: *i64, month: *i64) void {
    month.* += 1;
    if (month.* > 12) {
        month.* = 1;
        year.* += 1;
    }
}

/// d3-time's `timeScale.ticks(10)` for a day-granular scale, clipped to the bounds.
pub fn prepareTicks(model: Model, width_css: f64, scratch: *Scratch) Error!void {
    _ = width_css;
    scratch.tick_count = 0;
    // Keep the label text at the front of the shared pool; ticks append after it.
    if (model.text.len <= scratch.text_pool.len) scratch.text_len = @intCast(model.text.len);
    if (!std.math.isFinite(model.min_day) or !std.math.isFinite(model.max_day)) return error.TooComplex;
    const span = model.max_day - model.min_day;
    if (span <= 0) return;
    if (span > span_days_max) return error.TooComplex;
    const choice = chooseInterval(span);
    const min_day = model.min_day;
    const max_day = model.max_day;
    switch (choice.kind) {
        .day => {
            var k: i64 = @intFromFloat(@ceil(min_day));
            var guard: u32 = 0;
            while (guard < 400000) : (guard += 1) {
                const civil = civilFromDays(k);
                const ok = choice.step <= 1 or @mod(civil.day - 1, choice.step) == 0;
                if (ok) break;
                k += 1;
            }
            while (@as(f64, @floatFromInt(k)) < max_day) : (k += choice.step) {
                if (@as(f64, @floatFromInt(k)) >= min_day) try appendTick(scratch, model, @floatFromInt(k));
            }
        },
        .week => {
            var k: i64 = @intFromFloat(@ceil(min_day));
            var guard: u32 = 0;
            while (isoWeekdayFromDay(k) != 7 and guard < 14) : (guard += 1) k += 1;
            while (@as(f64, @floatFromInt(k)) < max_day) : (k += 7 * choice.step) {
                try appendTick(scratch, model, @floatFromInt(k));
            }
        },
        .month => {
            const civil = civilFromDays(@intFromFloat(@floor(min_day)));
            var year = civil.year;
            var month = civil.month;
            if (@as(f64, @floatFromInt(daysFromCivil(year, month, 1))) < min_day) nextMonth(&year, &month);
            var guard: u32 = 0;
            while (choice.step > 1 and @mod(month - 1, choice.step) != 0 and guard < 48) : (guard += 1) nextMonth(&year, &month);
            var value = daysFromCivil(year, month, 1);
            while (@as(f64, @floatFromInt(value)) < max_day) {
                try appendTick(scratch, model, @floatFromInt(value));
                var advance: u32 = 0;
                while (advance < choice.step) : (advance += 1) nextMonth(&year, &month);
                value = daysFromCivil(year, month, 1);
            }
        },
        .year => {
            const civil = civilFromDays(@intFromFloat(@floor(min_day)));
            var year = civil.year;
            if (@as(f64, @floatFromInt(daysFromCivil(year, 1, 1))) < min_day) year += 1;
            if (choice.step > 1) {
                var guard: u32 = 0;
                while (@mod(year, choice.step) != 0 and guard < 1000) : (guard += 1) year += 1;
            }
            var value = daysFromCivil(year, 1, 1);
            while (@as(f64, @floatFromInt(value)) < max_day) {
                try appendTick(scratch, model, @floatFromInt(value));
                year += choice.step;
                value = daysFromCivil(year, 1, 1);
            }
        },
    }
}

// ---- Scene construction ----

fn addBox(prim: *primitive.Scratch, box: primitive.Box) Error!void {
    prim.addBox(box) catch return error.TooComplex;
}

fn addTextRun(
    prim: *primitive.Scratch,
    text: TextRef,
    box: LabelBox,
    alignment: primitive.Align,
    anchor_x: f64,
    baseline_y: f64,
    font_css: f64,
    paint: primitive.Paint,
) Error!void {
    const center_x: f64 = switch (alignment) {
        .center => anchor_x,
        .left => anchor_x + box.width / 2,
        .right => anchor_x - box.width / 2,
    };
    prim.addText(.{
        .text = text,
        .x = center_x,
        .y = baseline_y,
        .width = box.width,
        .height = box.height,
        .wrap = 1e9,
        .alignment = alignment,
        .paint = paint,
        .baseline_y = baseline_y,
        .style = .{ .font_css = font_css, .line_height = 1.5 },
    }) catch return error.TooComplex;
}

fn drawExcludeDays(model: Model, width_css: f64, height: f64, prim: *primitive.Scratch) Error!void {
    if (model.excludes.len == 0 and model.includes.len == 0) return;
    if (model.max_day - model.min_day > 5 * 366) return;
    var range_start: f64 = undefined;
    var range_end: f64 = undefined;
    var in_range = false;
    var d = model.min_day;
    while (d <= model.max_day) : (d += 1.0) {
        if (isInvalidDay(model, d)) {
            if (!in_range) {
                range_start = d;
                in_range = true;
            }
            range_end = d;
        } else if (in_range) {
            try emitExcludeRange(model, width_css, height, range_start, range_end, prim);
            in_range = false;
        }
    }
    if (in_range) try emitExcludeRange(model, width_css, height, range_start, range_end, prim);
}

fn emitExcludeRange(model: Model, width_css: f64, height: f64, start: f64, end: f64, prim: *primitive.Scratch) Error!void {
    const x0 = timeScale(model, width_css, @floor(start)) + metrics.left_padding;
    const x1 = timeScale(model, width_css, @floor(end) + 1.0) + metrics.left_padding;
    const top = metrics.grid_line_start_padding;
    try addBox(prim, .{
        .x = x0,
        .y = top,
        .width = @max(x1 - x0, 0),
        .height = height - metrics.top_padding - top,
        .fill = .gantt_exclude,
        .fill_alpha = 255,
    });
}

fn taskPaints(flags: Flags) struct { fill: primitive.Paint, stroke: primitive.Paint } {
    if (flags.active) {
        return .{
            .fill = .gantt_active_fill,
            .stroke = if (flags.crit) .gantt_crit_stroke else .gantt_active_stroke,
        };
    }
    if (flags.done) {
        return .{
            .fill = .gantt_done_fill,
            .stroke = if (flags.crit) .gantt_crit_stroke else .gantt_done_stroke,
        };
    }
    if (flags.crit) return .{ .fill = .gantt_crit_fill, .stroke = .gantt_crit_stroke };
    return .{ .fill = .gantt_task_fill, .stroke = .gantt_task_stroke };
}

fn sectionPaint(category: u32) primitive.Paint {
    return switch (category % metrics.number_section_styles) {
        0 => .gantt_section0,
        1 => .gantt_section1,
        2 => .gantt_section2,
        else => .gantt_section3,
    };
}

pub fn build(
    model: Model,
    width_css: f64,
    label_boxes: []const LabelBox,
    scratch: *Scratch,
    prim: *primitive.Scratch,
) Error!primitive.Scene {
    assert(label_boxes.len == model.labels.len);
    if (scratch.tick_count > scratch.tick_boxes.len) return error.TooComplex;
    if (width_css - metrics.left_padding - metrics.right_padding <= 0) return error.TooComplex;
    prim.box_len = 0;
    prim.line_len = 0;
    prim.text_len = 0;
    const task_count: u32 = @intCast(model.tasks.len);
    const gap = metrics.bar_height + metrics.bar_gap;
    const height = 2 * metrics.top_padding + @as(f64, @floatFromInt(task_count)) * gap;
    try drawExcludeDays(model, width_css, height, prim);
    // Grid lines and tick labels (boxes so they paint in order under the section bands).
    const grid_top = metrics.grid_line_start_padding;
    const grid_height = height - metrics.top_padding - grid_top;
    const grid_y = height - 50.0;
    const tick_baseline = grid_y + 3.0 + metrics.tick_font_css_px;
    for (0..scratch.tick_count) |tick_index| {
        const tick = scratch.ticks[tick_index];
        const rel = timeScale(model, width_css, tick.day);
        try addBox(prim, .{
            .x = metrics.left_padding + rel,
            .y = grid_top,
            .width = 1,
            .height = grid_height,
            .fill = .gantt_grid,
            .fill_alpha = 255,
        });
        try addTextRun(prim, tick.text, scratch.tick_boxes[tick_index], .center, metrics.left_padding + rel + 0.5, tick_baseline, metrics.tick_font_css_px, .text);
    }
    // Section bands: one per task row, coloured by the task's unique section category.
    for (model.tasks) |task| {
        try addBox(prim, .{
            .x = 0,
            .y = @as(f64, @floatFromInt(task.order)) * gap + metrics.top_padding - 2,
            .width = width_css - metrics.right_padding / 2,
            .height = gap,
            .fill = sectionPaint(task.category),
            .fill_alpha = 255,
        });
    }
    // Section titles, at the vertical centre of each category's rows.
    var prev_gap: f64 = 0;
    for (model.categories) |category| {
        const box = label_boxes[category.label_index];
        const baseline = @as(f64, @floatFromInt(category.height)) * gap / 2 + prev_gap * gap + metrics.top_padding;
        const label = model.labels[category.label_index];
        try addTextRun(prim, label.text, box, .left, 10, baseline, metrics.section_font_css_px, .gantt_text_title);
        prev_gap += @floatFromInt(category.height);
    }
    // Task bars and labels.
    for (model.tasks) |task| {
        const paints = taskPaints(task.flags);
        const start_rel = timeScale(model, width_css, task.start);
        const end_rel = timeScale(model, width_css, task.render_end);
        const row_y = @as(f64, @floatFromInt(task.order)) * gap + metrics.top_padding;
        if (task.flags.milestone) {
            const mid = (start_rel + timeScale(model, width_css, task.end)) / 2;
            const center_x = mid + metrics.left_padding;
            const center_y = row_y + metrics.bar_height / 2;
            const side = metrics.bar_height * 0.8;
            try addBox(prim, .{
                .x = center_x - side / 2,
                .y = center_y - side / 2,
                .width = side,
                .height = side,
                .radius = 3.0 * 0.8,
                .rotation = std.math.pi / 4.0,
                .fill = paints.fill,
                .fill_alpha = 255,
                .border = paints.stroke,
                .border_width = 2.0 * 0.8,
            });
        } else {
            try addBox(prim, .{
                .x = metrics.left_padding + start_rel,
                .y = row_y,
                .width = @max(end_rel - start_rel, 0),
                .height = metrics.bar_height,
                .radius = 3,
                .fill = paints.fill,
                .fill_alpha = 255,
                .border = paints.stroke,
                .border_width = 2,
            });
        }
        var start_x = start_rel;
        var end_x = end_rel;
        if (task.flags.milestone) {
            start_x += 0.5 * (timeScale(model, width_css, task.end) - start_rel) - 0.5 * metrics.bar_height;
            end_x = start_x + metrics.bar_height;
        }
        const box = label_boxes[task.label_index];
        const label = model.labels[task.label_index];
        var anchor_x: f64 = undefined;
        var alignment: primitive.Align = .center;
        var outside = false;
        if (box.width > end_x - start_x) {
            outside = true;
            if (end_x + box.width + 1.5 * metrics.left_padding > width_css) {
                anchor_x = start_x + metrics.left_padding - 5;
                alignment = .right;
            } else {
                anchor_x = end_x + metrics.left_padding + 5;
                alignment = .left;
            }
        } else {
            anchor_x = (end_x - start_x) / 2 + start_x + metrics.left_padding;
            alignment = .center;
        }
        const paint: primitive.Paint = if (outside)
            .gantt_text_outside
        else if (task.flags.active or task.flags.done)
            .gantt_text_strong
        else
            .gantt_text_inside;
        const baseline = @as(f64, @floatFromInt(task.order)) * gap + metrics.bar_height / 2 + (metrics.font_css_px / 2 - 2) + metrics.top_padding;
        try addTextRun(prim, label.text, box, alignment, anchor_x, baseline, metrics.font_css_px, paint);
    }
    if (model.title_label != parser.none) {
        const box = label_boxes[model.title_label];
        const label = model.labels[model.title_label];
        try addTextRun(prim, label.text, box, .center, width_css / 2, metrics.title_top_margin, metrics.title_font_css_px, .gantt_text_title);
    }
    return .{
        .width = width_css,
        .height = height,
        .boxes = prim.boxes[0..prim.box_len],
        .lines = prim.lines[0..prim.line_len],
        .texts = prim.texts[0..prim.text_len],
    };
}

test "gantt: the reference chart parses and lays out at Mermaid's 784x364 viewBox" {
    const testing = std.testing;
    const source =
        "gantt\n" ++
        "    dateFormat  YYYY-MM-DD\n" ++
        "    title       Adding GANTT diagram functionality to mermaid\n" ++
        "    excludes    weekends\n" ++
        "    section A section\n" ++
        "    Completed task            :done,    des1, 2014-01-06,2014-01-08\n" ++
        "    Active task               :active,  des2, 2014-01-09, 3d\n" ++
        "    Future task               :         des3, after des2, 5d\n" ++
        "    Future task2              :         des4, after des3, 5d\n" ++
        "    section Critical tasks\n" ++
        "    Completed task in the critical line :crit, done, 2014-01-06,24h\n" ++
        "    Implement parser and jison          :crit, done, after des1, 2d\n" ++
        "    Create tests for parser             :crit, active, 3d\n" ++
        "    Future task in critical line        :crit, 5d\n" ++
        "    Create tests for renderer           :2d\n" ++
        "    Add to mermaid                      :1d\n" ++
        "    Functionality added                 :milestone, 2014-01-25, 0d\n";
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prim = try primitive.Scratch.init(testing.allocator);
    defer prim.deinit(testing.allocator);
    const model = try parse(source, &scratch);
    try testing.expectEqual(@as(usize, 11), model.tasks.len);
    try testing.expectEqual(@as(usize, 2), model.categories.len);
    try testing.expectEqual(@as(usize, 14), model.labels.len);
    try testing.expectEqual(@as(f64, @floatFromInt(daysFromCivil(2014, 1, 6))), model.min_day);
    try testing.expectEqual(@as(f64, @floatFromInt(daysFromCivil(2014, 1, 28))), model.max_day);
    try prepareTicks(model, 784, &scratch);
    try testing.expectEqual(@as(u32, 11), scratch.tick_count);
    try testing.expectEqual(@as(f64, @floatFromInt(daysFromCivil(2014, 1, 7))), scratch.ticks[0].day);
    try testing.expectEqual(@as(f64, @floatFromInt(daysFromCivil(2014, 1, 27))), scratch.ticks[10].day);
    var label_boxes: [limits.diagram_gantt_labels_max]LabelBox = undefined;
    for (model.labels, 0..) |_, i| label_boxes[i] = .{ .width = 10, .height = 16.5, .lines = 1 };
    for (0..scratch.tick_count) |i| scratch.tick_boxes[i] = .{ .width = 55, .height = 15, .lines = 1 };
    const scene = try build(model, 784, label_boxes[0..model.labels.len], &scratch, &prim);
    try testing.expectApproxEqAbs(@as(f64, 784), scene.width, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 364), scene.height, 0.001);
    // Excludes (3 weekend ranges), grid lines (11), section bands (11), task bars (11).
    try testing.expectEqual(@as(usize, 36), scene.boxes.len);
    try testing.expectEqual(@as(usize, 25), scene.texts.len);
    const exclude0 = scene.boxes[0];
    try testing.expectApproxEqAbs(@as(f64, 219), exclude0.x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 58), exclude0.width, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 35), exclude0.y, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 279), exclude0.height, 0.01);
    const tasks_start: usize = 3 + 11 + 11;
    const expected = [_]struct { x: f64, y: f64, w: f64 }{
        .{ .x = 75, .y = 50, .w = 58 },
        .{ .x = 161, .y = 74, .w = 145 },
        .{ .x = 306, .y = 98, .w = 201 },
        .{ .x = 507, .y = 122, .w = 202 },
        .{ .x = 75, .y = 146, .w = 29 },
        .{ .x = 133, .y = 170, .w = 57 },
        .{ .x = 190, .y = 194, .w = 144 },
        .{ .x = 334, .y = 218, .w = 202 },
        .{ .x = 536, .y = 242, .w = 58 },
        .{ .x = 594, .y = 266, .w = 29 },
    };
    for (expected, 0..) |want, i| {
        const bar = scene.boxes[tasks_start + i];
        try testing.expectApproxEqAbs(want.x, bar.x, 0.01);
        try testing.expectApproxEqAbs(want.y, bar.y, 0.01);
        try testing.expectApproxEqAbs(want.w, bar.width, 0.01);
        try testing.expectApproxEqAbs(@as(f64, 20), bar.height, 0.01);
    }
    const milestone = scene.boxes[tasks_start + 10];
    try testing.expectApproxEqAbs(@as(f64, 623), milestone.x + milestone.width / 2, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 300), milestone.y + milestone.height / 2, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 16), milestone.width, 0.01);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(std.math.pi / 4.0)), milestone.rotation, 0.001);
    // The title and the tick axis use SVG baseline coordinates.
    try testing.expectApproxEqAbs(@as(f64, 25), scene.texts[24].baseline_y.?, 0.001);
    try testing.expectApproxEqAbs(@as(f64, 327), scene.texts[0].baseline_y.?, 0.001);
}

test "gantt: huge durations and spans are refused, not overflowed" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    // The M8 exit review's crash: a 10^18-day duration reached @intFromFloat in niceTickStep.
    try testing.expectError(error.TooComplex, parse("gantt\n dateFormat YYYY-MM-DD\n task : a, 2024-01-01, 999999999999999999d\n", &scratch));
    // The same duration under excludes must not hang in checkTaskDates.
    try testing.expectError(error.TooComplex, parse("gantt\n dateFormat YYYY-MM-DD\n excludes weekends\n task : a, 2024-01-01, 999999999999999999d\n", &scratch));
    // Explicit dates beyond the span limit are refused before the tick step.
    try testing.expectError(error.TooComplex, parse("gantt\n dateFormat YYYY-MM-DD\n task : a, 0000-01-01, 9999-12-31\n", &scratch));
    // A span at the limit still parses, ticks and builds.
    const model = try parse("gantt\n dateFormat YYYY-MM-DD\n task : a, 2024-01-01, 36525d\n", &scratch);
    try prepareTicks(model, 900, &scratch);
    try testing.expect(scratch.tick_count > 0);
    try testing.expectEqual(@as(u32, 1_000_000), niceTickStep(1e300));
}

test "gantt: parser fuzzing stays bounded" {
    const testing = std.testing;
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prim = try primitive.Scratch.init(testing.allocator);
    defer prim.deinit(testing.allocator);
    var boxes: [limits.diagram_gantt_labels_max]LabelBox = undefined;
    var prng = std.Random.DefaultPrng.init(0x6a17);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    const seeds = [_][]const u8{
        "gantt\n dateFormat YYYY-MM-DD\n section S\n task :done, a, 2024-01-01, 2d\n",
        "gantt\n dateFormat YYYY-MM-DD\n excludes weekends\n task :after nope, 3d\n",
        "gantt\n title x\n task :milestone, 2024-02-30, 0d\n",
        "gantt\n dateFormat YYYY-MM-DD\n task : a, 2024-01-01, 999999999999999999d\n",
        "gantt\n dateFormat YYYY-MM-DD\n excludes weekends\n task : a, 2024-01-01, 999999d\n",
        "gantt\n dateFormat YYYY-MM-DD\n includes 2024-01-02\n excludes weekends\n task : a, after nope, 3000d\n",
    };
    for (0..256) |_| {
        var len: usize = 0;
        if (random.boolean()) {
            const seed = seeds[random.uintLessThan(usize, seeds.len)];
            const take = if (seed.len == 0) 0 else random.uintLessThan(usize, seed.len + 1);
            @memcpy(buf[0..take], seed[0..take]);
            len = take;
        } else {
            len = random.uintLessThan(usize, buf.len + 1);
            for (buf[0..len]) |*byte| byte.* = random.int(u8);
        }
        if (parse(buf[0..len], &scratch)) |model| {
            for (model.labels, 0..) |_, i| boxes[i] = .{ .width = 40, .height = 16.5, .lines = 1 };
            if (prepareTicks(model, 900, &scratch)) |_| {
                for (0..scratch.tick_count) |i| scratch.tick_boxes[i] = .{ .width = 40, .height = 15, .lines = 1 };
                _ = build(model, 900, boxes[0..model.labels.len], &scratch, &prim) catch {};
            } else |_| {}
        } else |_| {}
    }
}

test "gantt: generated 50-task bench layout" {
    const testing = std.testing;
    var buf: [8192]u8 = undefined;
    var len: usize = 0;
    const text = std.fmt.bufPrint(buf[len..], "gantt\n  dateFormat YYYY-MM-DD\n  title 50 tasks\n  excludes weekends\n  section S\n", .{}) catch unreachable;
    len += text.len;
    for (0..50) |i| {
        const line = if (i == 0)
            std.fmt.bufPrint(buf[len..], "  Task {d} :done, id{d}, 2024-01-01, 2d\n", .{ i, i }) catch unreachable
        else
            std.fmt.bufPrint(buf[len..], "  Task {d} : id{d}, after id{d}, {d}d\n", .{ i, i, i - 1, i % 5 + 1 }) catch unreachable;
        len += line.len;
    }
    var scratch = try Scratch.init(testing.allocator);
    defer scratch.deinit(testing.allocator);
    var prim = try primitive.Scratch.init(testing.allocator);
    defer prim.deinit(testing.allocator);
    const model = try parse(buf[0..len], &scratch);
    var boxes: [limits.diagram_gantt_labels_max]LabelBox = undefined;
    for (model.labels, 0..) |_, i| boxes[i] = .{ .width = 62, .height = 16.5, .lines = 1 };
    try prepareTicks(model, 900, &scratch);
    for (0..scratch.tick_count) |i| scratch.tick_boxes[i] = .{ .width = 60, .height = 15, .lines = 1 };
    const scene = try build(model, 900, boxes[0..model.labels.len], &scratch, &prim);
    try testing.expect(scene.height > 1000);
}
