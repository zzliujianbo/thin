//! Fixed-size value crossing the worker join and the session snapshot boundary.
//! Contains only validated topic names and counters, never prompts or bodies.
pub const Report = struct {
    generation: u64 = 0,
    count: u8 = 0,
    tokens: u16 = 0,
    elapsed_ms: u32 = 0,
    unavailable: bool = false,
    names: [6 * 65]u8 = @splat(0),
    len: u16 = 0,

    pub fn add(self: *Report, key: []const u8) void {
        if (key.len > 64 or self.count >= 6) return;
        if (self.len != 0) {
            self.names[self.len] = ' ';
            self.len += 1;
        }
        @memcpy(self.names[self.len..][0..key.len], key);
        self.len += @intCast(key.len);
        self.count += 1;
    }

    pub fn topics(self: *const Report) []const u8 {
        return self.names[0..self.len];
    }
};
