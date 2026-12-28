//! Ordered delivery fences and display acknowledgements.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const tools_module = @import("tools.zig");
const body_stream = @import("../body_stream.zig");
const records_module = @import("../record.zig");
const std = @import("std");
const DeliveryFence = tui.DeliveryFence;
const Record = records_module.Record;

/// Single-sequence admission; the terminal path and fixture tests use it.
pub fn admitDelivery(self: *Ui, epoch: u64, sequence: u64) void {
    admitDeliverySpan(self, epoch, sequence, sequence);
}

/// Admit one applied live payload covering raw sequences `first..last`.
///
/// C may coalesce several contiguous raw events into one item, so the last
/// sequence alone is NOT the coverage: acknowledging only it would strand
/// `first..last-1` in the server ring. The payload was applied as a whole,
/// so displaying it proves the whole interval; the fence keeps the real
/// span and the ACK range covers every original raw event.
pub fn admitDeliverySpan(self: *Ui, epoch: u64, first: u64, last: u64) void {
    const receipt = self.delivery_receipt;
    self.delivery_receipt = null;
    if (last == 0) return;
    const span_first = if (first == 0 or first > last) last else first;
    if (epoch == 0 or (self.delivery_epoch != 0 and epoch != self.delivery_epoch)) {
        self.delivery_fault = true;
        self.setNotice(.warning, "Connection changed. Reconnect to sync the display.");
        self.requestDraw();
        return;
    }
    if (last <= self.delivery_acked) return;
    // A retransmission is never applied twice; a retained interval (single or
    // coalesced) already covers every sequence it represents.
    for (self.delivery_fences.items) |fence| {
        const start = if (fence.first == 0) fence.sequence else fence.first;
        if (last >= start and span_first <= fence.sequence) return;
    }
    self.delivery_epoch = epoch;
    self.delivery_admitted = @max(self.delivery_admitted, last);
    var fence = DeliveryFence{ .epoch = epoch, .sequence = last, .first = span_first };
    if (receipt) |value| {
        fence.permission_id = value.permission_id;
        fence.permission_epoch = value.permission_epoch;
        fence.reasoning = value.reasoning;
        if (value.id != 0) {
            if (self.record_index.get(value.id)) |index| {
                const record = &self.records.items[index];
                if (record.stream_generation == value.generation) {
                    fence.record_id = record.id;
                    fence.generation = record.stream_generation;
                    fence.reasoning = fence.reasoning or record.kind == .reasoning;
                    // Only a payload that appended source can own a source
                    // target. An empty increment keeps the record's explicit
                    // UX ownership but no new source to display.
                    if (value.source) {
                        if (record.stream) |stream| fence.target = stream.acceptedSourceEnd();
                    }
                }
            }
        }
    }
    pushDeliveryFence(self, fence);
}

/// Fences are never coalesced while proof is outstanding: every admitted
/// sequence owns its own target, so an unmovable later target (a held CR, an
/// undisplayed tail) cannot swallow the proof of earlier already-shown
/// events. Only entries whose exact interval was already handed over are
/// merged, and only to keep the retained set bounded.
pub fn pushDeliveryFence(self: *Ui, fence: DeliveryFence) void {
    pruneDeliveryFences(self);
    if (unenqueuedFenceCount(self) >= tui.delivery_fence_capacity or
        self.delivery_fences.items.len >= tui.delivery_fence_capacity * 2 + 2)
    {
        // The poll gate above should have stopped admission already. Keep the
        // failure truthful: never drop a fence and never ACK what it covered.
        self.delivery_fault = true;
        self.setNotice(.warning, "Display fell behind. Reconnect to sync.");
        self.requestDraw();
        return;
    }
    self.delivery_fences.append(self.allocator, fence) catch {
        self.delivery_fault = true;
        self.setNotice(.warning, "Out of memory syncing the display. Reconnect to sync.");
        self.requestDraw();
    };
}

/// Fences whose exact interval has NOT been handed to the ACK channel yet.
/// This is the real UI delivery capacity: an already-enqueued later proof
/// must free capacity while its retained sequence keeps the watermark honest.
pub fn unenqueuedFenceCount(self: *const Ui) usize {
    var count: usize = 0;
    for (self.delivery_fences.items) |fence| {
        if (!fence.enqueued) count += 1;
    }
    return count;
}

/// Drop fences the contiguous ACK watermark already passed. A proven-but-
/// later entry stays: only `delivery_acked` (proven AND handed over) may
/// release a sequence, never a high `admitted` value.
fn pruneDeliveryFences(self: *Ui) void {
    var drop: usize = 0;
    while (drop < self.delivery_fences.items.len and
        self.delivery_fences.items[drop].sequence <= self.delivery_acked)
    {
        drop += 1;
    }
    if (drop == 0) return;
    const keep = self.delivery_fences.items.len - drop;
    std.mem.copyForwards(DeliveryFence, self.delivery_fences.items[0..keep], self.delivery_fences.items[drop..]);
    self.delivery_fences.shrinkRetainingCapacity(keep);
}

