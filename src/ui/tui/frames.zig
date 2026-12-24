//! Terminal resize, nonblocking writes and completed frame publication.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const delivery_module = @import("delivery.zig");
const login_module = @import("login.zig");
const notices_module = @import("notices.zig");
const settings_module = @import("settings.zig");
const p = @import("../../core/protocol.zig");
const std = @import("std");
const task_panel = @import("../task_panel.zig");
const tail_frame = @import("../tail_frame.zig");
const terminal_module = @import("../terminal.zig");
const frame_renderer = @import("../frame_renderer.zig");
const theme = @import("../theme.zig");
const FrameRecord = tui.FrameRecord;
const Io = std.Io;
const TaskWindow = task_panel.TaskWindow;

/// A tab switch can report several sizes before the next real update. Only
/// keep the consecutive hard lines ending at the cursor that fit throughout.
/// This is enough for one full repaint, never for a sparse diff or a loan.
fn resizeTail(self: *Ui, dimensions: terminal_module.Size) usize {
    if (!self.natural_flow or self.frame_offset != 0 or self.resize_rescue.len != 0) return 0;
    // Height and width often arrive separately. A newly wrapped tool line
    // above the queue must not invalidate the shorter rows below it.
    if (self.resize_rows != 0) {
        const kept = @min(self.resize_rows, dimensions.rows);
        for (self.resize_widths[0..kept], 0..) |width, i| {
            if (width >= dimensions.columns) return i;
        }
        return kept;
    }
    if (!self.tail_relative or self.tail_native or self.tail_cursor_rows_up != 0 or
        self.tail_composer_rows != 1 or self.tail_menu_extra != 0 or
        self.displayed_stop != null or !std.meta.eql(self.tail_size, self.size)) return 0;
    const lines = (self.tail_snapshot orelse return 0).rows;
    var rows: usize = 0;
    while (rows < @min(lines.len, dimensions.rows, self.resize_widths.len)) : (rows += 1) {
        const line = lines[lines.len - rows - 1];
        if (!std.mem.endsWith(u8, line, "\x1b[K")) break;
        const width = frame_renderer.rowWidth(line);
        if (width >= @min(self.size.columns, dimensions.columns)) break;
        self.resize_widths[rows] = @intCast(width);
    }
    return rows;
}

