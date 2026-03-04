const std = @import("std");
const codecs = @import("../rtp/codecs.zig");

const log = std.log.scoped(.sdp);

pub const MediaType = enum {
    audio,
    video,
    application,
};

pub const RtpMapEntry = struct {
    payload_type: u7,
    codec_name: []const u8,
    clock_rate: u32,
    channels: ?u8,
};

pub const FmtpEntry = struct {
    payload_type: u7,
    parameters: []const u8,
};

pub const ExtmapEntry = struct {
    id: u8,
    uri: []const u8,
};

pub const SsrcEntry = struct {
    ssrc: u32,
    attribute: []const u8,
    value: []const u8,
};

pub const RidEntry = struct {
    id: []const u8,
    direction: []const u8, // "send" or "recv"
};

pub const SimulcastLayer = struct {
    rids: [3]?[]const u8, // up to 3 layers
    count: u8,
};

pub const MediaSection = struct {
    media_type: MediaType,
    port: u16,
    protocol: []const u8,
    payload_types: std.ArrayListUnmanaged(u7),
    mid: ?[]const u8,
    ice_ufrag: ?[]const u8,
    ice_pwd: ?[]const u8,
    fingerprint: ?[]const u8,
    setup: ?[]const u8, // "active", "passive", "actpass"
    direction: ?[]const u8, // "sendrecv", "sendonly", "recvonly", "inactive"
    rtpmap: std.ArrayListUnmanaged(RtpMapEntry),
    fmtp: std.ArrayListUnmanaged(FmtpEntry),
    extmap: std.ArrayListUnmanaged(ExtmapEntry),
    ssrcs: std.ArrayListUnmanaged(SsrcEntry),
    rids: std.ArrayListUnmanaged(RidEntry),
    simulcast: ?[]const u8, // raw simulcast line value
    rtcp_mux: bool,

    pub fn deinit(self: *MediaSection, allocator: std.mem.Allocator) void {
        self.payload_types.deinit(allocator);
        self.rtpmap.deinit(allocator);
        self.rids.deinit(allocator);
        self.fmtp.deinit(allocator);
        self.extmap.deinit(allocator);
        self.ssrcs.deinit(allocator);
    }
};

pub const SessionDescription = struct {
    allocator: std.mem.Allocator,
    // Session-level attributes
    ice_ufrag: ?[]const u8,
    ice_pwd: ?[]const u8,
    fingerprint: ?[]const u8,
    setup: ?[]const u8,
    // Media sections
    media_sections: std.ArrayListUnmanaged(MediaSection),
    // Bundle group
    bundle_mids: ?[]const u8,

    pub fn deinit(self: *SessionDescription) void {
        for (self.media_sections.items) |*ms| {
            ms.deinit(self.allocator);
        }
        self.media_sections.deinit(self.allocator);
    }
};

/// Parse an SDP offer string into a SessionDescription
pub fn parse(allocator: std.mem.Allocator, sdp_text: []const u8) !SessionDescription {
    var desc = SessionDescription{
        .allocator = allocator,
        .ice_ufrag = null,
        .ice_pwd = null,
        .fingerprint = null,
        .setup = null,
        .media_sections = .empty,
        .bundle_mids = null,
    };
    errdefer desc.deinit();

    var current_media: ?*MediaSection = null;
    var lines = std.mem.splitScalar(u8, sdp_text, '\n');

    while (lines.next()) |raw_line| {
        const line = std.mem.trimRight(u8, raw_line, "\r");
        if (line.len < 2) continue;
        if (line[1] != '=') continue;

        const type_char = line[0];
        const value = line[2..];

        switch (type_char) {
            'm' => {
                // m=audio 9 UDP/TLS/RTP/SAVPF 111
                var ms = MediaSection{
                    .media_type = undefined,
                    .port = 0,
                    .protocol = "",
                    .payload_types = .empty,
                    .mid = null,
                    .ice_ufrag = null,
                    .ice_pwd = null,
                    .fingerprint = null,
                    .setup = null,
                    .direction = null,
                    .rtpmap = .empty,
                    .fmtp = .empty,
                    .extmap = .empty,
                    .ssrcs = .empty,
                    .rids = .empty,
                    .simulcast = null,
                    .rtcp_mux = false,
                };

                var parts = std.mem.splitScalar(u8, value, ' ');
                const media_str = parts.next() orelse continue;
                ms.media_type = if (std.mem.eql(u8, media_str, "audio"))
                    .audio
                else if (std.mem.eql(u8, media_str, "video"))
                    .video
                else if (std.mem.eql(u8, media_str, "application"))
                    .application
                else
                    continue;

                const port_str = parts.next() orelse continue;
                ms.port = std.fmt.parseInt(u16, port_str, 10) catch 0;
                ms.protocol = parts.next() orelse "";

                // Remaining parts are payload types
                while (parts.next()) |pt_str| {
                    const pt = std.fmt.parseInt(u7, pt_str, 10) catch continue;
                    try ms.payload_types.append(allocator, pt);
                }

                try desc.media_sections.append(allocator, ms);
                current_media = &desc.media_sections.items[desc.media_sections.items.len - 1];
            },
            'a' => {
                try parseAttribute(allocator, value, current_media, &desc);
            },
            else => {},
        }
    }

    return desc;
}

