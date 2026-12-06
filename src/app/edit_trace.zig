//! Per-version tracing (ADR-043): one `Stamp` travels with each version of a document from the
//! request that caused it (an OPEN, a BUFFER, a file event or `:e`) through the worker's job and
//! result to the frame that first shows it. Each stage writes its own field, so no thread reads
//! another's clock and nothing needs merging: the stamp is copied along (request → job → result →
//! the shown version), never shared.
//!
//! Always on: ≈ 10 clock reads per version (≈ 25 ns each, `core.trace.nowNs`) and a ≈ 110-byte
//! copy per hop. With `MDR_TRACE=1` the app also waits for the GPU to finish the frame that shows
//! a version (a fence) and prints one `trace:` line per presented version to stderr; the
//! edit-to-photon bench (`tools/bench_live.zig`) parses those lines with `parse`.
//!
//! Every time is CLOCK_MONOTONIC in ns (`std.Io.Clock.awake`), the same clock in every process,
//! so the bench compares them with its own send times. 0 = the stage didn't happen (yet).
const std = @import("std");
const assert = std.debug.assert;

pub const Origin = enum { open, buffer, file };

/// How the worker built the version's IR: a full parse, or a window of it spliced into the
/// shown version's (incremental reparse, ADR-044).
pub const Parse = enum { full, window };

pub const Stamp = struct {
    origin: Origin,
    /// nvim's changedtick for `.buffer`, else 0.
    tick: u32 = 0,
    /// Set by the worker with `parsed_ns`.
    parse_kind: Parse = .full,
    /// The IPC thread has the whole frame (OPEN, BUFFER), or the UI thread saw the file event or `:e`.
    received_ns: u64,
    /// A worker took the job (the gap from `received_ns` is the wait behind a job in flight).
    started_ns: u64 = 0,
    /// The text is copied out of the IPC slot or read from the file.
    taken_ns: u64 = 0,
    /// The IR is built.
    parsed_ns: u64 = 0,
    /// The UI thread popped the result.
    popped_ns: u64 = 0,
    /// Laid out reusing the shown layout (ADR-040), anchored and swapped in.
    swapped_ns: u64 = 0,
    /// Laid out at the window's size (only a version shown before any layout, such as the daemon's
    /// first OPEN, is laid out here instead of at the swap).
    laid_ns: u64 = 0,
    /// The draw list is built.
    built_ns: u64 = 0,
    /// The swapchain image is acquired: from `built_ns` to here is the vsync wait, left out of
    /// edit-to-photon (AGENTS.md budget).
    acquired_ns: u64 = 0,
    /// The command buffer is submitted.
    submitted_ns: u64 = 0,
    /// The GPU finished the frame (`MDR_TRACE=1` only: a fence wait; else 0).
    gpu_done_ns: u64 = 0,
    /// A duration, not a time: of `submitted_ns` → `gpu_done_ns`, the GPU's time on this
    /// process's work (the kernel's DRM client statistics, `platform.gpu`; 0 = unknown). The rest
    /// was spent queued behind other clients on a shared GPU (ADR-045).
    gpu_busy_ns: u64 = 0,

    /// The stages in order, as the line names them.
    pub const stages = [_][]const u8{ "started", "taken", "parsed", "popped", "swapped", "laid", "built", "acquired", "submitted", "gpu_done" };

    /// When the frame showing this version was done: the GPU's end if it was waited for, else the
    /// submit.
    pub fn doneNs(stamp: Stamp) u64 {
        return if (stamp.gpu_done_ns != 0) stamp.gpu_done_ns else stamp.submitted_ns;
    }

    /// The vsync wait inside the frame (excluded from edit-to-photon).
    pub fn vsyncWaitNs(stamp: Stamp) u64 {
        if (stamp.acquired_ns == 0 or stamp.built_ns == 0) return 0;
        return stamp.acquired_ns -| stamp.built_ns;
    }

    /// Received → done, without the vsync wait.
    pub fn photonNs(stamp: Stamp) u64 {
        assert(stamp.doneNs() >= stamp.received_ns);
        return stamp.doneNs() - stamp.received_ns - stamp.vsyncWaitNs();
    }

    /// The fence wait spent behind other clients' GPU work (0 if unknown or not waited for).
    pub fn gpuQueuedNs(stamp: Stamp) u64 {
        if (stamp.gpu_busy_ns == 0 or stamp.gpu_done_ns == 0) return 0;
        return (stamp.gpu_done_ns -| stamp.submitted_ns) -| stamp.gpu_busy_ns;
    }

    /// `trace: origin=buffer tick=12 received=… started=… … gpu_done=…` (absolute ns).
    pub fn format(stamp: Stamp, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("trace: origin={t} tick={d} parse={t} received={d}", .{ stamp.origin, stamp.tick, stamp.parse_kind, stamp.received_ns });
        inline for (stages) |name| try writer.print(" {s}={d}", .{ name, @field(stamp, name ++ "_ns") });
        try writer.print(" gpu_busy={d}", .{stamp.gpu_busy_ns});
    }

    /// Reads back a line `format` wrote; null for any other line (the bench reads the whole of
    /// mdr's stderr, log lines included).
    pub fn parse(line: []const u8) ?Stamp {
        const prefix = "trace: ";
        if (!std.mem.startsWith(u8, line, prefix)) return null;
        var stamp: Stamp = .{ .origin = .file, .received_ns = 0 };
        var seen: u32 = 0;
        var fields = std.mem.tokenizeScalar(u8, line[prefix.len..], ' ');
        while (fields.next()) |field| {
            const equals = std.mem.indexOfScalar(u8, field, '=') orelse return null;
            const key = field[0..equals];
            const value = field[equals + 1 ..];
            if (std.mem.eql(u8, key, "origin")) {
                stamp.origin = std.meta.stringToEnum(Origin, value) orelse return null;
            } else if (std.mem.eql(u8, key, "tick")) {
                stamp.tick = std.fmt.parseInt(u32, value, 10) catch return null;
            } else if (std.mem.eql(u8, key, "parse")) {
                stamp.parse_kind = std.meta.stringToEnum(Parse, value) orelse return null;
            } else if (std.mem.eql(u8, key, "received")) {
                stamp.received_ns = std.fmt.parseInt(u64, value, 10) catch return null;
            } else if (std.mem.eql(u8, key, "gpu_busy")) {
                stamp.gpu_busy_ns = std.fmt.parseInt(u64, value, 10) catch return null;
            } else {
                const ns = std.fmt.parseInt(u64, value, 10) catch return null;
                inline for (stages) |name| {
                    if (std.mem.eql(u8, key, name)) @field(stamp, name ++ "_ns") = ns;
                }
            }
            seen += 1;
        }
        // origin, tick, parse, received, every stage and gpu_busy: a cut line is no stamp.
        if (seen != 5 + stages.len) return null;
        return stamp;
    }
};