pub fn resize(self: *Ui, dimensions: terminal_module.Size) void {
    // Same geometry proves nothing new; a repeated size report is not a draw
    // request and must not restart any recovery state.
    if (dimensions.columns == self.size.columns and dimensions.rows == self.size.rows) return;
    // Real content staged in this turn keeps its obligation to be drawn even
    // though the frame carrying it is about to be discarded.
    const changed = self.display_changed or (self.frame.len != 0 and self.frame_changed);
    // Drop every absolute position and input proof even on a round trip.
    self.resize_rows = resizeTail(self, dimensions);
    if (self.startup) |*line| {
        if (line.sent != 0) line.adjacent = false else if (self.size.columns != dimensions.columns) {
            line.fit(dimensions.columns);
            if (self.connection.color_mode == .light) theme.applyLight(line.buffer()[0..line.len]);
        }
    }
    self.clearDisconnect();
    // Resize hands the old rows to the terminal. Reinserting a header
    // after the next keystroke would displace the draft a second time.
    if (self.tail_welcome_rows != 0 or (self.frame_offset != 0 and self.frame_welcome_rows != 0)) {
        self.welcome_enabled = false;
    }
    self.size = dimensions;
    self.exit_composer_shown = false;
    login_module.revokeCodexInput(self);
    self.codex_return_visible = false;
    self.frame_codex_return = false;
    self.entry_origin = null;
    self.vertical_column = null;
    self.tail_cursor_rows_up = 0;
    self.tail_composer_rows = 1;
    self.tail_task_rows = 0;
    self.tail_activity_extra = 0;
    // Reflow may have moved our rows: nothing is proven about the bottom or
    // about the rows we owned before this geometry change.
    self.tail_bottom = false;
    self.frame_bottom = false;
    self.tail_relative = false;
    self.frame_relative = false;
    self.tail_end_floor = 0;
    self.frame_end_floor = 0;
    self.tail_menu_extra = 0;
    self.frame_menu_extra = 0;
    self.tail_welcome_rows = 0;
    self.frame_welcome_rows = 0;
    self.displayed_permission = null;
    self.displayed_permission_choice = null;
    self.frame_permission_choice = null;
    settings_module.invalidateMenus(self);
    self.displayed_stop = null;
    self.frame_stop = null;
    if (self.stop_open) self.stop_generation +%= 1;
    self.frame_fresh = false;
    if (self.tail_snapshot) |*snapshot| snapshot.deinit();
    self.tail_snapshot = null;
    self.abandon_tail = self.abandon_tail or self.tail_height != 0 or self.frame_offset != 0;
    // Window titles own no screen cells. Keep the busy clock across size
    // changes, even if the next body update is waiting on a long response.
    const title = self.title;
    discardResizedFrame(self);
    if (self.busy and title.spinner != null) self.title = title;
    // Pending genuine input/content is ordinary work and draws once at the
    // new geometry; it is never dropped just because a resize shared its
    // turn. Otherwise only an animation pulse or repeated resize is pending:
    // stay inhibited until real input/content arrives. No timer, no repair
    // frame, no replay, and no CUD999/clear/fill is scheduled here.
    self.display_changed = changed or self.idleBreaksDrawable();
    self.resize_waiting = !self.display_changed;
    self.dirty = self.display_changed;
    self.resized_task_hash = null;
    if (self.resize_waiting and notices_module.taskAreaMounted(self) and self.size.rows > self.observed_tasks.height) {
        const window = TaskWindow.borrow(tui.taskView(self.connection.current()));
        const page = window.fit(self.size.rows -| self.task_reserved, self.task_top);
        self.resized_task_hash = window.visibleHash(page, self.size.columns -| 1, self.last_draw_ms, self.show_reasoning);
    }
}

pub fn discardFrameRecords(self: *Ui, records: []FrameRecord) void {
    for (records) |*entry| {
        if (self.record_index.get(entry.record_id)) |index| {
            const record = &self.records.items[index];
            if (record.stream_generation == entry.generation) {
                record.pending_output = false;
                record.pending_stream_rows = 0;
                record.discardPendingFlow();
                if (record.stream) |stream| {
                    stream.abort();
                    record.invalidate();
                }
            }
        }
        if (entry.flow_prefix) |*prefix| prefix.deinit();
        entry.flow_prefix = null;
    }
}

