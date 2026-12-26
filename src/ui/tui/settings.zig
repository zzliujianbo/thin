//! Settings navigation, value editing and proxy configuration.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const requests_module = @import("requests.zig");
const core_config = @import("../../core/config.zig");
const input = @import("../input.zig");
const menu_frame = @import("../menu_frame.zig");
const notices = @import("../notice.zig");
const preference = @import("../../core/settings.zig");
const proxy_picker_module = @import("../proxy_picker.zig");
const settings_menu_module = @import("../settings_menu.zig");
const settings_model_module = @import("../settings_model_picker.zig");
const settings_value_module = @import("../settings_value_picker.zig");
const std = @import("std");
const text = @import("../text.zig");
const Connection = tui.Connection;
const Copy = notices.Copy;

pub const SettingsModelPicker = enum { none, image, suggestion };

pub fn openSettingsModel(self: *Ui, picker: SettingsModelPicker, state: Connection.State) void {
    borrowSettingsEditor(self, .{ .allocator = self.allocator });
    self.settings_model_picker = picker;
    self.settings_menu.clear();
    const selected_ref = switch (picker) {
        .none => unreachable,
        .image => if (state.image_enabled) state.image_model else null,
        .suggestion => state.suggestion_model,
    };
    self.settings_menu.selected = settings_model_module.indexOf(settingsFallback(self), settingsModels(self, state), state.model_providers, "", selected_ref);
    self.frame_menu.settings = .{};
    self.setNotice(.quiet, "Ready");
}
pub fn settingsModelOpen(self: *const Ui) bool {
    return self.settings_model_picker != .none;
}
/// Any settings child that borrows the editor as a bounded query.
pub fn settingsQueryOpen(self: *const Ui) bool {
    return settingsModelOpen(self) or self.proxy_open;
}
pub fn settingsModels(self: *const Ui, state: Connection.State) []const core_config.Model {
    return switch (self.settings_model_picker) {
        .none => unreachable,
        .image => state.image_models,
        .suggestion => state.suggestion_models,
    };
}
pub fn settingsFallback(self: *const Ui) settings_model_module.Fallback {
    return switch (self.settings_model_picker) {
        .none => unreachable,
        .image => .off,
        .suggestion => .current_task,
    };
}
pub fn dropSettingsDraft(self: *Ui) void {
    if (self.settings_draft) |*draft| {
        draft.clear();
        std.crypto.secureZero(u8, draft.bytes.allocatedSlice());
        draft.deinit();
    }
    self.settings_draft = null;
}
pub fn invalidateMenus(self: *Ui) void {
    self.displayed_menu = .{};
    self.frame_menu = .{};
}

fn invalidateSettings(self: *Ui) void {
    self.displayed_menu.settings = .{};
    self.frame_menu.settings = .{};
}

// Consume once, including failed saves. Ignore the rest of this read so
// the next choice always requires a fresh, fully delivered frame.
fn takeSettingsChoice(self: *Ui) ?Ui.SettingsFrame {
    const shown = self.displayed_menu.settings;
    if (!self.settingsIdle() or self.frame.len != 0 or shown.generation != self.settings_menu.generation) return null;
    self.settings_menu.generation +%= 1;
    invalidateSettings(self);
    self.parser.stop_feed = true;
    return shown;
}

