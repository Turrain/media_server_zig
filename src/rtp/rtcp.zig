const std = @import("std");

const log = std.log.scoped(.rtcp);

// RTCP packet types (RFC 3550)
pub const PacketType = enum(u8) {
    sr = 200, // Sender Report
    rr = 201, // Receiver Report
    sdes = 202, // Source Description
    bye = 203, // Goodbye
    app = 204, // Application-defined
    rtpfb = 205, // Transport layer feedback (NACK, TWCC)
    psfb = 206, // Payload-specific feedback (PLI, FIR)
    xr = 207, // Extended Reports
    _,
};

// Feedback message types (FMT field)
pub const RtpfbType = enum(u5) {
    nack = 1, // Generic NACK
    twcc = 15, // Transport-wide Congestion Control
    _,
};

pub const PsfbType = enum(u5) {
    pli = 1, // Picture Loss Indication
    sli = 2, // Slice Loss Indication
    rpsi = 3, // Reference Picture Selection Indication
    fir = 4, // Full Intra Request
    _,
};

/// Common RTCP header (4 bytes)
pub const CommonHeader = struct {
    version: u2,
    padding: bool,
    count_or_fmt: u5, // RC for SR/RR, SC for SDES/BYE, FMT for FB
    packet_type: PacketType,
    length_words: u16, // length in 32-bit words minus one
};

/// Parsed RTCP packet (one within a compound packet)
pub const RtcpPacket = struct {
    header: CommonHeader,
    data: []const u8, // raw data after common header
    ssrc: ?u32, // sender/media SSRC (first 4 bytes of data for most types)

    /// Get the total byte length of this RTCP packet (including header)
    pub fn totalLength(self: *const RtcpPacket) usize {
        return (@as(usize, self.header.length_words) + 1) * 4;
    }
};

/// Sender Report data
pub const SenderReport = struct {
    ssrc: u32,
    ntp_timestamp_msw: u32,
    ntp_timestamp_lsw: u32,
    rtp_timestamp: u32,
    sender_packet_count: u32,
    sender_octet_count: u32,
};

/// Receiver Report block (24 bytes)
pub const ReportBlock = struct {
    ssrc: u32,
    fraction_lost: u8,
    cumulative_lost: u24,
    highest_seq: u32,
    jitter: u32,
    last_sr: u32,
    delay_since_last_sr: u32,
};

// u24 is a primitive in Zig 0.15.2

/// NACK entry: PID + BLP (RFC 4585)
pub const NackItem = struct {
    pid: u16, // Packet ID (sequence number of lost packet)
    blp: u16, // Bitmask of following lost packets

    /// Iterate over all lost sequence numbers in this NACK item
    pub fn lostSequenceNumbers(self: NackItem) NackSeqIterator {
        return .{ .pid = self.pid, .blp = self.blp, .bit = 0, .sent_pid = false };
    }
};

pub const NackSeqIterator = struct {
    pid: u16,
    blp: u16,
    bit: u5,
    sent_pid: bool,

    pub fn next(self: *NackSeqIterator) ?u16 {
        if (!self.sent_pid) {
            self.sent_pid = true;
            return self.pid;
        }
        while (self.bit < 16) {
            const b: u4 = @intCast(self.bit);
            self.bit += 1;
            if (self.blp & (@as(u16, 1) << b) != 0) {
                return self.pid +% @as(u16, b) +% 1;
            }
        }
        return null;
    }
};

/// Parse common RTCP header from 4 bytes
pub fn parseCommonHeader(data: []const u8) !CommonHeader {
    if (data.len < 4) return error.PacketTooShort;

    const version: u2 = @truncate(data[0] >> 6);
    if (version != 2) return error.InvalidVersion;

    return CommonHeader{
        .version = version,
        .padding = (data[0] >> 5) & 1 != 0,
        .count_or_fmt = @truncate(data[0] & 0x1F),
        .packet_type = @enumFromInt(data[1]),
        .length_words = std.mem.readInt(u16, data[2..4], .big),
    };
}

