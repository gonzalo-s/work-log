const std = @import("std");
const runner = @import("runner");
const native_sdk = @import("native_sdk");
const builtin = @import("builtin");
const update_check = @import("update_check.zig");

pub const panic = std.debug.FullPanic(native_sdk.debug.capturePanic);

const window_width: f32 = 1000;
const window_height: f32 = 700;

/// Keep in sync with `.version` in app.zon (shown in the About panel).
const app_version = "0.4.0";

const max_entries = 512;
const max_text_len = 512;
const day_names = [7][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const hotkey_timer_id: u64 = 42;
const hotkey_interval_ns: u64 = 150_000_000;
const clipboard_read_timer_id: u64 = 43;
const clipboard_read_delay_ns: u64 = 200_000_000;
const update_first_timer_id: u64 = 44;
const update_daily_timer_id: u64 = 45;
/// Let startup settle (and the network come up after sign-in) first.
const update_first_delay_ns: u64 = 30 * std.time.ns_per_s;
const update_interval_ns: u64 = 24 * std.time.ns_per_hour;

const hotkey_mod_ctrl: u8 = 1;
const hotkey_mod_alt: u8 = 2;
const hotkey_mod_shift: u8 = 4;
const hotkey_mod_win: u8 = 8;

const Theme = enum { auto, light, dark };

var work_start_hour: u8 = 9;
var work_end_hour: u8 = 17;
var app_theme: Theme = .auto;
var fill_gaps: bool = false;
var show_weekends: bool = false;
var check_updates: bool = true;
var hotkey_mods: u8 = hotkey_mod_ctrl | hotkey_mod_alt;
var hotkey_key: u8 = 'L';

/// A combo needs at least one modifier so the key alone never fires as a
/// system-wide hotkey while typing normally.
fn isValidHotkeyMods(mods: u8) bool {
    return mods >= 1 and mods <= 15;
}

fn isValidHotkeyKey(key: u8) bool {
    return (key >= 'A' and key <= 'Z') or (key >= '0' and key <= '9');
}

/// Pure combination check shared by the live poller and its tests: every
/// modifier bit set in `mods` must be currently held, and `key_down` must be
/// true. Modifiers not in `mods` are ignored even if incidentally held,
/// matching today's exact ctrl+alt+l-only check.
fn hotkeyMatches(mods: u8, ctrl: bool, alt: bool, shift: bool, win: bool, key_down: bool) bool {
    if (!key_down) return false;
    if ((mods & hotkey_mod_ctrl) != 0 and !ctrl) return false;
    if ((mods & hotkey_mod_alt) != 0 and !alt) return false;
    if ((mods & hotkey_mod_shift) != 0 and !shift) return false;
    if ((mods & hotkey_mod_win) != 0 and !win) return false;
    return true;
}

const Entry = struct {
    date: [10]u8,
    timestamp: i64,
    text_buf: [max_text_len]u8,
    text_len: usize,
};

const platform = native_sdk.platform;

const app_permissions = [_][]const u8{
    native_sdk.security.permission_window,
    native_sdk.security.permission_command,
    native_sdk.security.permission_clipboard,
};
const bridge_origins = [_][]const u8{ "zero://inline", "zero://app" };
const clipboard_permission = [_][]const u8{native_sdk.security.permission_clipboard};
const command_permission = [_][]const u8{native_sdk.security.permission_command};
const builtin_policies = [_]native_sdk.BridgeCommandPolicy{
    .{ .name = "native-sdk.clipboard.readText", .permissions = &clipboard_permission, .origins = &bridge_origins },
    .{ .name = "native-sdk.clipboard.writeText", .permissions = &clipboard_permission, .origins = &bridge_origins },
    .{ .name = "native-sdk.command.invoke", .permissions = &command_permission, .origins = &bridge_origins },
    .{ .name = "native-sdk.command.list", .permissions = &command_permission, .origins = &bridge_origins },
    .{ .name = "native-sdk.dialog.saveFile", .permissions = &.{}, .origins = &bridge_origins },
};
const app_bridge_policies = [_]native_sdk.BridgeCommandPolicy{
    .{ .name = "app.get-calendar", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.nav-prev", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.nav-next", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.nav-today", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.set-view-month", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.set-view-week", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.set-view-day", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.set-view-analytics", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.get-settings", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.save-settings", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.export-data", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.toggle-weekends", .permissions = &.{}, .origins = &bridge_origins },
    .{ .name = "app.check-updates", .permissions = &.{}, .origins = &bridge_origins },
};
const tray_items = [_]native_sdk.TrayMenuItem{
    .{ .id = 1, .label = "Store Clipboard (default Ctrl+Alt+L)", .command = "app.store" },
    .{ .id = 2, .label = "Show Window", .command = "app.show-window" },
    .{ .id = 3, .separator = true },
    .{ .id = 4, .label = "Exit", .command = "app.exit" },
};
const tray_icon_for_light_taskbar = "assets/icon.ico";
const tray_icon_for_dark_taskbar = "assets/icon-white.ico";

// Embedded so the built exe is a single portable file: on Windows these
// bytes are self-extracted (see extractPortableAssets) into the app's
// %APPDATA% folder at startup rather than requiring an "assets" folder
// and a WebView2Loader.dll to sit next to the exe. @embedFile can't reach
// outside its module's root ("outside package path"), and main.zig's
// module root is src/ - so these are copies of the top-level assets/
// files, kept under src/assets/ purely so they're embeddable; the
// top-level assets/ originals are unchanged and still used for
// packaging and the non-Windows/dev-mode relative-path fallback below.
// The loader is named .dat, not .dll, only because it's written out with
// the real WebView2Loader.dll name at extraction time regardless.
const embedded_webview2_loader = @embedFile("assets/webview2loader.dat");
const embedded_tray_icon_light = @embedFile("assets/icon.ico");
const embedded_tray_icon_dark = @embedFile("assets/icon-white.ico");

var tray_icon_light_path_buf: [512]u8 = undefined;
var tray_icon_light_path_len: usize = 0;
var tray_icon_dark_path_buf: [512]u8 = undefined;
var tray_icon_dark_path_len: usize = 0;

fn trayIconPathFor(scheme: platform.ColorScheme) []const u8 {
    return switch (scheme) {
        .dark => if (tray_icon_dark_path_len > 0) tray_icon_dark_path_buf[0..tray_icon_dark_path_len] else tray_icon_for_dark_taskbar,
        .light => if (tray_icon_light_path_len > 0) tray_icon_light_path_buf[0..tray_icon_light_path_len] else tray_icon_for_light_taskbar,
    };
}
const shell_views = [_]native_sdk.ShellView{
    .{ .label = "main", .kind = .webview, .url = "zero://inline", .fill = true },
};
const shell_windows = [_]native_sdk.ShellWindow{.{
    .label = "main",
    .title = "Work Log",
    .width = window_width,
    .height = window_height,
    .views = &shell_views,
}};
const shell_scene: native_sdk.ShellConfig = .{ .windows = &shell_windows };

var hotkey_was_down: bool = false;

// Rendered views are sized for the worst realistic month (hundreds of
// entries, each emitted twice: label + full-text tooltip). These live in
// static memory, not on the stack. The page shell (CSS/JS) is ~35 KB on
// top of the view body.
const view_buf_size = 512 * 1024;
const html_buf_size = view_buf_size + 128 * 1024;
var view_render_buf: [view_buf_size]u8 = undefined;

const WorkLogApp = struct {
    entries: [max_entries]Entry = undefined,
    entry_count: usize = 0,
    data_path_buf: [512]u8 = undefined,
    data_path_len: usize = 0,
    html_buf: [html_buf_size]u8 = undefined,
    html_len: usize = 0,
    pending_clipboard_read: bool = false,
    clip_snapshot: ClipboardSnapshot = .{},
    started: bool = false,
    handlers: [13]native_sdk.bridge.Handler = undefined,

    fn app(self: *@This()) native_sdk.App {
        return .{
            .context = self,
            .name = "work-log",
            .source = native_sdk.WebViewSource.html(&self.html_buf),
            .source_fn = source,
            .scene_fn = scene,
            .start_fn = start,
            .event_fn = event,
        };
    }

    fn bridge(self: *@This()) native_sdk.BridgeDispatcher {
        self.handlers = .{
            .{ .name = "app.get-calendar", .context = self, .invoke_fn = getCalendarHandler },
            .{ .name = "app.nav-prev", .context = self, .invoke_fn = navPrevHandler },
            .{ .name = "app.nav-next", .context = self, .invoke_fn = navNextHandler },
            .{ .name = "app.nav-today", .context = self, .invoke_fn = navTodayHandler },
            .{ .name = "app.set-view-month", .context = self, .invoke_fn = setViewMonthHandler },
            .{ .name = "app.set-view-week", .context = self, .invoke_fn = setViewWeekHandler },
            .{ .name = "app.set-view-day", .context = self, .invoke_fn = setViewDayHandler },
            .{ .name = "app.set-view-analytics", .context = self, .invoke_fn = setViewAnalyticsHandler },
            .{ .name = "app.get-settings", .context = self, .invoke_fn = getSettingsHandler },
            .{ .name = "app.save-settings", .context = self, .invoke_fn = saveSettingsHandler },
            .{ .name = "app.export-data", .context = self, .invoke_fn = exportDataHandler },
            .{ .name = "app.toggle-weekends", .context = self, .invoke_fn = toggleWeekendsHandler },
            .{ .name = "app.check-updates", .context = self, .invoke_fn = checkUpdatesHandler },
        };
        return .{
            .policy = .{ .enabled = true, .commands = &app_bridge_policies },
            .registry = .{ .handlers = &self.handlers },
        };
    }

    fn renderCurrentViewJson(self: *@This(), output: []u8) []const u8 {
        const cal_buf = &view_render_buf;
        const cal_len = writeViewBodyChecked(cal_buf, 0, self.entries[0..self.entry_count]);

        var pos: usize = 0;
        pos = appendStr(output, pos, "{\"html\":");
        const html_json = native_sdk.bridge.writeJsonStringValue(output[pos..], cal_buf[0..cal_len]);
        pos += html_json.len;
        pos = appendStr(output, pos, ",\"status\":");
        const status_json = native_sdk.bridge.writeJsonStringValue(output[pos..], currentStatus());
        pos += status_json.len;
        pos = appendStr(output, pos, ",\"update_state\":\"");
        pos = appendStr(output, pos, @tagName(update_ui_state));
        pos = appendStr(output, pos, "\",\"update_latest\":");
        const latest_json = native_sdk.bridge.writeJsonStringValue(output[pos..], update_latest_buf[0..update_latest_len]);
        pos += latest_json.len;
        pos = appendStr(output, pos, "}");
        return output[0..pos];
    }

    fn checkUpdatesHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        startUpdateCheck(true);
        return self.renderCurrentViewJson(output);
    }

    fn getCalendarHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.renderCurrentViewJson(output);
    }

    fn navPrevHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        navigateView(-1);
        return self.renderCurrentViewJson(output);
    }

    fn navNextHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        navigateView(1);
        return self.renderCurrentViewJson(output);
    }

    fn navTodayHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        resetViewToToday();
        return self.renderCurrentViewJson(output);
    }

    fn setViewMonthHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        view_mode = .month;
        return self.renderCurrentViewJson(output);
    }

    fn setViewWeekHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        view_mode = .week;
        return self.renderCurrentViewJson(output);
    }

    fn setViewDayHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        view_mode = .day;
        return self.renderCurrentViewJson(output);
    }

    fn setViewAnalyticsHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        view_mode = .analytics;
        return self.renderCurrentViewJson(output);
    }

    fn getSettingsHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        _ = context;
        const theme_str = switch (app_theme) {
            .auto => "auto",
            .light => "light",
            .dark => "dark",
        };
        return std.fmt.bufPrint(output, "{{\"work_start_hour\":{d},\"work_end_hour\":{d},\"theme\":\"{s}\",\"fill_gaps\":{s},\"hotkey_mods\":{d},\"hotkey_key\":{d},\"run_at_startup\":{s},\"check_updates\":{s},\"version\":\"{s}\"}}", .{
            work_start_hour,
            work_end_hour,
            theme_str,
            @as([]const u8, if (fill_gaps) "true" else "false"),
            hotkey_mods,
            hotkey_key,
            @as([]const u8, if (isRunAtStartupEnabled()) "true" else "false"),
            @as([]const u8, if (check_updates) "true" else "false"),
            app_version,
        }) catch "{}";
    }

    fn saveSettingsHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        const payload = invocation.request.payload;

        if (jsonUnsignedField(payload, "work_start_hour")) |v| {
            if (v <= 23) work_start_hour = v;
        }
        if (jsonUnsignedField(payload, "work_end_hour")) |v| {
            if (v <= 23) work_end_hour = v;
        }
        var theme_buf: [16]u8 = undefined;
        if (jsonStringField(payload, "theme", &theme_buf)) |theme_val| {
            if (std.mem.eql(u8, theme_val, "light")) {
                app_theme = .light;
            } else if (std.mem.eql(u8, theme_val, "dark")) {
                app_theme = .dark;
            } else {
                app_theme = .auto;
            }
        }
        if (jsonBoolField(payload, "fill_gaps")) |v| {
            fill_gaps = v;
        }
        if (jsonUnsignedField(payload, "hotkey_mods")) |v| {
            if (isValidHotkeyMods(v)) hotkey_mods = v;
        }
        if (jsonUnsignedField(payload, "hotkey_key")) |v| {
            if (isValidHotkeyKey(v)) hotkey_key = v;
        }

        if (jsonBoolField(payload, "check_updates")) |v| {
            check_updates = v;
        }

        self.saveSettings();
        setStatus("Settings saved.");
        if (jsonBoolField(payload, "run_at_startup")) |want| {
            // Only touch the registry when the choice actually changes, so
            // saving unrelated settings never rewrites the Run entry.
            if (want != isRunAtStartupEnabled()) {
                if (setRunAtStartup(want)) {
                    setStatus(if (want) "Settings saved. Work Log will start with Windows." else "Settings saved. Work Log will no longer start with Windows.");
                } else {
                    setStatus("Settings saved, but the startup option could not be changed (it may be blocked by policy).");
                }
            }
        }
        return self.renderCurrentViewJson(output);
    }

    fn toggleWeekendsHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        _ = invocation;
        const self: *@This() = @ptrCast(@alignCast(context));
        show_weekends = !show_weekends;
        self.saveSettings();
        return self.renderCurrentViewJson(output);
    }

    fn exportDataHandler(context: *anyopaque, invocation: native_sdk.bridge.Invocation, output: []u8) anyerror![]const u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        const payload = invocation.request.payload;

        var path_buf: [512]u8 = undefined;
        const path = jsonStringField(payload, "path", &path_buf) orelse {
            return std.fmt.bufPrint(output, "{{\"ok\":false}}", .{}) catch "{\"ok\":false}";
        };
        const ok = self.writeEntriesToPath(path);
        return std.fmt.bufPrint(output, "{{\"ok\":{s}}}", .{@as([]const u8, if (ok) "true" else "false")}) catch "{\"ok\":false}";
    }

    fn scene(_: *anyopaque) anyerror!native_sdk.ShellConfig {
        return shell_scene;
    }

    fn source(context: *anyopaque) anyerror!native_sdk.WebViewSource {
        const self: *@This() = @ptrCast(@alignCast(context));
        return native_sdk.WebViewSource.html(self.html_buf[0..self.html_len]);
    }

    fn start(context: *anyopaque, runtime: *native_sdk.Runtime) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.started = true;
        debugLog("start: app started, creating tray and timer");
        try runtime.createTray(.{
            .icon_path = trayIconPathFor(runtime.appearance.color_scheme),
            .tooltip = "Work Log - your shortcut (default Ctrl+Alt+L) to store",
            .items = &tray_items,
        });
        setupTrayOnlyWindow(launchedFromStartup());
        try runtime.startTimer(hotkey_timer_id, hotkey_interval_ns, true);
        // Update checks are best-effort: a timer failure must not stop the app.
        runtime.startTimer(update_first_timer_id, update_first_delay_ns, false) catch {};
        runtime.startTimer(update_daily_timer_id, update_interval_ns, true) catch {};
    }

    fn event(context: *anyopaque, runtime: *native_sdk.Runtime, event_value: native_sdk.Event) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        switch (event_value) {
            .command => |cmd| {
                debugLogWithText("command received: ", cmd.name);
                if (std.mem.eql(u8, cmd.name, "app.store")) {
                    self.handleStore(runtime, cmd.window_id);
                } else if (std.mem.startsWith(u8, cmd.name, "app.copy-day-") and cmd.name.len >= 23) {
                    self.handleCopyDay(runtime, cmd.window_id, cmd.name[13..23]);
                } else if (std.mem.startsWith(u8, cmd.name, "app.copy-entry-")) {
                    self.handleCopyEntry(cmd.name["app.copy-entry-".len..]);
                } else if (std.mem.startsWith(u8, cmd.name, "app.open-entry-")) {
                    self.handleOpenEntry(cmd.name["app.open-entry-".len..]);
                } else if (std.mem.startsWith(u8, cmd.name, "app.delete-")) {
                    self.handleDelete(runtime, cmd.window_id, cmd.name[11..]);
                } else if (std.mem.eql(u8, cmd.name, "app.show-window")) {
                    if (main_hwnd) |hwnd| {
                        _ = w32.ShowWindow(hwnd, w32.SW_SHOW);
                        _ = w32.SetForegroundWindow(hwnd);
                    }
                } else if (std.mem.eql(u8, cmd.name, "app.open-release-page")) {
                    runtime.openExternalUrl(update_check.release_page_url) catch |err| {
                        debugLogWithText("open release page failed: ", @errorName(err));
                        setStatus("Could not open the release page in the browser.");
                    };
                } else if (std.mem.eql(u8, cmd.name, "app.exit")) {
                    if (main_hwnd) |hwnd| {
                        _ = w32.DestroyWindow(hwnd);
                    }
                }
            },
            .timer => |timer| {
                if (timer.id == hotkey_timer_id) {
                    if (checkGlobalHotkey()) {
                        showToast(runtime, "Checking entry...", "");
                        self.clip_snapshot.deinit();
                        self.clip_snapshot = snapshotClipboard();
                        simulateCtrlC();
                        self.pending_clipboard_read = true;
                        runtime.startTimer(clipboard_read_timer_id, clipboard_read_delay_ns, false) catch {};
                    }
                } else if (timer.id == clipboard_read_timer_id) {
                    if (self.pending_clipboard_read) {
                        self.pending_clipboard_read = false;
                        self.handleStore(runtime, 1);
                        // The capture borrowed the user's clipboard; give back
                        // whatever text they had copied before the hotkey.
                        restoreClipboard(&self.clip_snapshot);
                        self.clip_snapshot.deinit();
                    }
                } else if (timer.id == update_first_timer_id or timer.id == update_daily_timer_id) {
                    if (check_updates) startUpdateCheck(false);
                }
                // Pick up a finished background update check on the UI thread.
                if (update_check.poll()) |result| handleUpdateResult(runtime, result);
            },
            .lifecycle => |lifecycle| switch (lifecycle) {
                .activate => {
                    debugLog("lifecycle: activate - reloading data");
                    self.loadFromFile();
                    self.rebuildHtml();
                    if (self.started) {
                        self.reloadWebView(runtime, 1);
                    }
                },
                else => {},
            },
            .appearance_changed => |appearance| {
                runtime.createTray(.{
                    .icon_path = trayIconPathFor(appearance.color_scheme),
                    .tooltip = "Work Log - your shortcut (default Ctrl+Alt+L) to store",
                    .items = &tray_items,
                }) catch {};
            },
            .shortcut, .effects_wake, .audio, .files_dropped, .gpu_surface_frame, .gpu_surface_resized, .gpu_surface_input, .canvas_widget_pointer, .canvas_widget_keyboard, .canvas_widget_scroll, .canvas_widget_file_drop, .canvas_widget_drag, .canvas_widget_context_menu, .canvas_widget_context_menu_request, .canvas_widget_dismiss, .canvas_widget_context_press, .canvas_widget_resize, .canvas_widget_change, .window_closed, .automation_provenance => {},
        }
    }

    fn handleStore(self: *@This(), runtime: *native_sdk.Runtime, window_id: platform.WindowId) void {
        debugLog("handleStore: reading clipboard...");
        var clip_buf: [max_text_len]u8 = undefined;
        const clip_text = readSystemClipboard(&clip_buf) orelse {
            debugLog("handleStore: clipboard returned null (no text)");
            setStatus("No text in clipboard.");
            showToast(runtime, "No text found", "Select some text before pressing the hotkey.");
            return;
        };
        if (clip_text.len == 0) {
            debugLog("handleStore: clipboard is empty");
            setStatus("Clipboard is empty.");
            showToast(runtime, "No text found", "Select some text before pressing the hotkey.");
            return;
        }
        debugLogWithText("handleStore: got clipboard text: ", clip_text);

        const today = todayDateStr();

        if (self.isDuplicate(&today, clip_text)) {
            debugLog("handleStore: duplicate, skipping");
            setStatus("Already stored today.");
            showToast(runtime, "Duplicate entry", "Already stored today.");
            return;
        }

        if (self.entry_count >= max_entries) {
            setStatus("Storage full.");
            showToast(runtime, "Storage full", "Export or clear old entries.");
            return;
        }

        var entry = &self.entries[self.entry_count];
        entry.date = today;
        entry.timestamp = nowTimestamp();
        const copy_len = @min(clip_text.len, max_text_len);
        @memcpy(entry.text_buf[0..copy_len], clip_text[0..copy_len]);
        entry.text_len = copy_len;
        self.entry_count += 1;

        self.saveToFile();
        debugLog("handleStore: saved to file, rebuilding HTML");
        self.rebuildHtml();
        self.reloadWebView(runtime, window_id);

        var store_status_buf: [128]u8 = undefined;
        const display_len = @min(copy_len, 60);
        const status = std.fmt.bufPrint(&store_status_buf, "Stored: {s}", .{clip_text[0..display_len]}) catch "Stored entry.";
        setStatus(status);
        showToast(runtime, "Entry saved", clip_text[0..display_len]);
    }

    fn handleCopyDay(self: *@This(), runtime: *native_sdk.Runtime, window_id: platform.WindowId, target_date: []const u8) void {
        _ = runtime;
        _ = window_id;
        if (target_date.len != 10) return;

        var result: std.ArrayList(u8) = .empty;
        defer result.deinit(std.heap.page_allocator);

        var copied: usize = 0;
        for (self.entries[0..self.entry_count]) |entry| {
            if (std.mem.eql(u8, &entry.date, target_date[0..10])) {
                copied += 1;
                const text = entry.text_buf[0..entry.text_len];
                if (result.items.len > 0) {
                    result.append(std.heap.page_allocator, '\n') catch {
                        setStatus("Copy failed: out of memory.");
                        return;
                    };
                }
                result.appendSlice(std.heap.page_allocator, text) catch {
                    setStatus("Copy failed: out of memory.");
                    return;
                };
            }
        }

        if (result.items.len == 0) {
            setStatus("No entries for this day.");
            return;
        }

        writeSystemClipboard(result.items);
        var status_tmp: [64]u8 = undefined;
        const status = std.fmt.bufPrint(&status_tmp, "Copied {d} entries from {s}.", .{ copied, target_date[0..10] }) catch "Copied day entries to clipboard.";
        setStatus(status);
    }

    fn handleCopyEntry(self: *@This(), key: []const u8) void {
        const pos = findEntryByKey(self.entries[0..self.entry_count], key) orelse {
            setStatus("Copy failed: entry not found.");
            return;
        };
        const text = self.entries[pos].text_buf[0..self.entries[pos].text_len];
        writeSystemClipboard(text);
        var status_tmp: [128]u8 = undefined;
        const display_len = @min(text.len, 80);
        const status = std.fmt.bufPrint(&status_tmp, "Copied: {s}", .{text[0..display_len]}) catch "Copied entry to clipboard.";
        setStatus(status);
    }

    fn handleOpenEntry(self: *@This(), key: []const u8) void {
        const pos = findEntryByKey(self.entries[0..self.entry_count], key) orelse return;
        const text = self.entries[pos].text_buf[0..self.entries[pos].text_len];
        if (!openUrlInBrowser(text)) {
            debugLogWithText("handleOpenEntry: could not open: ", text);
            setStatus("Could not open that link in the browser.");
        }
    }

    fn handleDelete(self: *@This(), runtime: *native_sdk.Runtime, window_id: platform.WindowId, key: []const u8) void {
        debugLogWithText("handleDelete: key=", key);
        const delete_pos = findEntryByKey(self.entries[0..self.entry_count], key);

        if (delete_pos) |dp| {
            debugLog("handleDelete: found entry, removing");
            var i = dp;
            while (i + 1 < self.entry_count) : (i += 1) {
                self.entries[i] = self.entries[i + 1];
            }
            self.entry_count -= 1;
            self.saveToFile();
            self.rebuildHtml();
            self.reloadWebView(runtime, window_id);
            setStatus("Entry deleted.");
        } else {
            debugLog("handleDelete: entry not found");
        }
    }

    fn isDuplicate(self: *@This(), date: *const [10]u8, text: []const u8) bool {
        for (self.entries[0..self.entry_count]) |entry| {
            if (std.mem.eql(u8, &entry.date, date)) {
                const entry_text = entry.text_buf[0..entry.text_len];
                if (std.mem.eql(u8, entry_text, text[0..@min(text.len, max_text_len)])) {
                    return true;
                }
            }
        }
        return false;
    }

    fn rebuildHtml(self: *@This()) void {
        self.html_len = writeHtmlToBuffer(&self.html_buf, self.entries[0..self.entry_count]);
        @memset(self.html_buf[self.html_len..], 0);
    }

    fn reloadWebView(self: *@This(), runtime: *native_sdk.Runtime, window_id: platform.WindowId) void {
        _ = self;
        _ = runtime;
        _ = window_id;
        debugLog("reloadWebView: content updated in buffer, JS polls app.get-calendar to pick it up");
    }

    fn initDataPath(self: *@This()) void {
        if (builtin.os.tag == .windows) {
            var env_buf: [260]u16 = undefined;
            const len = w32.GetEnvironmentVariableW(&[_:0]u16{ 'A', 'P', 'P', 'D', 'A', 'T', 'A' }, &env_buf, 260);
            if (len > 0 and len < 260) {
                var utf8_pos: usize = 0;
                for (0..len) |i| {
                    const cp: u21 = env_buf[i];
                    if (cp < 0x80 and utf8_pos < self.data_path_buf.len) {
                        self.data_path_buf[utf8_pos] = @intCast(cp);
                        utf8_pos += 1;
                    }
                }
                const suffix = "\\work-log\\data.csv";
                const dir_suffix = "\\work-log";
                if (utf8_pos + suffix.len < self.data_path_buf.len) {
                    var dir_path_buf: [512]u8 = undefined;
                    @memcpy(dir_path_buf[0..utf8_pos], self.data_path_buf[0..utf8_pos]);
                    @memcpy(dir_path_buf[utf8_pos .. utf8_pos + dir_suffix.len], dir_suffix);
                    dir_path_buf[utf8_pos + dir_suffix.len] = 0;
                    var wide_dir: [512]u16 = undefined;
                    for (0..utf8_pos + dir_suffix.len) |i| {
                        wide_dir[i] = dir_path_buf[i];
                    }
                    wide_dir[utf8_pos + dir_suffix.len] = 0;
                    _ = w32.CreateDirectoryW(@ptrCast(&wide_dir), null);

                    @memcpy(self.data_path_buf[utf8_pos .. utf8_pos + suffix.len], suffix);
                    self.data_path_len = utf8_pos + suffix.len;
                }
            }
        }
    }

    fn dataPath(self: *@This()) []const u8 {
        return self.data_path_buf[0..self.data_path_len];
    }

    fn settingsPath(self: *@This(), buf: *[512]u8) []const u8 {
        if (self.data_path_len < 8) return buf[0..0];
        const dir_len = self.data_path_len - 8; // strip trailing "data.csv"
        @memcpy(buf[0..dir_len], self.data_path_buf[0..dir_len]);
        const suffix = "settings.txt";
        @memcpy(buf[dir_len .. dir_len + suffix.len], suffix);
        return buf[0 .. dir_len + suffix.len];
    }

    /// Writes the embedded WebView2Loader.dll and tray icons out to the
    /// app's %APPDATA% folder and points the OS DLL search path and the
    /// tray icon paths at them, so the shipped exe needs no companion
    /// "assets" folder or WebView2Loader.dll sitting next to it - the
    /// whole app is a single portable .exe. Must run before the WebView
    /// (and therefore WebView2Loader.dll) is loaded, i.e. before
    /// runner.runWithOptions in main().
    fn extractPortableAssets(self: *@This()) void {
        if (builtin.os.tag != .windows) return;
        if (self.data_path_len < 8) return;
        const dir_len = self.data_path_len - 8; // strip trailing "data.csv"
        const dir = self.data_path_buf[0..dir_len];

        var wide_dir: [512]u16 = undefined;
        if (dir_len >= wide_dir.len) return;
        for (0..dir_len) |i| wide_dir[i] = dir[i];
        wide_dir[dir_len] = 0;
        _ = w32.SetDllDirectoryW(@ptrCast(&wide_dir));

        var path_buf: [512]u8 = undefined;
        _ = writeEmbeddedFile(dir, &path_buf, "WebView2Loader.dll", embedded_webview2_loader);
        if (writeEmbeddedFile(dir, &path_buf, "icon.ico", embedded_tray_icon_light)) |path| {
            @memcpy(tray_icon_light_path_buf[0..path.len], path);
            tray_icon_light_path_len = path.len;
        }
        if (writeEmbeddedFile(dir, &path_buf, "icon-white.ico", embedded_tray_icon_dark)) |path| {
            @memcpy(tray_icon_dark_path_buf[0..path.len], path);
            tray_icon_dark_path_len = path.len;
        }
    }

    fn loadSettings(self: *@This()) void {
        if (builtin.os.tag != .windows) return;
        var path_buf: [512]u8 = undefined;
        const path = self.settingsPath(&path_buf);
        if (path.len == 0) return;
        var wide_path: [512]u16 = undefined;
        for (0..path.len) |i| wide_path[i] = path[i];
        wide_path[path.len] = 0;

        const handle = w32.CreateFileW(@ptrCast(&wide_path), w32.GENERIC_READ, w32.FILE_SHARE_READ, null, w32.OPEN_EXISTING, w32.FILE_ATTRIBUTE_NORMAL, null);
        if (handle == w32.INVALID_HANDLE_VALUE) return;
        defer _ = w32.CloseHandle(handle);

        var file_buf: [1024]u8 = undefined;
        var bytes_read: u32 = 0;
        if (w32.ReadFile(handle, &file_buf, file_buf.len, &bytes_read, null) == 0) return;
        const data = file_buf[0..bytes_read];

        var start_pos: usize = 0;
        while (start_pos < data.len) {
            const nl = std.mem.indexOfScalarPos(u8, data, start_pos, '\n') orelse data.len;
            var line = data[start_pos..nl];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            start_pos = nl + 1;

            const eq = std.mem.indexOf(u8, line, "=") orelse continue;
            const key = line[0..eq];
            const value = line[eq + 1 ..];
            if (std.mem.eql(u8, key, "work_start_hour")) {
                work_start_hour = std.fmt.parseUnsigned(u8, value, 10) catch work_start_hour;
            } else if (std.mem.eql(u8, key, "work_end_hour")) {
                work_end_hour = std.fmt.parseUnsigned(u8, value, 10) catch work_end_hour;
            } else if (std.mem.eql(u8, key, "theme")) {
                if (std.mem.eql(u8, value, "light")) {
                    app_theme = .light;
                } else if (std.mem.eql(u8, value, "dark")) {
                    app_theme = .dark;
                } else {
                    app_theme = .auto;
                }
            } else if (std.mem.eql(u8, key, "fill_gaps")) {
                fill_gaps = std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, key, "show_weekends")) {
                show_weekends = std.mem.eql(u8, value, "1");
            } else if (std.mem.eql(u8, key, "hotkey_mods")) {
                const v = std.fmt.parseUnsigned(u8, value, 10) catch hotkey_mods;
                if (isValidHotkeyMods(v)) hotkey_mods = v;
            } else if (std.mem.eql(u8, key, "check_updates")) {
                check_updates = !std.mem.eql(u8, value, "0");
            } else if (std.mem.eql(u8, key, "hotkey_key")) {
                const v = std.fmt.parseUnsigned(u8, value, 10) catch hotkey_key;
                if (isValidHotkeyKey(v)) hotkey_key = v;
            }
        }
    }

    fn saveSettings(self: *@This()) void {
        if (builtin.os.tag != .windows) return;
        var path_buf: [512]u8 = undefined;
        const path = self.settingsPath(&path_buf);
        if (path.len == 0) return;
        var wide_path: [512]u16 = undefined;
        for (0..path.len) |i| wide_path[i] = path[i];
        wide_path[path.len] = 0;

        const handle = w32.CreateFileW(@ptrCast(&wide_path), w32.GENERIC_WRITE, 0, null, w32.CREATE_ALWAYS, w32.FILE_ATTRIBUTE_NORMAL, null);
        if (handle == w32.INVALID_HANDLE_VALUE) return;
        defer _ = w32.CloseHandle(handle);

        const theme_str = switch (app_theme) {
            .auto => "auto",
            .light => "light",
            .dark => "dark",
        };
        var write_buf: [256]u8 = undefined;
        const content = std.fmt.bufPrint(&write_buf, "work_start_hour={d}\nwork_end_hour={d}\ntheme={s}\nfill_gaps={d}\nshow_weekends={d}\nhotkey_mods={d}\nhotkey_key={d}\ncheck_updates={d}\n", .{
            work_start_hour,
            work_end_hour,
            theme_str,
            @as(u8, if (fill_gaps) 1 else 0),
            @as(u8, if (show_weekends) 1 else 0),
            hotkey_mods,
            hotkey_key,
            @as(u8, if (check_updates) 1 else 0),
        }) catch return;
        var written: u32 = 0;
        _ = w32.WriteFile(handle, content.ptr, @intCast(content.len), &written, null);
    }

    fn saveToFile(self: *@This()) void {
        if (self.data_path_len == 0) return;
        _ = self.writeEntriesToPath(self.dataPath());
    }

    /// Writes all in-memory entries, in the same tab-separated format as
    /// the primary data file, to an arbitrary destination path - used for
    /// both the primary save and user-triggered backup export.
    fn writeEntriesToPath(self: *@This(), path: []const u8) bool {
        if (builtin.os.tag != .windows) return false;
        if (path.len == 0 or path.len >= 512) return false;
        var wide_path: [512]u16 = undefined;
        for (0..path.len) |i| {
            wide_path[i] = path[i];
        }
        wide_path[path.len] = 0;

        const handle = w32.CreateFileW(
            @ptrCast(&wide_path),
            w32.GENERIC_WRITE,
            0,
            null,
            w32.CREATE_ALWAYS,
            w32.FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (handle == w32.INVALID_HANDLE_VALUE) return false;
        defer _ = w32.CloseHandle(handle);

        var write_buf: [1024]u8 = undefined;
        for (self.entries[0..self.entry_count]) |entry| {
            const line = std.fmt.bufPrint(&write_buf, "{s}\t{d}\t{s}\n", .{ entry.date, entry.timestamp, entry.text_buf[0..entry.text_len] }) catch continue;
            var written: u32 = 0;
            _ = w32.WriteFile(handle, line.ptr, @intCast(line.len), &written, null);
        }
        return true;
    }

    fn loadFromFile(self: *@This()) void {
        if (self.data_path_len == 0) return;
        var wide_path: [512]u16 = undefined;
        const path = self.dataPath();
        for (0..path.len) |i| {
            wide_path[i] = path[i];
        }
        wide_path[path.len] = 0;

        if (builtin.os.tag == .windows) {
            const handle = w32.CreateFileW(
                @ptrCast(&wide_path),
                w32.GENERIC_READ,
                w32.FILE_SHARE_READ,
                null,
                w32.OPEN_EXISTING,
                w32.FILE_ATTRIBUTE_NORMAL,
                null,
            );
            if (handle == w32.INVALID_HANDLE_VALUE) return;
            defer _ = w32.CloseHandle(handle);

            var file_buf: [32768]u8 = undefined;
            var bytes_read: u32 = 0;
            if (w32.ReadFile(handle, &file_buf, file_buf.len, &bytes_read, null) == 0) return;

            self.entry_count = 0;
            var start_pos: usize = 0;
            const data = file_buf[0..bytes_read];
            while (start_pos < data.len) {
                const nl = std.mem.indexOfScalarPos(u8, data, start_pos, '\n') orelse data.len;
                const line_raw = data[start_pos..nl];
                var line_end = line_raw.len;
                while (line_end > 0 and line_raw[line_end - 1] == '\r') line_end -= 1;
                const line = line_raw[0..line_end];
                start_pos = nl + 1;

                if (line.len < 12) continue;
                const tab_idx = std.mem.indexOf(u8, line, "\t") orelse continue;
                if (tab_idx != 10) continue;

                const date_str = line[0..10];
                const rest = line[11..];
                if (rest.len == 0 or self.entry_count >= max_entries) continue;

                var timestamp: i64 = 0;
                var text: []const u8 = rest;
                if (std.mem.indexOf(u8, rest, "\t")) |tab2| {
                    if (std.fmt.parseInt(i64, rest[0..tab2], 10)) |ts| {
                        timestamp = ts;
                        text = rest[tab2 + 1 ..];
                    } else |_| {
                        // Not a numeric timestamp field - legacy line whose
                        // text happens to contain a literal tab; keep it
                        // whole and fall back to a midnight timestamp below.
                    }
                }
                if (timestamp == 0) {
                    const pd = parseDateStr(date_str);
                    timestamp = daysFromCivil(pd.year, pd.month, pd.day) * 86400;
                }
                if (text.len == 0) continue;

                var entry = &self.entries[self.entry_count];
                @memcpy(&entry.date, date_str);
                entry.timestamp = timestamp;
                const copy_len = @min(text.len, max_text_len);
                @memcpy(entry.text_buf[0..copy_len], text[0..copy_len]);
                entry.text_len = copy_len;
                self.entry_count += 1;
            }
        }
    }
};

