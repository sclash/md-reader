//! Text dump of a laid-out document in the format of `tools/chrome_boxes.js`, so our layout and
//! Chromium's (GitHub's HTML under the pinned CSS) diff line by line (DESIGN §16). Every value is
//! physical px at 1/64 precision, from the window's top-left:
//!   <tag> y= x= w= h=          a block's border box, indented by depth
//!     line y= h= x= w=         a line of its text: the union of its runs' content areas (each
//!                              span's font, rounded ascent + descent), from its first visible
//!                              glyph to the end of its last (padding excluded)
//!     code y= h= x= w=         an inline element's fragment on a line (sup, a, del, code,
//!                              g-emoji, input, img), as `getClientRects` gives it, in order
//! Tags are the HTML elements GitHub renders the blocks as (stand-ins keep their eventual tags).
//! A tight list item's paragraph has no element (cmark writes its text straight into the `li`), so
//! its lines and fragments print as the item's. List markers are pseudo-elements: not dumped.
const std = @import("std");
const md = @import("md");
const text = @import("text");
const document_zig = @import("document.zig");
const Page = @import("page.zig").Page;

const assert = std.debug.assert;
const ir = md.ir;
const lines = text.lines;
const Document = document_zig.Document;

pub fn write(document: *const Document, doc: *const ir.Doc, page: Page, out: *std.Io.Writer) !void {
    for (document.laid[0..document.laid_count]) |laid| {
        const origin_x_64 = page.content_x_64;
        const origin_y_64 = page.padding_64 + laid.top_64;
        for (document.boxes[laid.from.boxes..laid.to.boxes]) |box| {
            const block = doc.blocks.get(box.block);
            const anonymous = document_zig.tightParagraph(doc, box.block);
            const indent = 2 * @as(usize, box.depth) + @as(usize, if (anonymous) 0 else 2);
            if (!anonymous) {
                try out.splatByteAll(' ', 2 * @as(usize, box.depth));
                try out.print("{s} y={f} x={f} w={f} h={f}\n", .{
                    if (box.alert_title) "p" else tag(doc, block), px(origin_y_64 + box.y_64), px(origin_x_64 + box.x_64), px(box.width_64), px(box.height_64),
                });
            }
            if (box.text == ir.none) continue;
            const t = document.texts[box.text];
            const paragraph = document.paragraph(box.text);
            for (paragraph.lines) |line| {
                // Chromium reports text rects only where there is text: a blank line in a `pre`
                // (or a line of atomic inlines alone) has none.
                if (line.width_64 == 0) continue;
                try out.splatByteAll(' ', indent);
                try out.print("line y={f} h={f} x={f} w={f}\n", .{
                    px(origin_y_64 + t.y_64 + line.area_top_64), px(line.area_bottom_64 - line.area_top_64), px(origin_x_64 + t.x_64 + line.x_64), px(line.width_64),
                });
            }
            for (document.fragments[t.fragment_start..t.fragment_end]) |fragment| {
                try out.splatByteAll(' ', indent);
                try out.print("{s} y={f} h={f} x={f} w={f}\n", .{
                    fragmentTag(fragment.kind), px(origin_y_64 + fragment.y_64), px(fragment.height_64), px(origin_x_64 + fragment.x_64), px(fragment.width_64),
                });
            }
        }
    }
}

/// The HTML element GitHub renders an inline fragment as.
fn fragmentTag(kind: @import("fragments.zig").Kind) []const u8 {
    return switch (kind) {
        .sup => "sup",
        .sub => "sub",
        .link => "a",
        .strike => "del",
        .code => "code",
        .kbd => "kbd",
        .g_emoji => "g-emoji",
        .checkbox => "input",
        .svg => "svg",
        .image => "img",
    };
}

fn tag(doc: *const ir.Doc, block: ir.Block) []const u8 {
    return switch (block.kind) {
        .heading => switch (doc.headings.items(.level)[block.attr]) {
            1 => "h1",
            2 => "h2",
            3 => "h3",
            4 => "h4",
            5 => "h5",
            else => "h6",
        },
        .paragraph => "p",
        .quote => "blockquote",
        .hr => "hr",
        .list => if (doc.lists.items(.ordered)[block.attr]) "ol" else "ul",
        .item, .footnote_def => "li",
        .code => "pre",
        .table => "table",
        .front_matter => "div",
        .row => if (block.parent != ir.none and doc.blocks.items(.kind)[block.parent] == .front_matter) "div" else "tr",
        // A header row (`thead`, or a GFM table's first row).
        .cell => if (block.parent != ir.none and doc.blocks.items(.kind)[block.parent] == .row and
            doc.blocks.items(.parent)[block.parent] != ir.none and
            doc.blocks.items(.kind)[doc.blocks.items(.parent)[block.parent]] == .front_matter)
            "span"
        else if (doc.blocks.items(.attr)[block.parent] != ir.none) "th" else "td",
        .alert, .html, .math, .diagram, .image_block => "div",
        .html_div => "div",
        .footnotes => "section",
        .details => "details",
        .summary => "summary",
        .document => "article",
    };
}

/// A 1/64 px value printed as JavaScript prints the same double: shortest round trip.
const Px = struct {
    value_64: i32,

    pub fn format(p: Px, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const value: f64 = @as(f64, @floatFromInt(p.value_64)) / 64;
        try out.print("{d}", .{value});
    }
};

fn px(value_64: i32) Px {
    return .{ .value_64 = value_64 };
}

test px {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f} {f} {f} {f}", .{ px(45 * 64), px(7142), px(3600), px(-64) });
    try std.testing.expectEqualStrings("45 111.59375 56.25 -1", w.buffered());
}
