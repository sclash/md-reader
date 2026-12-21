//! Diagram pan/zoom mode (DESIGN §9/§13, M8, ADR-087): one diagram a view focuses from hint mode
//! (`hint kind .diagram`), its zoom and pan offsets inside the diagram's own viewport, and how
//! the state follows the layout.
//!
//! - `hjkl` pan within the scaled content; `+`/`=` and `-` step Chrome's zoom levels (shared with
//!   page zoom, `zoom.zig`) anchored at the viewport's centre; `0` resets; Esc leaves and keeps
//!   the transform, as h-scroll keeps its offset.
//! - One entry per view (the focused diagram, or the one left transformed): focusing another
//!   diagram replaces the old transform. Offsets are clamped so the viewport stays inside the
//!   scaled content (`[0, content × zoom − viewport]`).
//! - A layout change (a resize, page zoom or a live edit) is reconciled by `sync`: the diagram
//!   is found again by its top-level block's memo key (nearest ordinal), offsets scale with the
//!   layout scale ratio and clamp; a diagram that went away ends pan mode with a note.
//!
//! Cost: every key is O(1) arithmetic; `sync` scans ≤ `limits.diagrams_per_doc_max` diagrams.
const std = @import("std");
const limits = @import("limits");
const layout = @import("layout");
const zoom_mod = @import("zoom.zig");

const assert = std.debug.assert;
const Document = layout.Document;

/// One `h`/`l`/`j`/`k` step: Chrome's arrow-key step (≈ 5 monospace characters at 1×), as h-scroll.
pub const step_css_px = 40;

