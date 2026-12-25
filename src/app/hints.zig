//! Hint mode (DESIGN §9, M4 task 3a): the labelled targets of one `f`/`F`/`yf`, the keys typed so
//! far, and what a chosen target does. Control plane: `layout/hints.zig` finds the targets and
//! where jumps land; `vim/hint_labels.zig` makes the labels; the app executes the `Effect`.
//!
//! Vimium's alphabet mode: typing keeps the labels it starts (the others hide), a unique match
//! activates at once, a key no label starts leaves the mode (Vimium deactivates), Backspace takes
//! the last key back, Esc leaves. Typed letters match case-insensitively (Vimium lowercases).
//! The targets are those of the layout on screen when `f` was typed: a new layout (a live edit,
//! a resize, a zoom) closes the mode, since its labels would point at old places.
const std = @import("std");
const limits = @import("limits");
const layout = @import("layout");
const md = @import("md");
const vim = @import("vim");

const assert = std.debug.assert;
const ir = md.ir;
const Target = layout.hints.Target;
const Label = vim.hint_labels.Label;
pub const Action = vim.machine.HintAction;

pub const Hints = struct {
    targets: [limits.hint_targets_max]Target = undefined,
    labels: [limits.hint_targets_max]Label = undefined,
    count: u32 = 0,
    /// False: more targets were in view than `limits.hint_targets_max` (the title says so).
    complete: bool = true,
    action: Action = .activate,
    typed: [vim.hint_labels.label_bytes_max]u8 = undefined,
    typed_len: u8 = 0,
    /// `DocumentView.layout_serial` of the layout the targets come from; 0: closed.
    layout_serial: u32 = 0,

    pub fn isOpen(hints: *const Hints) bool {
        return hints.layout_serial != 0;
    }

    /// Labels the targets of `document` in `view`. Returns how many there are; with none the
    /// mode stays closed (the caller leaves hint mode and says so).
    pub fn open(hints: *Hints, action: Action, document: *const layout.Document, doc: *const ir.Doc, view: layout.hints.View, layout_serial: u32) u32 {
        assert(layout_serial != 0);
        const collected = layout.hints.collect(document, doc, view, &hints.targets);
        hints.count = collected.count;
        hints.complete = collected.complete;
        hints.action = action;
        hints.typed_len = 0;
        hints.layout_serial = if (collected.count == 0) 0 else layout_serial;
        vim.hint_labels.generate(hints.labels[0..hints.count]);
        return hints.count;
    }

    pub fn close(hints: *Hints) void {
        hints.layout_serial = 0;
        hints.count = 0;
        hints.typed_len = 0;
    }

    pub fn typedKeys(hints: *const Hints) []const u8 {
        return hints.typed[0..hints.typed_len];
    }

    pub fn found(hints: *const Hints) []const Target {
        return hints.targets[0..hints.count];
    }

    pub fn labelsOf(hints: *const Hints) []const Label {
        return hints.labels[0..hints.count];
    }

    pub const Step = union(enum) {
        /// More than one label still matches: the overlay shows them.
        narrowed,
        /// The typed keys name this target (index into `found`); the mode is closed.
        chosen: u32,
        /// No label starts with the typed keys; the mode is closed.
        no_match,
    };

    /// One typed character (`Command.hint_key`).
    pub fn feed(hints: *Hints, char: u21) Step {
        assert(hints.isOpen());
        const lower: u21 = if (char < 0x80) std.ascii.toLower(@intCast(char)) else char;
        if (lower >= 0x80 or hints.typed_len == hints.typed.len) {
            hints.close();
            return .no_match;
        }
        hints.typed[hints.typed_len] = @intCast(lower);
        hints.typed_len += 1;
        var matching: u32 = 0;
        var last: u32 = 0;
        for (hints.labelsOf(), 0..) |*label, index| {
            if (!vim.hint_labels.matches(label, hints.typedKeys())) continue;
            matching += 1;
            last = @intCast(index);
        }
        switch (matching) {
            0 => {
                hints.close();
                return .no_match;
            },
            1 => {
                hints.close();
                return .{ .chosen = last };
            },
            else => return .narrowed,
        }
    }

    /// Backspace: the last typed key is taken back (none typed: nothing happens, as in Vimium).
    pub fn backspace(hints: *Hints) void {
        assert(hints.isOpen());
        if (hints.typed_len > 0) hints.typed_len -= 1;
    }
};

