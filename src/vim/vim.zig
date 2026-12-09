//! Vim: the pure key → command state machine and the command-line parser (DESIGN §9). No I/O,
//! no SDL, no allocator: the control plane (`src/app/`) feeds it keys and executes what it returns.
pub const machine = @import("machine.zig");
pub const cmdline = @import("cmdline.zig");
pub const hint_labels = @import("hint_labels.zig");

test {
    _ = machine;
    _ = cmdline;
    _ = hint_labels;
}