fn parseAttribute(
    allocator: std.mem.Allocator,
    attr: []const u8,
    current_media: ?*MediaSection,
    desc: *SessionDescription,
) !void {
    // Split on first ':'
    const colon_pos = std.mem.indexOf(u8, attr, ":");
    const attr_name = if (colon_pos) |pos| attr[0..pos] else attr;
    const attr_value = if (colon_pos) |pos| attr[pos + 1 ..] else "";

    if (std.mem.eql(u8, attr_name, "ice-ufrag")) {
        if (current_media) |ms| {
            ms.ice_ufrag = attr_value;
        } else {
            desc.ice_ufrag = attr_value;
        }
    } else if (std.mem.eql(u8, attr_name, "ice-pwd")) {
        if (current_media) |ms| {
            ms.ice_pwd = attr_value;
        } else {
            desc.ice_pwd = attr_value;
        }
    } else if (std.mem.eql(u8, attr_name, "fingerprint")) {
        if (current_media) |ms| {
            ms.fingerprint = attr_value;
        } else {
            desc.fingerprint = attr_value;
        }
    } else if (std.mem.eql(u8, attr_name, "setup")) {
        if (current_media) |ms| {
            ms.setup = attr_value;
        } else {
            desc.setup = attr_value;
        }
    } else if (std.mem.eql(u8, attr_name, "mid")) {
        if (current_media) |ms| {
            ms.mid = attr_value;
        }
    } else if (std.mem.eql(u8, attr_name, "rtcp-mux")) {
        if (current_media) |ms| {
            ms.rtcp_mux = true;
        }
    } else if (std.mem.eql(u8, attr_name, "sendrecv") or
        std.mem.eql(u8, attr_name, "sendonly") or
        std.mem.eql(u8, attr_name, "recvonly") or
        std.mem.eql(u8, attr_name, "inactive"))
    {
        if (current_media) |ms| {
            ms.direction = attr_name;
        }
    } else if (std.mem.eql(u8, attr_name, "group")) {
        if (std.mem.startsWith(u8, attr_value, "BUNDLE ")) {
            desc.bundle_mids = attr_value["BUNDLE ".len..];
        }
    } else if (std.mem.eql(u8, attr_name, "rtpmap")) {
        if (current_media) |ms| {
            try parseRtpmap(allocator, attr_value, ms);
        }
    } else if (std.mem.eql(u8, attr_name, "fmtp")) {
        if (current_media) |ms| {
            try parseFmtp(allocator, attr_value, ms);
        }
    } else if (std.mem.eql(u8, attr_name, "extmap")) {
        if (current_media) |ms| {
            try parseExtmap(allocator, attr_value, ms);
        }
    } else if (std.mem.eql(u8, attr_name, "ssrc")) {
        if (current_media) |ms| {
            try parseSsrc(allocator, attr_value, ms);
        }
    } else if (std.mem.eql(u8, attr_name, "rid")) {
        if (current_media) |ms| {
            try parseRid(allocator, attr_value, ms);
        }
    } else if (std.mem.eql(u8, attr_name, "simulcast")) {
        if (current_media) |ms| {
            ms.simulcast = attr_value;
        }
    }
}

