//! Saving and restoring windows, tabs, and splits for `window-save-state`:
//! their placement, tab titles set by the user, split layouts, and each
//! terminal's working directory and the shell chosen for it (from the new
//! tab menu, say WSL or PowerShell, rather than the configured command).
//!
//! The state is saved as JSON in %LOCALAPPDATA%\ghostty when the app quits
//! or the user closes its last window, and restored when it starts. When
//! the last window closes because its shell exited, the state is cleared,
//! since that isn't a session to come back to.
const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../../global.zig");

const configpkg = @import("../../config.zig");
const elevation = @import("elevation.zig");
const util = @import("util.zig");
const c = util.c;
const App = @import("App.zig");
const Tab = @import("Tab.zig");
const Window = @import("Window.zig");

const log = std.log.scoped(.win32);

pub const State = struct {
    version: u32 = 1,
    windows: []const WindowState,
};

pub const WindowState = struct {
    /// The window's restored (not maximized) rectangle, in screen pixels.
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    maximized: bool = false,
    active_tab: usize = 0,
    tabs: []const TabState,
};

pub const TabState = struct {
    title: ?[]const u8 = null,

    /// The index of the focused terminal among the tab's terminals, in
    /// tree order.
    focused: usize = 0,

    /// The split tree's nodes, as in SplitTree: node 0 is the root and
    /// splits refer to their children by index.
    nodes: []const NodeState,
};

pub const NodeState = struct {
    /// For a terminal, its working directory, if known.
    pwd: ?[]const u8 = null,

    /// For a terminal, the shell chosen for it, if it doesn't run the
    /// configured command: one from the new tab menu, or inherited by a
    /// split from its terminal.
    command: ?CommandState = null,

    /// For a split, its layout, ratio, and children. A node without a
    /// layout is a terminal.
    layout: ?Tab.Tree.Split.Layout = null,
    ratio: f32 = 0.5,
    left: u16 = 0,
    right: u16 = 0,
};

/// A command, as `configpkg.Command`: a command line for the shell, or a
/// program and its arguments (kept apart, since they may have spaces).
pub const CommandState = struct {
    shell: ?[]const u8 = null,
    direct: ?[]const []const u8 = null,

    pub fn init(cmd: configpkg.Command) CommandState {
        return switch (cmd) {
            .shell => |v| .{ .shell = v },
            .direct => |v| .{ .direct = @ptrCast(v) },
        };
    }

    /// The command, allocated in the arena; null if the state has none.
    pub fn command(self: CommandState, arena: Allocator) !?configpkg.Command {
        if (self.direct) |args| {
            if (args.len == 0) return null;
            const copy = try arena.alloc([:0]const u8, args.len);
            for (args, copy) |arg, *dest| dest.* = try arena.dupeSentinel(u8, arg, 0);
            return .{ .direct = copy };
        }
        const line = self.shell orelse return null;
        if (line.len == 0) return null;
        return .{ .shell = try arena.dupeSentinel(u8, line, 0) };
    }
};

/// Whether the config asks us to save and restore state on every launch.
/// `default` only does so when Windows restarts us, see registerRestart.
pub fn enabled(app: *const App) bool {
    return app.config.@"window-save-state" == .always;
}

/// Save the state of the app's windows, except the quick terminal.
pub fn save(app: *App) void {
    if (!enabled(app)) return;
    write(app);
}

/// Save the state when Windows ends the session (shutting down, restarting,
/// or signing out, as for an update), since the process won't quit on its
/// own. With `default`, Windows restarts us to restore it, see
/// registerRestart; with `never`, we don't save.
pub fn saveForEndSession(app: *App) void {
    if (app.config.@"window-save-state" == .never) return;
    write(app);
}

