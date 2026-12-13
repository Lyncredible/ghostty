//! The Win32 application runtime. This owns the main thread message loop
//! and the top-level windows.
const App = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const configpkg = @import("../../config.zig");
const Config = configpkg.Config;
const CoreApp = @import("../../App.zig");
const CoreSurface = @import("../../Surface.zig");
const internal_os = @import("../../os/main.zig");
const cli = @import("../../cli.zig");
const global = @import("../../global.zig");
const ptypkg = @import("../../pty.zig");

const util = @import("util.zig");
const c = util.c;
const Surface = @import("Surface.zig");
const TabBar = @import("TabBar.zig");
const Window = @import("Window.zig");
const Dialog = @import("Dialog.zig");
const Accessibility = @import("Accessibility.zig");
const DimOverlay = @import("DimOverlay.zig");
const TabGhost = @import("TabGhost.zig");
const BellBorder = @import("BellBorder.zig");
const LinkPreview = @import("LinkPreview.zig");
const Scrollbar = @import("Scrollbar.zig");
const Badge = @import("Badge.zig");
const SearchBar = @import("SearchBar.zig");
const CommandPalette = @import("CommandPalette.zig");
const InspectorWindow = @import("InspectorWindow.zig");
const SaveState = @import("SaveState.zig");
const Handoff = @import("Handoff.zig");
const JumpList = @import("JumpList.zig");
const elevation = @import("elevation.zig");
const SplitDrag = @import("SplitDrag.zig");
const shell = @import("shell.zig");
const link = @import("link.zig");
const Ipc = @import("Ipc.zig");
const Overrides = @import("Overrides.zig");
const Taskbar = @import("Taskbar.zig");
const Notifier = @import("Notifier.zig");
const ProgressBar = @import("ProgressBar.zig");
const BellAudio = @import("BellAudio.zig");
const GlobalKeys = @import("GlobalKeys.zig");

const log = std.log.scoped(.win32);

/// Posted to our message window to wake up the event loop.
const WM_GHOSTTY_WAKEUP = c.WM_APP + 1;

/// Posted to show configuration errors: at startup (once a window is up)
/// with 0 as the lparam, for our config's, or with the message to show, a
/// `[*:0]u16` that the handler frees.
const WM_GHOSTTY_CONFIG_ERRORS = c.WM_APP + 3;

/// Posted to redo closing, with the window (or 0) as the wparam.
const WM_GHOSTTY_REDO = c.WM_APP + 4;

/// Posted to close all windows.
const WM_GHOSTTY_CLOSE_ALL = c.WM_APP + 5;

/// Posted to check and open a link from terminal output, with a
/// `*PendingLink` as the lparam.
const WM_GHOSTTY_OPEN_LINK = c.WM_APP + 6;

/// Posted to ask where to save exported terminal IO, with a
/// `*PendingExport` as the lparam.
const WM_GHOSTTY_EXPORT = c.WM_APP + 7;

/// Posted to quit, asking first if a terminal is busy.
const WM_GHOSTTY_QUIT = c.WM_APP + 8;

/// Posted to open windows for `pending_handoffs`.
const WM_GHOSTTY_HANDOFF = c.WM_APP + 9;

/// The ID of the timer on our message window for the quit timer.
const quit_timer_id = 1;

/// The ID of the timer on our message window that quits a launch by COM
/// (`-Embedding`) that no console session was handed to.
const handoff_timer_id = 2;

/// The window class names we register.
pub const window_class = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyWindow");
pub const surface_class = std.unicode.utf8ToUtf16LeStringLiteral("GhosttySurface");
pub const tab_bar_class = std.unicode.utf8ToUtf16LeStringLiteral("GhosttyTabBar");
const message_class = Ipc.message_class;

core_app: *CoreApp,

/// The configuration for the app.
config: Config,

/// The module instance handle, used to register window classes.
hinstance: c.HINSTANCE,

/// A hidden window that we post wakeups to. Wakeups can come from
/// any thread and PostMessage is thread-safe.
///
/// This would ideally be a message-only window, but HWND_MESSAGE (-3)
/// isn't a validly aligned pointer for Zig. A window that is never
/// shown works just as well for posted messages.
msg_hwnd: c.HWND,

/// Taskbar COM interface and the Explorer notification message.
taskbar: Taskbar,
taskbar_button_created: c.UINT,

/// Desktop notifications.
notifier: Notifier,

/// The custom bell sound, for the `audio` bell feature.
bell_audio: BellAudio = .{},

/// System-wide (`global:`) keybinds.
global_keys: GlobalKeys,

/// The window to activate when toggle_visibility shows our windows.
hidden_active: ?*Window = null,

/// The quick terminal, once it's been opened.
quick_terminal: ?*Window = null,

/// Set by toggle_background_opacity to make translucent windows opaque.
background_opaque: bool = false,

/// The window theme chosen with `set_window_theme`, which outlasts config
/// reloads until another one (`config` goes back to `window-theme`).
window_theme_override: apprt.action.WindowTheme = .config,

/// All of our open top-level windows.
windows: std.ArrayList(*Window) = .empty,

/// Windows the user closed that `undo` can still reopen, most recent
/// last. They're hidden, and not in `windows`.
closed_windows: std.ArrayList(*Window) = .empty,

/// Windows reopened by `undo`, most recent last, which `redo` closes
/// again. Entries are removed when the windows are destroyed.
reopened_windows: std.ArrayList(*Window) = .empty,

/// True once we've started quitting, so we don't quit twice.
quitting: bool = false,

/// True while closing every window at once, which saves the session first.
closing_all: bool = false,

/// Set once we've saved the windows for the end of the session, which
/// each window is told about.
session_saved: bool = false,

/// The single instance lock for our app class, held while we run.
instance_mutex: ?c.HANDLE = null,

/// Whether COM started us (`-Embedding`) to take a console session.
launched_by_com: bool = false,

/// Console sessions handed to us (see Handoff.zig), waiting for windows.
pending_handoffs: std.ArrayList(Handoff.Pending) = .empty,

/// The session for the next surface we create, which takes it
/// (`Surface.takeConsoleHandoff`).
next_handoff: ?ptypkg.ConsoleHandoff = null,

/// How to show the next window, if not as a new window normally is
/// (`Window.show`), for a handed off session's window.
next_show: ?c_int = null,

