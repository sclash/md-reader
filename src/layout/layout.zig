//! Layout (DESIGN §6). M1 holds only the plain-text stand-in; M2 adds `layoutBlock()` over the IR.
pub const plain = @import("plain.zig");

test {
    _ = plain;
}
