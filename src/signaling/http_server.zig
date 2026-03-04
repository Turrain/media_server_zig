const std = @import("std");

const log = std.log.scoped(.http);

pub const Method = enum {
    GET,
    POST,
    PUT,
    PATCH,
    DELETE,
    OPTIONS,
    UNKNOWN,

    pub fn fromString(s: []const u8) Method {
        if (std.mem.eql(u8, s, "GET")) return .GET;
        if (std.mem.eql(u8, s, "POST")) return .POST;
        if (std.mem.eql(u8, s, "PUT")) return .PUT;
        if (std.mem.eql(u8, s, "PATCH")) return .PATCH;
        if (std.mem.eql(u8, s, "DELETE")) return .DELETE;
        if (std.mem.eql(u8, s, "OPTIONS")) return .OPTIONS;
        return .UNKNOWN;
    }
};

pub const Request = struct {
    method: Method,
    path: []const u8,
    headers: Headers,
    body: []const u8,
    raw: []const u8,

    pub const Headers = struct {
        content_length: usize,
        connection: ?[]const u8,
        upgrade: ?[]const u8,
        sec_websocket_key: ?[]const u8,
        sec_websocket_version: ?[]const u8,
        content_type: ?[]const u8,
        origin: ?[]const u8,
    };

    /// Extract a path parameter like /rooms/:roomId/peers/:peerId
    /// Given pattern segment index (0-based among dynamic segments)
    pub fn getPathParam(self: *const Request, segment_index: usize) ?[]const u8 {
        var parts = std.mem.splitScalar(u8, self.path, '/');
        var i: usize = 0;
        var param_count: usize = 0;
        while (parts.next()) |part| {
            if (part.len == 0) {
                i += 1;
                continue;
            }
            // Path segments at even positions (1, 3, 5...) are values
            // /rooms/abc/peers/def → segments: rooms, abc, peers, def
            // param 0 = abc (index 1), param 1 = def (index 3)
            if (i % 2 == 0) {
                // This is a resource name, skip
            } else {
                if (param_count == segment_index) return part;
                param_count += 1;
            }
            i += 1;
        }
        return null;
    }

    /// Check if the request path matches a pattern exactly (e.g., "/rooms/*/peers")
    /// Both path and pattern must have the same number of segments
    pub fn pathMatches(self: *const Request, pattern: []const u8) bool {
        // Count non-empty segments in both
        var path_parts = std.mem.splitScalar(u8, self.path, '/');
        var pattern_parts = std.mem.splitScalar(u8, pattern, '/');

        while (true) {
            // Skip empty segments (from leading/trailing slashes)
            var pp = pattern_parts.next();
            while (pp != null and pp.?.len == 0) pp = pattern_parts.next();

            var rp = path_parts.next();
            while (rp != null and rp.?.len == 0) rp = path_parts.next();

            if (pp == null and rp == null) return true;
            if (pp == null or rp == null) return false;

            if (std.mem.eql(u8, pp.?, "*")) continue; // wildcard
            if (!std.mem.eql(u8, pp.?, rp.?)) return false;
        }
    }
};

pub const Response = struct {
    status: u16,
    status_text: []const u8,
    content_type: []const u8,
    body: []const u8,
    extra_headers: ?[]const u8,

    pub fn json(status: u16, body: []const u8) Response {
        return .{
            .status = status,
            .status_text = statusText(status),
            .content_type = "application/json",
            .body = body,
            .extra_headers = null,
        };
    }

    pub fn text(status: u16, body: []const u8) Response {
        return .{
            .status = status,
            .status_text = statusText(status),
            .content_type = "text/plain",
            .body = body,
            .extra_headers = null,
        };
    }

    pub fn withHeaders(self: Response, headers: []const u8) Response {
        var r = self;
        r.extra_headers = headers;
        return r;
    }

    /// Serialize the response to a buffer
    pub fn serialize(self: *const Response, buf: []u8) ![]const u8 {
        var stream = std.io.fixedBufferStream(buf);
        const w = stream.writer();

        try w.print("HTTP/1.1 {d} {s}\r\n", .{ self.status, self.status_text });
        try w.print("Content-Type: {s}\r\n", .{self.content_type});
        try w.print("Content-Length: {d}\r\n", .{self.body.len});
        try w.writeAll("Access-Control-Allow-Origin: *\r\n");
        try w.writeAll("Access-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE, OPTIONS\r\n");
        try w.writeAll("Access-Control-Allow-Headers: Content-Type\r\n");

        if (self.extra_headers) |hdrs| {
            try w.writeAll(hdrs);
        }

        try w.writeAll("\r\n");
        try w.writeAll(self.body);

        return stream.getWritten();
    }

    fn statusText(status: u16) []const u8 {
        return switch (status) {
            200 => "OK",
            201 => "Created",
            204 => "No Content",
            400 => "Bad Request",
            409 => "Conflict",
            404 => "Not Found",
            405 => "Method Not Allowed",
            500 => "Internal Server Error",
            else => "Unknown",
        };
    }
};