fn parseRtpmap(allocator: std.mem.Allocator, value: []const u8, ms: *MediaSection) !void {
    // Format: "111 opus/48000/2"
    var parts = std.mem.splitScalar(u8, value, ' ');
    const pt_str = parts.next() orelse return;
    const codec_spec = parts.next() orelse return;

    const pt = std.fmt.parseInt(u7, pt_str, 10) catch return;

    var codec_parts = std.mem.splitScalar(u8, codec_spec, '/');
    const name = codec_parts.next() orelse return;
    const rate_str = codec_parts.next() orelse return;
    const channels_str = codec_parts.next();

    const rate = std.fmt.parseInt(u32, rate_str, 10) catch return;
    const channels: ?u8 = if (channels_str) |ch| std.fmt.parseInt(u8, ch, 10) catch null else null;

    try ms.rtpmap.append(allocator, .{
        .payload_type = pt,
        .codec_name = name,
        .clock_rate = rate,
        .channels = channels,
    });
}

fn parseFmtp(allocator: std.mem.Allocator, value: []const u8, ms: *MediaSection) !void {
    // Format: "111 minptime=10;useinbandfec=1"
    const space_pos = std.mem.indexOf(u8, value, " ") orelse return;
    const pt_str = value[0..space_pos];
    const params = value[space_pos + 1 ..];

    const pt = std.fmt.parseInt(u7, pt_str, 10) catch return;

    try ms.fmtp.append(allocator, .{
        .payload_type = pt,
        .parameters = params,
    });
}

fn parseExtmap(allocator: std.mem.Allocator, value: []const u8, ms: *MediaSection) !void {
    // Format: "1 urn:ietf:params:rtp-hdrext:sdes:mid" or "1/sendrecv uri"
    var parts = std.mem.splitScalar(u8, value, ' ');
    const id_str = parts.next() orelse return;
    const uri = parts.next() orelse return;

    // id_str might contain direction like "1/sendrecv"
    const slash_pos = std.mem.indexOf(u8, id_str, "/");
    const pure_id = if (slash_pos) |pos| id_str[0..pos] else id_str;

    const id = std.fmt.parseInt(u8, pure_id, 10) catch return;

    try ms.extmap.append(allocator, .{ .id = id, .uri = uri });
}

fn parseSsrc(allocator: std.mem.Allocator, value: []const u8, ms: *MediaSection) !void {
    // Format: "1234567 cname:xxx" or "1234567 msid:..."
    const space_pos = std.mem.indexOf(u8, value, " ") orelse return;
    const ssrc_str = value[0..space_pos];
    const attr_val = value[space_pos + 1 ..];

    const ssrc = std.fmt.parseInt(u32, ssrc_str, 10) catch return;

    const colon_pos = std.mem.indexOf(u8, attr_val, ":");
    const attr_name = if (colon_pos) |pos| attr_val[0..pos] else attr_val;
    const attr_value = if (colon_pos) |pos| attr_val[pos + 1 ..] else "";

    try ms.ssrcs.append(allocator, .{
        .ssrc = ssrc,
        .attribute = attr_name,
        .value = attr_value,
    });
}

fn parseRid(allocator: std.mem.Allocator, value: []const u8, ms: *MediaSection) !void {
    // Format: "q send" or "h send" or "f send pt=96"
    var parts = std.mem.splitScalar(u8, value, ' ');
    const rid_id = parts.next() orelse return;
    const direction = parts.next() orelse return;

    try ms.rids.append(allocator, .{
        .id = rid_id,
        .direction = direction,
    });
}

