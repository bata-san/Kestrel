const std = @import("std");
const file = @import("file.zig");
const library = @import("library.zig");

const HINTERNET = ?*anyopaque;

const WINHTTP_ACCESS_TYPE_DEFAULT_PROXY: u32 = 0;
const WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY: u32 = 4;
const WINHTTP_FLAG_SECURE: u32 = 0x00800000;
const WINHTTP_OPTION_REDIRECT_POLICY: u32 = 88;
const WINHTTP_OPTION_REDIRECT_POLICY_ALWAYS: u32 = 2;
const WINHTTP_QUERY_CONTENT_LENGTH: u32 = 5;
const WINHTTP_QUERY_STATUS_CODE: u32 = 19;
const WINHTTP_QUERY_FLAG_NUMBER: u32 = 0x20000000;
const WINHTTP_ADDREQ_FLAG_ADD: u32 = 0x20000000;
const WINHTTP_ADDREQ_FLAG_REPLACE: u32 = 0x80000000;

const FnWinHttpOpen = *const fn ([*:0]const u16, u32, ?[*:0]const u16, ?[*:0]const u16, u32) callconv(.winapi) HINTERNET;
const FnWinHttpSetTimeouts = *const fn (HINTERNET, i32, i32, i32, i32) callconv(.winapi) i32;
const FnWinHttpConnect = *const fn (HINTERNET, [*:0]const u16, u16, u32) callconv(.winapi) HINTERNET;
const FnWinHttpOpenRequest = *const fn (HINTERNET, [*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, ?*const ?[*:0]const u16, u32) callconv(.winapi) HINTERNET;
const FnWinHttpSetOption = *const fn (HINTERNET, u32, *const anyopaque, u32) callconv(.winapi) i32;
const FnWinHttpAddRequestHeaders = *const fn (HINTERNET, [*:0]const u16, u32, u32) callconv(.winapi) i32;
const FnWinHttpSendRequest = *const fn (HINTERNET, ?[*:0]const u16, u32, ?*const anyopaque, u32, u32, usize) callconv(.winapi) i32;
const FnWinHttpReceiveResponse = *const fn (HINTERNET, ?*anyopaque) callconv(.winapi) i32;
const FnWinHttpQueryHeaders = *const fn (HINTERNET, u32, ?[*:0]const u16, *anyopaque, *u32, ?*u32) callconv(.winapi) i32;
const FnWinHttpQueryDataAvailable = *const fn (HINTERNET, *u32) callconv(.winapi) i32;
const FnWinHttpReadData = *const fn (HINTERNET, [*]u8, u32, *u32) callconv(.winapi) i32;
const FnWinHttpCloseHandle = *const fn (HINTERNET) callconv(.winapi) i32;

const WinHttpApi = struct {
    dll: library.Library,
    open: FnWinHttpOpen,
    set_timeouts: FnWinHttpSetTimeouts,
    connect: FnWinHttpConnect,
    open_request: FnWinHttpOpenRequest,
    set_option: FnWinHttpSetOption,
    add_headers: FnWinHttpAddRequestHeaders,
    send_request: FnWinHttpSendRequest,
    receive_response: FnWinHttpReceiveResponse,
    query_headers: FnWinHttpQueryHeaders,
    query_data_available: FnWinHttpQueryDataAvailable,
    read_data: FnWinHttpReadData,
    close_handle: FnWinHttpCloseHandle,

    fn load() !WinHttpApi {
        const dll = try library.Library.openSystem("winhttp.dll");
        errdefer dll.close();
        return .{
            .dll = dll,
            .open = @ptrCast(dll.symbol("WinHttpOpen") orelse return error.WinHttpUnavailable),
            .set_timeouts = @ptrCast(dll.symbol("WinHttpSetTimeouts") orelse return error.WinHttpUnavailable),
            .connect = @ptrCast(dll.symbol("WinHttpConnect") orelse return error.WinHttpUnavailable),
            .open_request = @ptrCast(dll.symbol("WinHttpOpenRequest") orelse return error.WinHttpUnavailable),
            .set_option = @ptrCast(dll.symbol("WinHttpSetOption") orelse return error.WinHttpUnavailable),
            .add_headers = @ptrCast(dll.symbol("WinHttpAddRequestHeaders") orelse return error.WinHttpUnavailable),
            .send_request = @ptrCast(dll.symbol("WinHttpSendRequest") orelse return error.WinHttpUnavailable),
            .receive_response = @ptrCast(dll.symbol("WinHttpReceiveResponse") orelse return error.WinHttpUnavailable),
            .query_headers = @ptrCast(dll.symbol("WinHttpQueryHeaders") orelse return error.WinHttpUnavailable),
            .query_data_available = @ptrCast(dll.symbol("WinHttpQueryDataAvailable") orelse return error.WinHttpUnavailable),
            .read_data = @ptrCast(dll.symbol("WinHttpReadData") orelse return error.WinHttpUnavailable),
            .close_handle = @ptrCast(dll.symbol("WinHttpCloseHandle") orelse return error.WinHttpUnavailable),
        };
    }

    fn deinit(self: WinHttpApi) void {
        self.dll.close();
    }
};

pub const ParsedUrl = struct {
    host: []const u8,
    port: u16,
    path: []const u8,
};

/// Parse a strict HTTPS URL (`https://host[:port][/path[?query]]`). Rejects non-HTTPS schemes.
pub fn parseHttpsUrl(url: []const u8) !ParsedUrl {
    const prefix = "https://";
    if (!std.mem.startsWith(u8, url, prefix)) return error.HttpsRequired;
    const rest = url[prefix.len..];
    if (rest.len == 0) return error.InvalidUrl;
    const slash = std.mem.findScalar(u8, rest, '/');
    const authority = if (slash) |idx| rest[0..idx] else rest;
    const path = if (slash) |idx| rest[idx..] else "/";
    if (authority.len == 0) return error.InvalidUrl;

    var host = authority;
    var port: u16 = 443;
    if (std.mem.findScalarLast(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = std.fmt.parseUnsigned(u16, authority[colon + 1 ..], 10) catch return error.InvalidUrl;
    }
    if (host.len == 0) return error.InvalidUrl;
    return .{ .host = host, .port = port, .path = path };
}

pub const Response = struct {
    status_code: u32,
    body: []const u8,
};

pub const Progress = struct {
    percent: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    bytes_downloaded: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    total_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

pub const DownloadResult = struct {
    status_code: u32,
    bytes: u64,
    sha256_hex: [64]u8,
};

fn toUtf16Z(input: []const u8, buf: []u16) ![:0]const u16 {
    if (input.len + 1 > buf.len) return error.NameTooLong;
    const len = try std.unicode.wtf8ToWtf16Le(buf[0 .. buf.len - 1], input);
    buf[len] = 0;
    return buf[0..len :0];
}

const RequestHandle = struct {
    api: WinHttpApi,
    session: HINTERNET,
    connection: HINTERNET,
    request: HINTERNET,
    status_code: u32,
    content_length: u64,

    fn open(url: []const u8, user_agent: []const u8, accept: ?[]const u8, timeout_ms: u32) !RequestHandle {
        const parsed = try parseHttpsUrl(url);
        const api = try WinHttpApi.load();
        errdefer api.deinit();

        var ua_buf: [256]u16 = undefined;
        const ua_w = try toUtf16Z(user_agent, &ua_buf);
        const session = api.open(ua_w, WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, null, null, 0) orelse
            api.open(ua_w, WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, null, null, 0) orelse
            return error.HttpSessionFailed;
        errdefer _ = api.close_handle(session);

        const t_ms: i32 = @intCast(@min(timeout_ms, 600_000));
        _ = api.set_timeouts(session, t_ms, t_ms, t_ms, t_ms);

        var host_buf: [512]u16 = undefined;
        const host_w = try toUtf16Z(parsed.host, &host_buf);
        const connection = api.connect(session, host_w, parsed.port, 0) orelse return error.HttpConnectFailed;
        errdefer _ = api.close_handle(connection);

        var path_buf: [2048]u16 = undefined;
        const path_w = try toUtf16Z(parsed.path, &path_buf);
        const verb_w = std.unicode.utf8ToUtf16LeStringLiteral("GET");
        const request = api.open_request(connection, verb_w, path_w, null, null, null, WINHTTP_FLAG_SECURE) orelse
            return error.HttpRequestFailed;
        errdefer _ = api.close_handle(request);

        var redirect_policy: u32 = WINHTTP_OPTION_REDIRECT_POLICY_ALWAYS;
        _ = api.set_option(request, WINHTTP_OPTION_REDIRECT_POLICY, &redirect_policy, @sizeOf(u32));

        if (accept) |accept_header| {
            var hdr_ascii: [256]u8 = undefined;
            const hdr_slice = try std.fmt.bufPrint(&hdr_ascii, "Accept: {s}\r\n", .{accept_header});
            var hdr_w_buf: [256]u16 = undefined;
            const hdr_w = try toUtf16Z(hdr_slice, &hdr_w_buf);
            _ = api.add_headers(request, hdr_w, @intCast(hdr_w.len), WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE);
        }

        if (api.send_request(request, null, 0, null, 0, 0, 0) == 0) return error.HttpSendFailed;
        if (api.receive_response(request, null) == 0) return error.HttpReceiveFailed;

        var status_code: u32 = 0;
        var status_size: u32 = @sizeOf(u32);
        if (api.query_headers(request, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER, null, &status_code, &status_size, null) == 0)
            return error.HttpHeaderQueryFailed;

        var content_length_u32: u32 = 0;
        var len_size: u32 = @sizeOf(u32);
        const has_len = api.query_headers(request, WINHTTP_QUERY_CONTENT_LENGTH | WINHTTP_QUERY_FLAG_NUMBER, null, &content_length_u32, &len_size, null) != 0;

        return .{
            .api = api,
            .session = session,
            .connection = connection,
            .request = request,
            .status_code = status_code,
            .content_length = if (has_len) content_length_u32 else 0,
        };
    }

    fn close(self: RequestHandle) void {
        _ = self.api.close_handle(self.request);
        _ = self.api.close_handle(self.connection);
        _ = self.api.close_handle(self.session);
        self.api.deinit();
    }
};

/// Perform an HTTPS GET request into a caller-owned buffer (zero heap allocation).
pub fn getBytes(url: []const u8, user_agent: []const u8, accept: ?[]const u8, out: []u8, timeout_ms: u32) !Response {
    const req = try RequestHandle.open(url, user_agent, accept, timeout_ms);
    defer req.close();

    var total: usize = 0;
    while (true) {
        var avail: u32 = 0;
        if (req.api.query_data_available(req.request, &avail) == 0) return error.HttpReadFailed;
        if (avail == 0) break;
        if (total >= out.len) return error.ResponseTooLarge;
        const to_read: u32 = @intCast(@min(@as(usize, avail), out.len - total));
        var read_now: u32 = 0;
        if (req.api.read_data(req.request, out[total..].ptr, to_read, &read_now) == 0) return error.HttpReadFailed;
        if (read_now == 0) break;
        total += read_now;
    }
    return .{ .status_code = req.status_code, .body = out[0..total] };
}

/// Stream an HTTPS GET response directly to a file while computing its SHA-256 digest on the fly.
pub fn downloadToFile(
    url: []const u8,
    user_agent: []const u8,
    dst_path: []const u8,
    timeout_ms: u32,
    progress: ?*Progress,
) !DownloadResult {
    const req = try RequestHandle.open(url, user_agent, "application/octet-stream", timeout_ms);
    defer req.close();

    if (req.status_code != 200) {
        return .{ .status_code = req.status_code, .bytes = 0, .sha256_hex = @splat('0') };
    }
    if (progress) |p| {
        p.total_bytes.store(req.content_length, .release);
        p.bytes_downloaded.store(0, .release);
        p.percent.store(0, .release);
    }

    const out_file = try file.File.create(dst_path);
    defer out_file.close();

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [65536]u8 = undefined;
    var total: u64 = 0;

    while (true) {
        var avail: u32 = 0;
        if (req.api.query_data_available(req.request, &avail) == 0) return error.HttpReadFailed;
        if (avail == 0) break;
        const to_read: u32 = @intCast(@min(@as(usize, avail), chunk.len));
        var read_now: u32 = 0;
        if (req.api.read_data(req.request, &chunk, to_read, &read_now) == 0) return error.HttpReadFailed;
        if (read_now == 0) break;

        const slice = chunk[0..read_now];
        try out_file.writeAll(slice);
        hasher.update(slice);
        total += read_now;

        if (progress) |p| {
            p.bytes_downloaded.store(total, .release);
            if (req.content_length > 0) {
                const pct: u32 = @intCast(@min(@as(u64, 100), (total * 100) / req.content_length));
                p.percent.store(pct, .release);
            }
        }
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (progress) |p| p.percent.store(100, .release);
    return .{ .status_code = req.status_code, .bytes = total, .sha256_hex = hex };
}

test "parseHttpsUrl validates strict https scheme and ports" {
    const parsed1 = try parseHttpsUrl("https://api.github.com/repos/bata-san/Kestrel/releases/latest");
    try std.testing.expectEqualStrings("api.github.com", parsed1.host);
    try std.testing.expectEqual(@as(u16, 443), parsed1.port);
    try std.testing.expectEqualStrings("/repos/bata-san/Kestrel/releases/latest", parsed1.path);

    const parsed2 = try parseHttpsUrl("https://example.com:8443/download/file.exe?sig=abc");
    try std.testing.expectEqualStrings("example.com", parsed2.host);
    try std.testing.expectEqual(@as(u16, 8443), parsed2.port);
    try std.testing.expectEqualStrings("/download/file.exe?sig=abc", parsed2.path);

    try std.testing.expectError(error.HttpsRequired, parseHttpsUrl("http://api.github.com/"));
    try std.testing.expectError(error.InvalidUrl, parseHttpsUrl("https://"));
}
