//! The live-update scheduler (DESIGN §2 "Queues"): which document gets a parse job, and when.
//! Pure control-plane state, no threads and no I/O: the app feeds it requests (a file changed,
//! `:e`, an nvim BUFFER frame) and completions (a worker's result), and it answers with the jobs
//! to launch and whether to show a result.
//!
//! Coalescing: ≤ 1 job in flight and ≤ 1 pending per document. A request while a job runs only
//! marks the document pending, however many arrive: a fast typist folds into one follow-up job,
//! so no queue grows. The follow-up reads the newest bytes when it starts (a file job reads the
//! disk then; an IPC job takes the latest buffer slot), so "latest wins" needs no stored bytes.
//! With ≤ 1 job per document and `limits.docs_max` ≤ the ring capacities, the job and result
//! rings can never be full (`limits.zig` asserts it).
const std = @import("std");
const limits = @import("limits");

const assert = std.debug.assert;

/// A document's index in the app's document table (`< limits.docs_max`).
pub const DocId = u16;
/// Numbers the jobs of one document, from 1. A result carries its job's epoch.
pub const Epoch = u32;

pub const Scheduler = struct {
    slots: [limits.docs_max]Slot = @splat(.{}),

    const Slot = struct {
        /// The epoch of the last job launched for this document; 0 before the first.
        epoch: Epoch = 0,
        in_flight: bool = false,
        /// A request arrived while the job was in flight: launch another when it completes.
        pending: bool = false,

        fn launch(slot: *Slot) Epoch {
            assert(!slot.in_flight);
            slot.epoch +%= 1;
            if (slot.epoch == 0) slot.epoch = 1; // 0 means "none yet"; wraps after 4 G jobs.
            slot.in_flight = true;
            slot.pending = false;
            return slot.epoch;
        }
    };

    /// A newer version of document `doc` exists. Returns the epoch of the job to launch now, or
    /// null when one is in flight already: the request is folded into the pending follow-up.
    pub fn request(scheduler: *Scheduler, doc: DocId) ?Epoch {
        const slot = &scheduler.slots[doc];
        assert(!slot.pending or slot.in_flight); // Pending only ever waits behind a running job.
        if (slot.in_flight) {
            slot.pending = true;
            return null;
        }
        return slot.launch();
    }

    /// What a finished job produced.
    pub const Outcome = enum {
        /// No new IR (unreadable, too large, too complex): the last good one stays.
        failed,
        filled,
        /// A new IR of a 0-byte file while the one shown has content. Usually a reader racing
        /// a writer that truncated the file and hasn't written yet (DESIGN §8): shown only when
        /// no newer request is pending, so an emptied file still shows as empty.
        filled_empty,
    };

    pub const Completion = struct {
        /// Swap the job's IR in. Even when a follow-up is pending: while the user types, each
        /// finished parse is shown at once instead of only the last one, and the follow-up's
        /// target is then the generation this swap retired (no longer on screen).
        show: bool,
        /// The follow-up job to launch now, if a request came in meanwhile.
        launch: ?Epoch,
    };

    /// The in-flight job of `doc` finished. A failed job shows nothing: the last good render
    /// stays (the app logs why).
    pub fn complete(scheduler: *Scheduler, doc: DocId, epoch: Epoch, outcome: Outcome) Completion {
        const slot = &scheduler.slots[doc];
        assert(slot.in_flight);
        assert(epoch == slot.epoch); // ≤ 1 in flight: a result is always the current job's.
        slot.in_flight = false;
        const follow_up: ?Epoch = if (slot.pending) slot.launch() else null;
        const show = switch (outcome) {
            .failed => false,
            .filled => true,
            .filled_empty => follow_up == null,
        };
        return .{ .show = show, .launch = follow_up };
    }

    /// Whether `doc` has a job running (its back generation belongs to that job).
    pub fn inFlight(scheduler: *const Scheduler, doc: DocId) bool {
        return scheduler.slots[doc].in_flight;
    }

    /// Drops a queued follow-up request so a completing job launches nothing else (`:bd`).
    pub fn cancelPending(scheduler: *Scheduler, doc: DocId) void {
        const slot = &scheduler.slots[doc];
        assert(!slot.pending or slot.in_flight);
        slot.pending = false;
    }

};

