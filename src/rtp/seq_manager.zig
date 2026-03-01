const std = @import("std");

/// Manages sequence number rewriting for consumer forwarding.
/// Ensures the consumer sees a contiguous sequence number stream even when:
/// - Producer packets are lost (gaps)
/// - Consumer was paused and resumed
/// - Simulcast layer switching changes the source
pub const SeqManager = struct {
    base_in: i32,
    base_out: i32,
    max_out: i32,
    delta: i32,
    initialized: bool,

    pub fn init() SeqManager {
        return .{
            .base_in = 0,
            .base_out = 0,
            .max_out = -1,
            .delta = 0,
            .initialized = false,
        };
    }

    /// Map an input sequence number to an output sequence number
    pub fn input(self: *SeqManager, seq: u16) u16 {
        const in_val: i32 = @intCast(seq);

        if (!self.initialized) {
            self.initialized = true;
            self.base_in = in_val;
            self.base_out = in_val;
            self.delta = 0;
            self.max_out = in_val;
            return seq;
        }

        const out_val = in_val + self.delta;
        // Wrap to u16
        const out_seq: u16 = @truncate(@as(u32, @bitCast(out_val)));

        // Track max output for sync
        const out_i32: i32 = @intCast(out_seq);
        if (self.max_out < 0 or isNewerSeq(out_seq, @truncate(@as(u32, @bitCast(self.max_out))))) {
            self.max_out = out_i32;
        }

        return out_seq;
    }

    /// Record that a packet was dropped (paused, filtered, etc.)
    /// Adjusts delta so next packet's output seq is contiguous
    pub fn drop(self: *SeqManager) void {
        self.delta -= 1;
    }

    /// Sync to a new input stream (e.g., simulcast layer switch)
    /// The next input sequence number will map to max_out + 1
    pub fn sync(self: *SeqManager, new_base_in: u16) void {
        if (self.max_out < 0) {
            self.delta = 0;
            return;
        }
        self.delta = self.max_out + 1 - @as(i32, @intCast(new_base_in));
    }

    /// Get the current max output sequence number
    pub fn getMaxOutput(self: *const SeqManager) ?u16 {
        if (self.max_out < 0) return null;
        return @truncate(@as(u32, @bitCast(self.max_out)));
    }
};

/// Compare two sequence numbers accounting for rollover (RFC 3550 Appendix A.1)
pub fn isNewerSeq(s1: u16, s2: u16) bool {
    // s1 is "newer" than s2 if s1 - s2 interpreted as signed is positive
    const diff: i16 = @bitCast(s1 -% s2);
    return diff > 0;
}

/// Unwrap a u16 sequence number relative to a reference, producing an i64
pub fn unwrapSeq(seq: u16, ref: u16) i64 {
    const diff: i16 = @bitCast(seq -% ref);
    return @as(i64, diff);
}

// --- Tests ---

test "seq_manager_basic" {
    var sm = SeqManager.init();

    // First packet initializes
    try std.testing.expectEqual(@as(u16, 100), sm.input(100));
    try std.testing.expectEqual(@as(u16, 101), sm.input(101));
    try std.testing.expectEqual(@as(u16, 102), sm.input(102));
}

test "seq_manager_drop" {
    var sm = SeqManager.init();

    try std.testing.expectEqual(@as(u16, 100), sm.input(100));
    try std.testing.expectEqual(@as(u16, 101), sm.input(101));

    // Drop a packet (consumer paused for one packet)
    sm.drop();

    // Next input should produce contiguous output
    try std.testing.expectEqual(@as(u16, 102), sm.input(103));
    try std.testing.expectEqual(@as(u16, 103), sm.input(104));
}

test "seq_manager_sync" {
    var sm = SeqManager.init();

    try std.testing.expectEqual(@as(u16, 10), sm.input(10));
    try std.testing.expectEqual(@as(u16, 11), sm.input(11));
    try std.testing.expectEqual(@as(u16, 12), sm.input(12));

    // Simulate layer switch: new stream starts at seq 500
    sm.sync(500);

    // Should continue from where we left off (13)
    try std.testing.expectEqual(@as(u16, 13), sm.input(500));
    try std.testing.expectEqual(@as(u16, 14), sm.input(501));
}

test "seq_manager_rollover" {
    var sm = SeqManager.init();

    // Start near rollover point
    try std.testing.expectEqual(@as(u16, 65534), sm.input(65534));
    try std.testing.expectEqual(@as(u16, 65535), sm.input(65535));
    try std.testing.expectEqual(@as(u16, 0), sm.input(0));
    try std.testing.expectEqual(@as(u16, 1), sm.input(1));
}

test "isNewerSeq" {
    try std.testing.expect(isNewerSeq(2, 1));
    try std.testing.expect(!isNewerSeq(1, 2));
    // Rollover: 0 is newer than 65535
    try std.testing.expect(isNewerSeq(0, 65535));
    try std.testing.expect(!isNewerSeq(65535, 0));
    // Same
    try std.testing.expect(!isNewerSeq(5, 5));
}