/// Iterate over RTCP packets in a compound RTCP packet
pub const CompoundIterator = struct {
    data: []const u8,
    offset: usize,

    pub fn init(data: []const u8) CompoundIterator {
        return .{ .data = data, .offset = 0 };
    }

    pub fn next(self: *CompoundIterator) ?RtcpPacket {
        if (self.offset + 4 > self.data.len) return null;

        const header = parseCommonHeader(self.data[self.offset..]) catch return null;
        const total_len = (@as(usize, header.length_words) + 1) * 4;

        if (self.offset + total_len > self.data.len) return null;

        const pkt_data = self.data[self.offset + 4 .. self.offset + total_len];
        const ssrc: ?u32 = if (pkt_data.len >= 4)
            std.mem.readInt(u32, pkt_data[0..4], .big)
        else
            null;

        const pkt = RtcpPacket{
            .header = header,
            .data = pkt_data,
            .ssrc = ssrc,
        };

        self.offset += total_len;
        return pkt;
    }
};

/// Parse a Sender Report
pub fn parseSenderReport(data: []const u8) !SenderReport {
    if (data.len < 24) return error.PacketTooShort;
    return SenderReport{
        .ssrc = std.mem.readInt(u32, data[0..4], .big),
        .ntp_timestamp_msw = std.mem.readInt(u32, data[4..8], .big),
        .ntp_timestamp_lsw = std.mem.readInt(u32, data[8..12], .big),
        .rtp_timestamp = std.mem.readInt(u32, data[12..16], .big),
        .sender_packet_count = std.mem.readInt(u32, data[16..20], .big),
        .sender_octet_count = std.mem.readInt(u32, data[20..24], .big),
    };
}

/// Parse a Report Block (from SR or RR)
pub fn parseReportBlock(data: []const u8) !ReportBlock {
    if (data.len < 24) return error.PacketTooShort;
    return ReportBlock{
        .ssrc = std.mem.readInt(u32, data[0..4], .big),
        .fraction_lost = data[4],
        .cumulative_lost = @as(u24, data[5]) << 16 | @as(u24, data[6]) << 8 | @as(u24, data[7]),
        .highest_seq = std.mem.readInt(u32, data[8..12], .big),
        .jitter = std.mem.readInt(u32, data[12..16], .big),
        .last_sr = std.mem.readInt(u32, data[16..20], .big),
        .delay_since_last_sr = std.mem.readInt(u32, data[20..24], .big),
    };
}

/// Parse NACK items from an RTPFB NACK packet
pub fn parseNackItems(data: []const u8) NackItemIterator {
    // data starts after the SSRC of sender (4 bytes) and SSRC of media (4 bytes)
    return .{
        .data = if (data.len >= 8) data[8..] else data[data.len..],
        .offset = 0,
    };
}

pub const NackItemIterator = struct {
    data: []const u8,
    offset: usize,

    pub fn next(self: *NackItemIterator) ?NackItem {
        if (self.offset + 4 > self.data.len) return null;
        const item = NackItem{
            .pid = std.mem.readInt(u16, self.data[self.offset..][0..2], .big),
            .blp = std.mem.readInt(u16, self.data[self.offset + 2 ..][0..2], .big),
        };
        self.offset += 4;
        return item;
    }
};

/// Build a PLI (Picture Loss Indication) RTCP packet
pub fn buildPli(buf: []u8, sender_ssrc: u32, media_ssrc: u32) !usize {
    if (buf.len < 12) return error.BufferTooSmall;
    // Header: V=2, P=0, FMT=1 (PLI), PT=206 (PSFB), length=2
    buf[0] = 0x80 | 1; // V=2, FMT=1
    buf[1] = @intFromEnum(PacketType.psfb);
    std.mem.writeInt(u16, buf[2..4], 2, .big); // length = 2 words
    std.mem.writeInt(u32, buf[4..8], sender_ssrc, .big);
    std.mem.writeInt(u32, buf[8..12], media_ssrc, .big);
    return 12;
}

