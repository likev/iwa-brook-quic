const std = @import("std");
const cli = @import("cli.zig");
const brook_crypto = @import("brook_crypto.zig");
const socks5 = @import("socks5.zig");
const http_proxy = @import("http_proxy.zig");
const brook_stream = @import("brook_stream.zig");
const quic_transport = @import("quic_transport.zig");

const ListenerMode = enum {
    socks5,
    http,
    auto_detect,
};

const AppState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: *const cli.Config,
    quic_client: *quic_transport.QuicClient,
};

const ListenerTask = struct {
    state: *AppState,
    server: std.Io.net.Server,
    mode: ListenerMode,
};

const ConnTask = struct {
    state: *AppState,
    stream: std.Io.net.Stream,
    mode: ListenerMode,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var cfg = cli.parseArgs(gpa, init.minimal.args) catch |err| {
        std.debug.print("Error parsing arguments: {s}\n\n", .{@errorName(err)});
        cli.printHelp();
        std.process.exit(1);
    };
    defer cfg.deinit();

    if (cfg.show_help) {
        cli.printHelp();
        return;
    }

    const quic_client = try quic_transport.QuicClient.init(gpa, io, .{
        .server_host = cfg.server_host,
        .server_port = cfg.server_port,
        .sni = cfg.sni,
        .alpn = cfg.alpn,
        .ca_path = cfg.ca_path,
        .insecure = cfg.insecure,
        .handshake_timeout_ms = 10_000,
        .idle_timeout_ms = cfg.timeout_sec * 1000,
        .keepalive_ms = 25_000,
        .verbose = cfg.verbose,
    });
    defer quic_client.deinit();

    var state = AppState{
        .allocator = gpa,
        .io = io,
        .cfg = &cfg,
        .quic_client = quic_client,
    };

    var tasks: [2]ListenerTask = undefined;
    var task_count: usize = 0;

    if (cfg.socks5_addr) |la| {
        const mode: ListenerMode = if (cfg.auto_detect) .auto_detect else .socks5;
        const srv = try bindListener(io, la);
        tasks[task_count] = .{ .state = &state, .server = srv, .mode = mode };
        task_count += 1;
    }

    if (cfg.http_addr) |la| {
        const mode: ListenerMode = if (cfg.auto_detect) .auto_detect else .http;
        const srv = try bindListener(io, la);
        tasks[task_count] = .{ .state = &state, .server = srv, .mode = mode };
        task_count += 1;
    }

    defer {
        for (tasks[0..task_count]) |*t| {
            t.server.deinit(io);
        }
    }

    std.debug.print(
        \\================================================================
        \\  brook-zigquic v1.0.0 (Native QUIC: ngtcp2 + wolfSSL)
        \\================================================================
        \\  Server:       {s}:{d} (ALPN: {s}, SNI: {s})
        \\  Mode:         {s} | TLS Verify: {s}
        \\
    , .{
        cfg.server_host,
        cfg.server_port,
        cfg.alpn,
        cfg.effectiveSni(),
        if (cfg.without_brook) "WithoutBrook (SHA-256)" else "Standard Brook",
        if (cfg.insecure) "disabled (--insecure)" else if (cfg.ca_path != null) "custom CA" else "system CA",
    });

    for (tasks[0..task_count]) |*t| {
        const label = switch (t.mode) {
            .socks5 => "SOCKS5",
            .http => "HTTP",
            .auto_detect => "AUTO (SOCKS5+HTTP)",
        };
        const port = t.server.socket.address.getPort();
        const host = if (t.mode == .http and cfg.http_addr != null)
            cfg.http_addr.?.host
        else if (cfg.socks5_addr != null)
            cfg.socks5_addr.?.host
        else
            cfg.http_addr.?.host;
        std.debug.print("  Listener:     {s} on {s}:{d}\n", .{ label, host, port });
    }
    std.debug.print("================================================================\n", .{});

    // If two listeners are active, run the second on a background thread and the first on main thread.
    var bg_thread: ?std.Thread = null;
    if (task_count == 2) {
        bg_thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, acceptLoop, .{&tasks[1]});
    }
    defer if (bg_thread) |t| t.join();

    if (task_count >= 1) {
        acceptLoop(&tasks[0]);
    }
}

fn bindListener(io: std.Io, la: cli.ListenAddr) !std.Io.net.Server {
    const addr = try std.Io.net.IpAddress.parse(la.host, la.port);
    return addr.listen(io, .{
        .reuse_address = true,
        .kernel_backlog = 256,
    });
}

fn acceptLoop(task: *ListenerTask) void {
    const state = task.state;
    const io = state.io;

    while (true) {
        const stream = task.server.accept(io) catch |err| {
            if (state.cfg.verbose) {
                std.debug.print("[listen] accept error: {s}\n", .{@errorName(err)});
            }
            io.sleep(std.Io.Duration.fromMilliseconds(20), .awake) catch {};
            continue;
        };

        const conn_task = state.allocator.create(ConnTask) catch {
            stream.close(io);
            continue;
        };
        conn_task.* = .{
            .state = state,
            .stream = stream,
            .mode = task.mode,
        };

        const t = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, handleLocalConn, .{conn_task}) catch {
            stream.close(io);
            state.allocator.destroy(conn_task);
            continue;
        };
        t.detach();
    }
}

