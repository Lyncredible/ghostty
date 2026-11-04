//! The "os" package contains utilities for interfacing with the operating
//! system. These aren't restricted to syscalls or low-level operations, butos/main.zig
//! also OS-specific features and conventions.

const std = @import("std");
const builtin = @import("builtin");

const dbus = @import("dbus.zig");
const desktop = @import("desktop.zig");
const file = @import("file.zig");
const flatpak = @import("flatpak.zig");
const homedir = @import("homedir.zig");
const locale = @import("locale.zig");
const mouse = @import("mouse.zig");
const openpkg = @import("open.zig");
const pipepkg = @import("pipe.zig");
const resourcesdir = @import("resourcesdir.zig");
const systemd = @import("systemd.zig");
const kernel_info = @import("kernel_info.zig");

// Namespaces
pub const cgroup = @import("cgroup.zig");
pub const edit = @import("edit.zig");
pub const hostname = @import("hostname.zig");
pub const i18n = @import("i18n.zig");
pub const mach = @import("mach.zig");
pub const path = @import("path.zig");
pub const passwd = @import("passwd.zig");
pub const xdg = @import("xdg.zig");
pub const windows = @import("windows.zig");
pub const macos = @import("macos.zig");
pub const shell = @import("shell.zig");
pub const stderr = @import("stderr.zig");
pub const stdio = @import("stdio.zig");
pub const uri = @import("uri.zig");
pub const wsl = @import("wsl.zig");

// Functions and types
pub const CFReleaseThread = @import("cf_release_thread.zig");
pub const TempDir = @import("TempDir.zig");
pub const launchedFromDesktop = desktop.launchedFromDesktop;
pub const launchedByDbusActivation = dbus.launchedByDbusActivation;
pub const launchedBySystemd = systemd.launchedBySystemd;
pub const desktopEnvironment = desktop.desktopEnvironment;
pub const rlimit = file.rlimit;
pub const fixMaxFiles = file.fixMaxFiles;
pub const restoreMaxFiles = file.restoreMaxFiles;
pub const randomTmpPath = file.randomTmpPath;
pub const isFlatpak = flatpak.isFlatpak;
pub const FlatpakHostCommand = flatpak.FlatpakHostCommand;
pub const home = homedir.home;
pub const expandHome = homedir.expandHome;
pub const ensureLocale = locale.ensureLocale;
pub const clickInterval = mouse.clickInterval;
pub const hideWhileTyping = mouse.hideWhileTyping;
pub const open = openpkg.open;
pub const OpenType = openpkg.Type;
pub const pipe = pipepkg.pipe;
pub const closePipe = pipepkg.closePipe;
pub const resourcesDir = resourcesdir.resourcesDir;
pub const ResourcesDir = resourcesdir.ResourcesDir;
pub const ShellEscapeWriter = shell.ShellEscapeWriter;
pub const getKernelInfo = kernel_info.getKernelInfo;
pub const getConfigEditCommand = edit.getConfigEditCommand;

/// How to spawn threads that live as long as a surface. On Windows, Zig
/// passes the stack size to the kernel as the stack to commit, so each
/// thread committed the whole 16 MiB default up front: three threads made
/// 48 MiB of every new tab's commit charge. We commit a little and let the
/// stack grow into the executable's reservation (also 16 MiB) as usual.
/// Elsewhere the stack size is the reservation, so we keep the default.
pub const thread_spawn_config: std.Thread.SpawnConfig = if (builtin.target.os.tag == .windows)
    .{ .stack_size = 64 * 1024 }
else
    .{};

test {
    _ = file;
    _ = stderr;
    _ = stdio;
    _ = edit;
    _ = i18n;
    _ = path;
    _ = uri;
    _ = shell;
    _ = wsl;

    if (comptime builtin.target.os.tag == .linux) {
        _ = kernel_info;
    } else if (comptime builtin.target.os.tag.isDarwin()) {
        _ = mach;
        _ = macos;
        _ = CFReleaseThread;
    } else if (comptime builtin.target.os.tag == .windows) {
        _ = windows;
    }
}