pub fn init(
    self: *App,
    core_app: *CoreApp,

    // Required by the apprt interface but we don't use it.
    opts: struct {},
) !void {
    _ = opts;
    const alloc = core_app.alloc;

    // Load our configuration
    var config = Config.load(alloc) catch |err| err: {
        log.err("error loading config, using default err={}", .{err});
        break :err try Config.default(alloc);
    };

    // The config's language wins over the system's. Nothing has been
    // shown yet, and no other thread runs.
    if (config.language) |language| internal_os.i18n.setEmbeddedLanguage(language);
    errdefer config.deinit();

    // If we had configuration errors, log them.
    if (config._diagnostics.items().len > 0) {
        for (config._diagnostics.items()) |diag| {
            log.warn("configuration error: {f}", .{diag});
        }
    }

    // Single instance: a launch that the running instance of our class can
    // open as a new window is handed to it, and we exit without a window.
    // When COM starts us, it's for a console session that's handed to us,
    // so we stay.
    const class = config.class orelse Ipc.default_class;
    const launched_by_com = Handoff.launchedByCom(alloc);
    var instance_mutex: ?c.HANDLE = null;
    switch (Ipc.claim(class)) {
        .primary => |mutex| instance_mutex = mutex,
        .failed => log.warn("unable to create the single instance lock", .{}),
        .secondary => if (!launched_by_com and forwardLaunch(alloc, &config, class)) {
            log.info("opened this launch in the running instance", .{});
            std.process.exit(0);
        } else {
            log.info("running as a separate instance", .{});
        },
    }
    errdefer if (instance_mutex) |mutex| {
        _ = c.CloseHandle(mutex);
    };

    // Like the class on Linux, a custom class gets its own taskbar group:
    // the AppUserModelID groups windows, jump lists, and pins. An elevated
    // instance also gets its own group so its taskbar button and UAC shield
    // overlay stay separate from unelevated windows (and never linger on
    // the unelevated button after the elevated window closes). The default
    // unelevated class keeps Windows's ID from our executable's path, which
    // our Start menu shortcut matches.
    if (elevation.isElevated()) {
        var id_buf: [256]u8 = undefined;
        setAppUserModelId(elevation.instanceClass(&id_buf, config.class orelse "com.mitchellh.ghostty", true));
    } else if (config.class) |custom| {
        setAppUserModelId(custom);
    }

    // Note: we render at the native resolution of each monitor. The
    // per-monitor DPI awareness for that is set by our application
    // manifest (dist/windows/ghostty.manifest).

    // For util.paintOpaque.
    _ = c.BufferedPaintInit();
    errdefer _ = c.BufferedPaintUnInit();

    const hinstance: c.HINSTANCE = @ptrCast(c.GetModuleHandleW(null));
    try registerClasses(hinstance);
    errdefer unregisterClasses(hinstance);

    // The message window's title is our class, so +new-window can find us.
    var title_buf: [256]u16 = undefined;
    const title = Ipc.windowTitle(&title_buf, config.class orelse Ipc.default_class);
    const msg_hwnd = c.CreateWindowExW(
        0,
        message_class,
        if (title) |t| t.ptr else null,
        0,
        0,
        0,
        0,
        0,
        null,
        null,
        hinstance,
        null,
    ) orelse return error.CreateWindowFailed;
    errdefer _ = c.DestroyWindow(msg_hwnd);

    const taskbar = Taskbar.init();
    const taskbar_button_created = c.RegisterWindowMessageW(
        std.unicode.utf8ToUtf16LeStringLiteral("TaskbarButtonCreated"),
    );

    self.* = .{
        .core_app = core_app,
        .config = config,
        .hinstance = hinstance,
        .msg_hwnd = msg_hwnd,
        .taskbar = taskbar,
        .taskbar_button_created = taskbar_button_created,
        .notifier = .init(msg_hwnd, util.loadIcon(hinstance, 1)),
        .global_keys = .init(alloc, msg_hwnd),
        .instance_mutex = instance_mutex,
        .launched_by_com = launched_by_com,
    };

    _ = c.SetWindowLongPtrW(msg_hwnd, util.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
    self.global_keys.update(&self.config);
    JumpList.updateInBackground(self.config.class);
    SaveState.registerRestart(self);
    SaveState.shutDownBeforeChildren();
    Handoff.register(self);
    if (self.config._diagnostics.items().len > 0) {
        _ = c.PostMessageW(msg_hwnd, WM_GHOSTTY_CONFIG_ERRORS, 0, 0);
    }
}

/// Set the process's AppUserModelID to the class, which must be a valid ID
/// (at most 128 characters and no spaces), before any windows exist.
fn setAppUserModelId(class: []const u8) void {
    if (class.len == 0 or class.len > 128 or std.mem.indexOfScalar(u8, class, ' ') != null) {
        log.warn("class isn't a valid AppUserModelID, not setting it class={s}", .{class});
        return;
    }
    var buf: [129]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(buf[0..128], class) catch return;
    buf[n] = 0;
    const hr = SetCurrentProcessExplicitAppUserModelID(buf[0..n :0]);
    if (hr < 0) {
        log.warn("failed to set the AppUserModelID hr={x}", .{hr});
    } else {
        log.info("set the AppUserModelID id={s}", .{class});
    }
}

extern "shell32" fn SetCurrentProcessExplicitAppUserModelID(id: [*:0]const u16) callconv(.winapi) c.HRESULT;

/// Hand this launch to the running instance of our class. Returns false if
/// we should run as our own instance instead, for example because the
/// launch has options that only apply to a new instance.
fn forwardLaunch(alloc: Allocator, config: *const Config, class: []const u8) bool {
    // With no initial window there's nothing to open, and an instance is
    // already running.
    if (!config.@"initial-window") return true;

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var args: std.ArrayList([]const u8) = .empty;
    {
        var it = cli.args.argsIterator(arena_alloc, global.args()) catch return false;
        defer it.deinit();
        while (it.next()) |arg| {
            args.append(arena_alloc, arena_alloc.dupe(u8, arg) catch return false) catch return false;
        }
    }

    // Open the window where this launch would have. As a whole path: the
    // running instance has its own current directory, and a relative one
    // (`--working-directory=src`) would be looked for there.
    const working_directory: ?[]const u8 = if (config.@"working-directory") |wd| switch (wd) {
        .path => |path| std.Io.Dir.cwd().realPathFileAlloc(global.io(), path, arena_alloc) catch path,
        .inherit => std.Io.Dir.cwd().realPathFileAlloc(global.io(), ".", arena_alloc) catch null,
        .home => null,
    } else null;

    const arguments = (Ipc.launchArguments(arena_alloc, args.items, working_directory) catch
        return false) orelse return false;
    return Ipc.forwardLaunch(arena_alloc, class, arguments);
}

fn registerClasses(hinstance: c.HINSTANCE) !void {
    // The icon ID is from dist/windows/ghostty.rc
    const icon = util.loadIcon(hinstance, 1);

    const classes = [_]c.WNDCLASSEXW{
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = Window.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = icon,
            .hCursor = util.loadSystemCursor(util.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = window_class,
            .hIconSm = icon,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            // The core does its own click counting, so we don't set
            // CS_DBLCLKS: every click should be a button down message.
            .style = 0,
            .lpfnWndProc = Surface.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = surface_class,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            // Double clicking empty space in the tab bar opens a tab.
            .style = c.CS_DBLCLKS,
            .lpfnWndProc = TabBar.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = util.loadSystemCursor(util.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = tab_bar_class,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = DimOverlay.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = DimOverlay.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = TabGhost.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = TabGhost.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = ProgressBar.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = ProgressBar.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = BellBorder.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = BellBorder.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = LinkPreview.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = LinkPreview.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = Scrollbar.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = util.loadSystemCursor(util.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = Scrollbar.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = Badge.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = Badge.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = SearchBar.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = util.loadSystemCursor(util.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = SearchBar.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = CommandPalette.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = util.loadSystemCursor(util.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = CommandPalette.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = SplitDrag.Handle.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = SplitDrag.Handle.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = SplitDrag.DropZone.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = SplitDrag.DropZone.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = InspectorWindow.wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = icon,
            .hCursor = util.loadSystemCursor(util.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = InspectorWindow.class_name,
            .hIconSm = null,
        },
        .{
            .cbSize = @sizeOf(c.WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = msgWndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = null,
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = message_class,
            .hIconSm = null,
        },
    };

    for (&classes) |*class| {
        if (c.RegisterClassExW(class) == 0) {
            log.err("failed to register window class err={}", .{c.GetLastError()});
            return error.RegisterClassFailed;
        }
    }
}

fn unregisterClasses(hinstance: c.HINSTANCE) void {
    _ = c.UnregisterClassW(window_class, hinstance);
    _ = c.UnregisterClassW(surface_class, hinstance);
    _ = c.UnregisterClassW(tab_bar_class, hinstance);
    _ = c.UnregisterClassW(DimOverlay.class_name, hinstance);
    _ = c.UnregisterClassW(TabGhost.class_name, hinstance);
    _ = c.UnregisterClassW(BellBorder.class_name, hinstance);
    _ = c.UnregisterClassW(ProgressBar.class_name, hinstance);
    _ = c.UnregisterClassW(LinkPreview.class_name, hinstance);
    _ = c.UnregisterClassW(Scrollbar.class_name, hinstance);
    _ = c.UnregisterClassW(Badge.class_name, hinstance);
    _ = c.UnregisterClassW(SearchBar.class_name, hinstance);
    _ = c.UnregisterClassW(CommandPalette.class_name, hinstance);
    _ = c.UnregisterClassW(InspectorWindow.class_name, hinstance);
    _ = c.UnregisterClassW(SplitDrag.Handle.class_name, hinstance);
    _ = c.UnregisterClassW(SplitDrag.DropZone.class_name, hinstance);
    _ = c.UnregisterClassW(message_class, hinstance);
}

pub fn run(self: *App) !void {
    // Surfaces start with the app's color scheme, so we report it first.
    self.updateColorScheme();

    // Create our initial window, if requested. Otherwise we start the
    // quit timer, as if the last window was just closed. COM starts us
    // for a console session, whose window opens when it arrives.
    if (self.launched_by_com) {
        if (c.SetTimer(self.msg_hwnd, handoff_timer_id, 30 * std.time.ms_per_s, null) == 0) {
            log.warn("failed to start the handoff timer err={}", .{c.GetLastError()});
        }
    } else if (self.config.@"initial-window") {
        if (!try self.restoreWindows()) _ = try self.newWindow(.{ .parent = null });
    } else {
        self.armQuitTimer();
    }

    var msg: c.MSG = undefined;
    while (true) {
        const ret = c.GetMessageW(&msg, null, 0, 0);
        if (ret == 0) break; // WM_QUIT
        if (ret < 0) {
            log.err("GetMessageW failed err={}", .{c.GetLastError()});
            return error.GetMessageFailed;
        }

        // TranslateMessage queues the WM_CHAR messages for key down
        // events, which our key handling reads from the queue.
        _ = c.TranslateMessage(&msg);
        _ = c.DispatchMessageW(&msg);
    }
}

/// Restore the saved session, for window-save-state. Returns false if
/// there wasn't one.
fn restoreWindows(self: *App) !bool {
    var arena: std.heap.ArenaAllocator = .init(self.core_app.alloc);
    defer arena.deinit();
    const state = SaveState.load(arena.allocator(), self) orelse return false;
    for (state.windows) |*window_state| {
        _ = self.newWindow(.{ .restored = window_state }) catch |err| {
            log.warn("error restoring a window err={}", .{err});
            continue;
        };
    }
    return self.windows.items.len > 0;
}

/// Reopen the most recently closed window, or the tab or split most
/// recently closed in the target's window, whichever closed last.
fn undo(self: *App, target: apprt.action.Target) bool {
    const window = self.actionWindow(target);
    const window_expiry = if (window) |w| w.lastClosedExpiry() else null;
    if (self.closed_windows.getLastOrNull()) |closed| {
        if (window_expiry == null or closed.closed_expires >= window_expiry.?) {
            _ = self.closed_windows.pop();
            const alloc = self.core_app.alloc;
            self.windows.append(alloc, closed) catch {
                closed.destroy();
                return false;
            };
            self.reopened_windows.append(alloc, closed) catch {};
            closed.reopen();
            return true;
        }
    }
    const w = window orelse return false;
    return w.undoClose();
}

/// Close what `undo` reopened again: in the target's window first, and
/// then windows.
///
/// Redo can close the terminal that asked for it, while the core is still
/// handling its key, which only expects close actions to do that. So we
/// close later, from a posted message.
fn redo(self: *App, target: apprt.action.Target) bool {
    const window = self.actionWindow(target);
    const can_redo = (if (window) |w| w.canRedo() else false) or
        self.reopened_windows.items.len > 0;
    if (!can_redo) return false;
    const hwnd: c.WPARAM = if (window) |w| @intFromPtr(w.hwnd) else 0;
    return c.PostMessageW(self.msg_hwnd, WM_GHOSTTY_REDO, hwnd, 0) != 0;
}

fn redoNow(self: *App, hwnd: c.WPARAM) void {
    // The window may have closed since.
    const window = for (self.windows.items) |w| {
        if (@intFromPtr(w.hwnd) == hwnd) break w;
    } else null;
    if (window) |w| {
        if (w.redoClose()) return;
    }
    const reopened = self.reopened_windows.pop() orelse return;
    reopened.closeByUser();
}

/// Keep a window the user closed for `undo`. The window hides itself.
pub fn keepClosedWindow(self: *App, window: *Window) !void {
    const idx = std.mem.indexOfScalar(*Window, self.windows.items, window) orelse
        return error.NotOpen;
    try self.closed_windows.append(self.core_app.alloc, window);
    _ = self.windows.orderedRemove(idx);
    removeWindow(&self.reopened_windows, window);
    if (self.hidden_active == window) self.hidden_active = null;
}

/// Destroy a closed window that can no longer be reopened.
pub fn releaseClosedWindow(self: *App, window: *Window) void {
    removeWindow(&self.closed_windows, window);
    window.destroy();
}

/// Destroy every closed window.
fn releaseClosedWindows(self: *App) void {
    while (self.closed_windows.pop()) |window| window.destroy();
}

fn removeWindow(list: *std.ArrayList(*Window), window: *Window) void {
    if (std.mem.indexOfScalar(*Window, list.items, window)) |i| _ = list.orderedRemove(i);
}

/// The window (other than the quick terminal) at a point on the screen.
pub fn windowAt(self: *const App, pt: c.POINT) ?*Window {
    const hwnd = c.WindowFromPoint(pt) orelse return null;
    const root = c.GetAncestor(hwnd, c.GA_ROOT);
    for (self.windows.items) |window| {
        if (window.hwnd == root and !window.quick) return window;
    }
    return null;
}

/// The window for an action: the target's window, or for the app, the
/// window in the foreground.
fn actionWindow(self: *const App, target: apprt.action.Target) ?*Window {
    switch (target) {
        .surface => |v| return v.rt_surface.window,
        .app => {
            const foreground = c.GetForegroundWindow();
            for (self.windows.items) |window| {
                if (window.hwnd == foreground) return window;
            }
            return self.lastWindow();
        },
    }
}

/// Windows is ending the session: save the windows, once. Windows asks
/// first (WM_QUERYENDSESSION) and we save then, while every terminal is
/// still there: once shells are told the session is ending (WSL's as WSL
/// stops), they exit and their tabs close.
pub fn endSession(self: *App) void {
    if (self.session_saved) return;
    self.session_saved = true;
    SaveState.saveForEndSession(self);
}

/// The session isn't ending after all (another app refused): save again
/// if it ends later.
pub fn endSessionCancelled(self: *App) void {
    self.session_saved = false;
}

/// The only window other than the quick terminal, if there's just one.
pub fn lastWindow(self: *const App) ?*Window {
    var last: ?*Window = null;
    for (self.windows.items) |window| {
        if (window.quick) continue;
        if (last != null) return null;
        last = window;
    }
    return last;
}

pub fn terminate(self: *App) void {
    Handoff.unregister();
    for (self.pending_handoffs.items) |pending| pending.discard(self.core_app.alloc);
    self.pending_handoffs.deinit(self.core_app.alloc);

    // Close any windows that are still open. This deinitializes their
    // surfaces, which must happen before the core app is destroyed.
    self.releaseClosedWindows();
    while (self.windows.items.len > 0) {
        self.windows.items[self.windows.items.len - 1].destroy();
    }
    self.windows.deinit(self.core_app.alloc);
    self.closed_windows.deinit(self.core_app.alloc);

    // Screen readers and other UI Automation clients may still hold
    // references to our terminals' providers.
    Accessibility.disconnectAll();
    self.reopened_windows.deinit(self.core_app.alloc);

    self.taskbar.deinit();
    self.notifier.deinit();
    self.bell_audio.deinit(self.core_app.alloc);
    self.global_keys.deinit();

    _ = c.DestroyWindow(self.msg_hwnd);
    unregisterClasses(self.hinstance);
    if (self.instance_mutex) |mutex| _ = c.CloseHandle(mutex);
    _ = c.BufferedPaintUnInit();
    self.config.deinit();
}

/// Called by CoreApp to wake up the event loop. This can be called
/// from any thread.
pub fn wakeup(self: *App) void {
    _ = c.PostMessageW(self.msg_hwnd, WM_GHOSTTY_WAKEUP, 0, 0);
}

fn msgWndProc(
    hwnd: c.HWND,
    msg: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.c) c.LRESULT {
    const ptr = c.GetWindowLongPtrW(hwnd, util.GWLP_USERDATA);
    if (ptr != 0) {
        const self: *App = @ptrFromInt(@as(usize, @bitCast(ptr)));
        switch (msg) {
            WM_GHOSTTY_CONFIG_ERRORS => {
                const alloc = self.core_app.alloc;
                const message: [:0]u16 = if (lparam != 0)
                    std.mem.sliceTo(@as([*:0]u16, @ptrFromInt(@as(usize, @bitCast(lparam)))), 0)
                else
                    configErrorsMessage(alloc, &self.config) catch return 0;
                defer alloc.free(message);
                self.askAboutConfigErrors(message);
                return 0;
            },

            WM_GHOSTTY_QUIT => {
                if (self.core_app.needsConfirmQuit() and
                    !Window.confirmClosing(null, .app))
                {
                    return 0;
                }
                SaveState.save(self);
                self.quit();
                return 0;
            },

            WM_GHOSTTY_REDO => {
                self.redoNow(wparam);
                return 0;
            },

            WM_GHOSTTY_CLOSE_ALL => {
                self.closeAllWindows();
                return 0;
            },

            WM_GHOSTTY_OPEN_LINK => {
                const pending: *PendingLink = @ptrFromInt(@as(usize, @bitCast(lparam)));
                defer pending.destroy(self.core_app.alloc);
                self.openUntrustedLink(pending.url, pending.plain_paths);
                return 0;
            },

            WM_GHOSTTY_EXPORT => {
                const pending: *PendingExport = @ptrFromInt(@as(usize, @bitCast(lparam)));
                defer pending.destroy(self.core_app.alloc);
                // The inspector may have closed meanwhile.
                const owner = if (c.IsWindow(pending.owner) != 0) pending.owner else null;
                _ = shell.saveAs(
                    self.core_app.alloc,
                    owner,
                    internal_os.i18n.text("Export Terminal IO Events"),
                    "ghostty-terminal-io.txt",
                    pending.contents,
                );
                return 0;
            },

            WM_GHOSTTY_WAKEUP => {
                self.core_app.tick() catch |err| {
                    log.err("error ticking app err={}", .{err});
                };
                return 0;
            },

            c.WM_HOTKEY => {
                if (self.global_keys.action(wparam)) |action| {
                    self.core_app.performAllAction(self, action) catch |err| {
                        log.warn("error performing global keybind err={}", .{err});
                    };
                }
                return 0;
            },

            c.WM_COPYDATA => {
                // Another process's data, which Windows copies for us.
                // Don't count on there being any.
                const copy_ptr: ?*const c.COPYDATASTRUCT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                const copy = copy_ptr orelse return 0;
                if (copy.dwData != Ipc.magic) return 0;
                const data: [*]const u8 = @ptrCast(copy.lpData orelse return 0);
                return @intFromBool(self.handleIpc(data[0..copy.cbData]));
            },

            Notifier.WM_NOTIFY_ICON => {
                if (self.notifier.handleMessage(lparam)) |surface| {
                    self.presentSurface(surface);
                }
                return 0;
            },

            c.WM_TIMER => if (wparam == quit_timer_id) {
                _ = c.KillTimer(hwnd, quit_timer_id);
                // Only quit if no surfaces were opened in the meantime.
                if (self.core_app.surfaces.items.len == 0) self.quit();
                return 0;
            } else if (wparam == handoff_timer_id) {
                _ = c.KillTimer(hwnd, handoff_timer_id);
                if (self.core_app.surfaces.items.len == 0) {
                    log.warn("COM started us, but no console session arrived", .{});
                    self.quit();
                }
                return 0;
            },

            WM_GHOSTTY_HANDOFF => {
                self.openHandoffs();
                return 0;
            },

            else => {},
        }
    }

    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

/// Create a new window. If a parent surface is given, the new
/// window inherits relevant properties from it (font size, cwd).
pub fn newWindow(self: *App, initial: Window.Initial) !*Window {
    const alloc = self.core_app.alloc;

    // Reserve space first: once a window adopts a moved tab, destroying
    // it on failure would also destroy that tab.
    try self.windows.ensureUnusedCapacity(alloc, 1);
    const window = try alloc.create(Window);
    window.init(self, initial) catch |err| {
        alloc.destroy(window);
        return err;
    };

    // From here on the window owns itself: destroying it frees it.
    self.windows.appendAssumeCapacity(window);
    window.show();
    return window;
}

/// The window that was most recently active, if any.
pub fn activeWindow(self: *App) ?*Window {
    const fg = c.GetForegroundWindow();
    for (self.windows.items) |window| {
        if (window.hwnd == fg) return window;
    }
    if (self.core_app.focusedSurface()) |surface| return surface.rt_surface.window;
    if (self.windows.items.len > 0) return self.windows.items[self.windows.items.len - 1];
    return null;
}

/// Play the configured bell sound, if any.
pub fn playBellAudio(self: *App) void {
    const path = self.config.@"bell-audio-path" orelse return;
    self.bell_audio.play(self.core_app.alloc, path, self.config.@"bell-audio-volume");
}

/// Handle a request from +new-window or +new-tab. The data is only valid
/// during this call.
fn handleIpc(self: *App, data: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(self.core_app.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const request = Ipc.decode(alloc, data) catch |err| {
        log.warn("invalid IPC request err={}", .{err});
        return false;
    };
    const overrides: Overrides = if (request.arguments) |args|
        Overrides.parse(alloc, args) catch return false
    else
        .none;
    log.debug("IPC request kind={} surface={}", .{ request.kind, request.surface_id });

    // Hidden windows have no taskbar button, so without a global keybind
    // for toggle_visibility there was no way to get them back: starting
    // Ghostty again (which sends us this) only added a window. Like
    // macOS showing a hidden app's windows when it's opened again, it
    // now brings them back too.
    if (request.kind != .toggle_quick_terminal and self.showHiddenWindows()) {
        log.info("showing the windows toggle_visibility hid", .{});
        self.hidden_active = null;
    }

    switch (request.kind) {
        .new_window => {
            const window = self.newWindow(.{ .overrides = overrides }) catch |err| {
                log.warn("error opening window from IPC err={}", .{err});
                return false;
            };
            window.present(window.activeSurface());
        },

        .toggle_quick_terminal => self.toggleQuickTerminal() catch |err| {
            log.warn("error toggling the quick terminal from IPC err={}", .{err});
            return false;
        },

        .new_tab => {
            // The window of the given surface, or the active window.
            const window = window: {
                if (request.surface_id != 0) {
                    for (self.core_app.surfaces.items) |rt_surface| {
                        if (rt_surface.core().id == request.surface_id) break :window rt_surface.window;
                    }
                }
                break :window self.activeWindow();
            } orelse {
                _ = self.newWindow(.{ .overrides = overrides }) catch return false;
                return true;
            };
            const tab = window.addTabWith(null, null, overrides) catch |err| {
                log.warn("error opening tab from IPC err={}", .{err});
                return false;
            };
            window.present(tab.focused);
        },
    }
    return true;
}

/// Bring the given surface to the front, if it still exists.
pub fn presentSurface(self: *App, surface: *CoreSurface) void {
    for (self.core_app.surfaces.items) |rt_surface| {
        if (rt_surface.core() == surface) {
            rt_surface.window.present(rt_surface);
            return;
        }
    }
}

/// Activate the window before or after the given one, in creation order.
fn gotoWindow(self: *App, from: *Window, direction: apprt.action.GotoWindow) bool {
    const idx = std.mem.indexOfScalar(*Window, self.windows.items, from) orelse return false;
    const next = cycleWindow(self.windows.items, idx, direction) orelse return false;
    const window = self.windows.items[next];
    window.present(window.activeSurface());
    return true;
}

/// The index of the window `direction` of the one at `from`, wrapping
/// around, or null if there's no other. The quick terminal is skipped:
/// it's toggled, not cycled to, and may be hidden.
fn cycleWindow(windows: []const *Window, from: usize, direction: apprt.action.GotoWindow) ?usize {
    const len = windows.len;
    var i = from;
    for (1..len) |_| {
        i = switch (direction) {
            .next => (i + 1) % len,
            .previous => (i + len - 1) % len,
        };
        if (!windows[i].quick) return i;
    }
    return null;
}

test cycleWindow {
    const testing = std.testing;
    // Only `quick` is read.
    var storage: [4]Window = undefined;
    for (&storage, [_]bool{ false, true, false, false }) |*w, quick| w.quick = quick;
    const windows = [_]*Window{ &storage[0], &storage[1], &storage[2], &storage[3] };

    // Next and previous wrap around, past the quick terminal.
    try testing.expectEqual(@as(?usize, 2), cycleWindow(&windows, 0, .next));
    try testing.expectEqual(@as(?usize, 0), cycleWindow(&windows, 3, .next));
    try testing.expectEqual(@as(?usize, 3), cycleWindow(&windows, 0, .previous));
    try testing.expectEqual(@as(?usize, 0), cycleWindow(&windows, 2, .previous));
    // From the quick terminal, the windows beside it.
    try testing.expectEqual(@as(?usize, 2), cycleWindow(&windows, 1, .next));
    try testing.expectEqual(@as(?usize, 0), cycleWindow(&windows, 1, .previous));
    // One window and the quick terminal: nowhere to go from the window.
    try testing.expectEqual(@as(?usize, null), cycleWindow(windows[0..2], 0, .next));
    try testing.expectEqual(@as(?usize, null), cycleWindow(windows[0..2], 0, .previous));
    try testing.expectEqual(@as(?usize, 0), cycleWindow(windows[0..2], 1, .next));
    try testing.expectEqual(@as(?usize, null), cycleWindow(windows[0..1], 0, .next));
}

/// Whether windows let the desktop show through the terminal background.
pub fn translucent(self: *const App) bool {
    return self.config.@"background-opacity" < 1 and !self.background_opaque;
}

/// Like macOS, switch all windows between their translucent background
/// and an opaque one. The renderer keeps drawing with the configured
/// opacity; surfaces paint the background color beneath it instead.
fn toggleBackgroundOpacity(self: *App) void {
    if (self.config.@"background-opacity" >= 1) return;
    self.background_opaque = !self.background_opaque;
    for (self.windows.items) |window| window.configChanged();
    for (self.core_app.surfaces.items) |surface| {
        _ = c.InvalidateRect(surface.hwnd, null, c.TRUE);
    }
}

/// Show the quick terminal, creating it if needed, or hide it if it's
/// in front.
fn toggleQuickTerminal(self: *App) !void {
    const window = self.quick_terminal orelse {
        self.quick_terminal = try self.newWindow(.quick);
        return;
    };
    if (window.quickShowing() and c.GetForegroundWindow() == window.hwnd) {
        window.hideQuick();
    } else {
        window.showQuick();
    }
}

/// Like macOS: hide all windows if one of them is active, otherwise
/// show them all and activate the one that was active.
fn toggleVisibility(self: *App) void {
    const fg = c.GetForegroundWindow();
    const active = for (self.windows.items) |window| {
        if (window.hwnd == fg) break window;
    } else null;

    log.debug("toggle visibility hide={}", .{active != null});
    if (active) |window| {
        self.hidden_active = window;
        for (self.windows.items) |w| {
            w.hidden_by_toggle = c.IsWindowVisible(w.hwnd) != 0;
            _ = c.ShowWindow(w.hwnd, c.SW_HIDE);
        }
        return;
    }

    _ = self.showHiddenWindows();
    const target = if (self.hidden_active) |hidden|
        if (std.mem.indexOfScalar(*Window, self.windows.items, hidden) != null) hidden else null
    else
        null;
    self.hidden_active = null;
    const window = target orelse self.activeWindow() orelse return;
    window.present(window.activeSurface());
}

/// Show the windows toggle_visibility hid, without activating any. Only
/// those come back: a quick terminal that was hidden stays hidden.
/// Returns whether there were any.
fn showHiddenWindows(self: *App) bool {
    var any = false;
    for (self.windows.items) |w| if (w.hidden_by_toggle) {
        w.hidden_by_toggle = false;
        _ = c.ShowWindow(w.hwnd, c.SW_SHOWNA);
        any = true;
    };
    return any;
}

/// Called by a window when it's destroyed, to remove it from our list.
pub fn windowDestroyed(self: *App, window: *Window) void {
    if (self.hidden_active == window) self.hidden_active = null;
    if (self.quick_terminal == window) self.quick_terminal = null;
    // Keep the creation order for goto_window.
    removeWindow(&self.windows, window);
    removeWindow(&self.closed_windows, window);
    removeWindow(&self.reopened_windows, window);

    // Closed windows can't outlive the last open one: the app quits once
    // their terminals are gone too.
    const open = for (self.windows.items) |w| {
        if (!w.quick) break true;
    } else false;
    if (!open) self.releaseClosedWindows();
}

/// Start the quit timer, which quits the app (if configured to) once
/// the last surface has been closed, possibly after a delay.
///
/// Note: this is deliberately not named `startQuitTimer`, which main
/// calls before `run` if it exists. We handle having no windows at
/// startup in `run` instead.
fn armQuitTimer(self: *App) void {
    if (!self.config.@"quit-after-last-window-closed") return;

    const delay = self.config.@"quit-after-last-window-closed-delay" orelse {
        self.quit();
        return;
    };

    if (c.SetTimer(self.msg_hwnd, quit_timer_id, delay.asMilliseconds(), null) == 0) {
        log.warn("failed to start quit timer, quitting now err={}", .{c.GetLastError()});
        self.quit();
    }
}

/// Quit the application. This closes all windows and exits the
/// message loop.
fn quit(self: *App) void {
    if (self.quitting) return;
    self.quitting = true;
    c.PostQuitMessage(0);
}

/// Close all windows, asking for confirmation if any surface
/// has a running process (and the config requests it).
fn closeAllWindows(self: *App) void {
    if (self.core_app.needsConfirmQuit() and
        !Window.confirmClosing(null, .all_windows))
    {
        return;
    }

    SaveState.save(self);
    self.closing_all = true;
    defer self.closing_all = false;
    self.releaseClosedWindows();
    while (self.windows.items.len > 0) {
        self.windows.items[self.windows.items.len - 1].destroy();
    }
}

pub fn performAction(
    self: *App,
    target: apprt.Target,
    comptime action: apprt.Action.Key,
    value: apprt.Action.Value(action),
) !bool {
    switch (action) {
        // Keybindings ask from the core's key handling, which goes on
        // using the core surface after we return, so a dialog here would
        // let it be destroyed underneath. We ask once this is done.
        .quit => if (c.PostMessageW(self.msg_hwnd, WM_GHOSTTY_QUIT, 0, 0) == 0) {
            log.warn("couldn't post quit", .{});
            return false;
        },

        .new_window => _ = try self.newWindow(.{ .parent = switch (target) {
            .app => null,
            .surface => |v| v,
        } }),

        // The terminal whose key binding asked for this closes too, while
        // the core is still handling the key, so we close later.
        .close_all_windows => _ = c.PostMessageW(self.msg_hwnd, WM_GHOSTTY_CLOSE_ALL, 0, 0),

        .close_window => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.close(),
        },

        .new_tab => switch (target) {
            .app => {
                // Open a tab in the most recently active window, or a
                // new window if we have none.
                if (self.activeWindow()) |window| {
                    _ = try window.addTab(null);
                } else {
                    _ = try self.newWindow(.{ .parent = null });
                }
            },
            .surface => |v| _ = try v.rt_surface.window.addTab(v),
        },

        .close_tab => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.closeTabs(v.rt_surface, value),
        },

        .goto_tab => switch (target) {
            .app => return false,
            .surface => |v| return v.rt_surface.window.gotoTab(value),
        },

        .move_tab => switch (target) {
            .app => return false,
            .surface => |v| return v.rt_surface.window.moveTab(value.amount),
        },

        .move_tab_to_new_window => switch (target) {
            .app => return false,
            .surface => |v| return try v.rt_surface.window.moveTabToNewWindow(v.rt_surface),
        },

        .new_split => switch (target) {
            .app => return false,
            .surface => |v| {
                const tab = v.rt_surface.window.tabOf(v.rt_surface) orelse return false;
                try tab.split(v.rt_surface, value);
            },
        },

        .goto_split => switch (target) {
            .app => return false,
            .surface => |v| {
                const tab = v.rt_surface.window.tabOf(v.rt_surface) orelse return false;
                return tab.gotoSplit(v.rt_surface, value);
            },
        },

        .resize_split => switch (target) {
            .app => return false,
            .surface => |v| {
                const window = v.rt_surface.window;
                const tab = window.tabOf(v.rt_surface) orelse return false;
                return try tab.resizeSplit(v.rt_surface, value, window.surfaceArea());
            },
        },

        .equalize_splits => switch (target) {
            .app => return false,
            .surface => |v| {
                const tab = v.rt_surface.window.tabOf(v.rt_surface) orelse return false;
                try tab.equalize();
            },
        },

        .toggle_split_zoom => switch (target) {
            .app => return false,
            .surface => |v| {
                const tab = v.rt_surface.window.tabOf(v.rt_surface) orelse return false;
                return tab.toggleZoom(v.rt_surface);
            },
        },

        .quit_timer => switch (value) {
            .start => self.armQuitTimer(),
            .stop => _ = c.KillTimer(self.msg_hwnd, quit_timer_id),
        },

        // For `window-subtitle`, which shows the working directory.
        .pwd => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.surfaceTitleChanged(v.rt_surface),
        },

        .set_title => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setTitle(value.title),
        },

        .set_tab_title => switch (target) {
            .app => return false,
            .surface => |v| {
                const tab = v.rt_surface.window.tabOf(v.rt_surface) orelse return false;
                tab.setTitleOverride(value.title);
            },
        },

        .set_window_title => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.setTitleOverride(value.title),
        },

        .prompt_title => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.promptTitle(value),
        },

        .copy_title_to_clipboard => switch (target) {
            .app => return false,
            .surface => |v| return try v.rt_surface.copyTitleToClipboard(),
        },

        .mouse_shape => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setMouseShape(value),
        },

        .cell_size => switch (target) {
            .app => return false,
            .surface => |v| {
                const surface = v.rt_surface;
                const old = surface.cell_size;
                surface.cell_size = value;
                if (old != null and (old.?.width != value.width or old.?.height != value.height)) {
                    surface.window.cellSizeChanged(surface);
                }
            },
        },

        .color_change => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.colorChanged(value),
        },

        .show_on_screen_keyboard => switch (target) {
            .app => return false,
            .surface => |v| return shell.toggleTouchKeyboard(v.rt_surface.window.hwnd),
        },

        // The inspector asks while it holds the terminal's lock, so the
        // dialog's message loop would stop the terminal and could deadlock
        // on it. The contents are only valid during this call, so we copy
        // them and ask once this message is done.
        .export_terminal_io => switch (target) {
            .app => return false,
            .surface => |v| {
                const pending = PendingExport.create(
                    self.core_app.alloc,
                    if (v.rt_surface.inspector) |window| window.hwnd else v.rt_surface.window.hwnd,
                    value.contents,
                ) catch return false;
                if (c.PostMessageW(self.msg_hwnd, WM_GHOSTTY_EXPORT, 0, @bitCast(@intFromPtr(pending))) == 0) {
                    pending.destroy(self.core_app.alloc);
                    return false;
                }
            },
        },

        .inspector => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.controlInspector(value),
        },

        .render_inspector => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.queueInspectorRender(),
        },

        .toggle_command_palette => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.toggleCommandPalette(),
        },

        // Like macOS, closing a tab or split can be undone for a while.
        .undo => return self.undo(target),
        .redo => return self.redo(target),

        .toggle_tab_overview => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.toggleTabOverview(),
        },

        .start_search => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.startSearch(value.needle),
        },

        .end_search => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.endSearch(),
        },

        .search_total => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setSearchTotal(value.total),
        },

        .search_selected => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setSearchSelected(value.selected),
        },

        .readonly => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setReadonly(value),
        },

        .renderer_health => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setRendererHealth(value),
        },

        .key_sequence => switch (target) {
            .app => return false,
            .surface => |v| try v.rt_surface.keySequence(value),
        },

        .key_table => switch (target) {
            .app => return false,
            .surface => |v| try v.rt_surface.keyTable(value),
        },

        .scrollbar => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.scrollbar.update(value),
        },

        // The core holds the renderer mutex here, so the surface tells
        // screen readers later.
        .selection_changed => switch (target) {
            .app => return false,
            .surface => |v| _ = c.PostMessageW(v.rt_surface.hwnd, Surface.WM_GHOSTTY_SELECTION_CHANGED, 0, 0),
        },

        .mouse_over_link => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setMouseOverLink(value.url),
        },

        .mouse_visibility => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setMouseVisibility(value == .visible),
        },

        .toggle_visibility => self.toggleVisibility(),

        .toggle_quick_terminal => try self.toggleQuickTerminal(),

        .toggle_background_opacity => self.toggleBackgroundOpacity(),

        .goto_window => switch (target) {
            .app => return false,
            .surface => |v| return self.gotoWindow(v.rt_surface.window, value),
        },

        .present_terminal => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.present(v.rt_surface),
        },

        .float_window => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.setFloating(value),
        },

        .toggle_window_decorations => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.toggleDecorations(),
        },

        .toggle_maximize => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.toggleMaximize(),
        },

        .toggle_fullscreen => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.toggleFullscreen(),
        },

        .initial_size => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.setInitialSize(value.width, value.height),
        },

        .reset_window_size => switch (target) {
            .app => return false,
            .surface => |v| return v.rt_surface.window.resetSize(),
        },

        .resize_window => switch (target) {
            .app => return false,
            .surface => |v| return v.rt_surface.window.resizeTerminal(value),
        },

        .size_limit => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.window.setSizeLimit(value),
        },

        .ring_bell => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.ringBell(),
        },

        .progress_report => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.setProgressReport(value),
        },

        .command_finished => switch (target) {
            .app => return false,
            .surface => |v| v.rt_surface.commandFinished(value),
        },

        .desktop_notification => self.notifier.send(switch (target) {
            .app => null,
            .surface => |v| v,
        }, value.title, value.body),

        .open_url => self.openUrl(value),

        .config_change => switch (target) {
            .surface => |v| v.rt_surface.configChanged(value.config),

            // For app updates, we update our core config. We need to
            // clone it because the caller owns the param.
            .app => if (value.config.clone(self.core_app.alloc)) |config| {
                self.config.deinit();
                self.config = config;
                self.global_keys.update(&self.config);
                // `window-theme` may force another scheme. The core ignores
                // a report of the scheme it has, so this doesn't loop.
                self.updateColorScheme();
                for (self.windows.items) |window| window.configChanged();
            } else |err| {
                log.err("error updating app config err={}", .{err});
            },
        },

        .reload_config => try self.reloadConfig(target, value),

        .set_window_theme => {
            self.window_theme_override = value;
            self.updateColorScheme();
            for (self.windows.items) |window| window.configChanged();
        },

        .open_config => {
            const alloc = self.core_app.alloc;
            const path = configpkg.edit.openPath(alloc) catch |err| {
                log.err("error opening config path err={}", .{err});
                return true;
            };
            defer alloc.free(path);
            shell.openFile(alloc, path);
        },

        // Unimplemented
        else => {
            log.debug("unimplemented action={}", .{action});
            return false;
        },
    }

    return true;
}