/// Merge adjacent retained entries whose proof was already enqueued. No hole
/// can be crossed (a hole is an unproven entry between them), so this bounds
/// the retained set without inventing coverage.
fn coalesceEnqueuedFences(self: *Ui) void {
    if (self.delivery_fences.items.len < 2) return;
    var write: usize = 1;
    for (self.delivery_fences.items[1..]) |fence| {
        const previous = &self.delivery_fences.items[write - 1];
        if (previous.enqueued and previous.proven and fence.enqueued and fence.proven) {
            previous.sequence = @max(previous.sequence, fence.sequence);
            continue;
        }
        self.delivery_fences.items[write] = fence;
        write += 1;
    }
    self.delivery_fences.shrinkRetainingCapacity(write);
}

/// Authoritative REMOVAL (withdrawn canonical text, reasoning retired by UX,
/// or another explicit removal): the sequence keeps its ordering but the record is
/// gone, so only a fresh frame of the applied state can settle it.
pub fn retargetDeliveryFences(self: *Ui, record_id: u64) void {
    if (record_id == 0) return;
    for (self.delivery_fences.items) |*fence| {
        if (fence.proven or fence.enqueued or fence.record_id != record_id) continue;
        fence.record_id = 0;
        fence.generation = 0;
        fence.target = 0;
        fence.reasoning = false; // Explicitly retired; never wait for a later thinking window.
    }
}

/// Explicit CANONICAL REPLACEMENT: the same sequences now require the
/// replacement's own source (or its rows, when it has no incremental body)
/// to be displayed. Nothing here infers a replacement from an unexplained
/// generation mismatch.
pub fn retargetDeliveryFencesTo(self: *Ui, record_id: u64, generation: u64, target: usize) void {
    if (record_id == 0) return;
    for (self.delivery_fences.items) |*fence| {
        if (fence.proven or fence.enqueued or fence.record_id != record_id) continue;
        fence.generation = generation;
        fence.target = target;
    }
}

/// Source fence prefixes and all-row proof are renderer-owned numbers: a
/// `max(row.end)` reconstruction could overclaim a table prefix or an
/// atomic suffix, so there is deliberately no local fallback.
pub fn bodyShownEnd(stream: *const body_stream.Body, shown: usize) usize {
    return stream.visibleSourceEndForRows(shown);
}

/// Proof is published, then handed over: the contiguous prefix uses the
/// cumulative watermark, and every independently proven run past a hole uses
/// an exact range. A failure keeps the exact proof for retry.
pub fn retryDeliveryAck(self: *Ui) void {
    if (self.delivery_fault or self.delivery_epoch == 0) return;
    advanceContiguousDelivery(self);
    pruneDeliveryFences(self);
    enqueueDeliveryProof(self);
    advanceContiguousDelivery(self);
    pruneDeliveryFences(self);
}

/// Contiguous watermarks only: `delivery_proven` stops at the first unproven
/// hole, `delivery_acked` additionally stops at the first proven-but-not-yet-
/// handed-over entry. Neither is ever a max(sequence).
fn advanceContiguousDelivery(self: *Ui) void {
    var proven = self.delivery_proven;
    var acked = self.delivery_acked;
    var ack_open = true;
    for (self.delivery_fences.items) |fence| {
        if (!fence.proven) break;
        proven = @max(proven, fence.sequence);
        if (!ack_open) continue;
        if (fence.enqueued) acked = @max(acked, fence.sequence) else ack_open = false;
    }
    self.delivery_proven = proven;
    self.delivery_acked = acked;
}

fn enqueueDeliveryProof(self: *Ui) void {
    const client = self.remote() orelse return;
    if (client.snapshot().control_epoch != self.remote_epoch) return;
    // Only a genuinely complete prefix may use the cumulative watermark.
    if (self.delivery_proven > self.delivery_acked) {
        if (self.delivery_ack_unsupported) return;
        client.acknowledge(self.delivery_epoch, self.delivery_proven) catch |err| {
            // Unsupported is permanent for this adapter: say so once instead
            // of implying the live stream was retired backend-side.
            if (err == error.Unsupported and !self.delivery_ack_unsupported) {
                self.delivery_ack_unsupported = true;
                self.setNotice(.warning, "Cannot confirm delivery. Current display kept.");
                self.requestDraw();
            }
            return;
        };
        self.delivery_acked = self.delivery_proven;
        pruneDeliveryFences(self);
        return;
    }
    if (self.delivery_range_unsupported) return;
    // Exact ranges of consecutive proven sequences. A hole (unproven entry)
    // ends the run, so a range can never bridge undisplayed content.
    var enqueued_any = false;
    var index: usize = 0;
    while (index < self.delivery_fences.items.len) : (index += 1) {
        const start = self.delivery_fences.items[index];
        if (!start.proven or start.enqueued) continue;
        var end = index;
        while (end + 1 < self.delivery_fences.items.len) {
            const next = self.delivery_fences.items[end + 1];
            if (!next.proven or next.enqueued) break;
            const next_first = if (next.first == 0) next.sequence else next.first;
            if (next_first != self.delivery_fences.items[end].sequence + 1) break;
            end += 1;
        }
        const first = if (start.first == 0) start.sequence else start.first;
        const last = self.delivery_fences.items[end].sequence;
        client.acknowledgeRange(self.delivery_epoch, first, last) catch |err| {
            // Keep the exact interval un-enqueued so the same range is retried.
            if (err == error.Unsupported and !self.delivery_range_unsupported) {
                self.delivery_range_unsupported = true;
                self.setNotice(.warning, "Cannot confirm delivery of updates. Current display kept.");
                self.requestDraw();
            }
            break;
        };
        // Marking is not structural, so the scan can continue in this pass.
        for (self.delivery_fences.items[index .. end + 1]) |*fence| fence.enqueued = true;
        index = end;
        enqueued_any = true;
    }
    if (enqueued_any) coalesceEnqueuedFences(self);
}

