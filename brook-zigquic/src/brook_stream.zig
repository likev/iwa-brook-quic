const std = @import("std");
const brook_crypto = @import("brook_crypto.zig");

/// Application error code used for normal Brook QUIC stream resets (matches `brook-quicserver.go`).
pub const BROOK_RESET_CODE: u64 = 0x100;

/// Uplink batch size: 16 TCP chunks of 2014B plaintext -> 32768B sealed (matches `brook-quicserver.go`).
const UPLINK_BATCH_CHUNKS: usize = 16;
const UPLINK_RAW_BUF_SIZE: usize = UPLINK_BATCH_CHUNKS * brook_crypto.MAX_TCP_CHUNK; // 32224 bytes
const UPLINK_SEALED_BUF_SIZE: usize = UPLINK_BATCH_CHUNKS * (brook_crypto.MAX_TCP_CHUNK + brook_crypto.FRAME_OVERHEAD); // 32768 bytes

pub const RelayOptions = struct {
    /// Brook destination slice: `[ATYP, ADDR..., PORT(2B)]`.
    dst_bytes: []const u8,
    /// Optional pipelined client payload bytes already read (e.g. rewritten plain HTTP request).
    leftover: []const u8 = &.{},
    /// Brook server password.
    password: []const u8,
    /// `true` = SHA-256 pre-hashed password mode (default); `false` = standard Brook raw password.
    without_brook: bool = true,
    /// `true` = TCP (even timestamp); `false` = UDP (odd timestamp).
    is_tcp: bool = true,

    /// Handshake timeout waiting for server 12-byte nonce (ms). Matches server 10s deadline.
    handshake_timeout_ms: u32 = 10_000,
    /// Idle read/write timeout during active relay (ms).
    idle_timeout_ms: u32 = 300_000,
    /// Max grace period (ms) waiting for uplink to finish after downlink receives server FIN.
    teardown_grace_ms: u32 = 5_000,

    /// Called once server 12-byte nonce `sn` is received (e.g. send SOCKS5 success or HTTP 200).
    on_handshake_done: ?*const fn (ctx: ?*anyopaque) anyerror!void = null,
    /// Called if handshake fails before `sn` is received (e.g. send SOCKS5 failure or HTTP 502).
    on_handshake_failed: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Opaque user context passed to `on_handshake_done` / `on_handshake_failed`.
    callback_ctx: ?*anyopaque = null,
};

pub const RelayError = error{
    HandshakeFailed,
    HandshakeCallbackFailed,
    CryptoError,
    TruncatedFrame,
    QuicReadError,
    QuicWriteError,
    LocalReadError,
    LocalWriteError,
    OutOfMemory,
};

pub const RelayResult = struct {
    handshake_done: bool = false,
    bytes_sent: u64 = 0,
    bytes_recv: u64 = 0,
    err: ?RelayError = null,
};

/// Adapter wrapping a `std.Io.net.Stream` to satisfy the local stream interface of `relayGeneric`.
pub const TcpLocalStream = struct {
    io: std.Io,
    stream: std.Io.net.Stream,

    pub fn read(self: *TcpLocalStream, buf: []u8) !usize {
        var iov = [1][]u8{buf};
        return self.stream.read(self.io, &iov);
    }

    pub fn writeAll(self: *TcpLocalStream, data: []const u8) !void {
        var wbuf: [4096]u8 = undefined;
        var writer = self.stream.writer(self.io, &wbuf);
        try writer.interface.writeAll(data);
        try writer.interface.flush();
    }

    pub fn shutdownWrite(self: *TcpLocalStream) void {
        self.stream.shutdown(self.io, .send) catch {};
    }

    pub fn shutdownBoth(self: *TcpLocalStream) void {
        self.stream.shutdown(self.io, .both) catch {};
    }
};