pub fn discardResizedFrame(self: *Ui) void {
    self.revokeResumeChoice();
    self.tool_views.finishPaint(self.allocator, false);
    self.batch_page = null;
    self.task_page_acked = false;
    self.frame_suggestion = null;
    self.displayed_suggestion = null;
    // Physical byte accounting, like the idle LFs below. An interrupted
    // natural frame no longer owns the old coordinates. Do not append a
    // second copy of a switch receipt whose last glyph was already sent.
    // No delivery proof, source retirement or geometry is granted.
    if (self.frame_divider) |cut| if (self.frame_offset >= cut.end) {
        if (self.record_index.get(cut.id)) |i| self.records.items[i].resume_divider = .printed;
    };
    self.frame_divider = null;
    // The abandoned frame may have delivered none, part, or all of its OSC.
    self.title = .{};
    self.frame_has_title = false;
    if (self.frame_idle_prefix_end != 0) {
        const sent = std.mem.count(u8, self.frame[0..@min(self.frame_offset, self.frame_idle_prefix_end)], "\n");
        self.idle_breaks -= @intCast(@min(sent, self.frame_idle_breaks));
    }
    // Controls only: release an interrupted sync/escape and restore cursor
    // visibility, but never move, erase, scroll or replay old-width content.
    if (self.frame_offset != 0) if (self.startup) |*line| {
        line.adjacent = false;
    };
    if (self.frame_offset != 0 or self.controlsPending())
        self.resize_rescue = terminal_module.neutralize_style ++ terminal_module.sync_end ++ "\x1b[?25h";
    self.pending_title = "";
    discardFrameRecords(self, self.frame_records);
    self.frame_records = &.{};
    if (self.frame_tail_snapshot) |*snapshot| snapshot.deinit();
    self.frame_tail_snapshot = null;
    if (self.frame_menu_history) |*history| history.deinit();
    self.frame_menu_history = null;
    if (self.frame_arena) |*arena| arena.deinit();
    self.frame_arena = null;
    self.frame = "";
    self.frame_offset = 0;
    self.frame_clear_end = 0;
    self.frame_sparse = false;
    self.frame_changed = false;
    self.frame_idle_breaks = 0;
    self.frame_idle_prefix_end = 0;
    if (self.idle_breaks == 0) self.idle_notice_barrier = false;
    self.frame_bottom = false;
    self.frame_relative = false;
    self.frame_end_floor = 0;
    self.frame_menu_extra = 0;
    self.frame_delivery_shown = false;
    self.frame_delivery_reasoning = false;
}

pub fn writeFrame(self: *Ui) !void {
    // Rendering/input handling can take time after the loop's first size
    // sample. Revalidate before writing any owned interface payload.
    resize(self, self.terminal.sizeOr(self.size));
    if (self.resize_rescue.len != 0) {
        const n = try self.terminal.write(self.resize_rescue);
        self.resize_rescue = self.resize_rescue[n..];
        if (self.resize_rescue.len != 0) return;
    }
    if (self.pending_title.len != 0) {
        const n = try self.terminal.write(self.pending_title);
        self.pending_title = self.pending_title[n..];
        if (self.pending_title.len == 0) self.title.written(self.clock_ms);
        return;
    }
    if (self.frame.len == 0) return;
    // Input and owner updates run between staging and the first write.
    // Replace an unstarted obsolete placeholder; never interrupt a partial frame.
    if (self.frame_offset == 0 and self.frame_suggestion != null and
        !std.meta.eql(self.frame_suggestion, self.suggestionFrame(self.connection.current())))
    {
        discardResizedFrame(self);
        self.requestDraw();
        return;
    }
    if (self.startup) |*line| {
        if (!try line.flush(self.terminal)) return;
        line.releaseWelcome(self.allocator); // Keep only geometry and the completed offset.
    }
    // A standalone BEL must never terminate a partially written title OSC.
    // Retire each byte on write, so a discarded or retried frame cannot ring twice.
    if (self.frame_offset == 0) {
        while (self.pending_bells != 0) {
            if (try self.terminal.write("\x07") == 0) return;
            self.pending_bells -= 1;
        }
    }
    if (p.stream_probe) |probe| probe.beginWrite();
    didWriteFrame(self, try self.terminal.write(self.frame[self.frame_offset..]));
}

pub fn didWriteFrame(self: *Ui, written: usize) void {
    if (written != 0) self.entry_origin = null;
    self.frame_offset += written;
    if (p.stream_probe) |probe| if (written != 0 and self.frame_offset == written) probe.didWrite();
    if (written != 0 and self.frame_offset != self.frame.len and self.natural_flow) {
        self.tail_bottom = false;
        self.tail_relative = false;
        self.tail_end_floor = 0;
        self.tail_menu_extra = 0;
        // Keep staged proof for this same frame's eventual full ACK;
        // resize() invalidates it separately, including resize ABA.
    }
    if (self.frame_offset == self.frame.len) finishFrame(self);
}

pub const frame_cache_limit = 64 * 1024;

