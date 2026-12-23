//! Vim: the pure key → command state machine, the command-line parser, key mappings and the
//! config file parser (DESIGN §9). No I/O, no SDL, no allocator: the control plane (`src/app/`)
//! feeds it keys and executes what it returns.
const std = @import("std");
pub const machine = @import("machine.zig");
pub const cmdline = @import("cmdline.zig");
pub const keymap = @import("keymap.zig");
pub const config = @import("config.zig");
pub const toml = @import("toml.zig");
pub const hint_labels = @import("hint_labels.zig");
const style = @import("style");

test {
    _ = machine;
    _ = cmdline;
    _ = keymap;
    _ = config;
    _ = toml;
    _ = hint_labels;
}

test "config file text drives the machine: `set` options and a mapped key" {
    var parsed: config.Config = .{};
    const diagnostics = config.parse(
        \\set bg=dark
        \\map x 3j
        \\map <Space>t <Nop>
    , &parsed);
    try std.testing.expectEqual(@as(u32, 0), diagnostics.total);
    try std.testing.expectEqual(style.theme.Mode.dark, parsed.theme_mode.?);

    var vim: machine.Machine = .{ .keymap = &parsed.keymap };
    var keys_buffer: [8]machine.Key = undefined;
    var commands: [4]machine.Command = undefined;
    var count: usize = 0;
    for (try keymap.parseKeys("x", &keys_buffer)) |key| {
        var command = vim.feed(key);
        while (true) {
            if (command) |c| {
                commands[count] = c;
                count += 1;
            }
            if (!vim.pumping()) break;
            command = vim.pump();
        }
    }
    const expected: []const machine.Command = &.{.{ .scroll_lines = 3 }};
    const actual: []const machine.Command = commands[0..count];
    try std.testing.expectEqualDeep(expected, actual);
}