fn anyProxyOpen(self: *const Ui) bool {
    return self.proxy_open or self.proxy_sub_open or self.proxy_address_open;
}
fn borrowSettingsEditor(self: *Ui, next: input.Editor) void {
    std.debug.assert(self.settings_draft == null);
    self.settings_draft = self.editor;
    self.editor = next;
    self.editor_pasted = false;
}
pub fn beginProxyPicker(self: *Ui) void {
    borrowSettingsEditor(self, .{ .allocator = self.allocator });
    self.proxy_open = true;
    self.proxy_sub_open = true;
    self.proxy_address_open = false;
    self.settings_menu.clear();
    self.settings_menu.selected = 0;
    invalidateSettings(self);
    self.parser.stop_feed = true;
}
/// Prefill is committed only after its buffer exists, so a failed open can
/// neither leak nor drop the parent draft. The current endpoint is never
/// rewritten by the UI; the owner publishes what it saved.
fn beginProxyAddress(self: *Ui, state: Connection.State) !void {
    var buffer: [settings_menu_module.endpoint_buffer_bytes]u8 = undefined;
    const current = tui.endpointText(&buffer, state);
    var next: input.Editor = .{ .allocator = self.allocator };
    errdefer next.deinit();
    try next.bytes.ensureTotalCapacity(self.allocator, current.len);
    next.bytes.appendSliceAssumeCapacity(current);
    next.cursor = current.len;
    self.dropHistoryDraft();
    self.vertical_column = null;
    self.input_history.index = null;
    borrowSettingsEditor(self, next);
    self.proxy_open = false;
    self.proxy_sub_open = true;
    self.proxy_address_open = true;
    self.settings_menu.clear();
    self.settings_menu.selected = 0;
    invalidateSettings(self);
    self.parser.stop_feed = true;
    self.setNotice(.settings_hint, "Address");
}
fn restoreSettingsEditor(self: *Ui) void {
    const draft = self.settings_draft orelse return;
    self.dropHistoryDraft();
    self.vertical_column = null;
    self.input_history.index = null;
    std.crypto.secureZero(u8, self.editor.bytes.allocatedSlice());
    self.editor.clear();
    self.editor.deinit();
    self.editor = draft;
    self.settings_draft = null;
    self.editor_pasted = false;
}
pub fn closeSettingsMenu(self: *Ui) void {
    restoreSettingsEditor(self);
    self.settings_open = false;
    self.display_open = false;
    self.settings_model_picker = .none;
    self.proxy_open = false;
    self.proxy_sub_open = false;
    self.proxy_address_open = false;
    self.settings_value_picker = null;
    self.settings_menu.clear();
    invalidateSettings(self);
    self.parser.stop_feed = true;
}
pub fn openSettingsMenu(self: *Ui) void {
    self.closeModelPicker();
    self.closeProviderPicker();
    self.closeCommandMenu();
    closeSettingsMenu(self);
    self.settings_menu.selected = 0;
    self.settings_open = true;
    self.parser.stop_feed = true;
    self.setNotice(.quiet, "Ready");
}
pub fn backToSettings(self: *Ui) void {
    const parent: usize = switch (self.settings_model_picker) {
        .image => 3,
        .suggestion => 5,
        .none => if (anyProxyOpen(self)) 4 else 0,
    };
    closeSettingsMenu(self);
    self.settings_open = true;
    self.settings_menu.selected = parent;
    self.setNotice(.quiet, "Ready");
}
pub const settingsValueTitle = menu_frame.settingsValueTitle;
pub fn openSettingsValue(self: *Ui, key_: preference.Key, state: Connection.State) void {
    const current: ?u32 = switch (key_) {
        .compaction_enabled => @intFromBool(state.limits.compaction_enabled),
        .command_timeout_ms => state.limits.command_timeout_ms,
        .request_timeout_ms => state.limits.request_timeout_ms,
        .show_reported_usage => return,
    };
    self.settings_return_selected = self.settings_menu.selected;
    self.settings_value_picker = settings_value_module.Picker.init(key_, current, state.limits);
    self.settings_menu.clear();
    self.settings_menu.selected = 0;
    for (0..self.settings_value_picker.?.count()) |index| {
        const value = self.settings_value_picker.?.chosen(index) catch continue;
        if (value == current) {
            self.settings_menu.selected = index;
            break;
        }
    }
    invalidateSettings(self);
    self.parser.stop_feed = true;
    self.setNotice(.settings_title, settingsValueTitle(key_));
}
pub fn backFromSettingsValue(self: *Ui) void {
    self.settings_value_picker = null;
    self.settings_menu.clear();
    self.settings_menu.selected = self.settings_return_selected;
    invalidateSettings(self);
    self.parser.stop_feed = true;
    self.setNotice(.quiet, "Ready");
}
fn savePreference(self: *Ui, key_: preference.Key, value: ?u32) bool {
    self.bridge.reset() catch {
        self.setNotice(.warning, Copy.settings_sync);
        return false;
    };
    const save = self.connection.preference_fn orelse {
        self.setNotice(.warning, "Global settings unavailable; changes disabled");
        return false;
    };
    if (self.connection.async_actions != null) {
        _ = self.beginAsync(.{ .preference = .{ .key = key_, .value = value } }, .preference);
        return false;
    }
    save(self.connection.context, key_, value) catch |err| {
        requests_module.settingsSaveFailure(self, err);
        return false;
    };
    self.display.context = self.connection.current().initial_context;
    self.frame_menu.settings = .{};
    self.publishNotice("Settings saved");
    return true;
}
fn settingsValueKey(self: *Ui, event_: input.Event) !void {
    const picker = &self.settings_value_picker.?;
    if (event_ == .left or event_ == .escape or event_ == .cancel) {
        if (picker.editing) {
            picker.editing = false;
            picker.clear();
            self.settings_menu.clear();
            invalidateSettings(self);
            self.parser.stop_feed = true;
            self.setNotice(.quiet, "Ready");
        } else backFromSettingsValue(self);
        return;
    }
    switch (event_) {
        .paste_start => self.settings_menu.generation +%= 1,
        .text => |value| {
            if (picker.editing) {
                if (picker.append(value.value)) {
                    self.setNotice(.settings_title, settingsValueTitle(picker.key));
                } else {
                    if (value.pasted) picker.paste_lossy = true;
                    self.setNotice(.warning, "Use positive seconds with up to three decimal places");
                }
                self.settings_menu.generation +%= 1;
            }
        },
        .backspace, .delete, .clear, .kill_start, .kill_end => if (picker.editing) {
            if (event_ == .backspace or event_ == .delete) picker.backspace() else picker.clear();
            self.settings_menu.generation +%= 1;
        },
        .up, .down => if (!picker.editing) self.settings_menu.move(event_ == .down, picker.count()),
        .enter => {
            _ = takeSettingsChoice(self) orelse return;
            if (!self.connection.current().global_settings_available) {
                self.setNotice(.warning, "Global settings unavailable; changes disabled");
                return;
            }
            if (picker.editing) {
                const selected = picker.submitCustom() catch {
                    self.setNotice(.warning, "Invalid value; previous setting kept");
                    return;
                };
                self.settings_menu.clear();
                self.settings_menu.selected = selected;
                self.frame_menu.settings = .{};
                self.setNotice(.settings_hint, "Review the value. Press Enter to save.");
                return;
            }
            if (picker.isCustom(self.settings_menu.selected)) {
                picker.beginCustom();
                self.settings_menu.clear();
                self.frame_menu.settings = .{};
                self.setNotice(.settings_hint, "Enter seconds with up to three decimal places");
                return;
            }
            const value = picker.chosen(self.settings_menu.selected) catch {
                self.setNotice(.warning, "Invalid value; previous setting kept");
                return;
            };
            if (savePreference(self, picker.key, value)) backFromSettingsValue(self);
        },
        else => {},
    }
}
/// The main editor is exclusively a bounded child query while a settings
/// model picker is open. Revoke before allocating: an insertion OOM cannot
/// retain the old ACK.
fn settingsQueryChanged(self: *Ui) void {
    self.settings_menu.selected = 0;
    self.settings_menu.generation +%= 1;
    invalidateSettings(self);
}