/// The window theme in effect: `window-theme`, unless `set_window_theme`
/// chose another.
pub fn windowTheme(self: *const App) configpkg.Config.WindowTheme {
    return switch (self.window_theme_override) {
        .config => self.config.@"window-theme",
        .system => .system,
        .light => .light,
        .dark => .dark,
    };
}

/// Tell the core whether Windows uses the light or dark app mode, which
/// picks the theme of `theme = light:...,dark:...` and answers color
/// scheme queries. The core ignores reports that don't change the scheme.
/// Like GTK, a `light` or `dark` window theme forces it.
pub fn updateColorScheme(self: *App) void {
    const scheme = colorScheme(self.windowTheme(), Window.systemUsesDarkTheme());
    self.core_app.colorSchemeEvent(self, scheme) catch |err| {
        log.warn("error updating app color scheme err={}", .{err});
    };
    for (self.core_app.surfaces.items) |surface| {
        surface.core().colorSchemeCallback(scheme) catch |err| {
            log.warn("unable to tell surface about color scheme change err={}", .{err});
        };
    }
}

/// The color scheme for a window theme, as GTK's style manager makes it: a
/// `light` or `dark` theme (from `window-theme` or `set_window_theme`)
/// forces its own, and the others follow the app mode. (GTK's `auto` and
/// `ghostty` only prefer the background's, which a system with its own
/// preference, as Windows always has, overrides.)
fn colorScheme(theme: configpkg.Config.WindowTheme, system_dark: bool) apprt.ColorScheme {
    return switch (theme) {
        .light => .light,
        .dark => .dark,
        .auto, .ghostty, .system => if (system_dark) .dark else .light,
    };
}