/// Writes `bytes` to `<dir><name>` (always overwritten, so an updated exe
/// always re-extracts a matching copy), returning the path written into
/// `path_buf` on success or null if the path doesn't fit or the write
/// fails. `dir` is expected to already end in a path separator.
fn writeEmbeddedFile(dir: []const u8, path_buf: *[512]u8, name: []const u8, bytes: []const u8) ?[]const u8 {
    if (dir.len + name.len >= path_buf.len) return null;
    @memcpy(path_buf[0..dir.len], dir);
    @memcpy(path_buf[dir.len .. dir.len + name.len], name);
    const path = path_buf[0 .. dir.len + name.len];

    var wide_path: [512]u16 = undefined;
    for (0..path.len) |i| wide_path[i] = path[i];
    wide_path[path.len] = 0;

    const handle = w32.CreateFileW(@ptrCast(&wide_path), w32.GENERIC_WRITE, 0, null, w32.CREATE_ALWAYS, w32.FILE_ATTRIBUTE_NORMAL, null);
    if (handle == w32.INVALID_HANDLE_VALUE) return null;
    defer _ = w32.CloseHandle(handle);
    var written: u32 = 0;
    if (w32.WriteFile(handle, bytes.ptr, @intCast(bytes.len), &written, null) == 0) return null;
    return path;
}

