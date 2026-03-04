const std = @import("std");

const log = std.log.scoped(.config);

/// Detect the machine's outbound LAN IP by creating a connected UDP socket
/// and reading back the local address the kernel assigned.
pub fn detectOutboundIp(buf: []u8) ?[]const u8 {
    const sock = std.posix.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, 0) catch return null;
    defer std.posix.close(sock);

    // "Connect" to a public IP — no packets are actually sent for UDP
    const dest = std.net.Address.parseIp4("8.8.8.8", 80) catch return null;
    std.posix.connect(sock, &dest.any, @sizeOf(std.posix.sockaddr.in)) catch return null;

    var local_addr: std.posix.sockaddr.storage = undefined;
    var addr_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    std.posix.getsockname(sock, @ptrCast(&local_addr), &addr_len) catch return null;

    const sa: *const std.posix.sockaddr.in = @alignCast(@ptrCast(&local_addr));
    const ip_bytes: [4]u8 = @bitCast(sa.addr);

    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{
        ip_bytes[0], ip_bytes[1], ip_bytes[2], ip_bytes[3],
    }) catch null;
}

// Global buffer for auto-detected IP (avoids dangling pointer from stack return)
var detected_ip_buf: [32]u8 = undefined;
var detected_ip: ?[]const u8 = null;

/// Server configuration, loadable from a JSON file or CLI args
pub const ServerConfig = struct {
    media_port: u16 = 4000,
    signaling_port: u16 = 8088,
    server_ip: []const u8 = "127.0.0.1",
    worker_count: usize = 1,
    log_level: []const u8 = "info",
    max_rooms: usize = 100,
    max_peers_per_room: usize = 50,
    server_ip_storage: [64]u8 = [_]u8{0} ** 64,
    log_level_storage: [16]u8 = [_]u8{0} ** 16,

    pub fn defaults() ServerConfig {
        return .{};
    }

    /// Load config from a JSON file. Falls back to defaults on any error.
    /// Auto-detects outbound IP if not explicitly configured.
    pub fn loadFromFile(allocator: std.mem.Allocator, path: []const u8) ServerConfig {
        const file = std.fs.cwd().openFile(path, .{}) catch |e| {
            log.info("no config file at {s} ({any}), using defaults", .{ path, e });
            var config = ServerConfig.defaults();
            config.tryAutoDetectIp();
            return config;
        };
        defer file.close();

        var buf: [4096]u8 = undefined;
        const bytes_read = file.readAll(&buf) catch {
            log.warn("failed to read config file, using defaults", .{});
            var config = ServerConfig.defaults();
            config.tryAutoDetectIp();
            return config;
        };

        var config = parseJson(allocator, buf[0..bytes_read]);
        // Only auto-detect if the config file didn't set server_ip
        if (extractString(buf[0..bytes_read], "server_ip") == null) {
            config.tryAutoDetectIp();
        }
        return config;
    }

    fn tryAutoDetectIp(self: *ServerConfig) void {
        if (detected_ip) |ip| {
            self.server_ip = ip;
            return;
        }
        if (detectOutboundIp(&detected_ip_buf)) |ip| {
            detected_ip = ip;
            self.server_ip = ip;
            log.info("auto-detected server IP: {s}", .{ip});
        }
    }

    /// Parse config from JSON string
    pub fn parseJson(allocator: std.mem.Allocator, json_text: []const u8) ServerConfig {
        _ = allocator;
        var config = ServerConfig.defaults();

        // Simple field extraction (no full JSON parser needed for flat config)
        if (extractU16(json_text, "media_port")) |v| config.media_port = v;
        if (extractU16(json_text, "signaling_port")) |v| config.signaling_port = v;
        if (extractString(json_text, "server_ip")) |v| config.setServerIp(v);
        if (extractUsize(json_text, "worker_count")) |v| config.worker_count = v;
        if (extractString(json_text, "log_level")) |v| config.setLogLevel(v);
        if (extractUsize(json_text, "max_rooms")) |v| config.max_rooms = v;
        if (extractUsize(json_text, "max_peers_per_room")) |v| config.max_peers_per_room = v;

        return config;
    }

    fn setServerIp(self: *ServerConfig, value: []const u8) void {
        const copied = copyInto(&self.server_ip_storage, value) orelse {
            log.warn("configured server_ip too long ({d}), keeping default", .{value.len});
            return;
        };
        self.server_ip = copied;
    }

    fn setLogLevel(self: *ServerConfig, value: []const u8) void {
        const copied = copyInto(&self.log_level_storage, value) orelse {
            log.warn("configured log_level too long ({d}), keeping default", .{value.len});
            return;
        };
        self.log_level = copied;
    }

    fn copyInto(dest: []u8, value: []const u8) ?[]const u8 {
        if (value.len > dest.len) return null;
        @memcpy(dest[0..value.len], value);
        return dest[0..value.len];
    }

    fn extractU16(json: []const u8, key: []const u8) ?u16 {
        const val = extractNumberStr(json, key) orelse return null;
        return std.fmt.parseInt(u16, val, 10) catch null;
    }

    fn extractUsize(json: []const u8, key: []const u8) ?usize {
        const val = extractNumberStr(json, key) orelse return null;
        return std.fmt.parseInt(usize, val, 10) catch null;
    }

    fn extractNumberStr(json: []const u8, key: []const u8) ?[]const u8 {
        var search_buf: [128]u8 = undefined;
        // Try "key": number
        const pattern = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;
        const start_pos = std.mem.indexOf(u8, json, pattern) orelse return null;
        var pos = start_pos + pattern.len;

        // Skip whitespace
        while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t')) pos += 1;
        if (pos >= json.len) return null;

        const num_start = pos;
        while (pos < json.len and (json[pos] >= '0' and json[pos] <= '9')) pos += 1;
        if (pos == num_start) return null;

        return json[num_start..pos];
    }

    fn extractString(json: []const u8, key: []const u8) ?[]const u8 {
        var search_buf: [128]u8 = undefined;
        const pattern = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;
        var pos = (std.mem.indexOf(u8, json, pattern) orelse return null) + pattern.len;

        // Skip whitespace
        while (pos < json.len and (json[pos] == ' ' or json[pos] == '\t')) pos += 1;
        if (pos >= json.len or json[pos] != '"') return null;
        pos += 1; // skip opening quote

        const end = std.mem.indexOf(u8, json[pos..], "\"") orelse return null;
        return json[pos .. pos + end];
    }
};

