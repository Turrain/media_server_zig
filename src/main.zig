const std = @import("std");
const tardy = @import("tardy");

const openssl = @import("dtls/openssl_bindings.zig");
const srtp_bindings = @import("dtls/srtp_bindings.zig");
const stun = @import("ice/stun.zig");
const IceServer = @import("ice/ice_server.zig").IceServer;
const DtlsContext = @import("dtls/dtls_transport.zig").DtlsContext;
const DtlsTransport = @import("dtls/dtls_transport.zig").DtlsTransport;
const SrtpSession = @import("dtls/srtp_session.zig").SrtpSession;
const http = @import("signaling/http_server.zig");
const ws = @import("signaling/websocket.zig");
const api = @import("signaling/router_api.zig");
const RoomManager = @import("room/room.zig").RoomManager;
const Room = @import("room/room.zig").Room;
const rtp_packet = @import("rtp/packet.zig");
const ServerConfig = @import("utils/config.zig").ServerConfig;
const peer_transport = @import("transport/peer_transport.zig");
const PeerTransport = peer_transport.PeerTransport;
const ConsumerSendCtx = peer_transport.ConsumerSendCtx;

const log = std.log.scoped(.media_server);

pub const std_options: std.Options = .{
    .log_level = .info,
};

/// Packet classification per RFC 7983
const PacketType = enum {
    stun_msg,
    dtls,
    rtp_rtcp,
    unknown,

    pub fn classify(data: []const u8) PacketType {
        if (data.len == 0) return .unknown;
        const first = data[0];
        if (first <= 3) return .stun_msg;
        if (first >= 20 and first <= 63) return .dtls;
        if (first >= 128 and first <= 191) return .rtp_rtcp;
        return .unknown;
    }
};

const ServerContext = struct {
    ice: IceServer,
    dtls_ctx: DtlsContext,
    socket_handle: std.posix.socket_t,
    allocator: std.mem.Allocator,
    src_addr: std.posix.sockaddr.storage,
    addr_len: std.posix.socklen_t,
    room_mgr: RoomManager,
    api_ctx: api.ApiContext,
    // Per-peer transports keyed by address
    peer_transports: std.AutoHashMapUnmanaged(u64, *PeerTransport),
    decrypt_gen: u32,
    // RTP miss-path hint cache: IPv4 -> most recent addr key
    ip_hint_map: std.AutoHashMapUnmanaged(u32, u64),
    ip_hint_last_ip: u32,
    ip_hint_last_key: u64,
    ip_hint_last_valid: bool,
    // Hot-path RTP routing cache: SSRC -> Room
    ssrc_room_cache: std.AutoHashMapUnmanaged(u32, *Room),
    // Negative cache for unknown SSRCs to avoid repeated room scans on misses.
    ssrc_miss_cache: std.AutoHashMapUnmanaged(u32, void),
    // TCP signaling server
    tcp_socket: tardy.Socket,
    fingerprint_str: [256]u8,
    fingerprint_len: usize,
};

fn deinitPeerTransports(ctx: *ServerContext) void {
    // Guard against duplicate map entries pointing to the same PeerTransport.
    var destroyed_ptrs: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer destroyed_ptrs.deinit(ctx.allocator);

    var iter = ctx.peer_transports.iterator();
    while (iter.next()) |entry| {
        const pt = entry.value_ptr.*;
        const pt_addr = @intFromPtr(pt);
        const gop = destroyed_ptrs.getOrPut(ctx.allocator, pt_addr) catch continue;
        if (gop.found_existing) continue;

        pt.deinit(ctx.allocator);
        ctx.allocator.destroy(pt);
    }

    ctx.peer_transports.deinit(ctx.allocator);
}

fn routeRtpToRoom(ctx: *ServerContext, pkt: *rtp_packet.Packet) ?*Room {
    const ssrc = pkt.header.ssrc;

    // Negative cache: known miss, skip room scan.
    if (ctx.ssrc_miss_cache.contains(ssrc)) return null;

    // Fast path: cached room lookup
    if (ctx.ssrc_room_cache.get(ssrc)) |room| {
        if (room.router.routeRtpPacket(pkt)) {
            _ = ctx.ssrc_miss_cache.remove(ssrc);
            return room;
        }
        _ = ctx.ssrc_room_cache.remove(ssrc);
    }

    // Slow path: scan rooms once, then cache
    var room_iter = ctx.room_mgr.rooms.iterator();
    while (room_iter.next()) |entry| {
        const room = entry.value_ptr.*;
        if (room.router.routeRtpPacket(pkt)) {
            ctx.ssrc_room_cache.put(ctx.allocator, ssrc, room) catch {};
            _ = ctx.ssrc_miss_cache.remove(ssrc);
            return room;
        }
    }
    ctx.ssrc_miss_cache.put(ctx.allocator, ssrc, {}) catch {};
    return null;
}

