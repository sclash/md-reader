//! GitHub's alert octicons (primer/octicons, MIT licence): the 16 × 16 SVG paths GitHub's HTML
//! carries for `> [!NOTE]` … `> [!CAUTION]` (copied from `tests/reference/m2-alerts.gh.html`),
//! parsed at compile time into outlines FreeType fills (`ft.fillOutline`, nonzero, as SVG fills).
//! Arcs become cubic Béziers (SVG 1.1 F.6.5's endpoint-to-centre conversion, at most 90° each),
//! so nothing is parsed or allocated at run time. Pure data: `text/shapes.zig` scales them.
const std = @import("std");

const assert = std.debug.assert;

pub const Icon = enum { info, light_bulb, report, alert, stop };

/// The paths' viewBox side.
pub const view_box = 16;

/// A point on the outline, or a cubic Bézier's control point (two between on-points).
pub const Tag = enum(u1) { on, cubic };

/// One icon in viewBox units, y down: `contour_ends[i]` is the index of contour i's last point.
pub const Outline = struct {
    points: []const [2]f32,
    tags: []const Tag,
    contour_ends: []const u16,
};

/// Bounds of one parsed path: the light bulb, the largest, has 101 points (3 contours); the others
/// 67–78 points in 4 contours.
pub const points_max = 128;
pub const contours_max = 8;

const paths = .{
    .info = "M0 8a8 8 0 1 1 16 0A8 8 0 0 1 0 8Zm8-6.5a6.5 6.5 0 1 0 0 13 6.5 6.5 0 0 0 0-13ZM6.5 7.75A.75.75 0 0 1 7.25 7h1a.75.75 0 0 1 .75.75v2.75h.25a.75.75 0 0 1 0 1.5h-2a.75.75 0 0 1 0-1.5h.25v-2h-.25a.75.75 0 0 1-.75-.75ZM8 6a1 1 0 1 1 0-2 1 1 0 0 1 0 2Z",
    .light_bulb = "M8 1.5c-2.363 0-4 1.69-4 3.75 0 .984.424 1.625.984 2.304l.214.253c.223.264.47.556.673.848.284.411.537.896.621 1.49a.75.75 0 0 1-1.484.211c-.04-.282-.163-.547-.37-.847a8.456 8.456 0 0 0-.542-.68c-.084-.1-.173-.205-.268-.32C3.201 7.75 2.5 6.766 2.5 5.25 2.5 2.31 4.863 0 8 0s5.5 2.31 5.5 5.25c0 1.516-.701 2.5-1.328 3.259-.095.115-.184.22-.268.319-.207.245-.383.453-.541.681-.208.3-.33.565-.37.847a.751.751 0 0 1-1.485-.212c.084-.593.337-1.078.621-1.489.203-.292.45-.584.673-.848.075-.088.147-.173.213-.253.561-.679.985-1.32.985-2.304 0-2.06-1.637-3.75-4-3.75ZM5.75 12h4.5a.75.75 0 0 1 0 1.5h-4.5a.75.75 0 0 1 0-1.5ZM6 15.25a.75.75 0 0 1 .75-.75h2.5a.75.75 0 0 1 0 1.5h-2.5a.75.75 0 0 1-.75-.75Z",
    .report = "M0 1.75C0 .784.784 0 1.75 0h12.5C15.216 0 16 .784 16 1.75v9.5A1.75 1.75 0 0 1 14.25 13H8.06l-2.573 2.573A1.458 1.458 0 0 1 3 14.543V13H1.75A1.75 1.75 0 0 1 0 11.25Zm1.75-.25a.25.25 0 0 0-.25.25v9.5c0 .138.112.25.25.25h2a.75.75 0 0 1 .75.75v2.19l2.72-2.72a.749.749 0 0 1 .53-.22h6.5a.25.25 0 0 0 .25-.25v-9.5a.25.25 0 0 0-.25-.25Zm7 2.25v2.5a.75.75 0 0 1-1.5 0v-2.5a.75.75 0 0 1 1.5 0ZM9 9a1 1 0 1 1-2 0 1 1 0 0 1 2 0Z",
    .alert = "M6.457 1.047c.659-1.234 2.427-1.234 3.086 0l6.082 11.378A1.75 1.75 0 0 1 14.082 15H1.918a1.75 1.75 0 0 1-1.543-2.575Zm1.763.707a.25.25 0 0 0-.44 0L1.698 13.132a.25.25 0 0 0 .22.368h12.164a.25.25 0 0 0 .22-.368Zm.53 3.996v2.5a.75.75 0 0 1-1.5 0v-2.5a.75.75 0 0 1 1.5 0ZM9 11a1 1 0 1 1-2 0 1 1 0 0 1 2 0Z",
    .stop = "M4.47.22A.749.749 0 0 1 5 0h6c.199 0 .389.079.53.22l4.25 4.25c.141.14.22.331.22.53v6a.749.749 0 0 1-.22.53l-4.25 4.25A.749.749 0 0 1 11 16H5a.749.749 0 0 1-.53-.22L.22 11.53A.749.749 0 0 1 0 11V5c0-.199.079-.389.22-.53Zm.84 1.28L1.5 5.31v5.38l3.81 3.81h5.38l3.81-3.81V5.31L10.69 1.5ZM8 4a.75.75 0 0 1 .75.75v3.5a.75.75 0 0 1-1.5 0v-3.5A.75.75 0 0 1 8 4Zm0 8a1 1 0 1 1 0-2 1 1 0 0 1 0 2Z",
};