/// Parse an HTTP/1.1 request from raw bytes
/// Returns the request and the number of bytes consumed, or null if incomplete
pub fn parseRequest(data: []const u8) ?struct { request: Request, consumed: usize } {
    // Find end of headers
    const header_end = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return null;
    const header_section = data[0..header_end];

    // Parse request line
    var lines = std.mem.splitSequence(u8, header_section, "\r\n");
    const request_line = lines.next() orelse return null;

    var rl_parts = std.mem.splitScalar(u8, request_line, ' ');
    const method_str = rl_parts.next() orelse return null;
    const path = rl_parts.next() orelse return null;
    // Skip HTTP version

    var headers = Request.Headers{
        .content_length = 0,
        .connection = null,
        .upgrade = null,
        .sec_websocket_key = null,
        .sec_websocket_version = null,
        .content_type = null,
        .origin = null,
    };

    // Parse headers
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOf(u8, line, ": ") orelse continue;
        const name = line[0..colon];
        const value = line[colon + 2 ..];

        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            headers.content_length = std.fmt.parseInt(usize, value, 10) catch 0;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            headers.connection = value;
        } else if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
            headers.upgrade = value;
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) {
            headers.sec_websocket_key = value;
        } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-version")) {
            headers.sec_websocket_version = value;
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            headers.content_type = value;
        } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
            headers.origin = value;
        }
    }

    const body_start = header_end + 4;
    const total_len = body_start + headers.content_length;

    // Check if we have the full body
    if (data.len < total_len) return null;

    const body = data[body_start..total_len];

    return .{
        .request = .{
            .method = Method.fromString(method_str),
            .path = path,
            .headers = headers,
            .body = body,
            .raw = data[0..total_len],
        },
        .consumed = total_len,
    };
}

/// Check if request is a WebSocket upgrade request
pub fn isWebSocketUpgrade(req: *const Request) bool {
    if (req.headers.upgrade) |upgrade| {
        if (std.ascii.eqlIgnoreCase(upgrade, "websocket")) {
            return req.headers.sec_websocket_key != null;
        }
    }
    return false;
}

// --- Tests ---

test "parse_get_request" {
    const raw = "GET /rooms HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const result = parseRequest(raw).?;

    try std.testing.expectEqual(Method.GET, result.request.method);
    try std.testing.expectEqualStrings("/rooms", result.request.path);
    try std.testing.expectEqual(@as(usize, 0), result.request.body.len);
}

test "parse_post_with_body" {
    const raw = "POST /rooms HTTP/1.1\r\nContent-Length: 13\r\nContent-Type: application/json\r\n\r\n{\"name\":\"hi\"}";
    const result = parseRequest(raw).?;

    try std.testing.expectEqual(Method.POST, result.request.method);
    try std.testing.expectEqualStrings("{\"name\":\"hi\"}", result.request.body);
}

test "parse_incomplete_request" {
    const raw = "GET /rooms HTTP/1.1\r\nHost: local";
    try std.testing.expect(parseRequest(raw) == null);
}

test "path_matches" {
    const raw = "GET /rooms/abc123/peers HTTP/1.1\r\n\r\n";
    const result = parseRequest(raw).?;

    try std.testing.expect(result.request.pathMatches("/rooms/*/peers"));
    try std.testing.expect(!result.request.pathMatches("/rooms/*/transports"));
}

test "response_serialize" {
    const resp = Response.json(200, "{\"ok\":true}");
    var buf: [1024]u8 = undefined;
    const out = try resp.serialize(&buf);

    try std.testing.expect(std.mem.indexOf(u8, out, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "application/json") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "{\"ok\":true}") != null);
}

test "websocket_upgrade_detection" {
    const raw = "GET /ws HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";
    const result = parseRequest(raw).?;

    try std.testing.expect(isWebSocketUpgrade(&result.request));
}