fn ipv4FromSockaddr(addr: *const std.posix.sockaddr.storage) ?u32 {
    const sa: *const std.posix.sockaddr = @ptrCast(addr);
    if (sa.family != std.posix.AF.INET) return null;
    const in: *const std.posix.sockaddr.in = @alignCast(@ptrCast(sa));
    return in.addr;
}

fn tryDecryptWithTransport(
    pt: *PeerTransport,
    encrypted_data: []const u8,
    pkt_buf: []u8,
    pkt_len: *usize,
    is_rtcp: bool,
) bool {
    const srtp_recv = if (pt.srtp_recv) |*s| s else return false;
    if (encrypted_data.len > pkt_buf.len) return false;

    @memcpy(pkt_buf[0..encrypted_data.len], encrypted_data);
    pkt_len.* = encrypted_data.len;

    if (is_rtcp) {
        srtp_recv.unprotectRtcp(pkt_buf, pkt_len) catch return false;
    } else {
        srtp_recv.unprotectRtp(pkt_buf, pkt_len) catch return false;
    }
    return true;
}

fn lookupIpHint(ctx: *ServerContext, ip: u32) ?u64 {
    if (ctx.ip_hint_last_valid and ctx.ip_hint_last_ip == ip) {
        return ctx.ip_hint_last_key;
    }
    if (ctx.ip_hint_map.get(ip)) |key| {
        ctx.ip_hint_last_ip = ip;
        ctx.ip_hint_last_key = key;
        ctx.ip_hint_last_valid = true;
        return key;
    }
    return null;
}

