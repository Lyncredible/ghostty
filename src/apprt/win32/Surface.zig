//! A terminal surface. Each surface is a child window that the renderer
//! presents into, and which receives keyboard and mouse input.
const Surface = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const apprt = @import("../../apprt.zig");
const configpkg = @import("../../config.zig");
const global = @import("../../global.zig");
const input = @import("../../input.zig");
const renderer = @import("../../renderer.zig");
const terminal = @import("../../terminal/main.zig");
const CoreSurface = @import("../../Surface.zig");

const util = @import("util.zig");
const c = util.c;
const key = @import("key.zig");
const App = @import("App.zig");
const Window = @import("Window.zig");
const Dialog = @import("Dialog.zig");
const DimOverlay = @import("DimOverlay.zig");
const BellBorder = @import("BellBorder.zig");
const TitleDialog = @import("TitleDialog.zig");
const LinkPreview = @import("LinkPreview.zig");
const ProgressBar = @import("ProgressBar.zig");
const Scrollbar = @import("Scrollbar.zig");
const Badge = @import("Badge.zig");
const SearchBar = @import("SearchBar.zig");
const clipboard = @import("clipboard.zig");
const Overrides = @import("Overrides.zig");
const Menu = @import("Menu.zig");
const elevation = @import("elevation.zig");
const CommandPalette = @import("CommandPalette.zig");
const InspectorWindow = @import("InspectorWindow.zig");
const drop = @import("drop.zig");
const SplitDrag = @import("SplitDrag.zig");
const Accessibility = @import("Accessibility.zig");
const internal_os = @import("../../os/main.zig");
const i18n = internal_os.i18n;
const ptypkg = @import("../../pty.zig");
const windows = internal_os.windows;

const log = std.log.scoped(.win32);

app: *App,

/// The window that hosts this surface.
window: *Window,

/// The child window we render to and receive input on.
hwnd: c.HWND,

/// The core surface. This is only valid while `core_initialized` is true.
core_surface: CoreSurface,
core_initialized: bool = false,

/// Current size of the surface in pixels.
size: apprt.SurfaceSize,

/// Current content scale (DPI / 96).
content_scale: apprt.ContentScale,

/// The last known cursor position, in pixels.
cursor_pos: apprt.CursorPos = .{ .x = -1, .y = -1 },

/// Ctrl+wheel notches not yet applied to the font size: touchpads and
/// high resolution wheels send fractions of a notch.
pending_zoom: f64 = 0,

/// Horizontal wheel notches not yet scrolled. The core rounds horizontal
/// wheel offsets to whole columns, which would drop a touchpad's
/// fractions.
pending_hscroll: f64 = 0,

/// Whether we're tracking the mouse to get WM_MOUSELEAVE.
tracking_mouse: bool = false,

/// Whether the core left the last right button press to us, so we show
/// the context menu when it's released.
context_menu_pending: bool = false,

/// The buttons we've told the core are pressed.
buttons_down: std.EnumSet(input.MouseButton) = .empty,

/// The cursor to show when the mouse is over us, and whether it's hidden.
cursor: c.HCURSOR,
cursor_hidden: bool = false,

/// The current title, if one was set.
title: ?[:0]const u8 = null,

/// A title set by the user, which takes precedence over `title`.
title_override: ?[:0]const u8 = null,

/// Bell behavior from this surface's config, including conditional config.
bell_features: configpkg.Config.BellFeatures = .{},

/// True from a bell until this surface is focused or receives key input.
/// This drives the `title` and `border` bell features.
bell_pending: bool = false,

/// The background and foreground colors set by the terminal (OSC 10 and
/// 11), which the tab bar follows. Null for the configured colors.
background_color: ?terminal.color.RGB = null,
foreground_color: ?terminal.color.RGB = null,
notify_on_command_finish: configpkg.Config.NotifyOnCommandFinish = .never,
notify_on_command_finish_action: configpkg.Config.NotifyOnCommandFinishAction = .{},
notify_on_command_finish_after: configpkg.Config.Duration = .{ .duration = 5 * std.time.ns_per_s },

/// The most recent terminal progress report, expiring after 15 seconds.
progress_style: bool = true,
progress_report: ?terminal.osc.Command.ProgressReport = null,
progress_value: ?u8 = null,
progress_expires_at: u64 = 0,
/// The bar along our top that shows it, as GTK and macOS have.
progress_bar: ProgressBar = .{},

/// Whether anyone can see this surface: shown (in the active tab, not
/// hidden by a zoomed split) and its window not minimized.
seen: bool = true,

dim_overlay: DimOverlay = .{},
bell_border: BellBorder = .{},
link_preview: LinkPreview = .{},
scrollbar: Scrollbar = .{},

/// Indicators for read-only mode, active key tables and sequences, and
/// renderer failures.
readonly_badge: Badge = .{},
key_badge: Badge = .{},
health_badge: Badge = .{},

/// A short message that hides itself, like GTK's toasts.
toast_badge: Badge = .{},

/// Our UI Automation provider, for screen readers.
accessibility: ?*Accessibility = null,

/// When we last got key input, in GetTickCount64 milliseconds.
last_key_ms: u64 = 0,

/// The vertical position of an ongoing touch pan, in screen pixels.
pan_y: ?c_int = null,

/// The handle to drag this split elsewhere, and the highlight where a
/// dragged split would drop on us.
drag_handle: SplitDrag.Handle = .{},
drop_zone: SplitDrag.DropZone = .{},

/// The terminal size shown while resizing, per resize-overlay.
resize_badge: Badge = .{},
resize_overlay: configpkg.Config.ResizeOverlay = .@"after-first",
resize_overlay_ms: u32 = 750,

/// The grid size from the last resize, null before the first.
last_grid: ?struct { columns: u32, rows: u32 } = null,

/// The size of a cell in pixels, from the core, for window-step-resize.
cell_size: ?apprt.action.CellSize = null,
search_bar: SearchBar = .{},
command_palette: CommandPalette = .{},

/// The terminal inspector's window, while it's open.
inspector: ?*InspectorWindow = null,

/// The search state from the core, shown in the search bar.
search_total: ?usize = null,
search_selected: ?usize = null,

/// Active key tables (innermost last) and the pending key sequence, as
/// display labels.
key_tables: std.ArrayList([:0]const u8) = .empty,
key_sequence: std.ArrayList([:0]const u8) = .empty,

/// An explicitly selected command, owned by this surface and inherited by splits.
shell: ?configpkg.Command = null,

/// The shell our command runs, which decides how dropped files' paths are
/// quoted (and translated, for WSL).
drop_shell: drop.Shell = .windows,

/// A clipboard request waiting for the user's answer, which we ask for from
/// WM_GHOSTTY_CONFIRM_CLIPBOARD rather than while the core is calling us:
/// the dialog's message loop can destroy this surface (the shell exits),
/// and the core would then go on using it.
pending_clipboard: ?PendingClipboard = null,

/// Whether we've posted ourselves a message to ask before closing.
close_pending: bool = false,

/// A pending high surrogate from a standalone WM_CHAR.
high_surrogate: ?u16 = null,

/// The number of split trees referencing this surface. The surface is
/// destroyed when the last reference is released. See `ref`.
ref_count: usize = 0,

pub const Options = struct {
    /// The surface to inherit properties from, if any.
    parent: ?*CoreSurface = null,

    /// The context the surface is being created in.
    context: apprt.surface.NewSurfaceContext = .window,

    shell: ?configpkg.Command = null,

    /// Overrides from +new-window or +new-tab. These only apply to this
    /// surface, not to splits from it.
    overrides: Overrides = .none,
};

/// Allocate and initialize a new surface in the given window. The
/// surface starts with no references; it's destroyed when the last
/// split tree holding it releases it, or with `destroy`.
pub fn create(window: *Window, opts: Options) !*Surface {
    const alloc = window.app.core_app.alloc;
    const self = try alloc.create(Surface);
    errdefer alloc.destroy(self);
    try self.init(window.app, window, opts);
    return self;
}

/// Deinitialize and free the surface, and destroy its window.
pub fn destroy(self: *Surface) void {
    const alloc = self.app.core_app.alloc;
    const hwnd = self.hwnd;
    self.deinit();
    _ = c.DestroyWindow(hwnd);
    alloc.destroy(self);
}

// The functions below implement the view interface for SplitTree.

pub fn ref(self: *Surface) *Surface {
    self.ref_count += 1;
    return self;
}

pub fn unref(self: *Surface) void {
    std.debug.assert(self.ref_count > 0);
    self.ref_count -= 1;
    if (self.ref_count == 0) self.destroy();
}

pub fn eql(self: *const Surface, other: *const Surface) bool {
    return self == other;
}

pub fn init(self: *Surface, app: *App, window: *Window, opts: Options) !void {
    const alloc = app.core_app.alloc;

    self.* = .{
        .app = app,
        .window = window,
        .hwnd = undefined,
        .core_surface = undefined,
        .size = .{ .width = 0, .height = 0 },
        .content_scale = .{ .x = 1, .y = 1 },
        .cursor = util.loadSystemCursor(util.IDC_IBEAM),
    };

    // Where a new tab's surface goes, so that laying it out (or a split
    // half of it) moves it less. Moving a new surface took the window
    // manager about 10 ms of each new tab.
    const area = window.surfaceArea();

    const hwnd = c.CreateWindowExW(
        0,
        App.surface_class,
        null,
        c.WS_CHILD | c.WS_VISIBLE | c.WS_CLIPSIBLINGS,
        area.left,
        area.top,
        area.right - area.left,
        area.bottom - area.top,
        window.hwnd,
        null,
        app.hinstance,
        null,
    ) orelse {
        log.err("failed to create surface window err={}", .{c.GetLastError()});
        return error.CreateWindowFailed;
    };
    errdefer _ = c.DestroyWindow(hwnd);
    self.hwnd = hwnd;
    _ = c.SetWindowLongPtrW(hwnd, util.GWLP_USERDATA, @bitCast(@intFromPtr(self)));

    self.content_scale = self.queryContentScale();
    self.size = self.querySize();

    // Add ourselves to the list of surfaces on the app.
    try app.core_app.addSurface(self);
    errdefer app.core_app.deleteSurface(self);

    // Get our new surface config
    var config = try apprt.surface.newConfig(app.core_app, &app.config, opts.context);
    defer config.deinit();
    self.shell = if (opts.shell) |shell| try shell.clone(alloc) else null;
    errdefer if (self.shell) |shell| shell.deinit(alloc);
    if (self.shell) |shell| {
        config.command = shell;
        config.@"initial-command" = null;

        // A Windows shell chosen from the menu (Command Prompt, say) can't
        // start in a WSL directory inherited from a WSL terminal, and Exec
        // would start WSL there instead, as it does for the configured
        // command. So it starts where new windows do.
        if (dropsWslDirectory(alloc, shell, config.@"working-directory")) {
            config.@"working-directory" = app.config.@"working-directory";
        }
    }
    opts.overrides.apply(&config);
    self.drop_shell = if (config.command) |command| dropShell(command) else .windows;
    self.bell_features = config.@"bell-features";
    self.notify_on_command_finish = config.@"notify-on-command-finish";
    self.notify_on_command_finish_action = config.@"notify-on-command-finish-action";
    self.notify_on_command_finish_after = config.@"notify-on-command-finish-after";
    self.progress_style = config.@"progress-style";
    try self.scrollbar.init(hwnd, app.hinstance, &config, self, scrollToRow);
    errdefer self.scrollbar.deinit();
    // The dim overlay, bell border and link preview make their windows
    // when they first show, in their places above the scrollbar, as if
    // they were made here in this order before it.
    try self.dim_overlay.init(hwnd, app.hinstance, &config, .{
        &self.bell_border.hwnd,
        &self.link_preview.hwnd,
        &self.scrollbar.hwnd,
    });
    errdefer self.dim_overlay.deinit();
    self.dim_overlay.resize(@intCast(self.size.width), @intCast(self.size.height));
    self.bell_border.init(hwnd, app.hinstance, .{ &self.link_preview.hwnd, &self.scrollbar.hwnd });
    errdefer self.bell_border.deinit();
    self.bell_border.resize(@intCast(self.size.width), @intCast(self.size.height));
    self.link_preview.init(hwnd, app.hinstance, &config, &self.scrollbar.hwnd);
    errdefer self.link_preview.deinit(alloc);
    // Badges make their windows when they first show, just below the
    // scrollbar, as if they were made here.
    self.readonly_badge.init(hwnd, app.hinstance, &config, .top_right, self.scrollbar.hwnd);
    errdefer self.readonly_badge.deinit(alloc);
    self.key_badge.init(hwnd, app.hinstance, &config, .bottom_center, self.scrollbar.hwnd);
    errdefer self.key_badge.deinit(alloc);
    self.health_badge.init(hwnd, app.hinstance, &config, .center, self.scrollbar.hwnd);
    errdefer self.health_badge.deinit(alloc);
    self.toast_badge.init(hwnd, app.hinstance, &config, .bottom_center, self.scrollbar.hwnd);
    errdefer self.toast_badge.deinit(alloc);
    self.resize_badge.init(hwnd, app.hinstance, &config, .center, self.scrollbar.hwnd);
    errdefer self.resize_badge.deinit(alloc);
    self.progress_bar.init(hwnd, app.hinstance, self.scrollbar.hwnd);
    errdefer self.progress_bar.deinit();
    self.drop_zone.init(hwnd, app.hinstance, &config);
    errdefer self.drop_zone.deinit();
    self.drag_handle.init(self, app.hinstance, &config);
    errdefer self.drag_handle.deinit();
    self.accessibility = Accessibility.create(alloc, self) catch null;
    errdefer if (self.accessibility) |a| a.detach();
    self.updateResizeOverlay(&config);
    c.DragAcceptFiles(hwnd, c.TRUE);

    // A vertical one finger pan on a touch screen scrolls, with inertia,
    // rather than selecting text with emulated mouse input.
    var gesture: c.GESTURECONFIG = .{
        .dwID = c.GID_PAN,
        .dwWant = c.GC_PAN_WITH_SINGLE_FINGER_VERTICALLY | c.GC_PAN_WITH_INERTIA,
        .dwBlock = c.GC_PAN_WITH_SINGLE_FINGER_HORIZONTALLY | c.GC_PAN_WITH_GUTTER,
    };
    _ = c.SetGestureConfig(hwnd, 0, 1, &gesture, @sizeOf(c.GESTURECONFIG));
    self.search_bar.init(hwnd, app.hinstance, &config, self, searchEvent, searchKey);
    errdefer self.search_bar.deinit();
    self.command_palette.init(hwnd, app.hinstance, &config, self, commandPaletteChoice);
    errdefer self.command_palette.deinit();

    // Initialize our surface now that we have the stable pointer.
    try self.core_surface.init(
        alloc,
        &config,
        app.core_app,
        app,
        self,
    );
    self.core_initialized = true;
    errdefer {
        self.core_initialized = false;
        self.core_surface.deinit();
    }
    self.core_surface.setParentWindow(@intFromPtr(window.hwnd));
    self.showResizeOverlay();

    // Inherit the font size of our parent if configured.
    if (opts.parent) |parent| {
        if (app.config.@"window-inherit-font-size") {
            try self.core_surface.setFontSize(parent.font_size);
        }
    }
}