var main_hwnd: ?w32.HWND = null;
var original_wndproc: w32.WNDPROC = null;

/// Subclass proc installed over the SDK's own window procedure so a
/// close (X button / Alt+F4) hides the window into the tray instead of
/// destroying it. Every other message is forwarded unchanged to the
/// original proc, so window sizing, tray/menu dispatch, etc. keep
/// working exactly as the SDK implements them.
fn trayWndProc(hwnd: w32.HWND, msg: w32.UINT, wparam: usize, lparam: isize) callconv(std.builtin.CallingConvention.winapi) isize {
    if (msg == w32.WM_CLOSE) {
        _ = w32.ShowWindow(hwnd, w32.SW_HIDE);
        return 0;
    }
    const prev = original_wndproc orelse return 0;
    return w32.CallWindowProcW(prev, hwnd, msg, wparam, lparam);
}

/// The SDK has no manifest option to hide a window from the taskbar or
/// to keep it alive in the tray past a close - so this locates the
/// already-created main window by its known SDK window-class/title and
/// applies both behaviors with raw Win32 calls. If the window can't be
/// found (e.g. a future SDK version renames the class), this silently
/// no-ops and the app behaves as it did before: a normal taskbar window.
const main_window_class = std.unicode.utf8ToUtf16LeStringLiteral("NativeSdkWindowsHost");
const main_window_title = std.unicode.utf8ToUtf16LeStringLiteral("Work Log");

/// Finds a top-level Work Log window, either the one owned by this
/// process (`own = true`) or one owned by another process (`own = false`).
/// Matching on the owning process matters when an older build without the
/// single-instance guard is still running: its window has the same class
/// and title, and grabbing it would hide/re-show the *other* app's window.
fn findWorkLogWindow(own: bool) ?w32.HWND {
    const self_pid = w32.GetCurrentProcessId();
    var after: ?w32.HWND = null;
    while (w32.FindWindowExW(null, after, main_window_class, main_window_title)) |hwnd| {
        var pid: w32.DWORD = 0;
        _ = w32.GetWindowThreadProcessId(hwnd, &pid);
        if ((pid == self_pid) == own) return hwnd;
        after = hwnd;
    }
    return null;
}

fn setupTrayOnlyWindow(start_hidden: bool) void {
    if (builtin.os.tag != .windows) return;
    const hwnd = findWorkLogWindow(true) orelse {
        debugLog("setupTrayOnlyWindow: main window not found, skipping taskbar hide");
        return;
    };
    main_hwnd = hwnd;

    // Toggling WS_EX_TOOLWINDOW only takes effect in the taskbar once the
    // window is hidden and re-shown, hence the hide/show cycle below.
    const ex_style = w32.GetWindowLongPtrW(hwnd, w32.GWL_EXSTYLE);
    const new_style = (ex_style | w32.WS_EX_TOOLWINDOW) & ~@as(isize, w32.WS_EX_APPWINDOW);
    _ = w32.ShowWindow(hwnd, w32.SW_HIDE);
    _ = w32.SetWindowLongPtrW(hwnd, w32.GWL_EXSTYLE, new_style);
    // When launched by Windows at sign-in, stay in the tray: the user
    // didn't ask to see the window, only for the hotkey to be live.
    if (!start_hidden) _ = w32.ShowWindow(hwnd, w32.SW_SHOW);

    const prev = w32.SetWindowLongPtrW(hwnd, w32.GWLP_WNDPROC, @bitCast(@intFromPtr(&trayWndProc)));
    original_wndproc = @as(w32.WNDPROC, @ptrFromInt(@as(usize, @bitCast(prev))));
    debugLog("setupTrayOnlyWindow: hidden from taskbar, close now minimizes to tray");
}

// ---- Run at Windows startup -------------------------------------------
//
// Uses the per-user HKCU\...\Run key (no admin rights needed). The
// registry itself is the source of truth rather than settings.txt, so
// the checkbox always reflects what Windows will actually do - including
// if the user removed the entry via Task Manager > Startup apps.

const startup_flag = "--startup";
const run_key_path = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Run");
const run_value_name = std.unicode.utf8ToUtf16LeStringLiteral("WorkLog");

/// Builds `"<exe_path>" --startup` as UTF-16, NUL-terminated. Returns the
/// slice without the terminator, or null if it doesn't fit.
fn buildStartupCommand(out: []u16, exe_path: []const u16) ?[]u16 {
    const flag = std.unicode.utf8ToUtf16LeStringLiteral(" " ++ startup_flag);
    const total = 1 + exe_path.len + 1 + flag.len;
    if (total + 1 > out.len) return null;
    out[0] = '"';
    @memcpy(out[1 .. 1 + exe_path.len], exe_path);
    out[1 + exe_path.len] = '"';
    @memcpy(out[2 + exe_path.len .. total], flag);
    out[total] = 0;
    return out[0..total];
}

/// True if the process command line carries the startup flag as its own
/// argument (not merely as part of the exe path).
fn commandLineHasStartupFlag(cmdline: []const u16) bool {
    const flag = std.unicode.utf8ToUtf16LeStringLiteral(startup_flag);
    var i: usize = 0;
    while (std.mem.indexOfPos(u16, cmdline, i, flag)) |at| {
        const end = at + flag.len;
        const before_ok = at > 0 and (cmdline[at - 1] == ' ' or cmdline[at - 1] == '\t');
        const after_ok = end == cmdline.len or cmdline[end] == ' ' or cmdline[end] == '\t';
        if (before_ok and after_ok) return true;
        i = end;
    }
    return false;
}

fn launchedFromStartup() bool {
    if (builtin.os.tag != .windows) return false;
    return commandLineHasStartupFlag(std.mem.span(w32.GetCommandLineW()));
}

fn isRunAtStartupEnabled() bool {
    if (builtin.os.tag != .windows) return false;
    var key: w32.HKEY = undefined;
    if (w32.RegOpenKeyExW(w32.HKEY_CURRENT_USER, run_key_path, 0, w32.KEY_QUERY_VALUE, &key) != w32.ERROR_SUCCESS) return false;
    defer _ = w32.RegCloseKey(key);
    return w32.RegQueryValueExW(key, run_value_name, null, null, null, null) == w32.ERROR_SUCCESS;
}

/// Adds or removes the Run entry. Enabling writes the current exe path,
/// so after moving the portable exe, toggling the option off and on again
/// repoints a stale entry.
fn setRunAtStartup(enable: bool) bool {
    if (builtin.os.tag != .windows) return false;
    var key: w32.HKEY = undefined;
    if (w32.RegOpenKeyExW(w32.HKEY_CURRENT_USER, run_key_path, 0, w32.KEY_SET_VALUE, &key) != w32.ERROR_SUCCESS) {
        debugLog("setRunAtStartup: could not open Run key");
        return false;
    }
    defer _ = w32.RegCloseKey(key);

    if (!enable) {
        const rc = w32.RegDeleteValueW(key, run_value_name);
        return rc == w32.ERROR_SUCCESS or rc == w32.ERROR_FILE_NOT_FOUND;
    }

    var exe_buf: [1024]u16 = undefined;
    const exe_len = w32.GetModuleFileNameW(null, &exe_buf, exe_buf.len);
    if (exe_len == 0 or exe_len >= exe_buf.len) return false;
    var cmd_buf: [1100]u16 = undefined;
    const cmd = buildStartupCommand(&cmd_buf, exe_buf[0..exe_len]) orelse return false;
    const byte_len: w32.DWORD = @intCast((cmd.len + 1) * 2); // include NUL
    const ok = w32.RegSetValueExW(key, run_value_name, 0, w32.REG_SZ, @ptrCast(cmd.ptr), byte_len) == w32.ERROR_SUCCESS;
    if (!ok) debugLog("setRunAtStartup: RegSetValueExW failed");
    return ok;
}

/// Extracts the exe path from a Run-key command of the form
/// `"<path>" args...` (or an unquoted `<path> args...`).
fn parseStartupCommandPath(cmd: []const u16) ?[]const u16 {
    if (cmd.len == 0) return null;
    if (cmd[0] == '"') {
        const close = std.mem.indexOfScalarPos(u16, cmd, 1, '"') orelse return null;
        if (close == 1) return null;
        return cmd[1..close];
    }
    const end = std.mem.indexOfScalar(u16, cmd, ' ') orelse cmd.len;
    return cmd[0..end];
}

/// If the user enabled "Start with Windows" and then moved or deleted the
/// portable exe, the Run entry points at nothing. When that happens,
/// repoint it at the exe that's running now. An entry whose target still
/// exists is never touched, so launching a second copy elsewhere (e.g. a
/// dev build) can't hijack it.
fn repairStaleStartupEntry() void {
    if (builtin.os.tag != .windows) return;
    var key: w32.HKEY = undefined;
    if (w32.RegOpenKeyExW(w32.HKEY_CURRENT_USER, run_key_path, 0, w32.KEY_QUERY_VALUE, &key) != w32.ERROR_SUCCESS) return;
    var data: [1100]u16 = undefined;
    var data_bytes: w32.DWORD = @sizeOf(@TypeOf(data)) - 2;
    var value_type: w32.DWORD = 0;
    const rc = w32.RegQueryValueExW(key, run_value_name, null, &value_type, @ptrCast(&data), &data_bytes);
    _ = w32.RegCloseKey(key);
    if (rc != w32.ERROR_SUCCESS or value_type != w32.REG_SZ) return;

    var units: usize = data_bytes / 2;
    data[units] = 0;
    while (units > 0 and data[units - 1] == 0) units -= 1;
    const path = parseStartupCommandPath(data[0..units]) orelse return;
    if (path.len >= 1024) return;
    var path_z: [1024]u16 = undefined;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    if (w32.GetFileAttributesW(@ptrCast(&path_z)) != w32.INVALID_FILE_ATTRIBUTES) return;

    debugLog("repairStaleStartupEntry: startup target missing, repointing to current exe");
    _ = setRunAtStartup(true);
}

fn checkGlobalHotkey() bool {
    if (builtin.os.tag != .windows) return false;
    const ctrl = w32.GetAsyncKeyState(0x11) < 0;
    const alt = w32.GetAsyncKeyState(0x12) < 0;
    const shift = w32.GetAsyncKeyState(0x10) < 0;
    const win = w32.GetAsyncKeyState(0x5B) < 0 or w32.GetAsyncKeyState(0x5C) < 0;
    const key_down = w32.GetAsyncKeyState(@intCast(hotkey_key)) < 0;

    const pressed = hotkeyMatches(hotkey_mods, ctrl, alt, shift, win, key_down);
    if (pressed and !hotkey_was_down) {
        hotkey_was_down = true;
        debugLog("HOTKEY DETECTED: configured combo pressed!");
        return true;
    }
    if (!pressed) hotkey_was_down = false;
    return false;
}

fn simulateCtrlC() void {
    if (builtin.os.tag != .windows) return;
    debugLog("simulateCtrlC: releasing configured combo, then sending Ctrl+C");
    // Release every modifier/key that's part of the configured combo so it
    // doesn't interfere with the synthetic Ctrl+C below. Ctrl itself is left
    // alone here regardless of whether it's part of the combo - the
    // subsequent Ctrl+C block presses and releases it either way.
    if (hotkey_mods & hotkey_mod_win != 0) {
        w32.keybd_event(0x5B, 0, w32.KEYEVENTF_KEYUP, 0);
        w32.keybd_event(0x5C, 0, w32.KEYEVENTF_KEYUP, 0);
    }
    if (hotkey_mods & hotkey_mod_shift != 0) w32.keybd_event(0x10, 0, w32.KEYEVENTF_KEYUP, 0);
    if (hotkey_mods & hotkey_mod_alt != 0) w32.keybd_event(0x12, 0, w32.KEYEVENTF_KEYUP, 0);
    w32.keybd_event(hotkey_key, 0, w32.KEYEVENTF_KEYUP, 0);
    w32.Sleep(30);
    w32.keybd_event(0x11, 0, 0, 0); // Ctrl down
    w32.keybd_event(0x43, 0, 0, 0); // C down
    w32.keybd_event(0x43, 0, w32.KEYEVENTF_KEYUP, 0); // C up
    w32.keybd_event(0x11, 0, w32.KEYEVENTF_KEYUP, 0); // Ctrl up
}

var status_buf: [128]u8 = undefined;
var status_len: usize = 0;

fn setStatus(text: []const u8) void {
    const len = @min(text.len, status_buf.len);
    @memcpy(status_buf[0..len], text[0..len]);
    status_len = len;
}

fn currentStatus() []const u8 {
    return status_buf[0..status_len];
}

// ---- Update check (UI-thread side) --------------------------------------
//
// update_check.zig does the network work on a background thread; this is
// what the page sees. `update_ui_state` is serialized by name into the
// bridge JSON, so its tag names are part of the JS contract.

const UpdateUiState = enum { idle, checking, current, available, failed };
var update_ui_state: UpdateUiState = .idle;
var update_latest_buf: [32]u8 = undefined;
var update_latest_len: usize = 0;
/// Version we've already shown a toast for, so the daily check doesn't
/// nag about the same release every day.
var update_notified_buf: [32]u8 = undefined;
var update_notified_len: usize = 0;

fn startUpdateCheck(manual: bool) void {
    _ = update_check.start(app_version, manual);
    if (manual or update_ui_state != .available) update_ui_state = .checking;
    if (manual) setStatus("Checking for updates...");
}

fn handleUpdateResult(runtime: *native_sdk.Runtime, result: update_check.Result) void {
    switch (result.outcome) {
        .available => {
            const n = @min(result.latest.len, update_latest_buf.len);
            @memcpy(update_latest_buf[0..n], result.latest[0..n]);
            update_latest_len = n;
            update_ui_state = .available;
            const latest = update_latest_buf[0..n];

            var msg_buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "Work Log {s} is available (you have {s}).", .{ latest, app_version }) catch "A new version of Work Log is available.";
            setStatus(msg);

            const already_notified = std.mem.eql(u8, update_notified_buf[0..update_notified_len], latest);
            if (!already_notified or result.manual) {
                showToast(runtime, "Update available", msg);
                @memcpy(update_notified_buf[0..n], latest);
                update_notified_len = n;
            }
        },
        .up_to_date => {
            update_ui_state = .current;
            if (result.manual) {
                var msg_buf: [64]u8 = undefined;
                setStatus(std.fmt.bufPrint(&msg_buf, "You're on the latest version ({s}).", .{app_version}) catch "You're on the latest version.");
            }
        },
        .failed => {
            // Keep showing a previously found update rather than an error.
            if (update_ui_state != .available) update_ui_state = .failed;
            if (result.manual) {
                setStatus("Couldn't check for updates. Check your network connection and try again.");
            } else {
                debugLog("update check: automatic check failed");
            }
        },
        .idle, .checking => {},
    }
}

fn showToast(runtime: *native_sdk.Runtime, title: []const u8, body: []const u8) void {
    runtime.showNotification(.{ .title = title, .body = body }) catch |err| {
        debugLogWithText("showToast: failed: ", @errorName(err));
    };
}

pub fn todayDateStr() [10]u8 {
    if (builtin.os.tag == .windows) {
        var st: w32.SYSTEMTIME = undefined;
        w32.GetLocalTime(&st);
        var buf: [10]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
            @as(u32, st.wYear),
            @as(u32, st.wMonth),
            @as(u32, st.wDay),
        }) catch {};
        return buf;
    }
    return "0000-00-00".*;
}

/// Seconds since 1970-01-01 in local time (not true UTC epoch, but internally
/// consistent for diffing durations between entries logged on this machine).
fn nowTimestamp() i64 {
    if (builtin.os.tag == .windows) {
        var st: w32.SYSTEMTIME = undefined;
        w32.GetLocalTime(&st);
        const days = daysFromCivil(@intCast(st.wYear), st.wMonth, st.wDay);
        return days * 86400 + @as(i64, st.wHour) * 3600 + @as(i64, st.wMinute) * 60 + @as(i64, st.wSecond);
    }
    return 0;
}

const month_names = [12][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

fn daysInMonth(year: u16, month: u16) u16 {
    const dim = [12]u16{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (month < 1 or month > 12) return 30;
    var d = dim[month - 1];
    if (month == 2 and isLeapYear(year)) d = 29;
    return d;
}

fn dayOfWeek(year: u16, month: u16, day: u16) u16 {
    var y: i32 = @intCast(year);
    var m: i32 = @intCast(month);
    if (m < 3) {
        m += 12;
        y -= 1;
    }
    const d: i32 = @intCast(day);
    const w = @mod(d + @divFloor(13 * (m + 1), 5) + y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400), 7);
    const dow: i32 = @mod(w + 5, 7);
    return @intCast(dow);
}

fn isLeapYear(year: u16) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

fn formatDate(year: u16, month: u16, day: u16) [10]u8 {
    var buf: [10]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        @as(u32, year),
        @as(u32, month),
        @as(u32, day),
    }) catch {};
    return buf;
}

const DateParts = struct { year: u16, month: u16, day: u16 };

fn parseDateStr(date: []const u8) DateParts {
    const y = std.fmt.parseInt(u16, date[0..4], 10) catch 2026;
    const m = std.fmt.parseInt(u16, date[5..7], 10) catch 1;
    const d = std.fmt.parseInt(u16, date[8..10], 10) catch 1;
    return .{ .year = y, .month = m, .day = d };
}

