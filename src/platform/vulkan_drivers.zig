//! Narrows the Vulkan loader to the boot GPU's drivers (ADR-016, amended by ADR-018).
//!
//! NixOS's Mesa installs 13 Vulkan drivers, and the loader scans every one of them on each of
//! the ~10 loader calls SDL makes in `SDL_CreateGPUDevice`. Measured on an i5-1035G1 (Iris
//! Plus), ReleaseFast, 5 runs: 83–92 ms with all 13, 27–35 ms with Intel's two. The cold-start
//! budget is 100 ms. The loader has a filter for this: `VK_LOADER_DRIVERS_SELECT`, a comma-
//! separated list of globs on the driver manifest's file name (`intel_icd.x86_64.json`, …).
//!
//! Fault model: any failure to read sysfs means "unknown GPU", and nothing is narrowed. Any
//! variable in `env_user` (a driver or GPU choice the user made) wins. If no device can be created
//! with the narrowed set, the caller calls `widen()` and retries once with every driver.
//! Thread model: `setenv`/`unsetenv` race with `getenv` in other threads. `narrowToBootGpu` runs
//! before `SDL_Init`, when mdr has one thread. `widen` runs later, so it checks the thread count
//! in /proc/self/status and refuses (`error.ThreadsRunning`) unless it's still 1.
//! Children: `std.process` spawns with the environment copied at startup, so the narrowing
//! never reaches a child mdr starts that way (`xdg-open`, M4). Don't spawn through libc or SDL.
const std = @import("std");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const env_select = "VK_LOADER_DRIVERS_SELECT";
/// Any of these set means the user chose drivers or a GPU: leave the loader alone. The loader's
/// own driver lists and filters, then GPU pickers that need a driver other than the boot GPU's
/// (`DRI_PRIME=1` on Intel + AMD needs RADV, which `*intel*` would hide).
const env_user = [_][:0]const u8{
    "VK_DRIVER_FILES",           "VK_ICD_FILENAMES",      "VK_ADD_DRIVER_FILES",
    env_select,                  "VK_LOADER_DRIVERS_DISABLE", "DRI_PRIME",
    "MESA_VK_DEVICE_SELECT",     "__NV_PRIME_RENDER_OFFLOAD",
};

pub const Narrowing = union(enum) {
    /// The user set this variable from `env_user`.
    user_choice: [:0]const u8,
    /// No boot GPU found, or its vendor has no known driver name. All drivers stay visible.
    unknown,
    /// `VK_LOADER_DRIVERS_SELECT` was set to this glob list.
    narrowed: [:0]const u8,
    /// This glob list found no working device, so `widen` removed it: all drivers are visible.
    widened: [:0]const u8,
};

/// Sets `VK_LOADER_DRIVERS_SELECT` for the boot GPU's vendor, unless the user chose drivers.
pub fn narrowToBootGpu(io: std.Io) Narrowing {
    if (userVariable(std.c.getenv)) |name| return .{ .user_choice = name };
    var drm = std.Io.Dir.openDirAbsolute(io, "/sys/class/drm", .{ .iterate = true }) catch return .unknown;
    defer drm.close(io);
    const vendor = bootGpuVendor(io, drm) orelse return .unknown;
    const glob = driverGlob(vendor) orelse return .unknown;
    if (setenv(env_select, glob, 0) != 0) return .unknown;
    std.debug.assert(std.c.getenv(env_select) != null);
    return .{ .narrowed = glob };
}

/// The first variable of `env_user` that is set. `getenv` is `std.c.getenv`, or a fake in tests.
fn userVariable(comptime getenv: anytype) ?[:0]const u8 {
    for (env_user) |name| {
        if (getenv(name) != null) return name;
    }
    return null;
}

/// Undoes `narrowToBootGpu`, so the next device creation sees every driver. Only while mdr has a
/// single thread: SDL or a driver may have started threads by now, and they may call `getenv`.
pub fn widen(io: std.Io) error{ThreadsRunning}!void {
    var buffer: [4096]u8 = undefined;
    const status = std.Io.Dir.cwd().readFile(io, "/proc/self/status", &buffer) catch return error.ThreadsRunning;
    // A full buffer may have cut the file (a long `Groups:` line), maybe mid-number: don't trust it.
    if (status.len == buffer.len) return error.ThreadsRunning;
    const threads_count = threadsCount(status) orelse return error.ThreadsRunning;
    std.debug.assert(threads_count >= 1);
    if (threads_count != 1) return error.ThreadsRunning;
    _ = unsetenv(env_select);
    std.debug.assert(std.c.getenv(env_select) == null);
}

/// The `Threads:` field of /proc/<pid>/status, or null if it's missing or malformed.
fn threadsCount(status: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        const prefix = "Threads:";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        return std.fmt.parseInt(u32, std.mem.trim(u8, line[prefix.len..], " \t"), 10) catch null;
    }
    return null;
}

/// Driver manifest globs per PCI vendor. Intel: anv (Gen9+) and hasvk (Gen7–8). AMD: RADV and
/// AMDVLK. NVIDIA: the proprietary driver and NVK.
fn driverGlob(vendor: u16) ?[:0]const u8 {
    return switch (vendor) {
        0x8086 => "*intel*",
        0x1002 => "*radeon*,*amd*",
        0x10de => "*nvidia*,*nouveau*",
        else => null,
    };
}

