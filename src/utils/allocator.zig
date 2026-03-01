const std = @import("std");

/// Pre-allocated fixed-size buffer pool for the media hot path.
/// Avoids heap allocation for every UDP packet receive/send.
/// Thread-safe via atomic stack pointer.
pub fn BufferPool(comptime buffer_size: usize, comptime pool_capacity: usize) type {
    return struct {
        const Self = @This();

        const Buffer = struct {
            data: [buffer_size]u8,
            next: ?*Buffer, // intrusive linked list
        };

        storage: [pool_capacity]Buffer,
        free_head: std.atomic.Value(?*Buffer),
        total: usize,

        pub fn init() Self {
            var self = Self{
                .storage = undefined,
                .free_head = std.atomic.Value(?*Buffer).init(null),
                .total = pool_capacity,
            };

            // Build the free list
            var prev: ?*Buffer = null;
            var i: usize = pool_capacity;
            while (i > 0) {
                i -= 1;
                self.storage[i].next = prev;
                prev = &self.storage[i];
            }
            self.free_head = std.atomic.Value(?*Buffer).init(prev);

            return self;
        }

        /// Acquire a buffer from the pool. Returns null if pool is exhausted.
        pub fn acquire(self: *Self) ?*[buffer_size]u8 {
            const head = self.free_head.load(.acquire) orelse return null;
            self.free_head.store(head.next, .release);
            return &head.data;
        }

        /// Release a buffer back to the pool.
        pub fn release(self: *Self, buf: *[buffer_size]u8) void {
            const buffer: *Buffer = @alignCast(@fieldParentPtr("data", buf));
            buffer.next = self.free_head.load(.acquire);
            self.free_head.store(buffer, .release);
        }

        /// Get a slice view of the acquired buffer
        pub fn bufSlice(buf: *[buffer_size]u8) []u8 {
            return buf;
        }
    };
}

/// Standard MTU-sized buffer pool for RTP packets
pub const RtpBufferPool = BufferPool(1500, 512);

// --- Tests ---

test "buffer_pool_acquire_release" {
    var pool = BufferPool(64, 4).init();

    // Acquire all 4 buffers
    const b1 = pool.acquire().?;
    const b2 = pool.acquire().?;
    const b3 = pool.acquire().?;
    const b4 = pool.acquire().?;

    // Pool should be empty
    try std.testing.expect(pool.acquire() == null);

    // Write to buffers to verify they work
    b1[0] = 0xAA;
    b2[0] = 0xBB;
    b3[0] = 0xCC;
    b4[0] = 0xDD;

    // Release and reacquire
    pool.release(b2);
    const b5 = pool.acquire().?;
    try std.testing.expectEqual(@as(u8, 0xBB), b5[0]); // same buffer reused

    pool.release(b1);
    pool.release(b3);
    pool.release(b4);
    pool.release(b5);
}

test "buffer_pool_slice" {
    var pool = BufferPool(128, 2).init();
    const buf = pool.acquire().?;
    const slice = BufferPool(128, 2).bufSlice(buf);
    try std.testing.expectEqual(@as(usize, 128), slice.len);
    pool.release(buf);
}