fn updateIpHint(ctx: *ServerContext, ip: u32, key: u64) void {
    if (ctx.ip_hint_last_valid and ctx.ip_hint_last_ip == ip and ctx.ip_hint_last_key == key) {
        return;
    }
    if (ctx.ip_hint_map.get(ip)) |existing| {
        if (existing == key) {
            ctx.ip_hint_last_ip = ip;
            ctx.ip_hint_last_key = key;
            ctx.ip_hint_last_valid = true;
            return;
        }
    }
    ctx.ip_hint_map.put(ctx.allocator, ip, key) catch {};
    ctx.ip_hint_last_ip = ip;
    ctx.ip_hint_last_key = key;
    ctx.ip_hint_last_valid = true;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const config = ServerConfig.loadFromFile(allocator, "config.json");

    log.info("zig media server starting", .{});
    log.info("  media port:     {d}", .{config.media_port});
    log.info("  signaling port: {d}", .{config.signaling_port});

    // Initialize libsrtp2
    const srtp_status = srtp_bindings.srtp_init();
    if (srtp_status != srtp_bindings.srtp_err_status_ok) return error.SrtpInitFailed;
    defer _ = srtp_bindings.srtp_shutdown();
    log.info("libsrtp2 initialized", .{});

    // Initialize DTLS context
    var dtls_ctx = try DtlsContext.init();
    defer dtls_ctx.deinit();

    var fp_buf: [256]u8 = undefined;
    const fp_str = try dtls_ctx.getFingerprintString(&fp_buf);
    log.info("DTLS fingerprint: {s}", .{fp_str});

    // Create UDP socket for media
    var udp_socket = try tardy.Socket.init(.{ .udp = .{
        .host = "0.0.0.0",
        .port = config.media_port,
    } });
    try udp_socket.bind();
    log.info("UDP media socket bound on port {d}", .{config.media_port});

    // Create TCP socket for signaling
    var tcp_socket = try tardy.Socket.init(.{ .tcp = .{
        .host = "0.0.0.0",
        .port = config.signaling_port,
    } });
    try tcp_socket.bind();
    try tcp_socket.listen(128);
    log.info("TCP signaling socket listening on port {d}", .{config.signaling_port});

    // Initialize ICE server
    var ice = IceServer.init(allocator);
    defer ice.deinit();
    try ice.addLocalCandidate(try std.net.Address.parseIp4(config.server_ip, config.media_port));
    log.info("ICE ufrag={s}", .{ice.getLocalUfrag()});

    // Build server context (heap-allocated to avoid copy issues with self-referential pointers)
    var ctx = try allocator.create(ServerContext);
    defer allocator.destroy(ctx);

    var fp_stored: [256]u8 = undefined;
    @memcpy(fp_stored[0..fp_str.len], fp_str);

    ctx.* = ServerContext{
        .ice = ice,
        .dtls_ctx = dtls_ctx,
        .socket_handle = udp_socket.handle,
        .allocator = allocator,
        .src_addr = undefined,
        .addr_len = @sizeOf(std.posix.sockaddr.storage),
        .room_mgr = RoomManager.init(allocator),
        .api_ctx = undefined,
        .peer_transports = .empty,
        .decrypt_gen = 1,
        .ip_hint_map = .empty,
        .ip_hint_last_ip = 0,
        .ip_hint_last_key = 0,
        .ip_hint_last_valid = false,
        .ssrc_room_cache = .empty,
        .ssrc_miss_cache = .empty,
        .tcp_socket = tcp_socket,
        .fingerprint_str = fp_stored,
        .fingerprint_len = fp_str.len,
    };

    ctx.api_ctx = .{
        .room_mgr = &ctx.room_mgr,
        .allocator = allocator,
        .ice_ufrag = ice.getLocalUfrag(),
        .ice_pwd = ice.getLocalPwd(),
        .fingerprint = ctx.fingerprint_str[0..ctx.fingerprint_len],
        .server_ip = config.server_ip,
        .media_port = config.media_port,
        .peer_transports = &ctx.peer_transports,
        .ssrc_room_cache = &ctx.ssrc_room_cache,
        .ssrc_miss_cache = &ctx.ssrc_miss_cache,
        .socket_handle = udp_socket.handle,
    };

    defer {
        deinitPeerTransports(ctx);
        ctx.ip_hint_map.deinit(allocator);
        ctx.ssrc_room_cache.deinit(allocator);
        ctx.ssrc_miss_cache.deinit(allocator);
        ctx.room_mgr.deinit();
    }

    // Start Tardy runtime
    var rt = try tardy.Tardy(.auto).init(allocator, .{
        .threading = .single,
        .pooling = .grow,
        .size_tasks_initial = 1024,
        .size_aio_reap_max = 256,
    });
    defer rt.deinit();

    log.info("starting event loop", .{});
    try rt.entry(ctx, entryFn);
}

fn entryFn(runtime: *tardy.Runtime, ctx: *ServerContext) !void {
    // Spawn UDP media handler
    try runtime.spawn(.{ runtime, ctx }, udpRecvFrame, 1048576);
    // Spawn TCP signaling handler
    try runtime.spawn(.{ runtime, ctx }, tcpAcceptFrame, 1048576);
}

fn tcpAcceptFrame(rt: *tardy.Runtime, ctx: *ServerContext) !void {
    log.info("HTTP signaling server ready", .{});

    while (true) {
        const client = ctx.tcp_socket.accept(rt) catch |e| {
            log.err("TCP accept error: {any}", .{e});
            continue;
        };

        // Spawn a new frame to handle this client connection
        try rt.spawn(.{ rt, ctx, client }, tcpClientFrame, 1048576);
    }
}

fn tcpClientFrame(rt: *tardy.Runtime, ctx: *ServerContext, client: tardy.Socket) !void {
    defer client.close_blocking();

    var recv_buf: [16384]u8 = undefined;
    var recv_len: usize = 0;

    // Read HTTP request
    while (recv_len < recv_buf.len) {
        const n = client.recv(rt, recv_buf[recv_len..]) catch |e| {
            log.debug("client recv error: {any}", .{e});
            return;
        };
        recv_len += n;

        // Try to parse the HTTP request
        if (http.parseRequest(recv_buf[0..recv_len])) |result| {
            const req = &result.request;

            // Check for WebSocket upgrade
            if (http.isWebSocketUpgrade(req)) {
                try handleWebSocket(rt, ctx, client, req, recv_buf[result.consumed..recv_len]);
                return;
            }

            // Handle HTTP request (260KB for static file serving)
            var resp_buf: [266240]u8 = undefined;
            const response = api.handleRequest(&ctx.api_ctx, req, &resp_buf) catch |e| {
                log.err("API error: {any}", .{e});
                const err_resp = http.Response.json(500, "{\"error\":\"internal error\"}");
                const err_data = err_resp.serialize(&resp_buf) catch return;
                _ = client.send(rt, err_data) catch {};
                return;
            };

            _ = client.send(rt, response) catch {};
            return;
        }
    }
}

