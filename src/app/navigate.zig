//! `{` `}` (blocks) and `[[` `]]` (headings): where the viewport's top goes (DESIGN §9). Pure:
//! reads the shown layout's top-level blocks and the IR's kinds, returns a scroll in physical
//! 1/64 px from the page's top. The app calls it with the generation on screen, so it never
//! reads a layout a worker may be writing.
//!
//! A block is a top-level block (a list or a table is one stop, as Vim's `}` skips a paragraph);
//! a heading is a top-level heading. Count n moves n stops; past the last stop `}`/`]]` go to the
//! bottom and `{`/`[[` to the top, as Vim's paragraph motions stop at the buffer's ends.
const std = @import("std");
const layout = @import("layout");
const md = @import("md");

const assert = std.debug.assert;
const Laid = layout.document.Laid;

pub const Stops = enum { blocks, headings };

pub const Request = struct { stops: Stops, count: i32 };

/// The scroll that puts the |count|-th stop above (count < 0) or below (count > 0) the current
/// viewport top at the top. `padding_64` is the page's padding above the first block.
pub fn target(
    request: Request,
    laid: []const Laid,
    kinds: []const md.ir.BlockKind,
    padding_64: i32,
    scroll_64: i32,
    scroll_max_64: i32,
) i32 {
    assert(request.count != 0);
    assert(scroll_64 >= 0 and scroll_64 <= scroll_max_64);
    // A stop within a pixel of the top counts as "here", so `}` after `}` moves on.
    const slack_64 = 64;
    var remaining = @abs(request.count);
    // Above the first block (the page's padding), the first block is the one "here".
    var at_64 = @max(scroll_64, padding_64);
    if (request.count > 0) {
        for (laid) |block| {
            if (!isStop(request.stops, kinds[block.block])) continue;
            const top_64 = padding_64 + block.top_64;
            if (top_64 <= at_64 + slack_64) continue;
            at_64 = top_64;
            remaining -= 1;
            if (remaining == 0) return @min(at_64, scroll_max_64);
        }
        return scroll_max_64;
    }
    var index = laid.len;
    while (index > 0) {
        index -= 1;
        const block = laid[index];
        if (!isStop(request.stops, kinds[block.block])) continue;
        const top_64 = padding_64 + block.top_64;
        if (top_64 >= at_64 - slack_64) continue;
        at_64 = top_64;
        remaining -= 1;
        if (remaining == 0) return @max(@min(at_64, scroll_max_64), 0);
    }
    return 0;
}

fn isStop(stops: Stops, kind: md.ir.BlockKind) bool {
    return switch (stops) {
        .blocks => true,
        .headings => kind == .heading,
    };
}

const testing = std.testing;

fn laidAt(block: u32, top_64: i32) Laid {
    return .{ .block = block, .key = 0, .top_64 = top_64, .height_64 = 640, .from = .{}, .to = .{} };
}

test "blocks: next and previous tops, counts, the ends" {
    const kinds = [_]md.ir.BlockKind{ .heading, .paragraph, .paragraph, .heading, .paragraph };
    const laid = [_]Laid{ laidAt(0, 0), laidAt(1, 1000), laidAt(2, 2000), laidAt(3, 3000), laidAt(4, 4000) };
    const padding = 100;
    const blocks: Request = .{ .stops = .blocks, .count = 1 };
    try testing.expectEqual(@as(i32, 1100), target(blocks, &laid, &kinds, padding, 0, 99_999)); // The padding is the first block's.
    try testing.expectEqual(@as(i32, 0), target(.{ .stops = .blocks, .count = -1 }, &laid, &kinds, padding, 100, 99_999));
    try testing.expectEqual(@as(i32, 2100), target(blocks, &laid, &kinds, padding, 1100, 99_999)); // Already at one: the next.
    try testing.expectEqual(@as(i32, 3100), target(.{ .stops = .blocks, .count = 3 }, &laid, &kinds, padding, 0, 99_999));
    try testing.expectEqual(@as(i32, 99_999), target(.{ .stops = .blocks, .count = 9 }, &laid, &kinds, padding, 0, 99_999));
    try testing.expectEqual(@as(i32, 2500), target(blocks, &laid, &kinds, padding, 2100, 2500)); // Clamped to the bottom.
    try testing.expectEqual(@as(i32, 2100), target(.{ .stops = .blocks, .count = -1 }, &laid, &kinds, padding, 2500, 99_999));
    try testing.expectEqual(@as(i32, 1100), target(.{ .stops = .blocks, .count = -1 }, &laid, &kinds, padding, 2100, 99_999));
    try testing.expectEqual(@as(i32, 0), target(.{ .stops = .blocks, .count = -9 }, &laid, &kinds, padding, 2100, 99_999));
}

test "headings skip the other blocks" {
    const kinds = [_]md.ir.BlockKind{ .heading, .paragraph, .paragraph, .heading, .paragraph };
    const laid = [_]Laid{ laidAt(0, 0), laidAt(1, 1000), laidAt(2, 2000), laidAt(3, 3000), laidAt(4, 4000) };
    try testing.expectEqual(@as(i32, 3000), target(.{ .stops = .headings, .count = 1 }, &laid, &kinds, 0, 500, 99_999));
    try testing.expectEqual(@as(i32, 0), target(.{ .stops = .headings, .count = -1 }, &laid, &kinds, 0, 2500, 99_999));
    try testing.expectEqual(@as(i32, 99_999), target(.{ .stops = .headings, .count = 1 }, &laid, &kinds, 0, 3000, 99_999));
}
