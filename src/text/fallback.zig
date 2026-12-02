//! Codepoint → font face memo (DESIGN §5). Answers "which face draws `cp` in this family and
//! style?" with one load, after resolving each codepoint once against fontconfig's coverage.
//!
//! Structure (user's choice, 2026-11-30, measured): a flat table with one `u32` entry per Unicode
//! codepoint, 0x110000 × 4 B = 4.25 MiB of *reserved* address space in its own `BoundedArena`.
//! The kernel commits a zero-filled page on first touch, and an all-zero entry means "not resolved
//! yet", so nothing is initialised up front: a Latin document commits one 4 KiB page, a heavy CJK
//! document ~20 pages. The capacity is Unicode itself, so the memo can't fill up or thrash.
//! Measured (ReleaseFast, i5-1035G1, 1 M codepoints per pass): 0.5 ns per lookup for Latin text,
//! 0.8–1.0 ns for CJK with 20 k distinct characters (80 KB of entries spill out of L1), 0 misses.
//! A two-level table with a 64-page pool (CJK alone spans 82 pages) and a 4096-slot hash cache
//! cost 1.4–6.3 ns per lookup plus 8–178 ms of chain walks per pass on CJK text.
//! A miss costs 8 coverage checks plus a walk down the chain to the first covering face:
//! 8 ns × depth, measured 8 ns for `A` (depth 0), 413 ns for `あ` (53), 1.5 µs when nothing covers.
//!
//! Policy pinned by the tests: coverage is exact per style (Noto Sans Italic is another file);
//! a primary that lacks the codepoint falls back down the chain in fontconfig's order, which may
//! land on another primary (Noto Sans regular is the chain's first face); a codepoint no face covers
//! uses the primary, whose `.notdef` draws the tofu box, as Chrome does.
//! Emoji presentation (VS16, ZWJ sequences, flags) is not decided here: the itemizer sends whole
//! clusters to the emoji face (task 2).
//!
//! Threads: one writer (the UI thread, which runs layout, DESIGN §2). If layout moves to workers,
//! switch to monotonic atomic loads/stores: every thread computes the same entry, so races are
//! harmless once each access is a single 32-bit operation.
const std = @import("std");
const core = @import("core");
const fonts = @import("fonts");

const assert = std.debug.assert;
const FaceId = fonts.FaceId;
const FontSet = fonts.FontSet;

pub const FaceMemo = struct {
    arena: core.BoundedArena,
    entries: *[codepoints_len]Entry,

    pub const codepoints_len = 0x110000;
    pub const size_bytes = codepoints_len * @sizeOf(Entry);

    pub const Entry = packed struct(u32) {
        /// Bit `i` set: primary face `i` (`FontSet.primaryId`, ids 0–8, then the emoji face 9)
        /// covers the codepoint.
        primaries: u10,
        resolved: bool,
        _padding: u5 = 0,
        /// First face of the fallback chain that covers the codepoint, or `none`.
        fallback: FaceId,

        pub const unresolved: Entry = @bitCast(@as(u32, 0));
    };
    pub const none: FaceId = std.math.maxInt(FaceId);

    comptime {
        assert(@sizeOf(Entry) == 4);
        // `none` must never be a real id, and the 9 style primaries and the emoji face must fit the mask.
        assert(@import("limits").font_faces_max < none);
        assert(FontSet.emoji_id + 1 == @bitSizeOf(@FieldType(Entry, "primaries")));
    }

    /// Reserves the table at startup. No physical memory until codepoints are looked up.
    pub fn init() core.BoundedArena.InitError!FaceMemo {
        var arena: core.BoundedArena = try .init(size_bytes);
        errdefer arena.deinit();
        // Can't fail: the arena is exactly this size and empty.
        const bytes = arena.alloc(size_bytes, .fromByteUnits(@alignOf(Entry))) catch unreachable;
        assert(bytes.len == size_bytes);
        return .{ .arena = arena, .entries = @ptrCast(@alignCast(bytes.ptr)) };
    }

    pub fn deinit(memo: *FaceMemo) void {
        memo.arena.deinit();
        memo.* = undefined;
    }

    /// The face that draws `cp` in `family`/`style`. `coverage` is a `*const FontSet`, or a fake
    /// with the same `covers` and `fallbackChain` in tests.
    pub fn faceFor(memo: *FaceMemo, coverage: anytype, family: fonts.Family, style: fonts.Style, cp: u21) FaceId {
        assert(cp < codepoints_len);
        const primary = FontSet.primaryId(family, style);
        var entry = memo.entries[cp];
        if (!entry.resolved) {
            @branchHint(.unlikely);
            entry = resolve(coverage, cp);
            memo.entries[cp] = entry;
        }
        assert(entry.resolved);
        if (entry.primaries & (@as(u10, 1) << @intCast(primary)) != 0) return primary;
        // GitHub's body stack ends with "Apple Color Emoji", "Segoe UI Emoji" (fontconfig's stock
        // alias: Noto Color Emoji), which Blink tries before the system's fallback: a footnote's
        // `↩` is drawn from it (measured: 15 px at 12 px). The monospace stack has none.
        if (family == .body and entry.primaries & (@as(u10, 1) << FontSet.emoji_id) != 0) return FontSet.emoji_id;
        if (entry.fallback != none) return entry.fallback;
        return primary; // Nothing covers cp: the primary's .notdef is the tofu box.
    }

    /// One codepoint against fontconfig: the 9 style primaries and the emoji face, then the chain until
    /// a hit.
    fn resolve(coverage: anytype, cp: u21) Entry {
        var entry: Entry = .{ .primaries = 0, .resolved = true, .fallback = none };
        for (0..FontSet.emoji_id + 1) |id| {
            if (coverage.covers(@intCast(id), cp)) entry.primaries |= @as(u10, 1) << @intCast(id);
        }
        for (coverage.fallbackChain()) |id| {
            if (coverage.covers(id, cp)) {
                entry.fallback = id;
                break;
            }
        }
        assert(entry.resolved);
        return entry;
    }
};