pub fn takeFrameArena(self: *Ui) !std.heap.ArenaAllocator {
    if (self.frame_spare) |saved| {
        var spare = saved;
        self.frame_spare = null;
        // Reset may allocate when joining chunks. Keep this work in the
        // fallible draw path so an ACK never allocates scratch memory.
        if (std.meta.eql(spare.child_allocator, self.allocator)) {
            errdefer spare.deinit();
            if (!spare.reset(.retain_capacity)) return error.OutOfMemory;
            return spare;
        }
        spare.deinit();
    }
    return std.heap.ArenaAllocator.init(self.allocator);
}

pub fn finishFrame(self: *Ui) void {
    if (self.frame.len == 0 or self.frame_offset != self.frame.len) return;
    if (self.frame_has_title) self.title.written(self.clock_ms);
    self.resize_rows = 0;
    self.entry_origin = null;
    self.tool_views.finishPaint(self.allocator, self.frame_fresh);
    // Resize invalidation is sticky, even if the window returns to its old size.
    self.displayed_suggestion = if (self.frame_fresh) self.frame_suggestion else null;
    if (self.directory_browse_revision == self.staged_editor_revision and self.frame_fresh and
        self.size.rows >= 7 and self.size.columns >= 9 and self.directoryEditing()) self.directory_browse_revision = null;
    self.displayed_codex_generation = if (self.frame_fresh and self.codex_open and !self.codex_submitted) self.pending_codex_generation else null;
    self.codex_return_visible = self.frame_fresh and self.codex_quarantine and self.frame_codex_return;
    if (self.disconnect) |*d| d.shown = self.frame_fresh and d.staged;
    self.displayed_stop = if (self.frame_fresh) self.frame_stop else null;
    self.displayed_permission = if (self.frame_fresh) self.frame_permission else null;
    self.displayed_permission_choice = if (self.frame_fresh) self.frame_permission_choice else null;
    if (self.frame_fresh and self.frame_replaces_jobs) self.jobs_displaced = false;
    self.displayed_menu = if (self.frame_fresh) self.frame_menu else .{};
    if (self.model_picker) |*picker| {
        if (self.displayed_menu.model_epoch == self.model_epoch and self.displayed_menu.model_generation == picker.generation)
            picker.acknowledgeChoice()
        else
            picker.drawn_model_len = null;
    }
    self.displayed_resume_generation = if (self.frame_fresh) self.frame_resume_generation else null;
    self.tail_height = self.frame_height;
    self.tail_welcome_rows = if (self.frame_fresh) self.frame_welcome_rows else 0;
    if (self.startup) |*line| {
        if (!self.frame_fresh or line.frame_leaves_line) line.adjacent = false;
    }
    if (self.frame_fresh) self.tail_hint_hash = self.frame_hint_hash;
    self.tail_effort_hint = self.frame_fresh and self.frame_effort_hint;
    // Only a fresh, complete frame that fills the screen proves that its last
    // row is the physical bottom. Fractional/partial state never promotes.
    self.tail_bottom = self.frame_fresh and self.frame_bottom;
    self.tail_relative = self.frame_fresh and self.frame_relative;
    self.tail_end_floor = if (self.tail_relative) self.frame_end_floor else 0;
    self.tail_menu_extra = if (self.frame_fresh and self.tail_relative) self.frame_menu_extra else 0;
    self.tail_cursor_rows_up = if (self.frame_fresh) self.frame_cursor_rows_up else 0;
    self.tail_composer_rows = if (self.frame_fresh) self.frame_composer_rows else 1;
    self.tail_task_rows = if (self.frame_fresh) self.frame_task_rows else 0;
    self.tail_activity_extra = if (self.frame_fresh) self.frame_activity_extra else 0;
    if (!self.frame_fresh) self.batch_page = null;
    self.task_page_acked = self.frame_fresh and self.frame_task_rows != 0;
    self.tail_size = self.frame_size;
    var delivery_frame_valid = self.frame_fresh and self.frame_offset == self.frame.len;
    self.exit_composer_shown = delivery_frame_valid and self.frame_size.rows >= 7 and self.frame_size.columns >= 9;
    for (self.frame_records) |*entry| {
        defer if (entry.flow_prefix) |*prefix| prefix.deinit();
        const index = self.record_index.get(entry.record_id) orelse {
            delivery_frame_valid = false;
            continue;
        };
        const record = &self.records.items[index];
        if (record.stream_generation != entry.generation) {
            delivery_frame_valid = false;
            continue;
        }
        record.pending_output = false;
        record.pending_stream_rows = 0;
        if (!self.frame_fresh) {
            if (record.stream) |stream| {
                stream.abort();
                record.invalidate();
            }
            continue;
        }
        var committed = true;
        if (record.stream) |stream| {
            if (entry.stream_rows != 0 or entry.metadata_staged) {
                const before_base = stream.base;
                if (stream.commit(entry.stream_rows)) |done| {
                    const progressed = done != 0 or stream.base > before_base;
                    if (entry.metadata_staged and entry.stream_rows == 0 and stream.base > before_base)
                        record.delivery_visible = @max(record.delivery_visible, stream.base);
                    record.stream_written += done;
                    if (done != entry.stream_rows) {
                        committed = false;
                        self.setNotice(.warning, "Display commit incomplete; output retained");
                        self.requestDraw();
                    }
                    record.invalidate();
                    stream.releaseDrainedRender();
                    if (progressed and (stream.pendingBytes() != 0 or stream.hasMetadataProgress())) self.requestProgressDraw();
                } else |_| {
                    committed = false;
                    stream.abort();
                    record.invalidate();
                    self.setNotice(.warning, "Display commit failed; output retained");
                    self.requestDraw();
                }
            } else stream.releasePin();
            if (entry.output_candidate and !stream.isDrained()) {
                committed = false;
                // Waiting for more provider bytes is not progress; an append,
                // EOF or another independent state change requests its own draw.
            }
        }
        if (!committed) delivery_frame_valid = false;
        // Persist what this complete fresh frame actually displayed BEFORE
        // any later commit/frame can change the render. Prior proof stays.
        if (self.frame_fresh) {
            record.delivery_visible = @max(record.delivery_visible, entry.visible_source_end);
            // One preview slot: after its first real ACK give the next
            // queued notice a turn, even if the provider is still silent.
            if (record.preview == .background_completion and entry.visible_complete and !record.delivery_complete and !entry.output_candidate)
                self.requestProgressDraw();
            record.delivery_complete = record.delivery_complete or entry.visible_complete;
        }
        if (committed and entry.output_candidate) {
            record.output = true;
            // A metadata-only EOF is visible only after its fresh frame has
            // committed the pinned metadata and drained the body.
            record.delivery_complete = true;
            if (record.command_row and record.command_spans.items[0].outcome.needsAttention()) record.invalidate();
        }
        if (committed and entry.flow_change) {
            if (record.flow_prefix) |*prefix| prefix.deinit();
            record.flow_prefix = entry.flow_prefix;
            entry.flow_prefix = null;
            record.flow_match = if (entry.flow_layout_valid and record.cache != null) true else null;
        }
    }
    self.frame_records = &.{};
    if (!self.delivery_fault and self.frame_delivery_epoch == self.delivery_epoch and
        self.frame_delivery_sequence != 0)
    {
        delivery_module.promoteDeliveryFences(self, delivery_frame_valid);
        self.retryDeliveryAck();
    }
    if (self.frame_fresh and self.frame_spilled_stage and self.unenqueuedFenceCount() >= tui.delivery_fence_capacity) self.requestProgressDraw();
    self.frame_delivery_shown = false;
    self.frame_delivery_reasoning = false;
    if (self.frame_fresh and (self.frame_deferred_thinking or self.frame_expand_editor)) self.requestProgressDraw();
    if (self.tail_snapshot) |*snapshot| snapshot.deinit();
    self.tail_snapshot = null;
    self.tail_native = self.frame_fresh and self.frame_native_tail;
    if (self.frame_fresh) {
        self.tail_snapshot = self.frame_tail_snapshot;
    } else if (self.frame_tail_snapshot) |*snapshot| snapshot.deinit();
    self.frame_tail_snapshot = null;
    tail_frame.MenuHistory.finish(&self.menu_history, &self.frame_menu_history, self.frame_fresh);
    // Only a complete, current frame can return its scratch space.
    // Large output and credential entry must not live in the spare.
    if (self.frame_arena) |*arena| {
        if (self.frame_fresh and self.frame_cacheable and arena.queryCapacity() <= frame_cache_limit) {
            self.frame_spare = arena.*;
        } else arena.deinit();
    }
    self.frame_arena = null;
    self.idle_breaks -= self.frame_idle_breaks;
    if (self.frame_idle_breaks != 0) {
        self.compact_composer = self.frame_fresh and self.frame_height == 1 and !self.idle_notice_barrier;
        self.compact_hint_hash = self.frame_hint_hash;
        if (self.idle_breaks == 0) self.idle_notice_barrier = false;
        // Edits/menu state may have arrived after this frame was staged.
        self.requestDraw();
    }
    self.frame_idle_breaks = 0;
    self.frame_idle_prefix_end = 0;
    // Retain accepted line requests while a tiny window/modal cannot
    // advance them, without turning that retained work into a redraw loop.
    if (self.idleBreaksDrawable()) self.requestDraw();
    self.frame_changed = false;
    self.frame_sparse = false;
    self.frame_divider = null;
    self.frame = "";
    self.frame_offset = 0;
    self.resize_rescue = "";
}

