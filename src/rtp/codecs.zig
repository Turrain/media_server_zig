const std = @import("std");

pub const MediaKind = enum {
    audio,
    video,
};

pub const Codec = struct {
    payload_type: u7,
    name: []const u8,
    clock_rate: u32,
    channels: ?u8, // null for video
    kind: MediaKind,
    fmtp: ?[]const u8,
    rtcp_feedback: []const []const u8,
};

// Standard codec definitions for WebRTC
pub const opus = Codec{
    .payload_type = 111,
    .name = "opus",
    .clock_rate = 48000,
    .channels = 2,
    .kind = .audio,
    .fmtp = "minptime=10;useinbandfec=1",
    .rtcp_feedback = &[_][]const u8{"transport-cc"},
};

pub const vp8 = Codec{
    .payload_type = 96,
    .name = "VP8",
    .clock_rate = 90000,
    .channels = null,
    .kind = .video,
    .fmtp = null,
    .rtcp_feedback = &[_][]const u8{
        "goog-remb",
        "transport-cc",
        "ccm fir",
        "nack",
        "nack pli",
    },
};

pub const vp9 = Codec{
    .payload_type = 98,
    .name = "VP9",
    .clock_rate = 90000,
    .channels = null,
    .kind = .video,
    .fmtp = "profile-id=0",
    .rtcp_feedback = &[_][]const u8{
        "goog-remb",
        "transport-cc",
        "ccm fir",
        "nack",
        "nack pli",
    },
};

pub const h264 = Codec{
    .payload_type = 102,
    .name = "H264",
    .clock_rate = 90000,
    .channels = null,
    .kind = .video,
    .fmtp = "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42001f",
    .rtcp_feedback = &[_][]const u8{
        "goog-remb",
        "transport-cc",
        "ccm fir",
        "nack",
        "nack pli",
    },
};

/// All supported codecs
pub const supported_codecs = [_]Codec{ opus, vp8, vp9, h264 };

/// Look up a codec by payload type
pub fn findByPayloadType(pt: u7) ?*const Codec {
    for (&supported_codecs) |*codec| {
        if (codec.payload_type == pt) return codec;
    }
    return null;
}

/// Look up a codec by name (case-insensitive)
pub fn findByName(name: []const u8) ?*const Codec {
    for (&supported_codecs) |*codec| {
        if (std.ascii.eqlIgnoreCase(codec.name, name)) return codec;
    }
    return null;
}

/// Standard RTP header extension IDs (these are negotiated via SDP, but we use common defaults)
pub const HeaderExtensionId = struct {
    pub const mid: u4 = 1; // urn:ietf:params:rtp-hdrext:sdes:mid
    pub const rid: u4 = 2; // urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id
    pub const abs_send_time: u4 = 3; // http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time
    pub const transport_cc: u4 = 4; // http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01
    pub const audio_level: u4 = 5; // urn:ietf:params:rtp-hdrext:ssrc-audio-level
    pub const video_orientation: u4 = 6; // urn:3gpp:video-orientation
};

/// Standard RTP header extension URIs
pub const HeaderExtensionUri = struct {
    pub const mid = "urn:ietf:params:rtp-hdrext:sdes:mid";
    pub const rid = "urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id";
    pub const abs_send_time = "http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time";
    pub const transport_cc = "http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01";
    pub const audio_level = "urn:ietf:params:rtp-hdrext:ssrc-audio-level";
    pub const video_orientation = "urn:3gpp:video-orientation";
};

test "find_by_payload_type" {
    const c = findByPayloadType(111);
    try std.testing.expect(c != null);
    try std.testing.expectEqualStrings("opus", c.?.name);

    try std.testing.expect(findByPayloadType(0) == null);
}

test "find_by_name" {
    const c = findByName("VP8");
    try std.testing.expect(c != null);
    try std.testing.expectEqual(@as(u7, 96), c.?.payload_type);

    const c2 = findByName("vp8");
    try std.testing.expect(c2 != null);
}