/// What a chosen target does (the app executes it).
pub const Effect = union(enum) {
    /// Scroll a heading's top to the viewport's top: the href after `#`.
    jump_anchor: []const u8,
    /// Scroll footnote `n`'s definition to the top.
    jump_footnote: u32,
    /// Scroll back to a footnote's reference.
    jump_reference: struct { footnote: u32, number: u32 },
    /// Copy text `text`'s rendered bytes (a code block's code).
    copy_code: u32,
    /// Copy these bytes (a link's href).
    copy: []const u8,
    /// Copy GitHub's href of a footnote reference (`#user-content-fn-LABEL`) or a back-link's
    /// target (`#user-content-fnref-LABEL`, `-N` from the second reference on).
    copy_footnote_href: struct { footnote: u32, back: bool, number: u32 },
    /// Enter h-scroll mode on this scroll container (`Document.clips`, task 3b).
    hscroll: u32,
    /// Enter pan/zoom mode on this diagram (`Document.diagrams`, M8, ADR-087).
    pan: u32,
    /// Open a local Markdown file (`href` as written): in this view, or in a new tab (`F`).
    follow: struct { href: []const u8, new_tab: bool },
    /// Open `href` with the desktop's handler (M4 task 6b): only `http`, `https` and `mailto`
    /// links do; every other scheme is refused with a message.
    open_uri: []const u8,
    /// Open the local file `href` names with the desktop's handler, if it isn't runnable
    /// (§17 `local_files`).
    open_file: []const u8,
    /// A missing or undecodable image: say why on the status line (§17 `image_broken`).
    image_broken: layout.images.Status,
};

/// What `action` on `target` does.
pub fn decide(action: Action, target: Target, doc: *const ir.Doc) Effect {
    return switch (target.kind) {
        .code => .{ .copy_code = target.text },
        // `yf` labels no container (`View.scroll_targets`); `F` scrolls it as `f` does.
        .scroll => .{ .hscroll = target.index },
        // `F` and `yf`: as `scroll`, no new tab and nothing to yank from a diagram.
        .diagram => .{ .pan = target.index },
        .footnote_ref => switch (action) {
            .yank => .{ .copy_footnote_href = .{ .footnote = footnoteOfRun(doc, target.index), .back = false, .number = 0 } },
            .activate, .new_tab => .{ .jump_footnote = footnoteOfRun(doc, target.index) },
        },
        .backlink => switch (action) {
            .yank => .{ .copy_footnote_href = .{ .footnote = target.index, .back = true, .number = target.number } },
            .activate, .new_tab => .{ .jump_reference = .{ .footnote = target.index, .number = target.number } },
        },
        .image => image: {
            const image = doc.images.get(target.index);
            const href = doc.linkHref(image.src);
            if (action == .yank) break :image .{ .copy = href };
            if (target.image_status == .missing or target.image_status == .undecodable) {
                break :image .{ .image_broken = target.image_status };
            }
            break :image switch (doc.links.items(.kind)[image.src]) {
                .external => .{ .open_uri = href },
                .anchor, .local_md, .local_file => .{ .open_file = href },
            };
        },
        .link => link: {
            const href = doc.linkHref(target.index);
            if (action == .yank) break :link .{ .copy = href };
            break :link switch (doc.links.items(.kind)[target.index]) {
                // GitHub prefixes its ids with `user-content-`; a link may name either.
                .anchor => .{ .jump_anchor = withoutPrefix(href[1..], "user-content-") },
                // `F` on either is `f`: the desktop's handler decides where it shows.
                .external => .{ .open_uri = href },
                .local_file => .{ .open_file = href },
                .local_md => .{ .follow = .{ .href = href, .new_tab = action == .new_tab } },
            };
        },
    };
}

fn withoutPrefix(bytes: []const u8, prefix: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bytes, prefix)) bytes[prefix.len..] else bytes;
}