/// With `window-save-state = default`, follow the system setting to restart
/// apps after signing in ("Automatically save my restartable apps"): Windows
/// restarts us after a reboot or an update, with an argument that restores
/// the windows saved when the session ended. Not after crashes or hangs.
pub fn registerRestart(app: *const App) void {
    if (app.config.@"window-save-state" != .default) return;
    const RESTART_NO_CRASH = 1;
    const RESTART_NO_HANG = 2;

    // A custom class restarts as that class, with its own state.
    var utf8_buf: [300]u8 = undefined;
    const args = if (app.config.class) |class|
        std.fmt.bufPrint(&utf8_buf, "--window-save-state=always \"--class={s}\"", .{class}) catch return
    else
        "--window-save-state=always";
    var buf: [300]u16 = undefined;
    const args16 = util.utf16Exact(&buf, args) catch return;
    const hr = RegisterApplicationRestart(
        args16,
        RESTART_NO_CRASH | RESTART_NO_HANG,
    );
    if (hr < 0) log.warn("failed to register for restart hr={x}", .{hr});
}

/// Ask Windows to end us before the programs in our terminals when the
/// session ends, so the windows are saved while their shells still run.
/// Processes end from the highest level down, and the default is 0x280.
pub fn shutDownBeforeChildren() void {
    const level = 0x300;
    if (SetProcessShutdownParameters(level, 0) == 0) {
        log.warn("failed to set the shutdown order err={}", .{std.os.windows.GetLastError()});
    }
}

extern "kernel32" fn SetProcessShutdownParameters(level: u32, flags: u32) callconv(.winapi) c.BOOL;

extern "kernel32" fn RegisterApplicationRestart(command_line: ?[*:0]const u16, flags: u32) callconv(.winapi) c.HRESULT;

fn write(app: *App) void {
    var arena: std.heap.ArenaAllocator = .init(app.core_app.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const state = capture(alloc, app) catch |err| {
        log.warn("error capturing window state err={}", .{err});
        return;
    };
    const json = std.json.Stringify.valueAlloc(alloc, state, .{ .whitespace = .indent_2 }) catch return;
    const file = path(alloc, app.config.class) orelse return;
    replaceFile(global.io(), file, json) catch |err| {
        log.warn("error saving window state path={s} err={}", .{ file, err });
        return;
    };
    log.info("saved window state path={s}", .{file});
}

/// Write the state file by writing a temporary file next to it and
/// renaming that over it, so the last state survives a write that fails
/// or is cut short. We save while Windows ends the session, when it can
/// end the process too, and a state file cut in two would be ignored at
/// the next start.
fn replaceFile(io: std.Io, file: []const u8, data: []const u8) !void {
    const dir_path = std.fs.path.dirname(file) orelse return error.BadPathName;
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    var atomic = try dir.createFileAtomic(io, std.fs.path.basename(file), .{ .replace = true });
    defer atomic.deinit(io);
    var buf: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &buf);
    try writer.interface.writeAll(data);
    try writer.flush();
    try atomic.replace(io);
}

test replaceFile {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    // The directory is made if it's missing, as on a first save.
    const file = try std.fs.path.join(testing.allocator, &.{ base, "ghostty", "window-state.json" });
    defer testing.allocator.free(file);

    // Longer than the buffer, then shorter: the new contents replace the
    // old, with nothing of them left.
    var long: [10_000]u8 = undefined;
    for (&long, 0..) |*ch, i| ch.* = "0123456789"[i % 10];
    for ([_][]const u8{ &long, "{}" }) |data| {
        try replaceFile(io, file, data);
        const read = try std.Io.Dir.cwd().readFileAlloc(io, file, testing.allocator, .unlimited);
        defer testing.allocator.free(read);
        try testing.expectEqualStrings(data, read);
    }

    // No temporary files stay behind.
    var dir = try tmp.dir.openDir(io, "ghostty", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        try testing.expectEqualStrings("window-state.json", entry.name);
        count += 1;
    }
    try testing.expectEqual(1, count);
}

/// Forget the saved state.
pub fn clear(app: *App) void {
    if (!enabled(app)) return;
    var arena: std.heap.ArenaAllocator = .init(app.core_app.alloc);
    defer arena.deinit();
    const file = path(arena.allocator(), app.config.class) orelse return;
    std.Io.Dir.cwd().deleteFile(global.io(), file) catch {};
}

