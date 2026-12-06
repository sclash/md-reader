//! Itemizer (DESIGN §5): cuts one styled span of text into shaping *words* (the unit the
//! `ShapeCache` stores), then shapes each word through the cache.
//!
//! A word is a run of grapheme clusters with one face and one script. It ends after a space
//! (U+0020, kept with the word, as Chrome's word cache does), when the face or script changes, or
//! at `limits.shape_item_bytes_max`. Emoji clusters are words of their own. CJK text is not cut
//! per character (ADR-033): Chrome shapes a whole run, so GPOS kerning applies across kana
//! (`キス` is −0.6 px at 1.25×, 487 of 30 976 kana pairs in Noto Sans CJK kern); a line may still
//! break inside the word (`lines.zig`). Measured on a 20 KB Japanese README: per-character words
//! took 4 307 HarfBuzz calls (2.7 ms uncached), runs take 2 052 (2.1 ms), 811 distinct words cached
//! instead of 745.
//!
//! Face: an emoji-presentation cluster goes to the emoji face as a whole (VS16, ZWJ sequences with
//! a pictograph, flags, skin tones, tag sequences, or a base with Emoji_Presentation and no VS15).
//! Any other cluster takes the face of its first codepoint from the `FaceMemo`; combining marks
//! follow their base, so a base and its accents are never split across fonts. A cluster the CSS
//! stack lacks (a hole) takes a fallback face its script run already found, as Blink's shaper does
//! (`RunFaces`, ADR-035): `한국어 ✓` draws `✓` with Noto Sans CJK, `✓` alone with Noto Sans Math.
//! Script: Common and Inherited clusters (spaces, punctuation, marks) join the current word; a word
//! that started neutral takes the first real script that joins it.
//!
//! Cost (Latin, the 57 KB nixpkgs README, ReleaseFast, `zig build bench`): 7.8 ns per byte, 0.44 ms
//! for the README, of which the grapheme pass takes 0.2 ns (its ASCII fast path, M1 task 6: through
//! libunibreak alone it was 26 ns and the itemizer 33 ns/byte) and classification the rest.
//! Memory: the caller passes the scratch (`breaks`, one byte per text byte) and the output
//! (`out`, one `Word` per byte is always enough), from its layout arena. Nothing allocates here.
const std = @import("std");
const limits = @import("limits");
const fonts = @import("fonts");
const hb = @import("hb.zig");
const unibreak = @import("unibreak.zig");
const emoji_data = @import("emoji_data.zig");
const FaceMemo = @import("fallback.zig").FaceMemo;
const FaceTable = @import("faces.zig").FaceTable;
const shape_cache = @import("shape_cache.zig");
const ShapeCache = shape_cache.ShapeCache;

const assert = std.debug.assert;
const FontSet = fonts.FontSet;

pub const Word = struct {
    /// Byte range in the itemized text.
    start: u32,
    end: u32,
    face: fonts.FaceId,
    script: hb.Script,
};

/// The span's family and style, as the inline formatting resolved them.
pub const Format = struct {
    family: fonts.Family,
    style: fonts.Style,
};

/// Cuts `text` into words. `breaks.len` and `out.len` must be ≥ `text.len`.
pub fn itemize(memo: *FaceMemo, coverage: anytype, format: Format, text: []const u8, breaks: []u8, out: []Word) []Word {
    assert(breaks.len >= text.len and out.len >= text.len);
    if (text.len == 0) return out[0..0];
    unibreak.graphemeBreaks(text, breaks[0..text.len]);
    var words: Words = .{ .out = out };
    var run: RunFaces = .{};
    var cluster_start: usize = 0;
    for (breaks[0..text.len], 0..) |class, i| {
        if (class != unibreak.cluster_end) continue;
        const end = i + 1;
        var cluster = classify(memo, coverage, format, text[cluster_start..end]);
        if (cluster.alone) {
            run = .{}; // An emoji segment of its own: the next text starts a new run.
        } else {
            run.follow(cluster.script);
            if (!FontSet.inStack(format.family, cluster.face)) {
                const scan: Scan = .{ .memo = memo, .format = format, .text = text, .breaks = breaks[0..text.len] };
                cluster.face = run.holeFace(scan, coverage, cluster_start, cluster.face);
            }
        }
        if (end - cluster_start > limits.shape_item_bytes_max) {
            @branchHint(.cold);
            words.flush();
            words.splitLongCluster(text, cluster_start, end, cluster);
        } else {
            words.add(cluster_start, end, cluster);
        }
        cluster_start = end;
    }
    words.flush();
    assert(words.len > 0 and words.out[words.len - 1].end == text.len);
    return out[0..words.len];
}