/// Days-from-civil / civil-from-days: Howard Hinnant's proleptic Gregorian
/// day-count algorithm. Lets us shift a date by +/-N days across month and
/// year boundaries without hand-rolled carry logic.
fn daysFromCivil(year: i32, month: u16, day: u16) i64 {
    const y: i64 = if (month <= 2) @as(i64, year) - 1 else @as(i64, year);
    const era: i64 = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const m: i64 = @intCast(month);
    const d: i64 = @intCast(day);
    const mp: i64 = if (m > 2) m - 3 else m + 9;
    const doy: i64 = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe: i64 = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn civilFromDays(z_in: i64) struct { year: i32, month: u16, day: u16 } {
    const z = z_in + 719468;
    const era: i64 = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe: i64 = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y: i64 = yoe + era * 400;
    const doy: i64 = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp: i64 = @divFloor(5 * doy + 2, 153);
    const d: i64 = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m: i64 = if (mp < 10) mp + 3 else mp - 9;
    const year: i32 = @intCast(if (m <= 2) y + 1 else y);
    return .{ .year = year, .month = @intCast(m), .day = @intCast(d) };
}

fn addDays(year: u16, month: u16, day: u16, delta: i64) struct { year: u16, month: u16, day: u16 } {
    const z = daysFromCivil(@intCast(year), month, day) + delta;
    const c = civilFromDays(z);
    return .{ .year = @intCast(c.year), .month = c.month, .day = c.day };
}

const ViewMode = enum { month, week, day, analytics };

var view_mode: ViewMode = .month;
var view_year: u16 = 2026;
var view_month: u16 = 1;
var view_day: u16 = 1;

fn resetViewToToday() void {
    const today = todayDateStr();
    const pd = parseDateStr(&today);
    view_year = pd.year;
    view_month = pd.month;
    view_day = pd.day;
}

fn navigateView(delta: i64) void {
    switch (view_mode) {
        .month => {
            var m: i32 = @as(i32, view_month) + @as(i32, @intCast(delta));
            var y: i32 = view_year;
            while (m < 1) {
                m += 12;
                y -= 1;
            }
            while (m > 12) {
                m -= 12;
                y += 1;
            }
            view_year = @intCast(y);
            view_month = @intCast(m);
            const dim = daysInMonth(view_year, view_month);
            if (view_day > dim) view_day = dim;
        },
        .week => {
            const c = addDays(view_year, view_month, view_day, delta * 7);
            view_year = c.year;
            view_month = c.month;
            view_day = c.day;
        },
        .day => {
            const c = addDays(view_year, view_month, view_day, delta);
            view_year = c.year;
            view_month = c.month;
            view_day = c.day;
        },
        .analytics => {},
    }
}

fn readSystemClipboard(out_buf: *[max_text_len]u8) ?[]const u8 {
    if (builtin.os.tag == .windows) return readClipboardWindows(out_buf);
    return null;
}

fn writeSystemClipboard(text: []const u8) void {
    if (builtin.os.tag == .windows) writeClipboardWindows(text);
}

const w32 = struct {
    const BOOL = c_int;
    const HANDLE = std.os.windows.HANDLE;
    const HWND = std.os.windows.HWND;
    const UINT = std.os.windows.UINT;
    const DWORD = std.os.windows.DWORD;
    const LPVOID = *anyopaque;
    const SIZE_T = usize;
    const INVALID_HANDLE_VALUE = std.os.windows.INVALID_HANDLE_VALUE;
    const CF_UNICODETEXT: UINT = 13;
    const GMEM_MOVEABLE: UINT = 0x0002;
    const GENERIC_READ: DWORD = 0x80000000;
    const GENERIC_WRITE: DWORD = 0x40000000;
    const CREATE_ALWAYS: DWORD = 2;
    const OPEN_EXISTING: DWORD = 3;
    const OPEN_ALWAYS: DWORD = 4;
    const FILE_ATTRIBUTE_NORMAL: DWORD = 0x80;
    const FILE_SHARE_READ: DWORD = 1;
    const FILE_SHARE_WRITE: DWORD = 2;
    const KEYEVENTF_KEYUP: DWORD = 0x0002;
    const FILE_END: DWORD = 2;
    const WM_CLOSE: UINT = 0x0010;
    const GWL_EXSTYLE: c_int = -20;
    const GWLP_WNDPROC: c_int = -4;
    const WS_EX_TOOLWINDOW: isize = 0x00000080;
    const WS_EX_APPWINDOW: isize = 0x00040000;
    const SW_HIDE: c_int = 0;
    const SW_SHOW: c_int = 5;

    const WNDPROC = ?*const fn (hwnd: HWND, msg: UINT, wparam: usize, lparam: isize) callconv(std.builtin.CallingConvention.winapi) isize;

    const SECURITY_ATTRIBUTES = extern struct {
        nLength: DWORD = @sizeOf(SECURITY_ATTRIBUTES),
        lpSecurityDescriptor: ?*anyopaque = null,
        bInheritHandle: BOOL = 0,
    };

    extern "user32" fn OpenClipboard(hWndNewOwner: ?HWND) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "user32" fn CloseClipboard() callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "user32" fn GetClipboardData(uFormat: UINT) callconv(std.builtin.CallingConvention.winapi) ?HANDLE;
    extern "user32" fn SetClipboardData(uFormat: UINT, hMem: ?HANDLE) callconv(std.builtin.CallingConvention.winapi) ?HANDLE;
    extern "user32" fn EmptyClipboard() callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "user32" fn GetAsyncKeyState(vKey: c_int) callconv(std.builtin.CallingConvention.winapi) c_short;
    extern "user32" fn keybd_event(bVk: u8, bScan: u8, dwFlags: DWORD, dwExtraInfo: usize) callconv(std.builtin.CallingConvention.winapi) void;
    extern "user32" fn FindWindowExW(hWndParent: ?HWND, hWndChildAfter: ?HWND, lpszClass: ?[*:0]const u16, lpszWindow: ?[*:0]const u16) callconv(std.builtin.CallingConvention.winapi) ?HWND;
    extern "user32" fn GetWindowThreadProcessId(hWnd: HWND, lpdwProcessId: ?*DWORD) callconv(std.builtin.CallingConvention.winapi) DWORD;
    extern "kernel32" fn GetCurrentProcessId() callconv(std.builtin.CallingConvention.winapi) DWORD;
    extern "shell32" fn ShellExecuteW(hwnd: ?HWND, lpOperation: ?[*:0]const u16, lpFile: [*:0]const u16, lpParameters: ?[*:0]const u16, lpDirectory: ?[*:0]const u16, nShowCmd: c_int) callconv(std.builtin.CallingConvention.winapi) ?*anyopaque;
    const SW_SHOWNORMAL: c_int = 1;
    extern "user32" fn ShowWindow(hWnd: HWND, nCmdShow: c_int) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "user32" fn SetForegroundWindow(hWnd: HWND) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "user32" fn DestroyWindow(hWnd: HWND) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "user32" fn GetWindowLongPtrW(hWnd: HWND, nIndex: c_int) callconv(std.builtin.CallingConvention.winapi) isize;
    extern "user32" fn SetWindowLongPtrW(hWnd: HWND, nIndex: c_int, dwNewLong: isize) callconv(std.builtin.CallingConvention.winapi) isize;
    extern "user32" fn CallWindowProcW(lpPrevWndFunc: WNDPROC, hWnd: HWND, Msg: UINT, wParam: usize, lParam: isize) callconv(std.builtin.CallingConvention.winapi) isize;
    extern "kernel32" fn GlobalAlloc(uFlags: UINT, dwBytes: SIZE_T) callconv(std.builtin.CallingConvention.winapi) ?HANDLE;
    extern "kernel32" fn GlobalLock(hMem: HANDLE) callconv(std.builtin.CallingConvention.winapi) ?[*]align(1) u16;
    extern "kernel32" fn GlobalUnlock(hMem: HANDLE) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "kernel32" fn GlobalFree(hMem: HANDLE) callconv(std.builtin.CallingConvention.winapi) ?HANDLE;
    extern "kernel32" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: DWORD) callconv(std.builtin.CallingConvention.winapi) DWORD;
    extern "kernel32" fn CreateDirectoryW(lpPathName: [*:0]const u16, lpSecurityAttributes: ?*SECURITY_ATTRIBUTES) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "kernel32" fn SetDllDirectoryW(lpPathName: ?[*:0]const u16) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "kernel32" fn CreateFileW(lpFileName: [*:0]const u16, dwDesiredAccess: DWORD, dwShareMode: DWORD, lpSecurityAttributes: ?*SECURITY_ATTRIBUTES, dwCreationDisposition: DWORD, dwFlagsAndAttributes: DWORD, hTemplateFile: ?HANDLE) callconv(std.builtin.CallingConvention.winapi) HANDLE;
    extern "kernel32" fn WriteFile(hFile: HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: DWORD, lpNumberOfBytesWritten: ?*DWORD, lpOverlapped: ?*anyopaque) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: ?*DWORD, lpOverlapped: ?*anyopaque) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(std.builtin.CallingConvention.winapi) BOOL;
    extern "kernel32" fn GetLocalTime(lpSystemTime: *SYSTEMTIME) callconv(std.builtin.CallingConvention.winapi) void;
    extern "kernel32" fn SetFilePointer(hFile: HANDLE, lDistanceToMove: c_long, lpDistanceToMoveHigh: ?*c_long, dwMoveMethod: DWORD) callconv(std.builtin.CallingConvention.winapi) DWORD;
    extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(std.builtin.CallingConvention.winapi) void;
    extern "kernel32" fn GetModuleFileNameW(hModule: ?HANDLE, lpFilename: [*]u16, nSize: DWORD) callconv(std.builtin.CallingConvention.winapi) DWORD;
    extern "kernel32" fn GetCommandLineW() callconv(std.builtin.CallingConvention.winapi) [*:0]const u16;
    extern "kernel32" fn CreateMutexW(lpMutexAttributes: ?*SECURITY_ATTRIBUTES, bInitialOwner: BOOL, lpName: [*:0]const u16) callconv(std.builtin.CallingConvention.winapi) ?HANDLE;
    extern "kernel32" fn GetLastError() callconv(std.builtin.CallingConvention.winapi) DWORD;
    extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(std.builtin.CallingConvention.winapi) DWORD;
    extern "user32" fn GetClipboardSequenceNumber() callconv(std.builtin.CallingConvention.winapi) DWORD;
    extern "user32" fn IsIconic(hWnd: HWND) callconv(std.builtin.CallingConvention.winapi) BOOL;
    const ERROR_ALREADY_EXISTS: DWORD = 183;
    const INVALID_FILE_ATTRIBUTES: DWORD = 0xFFFFFFFF;
    const SW_RESTORE: c_int = 9;

    const HKEY = *opaque {};
    const LSTATUS = i32;
    const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
    const KEY_QUERY_VALUE: DWORD = 0x0001;
    const KEY_SET_VALUE: DWORD = 0x0002;
    const REG_SZ: DWORD = 1;
    const ERROR_SUCCESS: LSTATUS = 0;
    const ERROR_FILE_NOT_FOUND: LSTATUS = 2;
    extern "advapi32" fn RegOpenKeyExW(hKey: HKEY, lpSubKey: [*:0]const u16, ulOptions: DWORD, samDesired: DWORD, phkResult: *HKEY) callconv(std.builtin.CallingConvention.winapi) LSTATUS;
    extern "advapi32" fn RegCloseKey(hKey: HKEY) callconv(std.builtin.CallingConvention.winapi) LSTATUS;
    extern "advapi32" fn RegQueryValueExW(hKey: HKEY, lpValueName: [*:0]const u16, lpReserved: ?*DWORD, lpType: ?*DWORD, lpData: ?[*]u8, lpcbData: ?*DWORD) callconv(std.builtin.CallingConvention.winapi) LSTATUS;
    extern "advapi32" fn RegSetValueExW(hKey: HKEY, lpValueName: [*:0]const u16, Reserved: DWORD, dwType: DWORD, lpData: [*]const u8, cbData: DWORD) callconv(std.builtin.CallingConvention.winapi) LSTATUS;
    extern "advapi32" fn RegDeleteValueW(hKey: HKEY, lpValueName: [*:0]const u16) callconv(std.builtin.CallingConvention.winapi) LSTATUS;

    const SYSTEMTIME = extern struct {
        wYear: u16,
        wMonth: u16,
        wDayOfWeek: u16,
        wDay: u16,
        wHour: u16,
        wMinute: u16,
        wSecond: u16,
        wMilliseconds: u16,
    };
};

var log_path_buf: [512]u8 = undefined;
var log_path_len: usize = 0;

fn initLogPath() void {
    if (builtin.os.tag != .windows) return;
    var env_buf: [260]u16 = undefined;
    const len = w32.GetEnvironmentVariableW(&[_:0]u16{ 'A', 'P', 'P', 'D', 'A', 'T', 'A' }, &env_buf, 260);
    if (len > 0 and len < 260) {
        var utf8_pos: usize = 0;
        for (0..len) |i| {
            const cp: u21 = env_buf[i];
            if (cp < 0x80 and utf8_pos < log_path_buf.len) {
                log_path_buf[utf8_pos] = @intCast(cp);
                utf8_pos += 1;
            }
        }
        const suffix = "\\work-log\\debug.log";
        if (utf8_pos + suffix.len < log_path_buf.len) {
            @memcpy(log_path_buf[utf8_pos .. utf8_pos + suffix.len], suffix);
            log_path_len = utf8_pos + suffix.len;
        }
    }
}

fn debugLog(msg: []const u8) void {
    if (builtin.os.tag != .windows) return;

    var path_buf: [512]u8 = undefined;
    var path_len: usize = 0;

    if (log_path_len > 0) {
        @memcpy(path_buf[0..log_path_len], log_path_buf[0..log_path_len]);
        path_len = log_path_len;
    } else {
        var env_buf: [260]u16 = undefined;
        const elen = w32.GetEnvironmentVariableW(&[_:0]u16{ 'A', 'P', 'P', 'D', 'A', 'T', 'A' }, &env_buf, 260);
        if (elen > 0 and elen < 260) {
            for (0..elen) |i| {
                const cp: u21 = env_buf[i];
                if (cp < 0x80 and path_len < path_buf.len) {
                    path_buf[path_len] = @intCast(cp);
                    path_len += 1;
                }
            }
            const suffix = "\\work-log\\debug.log";
            @memcpy(path_buf[path_len .. path_len + suffix.len], suffix);
            path_len += suffix.len;
            @memcpy(log_path_buf[0..path_len], path_buf[0..path_len]);
            log_path_len = path_len;
        } else return;
    }

    var wide_path: [512]u16 = undefined;
    for (0..path_len) |i| {
        wide_path[i] = path_buf[i];
    }
    wide_path[path_len] = 0;

    const handle = w32.CreateFileW(
        @ptrCast(&wide_path),
        w32.GENERIC_WRITE,
        w32.FILE_SHARE_READ | w32.FILE_SHARE_WRITE,
        null,
        w32.OPEN_ALWAYS,
        w32.FILE_ATTRIBUTE_NORMAL,
        null,
    );
    if (handle == w32.INVALID_HANDLE_VALUE) return;
    defer _ = w32.CloseHandle(handle);

    _ = w32.SetFilePointer(handle, 0, null, w32.FILE_END);

    var ts_buf: [32]u8 = undefined;
    var st: w32.SYSTEMTIME = undefined;
    w32.GetLocalTime(&st);
    const ts = std.fmt.bufPrint(&ts_buf, "[{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}] ", .{
        @as(u32, st.wHour),
        @as(u32, st.wMinute),
        @as(u32, st.wSecond),
        @as(u32, st.wMilliseconds),
    }) catch "";
    var written: u32 = 0;
    _ = w32.WriteFile(handle, ts.ptr, @intCast(ts.len), &written, null);
    _ = w32.WriteFile(handle, msg.ptr, @intCast(msg.len), &written, null);
    const nl = "\r\n";
    _ = w32.WriteFile(handle, nl.ptr, @intCast(nl.len), &written, null);
}

fn debugLogWithText(prefix: []const u8, text: []const u8) void {
    var buf: [256]u8 = undefined;
    const display_len = @min(text.len, 200);
    const full = std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, text[0..display_len] }) catch return;
    debugLog(full);
}

fn readClipboardWindows(out_buf: *[max_text_len]u8) ?[]const u8 {
    if (w32.OpenClipboard(null) == 0) return null;
    defer _ = w32.CloseClipboard();

    const handle = w32.GetClipboardData(w32.CF_UNICODETEXT) orelse return null;
    const wide_ptr = w32.GlobalLock(handle) orelse return null;
    defer _ = w32.GlobalUnlock(handle);

    var len: usize = 0;
    while (wide_ptr[len] != 0 and len < max_text_len) : (len += 1) {}

    const utf8_pos = utf16ToUtf8(out_buf, wide_ptr[0..len]);

    var trim_end = utf8_pos;
    while (trim_end > 0) {
        const c = out_buf[trim_end - 1];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            trim_end -= 1;
        } else break;
    }
    const result = out_buf[0..trim_end];
    if (result.len == 0) return null;
    return result;
}

/// Encodes UTF-16 code units as UTF-8, combining surrogate pairs (emoji
/// and other characters above U+FFFF). Unpaired surrogates become U+FFFD.
/// Stops before a character that wouldn't fit whole, so the output is
/// always valid UTF-8. Returns the number of bytes written.
fn utf16ToUtf8(out: []u8, units: []align(1) const u16) usize {
    var i: usize = 0;
    var o: usize = 0;
    while (i < units.len) {
        var cp: u21 = units[i];
        i += 1;
        if (cp >= 0xD800 and cp <= 0xDBFF) {
            if (i < units.len and units[i] >= 0xDC00 and units[i] <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (units[i] - 0xDC00);
                i += 1;
            } else cp = 0xFFFD;
        } else if (cp >= 0xDC00 and cp <= 0xDFFF) {
            cp = 0xFFFD;
        }
        const n = std.unicode.utf8CodepointSequenceLength(cp) catch unreachable;
        if (o + n > out.len) break;
        _ = std.unicode.utf8Encode(cp, out[o .. o + n]) catch unreachable;
        o += n;
    }
    return o;
}

/// What was on the clipboard right before the hotkey's synthetic Ctrl+C,
/// so it can be put back after the selection has been captured.
const ClipboardSnapshot = struct {
    /// Previous text (UTF-16, no terminator), or null if the clipboard held
    /// no text (e.g. an image) - in that case nothing can be restored.
    text: ?[]u16 = null,
    sequence: u32 = 0,

    fn deinit(self: *ClipboardSnapshot) void {
        if (self.text) |t| std.heap.page_allocator.free(t);
        self.text = null;
    }
};

const max_snapshot_units = 4 * 1024 * 1024; // 8 MB of text is plenty

fn snapshotClipboard() ClipboardSnapshot {
    var snap: ClipboardSnapshot = .{};
    if (builtin.os.tag != .windows) return snap;
    snap.sequence = w32.GetClipboardSequenceNumber();
    if (w32.OpenClipboard(null) == 0) return snap;
    defer _ = w32.CloseClipboard();
    const handle = w32.GetClipboardData(w32.CF_UNICODETEXT) orelse return snap;
    const wide_ptr = w32.GlobalLock(handle) orelse return snap;
    defer _ = w32.GlobalUnlock(handle);
    var len: usize = 0;
    while (wide_ptr[len] != 0) : (len += 1) {
        if (len >= max_snapshot_units) return snap; // too big; don't restore
    }
    const copy = std.heap.page_allocator.alloc(u16, len) catch return snap;
    for (0..len) |i| copy[i] = wide_ptr[i];
    snap.text = copy;
    return snap;
}

/// Puts the snapshot's text back on the clipboard, but only if the
/// synthetic Ctrl+C actually replaced it (sequence number moved).
fn restoreClipboard(snap: *const ClipboardSnapshot) void {
    if (builtin.os.tag != .windows) return;
    const text = snap.text orelse return;
    if (w32.GetClipboardSequenceNumber() == snap.sequence) return;
    const hmem = w32.GlobalAlloc(w32.GMEM_MOVEABLE, (text.len + 1) * 2) orelse return;
    const ptr = w32.GlobalLock(hmem) orelse {
        _ = w32.GlobalFree(hmem);
        return;
    };
    for (text, 0..) |u, i| ptr[i] = u;
    ptr[text.len] = 0;
    _ = w32.GlobalUnlock(hmem);
    if (w32.OpenClipboard(null) == 0) {
        _ = w32.GlobalFree(hmem);
        return;
    }
    _ = w32.EmptyClipboard();
    if (w32.SetClipboardData(w32.CF_UNICODETEXT, hmem) == null) _ = w32.GlobalFree(hmem);
    _ = w32.CloseClipboard();
}

/// True for a single http(s) URL with no whitespace or control chars -
/// the same shape the SDK's openExternalUrl accepts.
fn isOpenableUrl(text: []const u8) bool {
    const has_scheme = std.mem.startsWith(u8, text, "https://") or std.mem.startsWith(u8, text, "http://");
    if (!has_scheme) return false;
    const host_start: usize = if (text[4] == 's') 8 else 7;
    if (text.len <= host_start) return false;
    for (text) |ch| {
        if (ch <= 0x20 or ch == 0x7f) return false;
    }
    return true;
}

