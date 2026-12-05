//! Vim: the pure key → command state machine and the command-line parser (DESIGN §9). No I/O,
//! no SDL: the control plane (`src/app/`) feeds it input and executes what it returns.
//! M2 has only the `:set bg=` parser; M4 adds modes, motions and the rest of the command line.
pub const command = @import("command.zig");

test {
    _ = command;
}