/// Glyphs for one word, from the cache or shaped now and cached. Valid until the next call.
/// `scratch` holds HarfBuzz's output on a miss (`limits.shape_glyphs_max` is always enough).
pub fn shapeWord(
    cache: *ShapeCache,
    shaper: *hb.Shaper,
    faces: *FaceTable,
    text: []const u8,
    word: Word,
    scratch: []hb.Glyph,
) error{ShapeFailed}![]const hb.Glyph {
    assert(word.start < word.end and word.end <= text.len);
    assert(scratch.len >= limits.shape_glyphs_max);
    const key: shape_cache.Key = .{ .face = word.face, .text = text[word.start..word.end] };
    if (cache.get(key)) |glyphs| return glyphs;
    const glyphs = shaper.shape(faces.font(word.face), word.script, key.text, scratch) catch |err| switch (err) {
        // A word of ≤ 4096 bytes producing more than 8192 glyphs: no font does that.
        error.TooManyGlyphs => return error.ShapeFailed,
        error.ShapeFailed => return error.ShapeFailed,
    };
    return cache.put(key, glyphs);
}

const Cluster = struct {
    face: fonts.FaceId,
    script: hb.Script,
    /// A word of its own (emoji).
    alone: bool,
    /// U+0020: ends the word it joins.
    space: bool,
};

/// The word being built and the words emitted so far.
const Words = struct {
    out: []Word,
    len: usize = 0,
    open: ?Word = null,

    fn add(words: *Words, start: usize, end: usize, cluster: Cluster) void {
        if (words.open) |*word| {
            const script_fits = cluster.script.isNeutral() or word.script.isNeutral() or word.script == cluster.script;
            const joins = !cluster.alone and word.face == cluster.face and script_fits and
                end - word.start <= limits.shape_item_bytes_max;
            if (joins) {
                word.end = @intCast(end);
                if (word.script.isNeutral()) word.script = cluster.script;
                if (cluster.space) words.flush();
                return;
            }
            words.flush();
        }
        words.open = .{ .start = @intCast(start), .end = @intCast(end), .face = cluster.face, .script = cluster.script };
        if (cluster.alone or cluster.space) words.flush();
    }

    fn flush(words: *Words) void {
        const word = words.open orelse return;
        assert(word.end > word.start and word.end - word.start <= limits.shape_item_bytes_max);
        assert(words.len == 0 or words.out[words.len - 1].end == word.start);
        words.out[words.len] = word;
        words.len += 1;
        words.open = null;
    }

    /// A single cluster longer than a word may be (thousands of combining marks): cut it at
    /// codepoint boundaries. HarfBuzz draws the orphaned marks on dotted circles.
    fn splitLongCluster(words: *Words, text: []const u8, start: usize, end: usize, cluster: Cluster) void {
        var piece_start = start;
        while (piece_start < end) {
            var piece_end = @min(end, piece_start + limits.shape_item_bytes_max);
            while (piece_end < end and text[piece_end] & 0xC0 == 0x80) piece_end -= 1; // UTF-8 continuation
            words.open = .{ .start = @intCast(piece_start), .end = @intCast(piece_end), .face = cluster.face, .script = cluster.script };
            words.flush();
            piece_start = piece_end;
        }
    }
};

/// The text an itemize call works on, for looking ahead within a run.
const Scan = struct {
    memo: *FaceMemo,
    format: Format,
    text: []const u8,
    breaks: []const u8,
};

