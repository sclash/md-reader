//! Syntax highlighting (DESIGN §11, M6). Data plane: the vendored tree-sitter runtime with a
//! bounded per-thread allocator (`allocator.zig`, the only importer of `c_ts`), fence-language
//! aliases (`aliases.zig`) and grammar discovery with the ABI check (`grammar.zig`).
//!
//! M6 task 1 ships the runtime, allocator, discovery and ABI check. The `highlights.scm` →
//! prettylights pass and the worker job come next; nothing here runs on a code block yet, so a
//! document with no code blocks never opens a grammar.
const std = @import("std");

pub const allocator = @import("allocator.zig");
pub const aliases = @import("aliases.zig");
pub const grammar = @import("grammar.zig");

/// Installs tree-sitter's allocator callbacks. Call once at startup, before any worker.
pub const install = allocator.install;

test {
    _ = allocator;
    _ = aliases;
    _ = grammar;
}