test colorScheme {
    const testing = std.testing;
    for ([_]bool{ false, true }) |dark| {
        try testing.expectEqual(apprt.ColorScheme.light, colorScheme(.light, dark));
        try testing.expectEqual(apprt.ColorScheme.dark, colorScheme(.dark, dark));
        const system: apprt.ColorScheme = if (dark) .dark else .light;
        try testing.expectEqual(system, colorScheme(.auto, dark));
        try testing.expectEqual(system, colorScheme(.ghostty, dark));
        try testing.expectEqual(system, colorScheme(.system, dark));
    }
}

fn reloadConfig(
    self: *App,
    target: apprt.action.Target,
    opts: apprt.action.ReloadConfig,
) !void {
    // A soft reload just re-applies our current config.
    if (opts.soft) {
        switch (target) {
            .app => try self.core_app.updateConfig(self, &self.config),
            .surface => |core_surface| try core_surface.updateConfig(&self.config),
        }
        return;
    }

    // Load our configuration
    var config = try Config.load(self.core_app.alloc);
    defer config.deinit();

    switch (target) {
        .app => try self.core_app.updateConfig(self, &config),
        .surface => |core_surface| try core_surface.updateConfig(&config),
    }

    if (config._diagnostics.items().len > 0) {
        // Reloading can come from a keybinding, so, as for quitting, we
        // ask once the core's call returns.
        const message = try configErrorsMessage(self.core_app.alloc, &config);
        if (c.PostMessageW(self.msg_hwnd, WM_GHOSTTY_CONFIG_ERRORS, 0, @bitCast(@intFromPtr(message.ptr))) == 0) {
            self.core_app.alloc.free(message);
        }
        return;
    }

    // Like GTK, tell each window.
    if (config.@"app-notifications".@"config-reload") {
        for (self.windows.items) |window| {
            if (window.tabs.items.len > 0) window.activeSurface().showToast(internal_os.i18n.text("Reloaded the configuration"));
        }
    }
}