// --- Tests ---

test "config_defaults" {
    const config = ServerConfig.defaults();
    try std.testing.expectEqual(@as(u16, 4000), config.media_port);
    try std.testing.expectEqual(@as(u16, 8088), config.signaling_port);
    try std.testing.expectEqualStrings("127.0.0.1", config.server_ip);
}

test "config_parse_json" {
    const json =
        \\{"media_port": 5000, "signaling_port": 9090, "server_ip": "192.168.1.1", "worker_count": 4}
    ;
    const config = ServerConfig.parseJson(std.testing.allocator, json);

    try std.testing.expectEqual(@as(u16, 5000), config.media_port);
    try std.testing.expectEqual(@as(u16, 9090), config.signaling_port);
    try std.testing.expectEqualStrings("192.168.1.1", config.server_ip);
    try std.testing.expectEqual(@as(usize, 4), config.worker_count);
}

test "config_load_missing_file" {
    const config = ServerConfig.loadFromFile(std.testing.allocator, "nonexistent.json");
    // Should fall back to defaults
    try std.testing.expectEqual(@as(u16, 4000), config.media_port);
}

test "config_parse_json_copies_string_fields" {
    var json_buf: [128]u8 = undefined;
    const json = try std.fmt.bufPrint(&json_buf, "{{\"server_ip\":\"10.0.0.7\",\"log_level\":\"debug\"}}", .{});

    const config = ServerConfig.parseJson(std.testing.allocator, json);

    // Overwrite source buffer to verify config does not borrow from input.
    @memset(json_buf[0..json.len], 'x');

    try std.testing.expectEqualStrings("10.0.0.7", config.server_ip);
    try std.testing.expectEqualStrings("debug", config.log_level);
}