/// Run a full-duplex Brook encrypted tunnel between a local `std.Io.net.Stream` and a `QuicStream`.
///
/// Expected `quic_stream` duck-typed methods (pointer or value with methods):
/// - `read(buf: []u8) !usize` (returns `0` or `error.EndOfStream` on clean remote FIN)
/// - `writeAll(data: []const u8) !void`
/// - `finishWrite() !void` (sends QUIC stream FIN)
/// - `reset(code: u64) void` (or `!void`)
/// - `close() void` (or `!void`) — NOTE: caller retains ownership of `close()` or may defer it;
///   `relayTcp` only calls `finishWrite()` / `reset()` and does NOT double-close `quic_stream`!
/// - Optional: `setReadTimeout(timeout_ms: u32) void`, `setWriteTimeout(timeout_ms: u32) void`.
pub fn relayTcp(
    allocator: std.mem.Allocator,
    io: std.Io,
    local_stream: std.Io.net.Stream,
    quic_stream: anytype,
    opts: RelayOptions,
) RelayResult {
    var tcp = TcpLocalStream{
        .io = io,
        .stream = local_stream,
    };
    return relayGeneric(allocator, io, &tcp, quic_stream, opts);
}

/// Generic full-duplex Brook tunnel bridging any `local_stream` (`read`, `writeAll`, `shutdownWrite`, `shutdownBoth`)
/// with any `quic_stream` (`read`, `writeAll`, `finishWrite`, `reset`).
/// Heap-allocates all large I/O buffers so spawned threads stay safe on musl's 128 KB default stack.
pub fn relayGeneric(
    allocator: std.mem.Allocator,
    io: std.Io,
    local_stream: anytype,
    quic_stream: anytype,
    opts: RelayOptions,
) RelayResult {
    var result = RelayResult{};

    // ------------------------------------------------------------------------
    // Step 1: Send Brook client handshake: cn (12B) + sealed header + optional leftover
    // ------------------------------------------------------------------------
    const cn = brook_crypto.generateNonce(io);
    var client_cipher = brook_crypto.FrameCipher.init(opts.password, cn, opts.without_brook);

    const hdr_buf = allocator.alloc(u8, brook_crypto.MAX_HEADER_LEN) catch {
        result.err = error.OutOfMemory;
        return result;
    };
    defer allocator.free(hdr_buf);

    const plain_hdr = brook_crypto.buildBrookHeaderNow(io, opts.dst_bytes, opts.is_tcp, hdr_buf) catch {
        notifyHandshakeFailed(opts);
        result.err = error.CryptoError;
        return result;
    };

    const hs_wire_cap = brook_crypto.NONCE_LEN + plain_hdr.len + brook_crypto.FRAME_OVERHEAD;
    const hs_wire = allocator.alloc(u8, hs_wire_cap) catch {
        result.err = error.OutOfMemory;
        return result;
    };
    defer allocator.free(hs_wire);

    @memcpy(hs_wire[0..brook_crypto.NONCE_LEN], &cn);
    const sealed_hdr = client_cipher.sealFrame(plain_hdr, hs_wire[brook_crypto.NONCE_LEN..]) catch {
        notifyHandshakeFailed(opts);
        result.err = error.CryptoError;
        return result;
    };

    quic_stream.writeAll(hs_wire[0 .. brook_crypto.NONCE_LEN + sealed_hdr.len]) catch {
        notifyHandshakeFailed(opts);
        callReset(quic_stream, BROOK_RESET_CODE);
        result.err = error.QuicWriteError;
        return result;
    };

    // Send pipelined leftover bytes immediately (zero extra RTT for plain HTTP / pipelined SOCKS5)
    var initial_sent: u64 = 0;
    if (opts.leftover.len > 0) {
        const sealed_chunk_buf = allocator.alloc(u8, brook_crypto.MAX_TCP_CHUNK + brook_crypto.FRAME_OVERHEAD) catch {
            notifyHandshakeFailed(opts);
            callReset(quic_stream, BROOK_RESET_CODE);
            result.err = error.OutOfMemory;
            return result;
        };
        defer allocator.free(sealed_chunk_buf);

        var off: usize = 0;
        while (off < opts.leftover.len) {
            const chunk_len = @min(opts.leftover.len - off, brook_crypto.MAX_TCP_CHUNK);
            const frame = client_cipher.sealFrame(opts.leftover[off .. off + chunk_len], sealed_chunk_buf) catch {
                notifyHandshakeFailed(opts);
                callReset(quic_stream, BROOK_RESET_CODE);
                result.err = error.CryptoError;
                return result;
            };
            quic_stream.writeAll(frame) catch {
                notifyHandshakeFailed(opts);
                callReset(quic_stream, BROOK_RESET_CODE);
                result.err = error.QuicWriteError;
                return result;
            };
            off += chunk_len;
            initial_sent += chunk_len;
        }
    }

    // ------------------------------------------------------------------------
    // Step 2: Receive 12-byte server nonce `sn`
    // ------------------------------------------------------------------------
    callOptionalReadTimeout(quic_stream, if (opts.handshake_timeout_ms > 0) opts.handshake_timeout_ms else null);

    var sn: [brook_crypto.NONCE_LEN]u8 = undefined;
    switch (readExactQuic(quic_stream, &sn)) {
        .ok => {},
        .eof_clean, .eof_truncated, .err => {
            notifyHandshakeFailed(opts);
            callReset(quic_stream, BROOK_RESET_CODE);
            result.bytes_sent = initial_sent;
            result.err = error.HandshakeFailed;
            return result;
        },
    }

    var server_cipher = brook_crypto.FrameCipher.init(opts.password, sn, opts.without_brook);
    result.handshake_done = true;

    // Notify local proxy layer (e.g. send SOCKS5 0x00 reply or HTTP 200 Connection Established)
    if (opts.on_handshake_done) |cb| {
        cb(opts.callback_ctx) catch {
            callReset(quic_stream, BROOK_RESET_CODE);
            result.bytes_sent = initial_sent;
            result.err = error.HandshakeCallbackFailed;
            return result;
        };
    }

    callOptionalReadTimeout(quic_stream, if (opts.idle_timeout_ms > 0) opts.idle_timeout_ms else null);

    // ------------------------------------------------------------------------
    // Step 3: Full-duplex relay (uplink thread + downlink on current thread)
    // ------------------------------------------------------------------------
    const LocalPtr = @TypeOf(local_stream);
    const QuicPtr = @TypeOf(quic_stream);

    const SharedState = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        local: LocalPtr,
        quic: QuicPtr,
        client_cipher: brook_crypto.FrameCipher,
        bytes_sent: std.atomic.Value(u64),
        downlink_done: std.atomic.Value(bool) = .init(false),
        uplink_err: ?RelayError = null,
        uplink_done: bool = false,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
    };

    var shared = SharedState{
        .allocator = allocator,
        .io = io,
        .local = local_stream,
        .quic = quic_stream,
        .client_cipher = client_cipher,
        .bytes_sent = .init(initial_sent),
    };

    const UplinkRunner = struct {
        fn run(st: *SharedState) void {
            defer {
                st.mutex.lockUncancelable(st.io);
                st.uplink_done = true;
                st.cond.broadcast(st.io);
                st.mutex.unlock(st.io);
            }

            const raw_buf = st.allocator.alloc(u8, UPLINK_RAW_BUF_SIZE) catch {
                st.uplink_err = error.OutOfMemory;
                callReset(st.quic, BROOK_RESET_CODE);
                return;
            };
            defer st.allocator.free(raw_buf);

            const batch_buf = st.allocator.alloc(u8, UPLINK_SEALED_BUF_SIZE) catch {
                st.uplink_err = error.OutOfMemory;
                callReset(st.quic, BROOK_RESET_CODE);
                return;
            };
            defer st.allocator.free(batch_buf);

            while (true) {
                const n = st.local.read(raw_buf) catch |err| {
                    if (@as(anyerror, err) == error.EndOfStream) {
                        st.quic.finishWrite() catch {};
                        return;
                    }
                    if (st.downlink_done.load(.acquire)) {
                        st.quic.finishWrite() catch {};
                        return;
                    }
                    st.uplink_err = error.LocalReadError;
                    callReset(st.quic, BROOK_RESET_CODE);
                    return;
                };

                if (n == 0) {
                    // Clean EOF from local TCP client -> half-close QUIC write side (send FIN)
                    st.quic.finishWrite() catch {};
                    return;
                }

                // Seal into <= 2014B Brook frames batched into a single QUIC writeAll
                var batch_len: usize = 0;
                var off: usize = 0;
                while (off < n) {
                    const chunk = @min(n - off, brook_crypto.MAX_TCP_CHUNK);
                    const sealed = st.client_cipher.sealFrame(
                        raw_buf[off .. off + chunk],
                        batch_buf[batch_len..],
                    ) catch {
                        st.uplink_err = error.CryptoError;
                        callReset(st.quic, BROOK_RESET_CODE);
                        return;
                    };
                    batch_len += sealed.len;
                    off += chunk;
                }

                st.quic.writeAll(batch_buf[0..batch_len]) catch {
                    st.uplink_err = error.QuicWriteError;
                    st.local.shutdownBoth();
                    return;
                };
                _ = st.bytes_sent.fetchAdd(@intCast(n), .monotonic);
            }
        }
    };

    const uplink_thread = std.Thread.spawn(.{}, UplinkRunner.run, .{&shared}) catch {
        callReset(quic_stream, BROOK_RESET_CODE);
        result.bytes_sent = initial_sent;
        result.err = error.OutOfMemory;
        return result;
    };

    // Downlink loop (QUIC -> Local) on current thread
    const sealed_buf = allocator.alloc(u8, brook_crypto.MAX_FRAME_PAYLOAD + brook_crypto.TAG_LEN) catch {
        local_stream.shutdownBoth();
        callReset(quic_stream, BROOK_RESET_CODE);
        uplink_thread.join();
        result.bytes_sent = shared.bytes_sent.load(.monotonic);
        result.err = error.OutOfMemory;
        return result;
    };
    defer allocator.free(sealed_buf);

    const plain_buf = allocator.alloc(u8, brook_crypto.MAX_FRAME_PAYLOAD) catch {
        local_stream.shutdownBoth();
        callReset(quic_stream, BROOK_RESET_CODE);
        uplink_thread.join();
        result.bytes_sent = shared.bytes_sent.load(.monotonic);
        result.err = error.OutOfMemory;
        return result;
    };
    defer allocator.free(plain_buf);

    var downlink_err: ?RelayError = null;
    var len_frame: [brook_crypto.LEN_FRAME_SIZE]u8 = undefined;

    while (true) {
        switch (readExactQuic(quic_stream, &len_frame)) {
            .ok => {},
            .eof_clean => {
                // Clean remote FIN at frame boundary
                break;
            },
            .eof_truncated => {
                downlink_err = error.TruncatedFrame;
                break;
            },
            .err => {
                downlink_err = error.QuicReadError;
                break;
            },
        }

        const payload_len = server_cipher.openLength(&len_frame) catch {
            downlink_err = error.CryptoError;
            break;
        };

        // Matches brook-quicserver.go: zero-length frame is keepalive/FIN marker (skip payload & 2nd nonce)
        if (payload_len == 0) continue;

        const sealed_slice = sealed_buf[0 .. @as(usize, payload_len) + brook_crypto.TAG_LEN];
        switch (readExactQuic(quic_stream, sealed_slice)) {
            .ok => {},
            .eof_clean, .eof_truncated => {
                downlink_err = error.TruncatedFrame;
                break;
            },
            .err => {
                downlink_err = error.QuicReadError;
                break;
            },
        }

        const plain = server_cipher.openPayload(sealed_slice, plain_buf) catch {
            downlink_err = error.CryptoError;
            break;
        };

        local_stream.writeAll(plain) catch {
            downlink_err = error.LocalWriteError;
            break;
        };
        result.bytes_recv += plain.len;
    }

    // ------------------------------------------------------------------------
    // Step 4: Clean half-close propagation & bounded uplink teardown
    // ------------------------------------------------------------------------
    shared.downlink_done.store(true, .release);
    if (downlink_err != null or result.bytes_recv == 0) {
        // Error OR immediate EOF right after `sn` (target dial refused on server):
        // tear down local socket promptly so uplink unblocks right away.
        if (downlink_err != null) {
            callReset(quic_stream, BROOK_RESET_CODE);
        }
        local_stream.shutdownBoth();
    } else {
        // Normal remote FIN after exchanging data: propagate TCP FIN to local client,
        // and allow up to `teardown_grace_ms` for local client to finish sending / close.
        local_stream.shutdownWrite();

        shared.mutex.lockUncancelable(io);
        if (!shared.uplink_done and opts.teardown_grace_ms > 0) {
            shared.cond.waitTimeout(io, &shared.mutex, .{
                .duration = .{
                    .raw = std.Io.Duration.fromMilliseconds(opts.teardown_grace_ms),
                    .clock = .awake,
                },
            }) catch {};
        }
        const finished = shared.uplink_done;
        shared.mutex.unlock(io);

        if (!finished) {
            local_stream.shutdownBoth();
        }
    }

    uplink_thread.join();

    result.bytes_sent = shared.bytes_sent.load(.monotonic);
    result.err = downlink_err orelse shared.uplink_err;
    return result;
}