pub fn deinit(self: *Surface) void {
    const alloc = self.app.core_app.alloc;

    // Detach from our window first so that no more messages reach us.
    _ = c.SetWindowLongPtrW(self.hwnd, util.GWLP_USERDATA, 0);
    if (self.pending_clipboard) |pending| {
        pending.discard();
        pending.deinit(alloc);
    }
    self.dim_overlay.deinit();
    self.bell_border.deinit();
    self.link_preview.deinit(alloc);
    self.scrollbar.deinit();
    self.readonly_badge.deinit(alloc);
    self.key_badge.deinit(alloc);
    self.health_badge.deinit(alloc);
    _ = c.KillTimer(self.hwnd, toast_timer_id);
    self.toast_badge.deinit(alloc);
    _ = c.KillTimer(self.hwnd, resize_timer_id);
    _ = c.KillTimer(self.hwnd, accessibility_timer_id);
    self.resize_badge.deinit(alloc);
    _ = c.KillTimer(self.hwnd, progress_timer_id);
    self.progress_bar.deinit();
    self.drag_handle.deinit();
    self.drop_zone.deinit();
    if (self.accessibility) |a| a.detach();
    self.accessibility = null;
    self.closeInspector();
    self.search_bar.deinit();
    self.command_palette.deinit();
    clearLabels(alloc, &self.key_tables);
    self.key_tables.deinit(alloc);
    clearLabels(alloc, &self.key_sequence);
    self.key_sequence.deinit(alloc);

    if (self.title) |v| alloc.free(v);
    if (self.title_override) |v| alloc.free(v);

    // Remove ourselves from the list of known surfaces in the app.
    self.app.core_app.deleteSurface(self);
    self.app.notifier.withdraw(&self.core_surface);

    // Clean up our core surface so that all the rendering and IO stop.
    if (self.core_initialized) {
        self.core_initialized = false;
        self.core_surface.deinit();
    }
    if (self.shell) |shell| shell.deinit(alloc);
}

pub fn core(self: *Surface) *CoreSurface {
    return &self.core_surface;
}

/// The console session for our terminal to show, if one was handed to us
/// for this surface (see Handoff.zig). The core calls this once, as it
/// creates our terminal, and takes ownership.
pub fn takeConsoleHandoff(self: *Surface) ?ptypkg.ConsoleHandoff {
    const handoff = self.app.next_handoff;
    self.app.next_handoff = null;
    return handoff;
}

pub fn rtApp(self: *const Surface) *App {
    return self.app;
}

/// Close this surface. If `process_active` is true then the user is
/// asked for confirmation first.
pub fn close(self: *Surface, process_active: bool) void {
    if (!process_active) {
        self.window.closeSurface(self);
        return;
    }

    // The core asks from its key handling, which goes on using the core
    // surface after we return, so a dialog here would let it be destroyed
    // underneath (the shell exiting meanwhile). Ask once this message is
    // done instead.
    if (self.close_pending) return;
    if (c.PostMessageW(self.hwnd, WM_GHOSTTY_CONFIRM_CLOSE, 0, 0) == 0) {
        log.warn("couldn't ask to close the terminal", .{});
        return;
    }
    self.close_pending = true;
}

fn confirmClose(self: *Surface) void {
    self.close_pending = false;
    const hwnd = self.hwnd;
    const identity = c.GetWindowLongPtrW(hwnd, util.GWLP_USERDATA);
    if (!Window.confirmClosing(self.window, .terminal)) return;

    // We may have been closed while the dialog was open.
    if (c.GetWindowLongPtrW(hwnd, util.GWLP_USERDATA) != identity) return;

    self.window.closeSurface(self);
}

pub fn getTitle(self: *Surface) ?[:0]const u8 {
    return self.title;
}

pub fn setTitle(self: *Surface, title: [:0]const u8) void {
    const alloc = self.app.core_app.alloc;
    if (self.title) |v| alloc.free(v);
    self.title = alloc.dupeSentinel(u8, title, 0) catch null;
    self.window.surfaceTitleChanged(self);
}

/// The title to show: the user's override if set, else the terminal's.
pub fn effectiveTitle(self: *const Surface) ?[:0]const u8 {
    return self.title_override orelse self.title;
}

/// Set or clear (with null or an empty title) the user's title override.
pub fn setTitleOverride(self: *Surface, title: ?[]const u8) void {
    const alloc = self.app.core_app.alloc;
    if (self.title_override) |v| alloc.free(v);
    self.title_override = null;
    if (title) |v| if (v.len > 0) {
        self.title_override = alloc.dupeSentinel(u8, v, 0) catch null;
    };
    self.window.surfaceTitleChanged(self);
}

/// Prompt for a new surface, tab or window title override. The core asks
/// from its key handling, so, as for `close`, we ask once that's done.
pub fn promptTitle(self: *Surface, kind: apprt.action.PromptTitle) void {
    if (c.PostMessageW(self.hwnd, WM_GHOSTTY_PROMPT_TITLE, @intCast(@backingInt(kind)), 0) == 0) {
        log.warn("couldn't ask for a title", .{});
    }
}

fn showTitlePrompt(self: *Surface, kind: apprt.action.PromptTitle) !void {
    const alloc = self.app.core_app.alloc;
    const window = self.window;
    const initial: []const u8 = switch (kind) {
        .surface => self.effectiveTitle() orelse "",
        .tab => (window.tabOf(self) orelse return).title(),
        .window => window.title_override orelse window.activeTab().title(),
    };

    const hwnd = self.hwnd;
    const identity = c.GetWindowLongPtrW(hwnd, util.GWLP_USERDATA);
    const title = try TitleDialog.prompt(alloc, window.hwnd, kind, initial) orelse return;
    defer alloc.free(title);

    // We may have been closed while the dialog was open.
    if (c.GetWindowLongPtrW(hwnd, util.GWLP_USERDATA) != identity) return;
    switch (kind) {
        .surface => self.setTitleOverride(title),
        .tab => if (self.window.tabOf(self)) |tab| tab.setTitleOverride(title),
        .window => self.window.setTitleOverride(title),
    }
}

pub fn setReadonly(self: *Surface, value: apprt.action.Readonly) void {
    var buf: [128]u8 = undefined;
    self.readonly_badge.set(self.app.core_app.alloc, switch (value) {
        .on => std.fmt.bufPrint(&buf, "\u{1F512} {s}", .{i18n.text("Read-only")}) catch "\u{1F512}",
        .off => null,
    });
}

pub fn setRendererHealth(self: *Surface, health: renderer.Health) void {
    self.health_badge.set(self.app.core_app.alloc, switch (health) {
        .healthy => null,
        .unhealthy => "Unable to render this terminal. The graphics device may have been reset.",
    });
}

pub fn keySequence(self: *Surface, value: apprt.action.KeySequence) !void {
    const alloc = self.app.core_app.alloc;
    switch (value) {
        .trigger => |trigger| {
            const label = try std.fmt.allocPrintSentinel(alloc, "{f}", .{trigger}, 0);
            errdefer alloc.free(label);
            try self.key_sequence.append(alloc, label);
        },
        .end => clearLabels(alloc, &self.key_sequence),
    }
    self.updateKeyBadge();
}

pub fn keyTable(self: *Surface, value: apprt.action.KeyTable) !void {
    const alloc = self.app.core_app.alloc;
    switch (value) {
        .activate => |name| {
            const label = try alloc.dupeSentinel(u8, name, 0);
            errdefer alloc.free(label);
            try self.key_tables.append(alloc, label);
        },
        .deactivate => if (self.key_tables.pop()) |label| alloc.free(label),
        .deactivate_all => clearLabels(alloc, &self.key_tables),
    }
    self.updateKeyBadge();
}

fn clearLabels(alloc: Allocator, labels: *std.ArrayList([:0]const u8)) void {
    for (labels.items) |label| alloc.free(label);
    labels.clearRetainingCapacity();
}

/// Show the active key tables and pending sequence, like GTK:
/// "table > inner › ctrl+a b".
fn updateKeyBadge(self: *Surface) void {
    const alloc = self.app.core_app.alloc;
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    const w = &text.writer;
    for (self.key_tables.items, 0..) |label, i| {
        if (i > 0) w.writeAll(" > ") catch return;
        w.writeAll(label) catch return;
    }
    if (self.key_tables.items.len > 0 and self.key_sequence.items.len > 0) {
        w.writeAll(" \u{203A} ") catch return;
    }
    for (self.key_sequence.items, 0..) |label, i| {
        if (i > 0) w.writeByte(' ') catch return;
        w.writeAll(label) catch return;
    }
    self.key_badge.set(alloc, text.written());
}

/// The smallest size, in pixels, this terminal is laid out at in a split:
/// one cell and the window padding, like GTK, so that resizing a split
/// never hides a terminal.
pub fn splitMinSize(self: *const Surface) struct { width: c_int, height: c_int } {
    if (!self.core_initialized) return .{ .width = 1, .height = 1 };
    const cell = self.core_surface.size.cell;
    const config = &self.app.config;
    const dpi: f64 = @floatFromInt(c.GetDpiForWindow(self.hwnd));
    return .{
        .width = minSide(cell.width, config.@"window-padding-x".top_left, config.@"window-padding-x".bottom_right, dpi),
        .height = minSide(cell.height, config.@"window-padding-y".top_left, config.@"window-padding-y".bottom_right, dpi),
    };
}

/// A cell and the padding on both sides (in points, rounded down to
/// pixels like the core's padding), saturated.
fn minSide(cell: u32, before: u32, after: u32, dpi: f64) c_int {
    const scale = dpi / 72;
    const pixels = @as(f64, @floatFromInt(@max(cell, 1))) +
        @floor(@as(f64, @floatFromInt(before)) * scale) +
        @floor(@as(f64, @floatFromInt(after)) * scale);
    return util.saturate(c_int, pixels);
}

test minSide {
    const testing = std.testing;
    // A 19 pixel cell with 2 points each side at 192 DPI (5.33 pixels).
    try testing.expectEqual(@as(c_int, 19 + 5 + 5), minSide(19, 2, 2, 192));
    try testing.expectEqual(@as(c_int, 10), minSide(10, 0, 0, 96));
    // No cell yet, and padding too large for a window.
    try testing.expectEqual(@as(c_int, 1), minSide(0, 0, 0, 96));
    try testing.expectEqual(std.math.maxInt(c_int), minSide(10, std.math.maxInt(u32), 0, 96));
}

/// Show the search bar, for the start_search action.
pub fn startSearch(self: *Surface, needle: []const u8) void {
    self.search_bar.show(needle);
}

/// Hide the search bar, for the end_search action.
pub fn endSearch(self: *Surface) void {
    const had_focus = self.search_bar.edit != null and c.GetFocus() == self.search_bar.edit;
    self.search_bar.hide();
    self.search_total = null;
    self.search_selected = null;
    if (had_focus) _ = c.SetFocus(self.hwnd);
}

pub fn setSearchTotal(self: *Surface, total: ?usize) void {
    self.search_total = total;
    self.search_bar.setCount(self.search_selected, total);
}

pub fn setSearchSelected(self: *Surface, selected: ?usize) void {
    self.search_selected = selected;
    self.search_bar.setCount(selected, self.search_total);
}

/// The color to paint beneath the renderer's translucent background so
/// that together they look like the opaque background color, for
/// toggle_background_opacity.
///
/// The compositor blends premultiplied, gamma encoded colors. With linear
/// alpha blending the renderer premultiplies in linear space and gamma
/// encodes the result, so its background comes out as encode(a * lin(bg))
/// rather than a * bg, and we compensate for that.
fn opaqueUnderlay(self: *const Surface) c.COLORREF {
    const config = &self.app.config;
    const bg = config.background;
    const alpha: f32 = @floatCast(@max(0, @min(1, config.@"background-opacity")));
    if (alpha >= 1) return util.rgb(bg.r, bg.g, bg.b);
    const linear = config.@"alpha-blending".isLinear();
    return util.rgb(
        underlay(bg.r, alpha, linear),
        underlay(bg.g, alpha, linear),
        underlay(bg.b, alpha, linear),
    );
}

/// The channel value beneath `alpha` of `value` that composites to `value`.
fn underlay(value: u8, alpha: f32, linear: bool) u8 {
    const v = @as(f32, @floatFromInt(value)) / 255;
    const top = if (linear) srgbEncode(alpha * srgbDecode(v)) else alpha * v;
    const under = std.math.clamp((v - top) / (1 - alpha), 0, 1);
    return @intFromFloat(@round(under * 255));
}

