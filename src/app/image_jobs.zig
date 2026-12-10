//! The app's image decode hand-off (M5 task 1c): what the UI sends a worker and what comes back.
//! The source slices point into the document's IR and its path; `images.Store` guarantees the
//! generation stays alive until its `image_jobs` count returns to 0 (a parse into that generation
//! waits). Results own a decoded bitmap until the UI puts it in the decoded-image LRU.
const image = @import("image");
const document_view = @import("document_view.zig");
const scheduler = @import("scheduler.zig");

pub const Job = struct {
    doc: scheduler.DocId,
    /// Index into the document's `ir.Doc.images` (and the app's image state).
    index: u32,
    /// The doc's image plan serial: results from an older plan are stale.
    plan: u32,
    /// The entry's revision: results from before a watched file changed are stale too.
    revision: u32,
    /// The source cache key (`image.source.key`).
    key: u64,
    /// The generation whose IR the source slices point into.
    target: *document_view.Generation,
    source: image.jobs.Source,
};

pub const Result = struct {
    doc: scheduler.DocId,
    index: u32,
    plan: u32,
    revision: u32,
    key: u64,
    target: *document_view.Generation,
    outcome: image.jobs.Outcome,
};