const ReadExactStatus = enum {
    ok,
    eof_clean,
    eof_truncated,
    err,
};

fn readExactQuic(quic_stream: anytype, dest: []u8) ReadExactStatus {
    var got: usize = 0;
    while (got < dest.len) {
        const n = quic_stream.read(dest[got..]) catch |e| {
            if (@as(anyerror, e) == error.EndOfStream) {
                return if (got == 0) .eof_clean else .eof_truncated;
            }
            return .err;
        };
        if (n == 0) {
            return if (got == 0) .eof_clean else .eof_truncated;
        }
        got += n;
    }
    return .ok;
}

fn notifyHandshakeFailed(opts: RelayOptions) void {
    if (opts.on_handshake_failed) |cb| {
        cb(opts.callback_ctx);
    }
}

fn callReset(quic_stream: anytype, code: u64) void {
    const T = @TypeOf(quic_stream);
    const BaseT = switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
    if (@hasDecl(BaseT, "reset")) {
        const ret = quic_stream.reset(code);
        switch (@typeInfo(@TypeOf(ret))) {
            .error_union => ret catch {},
            else => {},
        }
    }
}

fn callOptionalReadTimeout(quic_stream: anytype, timeout_ms: ?u32) void {
    const T = @TypeOf(quic_stream);
    const BaseT = switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
    if (@hasDecl(BaseT, "setReadTimeout")) {
        const ret = quic_stream.setReadTimeout(timeout_ms);
        switch (@typeInfo(@TypeOf(ret))) {
            .error_union => ret catch {},
            else => {},
        }
    }
}

