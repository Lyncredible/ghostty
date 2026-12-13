//! Running as administrator. Elevated and unelevated Ghosttys are
//! separate single instances (see `instanceClass`).
const std = @import("std");

const util = @import("util.zig");
const c = util.c;

/// Whether this process runs elevated (as administrator, with UAC). Only
/// for the main thread, which caches it.
pub fn isElevated() bool {
    const S = struct {
        var elevated: ?bool = null;
    };
    if (S.elevated == null) S.elevated = tokenElevated();
    return S.elevated.?;
}

fn tokenElevated() bool {
    var token: c.HANDLE = null;
    if (c.OpenProcessToken(c.GetCurrentProcess(), c.TOKEN_QUERY, &token) == 0) return false;
    defer _ = c.CloseHandle(token);
    var elevation: c.TOKEN_ELEVATION = .{ .TokenIsElevated = 0 };
    var size: c.DWORD = 0;
    if (c.GetTokenInformation(
        token,
        c.TokenElevation,
        &elevation,
        @sizeOf(c.TOKEN_ELEVATION),
        &size,
    ) == 0) return false;
    return elevation.TokenIsElevated != 0;
}

/// The single instance class for an app class: an elevated instance
/// has its own, so an elevated launch never hands its window to an
/// unelevated instance (whose shell would then run unelevated), and an
/// unelevated launch never tries to reach an elevated one (which Windows
/// wouldn't let it message).
pub fn instanceClass(buf: []u8, class: []const u8, elevated: bool) []const u8 {
    if (!elevated) return class;
    return std.fmt.bufPrint(buf, "{s}" ++ elevated_suffix, .{class}) catch class;
}

/// What marks an elevated instance's class.
pub const elevated_suffix = "-elevated";

test instanceClass {
    const testing = std.testing;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("ghostty", instanceClass(&buf, "ghostty", false));
    try testing.expectEqualStrings("ghostty-elevated", instanceClass(&buf, "ghostty", true));
}
