//! Global logical preference is configuration, not evidence of wire capability.

const cfg = @import("../core/config.zig");
const thinking = @import("../core/thinking.zig");
const Effort = @import("../presentation/activity.zig").ReasoningEffort;

pub fn preference(config: cfg.Config) ?Effort {
    if (config.registry) |registry| if (registry.reasoning_effort) |name|
        return Effort.fromName(name);
    const configured = Effort.fromName(config.model.reasoning_effort);
    // A fixed custom wire option is not a logical default to reinterpret.
    if (configured == .unknown) return null;
    return if (configured.name() != null) configured else thinking.default_level;
}

const SettingsNotice = @import("../presentation/settings_notice.zig");

pub fn apply(config: *cfg.Config, wanted: ?Effort, global_preference: bool) ?SettingsNotice {
    const cap = thinking.resolve(config.provider.base_url, config.model.name, config.model.reasoning);
    if (wanted) |level| {
        if (!cap.known) {
            // Never send a global logical preference as an unsupported raw wire
            // option. Existing fixed model options remain when no override exists.
            if (global_preference) config.model.reasoning_effort = null;
            return .init(.capability_pending, "Thinking setting not applied. Supported levels unknown.");
        }
        config.model.reasoning_effort = cap.effective(level.name());
        return selectionNotice(level, config.model.reasoning_effort);
    } else config.model.reasoning_effort = cap.effective(config.model.reasoning_effort);
    return null;
}

/// Known capabilities can produce feedback for the controller that selected the model.
pub fn selectionNotice(saved: Effort, effective: ?[]const u8) ?SettingsNotice {
    if (Effort.fromName(effective) == saved) return null;
    return .{
        .kind = .warning,
        .text = if (saved == .off)
            "Thinking off unsupported by this model"
        else
            "Saved thinking level adjusted for this model; preference unchanged",
        .controller_only = true,
    };
}

pub fn applyConfigured(config: *cfg.Config) ?SettingsNotice {
    const global = if (config.registry) |registry| registry.reasoning_effort != null else false;
    return apply(config, preference(config.*), global);
}