// ============================================================================
// Unit Tests (Full-Duplex In-Memory Pipe + Mock Brook Server)
// ============================================================================

const MockPipe = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    buf: std.ArrayList(u8) = .empty,
    read_pos: usize = 0,
    write_closed: bool = false,
    reset_flag: bool = false,

    fn init(allocator: std.mem.Allocator, io: std.Io) MockPipe {
        return .{ .allocator = allocator, .io = io };
    }

    fn deinit(self: *MockPipe) void {
        self.buf.deinit(self.allocator);
    }

    fn writeAll(self: *MockPipe, data: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.reset_flag) return error.ConnectionResetByPeer;
        if (self.write_closed) return error.BrokenPipe;
        try self.buf.appendSlice(self.allocator, data);
        self.cond.broadcast(self.io);
    }

    fn read(self: *MockPipe, out: []u8) !usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.read_pos == self.buf.items.len and !self.write_closed and !self.reset_flag) {
            self.cond.wait(self.io, &self.mutex) catch return error.ConnectionResetByPeer;
        }
        if (self.reset_flag and self.read_pos == self.buf.items.len) {
            return error.ConnectionResetByPeer;
        }
        const avail = self.buf.items.len - self.read_pos;
        if (avail == 0) return 0; // EOF
        const take = @min(avail, out.len);
        @memcpy(out[0..take], self.buf.items[self.read_pos .. self.read_pos + take]);
        self.read_pos += take;
        if (self.read_pos == self.buf.items.len) {
            self.buf.clearRetainingCapacity();
            self.read_pos = 0;
        }
        return take;
    }

    fn closeWrite(self: *MockPipe) void {
        self.mutex.lockUncancelable(self.io);
        self.write_closed = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    fn resetPipe(self: *MockPipe) void {
        self.mutex.lockUncancelable(self.io);
        self.reset_flag = true;
        self.write_closed = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }
};

