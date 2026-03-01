const std = @import("std");
const rtp_packet = @import("packet.zig");

const log = std.log.scoped(.active_speaker);

/// Audio level from the ssrc-audio-level RTP header extension (RFC 6464).
/// Level is in -dBov (0 = loudest, 127 = silence).
pub const AudioLevel = struct {
    voice_activity: bool,
    level: u7, // 0-127, where 0 is loudest
};

/// Parse audio level from a one-byte RTP header extension value
pub fn parseAudioLevel(ext_data: []const u8) ?AudioLevel {
    if (ext_data.len < 1) return null;
    return .{
        .voice_activity = ext_data[0] & 0x80 != 0,
        .level = @truncate(ext_data[0] & 0x7F),
    };
}

/// Tracks audio levels per producer and determines the active speaker.
pub const ActiveSpeakerDetector = struct {
    const MAX_PRODUCERS: usize = 32;
    const HISTORY_SIZE: usize = 10; // number of samples to average
    const SILENCE_THRESHOLD: u7 = 60; // levels above this are considered silence
    const SPEAKER_CHANGE_THRESHOLD: u7 = 10; // difference needed to change speaker

    entries: [MAX_PRODUCERS]SpeakerEntry,
    entry_count: usize,
    active_speaker_id: ?u32,
    last_change_time: i128,

    const SpeakerEntry = struct {
        producer_id: u32,
        levels: [HISTORY_SIZE]u7,
        level_index: usize,
        sample_count: usize,
        last_update: i128,
    };

    pub fn init() ActiveSpeakerDetector {
        return .{
            .entries = [_]SpeakerEntry{.{
                .producer_id = 0,
                .levels = [_]u7{127} ** HISTORY_SIZE,
                .level_index = 0,
                .sample_count = 0,
                .last_update = 0,
            }} ** MAX_PRODUCERS,
            .entry_count = 0,
            .active_speaker_id = null,
            .last_change_time = 0,
        };
    }

    /// Register an audio producer for tracking
    pub fn addProducer(self: *ActiveSpeakerDetector, producer_id: u32) void {
        if (self.entry_count >= MAX_PRODUCERS) return;
        if (self.findEntry(producer_id) != null) return;

        self.entries[self.entry_count] = .{
            .producer_id = producer_id,
            .levels = [_]u7{127} ** HISTORY_SIZE,
            .level_index = 0,
            .sample_count = 0,
            .last_update = 0,
        };
        self.entry_count += 1;
    }

    /// Remove a producer from tracking
    pub fn removeProducer(self: *ActiveSpeakerDetector, producer_id: u32) void {
        for (0..self.entry_count) |i| {
            if (self.entries[i].producer_id == producer_id) {
                // Swap with last entry
                if (i < self.entry_count - 1) {
                    self.entries[i] = self.entries[self.entry_count - 1];
                }
                self.entry_count -= 1;

                if (self.active_speaker_id) |current| {
                    if (current == producer_id) {
                        self.active_speaker_id = null;
                    }
                }
                return;
            }
        }
    }

    /// Feed an audio level sample for a producer
    pub fn onAudioLevel(self: *ActiveSpeakerDetector, producer_id: u32, level: AudioLevel) void {
        const entry = self.findEntry(producer_id) orelse return;

        entry.levels[entry.level_index] = level.level;
        entry.level_index = (entry.level_index + 1) % HISTORY_SIZE;
        entry.sample_count += 1;
        entry.last_update = std.time.nanoTimestamp();
    }

    /// Process an RTP packet and extract audio level if present
    pub fn processRtpPacket(self: *ActiveSpeakerDetector, producer_id: u32, pkt: *const rtp_packet.Packet, audio_level_ext_id: u4) void {
        const ext_data = pkt.getOneByteExtension(audio_level_ext_id) orelse return;
        const level = parseAudioLevel(ext_data) orelse return;
        self.onAudioLevel(producer_id, level);
    }

    /// Determine the current active speaker.
    /// Returns the producer_id of the active speaker, or null if nobody is speaking.
    /// Call this periodically (e.g., every 300ms).
    pub fn getActiveSpeaker(self: *ActiveSpeakerDetector) ?u32 {
        var loudest_id: ?u32 = null;
        var loudest_avg: u7 = 127;

        for (0..self.entry_count) |i| {
            const entry = &self.entries[i];
            if (entry.sample_count < 3) continue; // need minimum samples

            const avg = self.averageLevel(entry);
            if (avg < SILENCE_THRESHOLD and avg < loudest_avg) {
                loudest_avg = avg;
                loudest_id = entry.producer_id;
            }
        }

        // Only change active speaker if significantly louder
        if (loudest_id) |new_speaker| {
            if (self.active_speaker_id) |current| {
                if (new_speaker == current) return current;

                // Check if new speaker is significantly louder
                const current_entry = self.findEntry(current);
                if (current_entry) |ce| {
                    const current_avg = self.averageLevel(ce);
                    if (loudest_avg + SPEAKER_CHANGE_THRESHOLD < current_avg) {
                        self.active_speaker_id = new_speaker;
                        self.last_change_time = std.time.nanoTimestamp();
                        return new_speaker;
                    }
                    return current;
                }
            }

            self.active_speaker_id = new_speaker;
            self.last_change_time = std.time.nanoTimestamp();
        }

        return self.active_speaker_id;
    }

    fn findEntry(self: *ActiveSpeakerDetector, producer_id: u32) ?*SpeakerEntry {
        for (0..self.entry_count) |i| {
            if (self.entries[i].producer_id == producer_id) {
                return &self.entries[i];
            }
        }
        return null;
    }

    fn averageLevel(self: *const ActiveSpeakerDetector, entry: *const SpeakerEntry) u7 {
        _ = self;
        const count = @min(entry.sample_count, HISTORY_SIZE);
        if (count == 0) return 127;

        var sum: u32 = 0;
        for (0..count) |i| {
            sum += entry.levels[i];
        }
        return @intCast(sum / @as(u32, @intCast(count)));
    }
};

// --- Tests ---

test "parse_audio_level" {
    // Voice activity = true, level = 30
    const level = parseAudioLevel(&[_]u8{0x80 | 30}).?;
    try std.testing.expect(level.voice_activity);
    try std.testing.expectEqual(@as(u7, 30), level.level);

    // Voice activity = false, level = 127 (silence)
    const silence = parseAudioLevel(&[_]u8{127}).?;
    try std.testing.expect(!silence.voice_activity);
    try std.testing.expectEqual(@as(u7, 127), silence.level);
}

test "active_speaker_detection" {
    var detector = ActiveSpeakerDetector.init();

    detector.addProducer(1);
    detector.addProducer(2);

    // Producer 1 is speaking (low level = loud)
    for (0..5) |_| {
        detector.onAudioLevel(1, .{ .voice_activity = true, .level = 20 });
    }

    // Producer 2 is silent (high level = quiet)
    for (0..5) |_| {
        detector.onAudioLevel(2, .{ .voice_activity = false, .level = 100 });
    }

    const speaker = detector.getActiveSpeaker();
    try std.testing.expect(speaker != null);
    try std.testing.expectEqual(@as(u32, 1), speaker.?);
}

test "active_speaker_nobody_speaking" {
    var detector = ActiveSpeakerDetector.init();
    detector.addProducer(1);

    // Only silence
    for (0..5) |_| {
        detector.onAudioLevel(1, .{ .voice_activity = false, .level = 100 });
    }

    const speaker = detector.getActiveSpeaker();
    try std.testing.expect(speaker == null);
}