/// Blink's font fallback within one script run (`HarfBuzzShaper::ShapeSegment`,
/// `FontFallbackIterator`): the characters GitHub's CSS stack lacks are the run's holes; the system
/// fallback face found for one hint character draws every hole it covers, and only the holes it
/// lacks ask again. The hint is the first hole, unless a hole with a real script follows the
/// Common ones before it (`CollectFallbackHintChars` stops there, `ChooseHintIndex` prefers it).
/// Measured in Chromium 158 (`CSS.getPlatformFontsForNode`): `한국어 ✓`, `✓ 다` and `★ 다` draw
/// `✓`/`★` with Noto Sans CJK; `다a✓` and `a ✓ 다` (a Latin run) and `ไทย ✓` (Noto Sans Thai
/// lacks it) with Noto Sans Math. A run is a span's text between script changes (Common and
/// Inherited join), cut at emoji clusters, which Blink shapes as segments of their own.
const RunFaces = struct {
    /// Neutral until the run's first character with a real script.
    script: hb.Script = .common,
    /// The fallback faces found so far, in the order Blink tries them.
    faces: [faces_max]fonts.FaceId = undefined,
    faces_len: u8 = 0,
    /// Hint characters already asked: Blink asks fontconfig once per character and run.
    asked: [faces_max]u21 = undefined,
    asked_len: u8 = 0,

    const faces_max = 4;

    /// A cluster of `script` joins the run, or starts the next one.
    fn follow(run: *RunFaces, script: hb.Script) void {
        if (script.isNeutral()) return;
        if (run.script.isNeutral()) {
            run.script = script;
        } else if (run.script != script) {
            run.* = .{ .script = script };
        }
    }

    /// The face for the hole cluster at `start` (`own`: the face the memo gives it alone).
    fn holeFace(run: *RunFaces, scan: Scan, coverage: anytype, start: usize, own: fonts.FaceId) fonts.FaceId {
        assert(start < scan.text.len);
        const base = decode(scan.text, start).cp;
        for (run.faces[0..run.faces_len]) |face| {
            if (coverage.covers(face, base)) return face;
        }
        while (run.asked_len < faces_max and run.faces_len < faces_max) {
            const hint = run.nextHint(scan, coverage, start) orelse break;
            run.asked[run.asked_len] = hint;
            run.asked_len += 1;
            const face = scan.memo.faceFor(coverage, scan.format.family, scan.format.style, hint);
            if (FontSet.inStack(scan.format.family, face)) continue; // nothing covers the hint
            if (std.mem.indexOfScalar(fonts.FaceId, run.faces[0..run.faces_len], face) != null) continue;
            run.faces[run.faces_len] = face;
            run.faces_len += 1;
            if (coverage.covers(face, base)) return face;
        }
        return own;
    }

    /// The hint for the holes from `start` (the first one left) to the run's end, or null when
    /// Blink would have asked for it already.
    fn nextHint(run: *const RunFaces, scan: Scan, coverage: anytype, start: usize) ?u21 {
        var script = run.script;
        var first: ?u21 = null;
        var chosen: ?u21 = null;
        var cluster_start = start;
        for (scan.breaks[start..], start..) |class, i| {
            if (class != unibreak.cluster_end) continue;
            const cluster = scan.text[cluster_start .. i + 1];
            cluster_start = i + 1;
            if (cluster.len > 1 and isEmojiCluster(cluster)) break;
            const cp = decode(cluster, 0).cp;
            const cp_script = if (cp < 0x80) (if (std.ascii.isAlphabetic(@intCast(cp))) hb.Script.latin else .common) else hb.Script.of(cp);
            if (!cp_script.isNeutral()) {
                if (script.isNeutral()) script = cp_script else if (script != cp_script) break;
            }
            const face = scan.memo.faceFor(coverage, scan.format.family, scan.format.style, cp);
            if (FontSet.inStack(scan.format.family, face)) continue;
            if (run.covered(coverage, cp)) continue;
            if (first == null) first = cp else if (!cp_script.isNeutral()) chosen = cp;
            if (!cp_script.isNeutral()) break; // `CollectFallbackHintChars` stops at a real script
        }
        const hint = chosen orelse first orelse return null;
        if (std.mem.indexOfScalar(u21, run.asked[0..run.asked_len], hint) != null) return null;
        return hint;
    }

    fn covered(run: *const RunFaces, coverage: anytype, cp: u21) bool {
        for (run.faces[0..run.faces_len]) |face| {
            if (coverage.covers(face, cp)) return true;
        }
        return false;
    }
};