const MockDuplexStream = struct {
    rx: *MockPipe,
    tx: *MockPipe,
    reset_called: std.atomic.Value(bool) = .init(false),

    pub fn read(self: *MockDuplexStream, buf: []u8) !usize {
        return self.rx.read(buf);
    }

    pub fn writeAll(self: *MockDuplexStream, data: []const u8) !void {
        return self.tx.writeAll(data);
    }

    pub fn finishWrite(self: *MockDuplexStream) !void {
        self.tx.closeWrite();
    }

    pub fn shutdownWrite(self: *MockDuplexStream) void {
        self.tx.closeWrite();
    }

    pub fn shutdownBoth(self: *MockDuplexStream) void {
        self.tx.resetPipe();
        self.rx.resetPipe();
    }

    pub fn reset(self: *MockDuplexStream, _: u64) void {
        self.reset_called.store(true, .release);
        self.tx.resetPipe();
        self.rx.resetPipe();
    }

    pub fn close(_: *MockDuplexStream) void {}
};

fn readExactPipe(pipe: *MockPipe, out: []u8) !bool {
    var got: usize = 0;
    while (got < out.len) {
        const n = try pipe.read(out[got..]);
        if (n == 0) return if (got == 0) false else error.UnexpectedEof;
        got += n;
    }
    return true;
}

