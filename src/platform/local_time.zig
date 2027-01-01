//! Local time on the host rendering the terminal.
extern "c" fn thin_local_minute(seconds: i64, out: *[17]u8) c_int;

/// YYYY-MM-DD HH:mm
pub const Minute = [16]u8;

pub fn minute(buffer: *[17]u8, seconds: i64) ?*const Minute {
    if (thin_local_minute(seconds, buffer) == 0) return null;
    return buffer[0..16];
}