/// Opens a logged http(s) URL in the user's default browser. The URL is
/// re-validated here (http/https only, no whitespace or control chars), so
/// ShellExecute can only ever be handed a web URL, never a file or command.
fn openUrlInBrowser(url: []const u8) bool {
    if (builtin.os.tag != .windows) return false;
    if (!isOpenableUrl(url)) return false;
    var wide: [max_text_len + 1]u16 = undefined;
    const n = utf8ToUtf16(wide[0..max_text_len], url, false);
    wide[n] = 0;
    const rc = w32.ShellExecuteW(null, std.unicode.utf8ToUtf16LeStringLiteral("open"), @ptrCast(&wide), null, null, w32.SW_SHOWNORMAL);
    // ShellExecuteW returns a value > 32 on success.
    return @intFromPtr(rc) > 32;
}

/// Resolves a "<YYYY-MM-DD>-idx-<n>" key (the n-th entry logged on that
/// date, as rendered in the views) to its index in `entries`.
fn findEntryByKey(entries: []const Entry, key: []const u8) ?usize {
    const sep = std.mem.indexOf(u8, key, "-idx-") orelse return null;
    const date_str = key[0..sep];
    if (date_str.len != 10) return null;
    const idx_str = key[sep + 5 ..];
    if (idx_str.len == 0) return null;
    const target_idx = std.fmt.parseUnsigned(usize, idx_str, 10) catch return null;

    var match_count: usize = 0;
    for (entries, 0..) |entry, i| {
        if (std.mem.eql(u8, &entry.date, date_str[0..10])) {
            if (match_count == target_idx) return i;
            match_count += 1;
        }
    }
    return null;
}