/// Build a FIR (Full Intra Request) RTCP packet
pub fn buildFir(buf: []u8, sender_ssrc: u32, media_ssrc: u32, seq_nr: u8) !usize {
    if (buf.len < 20) return error.BufferTooSmall;
    // Header: V=2, P=0, FMT=4 (FIR), PT=206 (PSFB), length=4
    buf[0] = 0x80 | 4; // V=2, FMT=4
    buf[1] = @intFromEnum(PacketType.psfb);
    std.mem.writeInt(u16, buf[2..4], 4, .big);
    std.mem.writeInt(u32, buf[4..8], sender_ssrc, .big);
    std.mem.writeInt(u32, buf[8..12], 0, .big); // media SSRC = 0 for FIR
    // FCI
    std.mem.writeInt(u32, buf[12..16], media_ssrc, .big);
    buf[16] = seq_nr;
    buf[17] = 0;
    buf[18] = 0;
    buf[19] = 0;
    return 20;
}

/// Build a generic NACK packet
pub fn buildNack(buf: []u8, sender_ssrc: u32, media_ssrc: u32, items: []const NackItem) !usize {
    const total = 12 + items.len * 4;
    if (buf.len < total) return error.BufferTooSmall;

    buf[0] = 0x80 | 1; // V=2, FMT=1 (NACK)
    buf[1] = @intFromEnum(PacketType.rtpfb);
    std.mem.writeInt(u16, buf[2..4], @intCast(2 + items.len), .big);
    std.mem.writeInt(u32, buf[4..8], sender_ssrc, .big);
    std.mem.writeInt(u32, buf[8..12], media_ssrc, .big);

    for (items, 0..) |item, i| {
        const off = 12 + i * 4;
        std.mem.writeInt(u16, buf[off..][0..2], item.pid, .big);
        std.mem.writeInt(u16, buf[off + 2 ..][0..2], item.blp, .big);
    }

    return total;
}

// --- Tests ---

test "parse_compound_rtcp" {
    // Build a compound packet: SR + SDES
    var buf: [100]u8 = undefined;

    // SR: V=2, RC=0, PT=200, length=6 (28 bytes total)
    buf[0] = 0x80;
    buf[1] = 200;
    std.mem.writeInt(u16, buf[2..4], 6, .big);
    std.mem.writeInt(u32, buf[4..8], 0x11111111, .big); // SSRC
    // NTP, RTP ts, counts (20 bytes)
    @memset(buf[8..28], 0);

    // SDES: V=2, SC=1, PT=202, length=3 (16 bytes)
    buf[28] = 0x81;
    buf[29] = 202;
    std.mem.writeInt(u16, buf[30..32], 3, .big);
    @memset(buf[32..44], 0);

    var iter = CompoundIterator.init(buf[0..44]);

    // First packet: SR
    const sr_pkt = iter.next().?;
    try std.testing.expectEqual(PacketType.sr, sr_pkt.header.packet_type);
    try std.testing.expectEqual(@as(u32, 0x11111111), sr_pkt.ssrc.?);

    // Second packet: SDES
    const sdes_pkt = iter.next().?;
    try std.testing.expectEqual(PacketType.sdes, sdes_pkt.header.packet_type);

    // No more
    try std.testing.expect(iter.next() == null);
}

test "build_and_parse_pli" {
    var buf: [12]u8 = undefined;
    const len = try buildPli(&buf, 0xAAAAAAAA, 0xBBBBBBBB);
    try std.testing.expectEqual(@as(usize, 12), len);

    const header = try parseCommonHeader(&buf);
    try std.testing.expectEqual(PacketType.psfb, header.packet_type);
    try std.testing.expectEqual(@as(u5, 1), header.count_or_fmt); // PLI
}

test "nack_item_iterator" {
    const item = NackItem{ .pid = 100, .blp = 0b0000_0000_0000_0101 }; // lost: 100, 101, 103
    var iter = item.lostSequenceNumbers();

    try std.testing.expectEqual(@as(u16, 100), iter.next().?);
    try std.testing.expectEqual(@as(u16, 101), iter.next().?);
    try std.testing.expectEqual(@as(u16, 103), iter.next().?);
    try std.testing.expect(iter.next() == null);
}

test "build_nack" {
    var buf: [20]u8 = undefined;
    const items = [_]NackItem{
        .{ .pid = 50, .blp = 0x0003 },
    };
    const len = try buildNack(&buf, 0x11, 0x22, &items);
    try std.testing.expectEqual(@as(usize, 16), len);
}
