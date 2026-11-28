//! `zig build size`: prints the size of the ReleaseSmall + stripped binary and fails the step
//! when it is over the AGENTS.md budget. Dev-only, never shipped.
const std = @import("std");

/// AGENTS.md "Performance budgets": binary (ReleaseSmall, stripped, excl. system libs) ≤ 3 MB.
/// Decimal megabytes, so the check is the stricter reading of "3 MB".
const binary_bytes_max: u64 = 3_000_000;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: size <binary>\n", .{});
        std.process.exit(2);
    }
    const stat = try std.Io.Dir.cwd().statFile(io, args[1], .{});
    std.debug.assert(stat.kind == .file);

    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.Writer.init(.stdout(), io, &buffer);
    const out = &stdout.interface;
    const used_percent = stat.size * 100 / binary_bytes_max;
    try out.print("mdr ReleaseSmall stripped: {d} bytes ({d:.2} MiB), {d}% of the {d} byte budget\n", .{
        stat.size, @as(f64, @floatFromInt(stat.size)) / (1024.0 * 1024.0), used_percent, binary_bytes_max,
    });
    try out.flush();
    if (stat.size > binary_bytes_max) {
        std.debug.print("size: OVER BUDGET by {d} bytes\n", .{stat.size - binary_bytes_max});
        std.process.exit(1);
    }
}