const testing = std.testing;

test "a stamp's line reads back as the same stamp, and other lines don't" {
    const stamp: Stamp = .{
        .origin = .buffer,  .tick = 42,       .received_ns = 1_000, .started_ns = 1_100,  .taken_ns = 1_200,
        .parsed_ns = 3_000, .popped_ns = 3_050, .swapped_ns = 3_400, .laid_ns = 3_401,    .built_ns = 3_500,
        .acquired_ns = 9_500, .submitted_ns = 9_800, .gpu_done_ns = 10_000, .gpu_busy_ns = 150,
    };
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try stamp.format(&writer);
    try testing.expectEqual(@as(?Stamp, stamp), Stamp.parse(writer.buffered()));
    try testing.expectEqual(@as(?Stamp, null), Stamp.parse("info(app): /x.md shown 3.00 ms after its OPEN"));
    try testing.expectEqual(@as(?Stamp, null), Stamp.parse(writer.buffered()[0 .. writer.buffered().len - 12]));
    // 10 000 − 1 000, minus the 6 000 ns spent waiting for the swapchain image.
    try testing.expectEqual(@as(u64, 3_000), stamp.photonNs());
    // 200 ns between submit and done, 150 of them on this process's work.
    try testing.expectEqual(@as(u64, 50), stamp.gpuQueuedNs());
}

test "without a GPU wait, done is the submit" {
    const stamp: Stamp = .{ .origin = .open, .received_ns = 10, .built_ns = 20, .acquired_ns = 20, .submitted_ns = 50 };
    try testing.expectEqual(@as(u64, 40), stamp.photonNs());
}

test "GPU time queued: unknown engine time counts nothing out, and busy time past the wait clamps" {
    const waited: Stamp = .{ .origin = .buffer, .received_ns = 0, .submitted_ns = 1_000, .gpu_done_ns = 9_000 };
    try testing.expectEqual(@as(u64, 0), waited.gpuQueuedNs()); // gpu_busy_ns = 0: the driver didn't say.
    var busy = waited;
    busy.gpu_busy_ns = 300;
    try testing.expectEqual(@as(u64, 7_700), busy.gpuQueuedNs());
    busy.gpu_busy_ns = 9_999; // The counter read after the fence can run past it: nothing queued.
    try testing.expectEqual(@as(u64, 0), busy.gpuQueuedNs());
    const not_waited: Stamp = .{ .origin = .buffer, .received_ns = 0, .submitted_ns = 1_000, .gpu_busy_ns = 300 };
    try testing.expectEqual(@as(u64, 0), not_waited.gpuQueuedNs());
}