/// What GTK's configuration errors dialog says, which has translations.
fn configErrorsText() Dialog.Text {
    const msgids: Dialog.Text = .{
        .title = "Configuration Errors",
        .message = "One or more configuration errors were found. Please review the errors below, and either reload your configuration or ignore these errors.",
        .accept = "Reload Configuration",
        .reject = "Ignore",
    };
    return msgids.translated() orelse msgids;
}

/// Like GTK, list configuration errors and offer to reload the
/// configuration, for example after fixing them.
fn configErrorsMessage(alloc: Allocator, config: *const Config) ![:0]u16 {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    const writer = &text.writer;
    try writer.print("{s}\n\n", .{configErrorsText().message});

    // Long lists don't fit a message box.
    const max_shown = 15;
    const diagnostics = config._diagnostics.items();
    for (diagnostics[0..@min(diagnostics.len, max_shown)]) |diag| {
        try writer.print("{f}\n", .{diag});
    }
    if (diagnostics.len > max_shown) {
        try writer.print("...and {d} more\n", .{diagnostics.len - max_shown});
    }
    return try util.utf16Alloc(alloc, text.written());
}

test configErrorsMessage {
    const testing = std.testing;
    var config = try Config.default(testing.allocator);
    defer config.deinit();
    const arena = config._arena.?.allocator();
    for (0..17) |i| try config._diagnostics.append(arena, .{
        .key = try std.fmt.allocPrintSentinel(arena, "key-{d}", .{i}, 0),
        .message = "is wrong",
    });

    const message = try configErrorsMessage(testing.allocator, &config);
    defer testing.allocator.free(message);
    const text = try std.unicode.utf16LeToUtf8Alloc(testing.allocator, message);
    defer testing.allocator.free(text);

    // What to do about them, the first 15, then how many more there are.
    try testing.expect(std.mem.startsWith(u8, text, "One or more configuration errors were found. "));
    try testing.expect(std.mem.indexOf(u8, text, "ignore these errors.\n\nkey-0") != null);
    try testing.expect(std.mem.indexOf(u8, text, "key-0") != null);
    try testing.expect(std.mem.indexOf(u8, text, "key-14") != null);
    try testing.expect(std.mem.indexOf(u8, text, "key-15") == null);
    try testing.expect(std.mem.endsWith(u8, text, "...and 2 more\n"));
}