test "brook_stream full-duplex multi-chunk round-trip (WithoutBrook=true & false) with SHA-256 + half-close" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const modes = [_]bool{ true, false };
    for (modes) |without_brook| {
        const password = "test-brook-password";

        var c2s_quic = MockPipe.init(allocator, io);
        defer c2s_quic.deinit();
        var s2c_quic = MockPipe.init(allocator, io);
        defer s2c_quic.deinit();

        var c2p_local = MockPipe.init(allocator, io);
        defer c2p_local.deinit();
        var p2c_local = MockPipe.init(allocator, io);
        defer p2c_local.deinit();

        var quic_client_end = MockDuplexStream{ .rx = &s2c_quic, .tx = &c2s_quic };
        var local_proxy_end = MockDuplexStream{ .rx = &c2p_local, .tx = &p2c_local };

        // Deterministic 100 KB payload (spans ~50 Brook TCP frames!)
        const payload_size: usize = 100 * 1024;
        const sent_payload = try allocator.alloc(u8, payload_size);
        defer allocator.free(sent_payload);
        for (sent_payload, 0..) |*b, idx| {
            b.* = @truncate((idx * 31 + 17) & 0xFF);
        }
        const expected_hash = brook_crypto.sha256(sent_payload);

        // Mock Brook Echo Server thread (exact Go brook_stream.go wire protocol)
        const ServerCtx = struct {
            allocator: std.mem.Allocator,
            io: std.Io,
            rx: *MockPipe,
            tx: *MockPipe,
            password: []const u8,
            without_brook: bool,
            dst_verified: bool = false,
            err: ?anyerror = null,
        };
        var srv_ctx = ServerCtx{
            .allocator = allocator,
            .io = io,
            .rx = &c2s_quic,
            .tx = &s2c_quic,
            .password = password,
            .without_brook = without_brook,
        };

        const srv_thread = try std.Thread.spawn(.{}, struct {
            fn run(ctx: *ServerCtx) void {
                runImpl(ctx) catch |e| {
                    ctx.err = e;
                    ctx.tx.resetPipe();
                };
            }
            fn runImpl(ctx: *ServerCtx) !void {
                // 1. Read client nonce (12B)
                var cn: [12]u8 = undefined;
                if (!try readExactPipe(ctx.rx, &cn)) return error.UnexpectedEof;
                var ca = brook_crypto.FrameCipher.init(ctx.password, cn, ctx.without_brook);

                // 2. Read & open header frame
                var len_buf: [18]u8 = undefined;
                if (!try readExactPipe(ctx.rx, &len_buf)) return error.UnexpectedEof;
                const hdr_len = try ca.openLength(&len_buf);
                const sealed_hdr = try ctx.allocator.alloc(u8, @as(usize, hdr_len) + 16);
                defer ctx.allocator.free(sealed_hdr);
                if (!try readExactPipe(ctx.rx, sealed_hdr)) return error.UnexpectedEof;
                const plain_hdr = try ctx.allocator.alloc(u8, hdr_len);
                defer ctx.allocator.free(plain_hdr);
                const hdr = try ca.openPayload(sealed_hdr, plain_hdr);

                // Verify even timestamp and destination
                const ts = std.mem.readInt(u32, hdr[0..4], .big);
                if (ts % 2 != 0) return error.InvalidTimestamp;
                var fmt_buf: [128]u8 = undefined;
                const target = try brook_crypto.formatDestination(hdr[4..], &fmt_buf);
                if (!std.mem.eql(u8, target, "echo.test:9999")) return error.WrongDestination;
                ctx.dst_verified = true;

                // 3. Send server nonce (12B)
                const sn = brook_crypto.generateNonce(ctx.io);
                var sa = brook_crypto.FrameCipher.init(ctx.password, sn, ctx.without_brook);
                try ctx.tx.writeAll(&sn);

                // 4. Echo all client frames back encrypted until client FIN
                const sealed_in = try ctx.allocator.alloc(u8, brook_crypto.MAX_FRAME_PAYLOAD + 16);
                defer ctx.allocator.free(sealed_in);
                const plain_in = try ctx.allocator.alloc(u8, brook_crypto.MAX_FRAME_PAYLOAD);
                defer ctx.allocator.free(plain_in);
                const sealed_out = try ctx.allocator.alloc(u8, brook_crypto.MAX_FRAME_PAYLOAD + 34);
                defer ctx.allocator.free(sealed_out);

                while (true) {
                    if (!try readExactPipe(ctx.rx, &len_buf)) {
                        // Client FIN received -> close server write side cleanly
                        ctx.tx.closeWrite();
                        return;
                    }
                    const plen = try ca.openLength(&len_buf);
                    if (plen == 0) continue;
                    const s_slice = sealed_in[0 .. @as(usize, plen) + 16];
                    if (!try readExactPipe(ctx.rx, s_slice)) return error.UnexpectedEof;
                    const plain = try ca.openPayload(s_slice, plain_in);

                    const frame = try sa.sealFrame(plain, sealed_out);
                    try ctx.tx.writeAll(frame);
                }
            }
        }.run, .{&srv_ctx});

        // Client-side writer thread feeds payload into local pipe and then sends local EOF (half-close)
        const leftover_split: usize = 512;
        const writer_thread = try std.Thread.spawn(.{}, struct {
            fn run(pipe: *MockPipe, data: []const u8) void {
                pipe.writeAll(data) catch {};
                pipe.closeWrite();
            }
        }.run, .{ &c2p_local, sent_payload[leftover_split..] });

        // Drain echoed bytes from p2c_local concurrently so pipe doesn't grow unbounded
        const CollectorCtx = struct {
            allocator: std.mem.Allocator,
            pipe: *MockPipe,
            received: std.ArrayList(u8) = .empty,
        };
        var collector = CollectorCtx{ .allocator = allocator, .pipe = &p2c_local };
        defer collector.received.deinit(allocator);

        const reader_thread = try std.Thread.spawn(.{}, struct {
            fn run(ctx: *CollectorCtx) void {
                var tmp: [8192]u8 = undefined;
                while (true) {
                    const n = ctx.pipe.read(&tmp) catch break;
                    if (n == 0) break;
                    ctx.received.appendSlice(ctx.allocator, tmp[0..n]) catch break;
                }
            }
        }.run, .{&collector});

        var dst_buf: [brook_crypto.MAX_DST_LEN]u8 = undefined;
        const dst = try brook_crypto.encodeDestination("echo.test", 9999, &dst_buf);

        var hs_done_flag = false;
        const relay_res = relayGeneric(allocator, io, &local_proxy_end, &quic_client_end, .{
            .dst_bytes = dst,
            .leftover = sent_payload[0..leftover_split],
            .password = password,
            .without_brook = without_brook,
            .on_handshake_done = struct {
                fn cb(ctx_ptr: ?*anyopaque) anyerror!void {
                    const flag: *bool = @ptrCast(@alignCast(ctx_ptr.?));
                    flag.* = true;
                }
            }.cb,
            .callback_ctx = &hs_done_flag,
        });

        writer_thread.join();
        srv_thread.join();
        reader_thread.join();

        try std.testing.expect(srv_ctx.err == null);
        try std.testing.expect(srv_ctx.dst_verified);
        try std.testing.expect(hs_done_flag);
        try std.testing.expect(relay_res.handshake_done);
        try std.testing.expect(relay_res.err == null);
        try std.testing.expectEqual(@as(u64, payload_size), relay_res.bytes_sent);
        try std.testing.expectEqual(@as(u64, payload_size), relay_res.bytes_recv);
        try std.testing.expectEqual(payload_size, collector.received.items.len);

        const actual_hash = brook_crypto.sha256(collector.received.items);
        try std.testing.expectEqualSlices(u8, &expected_hash, &actual_hash);
    }
}