/// Generate an SDP answer given the parsed offer and server configuration
pub fn generateAnswer(
    buf: []u8,
    ice_ufrag: []const u8,
    ice_pwd: []const u8,
    fingerprint: []const u8,
    server_ip: []const u8,
    server_port: u16,
    offer: *const SessionDescription,
) ![]const u8 {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();

    // Session-level lines
    try w.writeAll("v=0\r\n");
    try w.writeAll("o=- 0 0 IN IP4 0.0.0.0\r\n");
    try w.writeAll("s=-\r\n");
    try w.writeAll("t=0 0\r\n");

    // Bundle group (if offer had one)
    if (offer.bundle_mids) |mids| {
        try w.print("a=group:BUNDLE {s}\r\n", .{mids});
    }

    // ICE-lite
    try w.writeAll("a=ice-lite\r\n");

    // Session-level fingerprint and setup
    try w.print("a=fingerprint:{s}\r\n", .{fingerprint});
    // If offer says "actpass", we answer "passive" (ICE-lite is always passive)
    try w.writeAll("a=setup:passive\r\n");

    // Media sections
    for (offer.media_sections.items) |*ms| {
        if (ms.media_type == .application) {
            // Data channel - reject for now (port=0)
            try w.writeAll("m=application 0 UDP/DTLS/SCTP webrtc-datachannel\r\n");
            try w.writeAll("c=IN IP4 0.0.0.0\r\n");
            if (ms.mid) |mid| {
                try w.print("a=mid:{s}\r\n", .{mid});
            }
            continue;
        }

        // Build payload type list from offer's rtpmap that we support
        try w.print("m={s} {d} UDP/TLS/RTP/SAVPF", .{
            if (ms.media_type == .audio) @as([]const u8, "audio") else "video",
            server_port,
        });

        for (ms.rtpmap.items) |rm| {
            if (codecs.findByName(rm.codec_name) != null) {
                try w.print(" {d}", .{rm.payload_type});
            }
        }
        try w.writeAll("\r\n");

        try w.print("c=IN IP4 {s}\r\n", .{server_ip});

        // ICE credentials
        try w.print("a=ice-ufrag:{s}\r\n", .{ice_ufrag});
        try w.print("a=ice-pwd:{s}\r\n", .{ice_pwd});

        // ICE candidate
        try w.print("a=candidate:1 1 udp 2130706431 {s} {d} typ host\r\n", .{ server_ip, server_port });
        try w.writeAll("a=end-of-candidates\r\n");

        // Mid
        if (ms.mid) |mid| {
            try w.print("a=mid:{s}\r\n", .{mid});
        }

        // Direction: if offer is sendrecv, we answer recvonly (SFU receives)
        // if offer is sendonly, we answer recvonly
        // if offer is recvonly, we answer sendonly
        const dir = ms.direction orelse "sendrecv";
        if (std.mem.eql(u8, dir, "sendrecv")) {
            try w.writeAll("a=sendrecv\r\n");
        } else if (std.mem.eql(u8, dir, "sendonly")) {
            try w.writeAll("a=recvonly\r\n");
        } else if (std.mem.eql(u8, dir, "recvonly")) {
            try w.writeAll("a=sendonly\r\n");
        } else {
            try w.writeAll("a=inactive\r\n");
        }

        // RTCP-mux
        if (ms.rtcp_mux) {
            try w.writeAll("a=rtcp-mux\r\n");
        }
        try w.writeAll("a=rtcp-rsize\r\n");

        // Rtpmap and fmtp for supported codecs
        for (ms.rtpmap.items) |rm| {
            if (codecs.findByName(rm.codec_name)) |_| {
                if (rm.channels) |ch| {
                    try w.print("a=rtpmap:{d} {s}/{d}/{d}\r\n", .{ rm.payload_type, rm.codec_name, rm.clock_rate, ch });
                } else {
                    try w.print("a=rtpmap:{d} {s}/{d}\r\n", .{ rm.payload_type, rm.codec_name, rm.clock_rate });
                }
            }
        }

        for (ms.fmtp.items) |fm| {
            // Only include fmtp for codecs we support
            for (ms.rtpmap.items) |rm| {
                if (rm.payload_type == fm.payload_type and codecs.findByName(rm.codec_name) != null) {
                    try w.print("a=fmtp:{d} {s}\r\n", .{ fm.payload_type, fm.parameters });
                    break;
                }
            }
        }

        // Extension maps (echo back what the offer had)
        for (ms.extmap.items) |ext| {
            try w.print("a=extmap:{d} {s}\r\n", .{ ext.id, ext.uri });
        }
    }

    return stream.getWritten();
}

// --- Tests ---

