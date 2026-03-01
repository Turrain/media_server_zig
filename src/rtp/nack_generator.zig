const std = @import("std");
const seq_manager = @import("seq_manager.zig");
const rtcp = @import("rtcp.zig");

/// Tracks received sequence numbers and generates NACK requests for missing packets
pub const NackGenerator = struct {
    // Sliding window of received packets (bitmap)
    // We track a window of 512 sequence numbers
    const WINDOW_SIZE: u16 = 512;

    received: [WINDOW_SIZE / 8]u8, // bitmap
    max_seq: u16,
    max_seq_set: bool,
    nack_list: std.ArrayListUnmanaged(u16),

    pub fn init() NackGenerator {
        return .{
            .received = std.mem.zeroes([WINDOW_SIZE / 8]u8),
            .max_seq = 0,
            .max_seq_set = false,
            .nack_list = .empty,
        };
    }

    pub fn deinit(self: *NackGenerator, allocator: std.mem.Allocator) void {
        self.nack_list.deinit(allocator);
    }

    /// Process a received sequence number
    pub fn processSeq(self: *NackGenerator, allocator: std.mem.Allocator, seq: u16) !void {
        if (!self.max_seq_set) {
            self.max_seq = seq;
            self.max_seq_set = true;
            self.markReceived(seq);
            return;
        }

        if (seq_manager.isNewerSeq(seq, self.max_seq)) {
            // New packet ahead — mark gap as missing
            var s = self.max_seq +% 1;
            while (s != seq) : (s +%= 1) {
                if (!self.isReceived(s)) {
                    try self.nack_list.append(allocator, s);
                }
            }
            self.max_seq = seq;
        } else {
            // Late arrival — remove from NACK list if present
            self.removeFromNackList(seq);
        }

        self.markReceived(seq);
    }

    fn markReceived(self: *NackGenerator, seq: u16) void {
        const idx = seq % WINDOW_SIZE;
        self.received[idx / 8] |= @as(u8, 1) << @truncate(idx % 8);
    }

    fn isReceived(self: *const NackGenerator, seq: u16) bool {
        const idx = seq % WINDOW_SIZE;
        return self.received[idx / 8] & (@as(u8, 1) << @truncate(idx % 8)) != 0;
    }

    fn removeFromNackList(self: *NackGenerator, seq: u16) void {
        var i: usize = 0;
        while (i < self.nack_list.items.len) {
            if (self.nack_list.items[i] == seq) {
                _ = self.nack_list.swapRemove(i);
                return;
            }
            i += 1;
        }
    }

    /// Get pending NACK items (groups consecutive losses into NackItem structs)
    pub fn getNackItems(self: *const NackGenerator, out: []rtcp.NackItem) usize {
        if (self.nack_list.items.len == 0) return 0;

        var count: usize = 0;
        var i: usize = 0;

        while (i < self.nack_list.items.len and count < out.len) {
            const pid = self.nack_list.items[i];
            var blp: u16 = 0;
            i += 1;

            // Check the next 16 sequence numbers for grouping
            while (i < self.nack_list.items.len) {
                const diff = self.nack_list.items[i] -% pid;
                if (diff >= 1 and diff <= 16) {
                    blp |= @as(u16, 1) << @as(u4, @truncate(diff - 1));
                    i += 1;
                } else {
                    break;
                }
            }

            out[count] = .{ .pid = pid, .blp = blp };
            count += 1;
        }

        return count;
    }

    /// Clear all pending NACKs
    pub fn clearNacks(self: *NackGenerator) void {
        self.nack_list.clearRetainingCapacity();
    }
};

// --- Tests ---

test "nack_generator_no_loss" {
    var ng = NackGenerator.init();
    defer ng.deinit(std.testing.allocator);

    try ng.processSeq(std.testing.allocator, 1);
    try ng.processSeq(std.testing.allocator, 2);
    try ng.processSeq(std.testing.allocator, 3);

    try std.testing.expectEqual(@as(usize, 0), ng.nack_list.items.len);
}

test "nack_generator_single_loss" {
    var ng = NackGenerator.init();
    defer ng.deinit(std.testing.allocator);

    try ng.processSeq(std.testing.allocator, 1);
    // seq 2 is missing
    try ng.processSeq(std.testing.allocator, 3);

    try std.testing.expectEqual(@as(usize, 1), ng.nack_list.items.len);
    try std.testing.expectEqual(@as(u16, 2), ng.nack_list.items[0]);
}

test "nack_generator_late_arrival" {
    var ng = NackGenerator.init();
    defer ng.deinit(std.testing.allocator);

    try ng.processSeq(std.testing.allocator, 1);
    try ng.processSeq(std.testing.allocator, 3); // 2 is missing
    try std.testing.expectEqual(@as(usize, 1), ng.nack_list.items.len);

    // Late arrival of seq 2
    try ng.processSeq(std.testing.allocator, 2);
    try std.testing.expectEqual(@as(usize, 0), ng.nack_list.items.len);
}

test "nack_generator_get_items" {
    var ng = NackGenerator.init();
    defer ng.deinit(std.testing.allocator);

    try ng.processSeq(std.testing.allocator, 1);
    // Missing: 2, 3, 4
    try ng.processSeq(std.testing.allocator, 5);

    var items: [8]rtcp.NackItem = undefined;
    const count = ng.getNackItems(&items);

    try std.testing.expect(count >= 1);
    try std.testing.expectEqual(@as(u16, 2), items[0].pid);
}