/// Only an actual Ctrl-D exit with a completed, composer-sized frame has
/// a prompt to follow. Never draw one or ask the owner to refresh on exit.
pub fn exitQuota(self: *const Ui) ?@import("../../core/quota.zig").View {
    if (!self.ctrl_d_exit or !self.exit_composer_shown or self.frame_offset != 0 or self.controlsPending()) return null;
    return self.connection.current().quota;
}

/// A queued startup snapshot is not permission to paint a previously
/// unseen interface on the way out. Preserve drains for partial frames.
pub fn initialExitWithoutFrame(self: *const Ui) bool {
    return self.ctrl_d_exit and self.tail_size.rows == 0 and !self.abandon_tail and
        self.frame_offset == 0 and self.resize_rescue.len == 0;
}

/// Exit gets a bounded chance to publish the final canonical reply, never an infinite drain.
pub fn drainExit(self: *Ui) !void {
    if (initialExitWithoutFrame(self)) {
        if (self.startup) |*line| try line.drainStarted(self.io, self.terminal);
        return;
    }
    // Exit is a real end of input: finish retained bodies so their last
    // acknowledged rows can be published instead of waiting for more tokens.
    for (self.records.items) |*record| {
        if (record.stream) |stream| stream.finish() catch {};
    }
    const start = Io.Clock.awake.now(self.io);
    for (0..128) |_| {
        resize(self, self.terminal.sizeOr(self.size));
        if (self.controlsPending()) {
            try writeFrame(self);
            if (self.controlsPending()) {
                if (start.untilNow(self.io, .awake).toMilliseconds() >= 200) return;
                try self.terminal.wait(true, 2);
                continue;
            }
        }
        if (self.frame.len == 0) {
            if (!self.drawReady()) return;
            try self.draw();
            self.dirty = false;
        }
        try writeFrame(self);
        if (start.untilNow(self.io, .awake).toMilliseconds() >= 200) return;
        if (self.frame.len != 0) try self.terminal.wait(true, 2);
    }
}