test "brook_stream handles server auth failure (EOF before sn) and target dial refused (EOF right after sn)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var dst_buf: [brook_crypto.MAX_DST_LEN]u8 = undefined;
    const dst = try brook_crypto.encodeDestination("127.0.0.1", 1, &dst_buf);

    // Case 1: Server closes stream before sending `sn` (e.g. wrong password)
    {
        var c2s = MockPipe.init(allocator, io);
        defer c2s.deinit();
        var s2c = MockPipe.init(allocator, io);
        defer s2c.deinit();
        s2c.closeWrite(); // immediate EOF before `sn`

        var c2p = MockPipe.init(allocator, io);
        defer c2p.deinit();
        var p2c = MockPipe.init(allocator, io);
        defer p2c.deinit();

        var quic_end = MockDuplexStream{ .rx = &s2c, .tx = &c2s };
        var local_end = MockDuplexStream{ .rx = &c2p, .tx = &p2c };

        var failed_called = false;
        const res = relayGeneric(allocator, io, &local_end, &quic_end, .{
            .dst_bytes = dst,
            .password = "wrong",
            .on_handshake_failed = struct {
                fn cb(ctx_ptr: ?*anyopaque) void {
                    const flag: *bool = @ptrCast(@alignCast(ctx_ptr.?));
                    flag.* = true;
                }
            }.cb,
            .callback_ctx = &failed_called,
        });

        try std.testing.expect(!res.handshake_done);
        try std.testing.expect(failed_called);
        try std.testing.expectEqual(@as(?RelayError, error.HandshakeFailed), res.err);
    }

    // Case 2: Server sends `sn` and immediately sends FIN (target TCP dial refused)
    {
        var c2s = MockPipe.init(allocator, io);
        defer c2s.deinit();
        var s2c = MockPipe.init(allocator, io);
        defer s2c.deinit();
        try s2c.writeAll(&[12]u8{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2 });
        s2c.closeWrite(); // immediate FIN right after `sn`

        var c2p = MockPipe.init(allocator, io);
        defer c2p.deinit();
        var p2c = MockPipe.init(allocator, io);
        defer p2c.deinit();

        var quic_end = MockDuplexStream{ .rx = &s2c, .tx = &c2s };
        var local_end = MockDuplexStream{ .rx = &c2p, .tx = &p2c };

        const res = relayGeneric(allocator, io, &local_end, &quic_end, .{
            .dst_bytes = dst,
            .password = "pass",
        });

        // Must NOT hang even though local client never closed `c2p`!
        try std.testing.expect(res.handshake_done);
        try std.testing.expectEqual(@as(u64, 0), res.bytes_recv);
        try std.testing.expect(res.err == null);
    }
}

