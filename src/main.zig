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
const rtp_packet = @import("rtp/packet.zig");
const ServerConfig = @import("utils/config.zig").ServerConfig;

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
    dtls_transport: ?DtlsTransport,
    srtp_recv: ?SrtpSession,
    srtp_send: ?SrtpSession,
    socket_handle: std.posix.socket_t,
    allocator: std.mem.Allocator,
    src_addr: std.posix.sockaddr.storage,
    addr_len: std.posix.socklen_t,
    room_mgr: RoomManager,
    api_ctx: api.ApiContext,
    // TCP signaling server
    tcp_socket: tardy.Socket,
    fingerprint_str: [256]u8,
    fingerprint_len: usize,
};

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
        .dtls_transport = null,
        .srtp_recv = null,
        .srtp_send = null,
        .socket_handle = udp_socket.handle,
        .allocator = allocator,
        .src_addr = undefined,
        .addr_len = @sizeOf(std.posix.sockaddr.storage),
        .room_mgr = RoomManager.init(std.heap.c_allocator),
        .api_ctx = undefined,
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
    };

    defer {
        if (ctx.dtls_transport) |*t| t.deinit();
        if (ctx.srtp_recv) |*s| s.deinit();
        if (ctx.srtp_send) |*s| s.deinit();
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

            // Handle HTTP request
            var resp_buf: [32768]u8 = undefined;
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

fn udpRecvFrame(rt: *tardy.Runtime, ctx: *ServerContext) !void {
    _ = rt;
    log.info("UDP media handler ready", .{});

    var recv_buf: [2048]u8 = undefined;
    var response_buf: [2048]u8 = undefined;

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
                if (stun.isStun(data)) {
                    const response_len = ctx.ice.processStunMessage(data, remote_addr, &response_buf) catch continue;
                    if (response_len) |len| sendUdpResponse(ctx, response_buf[0..len]);

                    if (ctx.ice.isReady() and ctx.dtls_transport == null) {
                        log.info("ICE ready, creating DTLS transport", .{});
                        ctx.dtls_transport = DtlsTransport.init(&ctx.dtls_ctx, .server) catch |e| {
                            log.err("DTLS transport init failed: {any}", .{e});
                            continue;
                        };
                    }
                }
            },
            .dtls => {
                if (ctx.dtls_transport) |*dtls| {
                    const dtls_out = dtls.processIncomingData(data, &response_buf) catch continue;
                    if (dtls_out) |len| sendUdpResponse(ctx, response_buf[0..len]);

                    if (dtls.isConnected() and ctx.srtp_recv == null) {
                        log.info("DTLS connected, extracting SRTP keys", .{});
                        if (dtls.getSelectedSrtpProfile()) |profile| log.info("SRTP profile: {s}", .{profile});

                        const keying = dtls.extractSrtpKeyingMaterial() catch continue;
                        ctx.srtp_recv = SrtpSession.init(keying, true) catch continue;
                        ctx.srtp_send = SrtpSession.init(keying, false) catch continue;
                        log.info("SRTP sessions established", .{});
                    }
                }
            },
            .rtp_rtcp => {
                if (ctx.srtp_recv) |*srtp_sess| {
                    var pkt_buf: [2048]u8 = undefined;
                    @memcpy(pkt_buf[0..n], data);
                    var pkt_len: usize = n;

                    if (rtp_packet.isRtcp(data)) {
                        srtp_sess.unprotectRtcp(&pkt_buf, &pkt_len) catch continue;
                    } else {
                        srtp_sess.unprotectRtp(&pkt_buf, &pkt_len) catch continue;
                        // Route through the first room's router (simplified for MVP)
                        var room_iter = ctx.room_mgr.rooms.iterator();
                        if (room_iter.next()) |entry| {
                            var pkt = rtp_packet.Packet.parse(pkt_buf[0..pkt_len]) catch continue;
                            entry.value_ptr.*.router.routeRtpPacket(&pkt);
                        }
                    }
                }
            },
            .unknown => {},
        }
    }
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
    _ = @import("room/room.zig");
    _ = @import("utils/ring_buffer.zig");
    _ = @import("utils/allocator.zig");
    _ = @import("utils/config.zig");
}