const testing = std.testing;

test "an idle document launches at once; epochs count from 1" {
    var scheduler: Scheduler = .{};
    try testing.expectEqual(@as(?Epoch, 1), scheduler.request(0));
    try testing.expect(scheduler.inFlight(0));
    try testing.expectEqual(Scheduler.Completion{ .show = true, .launch = null }, scheduler.complete(0, 1, .filled));
    try testing.expect(!scheduler.inFlight(0));
    try testing.expectEqual(@as(?Epoch, 2), scheduler.request(0));
}

test "a burst of requests while a job runs folds into one follow-up (a fast typist grows no queue)" {
    var scheduler: Scheduler = .{};
    try testing.expectEqual(@as(?Epoch, 1), scheduler.request(3));
    for (0..1000) |_| try testing.expectEqual(@as(?Epoch, null), scheduler.request(3));
    // The finished job is shown, and exactly one follow-up starts.
    try testing.expectEqual(Scheduler.Completion{ .show = true, .launch = 2 }, scheduler.complete(3, 1, .filled));
    try testing.expectEqual(Scheduler.Completion{ .show = true, .launch = null }, scheduler.complete(3, 2, .filled));
}

test "a failed job shows nothing, and a pending request still runs" {
    var scheduler: Scheduler = .{};
    _ = scheduler.request(0);
    try testing.expectEqual(Scheduler.Completion{ .show = false, .launch = null }, scheduler.complete(0, 1, .failed));
    _ = scheduler.request(0);
    _ = scheduler.request(0);
    try testing.expectEqual(Scheduler.Completion{ .show = false, .launch = 3 }, scheduler.complete(0, 2, .failed));
}

test "an empty read is skipped while a newer save is pending, and shown when it is the last word" {
    var scheduler: Scheduler = .{};
    _ = scheduler.request(0);
    _ = scheduler.request(0); // The writer's CLOSE_WRITE arrived while we read the truncated file.
    try testing.expectEqual(Scheduler.Completion{ .show = false, .launch = 2 }, scheduler.complete(0, 1, .filled_empty));
    try testing.expectEqual(Scheduler.Completion{ .show = true, .launch = null }, scheduler.complete(0, 2, .filled));
    _ = scheduler.request(0); // The user emptied the file on purpose.
    try testing.expectEqual(Scheduler.Completion{ .show = true, .launch = null }, scheduler.complete(0, 3, .filled_empty));
}

test "documents are independent" {
    var scheduler: Scheduler = .{};
    try testing.expectEqual(@as(?Epoch, 1), scheduler.request(0));
    try testing.expectEqual(@as(?Epoch, 1), scheduler.request(limits.docs_max - 1));
    try testing.expectEqual(@as(?Epoch, null), scheduler.request(0));
    try testing.expectEqual(Scheduler.Completion{ .show = true, .launch = null }, scheduler.complete(limits.docs_max - 1, 1, .filled));
    try testing.expect(scheduler.inFlight(0));
}

test "cancelPending drops a folded follow-up" {
    var scheduler: Scheduler = .{};
    try testing.expectEqual(@as(?Epoch, 1), scheduler.request(2));
    try testing.expectEqual(@as(?Epoch, null), scheduler.request(2)); // Folded as pending.
    scheduler.cancelPending(2);
    try testing.expectEqual(Scheduler.Completion{ .show = false, .launch = null }, scheduler.complete(2, 1, .failed));
    scheduler.cancelPending(2); // Idle: no-op.
}

test "the epoch skips 0 when it wraps" {
    var scheduler: Scheduler = .{};
    scheduler.slots[0].epoch = std.math.maxInt(Epoch);
    try testing.expectEqual(@as(?Epoch, 1), scheduler.request(0));
}