pub const Pan = struct {
    /// An entry exists (focused or left transformed).
    active: bool = false,
    /// Pan mode is moving this diagram.
    focused: bool = false,
    /// The top-level block's memo key when the diagram was focused: how `sync` finds it again.
    key: u64 = 0,
    /// The index into `Document.diagrams` (the entry's ordinal, and what drawing uses).
    diagram: u32 = 0,
    zoom: f32 = 1,
    /// How far the scaled content is moved left/up inside the viewport, in physical 1/64 px.
    offset_x_64: i32 = 0,
    offset_y_64: i32 = 0,
    /// The diagram's viewport and content bounds in the shown layout, physical 1/64 px.
    width_64: i32 = 0,
    height_64: i32 = 0,
    content_width_64: i32 = 0,
    content_height_64: i32 = 0,
    /// The layout the fields above describe (`DocumentView.layout_serial`, its scale).
    layout_serial: u32 = 0,
    laid_scale: f32 = 0,
    /// `sync` dropped the focused diagram: the app leaves pan mode and says so.
    focus_lost: bool = false,

    /// Whether the diagram on screen has a transform to draw (an identity entry is invisible).
    pub fn transformed(pan: *const Pan) bool {
        return pan.active and (pan.zoom != 1 or pan.offset_x_64 != 0 or pan.offset_y_64 != 0);
    }

    /// Enters pan mode on `diagram_index` of `document`. The same diagram keeps its transform;
    /// another starts at 1×, top-left.
    pub fn focus(pan: *Pan, document: *const Document, diagram_index: u32, layout_serial: u32, laid_scale: f32) void {
        assert(diagram_index < document.counts.diagrams);
        assert(layout_serial != 0 and laid_scale > 0);
        const diagram = document.diagrams[diagram_index];
        const same = pan.active and pan.key == diagram.top_key and pan.diagram == diagram_index;
        if (!same) {
            pan.zoom = 1;
            pan.offset_x_64 = 0;
            pan.offset_y_64 = 0;
        }
        pan.active = true;
        pan.focused = true;
        pan.key = diagram.top_key;
        pan.diagram = diagram_index;
        pan.layout_serial = layout_serial;
        pan.laid_scale = laid_scale;
        pan.focus_lost = false;
        pan.setGeometry(diagram);
        pan.clamp();
        pan.checkInvariants();
    }

    /// Leaves pan mode (Esc): a transform that isn't the identity stays on screen, as an h-scroll
    /// offset does; a diagram left at 1× and the top-left is dropped.
    pub fn leave(pan: *Pan) void {
        pan.focused = false;
        if (!pan.transformed()) {
            pan.active = false;
            pan.zoom = 1;
            pan.offset_x_64 = 0;
            pan.offset_y_64 = 0;
        }
        pan.checkInvariants();
    }

    /// `0`: back to 1× and the top-left; the mode stays. Returns whether anything changed.
    pub fn reset(pan: *Pan) bool {
        if (!pan.focused or !pan.active) return false;
        const changed = pan.zoom != 1 or pan.offset_x_64 != 0 or pan.offset_y_64 != 0;
        pan.zoom = 1;
        pan.offset_x_64 = 0;
        pan.offset_y_64 = 0;
        pan.checkInvariants();
        return changed;
    }

    /// `h`/`l`/`j`/`k`: move by `(dx, dy)` steps of `step_64`, clamped to the scaled content.
    /// Returns whether the offsets moved.
    pub fn panBy(pan: *Pan, dx: i32, dy: i32, step_64: i32) bool {
        if (!pan.focused or !pan.active) return false;
        assert(step_64 >= 0);
        const before_x = pan.offset_x_64;
        const before_y = pan.offset_y_64;
        const target_x = @as(i64, before_x) + @as(i64, dx) * @as(i64, step_64);
        const target_y = @as(i64, before_y) + @as(i64, dy) * @as(i64, step_64);
        pan.offset_x_64 = clampI32(target_x, 0, pan.maxX());
        pan.offset_y_64 = clampI32(target_y, 0, pan.maxY());
        pan.checkInvariants();
        return pan.offset_x_64 != before_x or pan.offset_y_64 != before_y;
    }

    /// `+`/`=` (in) and `-` (out): the next Chrome zoom level, keeping the content point at the
    /// viewport's centre fixed. Returns whether the zoom changed.
    pub fn zoomBy(pan: *Pan, direction: zoom_mod.Direction) bool {
        if (!pan.focused or !pan.active) return false;
        const next = zoom_mod.step(pan.zoom, direction);
        if (next == pan.zoom) return false;
        const width: f64 = @floatFromInt(pan.width_64);
        const height: f64 = @floatFromInt(pan.height_64);
        const old_zoom: f64 = pan.zoom;
        const centre_x = (@as(f64, @floatFromInt(pan.offset_x_64)) + width / 2) / old_zoom;
        const centre_y = (@as(f64, @floatFromInt(pan.offset_y_64)) + height / 2) / old_zoom;
        pan.zoom = next;
        const new_zoom: f64 = next;
        pan.offset_x_64 = clampI32F(@round(centre_x * new_zoom - width / 2), 0, pan.maxX());
        pan.offset_y_64 = clampI32F(@round(centre_y * new_zoom - height / 2), 0, pan.maxY());
        pan.checkInvariants();
        return true;
    }

    /// The layout shown is `layout_serial` at `laid_scale`. Offsets are scaled to it and the
    /// diagram is found again by its top-level block key; if it is gone, drops the entry and
    /// flags `focus_lost` for a focused one. Returns whether the state may have changed.
    pub fn sync(pan: *Pan, document: *const Document, layout_serial: u32, laid_scale: f32) bool {
        assert(layout_serial != 0 and laid_scale > 0);
        if (!pan.active) return false;
        if (pan.layout_serial == layout_serial) return false;
        const ratio: f64 = if (pan.laid_scale > 0) @as(f64, laid_scale) / @as(f64, pan.laid_scale) else 1;
        var found: ?u32 = null;
        var best_distance: u32 = std.math.maxInt(u32);
        for (0..document.counts.diagrams) |index| {
            const diagram = document.diagrams[index];
            if (diagram.top_key != pan.key) continue;
            const distance = @max(@as(u32, @intCast(index)), pan.diagram) - @min(@as(u32, @intCast(index)), pan.diagram);
            if (found == null or distance < best_distance) {
                found = @intCast(index);
                best_distance = distance;
            }
        }
        const index = found orelse {
            const was_focused = pan.focused;
            pan.* = .{};
            pan.focus_lost = was_focused;
            return true;
        };
        const diagram = document.diagrams[index];
        const scaled_x = clampI32F(@round(@as(f64, @floatFromInt(pan.offset_x_64)) * ratio), 0, std.math.maxInt(i32));
        const scaled_y = clampI32F(@round(@as(f64, @floatFromInt(pan.offset_y_64)) * ratio), 0, std.math.maxInt(i32));
        pan.diagram = index;
        pan.setGeometry(diagram);
        pan.offset_x_64 = scaled_x;
        pan.offset_y_64 = scaled_y;
        pan.layout_serial = layout_serial;
        pan.laid_scale = laid_scale;
        pan.focus_lost = false;
        pan.clamp();
        pan.checkInvariants();
        return true;
    }

    fn setGeometry(pan: *Pan, diagram: layout.document.Diagram) void {
        pan.width_64 = diagram.width_64;
        pan.height_64 = diagram.height_64;
        pan.content_width_64 = diagram.content_width_64;
        pan.content_height_64 = diagram.content_height_64;
    }

    fn maxX(pan: *const Pan) i32 {
        return @max(scaleLength64(pan.content_width_64, pan.zoom) -| pan.width_64, 0);
    }

    fn maxY(pan: *const Pan) i32 {
        return @max(scaleLength64(pan.content_height_64, pan.zoom) -| pan.height_64, 0);
    }

    fn clamp(pan: *Pan) void {
        pan.offset_x_64 = std.math.clamp(pan.offset_x_64, 0, pan.maxX());
        pan.offset_y_64 = std.math.clamp(pan.offset_y_64, 0, pan.maxY());
    }

    fn checkInvariants(pan: *const Pan) void {
        assert(!pan.active or (pan.zoom >= limits.zoom_min and pan.zoom <= limits.zoom_max));
        assert(!pan.focused or pan.active);
        assert(pan.offset_x_64 >= 0 and pan.offset_x_64 <= pan.maxX());
        assert(pan.offset_y_64 >= 0 and pan.offset_y_64 <= pan.maxY());
    }
};