test "parse_simple_sdp" {
    const allocator = std.testing.allocator;

    const sdp =
        "v=0\r\n" ++
        "o=- 123 2 IN IP4 127.0.0.1\r\n" ++
        "s=-\r\n" ++
        "t=0 0\r\n" ++
        "a=group:BUNDLE 0 1\r\n" ++
        "a=ice-ufrag:abcd\r\n" ++
        "a=ice-pwd:efghijklmnop\r\n" ++
        "a=fingerprint:sha-256 AA:BB:CC\r\n" ++
        "a=setup:actpass\r\n" ++
        "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\n" ++
        "c=IN IP4 0.0.0.0\r\n" ++
        "a=mid:0\r\n" ++
        "a=sendrecv\r\n" ++
        "a=rtcp-mux\r\n" ++
        "a=rtpmap:111 opus/48000/2\r\n" ++
        "a=fmtp:111 minptime=10;useinbandfec=1\r\n" ++
        "a=extmap:1 urn:ietf:params:rtp-hdrext:sdes:mid\r\n" ++
        "a=ssrc:12345 cname:test\r\n" ++
        "m=video 9 UDP/TLS/RTP/SAVPF 96 98\r\n" ++
        "c=IN IP4 0.0.0.0\r\n" ++
        "a=mid:1\r\n" ++
        "a=sendrecv\r\n" ++
        "a=rtcp-mux\r\n" ++
        "a=rtpmap:96 VP8/90000\r\n" ++
        "a=rtpmap:98 VP9/90000\r\n" ++
        "a=fmtp:98 profile-id=0\r\n";

    var desc = try parse(allocator, sdp);
    defer desc.deinit();

    // Session-level
    try std.testing.expectEqualStrings("abcd", desc.ice_ufrag.?);
    try std.testing.expectEqualStrings("efghijklmnop", desc.ice_pwd.?);
    try std.testing.expectEqualStrings("sha-256 AA:BB:CC", desc.fingerprint.?);
    try std.testing.expectEqualStrings("actpass", desc.setup.?);
    try std.testing.expectEqualStrings("0 1", desc.bundle_mids.?);

    // Should have 2 media sections
    try std.testing.expectEqual(@as(usize, 2), desc.media_sections.items.len);

    // Audio section
    const audio = &desc.media_sections.items[0];
    try std.testing.expectEqual(MediaType.audio, audio.media_type);
    try std.testing.expectEqualStrings("0", audio.mid.?);
    try std.testing.expect(audio.rtcp_mux);
    try std.testing.expectEqual(@as(usize, 1), audio.rtpmap.items.len);
    try std.testing.expectEqualStrings("opus", audio.rtpmap.items[0].codec_name);
    try std.testing.expectEqual(@as(u32, 48000), audio.rtpmap.items[0].clock_rate);
    try std.testing.expectEqual(@as(usize, 1), audio.ssrcs.items.len);
    try std.testing.expectEqual(@as(u32, 12345), audio.ssrcs.items[0].ssrc);

    // Video section
    const video = &desc.media_sections.items[1];
    try std.testing.expectEqual(MediaType.video, video.media_type);
    try std.testing.expectEqualStrings("1", video.mid.?);
    try std.testing.expectEqual(@as(usize, 2), video.rtpmap.items.len);
}

test "generate_answer" {
    const allocator = std.testing.allocator;

    const offer_sdp =
        "v=0\r\n" ++
        "o=- 123 2 IN IP4 127.0.0.1\r\n" ++
        "s=-\r\n" ++
        "t=0 0\r\n" ++
        "a=group:BUNDLE 0\r\n" ++
        "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\n" ++
        "a=mid:0\r\n" ++
        "a=sendrecv\r\n" ++
        "a=rtcp-mux\r\n" ++
        "a=rtpmap:111 opus/48000/2\r\n" ++
        "a=fmtp:111 minptime=10;useinbandfec=1\r\n";

    var offer = try parse(allocator, offer_sdp);
    defer offer.deinit();

    var buf: [4096]u8 = undefined;
    const answer = try generateAnswer(
        &buf,
        "myufrag",
        "mypassword",
        "sha-256 AA:BB:CC:DD",
        "192.168.1.1",
        4000,
        &offer,
    );

    // Verify answer contains expected fields
    try std.testing.expect(std.mem.indexOf(u8, answer, "v=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer, "a=ice-lite") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer, "a=ice-ufrag:myufrag") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer, "a=setup:passive") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer, "m=audio") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer, "a=rtpmap:111 opus/48000/2") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer, "a=rtcp-mux") != null);
}