fn proxyAddressChanged(self: *Ui) void {
    self.settings_menu.generation +%= 1;
    invalidateSettings(self);
}
pub fn addressFits(self: *const Ui, columns: usize) bool {
    return text.width("Address> ") + text.width(self.editor.bytes.items) <= columns;
}
/// Back from a proxy child lands on the row that owned it; the Settings
/// root and its draft are untouched.
pub fn backToProxySubmenu(self: *Ui, selected: usize) void {
    restoreSettingsEditor(self);
    self.proxy_open = false;
    self.proxy_address_open = false;
    self.proxy_sub_open = true;
    self.settings_menu.clear();
    self.settings_menu.selected = selected;
    invalidateSettings(self);
    self.parser.stop_feed = true;
    self.setNotice(.quiet, "Ready");
}
fn openProxyAddress(self: *Ui) void {
    beginProxyAddress(self, self.connection.current()) catch {
        self.setNotice(.warning, "Out of memory; address editor not opened");
    };
}
pub fn proxyAddressNotice(cleared: bool) []const u8 {
    return if (cleared) "Cleared proxy override; new sessions use system settings" else "Saved proxy address; main route applies in a new session";
}

/// Empty input removes the proxy override through the same owner callback. The UI
/// never mutates its own endpoint: a failed save keeps the old value.
pub fn saveProxyAddress(self: *Ui, state: Connection.State) void {
    if (!state.global_settings_available) {
        self.setNotice(.warning, "Global settings unavailable; changes disabled");
        return;
    }
    const raw = std.mem.trim(u8, self.editor.bytes.items, " \t");
    const invalid_address = "Invalid proxy address; use host:port, [IPv6]:port, or clear for system settings";
    const parsed = core_config.parseProxyEndpoint(raw) catch {
        self.setNotice(.warning, invalid_address);
        return;
    };
    const save = self.connection.proxy_address_fn orelse {
        self.setNotice(.warning, "Global settings unavailable; changes disabled");
        return;
    };
    var buffer: [settings_menu_module.endpoint_buffer_bytes]u8 = undefined;
    const value: []const u8 = if (parsed) |endpoint| blk: {
        if (endpoint.address.len == 0 or endpoint.port == 0) {
            self.setNotice(.warning, invalid_address);
            return;
        }
        if (std.mem.findScalar(u8, endpoint.address, ':') != null)
            break :blk std.fmt.bufPrint(&buffer, "[{s}]:{d}", .{ endpoint.address, endpoint.port }) catch {
                self.setNotice(.warning, invalid_address);
                return;
            };
        break :blk std.fmt.bufPrint(&buffer, "{s}:{d}", .{ endpoint.address, endpoint.port }) catch {
            self.setNotice(.warning, invalid_address);
            return;
        };
    } else "";
    self.bridge.reset() catch {
        self.setNotice(.warning, Copy.settings_sync);
        return;
    };
    if (self.connection.async_actions != null) {
        _ = self.beginAsync(.{ .proxy_address = value }, .proxy_address);
        return;
    }
    save(self.connection.context, value) catch |err| {
        requests_module.settingsSaveFailure(self, err);
        return;
    };
    // The owner publishes; then the submenu shows the saved endpoint.
    self.display.context = self.connection.current().initial_context;
    backToProxySubmenu(self, 0);
    self.publishNotice(proxyAddressNotice(parsed == null));
}
fn proxySubKey(self: *Ui, event_: input.Event) !void {
    switch (event_) {
        .escape, .cancel, .left => backToSettings(self),
        .up, .down => self.settings_menu.move(event_ == .down, settings_menu_module.proxy_labels.len),
        .paste_start => self.settings_menu.generation +%= 1,
        .enter => {
            _ = takeSettingsChoice(self) orelse return;
            const state = self.connection.current();
            if (!state.global_settings_available) {
                self.setNotice(.warning, "Global settings unavailable; changes disabled");
                return;
            }
            if (self.settings_menu.selected == 0) {
                openProxyAddress(self);
                return;
            }
            beginProxyPicker(self);
            self.setNotice(.quiet, "Ready"); // The picker renders its own endpoint guidance.
        },
        else => {},
    }
}
fn proxyAddressKey(self: *Ui, event_: input.Event) !void {
    switch (event_) {
        .escape, .cancel => backToProxySubmenu(self, 0),
        // Left is a cursor move while text remains; at the raw origin it
        // cancels without writing, matching the Custom value editor.
        .left => {
            if (self.editor.cursor == 0) {
                backToProxySubmenu(self, 0);
                return;
            }
            proxyAddressChanged(self);
            self.editor.left();
        },
        .right => {
            proxyAddressChanged(self);
            self.editor.right();
        },
        .home => {
            proxyAddressChanged(self);
            self.editor.cursor = 0;
        },
        .end => {
            proxyAddressChanged(self);
            self.editor.cursor = self.editor.bytes.items.len;
        },
        .paste_start => {
            proxyAddressChanged(self);
            self.setNotice(.settings_hint, Copy.review_address);
        },
        .text => |value| {
            proxyAddressChanged(self);
            if (value.value.len > core_config.max_proxy_endpoint_bytes -| self.editor.bytes.items.len) {
                if (value.pasted) self.editor.paste_lossy = true;
                self.setNotice(.warning, "Address limit: 320 bytes");
                return;
            }
            _ = try self.editor.insert(value.value);
            if (value.pasted) self.setNotice(.settings_hint, Copy.review_address);
        },
        .backspace, .delete, .clear, .kill_start, .kill_end => {
            proxyAddressChanged(self);
            switch (event_) {
                .backspace => self.editor.backspace(),
                .delete => self.editor.delete(),
                .clear, .kill_start => self.wipeEditor(),
                .kill_end => self.editor.killEnd(),
                else => unreachable,
            }
        },
        .enter => {
            if (!self.settingsIdle() or self.frame.len != 0) return;
            // Visible state authorizes the save: text that cannot be shown
            // in full is refused with a reason instead of failing silently.
            if (self.editor.bytes.items.len > core_config.max_proxy_endpoint_bytes or !addressFits(self, self.size.columns -| 1)) {
                proxyAddressChanged(self);
                self.parser.stop_feed = true;
                self.setNotice(.warning, Copy.widen_address);
                return;
            }
            if (self.displayed_menu.settings.generation != self.settings_menu.generation) return;
            // Consume the acknowledgement before any attempt; a repeated
            // Enter in the same read batch cannot save twice.
            proxyAddressChanged(self);
            self.parser.stop_feed = true;
            saveProxyAddress(self, self.connection.current());
        },
        else => {},
    }
}
/// One acknowledged Enter toggles exactly one exact model. The owner saves
/// and republishes, so failed saves leave the checkbox and configuration
/// unchanged. Never derive a proxy address here.
fn toggleProxy(self: *Ui, acknowledged: ?proxy_picker_module.Fingerprint, state: Connection.State) !void {
    const previous = acknowledged orelse return;
    const current = proxy_picker_module.fingerprint(state.models, state.model_providers, state.proxy_models, state.proxy_configured, state.proxy_address, state.proxy_port) orelse return;
    if (!std.mem.eql(u8, &previous, &current)) return;
    if (!state.global_settings_available) {
        self.setNotice(.warning, "Global settings unavailable; changes disabled");
        return;
    }
    if (!state.proxy_configured) return;
    const name = proxy_picker_module.candidate(state.models, state.model_providers, self.editor.bytes.items, self.settings_menu.selected) orelse return;
    const save = self.connection.proxy_fn orelse {
        self.setNotice(.warning, "Global settings unavailable; changes disabled");
        return;
    };
    self.bridge.reset() catch {
        self.setNotice(.warning, Copy.settings_sync);
        return;
    };
    if (self.connection.async_actions != null) {
        _ = self.beginAsync(.{ .proxy = .{ .model = name, .enabled = !proxy_picker_module.isSelected(state.proxy_models, name) } }, .proxy);
        return;
    }
    save(self.connection.context, name, !proxy_picker_module.isSelected(state.proxy_models, name)) catch |err| {
        requests_module.settingsSaveFailure(self, err);
        return;
    };
    // The owner publishes; the UI never rewrites its own selected copy.
    self.display.context = self.connection.current().initial_context;
    self.frame_menu.settings = .{};
    self.publishNotice("Saved proxy models; main route applies in a new session");
}
pub const invalid_menu_paste_hint = "Incomplete paste. Ctrl+U to reset.";
pub const MenuPasteField = struct {
    id: *?u64,
    lossy: *bool,

    pub fn of(field: anytype) MenuPasteField {
        return .{ .id = &field.terminal_paste_id, .lossy = &field.paste_lossy };
    }
};
pub fn settingsPasteField(self: *Ui) ?MenuPasteField {
    if (self.settings_value_picker) |*picker| return if (picker.editing) MenuPasteField.of(picker) else null;
    return if (settingsQueryOpen(self) or self.proxy_address_open) MenuPasteField.of(&self.editor) else null;
}
/// Only the public field that saw the opening marker can accept its text.
/// All other events in this paste (including the terminator-read suffix)
/// are inert; the next independent key uses normal frame authority.
pub fn menuInputAllowed(self: *const Ui, event_: input.Event, field: ?MenuPasteField) bool {
    if (event_ == .paste_start) {
        if (field) |f| f.id.* = self.parser.paste_id;
        return true;
    }
    if (self.parser.pasted) {
        const f = field orelse return false;
        if (f.id.* != self.parser.paste_id) return false;
        if (event_ == .invalid_input) f.lossy.* = true;
        return event_ == .text and event_.text.pasted;
    }
    if (self.parser.batch_paste or (event_ == .text and event_.text.pasted)) return false;
    return event_ != .enter or field == null or !field.?.lossy.*;
}
pub fn settingsKey(self: *Ui, event_: input.Event) !void {
    if (self.normalAsyncPending() and event_ != .escape and event_ != .cancel and event_ != .left) return;
    if (!menuInputAllowed(self, event_, settingsPasteField(self))) return;
    if (self.display_open) {
        const preferences = @import("../display_preferences.zig");
        switch (event_) {
            .escape, .cancel => closeSettingsMenu(self),
            .left => {
                self.display_open = false;
                self.settings_menu.selected = settings_menu_module.display_index;
                self.settings_menu.clear();
                invalidateSettings(self);
                self.setNotice(.quiet, "Ready");
            },
            .up, .down => self.settings_menu.move(event_ == .down, preferences.count),
            .enter => {
                _ = takeSettingsChoice(self) orelse return;
                const index = self.settings_menu.selected;
                const home = self.connection.home_dir orelse return self.setNotice(.warning, "HOME unavailable");
                var next = self.connection.display;
                next.toggle(index);
                preferences.save(self.allocator, self.io, home, index, next) catch return self.setNotice(.warning, "Cannot save ~/.thin/display.json");
                self.connection.display = next;
                self.connection.color_mode = if (next.light) .light else .dark;
                self.connection.completion_bell = next.bell;
                if (index == 3) self.show_reasoning = next.reasoning;
                self.setNotice(.hint, if (next.chinese) "显示偏好已保存" else "Display preferences saved");
            },
            else => {},
        }
        self.requestDraw();
        return;
    }
    if (self.settings_value_picker != null) return settingsValueKey(self, event_);
    if (self.proxy_address_open) return proxyAddressKey(self, event_);
    if (self.proxy_open and (event_ == .left or event_ == .escape or event_ == .cancel)) {
        backToProxySubmenu(self, 1);
        return;
    }
    // The active models picker keeps the parent marker for its breadcrumb,
    // so it must not intercept its own query, navigation or Enter.
    if (self.proxy_sub_open and !self.proxy_open) return proxySubKey(self, event_);
    if (settingsModelOpen(self) and (event_ == .left or event_ == .escape or event_ == .cancel)) {
        backToSettings(self);
        return;
    }
    switch (event_) {
        .escape, .cancel => closeSettingsMenu(self),
        .left => try self.backToCommands(.settings),
        .paste_start => self.settings_menu.generation +%= 1,
        .text => |value| {
            if (settingsQueryOpen(self)) {
                settingsQueryChanged(self);
                if (value.value.len <= 256 -| self.editor.bytes.items.len) {
                    _ = try self.editor.insert(value.value);
                } else {
                    if (value.pasted) self.editor.paste_lossy = true;
                    self.setNotice(.warning, "Search limit: 256 bytes");
                }
            }
        },
        .backspace, .delete, .clear, .kill_start, .kill_end => if (settingsQueryOpen(self)) {
            settingsQueryChanged(self);
            switch (event_) {
                .backspace => self.editor.backspace(),
                .delete => self.editor.delete(),
                .clear, .kill_start => self.wipeEditor(),
                .kill_end => self.editor.killEnd(),
                else => unreachable,
            }
        },
        .right => if (settingsQueryOpen(self)) {
            self.editor.right();
        },
        .home => if (settingsQueryOpen(self)) {
            self.editor.cursor = 0;
        },
        .end => if (settingsQueryOpen(self)) {
            self.editor.cursor = self.editor.bytes.items.len;
        },
        .up, .down => {
            const state = self.connection.current();
            const total: usize = if (self.proxy_open)
                proxy_picker_module.count(state.models, state.model_providers, self.editor.bytes.items)
            else if (settingsModelOpen(self))
                settings_model_module.count(settingsFallback(self), settingsModels(self, state), state.model_providers, self.editor.bytes.items)
            else
                settings_menu_module.labels.len;
            self.settings_menu.move(event_ == .down, total);
        },
        .enter => {
            const shown = takeSettingsChoice(self) orelse return;
            const state = self.connection.current();
            if (self.proxy_open) return toggleProxy(self, shown.proxy, state);
            if (settingsModelOpen(self)) {
                const previous = shown.picker orelse return;
                const current = settings_model_module.fingerprint(settingsModels(self, state), state.model_providers) orelse return;
                if (!std.mem.eql(u8, &previous, &current)) return;
            }
            if (!settingsQueryOpen(self) and self.settings_menu.selected == settings_menu_module.display_index) {
                self.display_open = true;
                self.settings_menu.selected = 0;
                self.setNotice(.quiet, "Ready");
                return;
            }
            if (!state.global_settings_available) {
                self.setNotice(.warning, "Global settings unavailable; changes disabled");
                return;
            }
            if (!settingsQueryOpen(self) and (self.settings_menu.selected == 3 or self.settings_menu.selected == 5)) {
                openSettingsModel(self, if (self.settings_menu.selected == 3) .image else .suggestion, state);
                return;
            }
            if (!settingsQueryOpen(self) and self.settings_menu.selected == 4) {
                backToProxySubmenu(self, 0);
                return;
            }
            if (!settingsQueryOpen(self)) {
                if (settings_menu_module.preferenceKey(self.settings_menu.selected)) |key_| {
                    if (key_ == .compaction_enabled) {
                        _ = savePreference(self, key_, @intFromBool(!state.limits.compaction_enabled));
                    } else openSettingsValue(self, key_, state);
                }
                return;
            }
            self.bridge.reset() catch {
                self.setNotice(.warning, Copy.settings_sync);
                return;
            };
            const is_suggestion = self.settings_model_picker == .suggestion;
            const save = (if (is_suggestion) self.connection.suggestion_model_fn else self.connection.image_fn) orelse {
                self.setNotice(.warning, "Global settings unavailable; changes disabled");
                return;
            };
            const selected = settings_model_module.choice(settingsFallback(self), settingsModels(self, state), state.model_providers, self.editor.bytes.items, self.settings_menu.selected) orelse return;
            if (self.connection.async_actions != null) {
                _ = if (is_suggestion) self.beginAsync(.{ .suggestion_model = selected }, .suggestion_model) else self.beginAsync(.{ .image = selected }, .image);
                return;
            }
            save(self.connection.context, selected) catch |err| {
                requests_module.settingsSaveFailure(self, err);
                return;
            };
            backToSettings(self);
            // Owner publishes, UI never speculates or mutates the snapshot.
            // Schema rewrites may explicitly invalidate context.
            const updated = self.connection.current();
            self.display.context = updated.initial_context;
            self.frame_menu.settings = .{};
            self.setNotice(.quiet, "Ready");
        },
        else => {},
    }
}