fn classify(memo: *FaceMemo, coverage: anytype, format: Format, cluster: []const u8) Cluster {
    assert(cluster.len > 0);
    if (cluster.len == 1 and cluster[0] < 0x80) {
        // ASCII fast path: no emoji, and the script is Latin or Common.
        const letter = std.ascii.isAlphabetic(cluster[0]);
        return .{
            .face = memo.faceFor(coverage, format.family, format.style, cluster[0]),
            .script = if (letter) .latin else .common,
            .alone = false,
            .space = cluster[0] == ' ',
        };
    }
    const base = decode(cluster, 0).cp;
    if (isEmojiCluster(cluster)) {
        return .{ .face = FontSet.emoji_id, .script = .common, .alone = true, .space = false };
    }
    const script = hb.Script.of(base);
    return .{
        .face = memo.faceFor(coverage, format.family, format.style, base),
        .script = script,
        .alone = false,
        .space = false,
    };
}

/// Whether a grapheme cluster has emoji presentation (UTS #51), and so goes to the emoji font.
fn isEmojiCluster(cluster: []const u8) bool {
    const first = decode(cluster, 0);
    var vs16 = false;
    var after_zwj = false;
    var i: usize = first.len;
    while (i < cluster.len) {
        const next = decode(cluster, i);
        i += next.len;
        switch (next.cp) {
            0xFE0E => return false, // VS15: text presentation requested.
            0xFE0F => vs16 = true,
            0x1F3FB...0x1F3FF, 0xE0020...0xE007F => return true, // Skin tone; tag sequence (🏴 flags).
            else => if (after_zwj and inRanges(&emoji_data.extended_pictographic, next.cp)) return true,
        }
        after_zwj = next.cp == 0x200D;
    }
    if (vs16) return true;
    if (first.cp >= 0x1F1E6 and first.cp <= 0x1F1FF) return true; // Regional indicators (flags).
    return inRanges(&emoji_data.emoji_presentation, first.cp);
}

fn inRanges(ranges: []const emoji_data.Range, cp: u21) bool {
    assert(ranges.len > 0);
    if (cp < ranges[0].first) return false;
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (cp > ranges[middle].last) {
            low = middle + 1;
        } else if (cp < ranges[middle].first) {
            high = middle;
        } else return true;
    }
    return false;
}

const Decoded = struct { cp: u21, len: u3 };