fn handleWebSocket(
    rt: *tardy.Runtime,
    ctx: *ServerContext,
    client: tardy.Socket,
    req: *const http.Request,
    remaining: []const u8,
) !void {
    _ = ctx;

    // Send upgrade response
    var upgrade_buf: [512]u8 = undefined;
    const upgrade_resp = try ws.buildUpgradeResponse(&upgrade_buf, req.headers.sec_websocket_key.?);
    _ = try client.send(rt, upgrade_resp);

    log.info("WebSocket connection upgraded", .{});

    // WebSocket message loop
    var recv_buf: [16384]u8 = undefined;
    var recv_len: usize = 0;

    // Copy any remaining data from HTTP parsing
    if (remaining.len > 0 and remaining.len <= recv_buf.len) {
        @memcpy(recv_buf[0..remaining.len], remaining);
        recv_len = remaining.len;
    }

    while (true) {
        // Read more data
        const n = client.recv(rt, recv_buf[recv_len..]) catch return;
        recv_len += n;

        // Try to parse WebSocket frames
        while (true) {
            const frame = ws.parseFrame(recv_buf[0..recv_len]) orelse break;

            // Unmask the payload (client messages are always masked)
            var payload_copy: [16384]u8 = undefined;
            if (frame.payload.len > payload_copy.len) break;
            @memcpy(payload_copy[0..frame.payload.len], frame.payload);
            ws.unmaskPayload(payload_copy[0..frame.payload.len], recv_buf[0..recv_len]);

            const payload = payload_copy[0..frame.payload.len];

            switch (frame.opcode) {
                .text => {
                    log.info("WS message: {s}", .{payload});
                    // Echo back for now (will be replaced with proper JSON-RPC handling)
                    var send_buf: [16384]u8 = undefined;
                    const reply = ws.buildTextFrame(&send_buf, payload) catch break;
                    _ = client.send(rt, reply) catch break;
                },
                .ping => {
                    var pong_buf: [256]u8 = undefined;
                    const pong = ws.buildPongFrame(&pong_buf, payload) catch break;
                    _ = client.send(rt, pong) catch break;
                },
                .close => {
                    var close_buf: [16]u8 = undefined;
                    const close = ws.buildCloseFrame(&close_buf, 1000) catch break;
                    _ = client.send(rt, close) catch {};
                    return;
                },
                else => {},
            }

            // Shift remaining data
            const consumed = frame.total_len;
            if (consumed < recv_len) {
                std.mem.copyForwards(u8, recv_buf[0..recv_len - consumed], recv_buf[consumed..recv_len]);
            }
            recv_len -= consumed;
        }
    }
}

fn sendUdpResponse(ctx: *ServerContext, data: []const u8) void {
    _ = std.posix.sendto(
        ctx.socket_handle,
        data,
        0,
        @ptrCast(&ctx.src_addr),
        ctx.addr_len,
    ) catch |e| {
        log.err("sendto error: {any}", .{e});
    };
}

/// Get or create a PeerTransport for the given remote address
fn getOrCreatePeerTransport(ctx: *ServerContext) !*PeerTransport {
    const key = peer_transport.addrKey(&ctx.src_addr);
    const gop = try ctx.peer_transports.getOrPut(ctx.allocator, key);
    if (!gop.found_existing) {
        const pt = try ctx.allocator.create(PeerTransport);
        pt.* = PeerTransport.init(ctx.src_addr, ctx.addr_len);
        gop.value_ptr.* = pt;
        log.info("created new PeerTransport for addr key {d}", .{key});
    }
    if (ipv4FromSockaddr(&ctx.src_addr)) |ip| {
        updateIpHint(ctx, ip, key);
    }
    return gop.value_ptr.*;
}

