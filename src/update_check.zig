//! Background check for a newer Work Log release on GitHub.
//!
//! Notify-only by design: this module never downloads or runs anything.
//! It asks the GitHub Releases API for the latest release's tag, compares
//! it with the running version, and reports the result. The UI then lets
//! the user open the release page in their browser.
//!
//! The HTTP request runs on a short-lived background thread so a slow or
//! blocked network never freezes the window. The UI thread picks up the
//! result by calling `poll()` (from its existing 150 ms timer).
//!
//! WinHTTP is used (rather than std.http) because it honours the system
//! proxy configuration and the Windows certificate store, which matters on
//! corporate networks with proxies or TLS inspection.

const std = @import("std");
const builtin = @import("builtin");

pub const repo_owner = "gonzalo-s";
pub const repo_name = "work-log";
/// Everything under this prefix is the project's own GitHub pages; the
/// WebView's external-link allowlist is scoped to it.
pub const release_page_prefix = "https://github.com/" ++ repo_owner ++ "/" ++ repo_name ++ "/";
pub const release_page_url = release_page_prefix ++ "releases/latest";
const api_host = "api.github.com";
const api_path = "/repos/" ++ repo_owner ++ "/" ++ repo_name ++ "/releases/latest";

pub const Outcome = enum(u8) {
    /// No check has completed (or the last result was already consumed).
    idle,
    checking,
    up_to_date,
    available,
    failed,
};

pub const Result = struct {
    outcome: Outcome,
    /// Latest released version (without a leading "v"); empty on failure.
    latest: []const u8,
    /// True if the user explicitly asked for this check.
    manual: bool,
};

// ---- Shared state between the worker thread and the UI thread ---------
//
// `state` is the only synchronisation point: the worker writes
// `latest_buf`/`latest_len` and *then* publishes the outcome with a release
// store; the UI thread acquire-loads it before reading them.

var state = std.atomic.Value(u8).init(@intFromEnum(Outcome.idle));
var manual_flag = std.atomic.Value(bool).init(false);
var latest_buf: [32]u8 = undefined;
var latest_len: usize = 0;
var current_version_buf: [32]u8 = undefined;
var current_version_len: usize = 0;

/// Starts a check in the background. Returns false if one is already
/// running (the caller can just wait for its result).
pub fn start(current_version: []const u8, manual: bool) bool {
    const prev = state.cmpxchgStrong(
        @intFromEnum(Outcome.idle),
        @intFromEnum(Outcome.checking),
        .acq_rel,
        .acquire,
    );
    if (prev) |p| {
        // A finished-but-unconsumed result can be replaced by a new check.
        if (p == @intFromEnum(Outcome.checking)) {
            if (manual) manual_flag.store(true, .release);
            return false;
        }
        state.store(@intFromEnum(Outcome.checking), .release);
    }
    manual_flag.store(manual, .release);

    const len = @min(current_version.len, current_version_buf.len);
    @memcpy(current_version_buf[0..len], current_version[0..len]);
    current_version_len = len;

    const thread = std.Thread.spawn(.{}, worker, .{}) catch {
        latest_len = 0;
        state.store(@intFromEnum(Outcome.failed), .release);
        return true;
    };
    thread.detach();
    return true;
}

/// True while a check is in flight.
pub fn isChecking() bool {
    return state.load(.acquire) == @intFromEnum(Outcome.checking);
}

/// Returns a finished check's result exactly once, then resets to idle.
/// Call only from the UI thread. The returned `latest` slice stays valid
/// until the next call to `start`.
pub fn poll() ?Result {
    const s: Outcome = @enumFromInt(state.load(.acquire));
    switch (s) {
        .idle, .checking => return null,
        .up_to_date, .available, .failed => {},
    }
    const result: Result = .{
        .outcome = s,
        .latest = latest_buf[0..latest_len],
        .manual = manual_flag.load(.acquire),
    };
    state.store(@intFromEnum(Outcome.idle), .release);
    return result;
}