/// PCI vendor of the GPU the firmware booted on (`device/boot_vga` = 1) among the `cardN`
/// entries of `drm` (/sys/class/drm). Without any boot_vga = 1, a single card with a vendor is
/// used. Several candidates and no boot GPU: null (don't guess).
fn bootGpuVendor(io: std.Io, drm: std.Io.Dir) ?u16 {
    var vendor_only: ?u16 = null;
    var candidates_count: u32 = 0;
    var iterator = drm.iterate();
    while (iterator.next(io) catch return null) |entry| {
        if (!isCardName(entry.name)) continue;
        var path_buffer: [64]u8 = undefined;
        const vendor_path = std.fmt.bufPrint(&path_buffer, "{s}/device/vendor", .{entry.name}) catch continue;
        const vendor = readHex(io, drm, vendor_path) orelse continue;
        candidates_count += 1;
        vendor_only = vendor;
        const boot_path = std.fmt.bufPrint(&path_buffer, "{s}/device/boot_vga", .{entry.name}) catch continue;
        if (readHex(io, drm, boot_path) == 1) return vendor;
    }
    return if (candidates_count == 1) vendor_only else null;
}

/// `card0`, `card1`, …, but not connectors (`card0-eDP-1`) or render nodes (`renderD128`).
fn isCardName(name: []const u8) bool {
    const prefix = "card";
    if (name.len <= prefix.len or !std.mem.startsWith(u8, name, prefix)) return false;
    for (name[prefix.len..]) |char| {
        if (!std.ascii.isDigit(char)) return false;
    }
    return true;
}

/// A small sysfs attribute such as "0x8086\n" or "1\n" (base prefix auto-detected).
fn readHex(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) ?u16 {
    var buffer: [16]u8 = undefined;
    const bytes = dir.readFile(io, sub_path, &buffer) catch return null;
    const text = std.mem.trim(u8, bytes, " \n");
    return std.fmt.parseInt(u16, text, 0) catch null;
}

const testing = std.testing;

fn writeFake(dir: std.Io.Dir, sub_path: []const u8, data: []const u8) !void {
    const io = testing.io;
    if (std.fs.path.dirname(sub_path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = sub_path, .data = data });
}

test "bootGpuVendor picks the boot_vga card and skips connectors and render nodes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFake(tmp.dir, "card1/device/vendor", "0x10de\n");
    try writeFake(tmp.dir, "card1/device/boot_vga", "0\n");
    try writeFake(tmp.dir, "card0/device/vendor", "0x8086\n");
    try writeFake(tmp.dir, "card0/device/boot_vga", "1\n");
    try writeFake(tmp.dir, "card0-eDP-1/status", "connected\n");
    try writeFake(tmp.dir, "renderD128/device/vendor", "0x1002\n");
    try writeFake(tmp.dir, "version", "drm 1.1.0\n");
    try testing.expectEqual(@as(?u16, 0x8086), bootGpuVendor(testing.io, tmp.dir));
}

test "bootGpuVendor: one card without boot_vga is used, two are not guessed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFake(tmp.dir, "card0/device/vendor", "0x1002\n");
    try testing.expectEqual(@as(?u16, 0x1002), bootGpuVendor(testing.io, tmp.dir));
    try writeFake(tmp.dir, "card1/device/vendor", "0x10de\n");
    try testing.expectEqual(@as(?u16, null), bootGpuVendor(testing.io, tmp.dir));
}

test isCardName {
    try testing.expect(isCardName("card0"));
    try testing.expect(isCardName("card12"));
    try testing.expect(!isCardName("card"));
    try testing.expect(!isCardName("card0-eDP-1"));
    try testing.expect(!isCardName("renderD128"));
}

test "any driver or GPU choice by the user wins over the narrowing" {
    const Fake = struct {
        fn none(_: [*:0]const u8) ?[*:0]const u8 {
            return null;
        }
        fn prime(name: [*:0]const u8) ?[*:0]const u8 {
            return if (std.mem.eql(u8, std.mem.span(name), "DRI_PRIME")) "1" else null;
        }
        fn disable(name: [*:0]const u8) ?[*:0]const u8 {
            return if (std.mem.eql(u8, std.mem.span(name), "VK_LOADER_DRIVERS_DISABLE")) "*intel*" else null;
        }
    };
    try testing.expectEqual(@as(?[:0]const u8, null), userVariable(Fake.none));
    try testing.expectEqualStrings("DRI_PRIME", userVariable(Fake.prime).?);
    try testing.expectEqualStrings("VK_LOADER_DRIVERS_DISABLE", userVariable(Fake.disable).?);
}

test threadsCount {
    try testing.expectEqual(@as(?u32, 1), threadsCount("Name:\tmdr\nState:\tR (running)\nThreads:\t1\nSigQ:\t0/1\n"));
    try testing.expectEqual(@as(?u32, 12), threadsCount("Threads: 12"));
    try testing.expectEqual(@as(?u32, null), threadsCount("Name:\tmdr\n"));
    try testing.expectEqual(@as(?u32, null), threadsCount("Threads:\tmany\n"));
    // The test runner itself: this process has at least one thread.
    var buffer: [4096]u8 = undefined;
    const status = try std.Io.Dir.cwd().readFile(testing.io, "/proc/self/status", &buffer);
    try testing.expect(threadsCount(status).? >= 1);
}

test driverGlob {
    try testing.expectEqualStrings("*intel*", driverGlob(0x8086).?);
    try testing.expectEqual(@as(?[:0]const u8, null), driverGlob(0x1af4)); // virtio: leave alone
}