fn askAboutConfigErrors(self: *App, message: [:0]const u16) void {
    const owner = if (self.activeWindow()) |window| window.hwnd else null;
    const text = configErrorsText();
    if (Dialog.ask(owner, text.title, message.ptr, text.accept, text.reject, .accept)) {
        self.reloadConfig(.app, .{ .soft = false }) catch |err| {
            log.err("error reloading config err={}", .{err});
        };
    }
}

/// Open a URL or path with the default handler. Links from terminal
/// output are checked first (see link.zig).
fn openUrl(self: *App, value: apprt.action.OpenUrl) void {
    const alloc = self.core_app.alloc;
    switch (value.kind) {
        .text, .html => {
            const url16 = util.utf16Alloc(alloc, value.url) catch return;
            defer alloc.free(url16);
            shellOpen(url16);
            return;
        },
        .unknown, .osc8 => {},
    }

    // The core asks us to open links while it holds the terminal's lock,
    // and a dialog's message loop would then deadlock on it (painting
    // needs the lock), so check and ask once this message is done.
    const pending = PendingLink.create(alloc, value.url, value.kind == .unknown) catch return;
    if (c.PostMessageW(self.msg_hwnd, WM_GHOSTTY_OPEN_LINK, 0, @bitCast(@intFromPtr(pending))) == 0) {
        pending.destroy(alloc);
    }
}