fn worker() void {
    const outcome = runCheck();
    state.store(@intFromEnum(outcome), .release);
}

fn runCheck() Outcome {
    latest_len = 0;
    const allocator = std.heap.page_allocator;
    // The release JSON includes the release notes; tag_name is near the
    // top, so a bounded read is enough even for long notes.
    const body_buf = allocator.alloc(u8, 256 * 1024) catch return .failed;
    defer allocator.free(body_buf);

    const body = fetchLatestReleaseJson(body_buf) orelse return .failed;
    var tag_buf: [64]u8 = undefined;
    const tag = extractTagName(body, &tag_buf) orelse return .failed;
    const latest = stripVersionPrefix(tag);
    if (parseVersion(latest) == null) return .failed;

    const n = @min(latest.len, latest_buf.len);
    @memcpy(latest_buf[0..n], latest[0..n]);
    latest_len = n;

    const current = current_version_buf[0..current_version_len];
    return if (isNewer(latest, current)) .available else .up_to_date;
}

// ---- Pure helpers (unit-tested) ---------------------------------------

pub const Version = struct { major: u32, minor: u32, patch: u32 };

fn stripVersionPrefix(s: []const u8) []const u8 {
    if (s.len > 0 and (s[0] == 'v' or s[0] == 'V')) return s[1..];
    return s;
}

/// Parses "1.2.3", "v1.2.3", "1.2" or "1.2.3-beta"/"1.2.3+build" (the
/// suffix is ignored). Returns null for anything else.
pub fn parseVersion(text: []const u8) ?Version {
    const s = stripVersionPrefix(text);
    const core_end = std.mem.indexOfAny(u8, s, "-+") orelse s.len;
    var it = std.mem.splitScalar(u8, s[0..core_end], '.');
    var parts: [3]u32 = .{ 0, 0, 0 };
    var count: usize = 0;
    while (it.next()) |part| {
        if (count == 3 or part.len == 0) return null;
        parts[count] = std.fmt.parseUnsigned(u32, part, 10) catch return null;
        count += 1;
    }
    if (count < 2) return null;
    return .{ .major = parts[0], .minor = parts[1], .patch = parts[2] };
}

/// True if `latest` is a strictly higher version than `current`. Anything
/// unparseable counts as "not newer", so a bad tag never nags the user.
pub fn isNewer(latest: []const u8, current: []const u8) bool {
    const l = parseVersion(latest) orelse return false;
    const c = parseVersion(current) orelse return false;
    if (l.major != c.major) return l.major > c.major;
    if (l.minor != c.minor) return l.minor > c.minor;
    return l.patch > c.patch;
}

/// Pulls the top-level "tag_name" string out of a GitHub release JSON.
/// Only plain version-like tags are accepted (no escapes or odd chars).
pub fn extractTagName(json: []const u8, out: []u8) ?[]const u8 {
    const key = "\"tag_name\"";
    const at = std.mem.indexOf(u8, json, key) orelse return null;
    var i = at + key.len;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t' or json[i] == '\n' or json[i] == '\r')) i += 1;
    if (i >= json.len or json[i] != ':') return null;
    i += 1;
    while (i < json.len and (json[i] == ' ' or json[i] == '\t' or json[i] == '\n' or json[i] == '\r')) i += 1;
    if (i >= json.len or json[i] != '"') return null;
    i += 1;
    const start_i = i;
    while (i < json.len and json[i] != '"') : (i += 1) {
        const c = json[i];
        const ok = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '.' or c == '-' or c == '+';
        if (!ok) return null;
    }
    if (i >= json.len) return null;
    const tag = json[start_i..i];
    if (tag.len == 0 or tag.len > out.len) return null;
    @memcpy(out[0..tag.len], tag);
    return out[0..tag.len];
}

// ---- WinHTTP ----------------------------------------------------------

