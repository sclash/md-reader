//! `zig build bench`: Mermaid's parse + layout + scene on 50-node graphs (M8's exit criterion:
//! ≤ 5 ms each). Dev-only, ReleaseFast, no allocations after `Workspace.init`.
const std = @import("std");
const core = @import("core");
const diagram = @import("diagram");

pub const Outcome = enum { ok, over_budget };

const budget_ms = 5.0;
const runs = 101;

const Kind = enum { flowchart, class, state, er, gantt };

pub fn run(io: std.Io, allocator: std.mem.Allocator, out: *std.Io.Writer) !Outcome {
    var workspace = try diagram.Workspace.init(allocator);
    defer workspace.deinit(allocator);
    var source_buf: [16384]u8 = undefined;

    var outcome: Outcome = .ok;
    const cases = [_]struct { kind: Kind, name: []const u8 }{
        .{ .kind = .flowchart, .name = "mermaid 50-node flowchart" },
        .{ .kind = .class, .name = "mermaid 50-class" },
        .{ .kind = .state, .name = "mermaid 50-state" },
        .{ .kind = .er, .name = "mermaid 50-entity ER" },
        .{ .kind = .gantt, .name = "mermaid 50-task gantt" },
    };
    for (cases) |case| {
        const source = switch (case.kind) {
            .flowchart => try buildFlowchart(&source_buf),
            .class => try buildClass(&source_buf),
            .state => try buildState(&source_buf),
            .er => try buildEr(&source_buf),
            .gantt => try buildGantt(&source_buf),
        };
        var times: [runs]f64 = undefined;
        for (0..runs) |index| {
            const start = core.trace.nowNs(io);
            try once(case.kind, source, &workspace);
            times[index] = @as(f64, @floatFromInt(core.trace.nowNs(io) - start));
        }
        std.mem.sort(f64, &times, {}, std.sort.asc(f64));
        const median_ms = times[runs / 2] / 1_000_000.0;
        const ok = median_ms <= budget_ms;
        if (!ok) outcome = .over_budget;
        try out.print("{s:<36} {d:>12} {d:>10.3}  {s} ({d} ms)\n", .{
            case.name, runs, median_ms * 1_000_000.0, if (ok) "ok" else "OVER", budget_ms,
        });
    }
    try out.flush();
    return outcome;
}

fn buildFlowchart(buf: []u8) ![]const u8 {
    var len: usize = 0;
    len += (try std.fmt.bufPrint(buf[len..], "flowchart TD\n", .{})).len;
    for (0..50) |i| {
        if (i == 49) break;
        len += (try std.fmt.bufPrint(buf[len..], "N{d}[Step {d}] --> N{d}\n", .{ i, i, i + 1 })).len;
    }
    return buf[0..len];
}

fn buildClass(buf: []u8) ![]const u8 {
    var len: usize = 0;
    len += (try std.fmt.bufPrint(buf[len..], "classDiagram\n", .{})).len;
    for (0..50) |i| len += (try std.fmt.bufPrint(buf[len..], "class C{d} {{\n+int v\n}}\n", .{i})).len;
    for (0..49) |i| len += (try std.fmt.bufPrint(buf[len..], "C{d} <|-- C{d}\n", .{ i, i + 1 })).len;
    return buf[0..len];
}

fn buildState(buf: []u8) ![]const u8 {
    var len: usize = 0;
    len += (try std.fmt.bufPrint(buf[len..], "stateDiagram-v2\n", .{})).len;
    for (0..50) |i| len += (try std.fmt.bufPrint(buf[len..], "state S{d}\n", .{i})).len;
    for (0..49) |i| len += (try std.fmt.bufPrint(buf[len..], "S{d} --> S{d}\n", .{ i, i + 1 })).len;
    return buf[0..len];
}

fn buildEr(buf: []u8) ![]const u8 {
    var len: usize = 0;
    len += (try std.fmt.bufPrint(buf[len..], "erDiagram\n", .{})).len;
    for (0..50) |i| len += (try std.fmt.bufPrint(buf[len..], "E{d} {{\nint id\n}}\n", .{i})).len;
    for (0..49) |i| len += (try std.fmt.bufPrint(buf[len..], "E{d} ||--|| E{d} : r\n", .{ i, i + 1 })).len;
    return buf[0..len];
}

fn buildGantt(buf: []u8) ![]const u8 {
    var len: usize = 0;
    len += (try std.fmt.bufPrint(buf[len..], "gantt\n  dateFormat YYYY-MM-DD\n  title 50 tasks\n  excludes weekends\n  section S\n", .{})).len;
    for (0..50) |i| {
        if (i == 0) {
            len += (try std.fmt.bufPrint(buf[len..], "  Task {d} :done, id{d}, 2024-01-01, 2d\n", .{ i, i })).len;
        } else {
            len += (try std.fmt.bufPrint(buf[len..], "  Task {d} : id{d}, after id{d}, {d}d\n", .{ i, i, i - 1, i % 5 + 1 })).len;
        }
    }
    return buf[0..len];
}

fn once(kind: Kind, source: []const u8, workspace: *diagram.Workspace) !void {
    switch (kind) {
        .flowchart => {
            const graph = try diagram.parser.parse(source, workspace.parser);
            const labels = workspace.scene.node_labels[0..graph.nodes.len];
            for (labels) |*label| label.* = .{ .width = 120, .height = 24, .lines = 1 };
            const edge_labels = workspace.scene.edge_labels[0..graph.edges.len];
            @memset(edge_labels, .{});
            _ = try diagram.scene.build(graph, labels, edge_labels, &.{}, .{}, &workspace.scene, &workspace.layered);
        },
        .class => {
            const model = try diagram.class.parse(source, workspace.class);
            const boxes = workspace.class.label_boxes[0..model.labels.len];
            for (boxes) |*box| box.* = .{ .width = 120, .height = 24, .lines = 1 };
            _ = try diagram.class.layout(model, boxes, &workspace.class, &workspace.primitive, &workspace.scene, &workspace.layered);
        },
        .state => {
            const model = try diagram.state.parse(source, workspace.state);
            const boxes = workspace.state.label_boxes[0..model.labels.len];
            for (boxes) |*box| box.* = .{ .width = 120, .height = 24, .lines = 1 };
            _ = try diagram.state.layout(model, boxes, &workspace.state, &workspace.primitive, &workspace.scene, &workspace.layered);
        },
        .er => {
            const model = try diagram.er.parse(source, workspace.er);
            const boxes = workspace.er.label_boxes[0..model.labels.len];
            for (boxes) |*box| box.* = .{ .width = 120, .height = 24, .lines = 1 };
            _ = try diagram.er.layout(model, boxes, &workspace.er, &workspace.primitive, &workspace.scene, &workspace.layered);
        },
        .gantt => {
            const model = try diagram.gantt.parse(source, &workspace.gantt);
            const boxes = workspace.gantt.label_boxes[0..model.labels.len];
            for (boxes) |*box| box.* = .{ .width = 62, .height = 16.5, .lines = 1 };
            try diagram.gantt.prepareTicks(model, 900, &workspace.gantt);
            for (workspace.gantt.tick_boxes[0..workspace.gantt.tick_count]) |*box| box.* = .{ .width = 60, .height = 15, .lines = 1 };
            _ = try diagram.gantt.build(model, 900, boxes, &workspace.gantt, &workspace.primitive);
        },
    }
}