const ReplyCtx = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    is_socks5: bool,
    is_connect: bool,
};

fn onHandshakeDone(raw_ctx: ?*anyopaque) anyerror!void {
    const rctx: *ReplyCtx = @ptrCast(@alignCast(raw_ctx orelse return));
    if (rctx.is_socks5) {
        try socks5.sendSuccess(rctx.io, rctx.stream);
    } else {
        try http_proxy.sendSuccess(rctx.io, rctx.stream, rctx.is_connect);
    }
}

fn onHandshakeFailed(raw_ctx: ?*anyopaque) void {
    const rctx: *ReplyCtx = @ptrCast(@alignCast(raw_ctx orelse return));
    if (rctx.is_socks5) {
        socks5.sendFailure(rctx.io, rctx.stream, socks5.REP_CONNECTION_REFUSED);
    } else {
        http_proxy.sendFailure(rctx.io, rctx.stream, 502);
    }
}

fn handleLocalConn(task: *ConnTask) void {
    const state = task.state;
    const stream = task.stream;
    const mode = task.mode;
    const io = state.io;
    const allocator = state.allocator;
    allocator.destroy(task);

    defer stream.close(io);

    var peek_buf: [4096]u8 = undefined;
    var initial_bytes: []const u8 = &.{};
    const proto: http_proxy.Protocol = switch (mode) {
        .socks5 => .socks5,
        .http => .http,
        .auto_detect => blk: {
            const det = http_proxy.detectFromStream(io, stream, &peek_buf) catch return;
            initial_bytes = peek_buf[0..det.initial_len];
            break :blk det.protocol;
        },
    };

    if (proto == .unknown) return;

    switch (proto) {
        .socks5 => {
            var hs = socks5.handshake(allocator, io, stream, initial_bytes) catch return;
            defer hs.deinit();

            const qstream = state.quic_client.openStream() catch |err| {
                if (state.cfg.verbose) {
                    std.debug.print("[socks5] QUIC openStream failed for {s}: {s}\n", .{ hs.targetStr(), @errorName(err) });
                }
                socks5.sendFailure(io, stream, socks5.REP_GENERAL_FAILURE);
                return;
            };
            defer qstream.close();

            var rctx = ReplyCtx{
                .io = io,
                .stream = stream,
                .is_socks5 = true,
                .is_connect = false,
            };

            const res = brook_stream.relayTcp(allocator, io, stream, qstream, .{
                .dst_bytes = hs.dstBytes(),
                .leftover = hs.leftover,
                .password = state.cfg.password,
                .without_brook = state.cfg.without_brook,
                .is_tcp = true,
                .handshake_timeout_ms = 10_000,
                .idle_timeout_ms = state.cfg.timeout_sec * 1000,
                .on_handshake_done = onHandshakeDone,
                .on_handshake_failed = onHandshakeFailed,
                .callback_ctx = &rctx,
            });

            if (state.cfg.verbose) {
                std.debug.print("[socks5] {s} closed (sent={d}B recv={d}B err={s})\n", .{
                    hs.targetStr(),
                    res.bytes_sent,
                    res.bytes_recv,
                    if (res.err) |e| @errorName(e) else "none",
                });
            }
        },
        .http => {
            var hs = http_proxy.handshake(allocator, io, stream, initial_bytes) catch |err| {
                const status: u16 = switch (err) {
                    error.HeaderTooLarge => 431,
                    else => 400,
                };
                http_proxy.sendFailure(io, stream, status);
                return;
            };
            defer hs.deinit();

            const qstream = state.quic_client.openStream() catch |err| {
                if (state.cfg.verbose) {
                    std.debug.print("[http] QUIC openStream failed for {s}: {s}\n", .{ hs.targetStr(), @errorName(err) });
                }
                http_proxy.sendFailure(io, stream, 502);
                return;
            };
            defer qstream.close();

            var rctx = ReplyCtx{
                .io = io,
                .stream = stream,
                .is_socks5 = false,
                .is_connect = hs.is_connect,
            };

            const res = brook_stream.relayTcp(allocator, io, stream, qstream, .{
                .dst_bytes = hs.dstBytes(),
                .leftover = hs.leftover,
                .password = state.cfg.password,
                .without_brook = state.cfg.without_brook,
                .is_tcp = true,
                .handshake_timeout_ms = 10_000,
                .idle_timeout_ms = state.cfg.timeout_sec * 1000,
                .on_handshake_done = onHandshakeDone,
                .on_handshake_failed = onHandshakeFailed,
                .callback_ctx = &rctx,
            });

            if (state.cfg.verbose) {
                std.debug.print("[http] {s} closed (connect={} sent={d}B recv={d}B err={s})\n", .{
                    hs.targetStr(),
                    hs.is_connect,
                    res.bytes_sent,
                    res.bytes_recv,
                    if (res.err) |e| @errorName(e) else "none",
                });
            }
        },
        .unknown => {},
    }
}

test {
    _ = brook_crypto;
    _ = socks5;
    _ = http_proxy;
    _ = brook_stream;
    _ = cli;
    _ = quic_transport;
}
