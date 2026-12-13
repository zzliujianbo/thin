//! Choose one settings menu and compute its visible rows and confirmation eligibility.
const std = @import("std");
const core_config = @import("../core/config.zig");
const picker_module = @import("model_picker.zig");
const settings_menu_module = @import("settings_menu.zig");
const settings_model_module = @import("settings_model_picker.zig");
const proxy_picker_module = @import("proxy_picker.zig");
const preference = @import("../core/settings.zig");
const settings_value_module = @import("settings_value_picker.zig");
const text = @import("text.zig");

pub const Settings = union(enum) {
    root: void,
    value: settings_value_module.Picker,
    proxy: struct { models: []const core_config.Model, selected: []const []const u8 },
    proxy_menu: void,
    model: struct { fallback: settings_model_module.Fallback, models: []const core_config.Model },

    pub fn rows(self: Settings, a: std.mem.Allocator, menu: settings_menu_module.Menu, snapshot: settings_menu_module.Snapshot, providers: []const picker_module.Provider, query: []const u8, lossy: bool, cols: usize, limit: usize) !settings_menu_module.Rows {
        var result = switch (self) {
            .root => try settings_menu_module.rows(a, menu, snapshot, cols, limit),
            .value => |picker| try settings_value_module.rows(a, menu, picker, cols, limit),
            .proxy => |proxy| try proxy_picker_module.rows(a, menu, proxy.models, providers, proxy.selected, snapshot.proxy_configured, snapshot.proxy_address, snapshot.proxy_port, query, cols, limit),
            .proxy_menu => try settings_menu_module.proxyRows(a, menu, snapshot, cols, limit),
            .model => |model| try settings_model_module.rows(a, menu, model.fallback, model.models, providers, query, cols, limit),
        };
        if (self == .value and text.width(settingsValueTitle(self.value.key)) > cols) result.can_confirm = false;
        if (lossy) result.can_confirm = false;
        return result;
    }
};

pub fn settingsValueTitle(key_: preference.Key) []const u8 {
    return switch (key_) {
        .compaction_enabled => "Auto compaction",
        .command_timeout_ms => "Command timeout (s)",
        .request_timeout_ms => "Model request timeout (s)",
        .show_reported_usage => unreachable, // Legacy preference; no menu entry.
    };
}