/// Load the saved state, if there is any. It's allocated in the arena.
pub fn load(arena: Allocator, app: *const App) ?State {
    if (!enabled(app)) return null;
    const file = path(arena, app.config.class) orelse return null;
    const json = std.Io.Dir.cwd().readFileAlloc(global.io(), file, arena, .limited(16 << 20)) catch return null;
    const state = std.json.parseFromSliceLeaky(State, arena, json, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("ignoring invalid window state path={s} err={}", .{ file, err });
        return null;
    };
    if (state.version != 1 or state.windows.len == 0) return null;
    if (!withinLimits(state)) {
        log.warn("ignoring window state with too many tabs path={s}", .{file});
        return null;
    }
    return state;
}

/// The most nodes (terminals and splits) all saved tabs can have. Each
/// terminal starts a shell, and a damaged file, which can be 16 MB, could
/// otherwise ask for hundreds of thousands of them; a real session has
/// far fewer.
pub const max_total_nodes = 2048;

/// Whether restoring the state would start a reasonable number of
/// terminals.
fn withinLimits(state: State) bool {
    var total: usize = 0;
    for (state.windows) |window| {
        // A tab is at least one node, even an invalid one, which is then
        // replaced with a new tab.
        for (window.tabs) |tab| total += @max(1, tab.nodes.len);
        total += @intFromBool(window.tabs.len == 0);
        if (total > max_total_nodes) return false;
    }
    return true;
}

test withinLimits {
    const testing = std.testing;
    const one_tab: []const TabState = &.{.{ .nodes = &.{.{}} }};
    const window: WindowState = .{ .left = 0, .top = 0, .right = 1, .bottom = 1, .tabs = one_tab };
    try testing.expect(withinLimits(.{ .windows = &.{ window, window } }));

    var windows: [max_total_nodes + 1]WindowState = @splat(window);
    try testing.expect(withinLimits(.{ .windows = windows[0..max_total_nodes] }));
    try testing.expect(!withinLimits(.{ .windows = &windows }));
    // Windows without tabs get one each.
    windows = @splat(.{ .left = 0, .top = 0, .right = 1, .bottom = 1, .tabs = &.{} });
    try testing.expect(!withinLimits(.{ .windows = &windows }));
    // Nor can tabs with no nodes add up for free.
    const empty_tabs: [max_total_nodes + 1]TabState = @splat(.{ .nodes = &.{} });
    try testing.expect(!withinLimits(.{ .windows = &.{.{ .left = 0, .top = 0, .right = 1, .bottom = 1, .tabs = &empty_tabs }} }));
}

/// The state file. Each custom class has its own, like its own instance.
fn path(alloc: Allocator, class: ?[]const u8) ?[]const u8 {
    const local = global.environ().getAlloc(alloc, "LOCALAPPDATA") catch return null;
    // An elevated instance has its own windows (see elevation.zig), so
    // each restores only its own shells, with its own rights.
    const suffix = if (elevation.isElevated()) elevation.elevated_suffix else "";
    const name = if (class) |v|
        std.fmt.allocPrint(alloc, "window-state-{s}{s}.json", .{ v, suffix }) catch return null
    else
        std.fmt.allocPrint(alloc, "window-state{s}.json", .{suffix}) catch return null;
    // The class becomes part of a file name.
    if (std.mem.indexOfAny(u8, name, "\\/:*?\"<>|") != null) return null;
    return std.fs.path.join(alloc, &.{ local, "ghostty", name }) catch null;
}

fn capture(alloc: Allocator, app: *App) !State {
    var windows: std.ArrayList(WindowState) = .empty;
    for (app.windows.items) |window| {
        if (window.quick or window.tabs.items.len == 0) continue;

        var placement: c.WINDOWPLACEMENT = undefined;
        placement.length = @sizeOf(c.WINDOWPLACEMENT);
        if (c.GetWindowPlacement(window.hwnd, &placement) == 0) continue;

        var tabs: std.ArrayList(TabState) = .empty;
        for (window.tabs.items) |tab| try tabs.append(alloc, try captureTab(alloc, tab));
        const rect = placement.rcNormalPosition;
        try windows.append(alloc, .{
            .left = rect.left,
            .top = rect.top,
            .right = rect.right,
            .bottom = rect.bottom,
            .maximized = placement.showCmd == c.SW_SHOWMAXIMIZED,
            .active_tab = window.active,
            .tabs = tabs.items,
        });
    }
    return .{ .windows = windows.items };
}