const outlines = blk: {
    var parsed: [@typeInfo(Icon).@"enum".field_names.len]Outline = undefined;
    for (@typeInfo(Icon).@"enum".field_names, &parsed) |name, *out| out.* = parse(@field(paths, name));
    break :blk parsed;
};

pub fn outline(icon: Icon) Outline {
    return outlines[@intFromEnum(icon)];
}

fn parse(comptime d: []const u8) Outline {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var builder: Builder = .{ .d = d };
        builder.run();
        const points = builder.points[0..builder.len].*;
        const tags = builder.tags[0..builder.len].*;
        const ends = builder.ends[0..builder.contours].*;
        return .{ .points = &points, .tags = &tags, .contour_ends = &ends };
    }
}

const Vec = struct {
    x: f64,
    y: f64,

    fn add(a: Vec, b: Vec) Vec {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    fn sub(a: Vec, b: Vec) Vec {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    fn scale(a: Vec, k: f64) Vec {
        return .{ .x = a.x * k, .y = a.y * k };
    }
};

/// An SVG path's commands (M L H V C S A Z, absolute and relative, implicit repeats) → contours.
const Builder = struct {
    d: []const u8,
    at: usize = 0,
    points: [points_max][2]f32 = undefined,
    tags: [points_max]Tag = undefined,
    len: usize = 0,
    ends: [contours_max]u16 = undefined,
    contours: usize = 0,
    current: Vec = .{ .x = 0, .y = 0 },
    start: Vec = .{ .x = 0, .y = 0 },
    /// The last cubic's second control point, for `S` (null after any other command).
    control: ?Vec = null,
    open: bool = false,

    fn run(b: *Builder) void {
        var command: u8 = 0;
        while (true) {
            b.skipSeparators();
            if (b.at == b.d.len) break;
            const char = b.d[b.at];
            if (std.ascii.isAlphabetic(char)) {
                command = char;
                b.at += 1;
            } else if (command == 'M' or command == 'm') {
                command = if (command == 'M') 'L' else 'l'; // pairs after a move are lines
            }
            b.step(command);
        }
        b.close();
        assert(b.contours > 0 and b.len >= 3);
    }

    fn step(b: *Builder, command: u8) void {
        const relative = std.ascii.isLower(command);
        const base: Vec = if (relative) b.current else .{ .x = 0, .y = 0 };
        switch (std.ascii.toUpper(command)) {
            'M' => {
                b.close();
                b.current = base.add(b.pair());
                b.start = b.current;
                b.on(b.current);
                b.open = true;
                b.control = null;
            },
            'L' => b.lineTo(base.add(b.pair())),
            'H' => b.lineTo(.{ .x = base.x + b.number(), .y = b.current.y }),
            'V' => b.lineTo(.{ .x = b.current.x, .y = base.y + b.number() }),
            'C' => {
                const c1 = base.add(b.pair());
                const c2 = base.add(b.pair());
                b.cubicTo(c1, c2, base.add(b.pair()));
            },
            'S' => {
                const c1 = if (b.control) |c| b.current.scale(2).sub(c) else b.current;
                const c2 = base.add(b.pair());
                b.cubicTo(c1, c2, base.add(b.pair()));
            },
            'A' => {
                const radii = b.pair();
                const rotation_deg = b.number();
                const large = b.flag();
                const sweep = b.flag();
                b.arcTo(radii, rotation_deg, large, sweep, base.add(b.pair()));
            },
            'Z' => {
                b.close();
                b.current = b.start;
            },
            else => @compileError("unsupported SVG path command " ++ [1]u8{command}),
        }
    }

    /// A command drawn after `Z` without a move starts a new contour at the subpath's start.
    fn reopen(b: *Builder) void {
        if (b.open) return;
        b.on(b.current);
        b.open = true;
    }

    fn lineTo(b: *Builder, to: Vec) void {
        b.reopen();
        b.on(to);
        b.current = to;
        b.control = null;
    }

    fn cubicTo(b: *Builder, c1: Vec, c2: Vec, to: Vec) void {
        b.reopen();
        b.push(c1, .cubic);
        b.push(c2, .cubic);
        b.on(to);
        b.current = to;
        b.control = c2;
    }

    /// SVG 1.1 F.6.5 (endpoint to centre), then one cubic per ≤ 90° with k = 4/3·tan(δ/4).
    fn arcTo(b: *Builder, radii: Vec, rotation_deg: f64, large: bool, sweep: bool, to: Vec) void {
        const from = b.current;
        if (from.x == to.x and from.y == to.y) return;
        var rx = @abs(radii.x);
        var ry = @abs(radii.y);
        if (rx == 0 or ry == 0) return b.lineTo(to);
        const phi = rotation_deg * std.math.pi / 180;
        const cos_phi = @cos(phi);
        const sin_phi = @sin(phi);
        const half = from.sub(to).scale(0.5);
        const x1 = cos_phi * half.x + sin_phi * half.y;
        const y1 = -sin_phi * half.x + cos_phi * half.y;
        const lambda = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry);
        if (lambda > 1) {
            rx *= @sqrt(lambda);
            ry *= @sqrt(lambda);
        }
        const numerator = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
        const denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1;
        const sign: f64 = if (large != sweep) 1 else -1;
        const coefficient = sign * @sqrt(@max(0, numerator / denominator));
        const cx1 = coefficient * rx * y1 / ry;
        const cy1 = -coefficient * ry * x1 / rx;
        const middle = from.add(to).scale(0.5);
        const centre: Vec = .{ .x = cos_phi * cx1 - sin_phi * cy1 + middle.x, .y = sin_phi * cx1 + cos_phi * cy1 + middle.y };
        const theta1 = std.math.atan2((y1 - cy1) / ry, (x1 - cx1) / rx);
        var delta = std.math.atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - theta1;
        if (sweep and delta < 0) delta += 2 * std.math.pi;
        if (!sweep and delta > 0) delta -= 2 * std.math.pi;
        const quarter: f64 = std.math.pi / 2.0;
        const segments: usize = @intFromFloat(@ceil(@abs(delta) / quarter - 1e-9));
        const step_angle = delta / @as(f64, @floatFromInt(segments));
        const k = 4.0 / 3.0 * @tan(step_angle / 4);
        const Ellipse = struct {
            c: Vec,
            rx: f64,
            ry: f64,
            cos: f64,
            sin: f64,
            fn at(e: @This(), t: f64) Vec {
                return .{ .x = e.c.x + e.rx * e.cos * @cos(t) - e.ry * e.sin * @sin(t), .y = e.c.y + e.rx * e.sin * @cos(t) + e.ry * e.cos * @sin(t) };
            }
            fn tangent(e: @This(), t: f64) Vec {
                return .{ .x = -e.rx * e.cos * @sin(t) - e.ry * e.sin * @cos(t), .y = -e.rx * e.sin * @sin(t) + e.ry * e.cos * @cos(t) };
            }
        };
        const ellipse: Ellipse = .{ .c = centre, .rx = rx, .ry = ry, .cos = cos_phi, .sin = sin_phi };
        var t = theta1;
        for (0..segments) |index| {
            const next = t + step_angle;
            // The last segment ends exactly on the endpoint, not on its rounded recomputation.
            const end = if (index + 1 == segments) to else ellipse.at(next);
            b.cubicTo(ellipse.at(t).add(ellipse.tangent(t).scale(k)), ellipse.at(next).sub(ellipse.tangent(next).scale(k)), end);
            t = next;
        }
    }

    fn close(b: *Builder) void {
        if (!b.open) return;
        b.ends[b.contours] = @intCast(b.len - 1);
        b.contours += 1;
        b.open = false;
        b.control = null;
    }

    fn on(b: *Builder, point: Vec) void {
        b.push(point, .on);
    }

    fn push(b: *Builder, point: Vec, tag: Tag) void {
        b.points[b.len] = .{ @floatCast(point.x), @floatCast(point.y) };
        b.tags[b.len] = tag;
        b.len += 1;
    }

    fn skipSeparators(b: *Builder) void {
        while (b.at < b.d.len and (b.d[b.at] == ' ' or b.d[b.at] == ',')) b.at += 1;
    }

    fn pair(b: *Builder) Vec {
        const x = b.number();
        return .{ .x = x, .y = b.number() };
    }

    /// An arc flag: one digit, which may touch the next token ("011").
    fn flag(b: *Builder) bool {
        b.skipSeparators();
        const char = b.d[b.at];
        if (char != '0' and char != '1') @compileError("bad arc flag");
        b.at += 1;
        return char == '1';
    }

    /// A number: sign, digits, one dot ("-.75.25" is −0.75 then 0.25).
    fn number(b: *Builder) f64 {
        b.skipSeparators();
        const begin = b.at;
        if (b.d[b.at] == '-' or b.d[b.at] == '+') b.at += 1;
        var dot = false;
        while (b.at < b.d.len) : (b.at += 1) {
            const char = b.d[b.at];
            if (char == '.' and !dot) {
                dot = true;
            } else if (!std.ascii.isDigit(char)) break;
        }
        return std.fmt.parseFloat(f64, b.d[begin..b.at]) catch @compileError("bad number in an SVG path");
    }
};

const testing = std.testing;

test "every octicon parses into closed contours inside its 16 × 16 view box" {
    for (std.enums.values(Icon)) |icon| {
        const o = outline(icon);
        try testing.expect(o.points.len >= 3 and o.points.len <= points_max);
        try testing.expectEqual(o.points.len, o.tags.len);
        try testing.expectEqual(@as(usize, o.points.len - 1), o.contour_ends[o.contour_ends.len - 1]);
        var start: usize = 0;
        for (o.contour_ends) |end| {
            // Each contour starts and ends on the outline, and cubic control points come in pairs.
            try testing.expectEqual(Tag.on, o.tags[start]);
            try testing.expectEqual(Tag.on, o.tags[end]);
            var run: u8 = 0;
            for (o.tags[start .. end + 1]) |tag| {
                if (tag == .cubic) run += 1 else {
                    try testing.expect(run == 0 or run == 2);
                    run = 0;
                }
            }
            start = end + 1;
        }
        // Control points of the arcs may bulge a little past the box, never far.
        for (o.points) |p| try testing.expect(p[0] >= -0.5 and p[0] <= 16.5 and p[1] >= -0.5 and p[1] <= 16.5);
    }
    // The info icon: an outer circle, the inner circle drawn the other way (the ring), the stem, the dot.
    try testing.expectEqual(@as(usize, 4), outline(.info).contour_ends.len);
}

test "an arc's cubics stay on the circle" {
    // The info icon's outer circle: two half-circle arcs of radius 8 around (8, 8), so every
    // on-point is 8 from the centre (the control points sit further out).
    const o = outline(.info);
    for (o.points[0 .. o.contour_ends[0] + 1], o.tags[0 .. o.contour_ends[0] + 1]) |p, tag| {
        if (tag != .on) continue;
        const distance = @sqrt((p[0] - 8) * (p[0] - 8) + (p[1] - 8) * (p[1] - 8));
        try testing.expectApproxEqAbs(@as(f32, 8), distance, 1e-4);
    }
}