/// A physical 1/64 px length scaled by `zoom`, rounded as the renderer rounds it (`block_draw`).
fn scaleLength64(value_64: i32, zoom: f32) i32 {
    assert(zoom >= limits.zoom_min and zoom <= limits.zoom_max);
    return clampI32F(@round(@as(f64, @floatFromInt(value_64)) * @as(f64, zoom)), 0, std.math.maxInt(i32));
}

fn clampI32(value: i64, low: i32, high: i32) i32 {
    assert(low <= high);
    return @intCast(std.math.clamp(value, @as(i64, low), @as(i64, high)));
}

fn clampI32F(value: f64, low: i32, high: i32) i32 {
    assert(low <= high and std.math.isFinite(value));
    return @intFromFloat(std.math.clamp(value, @as(f64, @floatFromInt(low)), @as(f64, @floatFromInt(high))));
}

const testing = std.testing;
const document_view = @import("document_view.zig");

fn fakePan(width_px: i32, height_px: i32, content_px: i32) Pan {
    return .{
        .active = true,
        .focused = true,
        .width_64 = width_px * 64,
        .height_64 = height_px * 64,
        .content_width_64 = content_px * 64,
        .content_height_64 = height_px * 64,
    };
}

test "pan and zoom: steps clamp to the scaled content, zoom keeps the viewport centre, 0 resets" {
    var pan = fakePan(100, 50, 200);
    // At 1× the content is 200 px wide in a 100 px viewport: 100 px of travel.
    try testing.expect(!pan.panBy(-1, 0, 40 * 64)); // Already at the start.
    try testing.expect(pan.panBy(1, 0, 40 * 64));
    try testing.expectEqual(@as(i32, 40 * 64), pan.offset_x_64);
    try testing.expect(pan.panBy(1, 1, 40 * 64));
    try testing.expectEqual(@as(i32, 80 * 64), pan.offset_x_64);
    try testing.expectEqual(@as(i32, 0), pan.offset_y_64); // No vertical travel at 1×.
    try testing.expect(pan.panBy(1, 0, 40 * 64));
    try testing.expectEqual(@as(i32, 100 * 64), pan.offset_x_64); // Clamped to the end.

    // Zoom to 1.1× anchored at the viewport's centre: content centre was (100 + 50)/1 = 150 px.
    try testing.expect(pan.zoomBy(.in));
    try testing.expectEqual(@as(f32, 1.1), pan.zoom);
    try testing.expectEqual(@as(i32, 115 * 64), pan.offset_x_64); // 150×1.1 − 50 = 115.
    try testing.expectEqual(@as(i32, 160), pan.offset_y_64); // 25×1.1 − 25 = 2.5 px = 160/64.
    try testing.expect(pan.zoomBy(.in));
    try testing.expectEqual(@as(f32, 1.25), pan.zoom);
    try testing.expect(pan.zoomBy(.out));
    try testing.expectEqual(@as(f32, 1.1), pan.zoom);

    // `0` resets to the top-left at 1×; leaving an identity pan drops it, a transform stays.
    try testing.expect(pan.reset());
    try testing.expectEqual(@as(f32, 1), pan.zoom);
    try testing.expectEqual(@as(i32, 0), pan.offset_x_64);
    try testing.expect(!pan.transformed());
    pan.leave();
    try testing.expect(!pan.active and !pan.focused);
}