fn captureTab(alloc: Allocator, tab: *const Tab) !TabState {
    const nodes = try alloc.alloc(NodeState, tab.tree.nodes.len);
    for (tab.tree.nodes, nodes) |node, *state| switch (node) {
        .leaf => |surface| {
            state.* = .{
                .pwd = if (surface.core_initialized) surface.core_surface.pwd(alloc) catch null else null,
                .command = if (surface.shell) |shell| .init(shell) else null,
            };
        },
        .split => |s| state.* = .{
            .layout = s.layout,
            .ratio = @floatCast(s.ratio),
            .left = @intCast(s.left.idx()),
            .right = @intCast(s.right.idx()),
        },
    };
    return .{
        .title = tab.title_override,
        .focused = leafIndex(&tab.tree, tab.focused) orelse 0,
        .nodes = nodes,
    };
}

/// The most nodes a saved tab can have: 128 terminals, far more than fit,
/// which also bounds how deep restoring a tree recurses.
pub const max_nodes = 255;

/// Whether saved nodes make a tree, as `capture` writes them: from node 0,
/// each split's children are nodes that exist and that nothing else in
/// the tree has. A damaged file could otherwise make restoring loop, or
/// share nodes so that a few dozen of them asked for millions of
/// terminals.
pub fn validTree(nodes: []const NodeState) bool {
    if (nodes.len == 0 or nodes.len > max_nodes) return false;
    var used: std.StaticBitSet(max_nodes) = .empty;
    return validNode(nodes, 0, &used);
}

fn validNode(nodes: []const NodeState, index: usize, used: *std.StaticBitSet(max_nodes)) bool {
    if (index >= nodes.len or used.isSet(index)) return false;
    used.set(index);
    const node = nodes[index];
    if (node.layout == null) return true;
    return validNode(nodes, node.left, used) and validNode(nodes, node.right, used);
}

test validTree {
    const testing = std.testing;
    const leaf: NodeState = .{};
    try testing.expect(validTree(&.{leaf}));
    try testing.expect(validTree(&.{
        .{ .layout = .horizontal, .left = 1, .right = 2 },
        .{ .layout = .vertical, .left = 3, .right = 4 },
        leaf,
        leaf,
        leaf,
    }));
    // Nodes nothing refers to do no harm.
    try testing.expect(validTree(&.{ leaf, leaf }));

    try testing.expect(!validTree(&.{}));
    // A child that doesn't exist.
    try testing.expect(!validTree(&.{ .{ .layout = .horizontal, .left = 1, .right = 2 }, leaf }));
    // A split that's its own child: a loop.
    try testing.expect(!validTree(&.{ .{ .layout = .horizontal, .left = 0, .right = 1 }, leaf }));
    // Two splits sharing children, which would double the terminals at
    // each level.
    try testing.expect(!validTree(&.{
        .{ .layout = .horizontal, .left = 1, .right = 1 },
        .{ .layout = .vertical, .left = 2, .right = 3 },
        leaf,
        leaf,
    }));
    // Too many nodes.
    const many: [max_nodes + 1]NodeState = @splat(leaf);
    try testing.expect(validTree(many[0..max_nodes]));
    try testing.expect(!validTree(&many));
}

/// The index of a terminal among a tree's terminals, from left to right
/// (depth first). Unlike the order of the nodes, this survives restoring.
pub fn leafIndex(tree: *const Tab.Tree, surface: *const anyopaque) ?usize {
    var index: usize = 0;
    return leafIndexFrom(tree, .root, surface, &index);
}

fn leafIndexFrom(tree: *const Tab.Tree, handle: Tab.Tree.Node.Handle, surface: *const anyopaque, index: *usize) ?usize {
    if (handle.idx() >= tree.nodes.len) return null;
    switch (tree.nodes[handle.idx()]) {
        .leaf => |view| {
            if (@as(*const anyopaque, view) == surface) return index.*;
            index.* += 1;
            return null;
        },
        .split => |s| return leafIndexFrom(tree, s.left, surface, index) orelse
            leafIndexFrom(tree, s.right, surface, index),
    }
}

