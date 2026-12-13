//! Running as administrator. Windows can't show an elevated program in a
//! window of an unelevated one (and Ghostty's windows are its terminals'
//! windows), so a shell run as administrator opens in a new, elevated
//! Ghostty instance, as Windows Terminal does. Elevated and unelevated
//! instances are separate single instances (see `instanceClass`).
const std = @import("std");
const Allocator = std.mem.Allocator;

const configpkg = @import("../../config.zig");
const internal_os = @import("../../os/main.zig");

const util = @import("util.zig");
const c = util.c;

const log = std.log.scoped(.win32);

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

/// Prefix for an elevated window's title when the title doesn't already
/// start with one (elevated cmd and Windows PowerShell add their own).
pub fn titlePrefix(title: []const u8, elevated: bool) []const u8 {
    if (!elevated) return "";
    if (std.ascii.startsWithIgnoreCase(title, "Administrator: ")) return "";
    return "Administrator: ";
}

/// Accent color marking an elevated window (tab bar shield badge and
/// Windows 11 window border): warm amber so it stands out from normal
/// windows without clashing with error red or the close button.
pub fn accentColor(dark: bool) struct { r: u8, g: u8, b: u8 } {
    return if (dark)
        .{ .r = 0xE5, .g = 0x99, .b = 0x24 }
    else
        .{ .r = 0xC2, .g = 0x6D, .b = 0x0A };
}

test instanceClass {
    const testing = std.testing;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("ghostty", instanceClass(&buf, "ghostty", false));
    try testing.expectEqualStrings("ghostty-elevated", instanceClass(&buf, "ghostty", true));
}

test titlePrefix {
    const testing = std.testing;
    try testing.expectEqualStrings("", titlePrefix("PowerShell", false));
    try testing.expectEqualStrings("Administrator: ", titlePrefix("PowerShell", true));
    try testing.expectEqualStrings("", titlePrefix("Administrator: C:\\Windows\\system32\\cmd.exe", true));
    try testing.expectEqualStrings("", titlePrefix("administrator: shell", true));
}

/// The command line of an elevated launch: the custom class, the
/// directory, and `-e` with the command, each quoted for the command
/// line. Without a command the new window runs the configured one.
pub fn arguments(
    alloc: Allocator,
    class: ?[]const u8,
    working_directory: ?[]const u8,
    command: ?configpkg.Command,
) ![:0]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    var first = true;
    if (class) |v| {
        const arg = try std.fmt.allocPrint(alloc, "--class={s}", .{v});
        defer alloc.free(arg);
        try internal_os.windows.writeCommandLineArg(w, arg);
        first = false;
    }
    if (working_directory) |wd| {
        if (!first) try w.writeByte(' ');
        const arg = try std.fmt.allocPrint(alloc, "--working-directory={s}", .{wd});
        defer alloc.free(arg);
        try internal_os.windows.writeCommandLineArg(w, arg);
        first = false;
    }
    if (command) |cmd| switch (cmd) {
        .direct => |argv| if (argv.len > 0) {
            if (!first) try w.writeByte(' ');
            try w.writeAll("-e");
            for (argv) |arg| {
                try w.writeByte(' ');
                try internal_os.windows.writeCommandLineArg(w, arg);
            }
        },
        .shell => |line| {
            if (!first) try w.writeByte(' ');
            const arg = try std.fmt.allocPrint(alloc, "--command={s}", .{line});
            defer alloc.free(arg);
            try internal_os.windows.writeCommandLineArg(w, arg);
        },
    };
    return try alloc.dupeSentinel(u8, out.written(), 0);
}

test arguments {
    const testing = std.testing;
    const alloc = testing.allocator;
    {
        const args = try arguments(alloc, null, null, null);
        defer alloc.free(args);
        try testing.expectEqualStrings("", args);
    }
    {
        const args = try arguments(alloc, null, "C:\\Program Files", .{
            .direct = &.{"C:\\Windows\\system32\\cmd.exe"},
        });
        defer alloc.free(args);
        try testing.expectEqualStrings(
            "\"--working-directory=C:\\Program Files\" -e C:\\Windows\\system32\\cmd.exe",
            args,
        );
    }
    {
        const args = try arguments(alloc, "work", null, .{
            .direct = &.{ "wsl.exe", "-d", "Ubuntu 24.04" },
        });
        defer alloc.free(args);
        try testing.expectEqualStrings("--class=work -e wsl.exe -d \"Ubuntu 24.04\"", args);
    }
    {
        const args = try arguments(alloc, null, null, .{ .shell = "pwsh -NoLogo" });
        defer alloc.free(args);
        try testing.expectEqualStrings("\"--command=pwsh -NoLogo\"", args);
    }
}

/// Start Ghostty as administrator with these arguments (see `arguments`).
/// Windows asks for consent first; declining isn't an error.
pub fn launch(alloc: Allocator, args: [:0]const u8) !void {
    var exe_buf: [32768]u16 = undefined;
    const exe_len = c.GetModuleFileNameW(null, &exe_buf, exe_buf.len);
    if (exe_len == 0 or exe_len >= exe_buf.len) return error.ExecutableNotFound;
    exe_buf[exe_len] = 0;

    const params = try std.unicode.utf8ToUtf16LeAllocZ(alloc, args);
    defer alloc.free(params);

    var info: c.SHELLEXECUTEINFOW = std.mem.zeroes(c.SHELLEXECUTEINFOW);
    info.cbSize = @sizeOf(c.SHELLEXECUTEINFOW);
    info.fMask = c.SEE_MASK_NOASYNC | c.SEE_MASK_FLAG_NO_UI;
    info.lpVerb = std.unicode.utf8ToUtf16LeStringLiteral("runas");
    info.lpFile = exe_buf[0..exe_len :0];
    info.lpParameters = params;
    info.nShow = c.SW_SHOWNORMAL;
    if (c.ShellExecuteExW(&info) == 0) {
        const err = c.GetLastError();
        if (err == c.ERROR_CANCELLED) {
            log.info("starting as administrator was declined", .{});
            return;
        }
        log.warn("unable to start as administrator err={}", .{err});
        return error.LaunchFailed;
    }
}