const winhttp = struct {
    const HINTERNET = *anyopaque;
    const BOOL = c_int;
    const DWORD = u32;
    const WINAPI = std.builtin.CallingConvention.winapi;

    const ACCESS_TYPE_DEFAULT_PROXY: DWORD = 0;
    const ACCESS_TYPE_AUTOMATIC_PROXY: DWORD = 4; // Windows 8.1+
    const FLAG_SECURE: DWORD = 0x00800000;
    const QUERY_STATUS_CODE: DWORD = 19;
    const QUERY_FLAG_NUMBER: DWORD = 0x20000000;

    extern "winhttp" fn WinHttpOpen(pszAgentW: [*:0]const u16, dwAccessType: DWORD, pszProxyW: ?[*:0]const u16, pszProxyBypassW: ?[*:0]const u16, dwFlags: DWORD) callconv(WINAPI) ?HINTERNET;
    extern "winhttp" fn WinHttpSetTimeouts(hInternet: HINTERNET, nResolveTimeout: c_int, nConnectTimeout: c_int, nSendTimeout: c_int, nReceiveTimeout: c_int) callconv(WINAPI) BOOL;
    extern "winhttp" fn WinHttpConnect(hSession: HINTERNET, pswzServerName: [*:0]const u16, nServerPort: u16, dwReserved: DWORD) callconv(WINAPI) ?HINTERNET;
    extern "winhttp" fn WinHttpOpenRequest(hConnect: HINTERNET, pwszVerb: [*:0]const u16, pwszObjectName: [*:0]const u16, pwszVersion: ?[*:0]const u16, pwszReferrer: ?[*:0]const u16, ppwszAcceptTypes: ?*const ?[*:0]const u16, dwFlags: DWORD) callconv(WINAPI) ?HINTERNET;
    extern "winhttp" fn WinHttpSendRequest(hRequest: HINTERNET, lpszHeaders: ?[*]const u16, dwHeadersLength: DWORD, lpOptional: ?*anyopaque, dwOptionalLength: DWORD, dwTotalLength: DWORD, dwContext: usize) callconv(WINAPI) BOOL;
    extern "winhttp" fn WinHttpReceiveResponse(hRequest: HINTERNET, lpReserved: ?*anyopaque) callconv(WINAPI) BOOL;
    extern "winhttp" fn WinHttpQueryHeaders(hRequest: HINTERNET, dwInfoLevel: DWORD, pwszName: ?[*:0]const u16, lpBuffer: ?*anyopaque, lpdwBufferLength: *DWORD, lpdwIndex: ?*DWORD) callconv(WINAPI) BOOL;
    extern "winhttp" fn WinHttpReadData(hRequest: HINTERNET, lpBuffer: [*]u8, dwNumberOfBytesToRead: DWORD, lpdwNumberOfBytesRead: *DWORD) callconv(WINAPI) BOOL;
    extern "winhttp" fn WinHttpCloseHandle(hInternet: HINTERNET) callconv(WINAPI) BOOL;
};