const PendingLink = struct {
    url: []const u8,
    plain_paths: bool,

    fn create(alloc: Allocator, url: []const u8, plain_paths: bool) Allocator.Error!*PendingLink {
        const self = try alloc.create(PendingLink);
        errdefer alloc.destroy(self);
        self.* = .{ .url = try alloc.dupe(u8, url), .plain_paths = plain_paths };
        return self;
    }

    fn destroy(self: *PendingLink, alloc: Allocator) void {
        alloc.free(self.url);
        alloc.destroy(self);
    }
};

/// Open a window for a console session handed to us (Handoff.zig), once
/// the call that handed it returns.
pub fn handOff(self: *App, pending: Handoff.Pending) void {
    self.pending_handoffs.append(self.core_app.alloc, pending) catch {
        pending.discard(self.core_app.alloc);
        return;
    };
    _ = c.PostMessageW(self.msg_hwnd, WM_GHOSTTY_HANDOFF, 0, 0);
}

fn openHandoffs(self: *App) void {
    const alloc = self.core_app.alloc;
    // In the order they came, so their windows open in that order too.
    while (self.pending_handoffs.items.len > 0) {
        const pending = self.pending_handoffs.orderedRemove(0);
        defer if (pending.title) |title| alloc.free(title);
        self.next_handoff = pending.handoff;
        self.next_show = pending.show;
        const window = self.newWindow(.{ .parent = null }) catch |err| window: {
            log.warn("error opening a window for a console session err={}", .{err});
            break :window null;
        };
        self.next_show = null;
        // The window's surface takes it; if none did, nobody will.
        if (self.next_handoff) |left| {
            Handoff.close(left);
            self.next_handoff = null;
            continue;
        }
        // The title it starts with, as the terminal's own title, so the
        // program's titles replace it.
        if (window) |w| if (pending.title) |title| {
            w.activeSurface().setTitle(title);
        };
    }
}