/// Keep exactly one address-key mapping for a transport after address migration.
fn rekeyPeerTransport(ctx: *ServerContext, pt: *PeerTransport, new_key: u64) void {
    if (ctx.peer_transports.get(new_key)) |existing| {
        if (existing == pt) return;
        // Address/port was reused while an old transport is still mapped.
        // Remove all keys pointing to the old transport and destroy it.
        while (true) {
            var stale_key: ?u64 = null;
            var stale_iter = ctx.peer_transports.iterator();
            while (stale_iter.next()) |entry| {
                if (entry.value_ptr.* == existing) {
                    stale_key = entry.key_ptr.*;
                    break;
                }
            }
            if (stale_key) |k| {
                _ = ctx.peer_transports.remove(k);
                continue;
            }
            break;
        }
        existing.deinit(ctx.allocator);
        ctx.allocator.destroy(existing);
    }

    while (true) {
        var old_key: ?u64 = null;
        var iter = ctx.peer_transports.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.* != pt) continue;
            if (entry.key_ptr.* == new_key) continue;
            old_key = entry.key_ptr.*;
            break;
        }
        if (old_key) |k| {
            _ = ctx.peer_transports.remove(k);
            continue;
        }
        break;
    }

    ctx.peer_transports.put(ctx.allocator, new_key, pt) catch {};
}

const PeerBindLookup = struct {
    room: *Room,
    peer_id: []const u8,
};

/// Wire consumer send callbacks for a peer in a known room.
fn wireConsumerCallbacksForRoom(
    ctx: *ServerContext,
    pt: *PeerTransport,
    room: *Room,
    bound_peer_id: []const u8,
) void {
    var wired: usize = 0;
    const peer = room.peers.getPtr(bound_peer_id) orelse return;

    // Ensure ConsumerSendCtx is allocated
    if (!pt.send_ctx_initialized) {
        pt.send_ctx = .{
            .pt = pt,
            .socket_handle = ctx.socket_handle,
        };
        pt.send_ctx_initialized = true;
    }

    for (peer.consumer_ids.items) |cons_id| {
        if (room.router.getConsumer(cons_id)) |consumer| {
                consumer.setSendCallback(
                    peer_transport.consumerSendCallback,
                    @ptrCast(&pt.send_ctx),
                );
            wired += 1;
        }
    }

    if (wired > 0) {
        log.info("wired {d} consumer callbacks for peer {s}", .{ wired, bound_peer_id });
    }
}

