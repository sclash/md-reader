//! `zig build bench`: Mermaid's flowchart parser + dagre layout + scene on a 50-node graph
//! (M8's exit criterion: ≤ 5 ms). Dev-only, ReleaseFast, no allocations after `Workspace.init`.
const std = @import("std");
const core = @import("core");
const limits = @import("limits");
const diagram = @import("diagram");

pub const Outcome = enum { ok, over_budget };

const budget_ms = 5.0;
const runs = 101;

pub fn run(io: std.Io, allocator: std.mem.Allocator, out: *std.Io.Writer) !Outcome {
    var source_buf: [8192]u8 = undefined;
    var len: usize = 0;
    len += (try std.fmt.bufPrint(source_buf[len..], "flowchart TD\n", .{})).len;
    for (0..50) |i| {
        if (i == 49) break;
        len += (try std.fmt.bufPrint(source_buf[len..], "N{d}[Step {d}] --> N{d}\n", .{ i, i, i + 1 })).len;
    }
    const source = source_buf[0..len];
    var workspace = try diagram.Workspace.init(allocator);
    var times: [runs]f64 = undefined;
    for (0..runs) |i| {
        const start = core.trace.nowNs(io);
        _ = try once(source, &workspace);
        times[i] = @as(f64, @floatFromInt(core.trace.nowNs(io) - start));
    }
    std.mem.sort(f64, &times, {}, std.sort.asc(f64));
    const median_ms = times[runs / 2] / 1_000_000.0;
    const ok = median_ms <= budget_ms;
    try out.print("{s:<36} {d:>12} {d:>10.3}  {s} ({d} ms)\n", .{
        "mermaid 50-node flowchart", runs, median_ms * 1_000_000.0, if (ok) "ok" else "OVER", budget_ms,
    });
    try out.flush();
    return if (ok) .ok else .over_budget;
}

fn once(source: []const u8, workspace: *diagram.Workspace) !u64 {
    const graph = try diagram.parser.parse(source, workspace.parser);
    const labels = workspace.scene.node_labels[0..graph.nodes.len];
    for (labels) |*label| label.* = .{ .width = 120, .height = 24, .lines = 1 };
    const edge_labels = workspace.scene.edge_labels[0..graph.edges.len];
    @memset(edge_labels, .{});
    const scene = try diagram.scene.build(graph, labels, edge_labels, .{}, &workspace.scene, &workspace.layered);
    return @intFromFloat(scene.width + scene.height);
}