const testing = std.testing;

/// Coverage for the policy tests: body regular has ASCII + é, body bold only ASCII, the other
/// primaries ASCII. Face 12 is a CJK font, face 13 a symbol font that also has あ.
const FakeCoverage = struct {
    chain: []const FaceId = &.{ 0, 12, 13 },
    calls: u32 = 0,

    fn covers(fake: *FakeCoverage, id: FaceId, cp: u21) bool {
        fake.calls += 1;
        return switch (id) {
            0 => cp < 0x80 or cp == 0xE9,
            1...8 => cp < 0x80,
            9 => cp == 0x21A9, // the emoji face: ↩ (text presentation)
            12 => cp == 0x3042,
            13 => cp == 0x3042 or cp == 0x2200,
            else => false,
        };
    }

    fn fallbackChain(fake: *const FakeCoverage) []const FaceId {
        return fake.chain;
    }
};

test "FaceMemo picks the exact style primary, then the chain, then tofu" {
    var memo: FaceMemo = try .init();
    defer memo.deinit();
    var fake: FakeCoverage = .{};

    try testing.expectEqual(@as(FaceId, 0), memo.faceFor(&fake, .body, .regular, 'A'));
    try testing.expectEqual(@as(FaceId, 1), memo.faceFor(&fake, .body, .bold, 'A'));
    try testing.expectEqual(@as(FaceId, 8), memo.faceFor(&fake, .mono, .bold_italic, 'A'));
    try testing.expectEqual(@as(FaceId, 4), memo.faceFor(&fake, .body, .medium, 'A'));
    try testing.expectEqual(@as(FaceId, 5), memo.faceFor(&fake, .mono, .medium, 'A')); // mono regular
    // ↩: body text tries the emoji face (the end of GitHub's body stack) before the chain;
    // monospace goes to the chain, where nothing covers it here: its primary's tofu.
    try testing.expectEqual(FontSet.emoji_id, memo.faceFor(&fake, .body, .italic, 0x21A9));
    try testing.expectEqual(@as(FaceId, 5), memo.faceFor(&fake, .mono, .regular, 0x21A9));
    // é: bold lacks it, so the chain's first face (body regular) draws it, upright.
    try testing.expectEqual(@as(FaceId, 0), memo.faceFor(&fake, .body, .regular, 0xE9));
    try testing.expectEqual(@as(FaceId, 0), memo.faceFor(&fake, .body, .bold, 0xE9));
    try testing.expectEqual(@as(FaceId, 0), memo.faceFor(&fake, .mono, .regular, 0xE9));
    // あ: chain order decides between two covering faces.
    try testing.expectEqual(@as(FaceId, 12), memo.faceFor(&fake, .body, .italic, 0x3042));
    try testing.expectEqual(@as(FaceId, 13), memo.faceFor(&fake, .mono, .regular, 0x2200));
    // Nothing covers U+10FFFD: each family's own primary, so the tofu matches the text style.
    try testing.expectEqual(@as(FaceId, 2), memo.faceFor(&fake, .body, .italic, 0x10FFFD));
    try testing.expectEqual(@as(FaceId, 5), memo.faceFor(&fake, .mono, .regular, 0x10FFFD));
}

test "FaceMemo resolves each codepoint once and leaves the rest untouched" {
    var memo: FaceMemo = try .init();
    defer memo.deinit();
    var fake: FakeCoverage = .{};

    _ = memo.faceFor(&fake, .body, .regular, 0x3042);
    const calls_first = fake.calls;
    // 9 primaries and the emoji face + chain faces 0 and 12 (the walk stops at the first hit).
    try testing.expectEqual(@as(u32, 10 + 2), calls_first);
    for ([_]fonts.Family{ .body, .mono }) |family| {
        for (fonts.styles) |style| {
            _ = memo.faceFor(&fake, family, style, 0x3042);
        }
    }
    try testing.expectEqual(calls_first, fake.calls);
    try testing.expectEqual(FaceMemo.Entry.unresolved, memo.entries[0x3043]);
    try testing.expect(memo.entries[0x3042].resolved);
}

test "FaceMemo with the real FontSet" {
    var set: FontSet = undefined;
    try set.init();
    defer set.deinit();
    var memo: FaceMemo = try .init();
    defer memo.deinit();

    try testing.expectEqual(FontSet.primaryId(.body, .regular), memo.faceFor(&set, .body, .regular, 'A'));
    try testing.expectEqual(FontSet.primaryId(.mono, .bold), memo.faceFor(&set, .mono, .bold, '{'));
    const cjk = memo.faceFor(&set, .body, .regular, 0x3042);
    try testing.expect(std.mem.indexOf(u8, set.face(cjk).path, "CJK") != null);
    // Only the emoji font has 😀; reaching it through the chain is the fallback path. The itemizer
    // sends emoji-presentation clusters straight to the emoji face instead (task 2).
    try testing.expectEqual(FontSet.emoji_id, memo.faceFor(&set, .body, .regular, 0x1F600));
}