fn srgbDecode(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn srgbEncode(v: f32) f32 {
    return if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

test underlay {
    const testing = std.testing;

    // Gamma space blending: the renderer's half is half the color.
    try testing.expectEqual(@as(u8, 192), underlay(192, 0.5, false));

    // Linear blending: the renderer's half is encode(0.5 * lin(192)), about
    // 141, so beneath it we need about 2 * (192 - 141).
    try testing.expectEqual(@as(u8, 103), underlay(192, 0.5, true));
    try testing.expectEqual(@as(u8, 0), underlay(0, 0.5, true));
}

/// Whether a command starts WSL. For a shell command line, this looks at
/// the program, the first word, which may be quoted.
fn dropShell(command: configpkg.Command) drop.Shell {
    const program = switch (command) {
        .direct => |args| if (args.len > 0) args[0] else return .windows,
        .shell => |line| program: {
            const trimmed = std.mem.trimStart(u8, line, " \t");
            if (std.mem.startsWith(u8, trimmed, "\"")) {
                const end = std.mem.indexOfScalarPos(u8, trimmed, 1, '"') orelse trimmed.len;
                break :program trimmed[1..end];
            }
            const end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
            break :program trimmed[0..end];
        },
    };
    return shellOf(program) orelse .windows;
}

/// Which shell a program is, by its path or file name, or null if it
/// isn't one we know.
fn shellOf(program: []const u8) ?drop.Shell {
    if (internal_os.wsl.isWsl(program)) return .wsl;

    const base = std.fs.path.basename(program);
    const name = if (std.ascii.endsWithIgnoreCase(base, ".exe")) base[0 .. base.len - 4] else base;
    if (std.ascii.eqlIgnoreCase(name, "cmd")) return .windows;
    for ([_][]const u8{ "powershell", "pwsh" }) |shell| {
        if (std.ascii.eqlIgnoreCase(name, shell)) return .powershell;
    }
    for ([_][]const u8{ "bash", "sh", "dash", "zsh", "ksh", "fish" }) |shell| {
        if (std.ascii.eqlIgnoreCase(name, shell)) return .posix;
    }
    return null;
}

/// The shell that the terminal's current program runs under, which isn't
/// always the one we started (cmd running pwsh). Null if there's none
/// among its Windows processes.
fn currentShell(self: *Surface) ?drop.Shell {
    const pid = self.core_surface.getProcessInfo(.foreground_pid) orelse return null;
    const alloc = self.app.core_app.alloc;
    const list = windows.processes(alloc) catch return null;
    defer alloc.free(list);

    const own = windows.GetCurrentProcessId();
    var current: ?*const windows.ProcessEntry = for (list) |*entry| {
        if (entry.pid == pid) break entry;
    } else null;
    while (current) |entry| : (current = windows.parentProcess(list, entry.pid)) {
        if (entry.pid == own) return null;
        var name_buf: [260 * 3]u8 = undefined;
        const len = std.unicode.utf16LeToUtf8(&name_buf, entry.exeName()) catch continue;
        if (shellOf(name_buf[0..len])) |shell| return shell;
    }
    return null;
}

test dropShell {
    const testing = std.testing;
    try testing.expectEqual(.wsl, dropShell(.{ .shell = "wsl.exe -d Ubuntu" }));
    try testing.expectEqual(.wsl, dropShell(.{ .shell = "\"C:\\Windows\\System32\\wsl.exe\" ~" }));
    try testing.expectEqual(.windows, dropShell(.{ .shell = "cmd.exe" }));
    try testing.expectEqual(.powershell, dropShell(.{ .shell = "pwsh.exe -NoLogo" }));
    try testing.expectEqual(.powershell, dropShell(.{ .shell = "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\"" }));
    try testing.expectEqual(.powershell, dropShell(.{ .direct = &.{"powershell"} }));
    try testing.expectEqual(.posix, dropShell(.{ .shell = "\"C:\\Program Files\\Git\\bin\\bash.exe\" --login" }));
    try testing.expectEqual(.windows, dropShell(.{ .shell = "python" }));
}

/// Scroll for a touch pan gesture. Returns false for other gestures,
/// which go to DefWindowProc.
fn panGesture(self: *Surface, lparam: c.LPARAM) bool {
    var info: c.GESTUREINFO = undefined;
    info.cbSize = @sizeOf(c.GESTUREINFO);
    const handle = util.handle(c.HGESTUREINFO, lparam);
    if (c.GetGestureInfo(handle, &info) == 0) return false;
    if (info.dwID != c.GID_PAN) return false;
    defer _ = c.CloseGestureInfoHandle(handle);

    const y: c_int = info.ptsLocation.y;
    if (info.dwFlags & c.GF_BEGIN != 0) {
        self.pan_y = y;
        return true;
    }
    const last = self.pan_y orelse y;
    self.pan_y = if (info.dwFlags & c.GF_END != 0) null else y;

    // Content follows the finger: moving down shows earlier lines, which
    // is a positive (upward) scroll for the core.
    const dy = y - last;
    if (dy != 0 and self.core_initialized) {
        self.core_surface.scrollCallback(0, @floatFromInt(dy), .{ .precision = true }) catch |err| {
            log.err("error in scroll callback err={}", .{err});
        };
    }
    return true;
}

/// Paste the paths of files dropped on us, quoted for our shell.
fn dropFiles(self: *Surface, hdrop: c.HDROP) void {
    defer c.DragFinish(hdrop);
    if (!self.core_initialized) return;

    var arena: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const count = c.DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
    var paths: std.ArrayList([]const u8) = .empty;
    for (0..count) |i| {
        const len = c.DragQueryFileW(hdrop, @intCast(i), null, 0);
        if (len == 0) continue;
        const buf = alloc.alloc(u16, len + 1) catch return;
        // What it copied, which a failure makes less than it said.
        const copied = c.DragQueryFileW(hdrop, @intCast(i), buf.ptr, len + 1);
        const path = util.utf8Alloc(alloc, buf[0..@min(copied, len)]) catch return;
        paths.append(alloc, path) catch return;
    }
    if (paths.items.len == 0) return;

    const text = drop.text(alloc, paths.items, self.currentShell() orelse self.drop_shell) catch return;
    self.completeClipboardText(.{ .paste = .standard }, text, false);
}

/// With focus-follows-mouse, take focus from another terminal in our
/// window when the mouse moves over us. We check that the cursor really
/// moved, since resizing a split under a still cursor also sends
/// WM_MOUSEMOVE, and we never take focus from anything but a terminal,
/// such as a search field or the command palette.
fn focusFollowsMouse(self: *Surface, wparam: c.WPARAM) void {
    if (!self.app.config.@"focus-follows-mouse") return;
    const buttons = c.MK_LBUTTON | c.MK_RBUTTON | c.MK_MBUTTON;
    if (wparam & buttons != 0) return;
    if (c.GetForegroundWindow() != self.window.hwnd) return;
    const focus = c.GetFocus() orelse return;
    if (focus == self.hwnd) return;

    var class: [64]u16 = undefined;
    const len: usize = @intCast(@max(0, c.GetClassNameW(focus, &class, class.len)));
    if (!std.mem.eql(u16, class[0..len], App.surface_class)) return;
    _ = c.SetFocus(self.hwnd);
}

/// The terminal's background or foreground color changed.
pub fn colorChanged(self: *Surface, change: apprt.action.ColorChange) void {
    const color: terminal.color.RGB = .{ .r = change.r, .g = change.g, .b = change.b };
    switch (change.kind) {
        .background => self.background_color = color,
        .foreground => self.foreground_color = color,
        else => return,
    }
    self.window.tab_bar.invalidate();
}

/// Show, hide, or toggle the terminal inspector's window.
pub fn controlInspector(self: *Surface, mode: apprt.action.Inspector) void {
    const show = switch (mode) {
        .toggle => self.inspector == null,
        .show => true,
        .hide => false,
    };
    if (!show) return self.closeInspector();
    if (self.inspector) |window| return window.present();
    self.inspector = InspectorWindow.create(self) catch |err| {
        log.err("error opening the inspector err={}", .{err});
        return;
    };
}

/// Close the terminal inspector's window, if it's open.
pub fn closeInspector(self: *Surface) void {
    const window = self.inspector orelse return;
    self.inspector = null;
    window.destroy();
}

/// Redraw the terminal inspector, if it's open.
pub fn queueInspectorRender(self: *Surface) void {
    if (self.inspector) |window| window.queueRender();
}

/// Show the command palette, or hide it if it's open.
pub fn toggleCommandPalette(self: *Surface) void {
    // From the tab overview, we switch to the commands.
    if (self.command_palette.visible()) {
        const overview = self.command_palette.contents == .terminals;
        self.command_palette.hide();
        if (!overview) return;
    }

    // Every terminal can be focused from the palette.
    var arena: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    var targets: std.ArrayList(CommandPalette.Target) = .empty;
    for (self.app.core_app.surfaces.items) |surface| {
        if (!surface.core_initialized) continue;
        // Closed tabs kept for undo can't be focused.
        if (surface.window.tabOf(surface) == null) continue;
        targets.append(alloc, .{
            .surface = &surface.core_surface,
            .title = surface.effectiveTitle() orelse i18n.text("Untitled"),
            .pwd = surface.core_surface.pwd(alloc) catch null,
        }) catch break;
    }
    self.command_palette.show(self.app.core_app.alloc, &self.app.config, .commands, targets.items);
}

/// Show the tabs of our window to switch between, like the GTK tab
/// overview, or hide them if they're shown. It's the command palette
/// listing only the focused terminal of each tab.
pub fn toggleTabOverview(self: *Surface) void {
    if (self.command_palette.visible()) {
        const overview = self.command_palette.contents == .terminals;
        self.command_palette.hide();
        if (overview) return;
    }

    var arena: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    var targets: std.ArrayList(CommandPalette.Target) = .empty;
    for (self.window.tabs.items, 1..) |tab, i| {
        const surface = tab.focused;
        if (!surface.core_initialized) continue;
        targets.append(alloc, .{
            .surface = &surface.core_surface,
            .title = std.fmt.allocPrint(alloc, "Tab {d}: {s}", .{ i, tab.title() }) catch break,
            .pwd = surface.core_surface.pwd(alloc) catch null,
        }) catch break;
    }
    self.command_palette.show(self.app.core_app.alloc, &self.app.config, .terminals, targets.items);
}

/// Called by the command palette when the user chooses an entry.
fn commandPaletteChoice(ctx: *anyopaque, choice: CommandPalette.Choice) void {
    const self: *Surface = @ptrCast(@alignCast(ctx));
    switch (choice) {
        .action => |action| self.performMenuAction(action),
        // presentSurface ignores a terminal that has closed since.
        .surface => |surface| self.app.presentSurface(surface),
    }
}

/// Called by the search bar for user input.
fn searchEvent(ctx: *anyopaque, event: SearchBar.Event) void {
    const self: *Surface = @ptrCast(@alignCast(ctx));
    if (!self.core_initialized) return;
    const action: input.Binding.Action = switch (event) {
        .changed => |needle| .{ .search = needle },
        .next => .{ .navigate_search = .next },
        .previous => .{ .navigate_search = .previous },
        .close => .end_search,
    };
    _ = self.core_surface.performBindingAction(action) catch |err| {
        log.warn("error performing search action err={}", .{err});
    };
}

/// Called by the search bar for a key its field doesn't use: if it's
/// bound, the binding is performed as if the terminal had focus. A
/// binding that would also send the key to the terminal (`unconsumed:`,
/// or `performable:` when it can't be performed) is left to the field.
fn searchKey(ctx: *anyopaque, wparam: c.WPARAM, lparam: c.LPARAM) bool {
    const self: *Surface = @ptrCast(@alignCast(ctx));
    if (!self.core_initialized) return false;
    const vk: c.UINT = @intCast(wparam & 0xFFFF);
    const l: usize = @bitCast(lparam);
    const native = key.nativeKeycode(wparam, lparam);
    const scancode: c.UINT = native & 0xFF;
    const mods = key.currentMods();

    // The key's text for matching a binding, as in keyEvent: without
    // Ctrl, the key's own; Alt's characters are matched by the
    // unshifted codepoint.
    var utf8_buf: [32]u8 = undefined;
    const utf8: []const u8 = if (mods.ctrl and !(mods.alt and key.altGr()))
        key.textWithoutCtrl(vk, scancode, &utf8_buf)
    else
        "";
    const event: input.KeyEvent = .{
        .action = if ((l >> 30) & 1 != 0) .repeat else .press,
        .key = key.physicalKey(native),
        .mods = mods,
        .consumed_mods = .{ .shift = mods.shift and utf8.len > 0 and !std.ascii.isControl(utf8[0]) },
        .utf8 = utf8,
        .unshifted_codepoint = key.unshiftedCodepoint(vk, scancode),
    };
    const flags = self.core_surface.keyEventIsBinding(event) orelse return false;
    if (!flags.consumed or flags.performable) return false;

    // The field doesn't get the characters TranslateMessage queued.
    var peeked: c.MSG = undefined;
    while (c.PeekMessageW(&peeked, self.search_bar.edit, c.WM_CHAR, c.WM_DEADCHAR, c.PM_REMOVE) != 0 or
        c.PeekMessageW(&peeked, self.search_bar.edit, c.WM_SYSCHAR, c.WM_SYSDEADCHAR, c.PM_REMOVE) != 0)
    {}
    _ = self.core_surface.keyCallback(event) catch |err| {
        log.err("error in key callback err={}", .{err});
    };
    return true;
}

/// Called by the scrollbar while dragging its thumb.
fn scrollToRow(ctx: *anyopaque, row: usize) void {
    const self: *Surface = @ptrCast(@alignCast(ctx));
    if (!self.core_initialized) return;
    _ = self.core_surface.performBindingAction(.{ .scroll_to_row = row }) catch |err| {
        log.warn("error scrolling err={}", .{err});
    };
}

/// Show the URL under the mouse, or hide it if empty.
pub fn setMouseOverLink(self: *Surface, url: []const u8) void {
    self.link_preview.setUrl(self.app.core_app.alloc, url, .{
        .x = @intFromFloat(self.cursor_pos.x),
        .y = @intFromFloat(self.cursor_pos.y),
    });
}

/// Copy the effective title to the clipboard.
pub fn copyTitleToClipboard(self: *Surface) !bool {
    const title = self.effectiveTitle() orelse return false;
    if (title.len == 0) return false;
    try writeClipboardText(self.app.core_app.alloc, self.hwnd, title, null, &.{});
    return true;
}

/// Apply runtime settings that aren't handled by the core surface.
pub fn configChanged(self: *Surface, config: *const configpkg.Config) void {
    self.bell_features = config.@"bell-features";
    if (!self.bell_features.title and !self.bell_features.border and self.bell_pending) {
        self.setBellPending(false);
    } else {
        self.updateBellBorder();
    }
    self.notify_on_command_finish = config.@"notify-on-command-finish";
    self.notify_on_command_finish_action = config.@"notify-on-command-finish-action";
    self.notify_on_command_finish_after = config.@"notify-on-command-finish-after";
    self.progress_style = config.@"progress-style";
    self.window.updateTaskbarProgress();
    self.updateProgressBar();
    self.link_preview.updateConfig(config);
    self.scrollbar.updateConfig(config);
    self.readonly_badge.updateConfig(config);
    self.key_badge.updateConfig(config);
    self.health_badge.updateConfig(config);
    self.toast_badge.updateConfig(config);
    self.resize_badge.updateConfig(config);
    self.drag_handle.updateConfig(config);
    self.drop_zone.updateConfig(config);
    self.updateResizeOverlay(config);
    self.search_bar.updateConfig(config);
    self.command_palette.updateConfig(config);
    self.dim_overlay.updateConfig(config) catch |err| {
        log.err("error updating split dimming err={}", .{err});
    };
}

pub fn ringBell(self: *Surface) void {
    if (self.bell_features.system) _ = c.MessageBeep(c.MB_OK);
    if (self.bell_features.audio) self.app.playBellAudio();
    if (self.bell_features.attention) self.window.requestAttention();
    if (self.bell_features.title or self.bell_features.border) {
        self.window.surfaceBell(self);
    }
}

/// Set or clear the pending bell and update its indicators.
pub fn setBellPending(self: *Surface, pending: bool) void {
    if (self.bell_pending == pending) return;
    self.bell_pending = pending;
    self.updateBellBorder();
    self.window.updateBellIndicators();
}

/// Show the bell border while a bell is pending, if enabled.
pub fn updateBellBorder(self: *Surface) void {
    self.bell_border.setVisible(self.bell_pending and self.bell_features.border);
}

pub fn commandFinished(self: *Surface, value: apprt.Action.Value(.command_finished)) void {
    const notify = switch (self.notify_on_command_finish) {
        .never => false,
        .unfocused => c.GetFocus() != self.hwnd,
        .always => true,
    };
    if (!notify or value.duration.lte(self.notify_on_command_finish_after)) return;
    if (self.notify_on_command_finish_action.bell) {
        log.debug("command finished bell duration={f}", .{value.duration});
        self.ringBell();
    }
    if (self.notify_on_command_finish_action.notify) {
        self.notifyCommandFinished(value);
    }
}

fn notifyCommandFinished(self: *Surface, value: apprt.Action.Value(.command_finished)) void {
    const title = if (value.exit_code) |code|
        if (code == 0) i18n.text("Command Succeeded") else i18n.text("Command Failed")
    else
        i18n.text("Command Finished");

    var buf: [128]u8 = undefined;
    const duration = value.duration.round(std.time.ns_per_ms);
    const body = if (value.exit_code) |code|
        std.fmt.bufPrint(&buf, "Command took {f} and exited with code {d}.", .{ duration, code })
    else
        std.fmt.bufPrint(&buf, "Command took {f}.", .{duration});
    self.app.notifier.send(
        &self.core_surface,
        title,
        body catch "Command finished.",
    );
}

pub fn setProgressReport(self: *Surface, report: terminal.osc.Command.ProgressReport) void {
    log.debug("progress report state={} value={?}", .{ report.state, report.progress });
    if (report.state == .remove) {
        self.progress_report = null;
        self.progress_value = null;
    } else {
        self.progress_report = report;
        if (report.progress) |value| self.progress_value = value;
        self.progress_expires_at = c.GetTickCount64() + 15_000;
    }
    self.updateProgressBar();
    if (self.window.tabs.items.len > 0 and self.window.activeSurface() == self) {
        self.window.updateTaskbarProgress();
    }
}

/// Our progress report at `now`, for our bar and the taskbar: a report
/// that stops coming goes after 15 seconds, as on macOS.
pub fn progressReport(self: *Surface, now: u64) ?terminal.osc.Command.ProgressReport {
    if (self.progress_report != null and self.progress_expires_at <= now) {
        log.debug("progress report expired", .{});
        self.progress_report = null;
        self.progress_value = null;
    }
    return self.progress_report;
}

/// Show our progress report on our bar, and keep it going: the sliding
/// piece moves only while anyone can see it (and Windows animates), and
/// the bar goes when the report expires.
fn updateProgressBar(self: *Surface) void {
    _ = c.KillTimer(self.hwnd, progress_timer_id);
    const now = c.GetTickCount64();
    const report = self.progressReport(now);
    const look: ProgressBar.Look = if (self.progress_style) .of(report, self.progress_value) else .none;
    const moving = look == .sliding and self.seen and util.animations();
    const dpi: c_int = @intCast(c.GetDpiForWindow(self.hwnd));
    const rect = ProgressBar.place(look, @intCast(self.size.width), dpi, if (moving) now else ProgressBar.slide_ms / 2);
    self.progress_bar.set(rect, ProgressBar.color(look));
    if (look == .none) return;
    const wait: u64 = if (moving) progress_frame_ms else self.progress_expires_at - now;
    _ = c.SetTimer(self.hwnd, progress_timer_id, @intCast(@max(1, @min(wait, 15_000))), null);
}

/// Called by the window when this surface is shown or hidden, such as
/// when switching tabs.
pub fn setVisible(self: *Surface, visible: bool) void {
    self.seen = visible;
    self.updateProgressBar();
    if (!self.core_initialized) return;
    self.core_surface.occlusionCallback(visible) catch |err| {
        log.err("error in occlusion callback err={}", .{err});
    };
    self.core_surface.setPtyVisible(visible);
}

pub fn getContentScale(self: *const Surface) !apprt.ContentScale {
    return self.content_scale;
}

pub fn getSize(self: *const Surface) !apprt.SurfaceSize {
    return self.size;
}

pub fn getCursorPos(self: *const Surface) !apprt.CursorPos {
    return self.cursor_pos;
}

/// Tell the core the scale of the monitor we're on now, if it isn't the
/// one it has. Windows says when it changes (WM_DPICHANGED_AFTERPARENT);
/// this is for a window that missed that, see Window.syncDpi.
pub fn refreshContentScale(self: *Surface) void {
    const scale = self.queryContentScale();
    if (scale.x == self.content_scale.x and scale.y == self.content_scale.y) return;
    self.content_scale = scale;
    if (!self.core_initialized) return;
    self.core_surface.contentScaleCallback(scale) catch |err| {
        log.err("error in content scale callback err={}", .{err});
    };
}

fn queryContentScale(self: *const Surface) apprt.ContentScale {
    const dpi: f32 = @floatFromInt(c.GetDpiForWindow(self.hwnd));
    const scale = @max(1, dpi / util.USER_DEFAULT_SCREEN_DPI);
    return .{ .x = scale, .y = scale };
}

fn querySize(self: *const Surface) apprt.SurfaceSize {
    var rect: c.RECT = undefined;
    if (c.GetClientRect(self.hwnd, &rect) == 0) return .{ .width = 0, .height = 0 };
    return .{
        .width = @intCast(@max(0, rect.right - rect.left)),
        .height = @intCast(@max(0, rect.bottom - rect.top)),
    };
}

pub fn setMouseShape(self: *Surface, shape: terminal.MouseShape) void {
    const id: u16 = switch (shape) {
        .default, .context_menu, .alias, .copy, .cell => util.IDC_ARROW,
        .help => util.IDC_HELP,
        .pointer, .grab, .grabbing => util.IDC_HAND,
        .progress => util.IDC_APPSTARTING,
        .wait => util.IDC_WAIT,
        .crosshair => util.IDC_CROSS,
        .text, .vertical_text => util.IDC_IBEAM,
        .move, .all_scroll => util.IDC_SIZEALL,
        .no_drop, .not_allowed => util.IDC_NO,
        .col_resize, .e_resize, .w_resize, .ew_resize => util.IDC_SIZEWE,
        .row_resize, .n_resize, .s_resize, .ns_resize => util.IDC_SIZENS,
        .ne_resize, .sw_resize, .nesw_resize => util.IDC_SIZENESW,
        .nw_resize, .se_resize, .nwse_resize => util.IDC_SIZENWSE,
        .zoom_in, .zoom_out => util.IDC_ARROW,
    };
    self.cursor = util.loadSystemCursor(id);
    self.applyCursor();
}

pub fn setMouseVisibility(self: *Surface, visible: bool) void {
    self.cursor_hidden = !visible;
    self.applyCursor();
}

/// Apply our cursor if the mouse is currently over us.
fn applyCursor(self: *const Surface) void {
    var pt: c.POINT = undefined;
    if (c.GetCursorPos(&pt) == 0) return;
    if (c.WindowFromPoint(pt) != self.hwnd) return;
    _ = c.SetCursor(if (self.cursor_hidden) null else self.cursor);
}

pub fn supportsClipboard(
    self: *const Surface,
    clipboard_type: apprt.Clipboard,
) bool {
    _ = self;
    return switch (clipboard_type) {
        .standard => true,
        .selection, .primary => false,
    };
}

pub fn clipboardRequest(
    self: *Surface,
    clipboard_type: apprt.Clipboard,
    state: apprt.ClipboardRequest,
) !apprt.ClipboardReadResult {
    if (clipboard_type != .standard) return .unsupported;

    switch (state) {
        .paste, .osc_52_read => {},

        // These complete before we return (or wait for the user to
        // allow them), since reading the clipboard is immediate here.
        .list => {
            self.completeClipboardList(state);
            return .started;
        },
        .kitty_read => {
            self.kittyRead(state, false, false);
            return .started;
        },
        .kitty_write => {
            self.kittyWrite(state);
            return .started;
        },

        // No clipboard write code paths travel through this function
        .osc_52_write => unreachable,
    }

    const alloc = self.app.core_app.alloc;
    const text = readClipboardText(alloc, self.hwnd) catch |err| {
        log.warn("failed to read clipboard err={}", .{err});
        return .unavailable;
    } orelse return .unavailable;
    defer alloc.free(text);

    self.completeClipboardText(state, text, false);
    return .started;
}

/// Complete a clipboard request with the given text, asking the user
/// for confirmation if the core considers the paste unsafe.
fn completeClipboardText(
    self: *Surface,
    state: apprt.ClipboardRequest,
    text: [:0]const u8,
    confirmed: bool,
) void {
    const contents = [_]terminal.clipboard.Content{.{
        .mime = "text/plain",
        .data = text,
    }};
    const available = [_][]const u8{"text/plain"};

    self.core_surface.completeClipboardRequest(state, .{
        .contents = &contents,
        .available = &available,
        .confirmed = confirmed,
    }) catch |err| switch (err) {
        error.UnsafePaste,
        error.UnauthorizedPaste,
        => {
            if (confirmed) return self.core_surface.denyClipboardRequest(state);
            self.queueClipboard(.{
                .kind = if (err == error.UnsafePaste) .{ .unsafe_paste = state } else .{ .read = state },
                .text = self.app.core_app.alloc.dupeSentinel(u8, text, 0) catch
                    return self.core_surface.denyClipboardRequest(state),
            });
        },

        else => log.err("error completing clipboard request err={}", .{err}),
    };
}

/// List the clipboard's MIME types for a paste event (mode 5522), which
/// reads no data.
fn completeClipboardList(self: *Surface, state: apprt.ClipboardRequest) void {
    var arena: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
    defer arena.deinit();
    const available: []const []const u8 = available: {
        openClipboard(self.hwnd) catch |err| {
            log.warn("failed to open clipboard err={}", .{err});
            break :available &.{};
        };
        defer _ = c.CloseClipboard();
        break :available clipboard.available(arena.allocator()) catch &.{};
    };
    self.core_surface.completeClipboardRequest(state, .{ .available = available }) catch |err| {
        log.warn("failed to complete clipboard request err={}", .{err});
    };
}

/// Serve a Kitty clipboard protocol read (OSC 5522): the representations
/// it asks for that the clipboard has, and the listing if it asks. If
/// the configuration says to ask, the user is asked first, and allowing
/// it reads again, `confirmed` (and `remember` if the user chose to, which
/// grants the request's password).
fn kittyRead(self: *Surface, state: apprt.ClipboardRequest, confirmed: bool, remember: bool) void {
    const kitty = state.kitty_read;
    var arena: std.heap.ArenaAllocator = .init(self.app.core_app.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    var contents_buf: [terminal.kitty.clipboard.max_read_mimes]terminal.clipboard.Content = undefined;
    var contents_len: usize = 0;
    var available: []const []const u8 = &.{};
    if (openClipboard(self.hwnd)) {
        defer _ = c.CloseClipboard();
        for (kitty.mimes) |mime| {
            if (contents_len == contents_buf.len) break;
            const data = (readMime(alloc, mime) catch null) orelse continue;
            contents_buf[contents_len] = .{ .mime = mime, .data = data };
            contents_len += 1;
        }
        if (kitty.list) available = clipboard.available(alloc) catch &.{};
    } else |err| log.warn("failed to open clipboard err={}", .{err});

    const contents = contents_buf[0..contents_len];
    self.core_surface.completeClipboardRequest(state, .{
        .contents = contents,
        .available = available,
        .confirmed = confirmed,
        .remember = remember,
    }) catch |err| switch (err) {
        error.UnauthorizedPaste => {
            const preview = clipboardPreview(self.app.core_app.alloc, contents) catch
                return self.core_surface.denyClipboardRequest(state);
            self.queueClipboard(.{ .kind = .{ .read = state }, .text = preview });
        },
        else => log.err("error completing clipboard request err={}", .{err}),
    };
}

/// A representation on the open clipboard by MIME type, or null.
fn readMime(alloc: Allocator, mime: []const u8) !?[]const u8 {
    return switch (clipboard.formatFor(mime) orelse return null) {
        .text => try readOpenClipboardText(alloc),
        .html => |format| clipboard.htmlFragment(try clipboard.readRaw(alloc, format) orelse return null),
        .raw => |format| try clipboard.readRaw(alloc, format),
    };
}

/// Complete a Kitty clipboard protocol write, which carries its own
/// contents (the core writes them with setClipboard), asking first if
/// the configuration says to.
fn kittyWrite(self: *Surface, state: apprt.ClipboardRequest) void {
    self.core_surface.completeClipboardRequest(state, .{}) catch |err| switch (err) {
        error.UnauthorizedPaste => {
            const preview = clipboardPreview(self.app.core_app.alloc, state.kitty_write.contents) catch
                return self.core_surface.denyClipboardRequest(state);
            self.queueClipboard(.{ .kind = .{ .kitty_write = state }, .text = preview });
        },
        else => log.err("error completing clipboard request err={}", .{err}),
    };
}

/// What a confirmation shows of clipboard contents: every representation,
/// so nothing is allowed unseen (as GTK does). The text alone is shown as
/// it is; with others, each one's type and size come first (the preview
/// is cut short after a few lines) and the text last, under its type.
fn clipboardPreview(alloc: Allocator, contents: anytype) ![:0]u8 {
    const shown: ?usize = for (contents, 0..) |content, i| {
        if (terminal.clipboard.isTextMime(content.mime)) break i;
    } else null;
    if (shown) |i| if (contents.len == 1) return alloc.dupeSentinel(u8, contents[i].data, 0);
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    var first = true;
    for (contents, 0..) |content, i| {
        if (shown == i) continue;
        if (!first) try text.writer.writeByte('\n');
        first = false;
        try text.writer.print("{s} ({d} bytes)", .{ content.mime, content.data.len });
    }
    if (shown) |i| try text.writer.print("\n{s} ({d} bytes):\n{s}", .{
        contents[i].mime,
        contents[i].data.len,
        contents[i].data,
    });
    return text.toOwnedSliceSentinel(0);
}

test clipboardPreview {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Content = terminal.clipboard.Content;
    const text = try clipboardPreview(alloc, &[_]Content{
        .{ .mime = "text/plain", .data = "hello" },
    });
    defer alloc.free(text);
    try testing.expectEqualStrings("hello", text);
    // Nothing else is allowed unseen: the image is listed, and the HTML.
    const both = try clipboardPreview(alloc, &[_]Content{
        .{ .mime = "image/png", .data = "PNG" },
        .{ .mime = "text/plain", .data = "hello" },
        .{ .mime = "text/html", .data = "<b>" },
    });
    defer alloc.free(both);
    try testing.expectEqualStrings("image/png (3 bytes)\ntext/html (3 bytes)\ntext/plain (5 bytes):\nhello", both);
    const types = try clipboardPreview(alloc, &[_]Content{
        .{ .mime = "image/png", .data = "1234" },
        .{ .mime = "text/html", .data = "<b>" },
    });
    defer alloc.free(types);
    try testing.expectEqualStrings("image/png (4 bytes)\ntext/html (3 bytes)", types);
}

pub fn setClipboard(
    self: *Surface,
    clipboard_type: apprt.Clipboard,
    contents: []const apprt.ClipboardContent,
    confirm: bool,
) !void {
    if (clipboard_type != .standard) return;

    // We write plain text, and HTML (with colors and styles) when we have
    // it, which rich text editors paste. A Kitty clipboard protocol write
    // can also have other representations, such as an image, or no text.
    const text: ?[:0]const u8 = for (contents) |content| {
        if (terminal.clipboard.isTextMime(content.mime)) break content.data;
    } else null;
    const html: ?[]const u8 = for (contents) |content| {
        if (std.mem.eql(u8, content.mime, "text/html")) break content.data;
    } else null;

    const alloc = self.app.core_app.alloc;
    if (confirm) {
        // Only OSC 52 asks here, with text.
        const owned_text = try alloc.dupeSentinel(u8, text orelse return, 0);
        errdefer alloc.free(owned_text);
        const owned_html = if (html) |v| try alloc.dupe(u8, v) else null;
        self.queueClipboard(.{ .kind = .{ .write = owned_html }, .text = owned_text });
        return;
    }
    if (text == null and html == null and contents.len == 0) return;
    try self.writeClipboard(text, html, contents);
}

fn writeClipboard(self: *Surface, text: ?[]const u8, html: ?[]const u8, others: []const apprt.ClipboardContent) !void {
    try writeClipboardText(self.app.core_app.alloc, self.hwnd, text, html, others);
    if (self.app.config.@"app-notifications".@"clipboard-copy") {
        const empty = (if (text) |t| t.len == 0 else true) and (if (html) |h| h.len == 0 else true) and for (others) |other| {
            if (other.data.len > 0) break false;
        } else true;
        self.showToast(i18n.text(if (empty) "Cleared clipboard" else "Copied to clipboard"));
    }
}

const PendingClipboard = struct {
    kind: union(enum) {
        /// A paste the core considers unsafe.
        unsafe_paste: apprt.ClipboardRequest,
        /// A program reading the clipboard (OSC 52).
        read: apprt.ClipboardRequest,
        /// A program writing the clipboard (OSC 52), with any HTML.
        write: ?[]u8,
        /// A program writing the clipboard with the Kitty clipboard
        /// protocol; the request has what it would write.
        kitty_write: apprt.ClipboardRequest,
    },
    /// What the question shows.
    text: [:0]u8,

    fn deinit(self: PendingClipboard, alloc: Allocator) void {
        alloc.free(self.text);
        switch (self.kind) {
            .write => |html| if (html) |v| alloc.free(v),
            .unsafe_paste, .read, .kitty_write => {},
        }
    }

    /// Answer a request without asking, as if the user said no.
    fn deny(self: PendingClipboard, surface: *Surface) void {
        switch (self.kind) {
            .unsafe_paste, .read, .kitty_write => |state| surface.core_surface.denyClipboardRequest(state),
            .write => {},
        }
    }

    /// Free a Kitty clipboard protocol request that no one will answer,
    /// as the surface closes.
    fn discard(self: PendingClipboard) void {
        const state = switch (self.kind) {
            .unsafe_paste, .read, .kitty_write => |state| state,
            .write => return,
        };
        switch (state) {
            .kitty_read => |kitty| kitty.destroy(),
            .kitty_write => |kitty| kitty.destroy(),
            else => {},
        }
    }
};

/// Ask about a clipboard request once the current message is done. Takes
/// ownership of `pending`.
fn queueClipboard(self: *Surface, pending: PendingClipboard) void {
    // One question at a time: a program asking again while we wait is told
    // no.
    if (self.pending_clipboard != null or
        c.PostMessageW(self.hwnd, WM_GHOSTTY_CONFIRM_CLIPBOARD, 0, 0) == 0)
    {
        pending.deny(self);
        pending.deinit(self.app.core_app.alloc);
        return;
    }
    self.pending_clipboard = pending;
}

/// What a clipboard confirmation says. GTK's messages, which have
/// translations, are used when all of them are translated, so that a
/// dialog is in one language.
fn clipboardQuestion(kind: std.meta.Tag(@FieldType(PendingClipboard, "kind"))) Dialog.Text {
    const msgids: Dialog.Text = switch (kind) {
        .unsafe_paste => .{
            .title = "Warning: Potentially Unsafe Paste",
            .message = "Pasting this text into the terminal may be dangerous as it looks like some commands may be executed.",
            .accept = "Paste",
        },
        .read => .{
            .title = "Authorize Clipboard Access",
            .message = "An application is attempting to read from the clipboard. The current clipboard contents are shown below.",
            .accept = "Allow",
            .reject = "Deny",
        },
        .write, .kitty_write => .{
            .title = "Authorize Clipboard Access",
            .message = "An application is attempting to write to the clipboard. The current clipboard contents are shown below.",
            .accept = "Allow",
            .reject = "Deny",
        },
    };
    if (msgids.translated()) |text| return text;
    var english = msgids;
    // What's shown is what it would copy, not what the clipboard has.
    if (kind == .write or kind == .kitty_write) english.message = "An application is attempting to write to the clipboard. The text it would copy is shown below.";
    return english;
}

test clipboardQuestion {
    const testing = std.testing;
    {
        const text = clipboardQuestion(.unsafe_paste);
        try testing.expectEqualStrings("Warning: Potentially Unsafe Paste", text.title);
        try testing.expectEqualStrings("Paste", text.accept);
        try testing.expectEqualStrings("Cancel", text.reject);
        try testing.expect(std.mem.indexOf(u8, clipboardQuestion(.write).message, "would copy") != null);
        try testing.expectEqualStrings("Deny", clipboardQuestion(.write).reject);
    }

    if (comptime !i18n.embedded) return;
    defer _ = i18n.useEmbeddedLocale(null);
    try testing.expect(i18n.useEmbeddedLocale("de"));
    const text = clipboardQuestion(.read);
    try testing.expectEqualStrings(i18n.text("Authorize Clipboard Access"), text.title);
    try testing.expect(!std.mem.eql(u8, "Authorize Clipboard Access", text.title));
    try testing.expectEqualStrings("Erlauben", text.accept);
    try testing.expectEqualStrings("Nicht erlauben", text.reject);
    try testing.expectEqualStrings("Einfügen", clipboardQuestion(.unsafe_paste).accept);
}

/// What a clipboard question can remember, as GTK's dialog does.
const Remember = enum {
    /// Nothing (a paste, or a Kitty request without a password).
    none,
    /// The answer, for OSC 52 in this terminal: its read or write policy
    /// becomes allow or deny until the configuration is reloaded.
    policy,
    /// An allowed Kitty clipboard protocol request, as a grant for its
    /// password: later requests with it aren't asked about this session.
    grant,

    fn of(kind: @FieldType(PendingClipboard, "kind")) Remember {
        const state = switch (kind) {
            .unsafe_paste => return .none,
            .write => return .policy,
            .read, .kitty_write => |state| state,
        };
        return switch (state) {
            .osc_52_read, .osc_52_write => .policy,
            inline .kitty_read, .kitty_write => |kitty| if (kitty.pw.len > 0) .grant else .none,
            .paste, .list => .none,
        };
    }

    /// The checkbox for it: GTK's words, and translations of those for
    /// OSC 52 (GTK hasn't marked the Kitty ones for translation yet).
    fn check(self: Remember, checked: *bool) ?Dialog.Check {
        return switch (self) {
            .none => null,
            .policy => .{
                .text = i18n.text("Remember choice for this split"),
                .note = i18n.text("Reload configuration to show this prompt again"),
                .checked = checked,
            },
            .grant => .{
                .text = "Remember choice for this terminal session",
                .note = "Future requests with the same token will be allowed",
                .checked = checked,
            },
        };
    }
};

test Remember {
    const testing = std.testing;
    try testing.expectEqual(Remember.none, Remember.of(.{ .unsafe_paste = .{ .paste = .standard } }));
    try testing.expectEqual(Remember.policy, Remember.of(.{ .write = null }));
    try testing.expectEqual(Remember.policy, Remember.of(.{ .read = .{ .osc_52_read = .standard } }));

    // A Kitty request remembers only with a password.
    var write: apprt.ClipboardRequest.KittyWrite = .{
        .arena = undefined,
        .location = .standard,
        .contents = &.{},
        .id = "",
        .pw = "",
        .name = "",
        .granted = false,
        .terminator = .st,
    };
    try testing.expectEqual(Remember.none, Remember.of(.{ .kitty_write = .{ .kitty_write = &write } }));
    write.pw = "secret";
    try testing.expectEqual(Remember.grant, Remember.of(.{ .kitty_write = .{ .kitty_write = &write } }));
    var checked = true;
    try testing.expect(Remember.none.check(&checked) == null);
    try testing.expectEqualStrings("Remember choice for this terminal session", Remember.grant.check(&checked).?.text);
}

fn confirmClipboard(self: *Surface) void {
    const pending = self.pending_clipboard orelse return;
    self.pending_clipboard = null;
    const alloc = self.app.core_app.alloc;
    defer pending.deinit(alloc);

    // Like GTK, we say what's happening and show the text, with the choice
    // to remember the answer where there's one.
    const hwnd = self.hwnd;
    const identity = c.GetWindowLongPtrW(hwnd, util.GWLP_USERDATA);
    const remember_kind: Remember = .of(pending.kind);
    var checked = false;
    const allowed = Window.confirmText(self.window, alloc, clipboardQuestion(pending.kind), pending.text, remember_kind.check(&checked));

    // The process can exit and destroy this surface while the dialog pumps
    // messages. No one will answer a Kitty clipboard protocol request
    // then, and the request is ours to free.
    if (c.GetWindowLongPtrW(hwnd, util.GWLP_USERDATA) != identity) return pending.discard();
    const remember = checked and remember_kind != .none;
    // The policy changes after a denial is answered: an OSC 52 read is
    // answered (empty) by the path that serves allowed reads, which
    // asserts reads aren't denied.
    if (!allowed) pending.deny(self);
    if (remember and remember_kind == .policy) {
        // Like GTK: until the configuration is reloaded.
        const policy: @TypeOf(self.core_surface.config.clipboard_read) = if (allowed) .allow else .deny;
        switch (pending.kind) {
            .write => self.core_surface.config.clipboard_write = policy,
            .read => self.core_surface.config.clipboard_read = policy,
            .unsafe_paste, .kitty_write => {},
        }
    }
    if (!allowed) return;
    switch (pending.kind) {
        .unsafe_paste, .read => |state| switch (state) {
            // Read again: the question only showed the text.
            .kitty_read => self.kittyRead(state, true, remember),
            else => self.completeClipboardText(state, pending.text, true),
        },
        .write => |html| self.writeClipboard(pending.text, html, &.{}) catch |err| {
            log.warn("failed to write clipboard err={}", .{err});
        },
        .kitty_write => |state| self.core_surface.completeClipboardRequest(state, .{
            .confirmed = true,
            .remember = remember,
        }) catch |err| {
            log.warn("failed to write clipboard err={}", .{err});
        },
    }
}

const toast_timer_id = 1;
const resize_timer_id = 2;
const accessibility_timer_id = 3;
const progress_timer_id = 4;
/// How often the progress bar's sliding piece moves.
const progress_frame_ms = 33;

/// Posted to the surface when its selection changes.
pub const WM_GHOSTTY_SELECTION_CHANGED = c.WM_APP + 10;

/// Posted to the surface to ask about its `pending_clipboard`.
const WM_GHOSTTY_CONFIRM_CLIPBOARD = c.WM_APP + 11;

/// Posted to the surface to ask before closing it.
const WM_GHOSTTY_CONFIRM_CLOSE = c.WM_APP + 12;

/// Posted to the surface to ask for a title, with an
/// `apprt.action.PromptTitle` as the wparam.
const WM_GHOSTTY_PROMPT_TITLE = c.WM_APP + 13;
const accessibility_ms = 500;

fn updateResizeOverlay(self: *Surface, config: *const configpkg.Config) void {
    self.resize_overlay = config.@"resize-overlay";
    self.resize_overlay_ms = @intCast(@min(config.@"resize-overlay-duration".asMilliseconds(), std.math.maxInt(u32)));
    self.resize_badge.anchor = switch (config.@"resize-overlay-position") {
        .center => .center,
        .@"top-left" => .top_left,
        .@"top-center" => .top_center,
        .@"top-right" => .top_right,
        .@"bottom-left" => .bottom_left,
        .@"bottom-center" => .bottom_center,
        .@"bottom-right" => .bottom_right,
    };
}

/// Show the terminal's size after a resize, like GTK, if its grid changed.
fn showResizeOverlay(self: *Surface) void {
    if (!self.core_initialized) return;
    const grid = self.core_surface.size.grid();
    const first = self.last_grid == null;
    if (self.last_grid) |last| {
        if (last.columns == grid.columns and last.rows == grid.rows) return;
    }
    self.last_grid = .{ .columns = grid.columns, .rows = grid.rows };

    // Sizing a new window before it's shown counts as being created.
    const creating = first or c.IsWindowVisible(self.window.hwnd) == 0;
    switch (self.resize_overlay) {
        .never => return,
        .@"after-first" => if (creating) return,
        .always => {},
    }
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d} x {d}", .{ grid.columns, grid.rows }) catch return;
    self.resize_badge.set(self.app.core_app.alloc, text);
    _ = c.SetTimer(self.hwnd, resize_timer_id, @max(1, self.resize_overlay_ms), null);
}
const toast_ms = 2000;

/// Show a short message for a couple of seconds.
pub fn showToast(self: *Surface, text: []const u8) void {
    self.toast_badge.set(self.app.core_app.alloc, text);
    _ = c.SetTimer(self.hwnd, toast_timer_id, toast_ms, null);
}

/// Open the clipboard, retrying a few times since another application
/// may briefly have it open.
fn openClipboard(hwnd: c.HWND) !void {
    for (0..10) |_| {
        if (c.OpenClipboard(hwnd) != 0) return;
        c.Sleep(5);
    }
    return error.OpenClipboardFailed;
}

/// Read text from the clipboard. Returns null if the clipboard has no
/// text. Line endings are normalized from CRLF to LF.
fn readClipboardText(alloc: Allocator, hwnd: c.HWND) !?[:0]u8 {
    if (c.IsClipboardFormatAvailable(c.CF_UNICODETEXT) == 0) return null;

    try openClipboard(hwnd);
    defer _ = c.CloseClipboard();
    return readOpenClipboardText(alloc);
}

/// The open clipboard's text, as readClipboardText.
fn readOpenClipboardText(alloc: Allocator) !?[:0]u8 {
    const handle = c.GetClipboardData(c.CF_UNICODETEXT) orelse return null;
    const ptr: [*]const u16 = @ptrCast(@alignCast(c.GlobalLock(handle) orelse return null));
    defer _ = c.GlobalUnlock(handle);

    const text = try util.utf8Alloc(alloc, clipboardUnits(ptr, c.GlobalSize(handle)));
    errdefer alloc.free(text);

    // The core turns LF into CR for the terminal (as is standard), so
    // CRLF would otherwise become two newlines.
    const len = crlfToLf(text);
    text[len] = 0;
    if (len == text.len) return text;
    const shrunk = try alloc.realloc(text[0 .. text.len + 1], len + 1);
    return shrunk[0..len :0];
}

/// Write text to the clipboard, with any HTML and other representations
/// (by MIME type; the text and HTML among them are skipped). Line endings
/// are converted from LF to CRLF, as is standard for text on Windows.
fn writeClipboardText(
    alloc: Allocator,
    hwnd: c.HWND,
    text: ?[]const u8,
    html: ?[]const u8,
    others: []const apprt.ClipboardContent,
) !void {
    const mem: c.HGLOBAL = if (text) |t| mem: {
        const crlf = try lfToCrlf(alloc, t);
        defer alloc.free(crlf);
        const text16 = try util.utf16Alloc(alloc, crlf);
        defer alloc.free(text16);

        const bytes = (text16.len + 1) * @sizeOf(u16);
        const m = c.GlobalAlloc(c.GMEM_MOVEABLE, bytes) orelse return error.OutOfMemory;
        const dst: [*]u16 = @ptrCast(@alignCast(c.GlobalLock(m) orelse {
            _ = c.GlobalFree(m);
            return error.OutOfMemory;
        }));
        @memcpy(dst[0 .. text16.len + 1], text16[0 .. text16.len + 1]);
        _ = c.GlobalUnlock(m);
        break :mem m;
    } else null;

    openClipboard(hwnd) catch |err| {
        if (mem != null) _ = c.GlobalFree(mem);
        return err;
    };
    defer _ = c.CloseClipboard();

    _ = c.EmptyClipboard();
    if (mem != null and c.SetClipboardData(c.CF_UNICODETEXT, mem) == null) {
        // On success the system owns the memory, otherwise we do.
        _ = c.GlobalFree(mem);
        return error.SetClipboardFailed;
    }

    for (others) |content| {
        if (std.mem.eql(u8, content.mime, "text/html")) continue;
        switch (clipboard.formatFor(content.mime) orelse continue) {
            .text, .html => {},
            .raw => |format| if (!clipboard.writeRaw(format, content.data)) {
                log.warn("failed to write clipboard representation mime={s}", .{content.mime});
            },
        }
    }

    // HTML is a bonus, so failing to add it isn't an error.
    if (html) |fragment| html: {
        const format = c.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("HTML Format"));
        if (format == 0) break :html;
        const data = cfHtml(alloc, fragment) catch break :html;
        defer alloc.free(data);
        const html_mem = c.GlobalAlloc(c.GMEM_MOVEABLE, data.len + 1) orelse break :html;
        const dst: [*]u8 = @ptrCast(c.GlobalLock(html_mem) orelse {
            _ = c.GlobalFree(html_mem);
            break :html;
        });
        @memcpy(dst[0..data.len], data);
        dst[data.len] = 0;
        _ = c.GlobalUnlock(html_mem);
        if (c.SetClipboardData(format, html_mem) == null) _ = c.GlobalFree(html_mem);
    }
}

/// The text in clipboard memory of `bytes` bytes: up to its first NUL, and
/// never past the memory, since another program may have put text there
/// without one.
fn clipboardUnits(ptr: [*]const u16, bytes: usize) []const u16 {
    return std.mem.sliceTo(ptr[0 .. bytes / @sizeOf(u16)], 0);
}

/// Turn each CRLF in `text` into LF, in place, and return the new length.
fn crlfToLf(text: []u8) usize {
    var len: usize = 0;
    for (text, 0..) |ch, i| {
        if (ch == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
        text[len] = ch;
        len += 1;
    }
    return len;
}

/// `text` with each LF that isn't already after a CR made CRLF, as text
/// on the Windows clipboard has it.
fn lfToCrlf(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    var crlf: std.ArrayList(u8) = .empty;
    errdefer crlf.deinit(alloc);
    for (text, 0..) |ch, i| {
        if (ch == '\n' and (i == 0 or text[i - 1] != '\r')) try crlf.append(alloc, '\r');
        try crlf.append(alloc, ch);
    }
    return crlf.toOwnedSlice(alloc);
}

test clipboardUnits {
    const testing = std.testing;
    const text = [_]u16{ 'h', 'i', 0, 'x' };
    try testing.expectEqualSlices(u16, &.{ 'h', 'i' }, clipboardUnits(&text, 8));
    // Without a NUL, it stops at the end of the memory.
    const unterminated = [_]u16{ 'h', 'i' };
    try testing.expectEqualSlices(u16, &.{ 'h', 'i' }, clipboardUnits(&unterminated, 4));
    try testing.expectEqualSlices(u16, &.{'h'}, clipboardUnits(&unterminated, 3));
    try testing.expectEqualSlices(u16, &.{}, clipboardUnits(&unterminated, 0));
}

test crlfToLf {
    const testing = std.testing;
    const cases = [_][2][]const u8{
        .{ "a\r\nb\r\n", "a\nb\n" },
        .{ "\r\n\r\n", "\n\n" },
        // A CR on its own, or at the end, stays.
        .{ "a\rb\r", "a\rb\r" },
        .{ "\r\r\n", "\r\n" },
        .{ "", "" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        const text = buf[0..case[0].len];
        @memcpy(text, case[0]);
        try testing.expectEqualStrings(case[1], text[0..crlfToLf(text)]);
    }
}

test lfToCrlf {
    const testing = std.testing;
    const cases = [_][2][]const u8{
        .{ "a\nb\n", "a\r\nb\r\n" },
        .{ "\n", "\r\n" },
        // Text that already has CRLF keeps it.
        .{ "a\r\nb", "a\r\nb" },
        .{ "\r", "\r" },
        .{ "", "" },
    };
    for (cases) |case| {
        const crlf = try lfToCrlf(testing.allocator, case[0]);
        defer testing.allocator.free(crlf);
        try testing.expectEqualStrings(case[1], crlf);
    }
}

/// An HTML fragment in the clipboard's "HTML Format" (CF_HTML): a header
/// with the byte offsets of the document and of the fragment within it.
fn cfHtml(alloc: Allocator, fragment: []const u8) ![]u8 {
    // The offsets are fixed width so the header's length doesn't depend
    // on them.
    const header_len = "Version:0.9\r\nStartHTML:0000000000\r\nEndHTML:0000000000\r\nStartFragment:0000000000\r\nEndFragment:0000000000\r\n".len;
    const prefix = "<html><body>\r\n<!--StartFragment-->";
    const suffix = "<!--EndFragment-->\r\n</body></html>";
    const start_html = header_len;
    const start_fragment = start_html + prefix.len;
    const end_fragment = start_fragment + fragment.len;
    const end_html = end_fragment + suffix.len;
    return std.fmt.allocPrint(
        alloc,
        "Version:0.9\r\nStartHTML:{d:0>10}\r\nEndHTML:{d:0>10}\r\nStartFragment:{d:0>10}\r\nEndFragment:{d:0>10}\r\n" ++
            prefix ++ "{s}" ++ suffix,
        .{ start_html, end_html, start_fragment, end_fragment, fragment },
    );
}

test cfHtml {
    const testing = std.testing;
    const data = try cfHtml(testing.allocator, "<b>hi</b>");
    defer testing.allocator.free(data);

    const offset = struct {
        fn f(d: []const u8, name: []const u8) usize {
            const i = std.mem.indexOf(u8, d, name).? + name.len;
            return std.fmt.parseInt(usize, d[i .. i + 10], 10) catch unreachable;
        }
    }.f;
    try testing.expectEqualStrings("<b>hi</b>", data[offset(data, "StartFragment:")..offset(data, "EndFragment:")]);
    try testing.expectEqualStrings("<html>", data[offset(data, "StartHTML:")..][0..6]);
    try testing.expectEqual(data.len, offset(data, "EndHTML:"));
    // What a Kitty clipboard protocol read gets back.
    try testing.expectEqualStrings("<b>hi</b>", clipboard.htmlFragment(data).?);
}

pub fn defaultTermioEnv(self: *Surface) !std.process.Environ.Map {
    _ = self;
    return try global.environMap();
}

pub fn renderDeviceOptions(self: *Surface) !renderer.Device.Options {
    _ = self;
    return .{};
}

/// Redraw the inspector for our surface. The inspector isn't
/// supported on Windows yet.
pub fn redrawInspector(self: *Surface) void {
    _ = self;
}

//----------------------------------------------------------------------------
// Window procedure

pub fn wndProc(
    hwnd: c.HWND,
    msg: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) callconv(.c) c.LRESULT {
    const ptr = c.GetWindowLongPtrW(hwnd, util.GWLP_USERDATA);
    if (ptr == 0) return c.DefWindowProcW(hwnd, msg, wparam, lparam);
    const self: *Surface = @ptrFromInt(@as(usize, @bitCast(ptr)));

    // Until the core surface is initialized we can't process any events.
    if (!self.core_initialized) return c.DefWindowProcW(hwnd, msg, wparam, lparam);

    switch (msg) {
        c.WM_ERASEBKGND => return 1,

        c.WM_PAINT => {
            // Our content is the renderer's composition visual, above
            // this. When the window is translucent, fill with black, which
            // GDI writes with zero alpha, so that only the terminal's own
            // alpha shows through. Otherwise fill with the background
            // color, so a translucent terminal made opaque with
            // toggle_background_opacity looks like an opaque one.
            var ps: c.PAINTSTRUCT = undefined;
            const hdc = c.BeginPaint(hwnd, &ps);
            const color: c.COLORREF = if (self.app.translucent()) 0 else self.opaqueUnderlay();
            const brush = c.CreateSolidBrush(color);
            _ = c.FillRect(hdc, &ps.rcPaint, brush);
            _ = c.DeleteObject(brush);
            _ = c.EndPaint(hwnd, &ps);
            self.core_surface.refreshCallback() catch |err| {
                log.err("error in refresh callback err={}", .{err});
            };
            return 0;
        },

        c.WM_SIZE => {
            const size = self.querySize();
            if (size.width != self.size.width or size.height != self.size.height) {
                self.size = size;
                self.dim_overlay.resize(@intCast(size.width), @intCast(size.height));
                self.bell_border.resize(@intCast(size.width), @intCast(size.height));
                self.updateProgressBar();
                self.link_preview.parentResized();
                self.scrollbar.parentResized();
                self.readonly_badge.parentResized();
                self.key_badge.parentResized();
                self.health_badge.parentResized();
                self.toast_badge.parentResized();
                self.resize_badge.parentResized();
                self.drag_handle.parentResized();
                self.search_bar.parentResized();
                self.command_palette.parentResized();
                self.core_surface.sizeCallback(size) catch |err| {
                    log.err("error in size callback err={}", .{err});
                };
                self.showResizeOverlay();
            }
            return 0;
        },

        c.WM_DPICHANGED_AFTERPARENT => {
            self.content_scale = self.queryContentScale();
            self.core_surface.contentScaleCallback(self.content_scale) catch |err| {
                log.err("error in content scale callback err={}", .{err});
            };
            return 0;
        },

        WM_GHOSTTY_SELECTION_CHANGED => {
            if (self.accessibility) |a| a.selectionChanged();
            return 0;
        },

        WM_GHOSTTY_CONFIRM_CLIPBOARD => {
            self.confirmClipboard();
            return 0;
        },

        WM_GHOSTTY_CONFIRM_CLOSE => {
            self.confirmClose();
            return 0;
        },

        WM_GHOSTTY_PROMPT_TITLE => {
            const kind = std.enums.fromInt(apprt.action.PromptTitle, wparam) orelse return 0;
            self.showTitlePrompt(kind) catch |err| {
                log.err("error prompting for a title err={}", .{err});
            };
            return 0;
        },

        c.WM_SETFOCUS, c.WM_KILLFOCUS => {
            if (msg == c.WM_SETFOCUS) {
                self.window.surfaceFocused(self);
                // As on GTK and macOS: its notification has been seen.
                self.app.notifier.withdraw(&self.core_surface);
            }

            // Screen readers follow the output of the focused terminal.
            if (msg == c.WM_SETFOCUS)
                _ = c.SetTimer(hwnd, accessibility_timer_id, accessibility_ms, null)
            else
                _ = c.KillTimer(hwnd, accessibility_timer_id);
            self.core_surface.focusCallback(msg == c.WM_SETFOCUS) catch |err| {
                log.err("error in focus callback err={}", .{err});
            };
            return 0;
        },

        c.WM_KEYDOWN,
        c.WM_SYSKEYDOWN,
        c.WM_KEYUP,
        c.WM_SYSKEYUP,
        => if (self.keyEvent(msg, wparam, lparam)) return 0,

        c.WM_CHAR, c.WM_SYSCHAR => {
            // Characters that aren't attached to a key event we've
            // processed, such as text committed by an IME. It's still the
            // user's typing, which screen readers already speak.
            self.last_key_ms = c.GetTickCount64();
            self.charEvent(@truncate(wparam));
            return 0;
        },

        c.WM_IME_SETCONTEXT => {
            // We draw the composition (preedit) text ourselves, so hide
            // the IME's composition window. Its candidate window is kept.
            const l: usize = @bitCast(lparam);
            const without: usize = l & ~@as(usize, c.ISC_SHOWUICOMPOSITIONWINDOW);
            return c.DefWindowProcW(hwnd, msg, wparam, @bitCast(without));
        },

        c.WM_IME_STARTCOMPOSITION => {
            self.updateImePosition();
            return 0;
        },

        c.WM_IME_COMPOSITION => {
            self.imeComposition(lparam);
            self.updateImePosition();
            return 0;
        },

        c.WM_IME_ENDCOMPOSITION => {
            self.preedit(null);
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        c.WM_MOUSEMOVE => {
            if (!self.tracking_mouse) {
                var tme: c.TRACKMOUSEEVENT = .{
                    .cbSize = @sizeOf(c.TRACKMOUSEEVENT),
                    .dwFlags = c.TME_LEAVE,
                    .hwndTrack = hwnd,
                    .dwHoverTime = 0,
                };
                if (c.TrackMouseEvent(&tme) != 0) self.tracking_mouse = true;
            }

            const pos: apprt.CursorPos = .{
                .x = @floatFromInt(util.loword(lparam)),
                .y = @floatFromInt(util.hiword(lparam)),
            };
            if (pos.x != self.cursor_pos.x or pos.y != self.cursor_pos.y) {
                self.focusFollowsMouse(wparam);
            }
            self.cursorPosEvent(pos);
            self.scrollbar.updateHover();
            return 0;
        },

        c.WM_TIMER => if (wparam == progress_timer_id) {
            self.updateProgressBar();
            return 0;
        } else if (wparam == toast_timer_id) {
            _ = c.KillTimer(hwnd, toast_timer_id);
            self.toast_badge.set(self.app.core_app.alloc, null);
            return 0;
        } else if (wparam == accessibility_timer_id) {
            if (self.accessibility) |a| {
                const typing = c.GetTickCount64() -| self.last_key_ms < 2 * accessibility_ms;
                a.announceOutput(typing);
            }
            return 0;
        } else if (wparam == resize_timer_id) {
            _ = c.KillTimer(hwnd, resize_timer_id);
            self.resize_badge.set(self.app.core_app.alloc, null);
            return 0;
        },

        c.WM_GETOBJECT => if (self.accessibility) |a| {
            if (a.getObject(hwnd, wparam, lparam)) |result| return result;
        },

        c.WM_GESTURE => if (self.panGesture(lparam)) return 0,

        c.WM_DROPFILES => {
            self.dropFiles(util.handle(c.HDROP, wparam));
            return 0;
        },

        c.WM_MOUSELEAVE => {
            self.tracking_mouse = false;
            self.scrollbar.updateHover();

            // While we have the mouse captured (a button is held) we keep
            // getting mouse events, so the mouse hasn't really left us.
            if (c.GetCapture() != hwnd) self.cursorPosEvent(.{ .x = -1, .y = -1 });
            return 0;
        },

        // Another window took the mouse with a button down, for example
        // Alt+Tab during a drag, so its release won't come to us.
        c.WM_CAPTURECHANGED => {
            if (@as(c.HWND, @ptrFromInt(@as(usize, @bitCast(lparam)))) != hwnd) self.releaseButtons();
            return 0;
        },

        c.WM_LBUTTONDOWN => return self.mouseButtonEvent(.press, .left, wparam, lparam),
        c.WM_LBUTTONUP => return self.mouseButtonEvent(.release, .left, wparam, lparam),
        c.WM_RBUTTONDOWN => return self.mouseButtonEvent(.press, .right, wparam, lparam),
        c.WM_RBUTTONUP => return self.mouseButtonEvent(.release, .right, wparam, lparam),
        c.WM_MBUTTONDOWN => return self.mouseButtonEvent(.press, .middle, wparam, lparam),
        c.WM_MBUTTONUP => return self.mouseButtonEvent(.release, .middle, wparam, lparam),
        c.WM_XBUTTONDOWN, c.WM_XBUTTONUP => {
            const button: input.MouseButton = switch (util.hiword(wparam)) {
                c.XBUTTON1 => .four,
                c.XBUTTON2 => .five,
                else => return 0,
            };
            _ = self.mouseButtonEvent(
                if (msg == c.WM_XBUTTONDOWN) .press else .release,
                button,
                wparam,
                lparam,
            );
            // XBUTTON messages must return TRUE.
            return 1;
        },

        c.WM_MOUSEWHEEL, c.WM_MOUSEHWHEEL => {
            const delta: f64 = @as(f64, @floatFromInt(util.hiword(wparam))) / c.WHEEL_DELTA;

            // Like other Windows apps (and Windows Terminal), Ctrl+wheel
            // changes the font size, unless a program reports the mouse,
            // which then gets the wheel with Ctrl as usual.
            if (msg == c.WM_MOUSEWHEEL and
                util.loword(wparam) & c.MK_CONTROL != 0 and
                !self.core_surface.mouseCaptured())
            {
                // A change of direction starts over.
                if (self.pending_zoom * delta < 0) self.pending_zoom = 0;
                self.pending_zoom += delta;
                const steps = @trunc(self.pending_zoom);
                if (steps == 0) return 0;
                self.pending_zoom -= steps;
                const action: input.Binding.Action = if (steps > 0)
                    .{ .increase_font_size = @floatCast(steps) }
                else
                    .{ .decrease_font_size = @floatCast(-steps) };
                _ = self.core_surface.performBindingAction(action) catch |err| {
                    log.err("error changing the font size err={}", .{err});
                };
                return 0;
            }

            const xoff: f64, const yoff: f64 = if (msg == c.WM_MOUSEWHEEL)
                .{ 0, wheelScale(delta, wheelLines()) }
            else horizontal: {
                // Positive horizontal wheel deltas scroll right, which
                // is a negative x offset for the core. We pass whole
                // notches and keep the rest.
                if (self.pending_hscroll * delta < 0) self.pending_hscroll = 0;
                self.pending_hscroll += delta;
                const whole = @trunc(self.pending_hscroll);
                if (whole == 0) return 0;
                self.pending_hscroll -= whole;
                break :horizontal .{ -whole, 0 };
            };

            // Like button messages, wheel messages carry the cursor's
            // position (on the screen), which mouse reports use.
            var pt: c.POINT = .{ .x = util.loword(lparam), .y = util.hiword(lparam) };
            if (c.ScreenToClient(hwnd, &pt) != 0) self.cursorPosEvent(.{
                .x = @floatFromInt(pt.x),
                .y = @floatFromInt(pt.y),
            });

            self.core_surface.scrollCallback(xoff, yoff, .{}) catch |err| {
                log.err("error in scroll callback err={}", .{err});
            };
            return 0;
        },

        c.WM_SETCURSOR => {
            if (util.loword(lparam) == c.HTCLIENT) {
                _ = c.SetCursor(if (self.cursor_hidden) null else self.cursor);
                return 1;
            }
        },

        else => {},
    }

    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn cursorPosEvent(self: *Surface, pos: apprt.CursorPos) void {
    // Windows may send phantom mouse move events without the cursor
    // actually moving, which we don't want to report.
    if (pos.x == self.cursor_pos.x and pos.y == self.cursor_pos.y) return;
    self.cursor_pos = pos;
    self.link_preview.cursorMoved(.{ .x = @intFromFloat(pos.x), .y = @intFromFloat(pos.y) });
    self.core_surface.cursorPosCallback(pos, key.currentMods()) catch |err| {
        log.err("error in cursor pos callback err={}", .{err});
    };
}

fn mouseButtonEvent(
    self: *Surface,
    action: input.MouseButtonState,
    button: input.MouseButton,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) c.LRESULT {
    // Button messages carry the cursor position, which may differ from the
    // last move we saw: after WM_MOUSELEAVE (the core then has the cursor
    // outside), or with pen and touch input, which can press without
    // moving first.
    self.cursorPosEvent(.{
        .x = @floatFromInt(util.loword(lparam)),
        .y = @floatFromInt(util.hiword(lparam)),
    });

    // Before releasing the capture, which sends us WM_CAPTURECHANGED.
    switch (action) {
        .press => self.buttons_down.insert(button),
        .release => self.buttons_down.remove(button),
    }

    // Capture the mouse while a button is held so that we keep getting
    // events (e.g. while selecting) if the cursor leaves the window.
    // Clicking a surface (e.g. another split) also focuses it.
    switch (action) {
        .press => {
            _ = c.SetCapture(self.hwnd);
            if (c.GetFocus() != self.hwnd) _ = c.SetFocus(self.hwnd);
        },
        .release => {
            // The message contains the buttons still down, including
            // both side buttons. Keep capture until the last is released.
            const buttons = c.MK_LBUTTON | c.MK_RBUTTON | c.MK_MBUTTON | c.MK_XBUTTON1 | c.MK_XBUTTON2;
            if (wparam & buttons == 0) _ = c.ReleaseCapture();
        },
    }

    const consumed = self.core_surface.mouseButtonCallback(action, button, key.currentMods()) catch |err| err: {
        log.err("error in mouse button callback err={}", .{err});
        break :err true;
    };

    // When `right-click-action` is `context-menu`, the core selects the
    // word under the cursor and doesn't consume the press. Like other
    // Windows apps, we show the menu when the button is released.
    if (button == .right) switch (action) {
        .press => self.context_menu_pending = !consumed,
        .release => if (self.context_menu_pending) {
            self.context_menu_pending = false;
            self.showContextMenu(.{ .x = util.loword(lparam), .y = util.hiword(lparam) });
        },
    };
    return 0;
}

/// Release the buttons the core still has down. Without this, after the
/// capture was taken mid-drag the core kept dragging: moving the mouse
/// over us later still extended the selection, and a program reporting
/// the mouse never got the release.
fn releaseButtons(self: *Surface) void {
    const buttons = self.buttons_down;
    self.buttons_down = .empty;
    // Only when the right button was still down: releasing it ourselves
    // also sends WM_CAPTURECHANGED (it was removed from `buttons_down`
    // first), and clearing the flag then kept the context menu from ever
    // showing.
    if (buttons.contains(.right)) self.context_menu_pending = false;
    var it = buttons.iterator();
    while (it.next()) |button| {
        _ = self.core_surface.mouseButtonCallback(.release, button, key.currentMods()) catch |err| {
            log.err("error in mouse button callback err={}", .{err});
        };
    }
}

/// Show the context menu at a point in our client area.
fn showContextMenu(self: *Surface, client_pt: c.POINT) void {
    var pt = client_pt;
    _ = c.ClientToScreen(self.hwnd, &pt);
    Menu.track(&Menu.context, self, self.window.hwnd, pt, 0);
}

/// Run an action chosen from a menu.
pub fn performMenuAction(self: *Surface, action: input.Binding.Action) void {
    if (!self.core_initialized) return;
    _ = self.core_surface.performBindingAction(action) catch |err| {
        log.warn("error performing menu action action={} err={}", .{ action, err });
    };
}

/// Whether a chosen shell should not inherit its working directory: it
/// doesn't run WSL, and the directory is in WSL (a \\wsl$ or
/// \\wsl.localhost share path).
fn dropsWslDirectory(
    alloc: std.mem.Allocator,
    shell: configpkg.Command,
    working_directory: ?configpkg.Config.WorkingDirectory,
) bool {
    const wd = working_directory orelse return false;
    const path = switch (wd) {
        .path => |v| v,
        .home, .inherit => return false,
    };
    const share = (internal_os.wsl.sharePath(alloc, path) catch return false) orelse return false;
    alloc.free(share.linux);

    var it = shell.argIterator(alloc) catch return false;
    defer it.deinit();
    const program = it.next() orelse return false;
    return !internal_os.wsl.isWsl(program);
}

test dropsWslDirectory {
    const testing = std.testing;
    const alloc = testing.allocator;
    const wsl_dir: configpkg.Config.WorkingDirectory = .{ .path = "\\\\wsl.localhost\\Ubuntu\\home\\me" };
    const win_dir: configpkg.Config.WorkingDirectory = .{ .path = "C:\\Users\\me" };

    // A Windows shell from a WSL terminal starts elsewhere.
    try testing.expect(dropsWslDirectory(alloc, .{ .shell = "cmd.exe" }, wsl_dir));
    try testing.expect(dropsWslDirectory(alloc, .{ .direct = &.{"powershell.exe"} }, wsl_dir));
    try testing.expect(dropsWslDirectory(alloc, .{ .shell = "cmd.exe" }, .{ .path = "\\\\wsl$\\Debian\\tmp" }));

    // WSL keeps it, and other directories are kept.
    try testing.expect(!dropsWslDirectory(alloc, .{ .shell = "wsl.exe -d Ubuntu" }, wsl_dir));
    try testing.expect(!dropsWslDirectory(alloc, .{ .direct = &.{ "C:\\Windows\\System32\\wsl.exe", "-d", "Ubuntu" } }, wsl_dir));
    try testing.expect(!dropsWslDirectory(alloc, .{ .shell = "cmd.exe" }, win_dir));
    try testing.expect(!dropsWslDirectory(alloc, .{ .shell = "cmd.exe" }, .home));
    try testing.expect(!dropsWslDirectory(alloc, .{ .shell = "cmd.exe" }, null));
}

/// Open a new tab or window from this surface that runs the shell, or the
/// configured command when null, as chosen from a shell menu.
pub fn openShell(self: *Surface, target: Menu.Target, shell: ?configpkg.Command) void {
    if (!self.core_initialized) return;
    switch (target) {
        .tab => _ = self.window.addTabWithShell(&self.core_surface, shell) catch |err| {
            log.warn("error opening a shell tab err={}", .{err});
        },
        .window => _ = self.app.newWindow(.{ .shell = .{
            .parent = &self.core_surface,
            .shell = shell,
        } }) catch |err| {
            log.warn("error opening a shell window err={}", .{err});
        },
        .admin => self.openElevated(shell),
    }
}

/// Open a window of an elevated Ghostty that runs the shell, or the
/// configured command when null, in this terminal's directory. Windows
/// asks for consent first.
pub fn openElevated(self: *Surface, shell: ?configpkg.Command) void {
    const alloc = self.app.core_app.alloc;
    const pwd = if (self.core_initialized) self.core_surface.pwd(alloc) catch null else null;
    defer if (pwd) |v| alloc.free(v);
    // A WSL shell's directory is a Linux path, which isn't one here.
    const directory = if (pwd) |v| if (isWindowsDirectory(v)) v else null else null;
    const args = elevation.arguments(alloc, self.app.config.class, directory, shell) catch |err| {
        log.warn("error starting as administrator err={}", .{err});
        return;
    };
    defer alloc.free(args);
    elevation.launch(alloc, args) catch |err| {
        log.warn("error starting as administrator err={}", .{err});
    };
}

/// Whether a path is a whole Windows path: a drive's (`C:\...`) or a
/// share's (`\\server\share`).
fn isWindowsDirectory(path: []const u8) bool {
    if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and
        (path[2] == '\\' or path[2] == '/')) return true;
    return std.mem.startsWith(u8, path, "\\\\");
}

test isWindowsDirectory {
    const testing = std.testing;
    try testing.expect(isWindowsDirectory("C:\\Users"));
    try testing.expect(isWindowsDirectory("d:/src"));
    try testing.expect(isWindowsDirectory("\\\\wsl.localhost\\Ubuntu\\home"));
    try testing.expect(!isWindowsDirectory("/home/me"));
    try testing.expect(!isWindowsDirectory("C:"));
    try testing.expect(!isWindowsDirectory("src"));
}

/// Windows' "lines to scroll at a time" setting. Wheel notches are
/// scaled by it over its default, 3, which is also the default of
/// `mouse-scroll-multiplier`, so by default a notch scrolls that many
/// lines. Scrolling a screen at a time isn't supported; it counts as 3.
fn wheelLines() f64 {
    var lines: c.UINT = 3;
    if (c.SystemParametersInfoW(c.SPI_GETWHEELSCROLLLINES, 0, &lines, 0) == 0 or
        lines == c.WHEEL_PAGESCROLL) return 3;
    return @floatFromInt(lines);
}

/// Scales wheel notches by the lines setting over its default, 3. The
/// core multiplies this by the cell height and `mouse-scroll-multiplier`
/// and scrolls only whole cells, so thirds that round down would lose a
/// line; a tiny nudge away from zero keeps them whole.
fn wheelScale(notches: f64, lines: f64) f64 {
    return notches * lines / 3 * (1 + 1e-12);
}

test wheelScale {
    // As the core does with the default multiplier, for many cell heights.
    var cell: f64 = 5;
    while (cell < 200) : (cell += 1) {
        for ([_]f64{ 1, 2, 4, 5, 7, 10, 100 }) |lines| {
            for ([_]f64{ 1, -1 }) |notches| {
                const offset = wheelScale(notches, lines) * cell * 3;
                try std.testing.expectEqual(notches * lines, @trunc(offset / cell));
            }
        }
    }
}

/// Handle a key message. Returns true if the message was handled and
/// shouldn't be passed on to DefWindowProc.
fn keyEvent(
    self: *Surface,
    msg: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) bool {
    const vk: c.UINT = @intCast(wparam & 0xFFFF);
    self.last_key_ms = c.GetTickCount64();

    // Keys being processed by an IME are handled by the IME messages.
    if (vk == c.VK_PROCESSKEY) return false;

    const l: usize = @bitCast(lparam);
    const action: input.Action = switch (msg) {
        c.WM_KEYUP, c.WM_SYSKEYUP => .release,
        else => if ((l >> 30) & 1 != 0) .repeat else .press,
    };

    const native = key.nativeKeycode(wparam, lparam);
    const scancode: c.UINT = native & 0xFF;
    const mods = key.currentMods();

    // The digits of an Alt code; its character comes as WM_CHAR when Alt
    // is released. If Windows made characters of the digits themselves
    // (as it does for injected keys without scancodes), drop those.
    if (key.altCode(key.physicalKey(native), mods)) {
        var peeked: c.MSG = undefined;
        while (c.PeekMessageW(&peeked, self.hwnd, c.WM_SYSCHAR, c.WM_SYSCHAR, c.PM_REMOVE) != 0 or
            c.PeekMessageW(&peeked, self.hwnd, c.WM_CHAR, c.WM_CHAR, c.PM_REMOVE) != 0)
        {}
        return true;
    }

    // Collect the text for this key. TranslateMessage has already
    // queued the character messages for it, so we take them out of the
    // queue so they aren't processed again.
    var utf16_buf: [8]u16 = undefined;
    var utf16_len: usize = 0;
    var composing = false;
    if (action != .release) {
        var peeked: c.MSG = undefined;
        while (utf16_len < utf16_buf.len) {
            if (c.PeekMessageW(&peeked, self.hwnd, c.WM_CHAR, c.WM_DEADCHAR, c.PM_REMOVE) == 0 and
                c.PeekMessageW(&peeked, self.hwnd, c.WM_SYSCHAR, c.WM_SYSDEADCHAR, c.PM_REMOVE) == 0)
            {
                break;
            }

            switch (peeked.message) {
                c.WM_DEADCHAR, c.WM_SYSDEADCHAR => composing = true,
                else => {},
            }
            utf16_buf[utf16_len] = @truncate(peeked.wParam);
            utf16_len += 1;
        }
    }
    const utf16 = utf16_buf[0..utf16_len];

    var utf8_buf: [32]u8 = undefined;
    var consumed_mods: input.Mods = .{};
    const altgr = mods.ctrl and mods.alt and key.altGr();
    const utf8: []const u8 = utf8: {
        // With control (but not AltGr) Windows produces control characters,
        // or nothing at all. We want the text of the key itself.
        if (mods.ctrl and !altgr and action != .release and
            (utf16.len == 0 or key.isControl(utf16)))
        {
            break :utf8 key.textWithoutCtrl(vk, scancode, &utf8_buf);
        }

        break :utf8 key.utf16ToUtf8Buf(utf16, &utf8_buf);
    };

    // Determine the modifiers that were consumed to produce the text.
    if (utf8.len > 0 and !(utf8.len == 1 and std.ascii.isControl(utf8[0]))) {
        if (mods.shift) consumed_mods.shift = true;
        if (altgr) {
            consumed_mods.ctrl = true;
            consumed_mods.alt = true;
        }
    }

    const event: input.KeyEvent = .{
        .action = action,
        .key = key.physicalKey(native),
        .mods = mods,
        .consumed_mods = consumed_mods,
        .composing = composing,
        .utf8 = utf8,
        .unshifted_codepoint = key.unshiftedCodepoint(vk, scancode),
        .win32 = win32KeyData(vk, l, action, composing, utf16),
    };

    const effect = self.core_surface.keyCallback(event) catch |err| {
        log.err("error in key callback err={}", .{err});
        return true;
    };

    // Like GTK, the bell stops ringing on any key the core uses.
    if (effect == .consumed and action != .release) self.setBellPending(false);

    // Let Windows handle system keys we didn't use, such as alt+F4 to
    // close the window and alt+space for the system menu.
    if (effect == .ignored and (msg == c.WM_SYSKEYDOWN or msg == c.WM_SYSKEYUP)) {
        if (vk == c.VK_F4 or vk == c.VK_SPACE) return false;
    }

    return true;
}

/// What Windows told us about a key, for win32 input mode's key records:
/// the virtual key code and scan code of WM_KEYDOWN, and the character
/// its WM_CHAR typed (the first UTF-16 unit, Ctrl's control character
/// included, or none). A release has no WM_CHAR, so its character is
/// left to the encoder, as is a dead key's.
fn win32KeyData(
    vk: c.UINT,
    lparam: usize,
    action: input.Action,
    composing: bool,
    utf16: []const u16,
) input.KeyEvent.Win32 {
    const has_char = action != .release and !composing;
    return .{
        .virtual_key = @intCast(vk & 0xFF),
        .scan_code = @intCast((lparam >> 16) & 0xFF),
        .extended = (lparam >> 24) & 1 != 0,
        .has_unicode_char = has_char,
        .unicode_char = if (has_char and utf16.len > 0) utf16[0] else 0,
    };
}

test win32KeyData {
    const testing = std.testing;
    // Ctrl+A: VK_A, scan code 0x1E, typing 0x01.
    const a = win32KeyData('A', 0x001E0001, .press, false, &.{0x01});
    try testing.expectEqual(@as(u16, 'A'), a.virtual_key);
    try testing.expectEqual(@as(u16, 0x1E), a.scan_code);
    try testing.expect(!a.extended);
    try testing.expect(a.has_unicode_char);
    try testing.expectEqual(@as(u16, 0x01), a.unicode_char);

    // Up, an extended key that types nothing.
    const up = win32KeyData(c.VK_UP, 0x01480001, .press, false, &.{});
    try testing.expect(up.extended);
    try testing.expectEqual(@as(u16, 0x48), up.scan_code);
    try testing.expect(up.has_unicode_char);
    try testing.expectEqual(@as(u16, 0), up.unicode_char);

    // A release's character isn't known.
    const release = win32KeyData('A', 0xC01E0001, .release, false, &.{});
    try testing.expect(!release.has_unicode_char);
}

/// Handle a character that wasn't part of a key event, such as text
/// committed by an IME.
fn charEvent(self: *Surface, unit: u16) void {
    var units: [2]u16 = undefined;
    const slice: []const u16 = if (std.unicode.utf16IsHighSurrogate(unit)) {
        self.high_surrogate = unit;
        return;
    } else if (std.unicode.utf16IsLowSurrogate(unit)) slice: {
        const high = self.high_surrogate orelse return;
        self.high_surrogate = null;
        units = .{ high, unit };
        break :slice &units;
    } else slice: {
        self.high_surrogate = null;
        units[0] = unit;
        break :slice units[0..1];
    };

    var buf: [8]u8 = undefined;
    const text = key.utf16ToUtf8Buf(slice, &buf);
    if (text.len == 0) return;
    self.commitText(text);
}

/// Send text that isn't from a key we've processed, such as an IME's
/// result or the emoji panel's. Like GTK, it's a key press with no key
/// rather than a paste, which bracketed paste would wrap in markers.
fn commitText(self: *Surface, text: []const u8) void {
    _ = self.core_surface.keyCallback(.{
        .action = .press,
        .key = .unidentified,
        .mods = .{},
        .consumed_mods = .{},
        .composing = false,
        .utf8 = text,
    }) catch |err| {
        log.err("error in key callback err={}", .{err});
    };
}

/// Handle a change to the IME composition. The in-progress composition
/// is shown as preedit text, and the result is sent as text input.
fn imeComposition(self: *Surface, lparam: c.LPARAM) void {
    const himc = c.ImmGetContext(self.hwnd) orelse return;
    defer _ = c.ImmReleaseContext(self.hwnd, himc);

    const flags: c.DWORD = @truncate(@as(usize, @bitCast(lparam)));
    const alloc = self.app.core_app.alloc;

    if (flags & c.GCS_RESULTSTR != 0) {
        if (imeString(alloc, himc, c.GCS_RESULTSTR)) |result| {
            defer alloc.free(result);
            self.preedit(null);
            if (result.len > 0) self.commitText(result);
        }
    }

    if (flags & c.GCS_COMPSTR != 0) {
        if (imeString(alloc, himc, c.GCS_COMPSTR)) |comp| {
            defer alloc.free(comp);
            self.preedit(if (comp.len > 0) comp else null);
        }
    }
}

/// Get one of the IME composition strings as UTF-8.
fn imeString(alloc: Allocator, himc: c.HIMC, index: c.DWORD) ?[:0]u8 {
    // The length is in bytes.
    const len = c.ImmGetCompositionStringW(himc, index, null, 0);
    if (len < 0) return null;
    const buf = alloc.alloc(u16, @as(usize, @intCast(len)) / 2) catch return null;
    defer alloc.free(buf);
    // Only what it copied (also in bytes), never the rest of the buffer.
    const copied: usize = if (buf.len > 0)
        @intCast(@max(0, c.ImmGetCompositionStringW(himc, index, buf.ptr, @intCast(len))))
    else
        0;
    return util.utf8Alloc(alloc, buf[0..@min(copied / 2, buf.len)]) catch null;
}

fn preedit(self: *Surface, text: ?[]const u8) void {
    self.core_surface.preeditCallback(text) catch |err| {
        log.err("error in preedit callback err={}", .{err});
    };
}

/// Move the IME windows to our cursor.
fn updateImePosition(self: *Surface) void {
    const himc = c.ImmGetContext(self.hwnd) orelse return;
    defer _ = c.ImmReleaseContext(self.hwnd, himc);

    // Win32 wants physical pixels, not scaled points. The point is the
    // horizontal middle and bottom of the cursor cell.
    const pos = self.core_surface.imePointScaled(.{ .x = 1, .y = 1 });
    const x: c_int = @intFromFloat(pos.x);
    const y: c_int = @intFromFloat(pos.y);
    const height: c_int = @intFromFloat(pos.height);

    var form: c.COMPOSITIONFORM = .{
        .dwStyle = c.CFS_POINT,
        .ptCurrentPos = .{ .x = x, .y = y - height },
        .rcArea = std.mem.zeroes(c.RECT),
    };
    _ = c.ImmSetCompositionWindow(himc, &form);

    // Place the candidate window below the cursor, never covering it.
    var candidate: c.CANDIDATEFORM = .{
        .dwIndex = 0,
        .dwStyle = c.CFS_EXCLUDE,
        .ptCurrentPos = .{ .x = x, .y = y },
        .rcArea = .{ .left = x, .top = y - height, .right = x + 1, .bottom = y },
    };
    _ = c.ImmSetCandidateWindow(himc, &candidate);
}