/// Lenient UTF-8 decode: an invalid sequence is U+FFFD, one byte long (as HarfBuzz treats it).
fn decode(text: []const u8, i: usize) Decoded {
    const invalid: Decoded = .{ .cp = std.unicode.replacement_character, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return invalid;
    if (i + len > text.len) return invalid;
    const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return invalid;
    return .{ .cp = cp, .len = len };
}

const testing = std.testing;

test "isEmojiCluster follows UTS #51 presentation" {
    try testing.expect(isEmojiCluster("\u{1F600}")); // 😀 Emoji_Presentation
    try testing.expect(isEmojiCluster("\u{231A}")); // ⌚ BMP, Emoji_Presentation
    try testing.expect(!isEmojiCluster("\u{231A}\u{FE0E}")); // ⌚︎ VS15
    try testing.expect(!isEmojiCluster("\u{00A9}")); // © text by default
    try testing.expect(isEmojiCluster("\u{00A9}\u{FE0F}")); // ©️ VS16
    try testing.expect(isEmojiCluster("1\u{FE0F}\u{20E3}")); // 1️⃣ keycap
    try testing.expect(isEmojiCluster("\u{1F1EF}\u{1F1F5}")); // 🇯🇵
    try testing.expect(isEmojiCluster("\u{1F44D}\u{1F3FD}")); // 👍🏽
    try testing.expect(isEmojiCluster("\u{2764}\u{200D}\u{1F525}")); // ❤‍🔥: text base, ZWJ + pictograph
    try testing.expect(!isEmojiCluster("e\u{0301}"));
    try testing.expect(!isEmojiCluster("\u{65E5}")); // 日
}

const Fixture = struct {
    set: FontSet,
    memo: FaceMemo,
    breaks: [256]u8 = undefined,
    words: [256]Word = undefined,

    fn init(f: *Fixture) !void {
        unibreak.init();
        try f.set.init();
        f.memo = try .init();
    }

    fn deinit(f: *Fixture) void {
        f.memo.deinit();
        f.set.deinit();
    }

    fn run(f: *Fixture, format: Format, text: []const u8) []Word {
        return itemize(&f.memo, &f.set, format, text, &f.breaks, &f.words);
    }

    fn expectWords(f: *Fixture, text: []const u8, words: []const Word, expected: []const []const u8) !void {
        _ = f;
        errdefer for (words) |word| std.debug.print("[{s}] ", .{text[word.start..word.end]});
        try testing.expectEqual(expected.len, words.len);
        for (words, expected) |word, string| try testing.expectEqualStrings(string, text[word.start..word.end]);
    }
};

const body: Format = .{ .family = .body, .style = .regular };

test "itemize: words end after spaces; emoji stand alone; CJK runs of one script and face are words" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const latin = "Hello world, again";
    try f.expectWords(latin, f.run(body, latin), &.{ "Hello ", "world, ", "again" });

    const mixed = "Hi \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}! 日本語です caf\u{00E9} cafe\u{0301}";
    const words = f.run(body, mixed);
    try f.expectWords(mixed, words, &.{
        "Hi ", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "! ", "日本語", "です", " ", "caf\u{00E9} ", "cafe\u{0301}",
    });
    try testing.expectEqual(FontSet.emoji_id, words[1].face);
    try testing.expectEqual(FontSet.primaryId(.body, .regular), words[0].face);
    try testing.expect(std.mem.indexOf(u8, f.set.face(words[3].face).path, "CJK") != null);
    try testing.expectEqual(hb.Script.han, words[3].script);
    try testing.expectEqual(hb.Script.hiragana, words[4].script);
    try testing.expectEqual(hb.Script.latin, words[7].script);
}

test "itemize: the family and style pick the primary; a neutral word takes the next script" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const text = "(abc)";
    const words = f.run(.{ .family = .mono, .style = .bold }, text);
    try f.expectWords(text, words, &.{"(abc)"});
    try testing.expectEqual(FontSet.primaryId(.mono, .bold), words[0].face);
    try testing.expectEqual(hb.Script.latin, words[0].script);
}