/// The terminal at an index among a tree's terminals, from left to right.
pub fn leafAt(tree: *const Tab.Tree, index: usize) ?*Tab.Tree.View {
    var remaining = index;
    return leafAtFrom(tree, .root, &remaining);
}

fn leafAtFrom(tree: *const Tab.Tree, handle: Tab.Tree.Node.Handle, remaining: *usize) ?*Tab.Tree.View {
    if (handle.idx() >= tree.nodes.len) return null;
    switch (tree.nodes[handle.idx()]) {
        .leaf => |view| {
            if (remaining.* == 0) return view;
            remaining.* -= 1;
            return null;
        },
        .split => |s| return leafAtFrom(tree, s.left, remaining) orelse
            leafAtFrom(tree, s.right, remaining),
    }
}

test "state round trip" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const state: State = .{ .windows = &.{.{
        .left = 10,
        .top = 20,
        .right = 810,
        .bottom = 620,
        .maximized = true,
        .active_tab = 1,
        .tabs = &.{
            .{ .nodes = &.{.{ .pwd = "C:\\Users\\me" }} },
            .{ .title = "logs", .focused = 1, .nodes = &.{
                .{ .layout = .horizontal, .ratio = 0.25, .left = 1, .right = 2 },
                .{ .pwd = "C:\\src", .command = .init(.{ .shell = "pwsh.exe -NoLogo" }) },
                .{ .command = .init(.{ .direct = &.{ "wsl.exe", "-d", "Ubuntu 24.04" } }) },
            } },
        },
    }} };
    const json = try std.json.Stringify.valueAlloc(alloc, state, .{});
    const parsed = try std.json.parseFromSliceLeaky(State, alloc, json, .{});
    try testing.expectEqual(@as(usize, 2), parsed.windows[0].tabs.len);
    try testing.expectEqualStrings("logs", parsed.windows[0].tabs[1].title.?);
    try testing.expectEqual(Tab.Tree.Split.Layout.horizontal, parsed.windows[0].tabs[1].nodes[0].layout.?);
    try testing.expectEqualStrings("C:\\src", parsed.windows[0].tabs[1].nodes[1].pwd.?);
    try testing.expect(parsed.windows[0].tabs[1].nodes[2].pwd == null);
    try testing.expect(parsed.windows[0].tabs[0].nodes[0].command == null);

    // Commands come back as they were, arguments with spaces included.
    const shell = (try parsed.windows[0].tabs[1].nodes[1].command.?.command(alloc)).?;
    try testing.expectEqualStrings("pwsh.exe -NoLogo", shell.shell);
    const direct = (try parsed.windows[0].tabs[1].nodes[2].command.?.command(alloc)).?;
    try testing.expectEqual(@as(usize, 3), direct.direct.len);
    try testing.expectEqualStrings("Ubuntu 24.04", direct.direct[2]);

    // Text that isn't UTF-8 comes back too, so it can't make the whole
    // file unreadable: a title typed with an unpaired surrogate (which
    // the title dialog keeps as WTF-8) and a directory a program reported
    // with stray bytes. JSON can't hold them as strings, so std.json
    // writes them as arrays of bytes.
    {
        const odd: State = .{ .windows = &.{.{ .left = 0, .top = 0, .right = 1, .bottom = 1, .tabs = &.{
            .{ .title = "a\xed\xa0\x80b", .nodes = &.{.{ .pwd = "C:\\\xff" }} },
        } }} };
        const odd_json = try std.json.Stringify.valueAlloc(alloc, odd, .{});
        const odd_parsed = try std.json.parseFromSliceLeaky(State, alloc, odd_json, .{});
        try testing.expectEqualStrings("a\xed\xa0\x80b", odd_parsed.windows[0].tabs[0].title.?);
        try testing.expectEqualStrings("C:\\\xff", odd_parsed.windows[0].tabs[0].nodes[0].pwd.?);
    }

    // An empty command isn't one.
    try testing.expect(try (CommandState{}).command(alloc) == null);
    try testing.expect(try (CommandState{ .direct = &.{} }).command(alloc) == null);
}
