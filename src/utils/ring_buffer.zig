const std = @import("std");

/// Lock-free Single-Producer Single-Consumer (SPSC) ring buffer.
/// Used for inter-thread communication between signaling and worker threads.
/// One thread writes (producer), another reads (consumer). No locks needed.
pub fn SpscRingBuffer(comptime T: type, comptime capacity: usize) type {
    // Capacity must be power of 2 for efficient modulo via bitmask
    comptime {
        if (capacity == 0 or (capacity & (capacity - 1)) != 0) {
            @compileError("SpscRingBuffer capacity must be a power of 2");
        }
    }

    const mask = capacity - 1;

    return struct {
        const Self = @This();

        buffer: [capacity]T,
        // Atomic indices for lock-free operation
        write_index: std.atomic.Value(usize),
        read_index: std.atomic.Value(usize),

        pub fn init() Self {
            return .{
                .buffer = undefined,
                .write_index = std.atomic.Value(usize).init(0),
                .read_index = std.atomic.Value(usize).init(0),
            };
        }

        /// Try to push an item. Returns false if the buffer is full.
        /// Only safe to call from the producer thread.
        pub fn push(self: *Self, item: T) bool {
            const write = self.write_index.load(.acquire);
            const read = self.read_index.load(.acquire);

            // Full when write is one full cycle ahead of read
            if (write -% read >= capacity) return false;

            self.buffer[write & mask] = item;
            self.write_index.store(write +% 1, .release);
            return true;
        }

        /// Try to pop an item. Returns null if the buffer is empty.
        /// Only safe to call from the consumer thread.
        pub fn pop(self: *Self) ?T {
            const read = self.read_index.load(.acquire);
            const write = self.write_index.load(.acquire);

            if (read == write) return null; // empty

            const item = self.buffer[read & mask];
            self.read_index.store(read +% 1, .release);
            return item;
        }

        /// Check if the buffer is empty (can be called from either thread)
        pub fn isEmpty(self: *const Self) bool {
            return self.read_index.load(.acquire) == self.write_index.load(.acquire);
        }

        /// Get the number of items in the buffer (approximate, can be called from either thread)
        pub fn count(self: *const Self) usize {
            const write = self.write_index.load(.acquire);
            const read = self.read_index.load(.acquire);
            return write -% read;
        }
    };
}

/// Command types for signaling -> worker communication
pub const WorkerCommand = union(enum) {
    create_producer: struct {
        room_id: u32,
        ssrc: u32,
        payload_type: u7,
        kind: u8, // 0=audio, 1=video
    },
    close_producer: struct {
        producer_id: u32,
    },
    create_consumer: struct {
        room_id: u32,
        producer_id: u32,
        mapped_ssrc: u32,
    },
    close_consumer: struct {
        consumer_id: u32,
    },
};

/// Event types for worker -> signaling communication
pub const WorkerEvent = union(enum) {
    producer_created: struct {
        producer_id: u32,
        ssrc: u32,
    },
    consumer_created: struct {
        consumer_id: u32,
    },
    active_speaker: struct {
        producer_id: u32,
    },
    dtls_connected: void,
    producer_score: struct {
        producer_id: u32,
        score: u8,
    },
};

/// Standard command queue (signaling -> worker)
pub const CommandQueue = SpscRingBuffer(WorkerCommand, 256);

/// Standard event queue (worker -> signaling)
pub const EventQueue = SpscRingBuffer(WorkerEvent, 256);

// --- Tests ---

test "spsc_ring_buffer_basic" {
    var rb = SpscRingBuffer(u32, 8).init();

    try std.testing.expect(rb.isEmpty());
    try std.testing.expectEqual(@as(usize, 0), rb.count());

    try std.testing.expect(rb.push(42));
    try std.testing.expect(rb.push(43));
    try std.testing.expectEqual(@as(usize, 2), rb.count());

    try std.testing.expectEqual(@as(u32, 42), rb.pop().?);
    try std.testing.expectEqual(@as(u32, 43), rb.pop().?);
    try std.testing.expect(rb.pop() == null);
    try std.testing.expect(rb.isEmpty());
}

test "spsc_ring_buffer_full" {
    var rb = SpscRingBuffer(u32, 4).init();

    try std.testing.expect(rb.push(1));
    try std.testing.expect(rb.push(2));
    try std.testing.expect(rb.push(3));
    try std.testing.expect(rb.push(4));
    // Full — should fail
    try std.testing.expect(!rb.push(5));

    // Pop one, then push should work
    _ = rb.pop();
    try std.testing.expect(rb.push(5));
}

test "spsc_ring_buffer_wraparound" {
    var rb = SpscRingBuffer(u8, 4).init();

    // Fill and drain multiple times to test wraparound
    for (0..20) |i| {
        try std.testing.expect(rb.push(@intCast(i % 256)));
        try std.testing.expectEqual(@as(u8, @intCast(i % 256)), rb.pop().?);
    }
}

test "worker_command_queue" {
    var q = CommandQueue.init();

    try std.testing.expect(q.push(.{ .create_producer = .{
        .room_id = 1,
        .ssrc = 1000,
        .payload_type = 111,
        .kind = 0,
    } }));

    const cmd = q.pop().?;
    switch (cmd) {
        .create_producer => |p| {
            try std.testing.expectEqual(@as(u32, 1), p.room_id);
            try std.testing.expectEqual(@as(u32, 1000), p.ssrc);
        },
        else => unreachable,
    }
}