test "itemize: a script run reuses its fallback faces, as Chromium 158 measured (CSS.getPlatformFontsForNode)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const mono: Format = .{ .family = .mono, .style = .regular };
    const Case = struct { format: Format, text: []const u8, char: []const u8, face: []const u8 };
    const cases = [_]Case{
        .{ .format = mono, .text = "한국어 ✓", .char = "✓", .face = "NotoSansCJK" },
        .{ .format = mono, .text = "다 ✓", .char = "✓", .face = "NotoSansCJK" },
        .{ .format = mono, .text = "다a✓", .char = "✓", .face = "NotoSansMath" },
        .{ .format = mono, .text = "✓ 다", .char = "✓", .face = "NotoSansCJK" },
        .{ .format = mono, .text = "✓다", .char = "✓", .face = "NotoSansCJK" },
        .{ .format = mono, .text = "✓", .char = "✓", .face = "NotoSansMath" },
        .{ .format = body, .text = "한국어 ✓", .char = "✓", .face = "NotoSansCJK" },
        .{ .format = body, .text = "다a✓", .char = "✓", .face = "NotoSansMath" },
        .{ .format = body, .text = "✓ 다", .char = "✓", .face = "NotoSansCJK" },
        .{ .format = body, .text = "日本 ✓", .char = "✓", .face = "NotoSansCJK" },
        .{ .format = body, .text = "ไทย ✓", .char = "✓", .face = "NotoSansMath" },
        .{ .format = body, .text = "ไทย ✓", .char = "ไ", .face = "NotoSansThai" },
        .{ .format = body, .text = "a ✓ 다", .char = "✓", .face = "NotoSansMath" },
        .{ .format = body, .text = "a ✓ 다", .char = "다", .face = "NotoSansCJK" },
        .{ .format = body, .text = "다. ✓", .char = "✓", .face = "NotoSansCJK" },
        .{ .format = body, .text = "★ 다", .char = "★", .face = "NotoSansCJK" },
        .{ .format = body, .text = "✓ ★ 다", .char = "★", .face = "NotoSansCJK" },
        // Noto Sans Thai lacks both: the face found for ✓ draws ★ too.
        .{ .format = body, .text = "ไทย ✓ ★", .char = "★", .face = "NotoSansMath" },
        // An emoji is a segment of its own: the text after it starts a new run.
        .{ .format = body, .text = "다 😄 ✓", .char = "✓", .face = "NotoSansMath" },
    };
    for (cases) |case| {
        const at = std.mem.indexOf(u8, case.text, case.char).?;
        const words = f.run(case.format, case.text);
        const word = for (words) |w| {
            if (w.start <= at and at < w.end) break w;
        } else unreachable;
        const path = f.set.face(word.face).path;
        errdefer std.debug.print("{s} in \"{s}\": {s}\n", .{ case.char, case.text, path });
        try testing.expect(std.mem.indexOf(u8, path, case.face) != null);
    }
}

test "itemize: a word longer than the shaping limit is cut" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var breaks: [2 * limits.shape_item_bytes_max + 10]u8 = undefined;
    var out: [breaks.len]Word = undefined;
    const text: [breaks.len]u8 = @splat('x');

    const words = itemize(&f.memo, &f.set, body, &text, &breaks, &out);
    try testing.expectEqual(@as(usize, 3), words.len);
    try testing.expectEqual(@as(u32, limits.shape_item_bytes_max), words[0].end);
    try testing.expectEqual(@as(u32, text.len), words[2].end);
}

test "shapeWord: a mixed paragraph shapes once, then hits the cache" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var faces: FaceTable = undefined;
    try faces.init(&f.set);
    defer faces.deinit();
    var shaper: hb.Shaper = try .init();
    defer shaper.deinit();
    var cache: ShapeCache = try .init(.{});
    defer cache.deinit();
    const scratch = try testing.allocator.alloc(hb.Glyph, limits.shape_glyphs_max);
    defer testing.allocator.free(scratch);

    const text = "Hello \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} 日本 Hello ";
    const words = f.run(body, text);
    var glyph_count: usize = 0;
    for (words) |word| {
        const glyphs = try shapeWord(&cache, &shaper, &faces, text, word, scratch);
        try testing.expect(glyphs.len > 0);
        for (glyphs) |glyph| try testing.expect(glyph.id != 0); // No tofu: every face covers its word.
        glyph_count += glyphs.len;
    }
    // Words: "Hello ", family, " ", 日本, " ", "Hello ". The second " " and "Hello " are hits.
    // The family emoji is one glyph.
    try testing.expectEqual(@as(usize, 6), words.len);
    try testing.expectEqual(@as(u64, 2), cache.stats.hits);
    try testing.expectEqual(@as(usize, 6 + 1 + 1 + 2 + 1 + 6), glyph_count);
    for (words) |word| _ = try shapeWord(&cache, &shaper, &faces, text, word, scratch);
    try testing.expectEqual(@as(u64, 2 + words.len), cache.stats.hits);
}