test "pan: a narrow diagram has no travel at 1×, and zooming in gives it some" {
    var pan = fakePan(900, 300, 300); // column 900 px, scene 300 px
    try testing.expect(!pan.panBy(1, 1, 40 * 64));
    try testing.expect(pan.zoomBy(.in)); // 1.1×: 330 px in 900
    try testing.expect(!pan.panBy(1, 0, 40 * 64));
    pan.zoom = 3;
    pan.offset_x_64 = 0;
    pan.offset_y_64 = 0;
    pan.clamp();
    try testing.expectEqual(@as(i32, 0), pan.maxX()); // 900 = 900: still no horizontal travel
    try testing.expect(pan.panBy(0, 1, 40 * 64)); // Vertical: 900 px tall in 300
    try testing.expectEqual(@as(i32, 40 * 64), pan.offset_y_64);
}

test "pan.sync: follows its diagram across an edit above, rescales, and drops when it is gone" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    const mermaid =
        \\```mermaid
        \\flowchart LR
        \\A[Alpha] --> B[Beta] --> C[Gamma] --> D[Delta] --> E[Epsilon] --> F[Zeta] --> G[Eta] --> H[Theta] --> I[Iota] --> J[Kappa] --> K[Lambda] --> L[Mu]
        \\```
        \\
    ;
    var before_buffer: [4096]u8 = undefined;
    const before = try std.fmt.bufPrint(&before_buffer, "Intro.\n\n{s}", .{mermaid});
    var after_buffer: [4096]u8 = undefined;
    const after = try std.fmt.bufPrint(&after_buffer, "New intro.\n\n{s}", .{mermaid});
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(testing.io, before);
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    const shown = view.shownConst();
    try testing.expectEqual(@as(u32, 1), shown.document.counts.diagrams);
    const diagram = shown.document.diagrams[0];
    try testing.expect(diagram.content_width_64 > diagram.width_64);

    var pan: Pan = .{};
    pan.focus(&shown.document, 0, view.layout_serial, view.laid_scale);
    try testing.expect(pan.active and pan.focused and !pan.transformed());
    try testing.expect(pan.panBy(1, 0, step_css_px * 64));
    try testing.expect(pan.offset_x_64 > 0);
    try testing.expect(pan.zoomBy(.in));
    try testing.expectEqual(@as(f32, 1.1), pan.zoom);
    const offset_64 = pan.offset_x_64;

    // A paragraph inserted above: the same diagram (same top-level key) keeps its transform.
    const core = @import("core");
    var arena: core.BoundedArena = try .init(limits.parse_arena_bytes);
    defer arena.deinit();
    try view.back().loadBytes(testing.io, after, &arena);
    _ = try view.showNext(&system, 0);
    const edited = view.shownConst();
    try testing.expect(pan.sync(&edited.document, view.layout_serial, view.laid_scale));
    try testing.expect(pan.active and pan.focused);
    try testing.expectEqual(@as(u32, 0), pan.diagram);
    try testing.expectEqual(@as(f32, 1.1), pan.zoom);
    try testing.expectEqual(offset_64, pan.offset_x_64);

    // Another scale: the offsets follow the layout scale and stay clamped.
    _ = try view.ensureLayout(&system, 1125, 1.25);
    const rescaled = view.shownConst();
    try testing.expect(pan.sync(&rescaled.document, view.layout_serial, view.laid_scale));
    try testing.expect(pan.active);
    try testing.expectEqual(view.laid_scale, pan.laid_scale);
    try testing.expect(pan.offset_x_64 <= pan.maxX());

    // The diagram removed: pan mode ends and says so.
    var gone_buffer: [64]u8 = undefined;
    const gone = try std.fmt.bufPrint(&gone_buffer, "Nothing here.\n", .{});
    try view.back().loadBytes(testing.io, gone, &arena);
    _ = try view.showNext(&system, 0);
    const removed = view.shownConst();
    try testing.expect(pan.sync(&removed.document, view.layout_serial, view.laid_scale));
    try testing.expect(!pan.active and !pan.focused and pan.focus_lost);
}