fn footnoteOfRun(doc: *const ir.Doc, run: u32) u32 {
    assert(doc.runs.items(.kind)[run] == .footnote_ref);
    const footnote = doc.runs.items(.link)[run];
    assert(footnote != ir.none); // The footnote pass resolved every reference cmark kept.
    return footnote;
}

/// Writes GitHub's href for `copy_footnote_href` into `out`.
pub fn footnoteHref(doc: *const ir.Doc, footnote: u32, back: bool, number: u32, out: []u8) error{NoSpaceLeft}![]const u8 {
    const def = doc.footnote_defs.get(footnote);
    const label = doc.str(def.label_start, def.label_len);
    if (!back) return std.fmt.bufPrint(out, "#user-content-fn-{s}", .{label});
    if (number <= 1) return std.fmt.bufPrint(out, "#user-content-fnref-{s}", .{label});
    return std.fmt.bufPrint(out, "#user-content-fnref-{s}-{d}", .{ label, number });
}

/// What the title says about hint mode (until M4's status line), Vim-style: it lasts until the
/// next key.
pub const Note = struct {
    kind: Kind = .none,
    action: Action = .activate,
    /// open: targets labelled; copied_code, yanked_source: lines; too_large: bytes.
    count: u32 = 0,
    complete: bool = true,
    /// copied: the href; no_anchor: the `#` fragment. Cut at `text_bytes_max` with "…".
    /// Zeroed, so two notes compare equal by value (`std.meta.eql`, the title's change check).
    text_buffer: [text_bytes_max]u8 = @splat(0),
    text_len: u8 = 0,

    pub const Kind = enum { none, open, empty, copied_code, copied, no_anchor, not_laid_out, refused_scheme, refused_runnable, refused_not_file, missing_file, open_failed, no_handler, too_large, clipboard_failed, changed, hscroll_closed, pan_closed, no_caret, caret_lost, yanked_source, selection_too_large, mark_not_set, no_marks, no_headings, outline_changed, outline_filter_full, buffers_filter_full, image_missing, image_undecodable };
    pub const text_bytes_max = 96;
    /// The longest `write`.
    pub const bytes_max = text_bytes_max + 80;

    pub fn withText(kind: Kind, bytes: []const u8) Note {
        var note: Note = .{ .kind = kind };
        const ellipsis = "…";
        if (bytes.len <= text_bytes_max) {
            @memcpy(note.text_buffer[0..bytes.len], bytes);
            note.text_len = @intCast(bytes.len);
            return note;
        }
        // Cut on a UTF-8 boundary, then mark it.
        var cut: usize = text_bytes_max - ellipsis.len;
        while (cut > 0 and bytes[cut] & 0xC0 == 0x80) cut -= 1;
        @memcpy(note.text_buffer[0..cut], bytes[0..cut]);
        @memcpy(note.text_buffer[cut..][0..ellipsis.len], ellipsis);
        note.text_len = @intCast(cut + ellipsis.len);
        return note;
    }

    pub fn text(note: *const Note) []const u8 {
        return note.text_buffer[0..note.text_len];
    }

    pub fn write(note: *const Note, out: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (note.kind) {
            .none => {},
            .open => {
                try out.writeAll(switch (note.action) {
                    .activate => "-- HINT --",
                    .new_tab => "-- HINT (new tab) --",
                    .yank => "-- HINT (yank) --",
                });
                if (note.complete) {
                    try out.print(" {d} target{s}", .{ note.count, if (note.count == 1) "" else "s" });
                } else try out.print(" the first {d} targets (more in view)", .{note.count});
            },
            .empty => try out.writeAll("no hint targets in view"),
            .copied_code => try out.print("yanked {d} line{s}", .{ note.count, if (note.count == 1) "" else "s" }),
            .copied => try out.print("yanked {s}", .{note.text()}),
            .no_anchor => try out.print("no heading for #{s}", .{note.text()}),
            .not_laid_out => try out.writeAll("its target isn't laid out (a layout limit)"),
            .refused_scheme => try out.print("not opened: {s} (only http, https and mailto links open)", .{note.text()}),
            .refused_runnable => try out.print("not opened: {s} is a runnable file", .{note.text()}),
            .refused_not_file => try out.print("not opened: {s} is not a regular file", .{note.text()}),
            .missing_file => try out.print("not opened: no such file {s}", .{note.text()}),
            .open_failed => try out.writeAll("not opened: xdg-open could not start (see the log)"),
            .no_handler => try out.writeAll("not opened: no xdg-open on PATH"),
            .too_large => try out.print("not yanked: {d} bytes is over the clipboard limit", .{note.count}),
            .clipboard_failed => try out.writeAll("not yanked: the clipboard refused it"),
            .changed => try out.writeAll("hints closed: the layout changed"),
            .hscroll_closed => try out.writeAll("h-scroll closed: its block changed or fits now"),
            .pan_closed => try out.writeAll("pan/zoom closed: its diagram changed or is gone"),
            .no_caret => try out.writeAll("no text on screen for the caret"),
            .caret_lost => try out.writeAll("caret mode closed: no text left"),
            .yanked_source => try out.print("yanked {d} source line{s}", .{ note.count, if (note.count == 1) "" else "s" }),
            .selection_too_large => try out.writeAll("not yanked: the selection is over the clipboard limit"),
            .mark_not_set => try out.print("E20: mark {s} not set (in this document)", .{note.text()}),
            .no_marks => try out.writeAll("no marks set in this view"),
            .no_headings => try out.writeAll("no headings to outline"),
            .outline_changed => try out.writeAll("outline closed: the layout changed"),
            .outline_filter_full => try out.writeAll("outline filter is full: that key was dropped"),
            .buffers_filter_full => try out.writeAll("buffer filter is full: that key was dropped"),
            .image_missing => try out.writeAll("image not shown: missing"),
            .image_undecodable => try out.writeAll("image not shown: undecodable"),
        }
    }
};

