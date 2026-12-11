//! Syntax highlighting (DESIGN §11, M6). Data plane: the vendored tree-sitter runtime with a
//! bounded per-thread allocator (`allocator.zig`, the only importer of `c_ts`), fence-language
//! aliases (`aliases.zig`), grammar discovery with the ABI check (`grammar.zig`), the
//! `highlights.scm` → capture → prettylights pass (`pass.zig`) and the capture mapping
//! (`captures.zig`).
//!
//! M6 task 2 renders colours: `Highlighter.fill` runs after a document is parsed (on the parse
//! worker) and writes spans into the IR; layout paints them. Task 3 adds per-worker state and the
//! (lang, content hash) cache.
const std = @import("std");

pub const allocator = @import("allocator.zig");
pub const aliases = @import("aliases.zig");
pub const cache = @import("cache.zig");
pub const captures = @import("captures.zig");
pub const grammar = @import("grammar.zig");
pub const pass = @import("pass.zig");
pub const Highlighter = pass.Highlighter;
pub const Cache = cache.Cache;

/// Installs tree-sitter's allocator callbacks. Call once at startup, before any worker.
pub const install = allocator.install;

test {
    _ = allocator;
    _ = aliases;
    _ = cache;
    _ = captures;
    _ = grammar;
    _ = pass;
}