/// The widest filled-rectangle quad of a frame (a diagram node box or an edge segment).
fn widestRect(items: []const @import("render").draw_list.Instance) @import("render").draw_list.Instance {
    var best = items[0];
    for (items) |item| {
        if (item.kind != .rect) continue;
        if (best.kind != .rect or item.width_px > best.width_px) best = item;
    }
    return best;
}

/// The tallest glyph quad of a frame (a diagram label).
fn tallestGlyph(items: []const @import("render").draw_list.Instance) @import("render").draw_list.Instance {
    var best = items[0];
    for (items) |item| {
        if (item.kind != .mask_glyph and item.kind != .color_glyph) continue;
        if ((best.kind != .mask_glyph and best.kind != .color_glyph) or item.height_px > best.height_px) best = item;
    }
    return best;
}

test "a pan/zoom frame draws the diagram's rects and glyphs scaled about its origin" {
    var system: document_view.TextSystem = undefined;
    try system.init();
    defer system.deinit();
    const source =
        \\```mermaid
        \\flowchart TD
        \\A[Start] --> B[End]
        \\```
        \\
    ;
    var view: document_view.DocumentView = undefined;
    try view.initFromSource(testing.io, source);
    defer view.deinit();
    _ = try view.ensureLayout(&system, 900, 1);
    const shown = view.shownConst();
    try testing.expectEqual(@as(u32, 1), shown.document.counts.diagrams);
    try testing.expect(shown.document.diagrams[0].content_width_64 <= shown.document.diagrams[0].width_64);
    const render = @import("render");
    var instances: [2048]render.draw_list.Instance = undefined;
    var segments: [32]render.draw_list.Segment = undefined;
    var list: render.DrawList = .{ .instances = &instances, .segments = &segments };
    var shortfall: document_view.Shortfall = .{};
    const viewport: document_view.Viewport = .{
        .size = .{ .width_px = 900, .height_px = 1000 },
        .scale = 1,
        .scheme = .light,
        .scroll_64 = 0,
    };
    _ = view.buildFrame(&system, &list, viewport, &shortfall);
    try testing.expect(list.items().len > 0 and !shortfall.any());
    const base_rect = widestRect(list.items());
    const base_glyph = tallestGlyph(list.items());

    var zoomed = viewport;
    zoomed.pan = .{ .diagram = 0, .zoom = 2 };
    _ = view.buildFrame(&system, &list, zoomed, &shortfall);
    try testing.expect(!shortfall.any());
    const zoomed_rect = widestRect(list.items());
    const zoomed_glyph = tallestGlyph(list.items());
    try testing.expectApproxEqAbs(base_rect.width_px * 2, zoomed_rect.width_px, 2.0 / 64.0);
    try testing.expectApproxEqAbs(base_rect.height_px * 2, zoomed_rect.height_px, 2.0 / 64.0);
    try testing.expect(zoomed_glyph.height_px > base_glyph.height_px * 1.8);
    // And moving the pan shifts the diagram left by the offset.
    zoomed.pan.offset_x_64 = 30 * 64;
    _ = view.buildFrame(&system, &list, zoomed, &shortfall);
    const panned_rect = widestRect(list.items());
    try testing.expectApproxEqAbs(zoomed_rect.x_px - 30, panned_rect.x_px, 1.0);
}
