//! Session-owned model-directory refresh event. No display strings cross IPC.
pub const Origin = enum { manual, login, automatic };
pub const Phase = enum { started, waiting_official, waiting_public, finished };
pub const Result = enum {
    pending,
    official_updated,
    public_updated,
    official_failed,
    public_failed,
    partly_refreshed,
    official_only,
    cache_failed,
    display_failed,
    login_failed,

    pub fn success(self: Result) bool {
        return self == .official_updated or self == .public_updated;
    }
};

pub const Event = struct {
    generation: u64 = 0, // no refresh in this owner yet
    revision: u64 = 0,
    origin: Origin = .automatic,
    phase: Phase = .started,
    result: Result = .pending,

    pub fn begin(previous: Event, origin: Origin) Event {
        return .{ .generation = previous.generation + 1, .revision = 1, .origin = origin };
    }

    pub fn publish(self: *Event, phase: Phase, result: Result) void {
        self.revision += 1;
        self.phase = phase;
        self.result = result;
    }

    pub fn newer(self: Event, prior: Event) bool {
        return self.generation > prior.generation or (self.generation == prior.generation and self.revision > prior.revision);
    }

    pub fn valid(self: Event) bool {
        if (self.generation == 0 or self.revision == 0) return false;
        return switch (self.phase) {
            .started => self.result == .pending, // A joined official slot may restart after login.
            .waiting_official => self.revision > 1 and switch (self.result) {
                .public_updated, .public_failed, .cache_failed, .display_failed, .login_failed => true,
                else => false,
            },
            .waiting_public => self.revision > 1 and switch (self.result) {
                .official_updated, .official_failed, .cache_failed, .display_failed, .login_failed => true,
                else => false,
            },
            .finished => self.revision > 1 and self.result != .pending,
        };
    }

    pub fn message(self: Event) []const u8 {
        return switch (self.result) {
            .pending => "Refreshing official model metadata...",
            .official_updated => if (self.phase == .waiting_public) "Official metadata updated; models.dev refresh still running" else "Official model list refreshed",
            .public_updated => if (self.phase == .waiting_official) "models.dev updated; official metadata refresh still running" else "models.dev metadata refreshed",
            .official_failed => if (self.phase == .waiting_public) "Official metadata failed or became stale; models.dev refresh still running" else "Official metadata refresh failed; cached/default values kept",
            .public_failed => if (self.phase == .waiting_official) "models.dev refresh failed; official metadata refresh still running" else "models.dev metadata refresh failed; cached/default values kept",
            .partly_refreshed => "Official metadata partly refreshed; failed sources kept cached/default values",
            .official_only => "Model list updated. Extra data from models.dev could not be refreshed.",
            .cache_failed => "Metadata cache could not be saved; previous values kept",
            .display_failed => "Metadata display could not be updated; previous values kept",
            .login_failed => "Login saved. Refresh failed. Showing the previous model list.",
        };
    }
};
