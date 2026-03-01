const std = @import("std");

const log = std.log.scoped(.config);

/// Server configuration, loadable from a JSON file or CLI args
pub const ServerConfig = struct {
    media_port: u16 = 4000,
    signaling_port: u16 = 8088,
    server_ip: []const u8 = "127.0.0.1",
    worker_count: usize = 1,
    log_level: []const u8 = "info",
    max_rooms: usize = 100,
    max_peers_per_room: usize = 50,

    /// Load config from a JSON file. Falls back to defaults on any error.
    pub fn loadFromFile(allocator: std.mem.Allocator, path: []const u8) ServerConfig {
        const file = std.fs.cwd().openFile(path, .{}) catch |e| {
            log.info("no config file at {s} ({any}), using defaults", .{ path, e });
            return .{};
        };
        defer file.close();

        var buf: [4096]u8 = undefined;
        const bytes_read = file.readAll(&buf) catch {
            log.warn("failed to read config file, using defaults", .{});
            return .{};
        };

        return parseJson(allocator, buf[0..bytes_read]);
    }

    /// Parse config from JSON string
    pub fn parseJson(allocator: std.mem.Allocator, json_text: []const u8) ServerConfig {
        _ = allocator;
        var config = ServerConfig{};

        // Simple field extraction (no full JSON parser needed for flat config)
        if (extractU16(json_text, "media_port")) |v| config.media_port = v;
        if (extractU16(json_text, "signaling_port")) |v| config.signaling_port = v;
        if (extractString(json_text, "server_ip")) |v| config.server_ip = v;
        if (extractUsize(json_text, "worker_count")) |v| config.worker_count = v;
        if (extractString(json_text, "log_level")) |v| config.log_level = v;
        if (extractUsize(json_text, "max_rooms")) |v| config.max_rooms = v;
        if (extractUsize(json_text, "max_peers_per_room")) |v| config.max_peers_per_room = v;

        return config;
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
    const config = ServerConfig{};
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