fn udpRecvFrame(rt: *tardy.Runtime, ctx: *ServerContext) !void {
    _ = rt;
    log.info("UDP media handler ready", .{});

    var recv_buf: [2048]u8 = undefined;
    var response_buf: [2048]u8 = undefined;
    var hot_key: u64 = 0;
    var hot_pt: ?*PeerTransport = null;
    var hot_valid = false;
    var hot_ssrc: u32 = 0;
    var hot_room: ?*Room = null;
    var hot_ssrc_valid = false;

    while (true) {
        ctx.addr_len = @sizeOf(std.posix.sockaddr.storage);

        const n = std.posix.recvfrom(
            ctx.socket_handle,
            &recv_buf,
            0,
            @ptrCast(&ctx.src_addr),
            &ctx.addr_len,
        ) catch |e| {
            if (e == error.WouldBlock) {
                // Another frame may run while we yield; avoid stale pointer cache.
                hot_valid = false;
                hot_pt = null;
                hot_ssrc_valid = false;
                hot_room = null;
                tardy.Frame.yield();
                continue;
            }
            log.err("recvfrom error: {any}", .{e});
            continue;
        };

        if (n == 0) continue;

        const data = recv_buf[0..n];
        const pkt_type = PacketType.classify(data);
        const remote_addr = std.net.Address{ .any = @as(*std.posix.sockaddr, @alignCast(@ptrCast(&ctx.src_addr))).* };

        switch (pkt_type) {
            .stun_msg => {
                // Just respond to STUN — do NOT create any transport here
                if (stun.isStun(data)) {
                    const response_len = ctx.ice.processStunMessage(data, remote_addr, &response_buf) catch continue;
                    if (response_len) |len| sendUdpResponse(ctx, response_buf[0..len]);
                }
            },
            .dtls => {
                // Lazy transport creation: create PeerTransport on first DTLS packet
                const pt = getOrCreatePeerTransport(ctx) catch |e| {
                    log.err("failed to get/create PeerTransport: {any}", .{e});
                    continue;
                };

                if (pt.dtls == null) {
                    log.info("creating DTLS transport for new peer", .{});
                    pt.dtls = DtlsTransport.init(&ctx.dtls_ctx, .server) catch |e| {
                        log.err("DTLS transport init failed: {any}", .{e});
                        continue;
                    };
                }

                var dtls = &(pt.dtls.?);
                const dtls_out = dtls.processIncomingData(data, &response_buf) catch continue;
                if (dtls_out) |len| sendUdpResponse(ctx, response_buf[0..len]);

                if (dtls.isConnected() and pt.srtp_recv == null) {
                    log.info("DTLS connected for peer, extracting SRTP keys", .{});
                    if (dtls.getSelectedSrtpProfile()) |profile| log.info("SRTP profile: {s}", .{profile});

                    const keying = dtls.extractSrtpKeyingMaterial() catch continue;
                    pt.srtp_recv = SrtpSession.init(keying, true) catch continue;
                    pt.srtp_send = SrtpSession.init(keying, false) catch continue;
                    log.info("SRTP sessions established for peer", .{});
                }
            },
            .rtp_rtcp => {
                const key = peer_transport.addrKey(&ctx.src_addr);
                const is_rtcp = rtp_packet.isRtcp(data);

                var pkt_buf: [2048]u8 = undefined;
                var pkt_len: usize = n;

                var pt: ?*PeerTransport = null;

                // Very hot path: consecutive packets from same addr key.
                if (hot_valid and hot_key == key and hot_pt != null) {
                    if (tryDecryptWithTransport(hot_pt.?, data, &pkt_buf, &pkt_len, is_rtcp)) {
                        pt = hot_pt;
                    } else {
                        hot_valid = false;
                        hot_pt = null;
                    }
                }

                // Fast path: look up PeerTransport by exact addr key
                if (pt == null) {
                    pt = ctx.peer_transports.get(key);
                    if (pt) |p| {
                        if (!tryDecryptWithTransport(p, data, &pkt_buf, &pkt_len, is_rtcp)) {
                            pt = null; // wrong transport, try hint/slow paths
                        }
                    }
                }

                // Hint path: same client IP, previous known addr key
                if (pt == null) {
                    if (ipv4FromSockaddr(&ctx.src_addr)) |ip| {
                        if (lookupIpHint(ctx, ip)) |hint_key| {
                            if (hint_key != key) {
                                if (ctx.peer_transports.get(hint_key)) |hint_pt| {
                                    if (tryDecryptWithTransport(hint_pt, data, &pkt_buf, &pkt_len, is_rtcp)) {
                                        pt = hint_pt;
                                    }
                                }
                            }
                        }
                    }
                }

                // Slow path: Chrome sent from a different port than DTLS.
                // Try each PeerTransport's SRTP keys.
                if (pt == null) {
                    const gen = ctx.decrypt_gen;
                    ctx.decrypt_gen +%= 1;
                    if (ctx.decrypt_gen == 0) ctx.decrypt_gen = 1;
                    const found = peer_transport.tryDecryptFind(
                        &ctx.peer_transports,
                        data,
                        &pkt_buf,
                        &pkt_len,
                        is_rtcp,
                        gen,
                    );
                    if (found) |f| {
                        pt = f;
                        // Re-register under the new addr key for fast future lookups.
                        f.remote_addr = ctx.src_addr;
                        f.addr_len = ctx.addr_len;
                        rekeyPeerTransport(ctx, f, key);
                        log.info("re-registered PeerTransport under new addr key {d}", .{key});
                    }
                }

                const the_pt = pt orelse continue;
                hot_key = key;
                hot_pt = the_pt;
                hot_valid = true;
                if (ipv4FromSockaddr(&ctx.src_addr)) |ip| {
                    updateIpHint(ctx, ip, key);
                }

                if (!is_rtcp) {
                    var pkt = rtp_packet.Packet.parse(pkt_buf[0..pkt_len]) catch continue;
                    const ssrc = pkt.header.ssrc;

                    // Lazy peer binding: first RTP with known SSRC → bind peer to transport
                    if (the_pt.peer_id == null) {
                        if (findPeerByProducerSsrcFast(ctx, ssrc)) |lookup| {
                            the_pt.peer_id = lookup.peer_id;
                            the_pt.bound_room = lookup.room;
                            log.info("bound peer {s} to transport (ssrc={d})", .{ lookup.peer_id, ssrc });
                            wireConsumerCallbacksForRoom(ctx, the_pt, lookup.room, lookup.peer_id);
                        }
                    }

                    // Fastest path: route directly to the room bound to this transport.
                    if (the_pt.bound_room) |room| {
                        if (room.router.routeRtpPacket(&pkt)) continue;
                        the_pt.bound_room = null;
                    }
                    // Local stream hot-path: consecutive packets for same SSRC.
                    if (hot_ssrc_valid and hot_ssrc == ssrc and hot_room != null) {
                        if (hot_room.?.router.routeRtpPacket(&pkt)) continue;
                        hot_ssrc_valid = false;
                        hot_room = null;
                    }

                    if (routeRtpToRoom(ctx, &pkt)) |room| {
                        hot_ssrc = ssrc;
                        hot_room = room;
                        hot_ssrc_valid = true;
                    }
                }
            },
            .unknown => {},
        }
    }
}