/// GETs the latest-release JSON into `buf`. Returns the body, or null on
/// any network/HTTP error (including 404 when no release exists yet).
fn fetchLatestReleaseJson(buf: []u8) ?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;

    // Generic client identifier only - no user or machine details.
    const agent = L("WorkLog-UpdateCheck");
    const session = winhttp.WinHttpOpen(agent, winhttp.ACCESS_TYPE_AUTOMATIC_PROXY, null, null, 0) orelse
        winhttp.WinHttpOpen(agent, winhttp.ACCESS_TYPE_DEFAULT_PROXY, null, null, 0) orelse return null;
    defer _ = winhttp.WinHttpCloseHandle(session);
    _ = winhttp.WinHttpSetTimeouts(session, 10_000, 10_000, 10_000, 15_000);

    const connect = winhttp.WinHttpConnect(session, L(api_host), 443, 0) orelse return null;
    defer _ = winhttp.WinHttpCloseHandle(connect);

    const request = winhttp.WinHttpOpenRequest(connect, L("GET"), L(api_path), null, null, null, winhttp.FLAG_SECURE) orelse return null;
    defer _ = winhttp.WinHttpCloseHandle(request);

    const headers = L("Accept: application/vnd.github+json\r\nX-GitHub-Api-Version: 2022-11-28\r\n");
    if (winhttp.WinHttpSendRequest(request, headers, @intCast(headers.len), null, 0, 0, 0) == 0) return null;
    if (winhttp.WinHttpReceiveResponse(request, null) == 0) return null;

    var status: u32 = 0;
    var status_size: u32 = @sizeOf(u32);
    if (winhttp.WinHttpQueryHeaders(request, winhttp.QUERY_STATUS_CODE | winhttp.QUERY_FLAG_NUMBER, null, &status, &status_size, null) == 0) return null;
    if (status != 200) return null;

    var total: usize = 0;
    while (total < buf.len) {
        var got: u32 = 0;
        const want: u32 = @intCast(@min(buf.len - total, 64 * 1024));
        if (winhttp.WinHttpReadData(request, buf[total..].ptr, want, &got) == 0) return null;
        if (got == 0) break;
        total += got;
    }
    return buf[0..total];
}

// ---- Tests --------------------------------------------------------------

test "parseVersion accepts common tag formats" {
    try std.testing.expectEqual(Version{ .major = 0, .minor = 3, .patch = 0 }, parseVersion("0.3.0").?);
    try std.testing.expectEqual(Version{ .major = 1, .minor = 2, .patch = 3 }, parseVersion("v1.2.3").?);
    try std.testing.expectEqual(Version{ .major = 1, .minor = 2, .patch = 0 }, parseVersion("1.2").?);
    try std.testing.expectEqual(Version{ .major = 1, .minor = 2, .patch = 3 }, parseVersion("1.2.3-beta.1").?);
    try std.testing.expect(parseVersion("latest") == null);
    try std.testing.expect(parseVersion("1") == null);
    try std.testing.expect(parseVersion("1.2.3.4") == null);
    try std.testing.expect(parseVersion("1..2") == null);
    try std.testing.expect(parseVersion("") == null);
}

test "isNewer compares numerically, not lexically" {
    try std.testing.expect(isNewer("0.4.0", "0.3.0"));
    try std.testing.expect(isNewer("v0.10.0", "0.9.9"));
    try std.testing.expect(isNewer("1.0.0", "0.99.99"));
    try std.testing.expect(isNewer("0.3.1", "0.3.0"));
    try std.testing.expect(!isNewer("0.3.0", "0.3.0"));
    try std.testing.expect(!isNewer("0.2.9", "0.3.0"));
    try std.testing.expect(!isNewer("garbage", "0.3.0"));
}

test "extractTagName reads the tag and rejects unexpected content" {
    var out: [64]u8 = undefined;
    const sample =
        \\{"url":"https://api.github.com/x","tag_name": "v0.4.0","name":"Work Log 0.4.0","body":"notes"}
    ;
    try std.testing.expectEqualStrings("v0.4.0", extractTagName(sample, &out).?);
    try std.testing.expect(extractTagName("{\"name\":\"x\"}", &out) == null);
    try std.testing.expect(extractTagName("{\"tag_name\":\"v1<script>\"}", &out) == null);
    try std.testing.expect(extractTagName("{\"tag_name\":\"v1.0", &out) == null);
    try std.testing.expect(extractTagName("{\"tag_name\":42}", &out) == null);
}

test "poll reports a result once and then goes idle" {
    @memcpy(latest_buf[0..5], "0.4.0");
    latest_len = 5;
    manual_flag.store(true, .release);
    state.store(@intFromEnum(Outcome.available), .release);
    const r = poll().?;
    try std.testing.expectEqual(Outcome.available, r.outcome);
    try std.testing.expectEqualStrings("0.4.0", r.latest);
    try std.testing.expect(r.manual);
    try std.testing.expect(poll() == null);
}