/// Decodes UTF-8 into UTF-16LE code units (surrogate pairs for code
/// points above U+FFFF). Invalid bytes become U+FFFD. With `crlf`, a bare
/// LF is written as CR LF (the Windows clipboard text convention; apps
/// that expect it otherwise paste multi-line text as a single line).
/// Returns the number of code units written; stops early if `out` is full.
fn utf8ToUtf16(out: []align(1) u16, text: []const u8, crlf: bool) usize {
    var i: usize = 0;
    var o: usize = 0;
    while (i < text.len) {
        if (crlf and text[i] == '\n' and (i == 0 or text[i - 1] != '\r')) {
            if (o + 2 > out.len) break;
            out[o] = '\r';
            out[o + 1] = '\n';
            o += 2;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        var cp: u21 = 0xFFFD;
        if (i + seq_len <= text.len) {
            cp = std.unicode.utf8Decode(text[i .. i + seq_len]) catch 0xFFFD;
        }
        if (seq_len == 1 and text[i] >= 0x80) cp = 0xFFFD;
        i += if (i + seq_len <= text.len) seq_len else 1;
        if (cp >= 0x10000) {
            if (o + 2 > out.len) break;
            const v = cp - 0x10000;
            out[o] = @intCast(0xD800 + (v >> 10));
            out[o + 1] = @intCast(0xDC00 + (v & 0x3FF));
            o += 2;
        } else {
            if (o + 1 > out.len) break;
            out[o] = @intCast(cp);
            o += 1;
        }
    }
    return o;
}

fn writeClipboardWindows(text: []const u8) void {
    // UTF-16 never needs more code units than the UTF-8 input has bytes,
    // except that each LF may grow into CR LF.
    const max_units = text.len + std.mem.count(u8, text, "\n");
    const byte_size = (max_units + 1) * 2;
    const hmem = w32.GlobalAlloc(w32.GMEM_MOVEABLE, byte_size) orelse return;
    const ptr = w32.GlobalLock(hmem) orelse {
        _ = w32.GlobalFree(hmem);
        return;
    };
    const wide_len = utf8ToUtf16(ptr[0..max_units], text, true);
    ptr[wide_len] = 0;
    _ = w32.GlobalUnlock(hmem);

    if (w32.OpenClipboard(null) == 0) {
        _ = w32.GlobalFree(hmem);
        return;
    }
    _ = w32.EmptyClipboard();
    _ = w32.SetClipboardData(w32.CF_UNICODETEXT, hmem);
    _ = w32.CloseClipboard();
}

fn htmlEscape(buf: []u8, pos: usize, text: []const u8) usize {
    var p = pos;
    for (text) |c| {
        if (p + 6 > buf.len) break;
        switch (c) {
            '<' => {
                @memcpy(buf[p .. p + 4], "&lt;");
                p += 4;
            },
            '>' => {
                @memcpy(buf[p .. p + 4], "&gt;");
                p += 4;
            },
            '&' => {
                @memcpy(buf[p .. p + 5], "&amp;");
                p += 5;
            },
            '"' => {
                @memcpy(buf[p .. p + 6], "&quot;");
                p += 6;
            },
            else => {
                buf[p] = c;
                p += 1;
            },
        }
    }
    return p;
}

pub fn writeHtmlToBuffer(buf: []u8, entries: []const Entry) usize {
    var pos: usize = 0;

    pos = appendStr(buf, pos,
        \\<!doctype html><html><head><meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<style>
        \\:root{color-scheme:light dark}
        \\*{box-sizing:border-box;margin:0;padding:0}
        \\body{font-family:"Segoe UI",system-ui,sans-serif;background:#f8f9fb;color:#1a1a2e;padding:16px 16px 48px 16px;overflow-y:auto;font-size:16px;display:flex;flex-direction:column;min-height:100vh}
        \\h1{font-size:26px;font-weight:600;margin-bottom:2px}
        \\.sub{color:#6b7280;font-size:14px;margin-bottom:12px}
        \\#app-status{position:fixed;left:0;right:0;bottom:0;padding:10px 16px;background:#fff;border-top:1px solid #e5e7eb;font-size:13px;color:#374151;font-family:inherit}
        \\.navbar{display:flex;align-items:center;justify-content:center;gap:8px;margin-bottom:14px;flex-wrap:wrap}
        \\.navbar button{font-size:14px;padding:7px 14px;border:1px solid #d1d5db;border-radius:6px;cursor:pointer;background:#fff;color:#374151}
        \\.navbar button:hover{background:#f3f4f6}
        \\.navbar button.active{background:#3b82f6;color:#fff;border-color:#3b82f6}
        \\.navsep{width:1px;height:22px;background:#e5e7eb;margin:0 4px}
        \\#cal-root{flex:1;display:flex;flex-direction:column;min-height:0}
        \\.mtitle{font-size:20px;font-weight:600;margin-bottom:10px;text-align:center;flex:0 0 auto}
        \\.wrow{display:grid;grid-template-columns:repeat(7,minmax(150px,300px));gap:8px;margin-bottom:8px;justify-content:center;flex:1;min-height:0}
        \\.wrow.wk5{grid-template-columns:repeat(5,minmax(150px,300px))}
        \\.whdr{display:grid;grid-template-columns:repeat(7,minmax(150px,300px));gap:8px;margin-bottom:4px;justify-content:center;flex:0 0 auto}
        \\.whdr.wk5{grid-template-columns:repeat(5,minmax(150px,300px))}
        \\.whdr span{font-size:13px;font-weight:600;color:#6b7280;text-align:center;padding:2px}
        \\.whdr span:nth-child(6),.whdr span:nth-child(7){opacity:0.55}
        \\.dc{background:#fff;border:1px solid #e5e7eb;border-radius:6px;padding:10px;min-height:84px;width:auto;display:flex;flex-direction:column}
        \\.dc.today{border-color:#3b82f6;border-width:2px;box-shadow:0 0 0 2px rgba(59,130,246,0.1)}
        \\.dc.weekend{background:#f9fafb;opacity:0.7}
        \\.dc.weekend.today{opacity:1}
        \\.dc.empty{background:transparent;border:1px dashed #e5e7eb;opacity:0.3;min-height:40px}
        \\.dc.dayview{width:440px;min-height:200px}
        \\.dayview-wrap{display:flex;justify-content:center;margin-bottom:8px}
        \\.dh{display:flex;justify-content:space-between;align-items:center;margin-bottom:5px;padding-bottom:4px;border-bottom:1px solid #f3f4f6}
        \\.dn{font-weight:700;font-size:16px}
        \\.ents{flex:1;display:flex;flex-direction:column;gap:4px;overflow-y:auto}
        \\.ent{font-size:13px;padding:4px 6px;background:#f0f4ff;border-radius:4px;color:#1e40af;border:1px solid #dbeafe;display:flex;align-items:center;gap:6px;position:relative}
        \\.ent-text{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;flex:1;cursor:default}
        \\.ent-link{cursor:pointer}
        \\.ent-link:hover{text-decoration:underline}
        \\.ent-del{cursor:pointer;color:#ef4444;font-size:20px;line-height:1;font-weight:700;opacity:0.6;flex-shrink:0;padding:2px 7px;border-radius:4px}
        \\.ent-del:hover{opacity:1;background:rgba(239,68,68,0.12)}
        \\.ent-copy{cursor:pointer;flex-shrink:0;width:22px;height:22px;border-radius:4px;opacity:0.55;display:inline-flex;align-items:center;justify-content:center}
        \\.ent-copy::before{content:"";width:14px;height:14px;background:currentColor;-webkit-mask:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='black' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Crect x='9' y='9' width='13' height='13' rx='2'/%3E%3Cpath d='M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1'/%3E%3C/svg%3E") center/contain no-repeat}
        \\.ent-copy:hover{opacity:1;background:rgba(59,130,246,0.15)}
        \\.ent-copy.copied{opacity:1;color:#16a34a}
        \\.ent-copy.copied::before{-webkit-mask-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='black' stroke-width='3' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M20 6 9 17l-5-5'/%3E%3C/svg%3E")}
        \\.ent:hover .tooltip{display:block}
        \\.tooltip{display:none;position:absolute;left:0;top:100%;z-index:999;background:#1a1a2e;color:#fff;padding:6px 10px;border-radius:6px;font-size:13px;max-width:400px;word-break:break-all;white-space:normal;box-shadow:0 4px 12px rgba(0,0,0,0.2);pointer-events:none;margin-top:4px}
        \\.ne{font-size:12px;color:#d1d5db;font-style:italic}
        \\.cbtn{font-size:12px;padding:3px 8px;margin-top:4px;align-self:flex-end;border:1px solid #d1d5db;border-radius:4px;cursor:pointer;background:#fff;color:#374151}
        \\.cbtn:hover{background:#f3f4f6}
        \\.analytics-days{display:flex;flex-direction:column;gap:20px;max-width:700px;margin:0 auto}
        \\.aday-hdr{display:flex;justify-content:space-between;align-items:baseline;margin-bottom:8px;padding-bottom:4px;border-bottom:2px solid #e5e7eb}
        \\.aday-title{font-size:16px;font-weight:700}
        \\.aday-total{font-size:13px;color:#6b7280}
        \\.analytics-list{display:flex;flex-direction:column;gap:8px}
        \\.arow{display:flex;align-items:center;gap:10px}
        \\.arow-label{position:relative;cursor:default;width:220px;flex-shrink:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:13px}
        \\.arow-label:hover .tooltip{display:block}
        \\.abar-track{flex:1;background:#f0f4ff;border-radius:4px;height:18px;overflow:hidden}
        \\.abar{background:#3b82f6;height:100%;border-radius:4px}
        \\.abar.ongoing{background:#f59e0b}
        \\.abar.filled{background:repeating-linear-gradient(45deg,#a78bfa,#a78bfa 6px,#c4b5fd 6px,#c4b5fd 12px)}
        \\.adur{width:90px;flex-shrink:0;text-align:right;font-size:13px;color:#6b7280}
        \\.atime{width:110px;flex-shrink:0;text-align:center;font-size:12px;color:#6b7280}
        \\.arow.filled .arow-label{font-style:italic;color:#7c3aed}
        \\.adur.filled{color:#7c3aed;font-style:italic}
        \\.abar.outside{background:#f97316}
        \\.arow.outside .arow-label{color:#c2410c}
        \\.adur.outside{color:#c2410c}
        \\.nav-right{margin-left:auto;display:flex;gap:6px}
        \\.modal-overlay{display:none;position:fixed;inset:0;background:rgba(0,0,0,0.4);align-items:center;justify-content:center;z-index:1000}
        \\.modal-panel{background:#fff;border-radius:10px;padding:20px 24px;min-width:320px;box-shadow:0 10px 40px rgba(0,0,0,0.3)}
        \\.modal-panel h2{font-size:18px;margin-bottom:14px}
        \\.modal-row{display:flex;justify-content:space-between;align-items:center;gap:16px;margin-bottom:12px;font-size:14px}
        \\.modal-panel select,.modal-panel input[type=checkbox]{font-size:14px;padding:4px 6px;border:1px solid #d1d5db;border-radius:4px}
        \\.modal-actions{display:flex;justify-content:flex-end;gap:8px;margin-top:16px}
        \\.modal-actions button{font-size:13px;padding:6px 14px;border:1px solid #d1d5db;border-radius:6px;cursor:pointer;background:#fff;color:#374151}
        \\.modal-actions button.primary{background:#3b82f6;color:#fff;border-color:#3b82f6}
        \\.hotkey-field{display:flex;align-items:center;gap:6px}
        \\.hotkey-field span{font-family:monospace;font-size:13px;padding:2px 8px;background:#f3f4f6;border-radius:4px;min-width:90px;text-align:center;display:inline-block}
        \\.hotkey-field button{font-size:12px;padding:4px 10px;border:1px solid #d1d5db;border-radius:6px;cursor:pointer;background:#fff;color:#374151}
        \\.hotkey-hint{font-size:12px;color:#6b7280;margin:-4px 0 12px 0}
        \\.hotkey-hint.error{color:#dc2626}
        \\:root[data-theme="dark"] body{background:#0f1117;color:#e5e7eb}
        \\:root[data-theme="dark"] #app-status{background:#1a1d27;border-top-color:#2d3140;color:#e5e7eb}
        \\:root[data-theme="dark"] .navbar button{background:#1a1d27;color:#e5e7eb;border-color:#2d3140}
        \\:root[data-theme="dark"] .navbar button:hover{background:#2d3140}
        \\:root[data-theme="dark"] .navbar button.active{background:#3b82f6;color:#fff;border-color:#3b82f6}
        \\:root[data-theme="dark"] .navsep{background:#2d3140}
        \\:root[data-theme="dark"] .dc{background:#1a1d27;border-color:#2d3140}
        \\:root[data-theme="dark"] .dc.today{border-color:#3b82f6;box-shadow:0 0 0 2px rgba(59,130,246,0.15)}
        \\:root[data-theme="dark"] .dc.empty{background:transparent;border-color:#2d3140}
        \\:root[data-theme="dark"] .dh{border-bottom-color:#2d3140}
        \\:root[data-theme="dark"] .ent{background:#1e2433;border-color:#2d3748;color:#60a5fa}
        \\:root[data-theme="dark"] .ent:hover{background:#2d3748}
        \\:root[data-theme="dark"] .cbtn{background:#1a1d27;color:#e5e7eb;border-color:#2d3140}
        \\:root[data-theme="dark"] .cbtn:hover{background:#2d3140}
        \\:root[data-theme="dark"] .tooltip{background:#e5e7eb;color:#0f1117}
        \\:root[data-theme="dark"] .ne{color:#4b5563}
        \\:root[data-theme="dark"] .aday-hdr{border-bottom-color:#2d3140}
        \\:root[data-theme="dark"] .aday-total{color:#9ca3af}
        \\:root[data-theme="dark"] .abar-track{background:#1e2433}
        \\:root[data-theme="dark"] .adur{color:#9ca3af}
        \\:root[data-theme="dark"] .modal-panel{background:#1a1d27;color:#e5e7eb}
        \\:root[data-theme="dark"] .modal-panel input,:root[data-theme="dark"] .modal-panel select{background:#0f1117;color:#e5e7eb;border-color:#2d3140}
        \\:root[data-theme="dark"] .hotkey-field span{background:#0f1117;color:#e5e7eb}
        \\:root[data-theme="dark"] .hotkey-field button{background:#0f1117;color:#e5e7eb;border-color:#2d3140}
        \\.modal-row > button{font-size:12px;padding:4px 10px;border:1px solid #d1d5db;border-radius:6px;cursor:pointer;background:#fff;color:#374151}
        \\.modal-row > button:hover{background:#f3f4f6}
        \\:root[data-theme="dark"] .modal-row > button{background:#0f1117;color:#e5e7eb;border-color:#2d3140}
        \\:root[data-theme="dark"] .modal-row > button:hover{background:#2d3140}
        \\.update-banner{display:none;align-items:center;justify-content:center;gap:12px;flex-wrap:wrap;margin:0 0 12px 0;padding:8px 12px;border-radius:8px;background:#eff6ff;border:1px solid #bfdbfe;color:#1e3a8a;font-size:14px}
        \\.update-banner button{font-size:13px;padding:5px 12px;border:1px solid #93c5fd;border-radius:6px;cursor:pointer;background:#fff;color:#1e40af}
        \\.update-banner button.primary{background:#3b82f6;border-color:#3b82f6;color:#fff}
        \\.update-status{font-size:12px;color:#6b7280;margin:-6px 0 12px 0;text-align:right;min-height:16px}
        \\:root[data-theme="dark"] .update-banner{background:#172554;border-color:#1e3a8a;color:#dbeafe}
        \\:root[data-theme="dark"] .update-banner button{background:#0f1117;color:#bfdbfe;border-color:#1e3a8a}
        \\:root[data-theme="dark"] .update-banner button.primary{background:#2563eb;border-color:#2563eb;color:#fff}
        \\</style>
        \\</head><body>
        \\<div id="update-banner" class="update-banner" role="status">
        \\<span id="update-banner-text"></span>
        \\<button class="primary" onclick="openReleasePage()">View release</button>
        \\<button onclick="dismissUpdateBanner()">Dismiss</button>
        \\</div>
    );

    pos = appendStr(buf, pos,
        \\<h1>Work Log</h1>
        \\<p class="sub">Select text + your shortcut (default <b>Ctrl+Alt+L</b>) anywhere to store. Hover entries to see full text.</p>
    );

    pos = appendStr(buf, pos, "<div class=\"navbar\">");
    pos = appendStr(buf, pos, "<button onclick=\"navPrev()\">&larr; Prev</button>");
    pos = appendStr(buf, pos, "<button onclick=\"navToday()\">Today</button>");
    pos = appendStr(buf, pos, "<button onclick=\"navNext()\">Next &rarr;</button>");
    pos = appendStr(buf, pos, "<span class=\"navsep\"></span>");
    pos = appendStr(buf, pos, "<button id=\"vb-month\" onclick=\"setView('month')\" class=\"");
    if (view_mode == .month) pos = appendStr(buf, pos, "active");
    pos = appendStr(buf, pos, "\">Month</button>");
    pos = appendStr(buf, pos, "<button id=\"vb-week\" onclick=\"setView('week')\" class=\"");
    if (view_mode == .week) pos = appendStr(buf, pos, "active");
    pos = appendStr(buf, pos, "\">Week</button>");
    pos = appendStr(buf, pos, "<button id=\"vb-day\" onclick=\"setView('day')\" class=\"");
    if (view_mode == .day) pos = appendStr(buf, pos, "active");
    pos = appendStr(buf, pos, "\">Day</button>");
    pos = appendStr(buf, pos, "<span class=\"navsep\"></span>");
    pos = appendStr(buf, pos, "<button id=\"vb-analytics\" onclick=\"setView('analytics')\" class=\"");
    if (view_mode == .analytics) pos = appendStr(buf, pos, "active");
    pos = appendStr(buf, pos, "\">Analytics</button>");
    pos = appendStr(buf, pos, "<span class=\"navsep\"></span>");
    pos = appendStr(buf, pos, "<button id=\"vb-weekends\" onclick=\"toggleWeekends()\" class=\"");
    if (show_weekends) pos = appendStr(buf, pos, "active");
    pos = appendStr(buf, pos, "\">");
    pos = appendStr(buf, pos, if (show_weekends) "Hide Weekends" else "Show Weekends");
    pos = appendStr(buf, pos, "</button>");
    pos = appendStr(buf, pos, "<span class=\"nav-right\">");
    pos = appendStr(buf, pos, "<button onclick=\"openAbout()\" title=\"About\">&#8505;</button>");
    pos = appendStr(buf, pos, "<button onclick=\"openSettings()\" title=\"Settings\">&#9881;</button>");
    pos = appendStr(buf, pos, "</span>");
    pos = appendStr(buf, pos, "</div>");

    pos = appendStr(buf, pos, "<div id=\"cal-root\">");
    pos = writeViewBodyChecked(buf, pos, entries);
    pos = appendStr(buf, pos, "</div>");

    pos = appendStr(buf, pos,
        \\<div id="settings-overlay" class="modal-overlay">
        \\<div class="modal-panel">
        \\<h2>Settings</h2>
        \\<div class="modal-row"><label for="set-start">Work start hour</label><select id="set-start"></select></div>
        \\<div class="modal-row"><label for="set-end">Work end hour</label><select id="set-end"></select></div>
        \\<div class="modal-row"><label for="set-theme">Theme</label><select id="set-theme">
        \\<option value="auto">Auto (system)</option>
        \\<option value="light">Light</option>
        \\<option value="dark">Dark</option>
        \\</select></div>
        \\<div class="modal-row"><label for="set-fillgaps">Fill gaps in analytics</label><input type="checkbox" id="set-fillgaps"></div>
        \\<div class="modal-row"><label for="set-startup">Start with Windows<br><span class="sub" style="font-size:12px;margin:0">Opens minimized to the tray at sign-in</span></label><input type="checkbox" id="set-startup"></div>
        \\<div class="modal-row"><label>Global shortcut</label><div class="hotkey-field"><span id="set-hotkey-display">Ctrl+Alt+L</span><button type="button" onclick="recordHotkey()">Record</button><button type="button" onclick="resetHotkey()">Reset</button></div></div>
        \\<div class="hotkey-hint" id="hotkey-hint">Default: Ctrl+Alt+L</div>
        \\<div class="modal-row"><label>Backup</label><button onclick="exportData()">Export CSV&hellip;</button></div>
        \\<div class="modal-row"><label for="set-updates">Check for updates automatically<br><span class="sub" style="font-size:12px;margin:0">Once a day; only notifies, never installs</span></label><input type="checkbox" id="set-updates"></div>
        \\<div class="modal-row"><label>Version <span id="set-version"></span></label><button type="button" onclick="checkUpdatesNow()">Check now</button></div>
        \\<div class="update-status" id="update-status"></div>
        \\<div class="modal-actions">
        \\<button onclick="closeSettings()">Cancel</button>
        \\<button class="primary" onclick="saveSettingsForm()">Save</button>
        \\</div>
        \\</div>
        \\</div>
        \\<div id="about-overlay" class="modal-overlay">
        \\<div class="modal-panel">
        \\<h2>About Work Log</h2>
        \\<p class="sub" style="margin-bottom:10px">Work Log is a lightweight tool for keeping track of the tickets (or any text) you work on throughout the day, without breaking your flow to switch windows.</p>
        \\<p class="sub" style="margin-bottom:6px"><b>How it works:</b></p>
        \\<ul style="margin:0 0 10px 18px;font-size:13px;color:#6b7280;line-height:1.6">
        \\<li>Select any text (like a Jira ticket URL) in any application and press your configured shortcut (default <b>Ctrl+Alt+L</b>) to save it under today's date - no need to switch to this app first.</li>
        \\<li>Browse what you logged in the <b>Month</b>, <b>Week</b>, or <b>Day</b> view. Hover an entry to see its full text, use the copy icon to copy its full text, <b>Copy all</b> to copy a whole day, and the &times; to delete one.</li>
        \\<li><b>Analytics</b> shows how much time you spent on each ticket, based on the gap between when each one was logged.</li>
        \\<li>Use the gear icon to set your work hours, theme, global shortcut, fill-gaps behavior, and to export a CSV backup.</li>
        \\</ul>
    ++ "<p class=\"sub\" style=\"margin-bottom:0\">Version " ++ app_version ++ "</p>\n" ++
        \\<div class="modal-actions">
        \\<button class="primary" onclick="closeAbout()">Close</button>
        \\</div>
        \\</div>
        \\</div>
    );

    pos = appendStr(buf, pos, "<div id=\"app-status\">");
    pos = htmlEscape(buf, pos, currentStatus());
    pos = appendStr(buf, pos, "</div>");

    pos = appendStr(buf, pos,
        \\<script>
        \\function flashCopied(el){
        \\  if(!el) return;
        \\  el.classList.add("copied");
        \\  setTimeout(function(){ el.classList.remove("copied"); }, 1200);
        \\}
        \\async function copyDay(date, el){
        \\  try{
        \\    if(window.zero&&window.zero.commands){
        \\      await window.zero.commands.invoke("app.copy-day-"+date);
        \\      if(el){ const t=el.textContent; el.textContent="Copied!"; setTimeout(function(){ el.textContent=t; }, 1200); }
        \\    }
        \\  }catch(e){console.error(e)}
        \\  refreshCalendar();
        \\}
        \\async function openEntry(date, idx){
        \\  try{
        \\    if(window.zero&&window.zero.commands){
        \\      await window.zero.commands.invoke("app.open-entry-"+date+"-idx-"+idx);
        \\    }
        \\  }catch(e){console.error(e)}
        \\  refreshCalendar();
        \\}
        \\async function copyEntry(el, date, idx){
        \\  try{
        \\    if(window.zero&&window.zero.commands){
        \\      await window.zero.commands.invoke("app.copy-entry-"+date+"-idx-"+idx);
        \\      flashCopied(el);
        \\    }
        \\  }catch(e){console.error(e)}
        \\  refreshCalendar();
        \\}
        \\async function delEntry(date,idx){
        \\  try{
        \\    if(window.zero&&window.zero.commands){
        \\      await window.zero.commands.invoke("app.delete-"+date+"-idx-"+idx);
        \\    }
        \\  }catch(e){console.error(e)}
        \\  refreshCalendar();
        \\}
        \\let lastCalHtml = document.getElementById("cal-root").innerHTML;
        \\let lastStatus = document.getElementById("app-status").textContent;
    );

    pos = appendStr(buf, pos, "let currentThemeSetting = \"");
    pos = appendStr(buf, pos, switch (app_theme) {
        .auto => "auto",
        .light => "light",
        .dark => "dark",
    });
    pos = appendStr(buf, pos, "\";\napplyTheme(currentThemeSetting);\n");
    pos = appendStr(buf, pos, "let weekendsShown = ");
    pos = appendStr(buf, pos, if (show_weekends) "true" else "false");
    pos = appendStr(buf, pos, ";\n");
    pos = appendStr(buf, pos,
        \\const HOTKEY_MOD_CTRL=1,HOTKEY_MOD_ALT=2,HOTKEY_MOD_SHIFT=4,HOTKEY_MOD_WIN=8;
        \\let pendingHotkeyMods=HOTKEY_MOD_CTRL|HOTKEY_MOD_ALT, pendingHotkeyKey=76;
        \\let hotkeyRecordingHandler=null;
        \\function hotkeyLabel(mods,key){
        \\  const parts=[];
        \\  if(mods&HOTKEY_MOD_CTRL)parts.push("Ctrl");
        \\  if(mods&HOTKEY_MOD_ALT)parts.push("Alt");
        \\  if(mods&HOTKEY_MOD_SHIFT)parts.push("Shift");
        \\  if(mods&HOTKEY_MOD_WIN)parts.push("Win");
        \\  parts.push(String.fromCharCode(key));
        \\  return parts.join("+");
        \\}
        \\function resetHotkey(){
        \\  if(hotkeyRecordingHandler){
        \\    document.removeEventListener("keydown",hotkeyRecordingHandler,true);
        \\    hotkeyRecordingHandler=null;
        \\  }
        \\  pendingHotkeyMods=HOTKEY_MOD_CTRL|HOTKEY_MOD_ALT;
        \\  pendingHotkeyKey=76;
        \\  document.getElementById("set-hotkey-display").textContent=hotkeyLabel(pendingHotkeyMods,pendingHotkeyKey);
        \\  const hint=document.getElementById("hotkey-hint");
        \\  hint.textContent="Default: Ctrl+Alt+L";
        \\  hint.classList.remove("error");
        \\}
        \\function recordHotkey(){
        \\  if(hotkeyRecordingHandler){
        \\    document.removeEventListener("keydown",hotkeyRecordingHandler,true);
        \\    hotkeyRecordingHandler=null;
        \\  }
        \\  const disp=document.getElementById("set-hotkey-display");
        \\  const hint=document.getElementById("hotkey-hint");
        \\  disp.textContent="Press keys...";
        \\  hint.textContent="Listening... (Esc to cancel)";
        \\  hint.classList.remove("error");
        \\  hotkeyRecordingHandler=function(e){
        \\    e.preventDefault();
        \\    if(e.key==="Escape"){
        \\      document.removeEventListener("keydown",hotkeyRecordingHandler,true);
        \\      hotkeyRecordingHandler=null;
        \\      disp.textContent=hotkeyLabel(pendingHotkeyMods,pendingHotkeyKey);
        \\      hint.textContent="Default: Ctrl+Alt+L";
        \\      return;
        \\    }
        \\    if(["Control","Alt","Shift","Meta"].includes(e.key)) return;
        \\    const key=e.key.length===1?e.key.toUpperCase():e.key;
        \\    const isLetterOrDigit=/^[A-Z0-9]$/.test(key);
        \\    let mods=0;
        \\    if(e.ctrlKey)mods|=HOTKEY_MOD_CTRL;
        \\    if(e.altKey)mods|=HOTKEY_MOD_ALT;
        \\    if(e.shiftKey)mods|=HOTKEY_MOD_SHIFT;
        \\    if(e.metaKey)mods|=HOTKEY_MOD_WIN;
        \\    if(!isLetterOrDigit||mods===0){
        \\      hint.textContent="Use a letter/number key with at least one modifier.";
        \\      hint.classList.add("error");
        \\      return;
        \\    }
        \\    pendingHotkeyMods=mods;
        \\    pendingHotkeyKey=key.charCodeAt(0);
        \\    disp.textContent=hotkeyLabel(mods,pendingHotkeyKey);
        \\    hint.textContent="Default: Ctrl+Alt+L";
        \\    hint.classList.remove("error");
        \\    document.removeEventListener("keydown",hotkeyRecordingHandler,true);
        \\    hotkeyRecordingHandler=null;
        \\  };
        \\  document.addEventListener("keydown",hotkeyRecordingHandler,true);
        \\}
    );

    pos = appendStr(buf, pos,
        \\function applyResult(r){
        \\  if(r && typeof r.html === "string" && r.html !== lastCalHtml){
        \\    lastCalHtml = r.html;
        \\    document.getElementById("cal-root").innerHTML = r.html;
        \\  }
        \\  if(r && typeof r.status === "string" && r.status !== lastStatus){
        \\    lastStatus = r.status;
        \\    document.getElementById("app-status").textContent = r.status;
        \\  }
        \\  if(r && typeof r.update_state === "string") applyUpdateState(r.update_state, r.update_latest || "");
        \\}
        \\let updateState = "idle", latestUpdate = "", dismissedUpdate = "";
        \\function applyUpdateState(state, latest){
        \\  updateState = state;
        \\  latestUpdate = latest;
        \\  const banner = document.getElementById("update-banner");
        \\  const show = state === "available" && latest && latest !== dismissedUpdate;
        \\  if(show) document.getElementById("update-banner-text").textContent = "Work Log " + latest + " is available.";
        \\  banner.style.display = show ? "flex" : "none";
        \\  const labels = {
        \\    checking: "Checking for updates…",
        \\    current: "You're on the latest version.",
        \\    available: "Version " + latest + " is available.",
        \\    failed: "Couldn't check for updates. Check your network connection."
        \\  };
        \\  document.getElementById("update-status").textContent = labels[state] || "";
        \\}
        \\function dismissUpdateBanner(){
        \\  dismissedUpdate = latestUpdate;
        \\  document.getElementById("update-banner").style.display = "none";
        \\}
        \\async function openReleasePage(){
        \\  try{
        \\    if(window.zero&&window.zero.commands){
        \\      await window.zero.commands.invoke("app.open-release-page");
        \\    }
        \\  }catch(e){console.error(e)}
        \\}
        \\async function checkUpdatesNow(){
        \\  await callNav("app.check-updates");
        \\  for(let i=0; i<25 && updateState === "checking"; i++){
        \\    await new Promise(function(res){ setTimeout(res, 800); });
        \\    await refreshCalendar();
        \\  }
        \\}
        \\async function refreshCalendar(){
        \\  try{
        \\    if(window.zero&&window.zero.invoke){
        \\      const r = await window.zero.invoke("app.get-calendar", {});
        \\      applyResult(r);
        \\    }
        \\  }catch(e){console.error(e)}
        \\}
        \\function setActiveViewButton(mode){
        \\  ["month","week","day","analytics"].forEach(function(m){
        \\    const el = document.getElementById("vb-"+m);
        \\    if(el){ el.classList.toggle("active", m === mode); }
        \\  });
        \\}
        \\async function callNav(cmd){
        \\  try{
        \\    if(window.zero&&window.zero.invoke){
        \\      const r = await window.zero.invoke(cmd, {});
        \\      applyResult(r);
        \\    }
        \\  }catch(e){console.error(e)}
        \\}
        \\async function toggleWeekends(){
        \\  await callNav("app.toggle-weekends");
        \\  weekendsShown = !weekendsShown;
        \\  const el = document.getElementById("vb-weekends");
        \\  if(el){
        \\    el.classList.toggle("active", weekendsShown);
        \\    el.textContent = weekendsShown ? "Hide Weekends" : "Show Weekends";
        \\  }
        \\}
        \\async function navPrev(){ await callNav("app.nav-prev"); }
        \\async function navNext(){ await callNav("app.nav-next"); }
        \\async function navToday(){ await callNav("app.nav-today"); }
        \\async function setView(mode){
        \\  setActiveViewButton(mode);
        \\  await callNav("app.set-view-"+mode);
        \\}
        \\function applyTheme(mode){
        \\  currentThemeSetting = mode;
        \\  let effective = mode;
        \\  if(mode === "auto"){
        \\    effective = (window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches) ? "dark" : "light";
        \\  }
        \\  document.documentElement.setAttribute("data-theme", effective);
        \\}
        \\if(window.matchMedia){
        \\  window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", function(){
        \\    if(currentThemeSetting === "auto") applyTheme("auto");
        \\  });
        \\}
        \\function populateHourSelect(id, selected){
        \\  const el = document.getElementById(id);
        \\  el.innerHTML = "";
        \\  for(let h=0; h<24; h++){
        \\    const opt = document.createElement("option");
        \\    opt.value = h;
        \\    opt.textContent = (h<10?"0":"")+h+":00";
        \\    if(h === selected) opt.selected = true;
        \\    el.appendChild(opt);
        \\  }
        \\}
        \\async function openSettings(){
        \\  try{
        \\    if(window.zero&&window.zero.invoke){
        \\      const s = await window.zero.invoke("app.get-settings", {});
        \\      populateHourSelect("set-start", s.work_start_hour);
        \\      populateHourSelect("set-end", s.work_end_hour);
        \\      document.getElementById("set-theme").value = s.theme;
        \\      document.getElementById("set-fillgaps").checked = !!s.fill_gaps;
        \\      document.getElementById("set-startup").checked = !!s.run_at_startup;
        \\      document.getElementById("set-updates").checked = s.check_updates !== false;
        \\      document.getElementById("set-version").textContent = s.version || "";
        \\      document.getElementById("update-status").textContent = "";
        \\      pendingHotkeyMods = s.hotkey_mods;
        \\      pendingHotkeyKey = s.hotkey_key;
        \\      document.getElementById("set-hotkey-display").textContent = hotkeyLabel(pendingHotkeyMods, pendingHotkeyKey);
        \\      const hint = document.getElementById("hotkey-hint");
        \\      hint.textContent = "Default: Ctrl+Alt+L";
        \\      hint.classList.remove("error");
        \\    }
        \\  }catch(e){console.error(e)}
        \\  document.getElementById("settings-overlay").style.display = "flex";
        \\}
        \\function closeSettings(){
        \\  if(hotkeyRecordingHandler){
        \\    document.removeEventListener("keydown",hotkeyRecordingHandler,true);
        \\    hotkeyRecordingHandler=null;
        \\    document.getElementById("set-hotkey-display").textContent=hotkeyLabel(pendingHotkeyMods,pendingHotkeyKey);
        \\    const hint=document.getElementById("hotkey-hint");
        \\    hint.textContent="Default: Ctrl+Alt+L";
        \\    hint.classList.remove("error");
        \\  }
        \\  document.getElementById("settings-overlay").style.display = "none";
        \\}
        \\function openAbout(){
        \\  document.getElementById("about-overlay").style.display = "flex";
        \\}
        \\function closeAbout(){
        \\  document.getElementById("about-overlay").style.display = "none";
        \\}
        \\async function saveSettingsForm(){
        \\  try{
        \\    if(window.zero&&window.zero.invoke){
        \\      const payload = {
        \\        work_start_hour: parseInt(document.getElementById("set-start").value, 10),
        \\        work_end_hour: parseInt(document.getElementById("set-end").value, 10),
        \\        theme: document.getElementById("set-theme").value,
        \\        fill_gaps: document.getElementById("set-fillgaps").checked,
        \\        run_at_startup: document.getElementById("set-startup").checked,
        \\        check_updates: document.getElementById("set-updates").checked,
        \\        hotkey_mods: pendingHotkeyMods,
        \\        hotkey_key: pendingHotkeyKey
        \\      };
        \\      const r = await window.zero.invoke("app.save-settings", payload);
        \\      applyTheme(payload.theme);
        \\      applyResult(r);
        \\    }
        \\  }catch(e){console.error(e)}
        \\  closeSettings();
        \\}
        \\async function exportData(){
        \\  try{
        \\    if(!(window.zero&&window.zero.invoke)) return;
        \\    const dlg = await window.zero.invoke("native-sdk.dialog.saveFile", {
        \\      title: "Export Work Log Backup",
        \\      defaultName: "work-log-backup.csv"
        \\    });
        \\    const path = (typeof dlg === "string") ? dlg : (dlg && dlg.path);
        \\    if(!path) return;
        \\    const r = await window.zero.invoke("app.export-data", { path: path });
        \\    if(r && r.ok){
        \\      alert("Backup exported to:\n" + path);
        \\    } else {
        \\      alert("Export failed. Check the destination and try again.");
        \\    }
        \\  }catch(e){
        \\    console.error(e);
        \\    alert("Export failed: " + (e && e.message ? e.message : e));
        \\  }
        \\}
        \\setInterval(refreshCalendar, 2000);
        \\</script>
        \\</body></html>
    );

    return pos;
}

/// Like writeViewBody, but if the view didn't fit (appendStr silently
/// stops at the end of the buffer, which would leave broken markup), it
/// replaces the partial output with a readable notice instead.
fn writeViewBodyChecked(buf: []u8, pos_start: usize, entries: []const Entry) usize {
    const pos = writeViewBody(buf, pos_start, entries);
    if (pos < buf.len) return pos;
    debugLog("writeViewBody: view exceeded buffer, rendering overflow notice");
    return appendStr(buf, pos_start, "<div class=\"mtitle\">Too many entries to show in this view. Switch to Week or Day view.</div>");
}

fn writeViewBody(buf: []u8, pos_start: usize, entries: []const Entry) usize {
    return switch (view_mode) {
        .month => writeMonthBody(buf, pos_start, entries),
        .week => writeWeekBody(buf, pos_start, entries),
        .day => writeDayBody(buf, pos_start, entries),
        .analytics => writeAnalyticsBody(buf, pos_start, entries),
    };
}

/// Renders one entry chip: a trimmed label, a copy button (copies the
/// full, untrimmed text), a delete button, and a hover tooltip with the
/// full text. `idx` is the entry's position among that date's entries,
/// which is how the copy/delete commands address it.
fn writeEntryRow(buf: []u8, pos_start: usize, date: *const [10]u8, idx: u32, text: []const u8) usize {
    var pos = pos_start;
    if (isOpenableUrl(text)) {
        pos = appendStr(buf, pos, "<div class=\"ent\"><span class=\"ent-text ent-link\" title=\"Open in browser\" onclick=\"openEntry('");
        pos = appendStr(buf, pos, date);
        pos = appendStr(buf, pos, "',");
        pos = appendNum(buf, pos, @intCast(idx));
        pos = appendStr(buf, pos, ")\">");
    } else {
        pos = appendStr(buf, pos, "<div class=\"ent\"><span class=\"ent-text\">");
    }
    const trim_len = 15;
    if (text.len > trim_len) {
        pos = appendStr(buf, pos, "...");
        pos = htmlEscape(buf, pos, text[text.len - trim_len ..]);
    } else {
        pos = htmlEscape(buf, pos, text);
    }
    pos = appendStr(buf, pos, "</span><span class=\"ent-copy\" title=\"Copy full text\" onclick=\"copyEntry(this,'");
    pos = appendStr(buf, pos, date);
    pos = appendStr(buf, pos, "',");
    pos = appendNum(buf, pos, @intCast(idx));
    pos = appendStr(buf, pos, ")\"></span><span class=\"ent-del\" title=\"Delete\" onclick=\"delEntry('");
    pos = appendStr(buf, pos, date);
    pos = appendStr(buf, pos, "',");
    pos = appendNum(buf, pos, @intCast(idx));
    pos = appendStr(buf, pos, ")\">&times;</span><div class=\"tooltip\">");
    pos = htmlEscape(buf, pos, text);
    pos = appendStr(buf, pos, "</div></div>");
    return pos;
}


fn writeDayCell(buf: []u8, pos_start: usize, entries: []const Entry, year: u16, month: u16, day: u16, dow: u16, today: *const [10]u8) usize {
    var pos = pos_start;
    const date = formatDate(year, month, day);
    const is_today = std.mem.eql(u8, &date, today);
    pos = appendStr(buf, pos, "<div class=\"dc");
    if (dow >= 5) pos = appendStr(buf, pos, " weekend");
    if (is_today) pos = appendStr(buf, pos, " today");
    pos = appendStr(buf, pos, "\"><div class=\"dh\"><span class=\"dn\">");
    pos = appendNum(buf, pos, day);
    pos = appendStr(buf, pos, "</span><span>");
    pos = appendStr(buf, pos, day_names[dow]);
    pos = appendStr(buf, pos, "</span></div><div class=\"ents\">");

    var count: u32 = 0;
    for (entries) |entry| {
        if (std.mem.eql(u8, &entry.date, &date)) {
            pos = writeEntryRow(buf, pos, &date, count, entry.text_buf[0..entry.text_len]);
            count += 1;
        }
    }
    if (count == 0) {
        pos = appendStr(buf, pos, "<span class=\"ne\">No entries</span>");
    }

    pos = appendStr(buf, pos, "</div>");
    if (count > 0) {
        pos = appendStr(buf, pos, "<button class=\"cbtn\" onclick=\"copyDay('");
        pos = appendStr(buf, pos, &date);
        pos = appendStr(buf, pos, "',this)\">Copy all</button>");
    }
    pos = appendStr(buf, pos, "</div>");
    return pos;
}

fn writeMonthBody(buf: []u8, pos_start: usize, entries: []const Entry) usize {
    const today = todayDateStr();
    const dim = daysInMonth(view_year, view_month);
    var pos = pos_start;

    pos = appendStr(buf, pos, "<div class=\"mtitle\">");
    if (view_month >= 1 and view_month <= 12) {
        pos = appendStr(buf, pos, month_names[view_month - 1]);
    }
    pos = appendStr(buf, pos, " ");
    pos = appendNum(buf, pos, view_year);
    pos = appendStr(buf, pos, "</div>");

    const cols: u16 = if (show_weekends) 7 else 5;
    pos = appendStr(buf, pos, if (show_weekends)
        "<div class=\"whdr\"><span>Mon</span><span>Tue</span><span>Wed</span><span>Thu</span><span>Fri</span><span>Sat</span><span>Sun</span></div>"
    else
        "<div class=\"whdr wk5\"><span>Mon</span><span>Tue</span><span>Wed</span><span>Thu</span><span>Fri</span></div>");

    const first_dow = dayOfWeek(view_year, view_month, 1);
    const wrow_class = if (show_weekends) "<div class=\"wrow\">" else "<div class=\"wrow wk5\">";

    var day_num: u16 = 1;
    var in_row: bool = false;
    var col: u16 = 0;

    if (first_dow > 0 and (show_weekends or first_dow < 5)) {
        pos = appendStr(buf, pos, wrow_class);
        in_row = true;
        var blank: u16 = 0;
        while (blank < first_dow) : (blank += 1) {
            pos = appendStr(buf, pos, "<div class=\"dc empty\"></div>");
            col += 1;
        }
    }

    while (day_num <= dim) {
        const dow = dayOfWeek(view_year, view_month, day_num);

        if (!show_weekends and dow >= 5) {
            day_num += 1;
            continue;
        }

        if (!in_row) {
            pos = appendStr(buf, pos, wrow_class);
            in_row = true;
            col = 0;
            var fill: u16 = 0;
            while (fill < dow) : (fill += 1) {
                pos = appendStr(buf, pos, "<div class=\"dc empty\"></div>");
                col += 1;
            }
        }

        pos = writeDayCell(buf, pos, entries, view_year, view_month, day_num, dow, &today);

        col += 1;
        day_num += 1;

        if (col >= cols) {
            pos = appendStr(buf, pos, "</div>");
            in_row = false;
            col = 0;
        }
    }

    if (in_row and col > 0) {
        while (col < cols) : (col += 1) {
            pos = appendStr(buf, pos, "<div class=\"dc empty\"></div>");
        }
        pos = appendStr(buf, pos, "</div>");
    }

    return pos;
}

fn writeWeekBody(buf: []u8, pos_start: usize, entries: []const Entry) usize {
    const today = todayDateStr();
    var pos = pos_start;

    const dow = dayOfWeek(view_year, view_month, view_day);
    const monday = addDays(view_year, view_month, view_day, -@as(i64, dow));
    const week_days: u16 = if (show_weekends) 7 else 5;
    const end_day = addDays(monday.year, monday.month, monday.day, week_days - 1);

    pos = appendStr(buf, pos, "<div class=\"mtitle\">");
    pos = appendStr(buf, pos, month_names[monday.month - 1]);
    pos = appendStr(buf, pos, " ");
    pos = appendNum(buf, pos, monday.day);
    pos = appendStr(buf, pos, " - ");
    if (end_day.month != monday.month) {
        pos = appendStr(buf, pos, month_names[end_day.month - 1]);
        pos = appendStr(buf, pos, " ");
    }
    pos = appendNum(buf, pos, end_day.day);
    pos = appendStr(buf, pos, ", ");
    pos = appendNum(buf, pos, end_day.year);
    pos = appendStr(buf, pos, "</div>");

    pos = appendStr(buf, pos, if (show_weekends)
        "<div class=\"whdr\"><span>Mon</span><span>Tue</span><span>Wed</span><span>Thu</span><span>Fri</span><span>Sat</span><span>Sun</span></div>"
    else
        "<div class=\"whdr wk5\"><span>Mon</span><span>Tue</span><span>Wed</span><span>Thu</span><span>Fri</span></div>");
    pos = appendStr(buf, pos, if (show_weekends) "<div class=\"wrow\">" else "<div class=\"wrow wk5\">");

    var i: u16 = 0;
    while (i < week_days) : (i += 1) {
        const c = addDays(monday.year, monday.month, monday.day, i);
        pos = writeDayCell(buf, pos, entries, c.year, c.month, c.day, i, &today);
    }

    pos = appendStr(buf, pos, "</div>");
    return pos;
}

const weekday_names_full = [7][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };

fn writeDayBody(buf: []u8, pos_start: usize, entries: []const Entry) usize {
    var pos = pos_start;
    const dow = dayOfWeek(view_year, view_month, view_day);
    const date = formatDate(view_year, view_month, view_day);

    pos = appendStr(buf, pos, "<div class=\"mtitle\">");
    pos = appendStr(buf, pos, weekday_names_full[dow]);
    pos = appendStr(buf, pos, ", ");
    pos = appendStr(buf, pos, month_names[view_month - 1]);
    pos = appendStr(buf, pos, " ");
    pos = appendNum(buf, pos, view_day);
    pos = appendStr(buf, pos, ", ");
    pos = appendNum(buf, pos, view_year);
    pos = appendStr(buf, pos, "</div>");

    pos = appendStr(buf, pos, "<div class=\"dayview-wrap\"><div class=\"dc dayview\"><div class=\"ents\">");

    var count: u32 = 0;
    for (entries) |entry| {
        if (std.mem.eql(u8, &entry.date, &date)) {
            pos = writeEntryRow(buf, pos, &date, count, entry.text_buf[0..entry.text_len]);
            count += 1;
        }
    }
    if (count == 0) {
        pos = appendStr(buf, pos, "<span class=\"ne\">No entries</span>");
    }
    pos = appendStr(buf, pos, "</div>");
    if (count > 0) {
        pos = appendStr(buf, pos, "<button class=\"cbtn\" onclick=\"copyDay('");
        pos = appendStr(buf, pos, &date);
        pos = appendStr(buf, pos, "',this)\">Copy all</button>");
    }
    pos = appendStr(buf, pos, "</div></div>");

    return pos;
}

fn writeDuration(buf: []u8, pos_start: usize, seconds_in: i64) usize {
    var pos = pos_start;
    const seconds: i64 = if (seconds_in < 0) 0 else seconds_in;
    const days = @divFloor(seconds, 86400);
    const hours = @divFloor(@mod(seconds, 86400), 3600);
    const mins = @divFloor(@mod(seconds, 3600), 60);

    if (days > 0) {
        pos = appendNum(buf, pos, @intCast(days));
        pos = appendStr(buf, pos, "d ");
        pos = appendNum(buf, pos, @intCast(hours));
        pos = appendStr(buf, pos, "h");
    } else if (hours > 0) {
        pos = appendNum(buf, pos, @intCast(hours));
        pos = appendStr(buf, pos, "h ");
        pos = appendNum(buf, pos, @intCast(mins));
        pos = appendStr(buf, pos, "m");
    } else if (mins > 0) {
        pos = appendNum(buf, pos, @intCast(mins));
        pos = appendStr(buf, pos, "m");
    } else {
        pos = appendStr(buf, pos, "<1m");
    }
    return pos;
}

fn dayBoundaryTimestamp(year: u16, month: u16, day: u16, hour: u8) i64 {
    return daysFromCivil(year, month, day) * 86400 + @as(i64, hour) * 3600;
}

const RowStyle = enum { normal, filled, outside };

fn hourOfDay(timestamp: i64) u8 {
    return @intCast(@divFloor(@mod(timestamp, 86400), 3600));
}

fn isOutsideWorkHours(timestamp: i64) bool {
    const hour = hourOfDay(timestamp);
    return hour < work_start_hour or hour >= work_end_hour;
}

/// A ticket started outside configured work hours is shown as a flat 1h
/// block in a distinct color - actual gap-to-next-entry math would either
/// be misleadingly large or run into the next day, so it's not attempted.
/// Otherwise, duration bridges to the next entry logged that day, or - for
/// the day's last entry - the configured end-of-workday boundary (clamped
/// at 0), so it fills automatically without waiting for the workday to end.
fn groupEntryDuration(group: []const Entry, gi: usize, entry: Entry, pd: DateParts) struct { dur: i64, style: RowStyle } {
    if (isOutsideWorkHours(entry.timestamp)) {
        return .{ .dur = 3600, .style = .outside };
    }
    if (gi + 1 < group.len) {
        return .{ .dur = group[gi + 1].timestamp - entry.timestamp, .style = .normal };
    }
    const end_ts = dayBoundaryTimestamp(pd.year, pd.month, pd.day, work_end_hour);
    return .{ .dur = @max(0, end_ts - entry.timestamp), .style = .normal };
}

fn writeClockTime(buf: []u8, pos_start: usize, timestamp: i64) usize {
    var pos = pos_start;
    const secs_in_day = @mod(timestamp, 86400);
    const hour = @divFloor(secs_in_day, 3600);
    const minute = @divFloor(@mod(secs_in_day, 3600), 60);
    if (hour < 10) pos = appendStr(buf, pos, "0");
    pos = appendNum(buf, pos, @intCast(hour));
    pos = appendStr(buf, pos, ":");
    if (minute < 10) pos = appendStr(buf, pos, "0");
    pos = appendNum(buf, pos, @intCast(minute));
    return pos;
}

fn writeAnalyticsRow(buf: []u8, pos_start: usize, text: []const u8, start_ts: i64, dur: i64, max_dur: i64, style: RowStyle) usize {
    var pos = pos_start;
    const style_class: []const u8 = switch (style) {
        .normal => "",
        .filled => " filled",
        .outside => " outside",
    };

    pos = appendStr(buf, pos, "<div class=\"arow");
    pos = appendStr(buf, pos, style_class);
    pos = appendStr(buf, pos, "\">");
    pos = appendStr(buf, pos, "<div class=\"arow-label\">");
    const trim_len = 15;
    if (text.len > trim_len) {
        pos = appendStr(buf, pos, "...");
        pos = htmlEscape(buf, pos, text[text.len - trim_len ..]);
    } else {
        pos = htmlEscape(buf, pos, text);
    }
    pos = appendStr(buf, pos, "<div class=\"tooltip\">");
    pos = htmlEscape(buf, pos, text);
    pos = appendStr(buf, pos, "</div></div>");

    pos = appendStr(buf, pos, "<div class=\"atime\">");
    pos = writeClockTime(buf, pos, start_ts);
    pos = appendStr(buf, pos, " - ");
    pos = writeClockTime(buf, pos, start_ts + dur);
    pos = appendStr(buf, pos, "</div>");

    const pct: u16 = @intCast(@min(@as(i64, 100), @max(@as(i64, 0), @divFloor(dur * 100, max_dur))));
    pos = appendStr(buf, pos, "<div class=\"abar-track\"><div class=\"abar");
    pos = appendStr(buf, pos, style_class);
    pos = appendStr(buf, pos, "\" style=\"width:");
    pos = appendNum(buf, pos, pct);
    pos = appendStr(buf, pos, "%\"></div></div>");

    pos = appendStr(buf, pos, "<div class=\"adur");
    pos = appendStr(buf, pos, style_class);
    pos = appendStr(buf, pos, "\">");
    pos = writeDuration(buf, pos, dur);
    switch (style) {
        .filled => pos = appendStr(buf, pos, " (filled)"),
        .outside => pos = appendStr(buf, pos, " (outside hours)"),
        .normal => {},
    }
    pos = appendStr(buf, pos, "</div></div>");
    return pos;
}

/// Groups entries by date (assumes entries are already in chronological
/// append order, so same-date entries are contiguous) and walks the groups
/// most-recent-day-first. When "fill gaps" is on and a day's first entry
/// starts more than an hour into the workday, a synthetic leading row
/// carries over the last ticket worked before this day - shown in a
/// visually distinct "filled" style since it's inferred, not measured.
fn writeAnalyticsBody(buf: []u8, pos_start: usize, entries: []const Entry) usize {
    var pos = pos_start;
    pos = appendStr(buf, pos, "<div class=\"mtitle\">Time per Ticket</div>");

    if (entries.len == 0) {
        pos = appendStr(buf, pos, "<p class=\"sub\" style=\"text-align:center\">No entries yet.</p>");
        return pos;
    }

    pos = appendStr(buf, pos, "<div class=\"analytics-days\">");

    var end: usize = entries.len;
    while (end > 0) {
        const date = entries[end - 1].date;
        var start = end;
        while (start > 0 and std.mem.eql(u8, &entries[start - 1].date, &date)) : (start -= 1) {}
        const group = entries[start..end];
        const pd = parseDateStr(&date);

        var fill_start_ts: i64 = 0;
        var fill_dur: i64 = 0;
        var fill_text: []const u8 = "";
        var has_fill = false;
        if (fill_gaps and start > 0) {
            const day_start_ts = dayBoundaryTimestamp(pd.year, pd.month, pd.day, work_start_hour);
            const gap = group[0].timestamp - day_start_ts;
            if (gap > 3600) {
                const prev = entries[start - 1];
                fill_text = prev.text_buf[0..prev.text_len];
                fill_start_ts = day_start_ts;
                fill_dur = gap;
                has_fill = true;
            }
        }

        var day_total: i64 = if (has_fill) fill_dur else 0;
        var max_dur: i64 = if (has_fill) fill_dur else 1;
        for (group, 0..) |entry, gi| {
            const gd = groupEntryDuration(group, gi, entry, pd);
            day_total += gd.dur;
            if (gd.dur > max_dur) max_dur = gd.dur;
        }
        if (max_dur < 1) max_dur = 1;

        const dow = dayOfWeek(pd.year, pd.month, pd.day);

        pos = appendStr(buf, pos, "<div class=\"aday\"><div class=\"aday-hdr\"><span class=\"aday-title\">");
        pos = appendStr(buf, pos, weekday_names_full[dow]);
        pos = appendStr(buf, pos, ", ");
        pos = appendStr(buf, pos, month_names[pd.month - 1]);
        pos = appendStr(buf, pos, " ");
        pos = appendNum(buf, pos, pd.day);
        pos = appendStr(buf, pos, ", ");
        pos = appendNum(buf, pos, pd.year);
        pos = appendStr(buf, pos, "</span><span class=\"aday-total\">Total: ");
        pos = writeDuration(buf, pos, day_total);
        pos = appendStr(buf, pos, "</span></div><div class=\"analytics-list\">");

        if (has_fill) {
            pos = writeAnalyticsRow(buf, pos, fill_text, fill_start_ts, fill_dur, max_dur, .filled);
        }

        for (group, 0..) |entry, gi| {
            const gd = groupEntryDuration(group, gi, entry, pd);
            const text = entry.text_buf[0..entry.text_len];
            pos = writeAnalyticsRow(buf, pos, text, entry.timestamp, gd.dur, max_dur, gd.style);
        }

        pos = appendStr(buf, pos, "</div></div>");
        end = start;
    }

    pos = appendStr(buf, pos, "</div>");

    return pos;
}

/// Minimal, controlled JSON field readers for the small settings payload
/// this app generates itself client-side - not a general-purpose parser.
fn jsonFieldStart(payload: []const u8, field: []const u8) ?usize {
    var pattern_buf: [40]u8 = undefined;
    const pattern = std.fmt.bufPrint(&pattern_buf, "\"{s}\":", .{field}) catch return null;
    const idx = std.mem.indexOf(u8, payload, pattern) orelse return null;
    var i = idx + pattern.len;
    while (i < payload.len and payload[i] == ' ') : (i += 1) {}
    return i;
}

fn jsonUnsignedField(payload: []const u8, field: []const u8) ?u8 {
    const start = jsonFieldStart(payload, field) orelse return null;
    var i = start;
    while (i < payload.len and std.ascii.isDigit(payload[i])) : (i += 1) {}
    if (i == start) return null;
    return std.fmt.parseUnsigned(u8, payload[start..i], 10) catch null;
}

fn jsonBoolField(payload: []const u8, field: []const u8) ?bool {
    const start = jsonFieldStart(payload, field) orelse return null;
    if (std.mem.startsWith(u8, payload[start..], "true")) return true;
    if (std.mem.startsWith(u8, payload[start..], "false")) return false;
    return null;
}

/// Unescapes JSON string content (notably `\\` -> `\`), since JS's
/// JSON.stringify doubles backslashes - a Windows path like
/// "C:\Users\..." arrives here as "C:\\\\Users\\\\..." and must be
/// unescaped before use, not copied verbatim.
fn jsonStringField(payload: []const u8, field: []const u8, out: []u8) ?[]const u8 {
    const start = jsonFieldStart(payload, field) orelse return null;
    if (start >= payload.len or payload[start] != '"') return null;
    var i = start + 1;
    var out_pos: usize = 0;
    while (i < payload.len and payload[i] != '"' and out_pos < out.len) {
        if (payload[i] == '\\' and i + 1 < payload.len) {
            const esc = payload[i + 1];
            out[out_pos] = switch (esc) {
                '\\' => '\\',
                '"' => '"',
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '/' => '/',
                else => esc,
            };
            out_pos += 1;
            i += 2;
        } else {
            out[out_pos] = payload[i];
            out_pos += 1;
            i += 1;
        }
    }
    if (i >= payload.len or payload[i] != '"') return null;
    return out[0..out_pos];
}

fn appendStr(buf: []u8, pos: usize, s: []const u8) usize {
    const len = @min(s.len, buf.len -| pos);
    if (len > 0) @memcpy(buf[pos .. pos + len], s[0..len]);
    return pos + len;
}

fn appendNum(buf: []u8, pos: usize, n: u16) usize {
    var tmp: [5]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d}", .{n}) catch return pos;
    return appendStr(buf, pos, s);
}

// ~900 KB (entries + page buffer), so it lives in static memory rather
// than on main()'s stack.
var app_state: WorkLogApp = .{};

/// Held for the whole process lifetime; the OS releases it on exit.
var single_instance_mutex: ?w32.HANDLE = null;

/// Returns false if another Work Log is already running in this user
/// session. In that case its window is brought forward (unless this launch
/// came from Windows startup, where staying silent is the right call).
/// Two instances would each capture every hotkey press and overwrite each
/// other's saves to the shared data file.
fn acquireSingleInstance() bool {
    if (builtin.os.tag != .windows) return true;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("Local\\dev.native_sdk.work_log.single_instance");
    single_instance_mutex = w32.CreateMutexW(null, 0, name);
    if (single_instance_mutex == null) return true; // can't tell; don't block startup
    if (w32.GetLastError() != w32.ERROR_ALREADY_EXISTS) return true;

    if (!launchedFromStartup()) {
        if (findWorkLogWindow(false)) |hwnd| {
            _ = w32.ShowWindow(hwnd, if (w32.IsIconic(hwnd) != 0) w32.SW_RESTORE else w32.SW_SHOW);
            _ = w32.SetForegroundWindow(hwnd);
        }
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    initLogPath();
    if (!acquireSingleInstance()) {
        debugLog("=== Work Log already running; activated existing instance and exiting ===");
        return;
    }
    debugLog("=== Work Log starting ===");
    repairStaleStartupEntry();
    resetViewToToday();
    setStatus("Ready. Select text + your shortcut (default Ctrl+Alt+L) to store.");
    app_state.initDataPath();
    debugLogWithText("data path: ", app_state.dataPath());
    app_state.extractPortableAssets();
    app_state.loadSettings();
    app_state.loadFromFile();
    debugLog("loaded entries from file");
    app_state.rebuildHtml();
    debugLog("initial HTML built");

    try runner.runWithOptions(app_state.app(), .{
        .app_name = "work-log",
        .window_title = "Work Log",
        .bundle_id = "dev.native_sdk.work_log",
        .icon_path = "assets/icon.svg",
        .default_frame = native_sdk.geometry.RectF.init(0, 0, window_width, window_height),
        .restore_state = true,
        .bridge = app_state.bridge(),
        .builtin_bridge = .{ .enabled = true, .commands = &builtin_policies },
        .js_window_api = true,
        .security = .{
            .permissions = &app_permissions,
            .navigation = .{
                .allowed_origins = &bridge_origins,
                .external_links = external_link_policy,
            },
        },
    }, init);
}

/// The SDK only honours host-qualified wildcards (a bare "https://*"
/// matches nothing), so this stays narrow: only the project's GitHub pages,
/// opened by the update banner. Logged entry URLs (any host) are opened by
/// openUrlInBrowser after isOpenableUrl validation, so the WebView itself
/// can't navigate anywhere else.
const external_link_policy: native_sdk.security.ExternalLinkPolicy = .{
    .action = .open_system_browser,
    .allowed_urls = &.{update_check.release_page_prefix ++ "*"},
};

test "external link policy allows the release page and nothing else" {
    const allows = native_sdk.security.allowsExternalUrl;
    try std.testing.expect(allows(external_link_policy, update_check.release_page_url));
    try std.testing.expect(!allows(external_link_policy, "https://github.com/someone-else/repo"));
    try std.testing.expect(!allows(external_link_policy, "https://example.com/"));
}

test "today date string format" {
    const date = todayDateStr();
    try std.testing.expect(date[4] == '-');
    try std.testing.expect(date[7] == '-');
}

test "html generation" {
    var buf: [64 * 1024]u8 = undefined;
    const entries = [_]Entry{};
    const len = writeHtmlToBuffer(&buf, &entries);
    try std.testing.expect(len > 0);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "Work Log") != null);
}

test "addDays across month and leap-year boundaries" {
    const a = addDays(2026, 2, 28, 1);
    try std.testing.expectEqual(@as(u16, 2026), a.year);
    try std.testing.expectEqual(@as(u16, 3), a.month);
    try std.testing.expectEqual(@as(u16, 1), a.day);

    const b = addDays(2024, 2, 28, 1);
    try std.testing.expectEqual(@as(u16, 2024), b.year);
    try std.testing.expectEqual(@as(u16, 2), b.month);
    try std.testing.expectEqual(@as(u16, 29), b.day);

    const c = addDays(2025, 12, 31, 1);
    try std.testing.expectEqual(@as(u16, 2026), c.year);
    try std.testing.expectEqual(@as(u16, 1), c.month);
    try std.testing.expectEqual(@as(u16, 1), c.day);

    const d = addDays(2026, 1, 1, -1);
    try std.testing.expectEqual(@as(u16, 2025), d.year);
    try std.testing.expectEqual(@as(u16, 12), d.month);
    try std.testing.expectEqual(@as(u16, 31), d.day);
}

test "days-from-civil round trip" {
    const z = daysFromCivil(2026, 7, 10);
    const back = civilFromDays(z);
    try std.testing.expectEqual(@as(i32, 2026), back.year);
    try std.testing.expectEqual(@as(u16, 7), back.month);
    try std.testing.expectEqual(@as(u16, 10), back.day);
}

test "known weekday reference" {
    // 2024-01-01 was a Monday.
    try std.testing.expectEqual(@as(u16, 0), dayOfWeek(2024, 1, 1));
}

test "duration formatting" {
    var buf: [64]u8 = undefined;

    var len = writeDuration(&buf, 0, 45);
    try std.testing.expect(std.mem.eql(u8, buf[0..len], "<1m"));

    len = writeDuration(&buf, 0, 125);
    try std.testing.expect(std.mem.eql(u8, buf[0..len], "2m"));

    len = writeDuration(&buf, 0, 3900);
    try std.testing.expect(std.mem.eql(u8, buf[0..len], "1h 5m"));

    len = writeDuration(&buf, 0, 90000);
    try std.testing.expect(std.mem.eql(u8, buf[0..len], "1d 1h"));
}

test "analytics body renders without entries" {
    var buf: [8 * 1024]u8 = undefined;
    const entries = [_]Entry{};
    const len = writeAnalyticsBody(&buf, 0, &entries);
    try std.testing.expect(len > 0);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..len], "No entries yet") != null);
}

test "isValidHotkeyMods accepts any non-empty subset of the 4 modifier bits" {
    try std.testing.expect(isValidHotkeyMods(1));
    try std.testing.expect(isValidHotkeyMods(3));
    try std.testing.expect(isValidHotkeyMods(15));
    try std.testing.expect(!isValidHotkeyMods(0));
    try std.testing.expect(!isValidHotkeyMods(16));
}

test "isValidHotkeyKey accepts only A-Z and 0-9" {
    try std.testing.expect(isValidHotkeyKey('L'));
    try std.testing.expect(isValidHotkeyKey('A'));
    try std.testing.expect(isValidHotkeyKey('9'));
    try std.testing.expect(!isValidHotkeyKey('a'));
    try std.testing.expect(!isValidHotkeyKey(' '));
    try std.testing.expect(!isValidHotkeyKey(27)); // Escape
}

test "hotkeyMatches requires exactly the configured modifiers and key to be down" {
    const mods = hotkey_mod_ctrl | hotkey_mod_alt;
    // Ctrl+Alt+L combo, all three down -> matches
    try std.testing.expect(hotkeyMatches(mods, true, true, false, false, true));
    // key not down -> no match
    try std.testing.expect(!hotkeyMatches(mods, true, true, false, false, false));
    // a required modifier not down -> no match
    try std.testing.expect(!hotkeyMatches(mods, true, false, false, false, true));
    // extra modifier incidentally held is ignored (matches today's ctrl+alt+l-only check)
    try std.testing.expect(hotkeyMatches(mods, true, true, true, false, true));
}

test "hotkeyMatches with a single-modifier combo" {
    const mods = hotkey_mod_shift;
    try std.testing.expect(hotkeyMatches(mods, false, false, true, false, true));
    try std.testing.expect(!hotkeyMatches(mods, false, false, false, false, true));
}

fn testEntry(date: []const u8, text: []const u8) Entry {
    var e: Entry = undefined;
    @memcpy(&e.date, date[0..10]);
    e.timestamp = 0;
    @memcpy(e.text_buf[0..text.len], text);
    e.text_len = text.len;
    return e;
}

test "findEntryByKey resolves the n-th entry of a given date" {
    const entries = [_]Entry{
        testEntry("2026-12-14", "a"),
        testEntry("2026-12-15", "b"),
        testEntry("2026-12-14", "c"),
    };
    try std.testing.expectEqual(@as(?usize, 0), findEntryByKey(&entries, "2026-12-14-idx-0"));
    try std.testing.expectEqual(@as(?usize, 2), findEntryByKey(&entries, "2026-12-14-idx-1"));
    try std.testing.expectEqual(@as(?usize, 1), findEntryByKey(&entries, "2026-12-15-idx-0"));
    try std.testing.expectEqual(@as(?usize, null), findEntryByKey(&entries, "2026-12-14-idx-2"));
    try std.testing.expectEqual(@as(?usize, null), findEntryByKey(&entries, "2026-12-14-idx-"));
    try std.testing.expectEqual(@as(?usize, null), findEntryByKey(&entries, "2026-12-14-idx-x"));
    try std.testing.expectEqual(@as(?usize, null), findEntryByKey(&entries, "bad"));
}

test "entry rows carry a copy button addressing the full entry" {
    var buf: [4096]u8 = undefined;
    const long_url = "https://jira.example.com/browse/PROJ-12345?focusedCommentId=1";
    const len = writeEntryRow(&buf, 0, "2026-12-14", 3, long_url);
    const html = buf[0..len];
    try std.testing.expect(std.mem.indexOf(u8, html, "copyEntry(this,'2026-12-14',3)") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "delEntry('2026-12-14',3)") != null);
    // Full text is kept in the tooltip even though the label is trimmed.
    try std.testing.expect(std.mem.indexOf(u8, html, "PROJ-12345?focusedCommentId=1</div>") != null);
}

test "utf8ToUtf16 handles ASCII, accents, and astral characters" {
    var out: [16]u16 = undefined;
    const n1 = utf8ToUtf16(&out, "a/b", false);
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'a', '/', 'b' }, out[0..n1]);
    const n2 = utf8ToUtf16(&out, "Jos\xc3\xa9", false); // José
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'J', 'o', 's', 0xE9 }, out[0..n2]);
    const n3 = utf8ToUtf16(&out, "\xf0\x9f\x98\x80", false); // U+1F600
    try std.testing.expectEqualSlices(u16, &[_]u16{ 0xD83D, 0xDE00 }, out[0..n3]);
    const n4 = utf8ToUtf16(&out, "x\xffy", false); // invalid byte -> U+FFFD
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'x', 0xFFFD, 'y' }, out[0..n4]);
}

test "utf8ToUtf16 with crlf turns bare LF into CR LF but leaves CR LF alone" {
    var out: [16]u16 = undefined;
    const n1 = utf8ToUtf16(&out, "a\nb", true);
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'a', '\r', '\n', 'b' }, out[0..n1]);
    const n2 = utf8ToUtf16(&out, "a\r\nb", true);
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'a', '\r', '\n', 'b' }, out[0..n2]);
    const n3 = utf8ToUtf16(&out, "\n", true);
    try std.testing.expectEqualSlices(u16, &[_]u16{ '\r', '\n' }, out[0..n3]);
}

test "buildStartupCommand quotes the exe path and appends the flag" {
    var out: [128]u16 = undefined;
    const exe = std.unicode.utf8ToUtf16LeStringLiteral("C:\\My Tools\\work-log.exe");
    const cmd = buildStartupCommand(&out, exe).?;
    const expected = std.unicode.utf8ToUtf16LeStringLiteral("\"C:\\My Tools\\work-log.exe\" --startup");
    try std.testing.expectEqualSlices(u16, expected, cmd);
    try std.testing.expectEqual(@as(u16, 0), out[cmd.len]);
    var tiny: [8]u16 = undefined;
    try std.testing.expect(buildStartupCommand(&tiny, exe) == null);
}

test "commandLineHasStartupFlag only matches a standalone argument" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(commandLineHasStartupFlag(L("\"C:\\x\\work-log.exe\" --startup")));
    try std.testing.expect(commandLineHasStartupFlag(L("work-log.exe --startup --other")));
    try std.testing.expect(!commandLineHasStartupFlag(L("\"C:\\x\\work-log.exe\"")));
    try std.testing.expect(!commandLineHasStartupFlag(L("\"C:\\--startup\\work-log.exe\"")));
    try std.testing.expect(!commandLineHasStartupFlag(L("work-log.exe --startupx")));
}

test "utf16ToUtf8 combines surrogate pairs and never splits a character" {
    var out: [16]u8 = undefined;
    // "a" + U+1F600 (surrogate pair) + "b"
    const n = utf16ToUtf8(&out, &[_]u16{ 'a', 0xD83D, 0xDE00, 'b' });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 'a', 0xF0, 0x9F, 0x98, 0x80, 'b' }, out[0..n]);
    // lone high surrogate -> U+FFFD
    const n2 = utf16ToUtf8(&out, &[_]u16{ 0xD83D, 'x' });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xEF, 0xBF, 0xBD, 'x' }, out[0..n2]);
    // a 3-byte char that doesn't fit in the remaining 2 bytes is dropped whole
    var small: [3]u8 = undefined;
    const n3 = utf16ToUtf8(&small, &[_]u16{ 'a', 0x20AC });
    try std.testing.expectEqualSlices(u8, "a", small[0..n3]);
}

test "parseStartupCommandPath handles quoted and unquoted commands" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expectEqualSlices(u16, L("C:/My Tools/work-log.exe"), parseStartupCommandPath(L("\"C:/My Tools/work-log.exe\" --startup")).?);
    try std.testing.expectEqualSlices(u16, L("C:/x/work-log.exe"), parseStartupCommandPath(L("C:/x/work-log.exe --startup")).?);
    try std.testing.expect(parseStartupCommandPath(L("\"unterminated")) == null);
    try std.testing.expect(parseStartupCommandPath(L("")) == null);
}

test "isOpenableUrl accepts only single http(s) URLs" {
    try std.testing.expect(isOpenableUrl("https://jira.example.com/browse/PROJ-1"));
    try std.testing.expect(isOpenableUrl("http://intranet/page"));
    try std.testing.expect(!isOpenableUrl("PROJ-1 fix login"));
    try std.testing.expect(!isOpenableUrl("https://a.com/x see notes"));
    try std.testing.expect(!isOpenableUrl("https://"));
    try std.testing.expect(!isOpenableUrl("javascript:alert(1)"));
    try std.testing.expect(!isOpenableUrl("file:///C:/secret.txt"));
}

test "URL entries render a clickable label; plain text does not" {
    var buf: [4096]u8 = undefined;
    const n1 = writeEntryRow(&buf, 0, "2026-12-14", 0, "https://jira.example.com/browse/PROJ-1");
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n1], "openEntry('2026-12-14',0)") != null);
    const n2 = writeEntryRow(&buf, 0, "2026-12-14", 1, "standup notes");
    try std.testing.expect(std.mem.indexOf(u8, buf[0..n2], "openEntry(") == null);
}

test "an overflowing view renders a notice instead of truncated markup" {
    view_mode = .day;
    var entries: [3]Entry = undefined;
    const today = todayDateStr();
    for (&entries) |*e| e.* = testEntry(&today, "https://jira.example.com/browse/PROJ-12345");
    const pd = parseDateStr(&today);
    view_year = @intCast(pd.year);
    view_month = pd.month;
    view_day = pd.day;
    var tiny: [600]u8 = undefined;
    const n = writeViewBodyChecked(&tiny, 0, &entries);
    try std.testing.expect(n < tiny.len);
    try std.testing.expect(std.mem.indexOf(u8, tiny[0..n], "Too many entries") != null);
    var big: [16 * 1024]u8 = undefined;
    const n2 = writeViewBodyChecked(&big, 0, &entries);
    try std.testing.expect(std.mem.indexOf(u8, big[0..n2], "Too many entries") == null);
}

test {
    // Pull in update_check.zig's own tests.
    _ = update_check;
}

test "bridge JSON exposes update state for the banner" {
    update_ui_state = .available;
    @memcpy(update_latest_buf[0..5], "0.4.0");
    update_latest_len = 5;
    defer {
        update_ui_state = .idle;
        update_latest_len = 0;
    }
    var out: [64 * 1024]u8 = undefined;
    app_state.entry_count = 0;
    const json = app_state.renderCurrentViewJson(&out);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"update_state\":\"available\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"update_latest\":\"0.4.0\"") != null);
}