/// Find which peer owns a producer with the given SSRC.
/// Uses SSRC->room cache first, then falls back to room scan.
fn findPeerByProducerSsrcFast(ctx: *ServerContext, ssrc: u32) ?PeerBindLookup {
    if (ctx.ssrc_miss_cache.contains(ssrc)) return null;

    if (ctx.ssrc_room_cache.get(ssrc)) |room| {
        if (room.findPeerByProducerSsrc(ssrc)) |peer_id| {
            _ = ctx.ssrc_miss_cache.remove(ssrc);
            return .{ .room = room, .peer_id = peer_id };
        }
        _ = ctx.ssrc_room_cache.remove(ssrc);
    }

    var room_iter = ctx.room_mgr.rooms.iterator();
    while (room_iter.next()) |room_entry| {
        const room = room_entry.value_ptr.*;
        if (room.findPeerByProducerSsrc(ssrc)) |peer_id| {
            ctx.ssrc_room_cache.put(ctx.allocator, ssrc, room) catch {};
            _ = ctx.ssrc_miss_cache.remove(ssrc);
            return .{ .room = room, .peer_id = peer_id };
        }
    }
    ctx.ssrc_miss_cache.put(ctx.allocator, ssrc, {}) catch {};
    return null;
}

/// Legacy helper retained for clarity in tests/tools that may call it directly.
fn findPeerByProducerSsrc(room_mgr: *RoomManager, ssrc: u32) ?[]const u8 {
    var room_iter = room_mgr.rooms.iterator();
    while (room_iter.next()) |room_entry| {
        const room = room_entry.value_ptr.*;
        if (room.findPeerByProducerSsrc(ssrc)) |peer_id| return peer_id;
    }
    return null;
}

test {
    _ = @import("utils/logger.zig");
    _ = @import("utils/crypto.zig");
    _ = @import("dtls/openssl_bindings.zig");
    _ = @import("dtls/srtp_bindings.zig");
    _ = @import("dtls/dtls_transport.zig");
    _ = @import("dtls/srtp_session.zig");
    _ = @import("ice/stun.zig");
    _ = @import("ice/candidate.zig");
    _ = @import("ice/ice_server.zig");
    _ = @import("rtp/packet.zig");
    _ = @import("rtp/rtcp.zig");
    _ = @import("rtp/codecs.zig");
    _ = @import("rtp/seq_manager.zig");
    _ = @import("rtp/nack_generator.zig");
    _ = @import("rtp/transport_cc.zig");
    _ = @import("rtp/active_speaker.zig");
    _ = @import("sdp/sdp.zig");
    _ = @import("producer/producer.zig");
    _ = @import("consumer/consumer.zig");
    _ = @import("consumer/simulcast_consumer.zig");
    _ = @import("router/router.zig");
    _ = @import("signaling/http_server.zig");
    _ = @import("signaling/websocket.zig");
    _ = @import("signaling/router_api.zig");
    _ = @import("signaling/static_files.zig");
    _ = @import("room/room.zig");
    _ = @import("transport/peer_transport.zig");
    _ = @import("utils/ring_buffer.zig");
    _ = @import("utils/allocator.zig");
    _ = @import("utils/config.zig");
    _ = @import("utils/json_helper.zig");
    _ = @import("utils/json_parser.zig");
    _ = @import("utils/json_tokenizer.zig");
    _ = @import("utils/json_sax.zig");
    _ = @import("utils/json_decode.zig");
    _ = @import("utils/json_writer.zig");
}