test "brook_stream compiles cleanly with exact QuicStream contract (narrow error sets + ?u32 setReadTimeout) and TcpLocalStream" {
    const StrictQuicStream = struct {
        pub const StreamError = error{ StreamReset, ConnectionClosed, Timeout };
        last_timeout: ?u32 = null,
        pub fn read(_: *@This(), _: []u8) StreamError!usize {
            return 0;
        }
        pub fn writeAll(_: *@This(), _: []const u8) StreamError!void {}
        pub fn finishWrite(_: *@This()) StreamError!void {}
        pub fn reset(_: *@This(), _: u64) void {}
        pub fn setReadTimeout(self: *@This(), timeout_ms: ?u32) void {
            self.last_timeout = timeout_ms;
        }
        pub fn close(_: *@This()) void {}
    };

    // Compile-time check that relayTcp instantiates cleanly with std.Io.net.Stream + *StrictQuicStream
    const fn_ptr = &relayTcp;
    _ = fn_ptr;
    const InstType = @TypeOf(struct {
        fn check(alloc: std.mem.Allocator, io: std.Io, s: std.Io.net.Stream, q: *StrictQuicStream, o: RelayOptions) RelayResult {
            return relayTcp(alloc, io, s, q, o);
        }
    }.check);
    _ = InstType;

    // Runtime check that setReadTimeout(?u32) is actually invoked during handshake
    var q = StrictQuicStream{};
    var c2p = MockPipe.init(std.testing.allocator, std.testing.io);
    defer c2p.deinit();
    var p2c = MockPipe.init(std.testing.allocator, std.testing.io);
    defer p2c.deinit();
    var local = MockDuplexStream{ .rx = &c2p, .tx = &p2c };

    var dst_buf: [brook_crypto.MAX_DST_LEN]u8 = undefined;
    const dst = try brook_crypto.encodeDestination("127.0.0.1", 443, &dst_buf);
    const res = relayGeneric(std.testing.allocator, std.testing.io, &local, &q, .{
        .dst_bytes = dst,
        .password = "pw",
        .handshake_timeout_ms = 7500,
    });
    try std.testing.expect(!res.handshake_done);
    try std.testing.expectEqual(@as(?u32, 7500), q.last_timeout);
}