const PendingExport = struct {
    owner: c.HWND,
    contents: []const u8,

    fn create(alloc: Allocator, owner: c.HWND, contents: []const u8) Allocator.Error!*PendingExport {
        const self = try alloc.create(PendingExport);
        errdefer alloc.destroy(self);
        self.* = .{ .owner = owner, .contents = try alloc.dupe(u8, contents) };
        return self;
    }

    fn destroy(self: *PendingExport, alloc: Allocator) void {
        alloc.free(self.contents);
        alloc.destroy(self);
    }
};

fn openUntrustedLink(self: *App, url: []const u8, plain_paths: bool) void {
    const alloc = self.core_app.alloc;
    const decision = link.check(alloc, url, plain_paths) catch return;
    defer decision.deinit(alloc);
    const owner = if (self.activeWindow()) |window| window.hwnd else null;
    switch (decision) {
        .allow => |target| shellOpen(target),
        .confirm => |target| if (self.confirmLink(owner, url)) shellOpen(target),
        .deny => |reason| {
            log.warn("not opening link reason={t}", .{reason});
            self.showBlockedLink(owner, url, reason);
        },
    }
}

fn shellOpen(target: [:0]const u16) void {
    const open = std.unicode.utf8ToUtf16LeStringLiteral("open");
    const result = c.ShellExecuteW(null, open, target.ptr, null, null, c.SW_SHOWNORMAL);
    if (@intFromPtr(result) <= 32) {
        log.warn("failed to open url={f} result={}", .{
            std.unicode.fmtUtf16Le(target),
            @intFromPtr(result),
        });
    }
}

/// Ask before opening a link whose scheme goes to another app.
fn confirmLink(self: *App, owner: c.HWND, url: []const u8) bool {
    const alloc = self.core_app.alloc;
    const shown = link.display(alloc, url) catch return false;
    defer alloc.free(shown);
    const text = std.fmt.allocPrint(
        alloc,
        "Open this link?\n\n{s}\n\nIt will be opened by the app that handles \"{s}:\" links.",
        .{ shown, url[0 .. std.mem.indexOfScalar(u8, url, ':') orelse 0] },
    ) catch return false;
    defer alloc.free(text);
    const text16 = util.utf16Alloc(alloc, text) catch return false;
    defer alloc.free(text16);
    // No translations for this one's text, so its buttons are English too.
    return Dialog.ask(owner, "Open Link", text16.ptr, "Open Link", "Cancel", .reject);
}

fn showBlockedLink(self: *App, owner: c.HWND, url: []const u8, reason: link.Reason) void {
    const alloc = self.core_app.alloc;
    const shown = link.display(alloc, url) catch return;
    defer alloc.free(shown);
    const text = std.fmt.allocPrint(
        alloc,
        "Ghostty didn't open this link.\n\n{s}\n\n{s}",
        .{ shown, reason.message() },
    ) catch return;
    defer alloc.free(text);
    const text16 = util.utf16Alloc(alloc, text) catch return;
    defer alloc.free(text16);
    _ = c.MessageBoxW(
        owner,
        text16.ptr,
        std.unicode.utf8ToUtf16LeStringLiteral("Link Blocked"),
        c.MB_OK | c.MB_ICONWARNING,
    );
}

/// Send the given IPC to a running Ghostty. Returns `true` if the action was
/// able to be performed, `false` otherwise.
pub fn performIpc(
    alloc: Allocator,
    target: apprt.ipc.Target,
    comptime action: apprt.ipc.Action.Key,
    value: apprt.ipc.Action.Value(action),
) (Allocator.Error || apprt.ipc.Errors)!bool {
    return switch (action) {
        .new_window => try Ipc.send(alloc, target, .{
            .kind = .new_window,
            .arguments = toConst(value.arguments),
        }),
        .new_tab => try Ipc.send(alloc, target, .{
            .kind = .new_tab,
            .surface_id = value.surface_id,
            .arguments = toConst(value.arguments),
        }),
        .toggle_quick_terminal => try Ipc.send(alloc, target, .{ .kind = .toggle_quick_terminal }),
    };
}

fn toConst(args: ?[][:0]const u8) ?[]const []const u8 {
    const v = args orelse return null;
    return @ptrCast(v);
}

/// Redraw the inspector for the given surface. The inspector isn't
/// supported on Windows yet.
pub fn redrawInspector(_: *App, _: *Surface) void {}