test "notes: each kind fits `bytes_max`; long text is cut on a character" {
    var long: [300]u8 = undefined;
    @memset(&long, 'x');
    long[94] = 0xC3; // "é" across the cut.
    long[95] = 0xA9;
    for (std.enums.values(Note.Kind)) |kind| {
        var note = Note.withText(kind, &long);
        note.count = std.math.maxInt(u32);
        note.complete = false;
        var buffer: [Note.bytes_max]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try note.write(&out);
        try testing.expect(std.unicode.utf8ValidateSlice(out.buffered()));
    }
    const cut = Note.withText(.copied, &long);
    try testing.expect(std.mem.endsWith(u8, cut.text(), "…") and cut.text_len <= Note.text_bytes_max);
}

const testing = std.testing;

fn openWith(hints: *Hints, count: u32) void {
    hints.* = .{};
    for (hints.targets[0..count]) |*target| target.* = .{ .kind = .code, .index = 0, .text = 0, .x_64 = 0, .y_64 = 0 };
    hints.count = count;
    hints.layout_serial = 1;
    vim.hint_labels.generate(hints.labels[0..count]);
}

test "a unique prefix chooses; narrowing, Backspace and a key no label starts" {
    var hints: Hints = undefined;
    openWith(&hints, 20); // 16 one-key labels and ff fj fd fk.
    // `a` is one label of its own.
    try testing.expectEqual(Hints.Step{ .chosen = 0 }, hints.feed('a'));
    try testing.expect(!hints.isOpen());
    openWith(&hints, 20);
    try testing.expectEqual(Hints.Step.narrowed, hints.feed('F')); // Upper case matches too.
    try testing.expectEqualStrings("f", hints.typedKeys());
    hints.backspace();
    try testing.expectEqualStrings("", hints.typedKeys());
    hints.backspace(); // Nothing typed: nothing happens.
    try testing.expectEqual(Hints.Step.narrowed, hints.feed('f'));
    const step = hints.feed('k');
    try testing.expectEqualStrings("fk", hints.labels[step.chosen].slice());
    openWith(&hints, 20);
    try testing.expectEqual(Hints.Step.no_match, hints.feed('z'));
    try testing.expect(!hints.isOpen());
    openWith(&hints, 20);
    try testing.expectEqual(Hints.Step.no_match, hints.feed(0xE9)); // é: no label has it.
}