/// The UX retires a thinking window when prose starts, a tool runs, or the
/// user hides it. That is an intentional replacement, not a lost stream.
pub fn toolsPending(self: *const Ui) bool {
    return self.tool_views.awaiting_name or self.tool_views.entries.items.len != 0 or self.active_tool != null;
}

pub fn reasoningReplaced(self: *const Ui) bool {
    return !self.show_reasoning or self.draft != null or toolsPending(self);
}

/// One fence against already-published display proof. Nothing here looks at
/// `Body.finished`: an active stream's displayed prefix is provable on its
/// own, and a cropped/hidden row simply leaves the fence unmet.
fn deliveryFenceProven(self: *const Ui, fence: DeliveryFence, frame_valid: bool) bool {
    if (fence.epoch != self.delivery_epoch) return false;
    // Coverage can only come from a frame staged AFTER this sequence was
    // admitted. An event applied after the frame was built is never covered
    // by that earlier admission snapshot, whatever its target looks like.
    if (fence.sequence > self.frame_delivery_sequence) return false;
    if (fence.permission_id) |id| {
        const permission = self.permission orelse return false;
        return frame_valid and permission.epoch == fence.permission_epoch and permission.id == id and self.frame_permission == id;
    }
    if (fence.reasoning) {
        // An intentionally replaced thinking window (prose began, a tool ran,
        // the user hid it) is settled by that explicit UX rule; otherwise only
        // a frame that actually draws its newest rows proves it.
        if (reasoningReplaced(self)) return frame_valid and self.frame_delivery_shown;
        if (fence.record_id == 0) return false;
        const index = self.record_index.get(fence.record_id) orelse return false;
        if (self.records.items[index].stream_generation != fence.generation) return false;
        return frame_valid and self.frame_delivery_reasoning;
    }
    if (fence.record_id == 0) {
        if (!frame_valid or !self.frame_delivery_shown) return false;
        return true;
    }
    const index = self.record_index.get(fence.record_id) orelse return false;
    const record = &self.records.items[index];
    if (record.stream_generation != fence.generation) return false;
    if (fence.target != 0) return record.delivery_visible >= fence.target;
    return record.delivery_complete;
}

/// Mark every independently shown fence this frame's admission snapshot
/// covers, continuing PAST unmet earlier holes, then publish exactly what can
/// be claimed. A hole never blocks a later metadata/source proof, and later
/// proofs never widen the contiguous watermarks over that hole.
/// There is deliberately NO inference from a vanished/re-generated record:
/// only an explicit canonical replacement/removal retargets a fence.
pub fn promoteDeliveryFences(self: *Ui, frame_valid: bool) void {
    if (self.delivery_fault or self.delivery_epoch == 0) return;
    pruneDeliveryFences(self);
    for (self.delivery_fences.items) |*fence| {
        if (fence.proven) continue;
        if (deliveryFenceProven(self, fence.*, frame_valid)) fence.proven = true;
    }
    retryDeliveryAck(self);
}

pub fn tableWaitBlocksAdmission(self: *const Ui, record: *const Record, start: usize) bool {
    if (unenqueuedFenceCount(self) < tui.delivery_fence_capacity) return false;
    for (self.delivery_fences.items) |fence| {
        if (!fence.proven and fence.record_id == record.id and fence.generation == record.stream_generation and fence.target > start) return true;
    }
    return false;
}

pub fn displayBackpressured(self: *const Ui) bool {
    // Live delivery fences are the first bound: at capacity no further event
    // may be polled, so an unprovable prefix is never dropped or fabricated.
    // Only proof that has NOT been handed over counts against capacity.
    if (unenqueuedFenceCount(self) >= tui.delivery_fence_capacity) return true;
    // A new draft can begin with whitespace after the retained tool rows.
    const end = @max(tools_module.stageStart(self), if (self.draft) |index| index + 1 else 0);
    for (self.records.items[self.live_start..end]) |record| {
        if (!record.output) if (record.stream) |stream| {
            if (stream.pendingBytes() >= 64 * 1024 or stream.windowBytes() >= 128 * 1024) return true;
        };
    }
    return false;
}
