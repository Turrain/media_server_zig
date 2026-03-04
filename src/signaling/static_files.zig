const std = @import("std");
const http = @import("http_server.zig");

const log = std.log.scoped(.static);

const web_root = "web/build";
const max_file_size = 262144;

/// Try to serve a static file for the given request path.
/// Returns serialized HTTP response, or null if the file doesn't exist.
pub fn serveFile(path: []const u8, resp_buf: []u8) ?[]const u8 {
    // Determine the file path to open
    var file_path_buf: [512]u8 = undefined;
    const file_path = resolveFilePath(path, &file_path_buf) orelse return null;

    // Security: reject path traversal
    if (std.mem.indexOf(u8, file_path, "..") != null) return null;

    // Try to open and read the file
    const file = std.fs.cwd().openFile(file_path, .{}) catch return null;
    defer file.close();

    var file_buf: [max_file_size]u8 = undefined;
    const content = readFile(file, &file_buf) orelse return null;

    // Determine MIME type
    const content_type = mimeType(file_path);

    // Build response
    const resp = http.Response{
        .status = 200,
        .status_text = "OK",
        .content_type = content_type,
        .body = content,
        .extra_headers = cacheHeaders(path),
    };

    return resp.serialize(resp_buf) catch null;
}

/// Serve index.html as the SPA fallback for client-side routing.
pub fn serveIndex(resp_buf: []u8) ?[]const u8 {
    return serveFile("/index.html", resp_buf);
}

fn resolveFilePath(url_path: []const u8, buf: []u8) ?[]const u8 {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();

    w.writeAll(web_root) catch return null;

    if (url_path.len == 0 or std.mem.eql(u8, url_path, "/")) {
        w.writeAll("/index.html") catch return null;
    } else {
        w.writeAll(url_path) catch return null;
    }

    return stream.getWritten();
}

fn readFile(file: std.fs.File, buf: []u8) ?[]const u8 {
    const stat = file.stat() catch return null;
    if (stat.size > buf.len) return null;

    const n = file.readAll(buf) catch return null;
    return buf[0..n];
}

fn mimeType(path: []const u8) []const u8 {
    if (endsWith(path, ".html")) return "text/html; charset=utf-8";
    if (endsWith(path, ".js")) return "application/javascript";
    if (endsWith(path, ".css")) return "text/css";
    if (endsWith(path, ".json")) return "application/json";
    if (endsWith(path, ".svg")) return "image/svg+xml";
    if (endsWith(path, ".png")) return "image/png";
    if (endsWith(path, ".ico")) return "image/x-icon";
    if (endsWith(path, ".woff2")) return "font/woff2";
    if (endsWith(path, ".woff")) return "font/woff";
    return "application/octet-stream";
}

fn cacheHeaders(url_path: []const u8) ?[]const u8 {
    // Immutable assets (hashed filenames) get long cache
    if (std.mem.indexOf(u8, url_path, "/immutable/") != null) {
        return "Cache-Control: public, max-age=31536000, immutable\r\n";
    }
    return null;
}

fn endsWith(haystack: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, haystack, suffix);
}

// --- Tests ---

test "resolve_file_path" {
    var buf: [512]u8 = undefined;

    const root = resolveFilePath("/", &buf).?;
    try std.testing.expectEqualStrings("web/build/index.html", root);

    const js = resolveFilePath("/_app/immutable/chunks/foo.js", &buf).?;
    try std.testing.expectEqualStrings("web/build/_app/immutable/chunks/foo.js", js);
}

test "mime_type" {
    try std.testing.expectEqualStrings("text/html; charset=utf-8", mimeType("index.html"));
    try std.testing.expectEqualStrings("application/javascript", mimeType("foo.js"));
    try std.testing.expectEqualStrings("text/css", mimeType("style.css"));
    try std.testing.expectEqualStrings("application/json", mimeType("data.json"));
}

test "reject_path_traversal" {
    var buf: [131072]u8 = undefined;
    try std.testing.expect(serveFile("/../etc/passwd", &buf) == null);
    try std.testing.expect(serveFile("/../../secret", &buf) == null);
}
