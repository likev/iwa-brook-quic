const std = @import("std");

const c = struct {
    pub const QSHIM_POLL_UDP: c_int = 1;
    pub const QSHIM_POLL_WAKE: c_int = 2;

    pub const QSHIM_WRITE_FLAG_NONE: u32 = 0;
    pub const QSHIM_WRITE_FLAG_FIN: u32 = 1;
    pub const QSHIM_WRITE_FLAG_MORE: u32 = 2;

    pub const qshim_udp_t = extern struct {
        sock: isize,
        wake_sock: isize,
        local_addr: [128]u8,
        local_addrlen: u32,
        remote_addr: [128]u8,
        remote_addrlen: u32,
        family: c_int,
    };

    pub const qshim_conn_config_t = extern struct {
        server_host: [*:0]const u8,
        sni: ?[*:0]const u8,
        alpn: [*:0]const u8,
        ca_path: ?[*:0]const u8,
        insecure: c_int,
        handshake_timeout_ns: u64,
        idle_timeout_ns: u64,
        keepalive_ns: u64,
        initial_max_stream_data: u64,
        initial_max_data: u64,
        initial_max_streams_bidi: u64,
    };

    pub const qshim_callbacks_t = extern struct {
        on_handshake_completed: ?*const fn (?*anyopaque) callconv(.c) void,
        on_recv_stream_data: ?*const fn (?*anyopaque, i64, [*c]const u8, usize, c_int) callconv(.c) void,
        on_acked_stream_data_offset: ?*const fn (?*anyopaque, i64, u64, u64) callconv(.c) void,
        on_stream_close: ?*const fn (?*anyopaque, i64, u64) callconv(.c) void,
        on_stream_reset: ?*const fn (?*anyopaque, i64, u64) callconv(.c) void,
        on_stream_stop_sending: ?*const fn (?*anyopaque, i64, u64) callconv(.c) void,
        on_extend_max_streams_bidi: ?*const fn (?*anyopaque, u64) callconv(.c) void,
        on_extend_max_stream_data: ?*const fn (?*anyopaque, i64, u64) callconv(.c) void,
    };

    pub const qshim_conn_t = opaque {};

    pub extern "c" fn qshim_global_init() c_int;
    pub extern "c" fn qshim_now_ns() u64;

    pub extern "c" fn qshim_udp_open(
        host: [*:0]const u8,
        port: u16,
        out: *qshim_udp_t,
        err_buf: [*]u8,
        err_cap: usize,
    ) c_int;
    pub extern "c" fn qshim_udp_close(udp: *qshim_udp_t) void;
    pub extern "c" fn qshim_udp_wake(udp: *qshim_udp_t) void;
    pub extern "c" fn qshim_udp_poll(udp: *qshim_udp_t, timeout_ms: c_int) c_int;
    pub extern "c" fn qshim_udp_recv(udp: *qshim_udp_t, buf: [*]u8, cap: usize) c_int;
    pub extern "c" fn qshim_udp_send(udp: *qshim_udp_t, buf: [*]const u8, len: usize) c_int;

    pub extern "c" fn qshim_conn_new(
        cfg: *const qshim_conn_config_t,
        udp: *const qshim_udp_t,
        cbs: *const qshim_callbacks_t,
        user_ctx: ?*anyopaque,
        err_buf: [*]u8,
        err_cap: usize,
    ) ?*qshim_conn_t;
    pub extern "c" fn qshim_conn_free(conn: *qshim_conn_t) void;

    pub extern "c" fn qshim_conn_read_pkt(
        conn: *qshim_conn_t,
        udp: *const qshim_udp_t,
        data: [*]const u8,
        datalen: usize,
        ts: u64,
    ) c_int;

    pub extern "c" fn qshim_conn_write_stream(
        conn: *qshim_conn_t,
        pkt_buf: [*]u8,
        pkt_cap: usize,
        flags: u32,
        stream_id: i64,
        data: ?[*]const u8,
        data_len: usize,
        out_wdatalen: *i64,
        ts: u64,
    ) i64;

    pub extern "c" fn qshim_conn_open_bidi_stream(
        conn: *qshim_conn_t,
        out_stream_id: *i64,
        stream_user_data: ?*anyopaque,
    ) c_int;
    pub extern "c" fn qshim_conn_extend_stream_offset(
        conn: *qshim_conn_t,
        stream_id: i64,
        count: usize,
    ) void;
    pub extern "c" fn qshim_conn_shutdown_stream(
        conn: *qshim_conn_t,
        stream_id: i64,
        app_error_code: u64,
    ) c_int;
    pub extern "c" fn qshim_conn_shutdown_stream_read(
        conn: *qshim_conn_t,
        stream_id: i64,
        app_error_code: u64,
    ) c_int;

    pub extern "c" fn qshim_conn_get_expiry(conn: *qshim_conn_t) u64;
    pub extern "c" fn qshim_conn_handle_expiry(conn: *qshim_conn_t, ts: u64) c_int;
    pub extern "c" fn qshim_conn_is_handshake_completed(conn: *qshim_conn_t) c_int;
    pub extern "c" fn qshim_conn_in_closing_or_draining(conn: *qshim_conn_t) c_int;
    pub extern "c" fn qshim_conn_write_close(
        conn: *qshim_conn_t,
        pkt_buf: [*]u8,
        pkt_cap: usize,
        app_error_code: u64,
        ts: u64,
    ) i64;
    pub extern "c" fn qshim_conn_get_streams_bidi_left(conn: *qshim_conn_t) u64;
    pub extern "c" fn qshim_conn_get_max_tx_payload(conn: *qshim_conn_t) usize;
    pub extern "c" fn qshim_conn_is_write_more(rv: i64) c_int;
    pub extern "c" fn qshim_conn_is_stream_data_blocked(rv: i64) c_int;
    pub extern "c" fn qshim_conn_strerror(err: c_int) [*:0]const u8;
};

pub const QuicError = error{
    InitFailed,
    ConnectFailed,
    HandshakeFailed,
    HandshakeTimeout,
    ConnectionClosed,
    StreamOpenFailed,
    StreamReset,
    StreamClosed,
    WriteAfterFin,
    Timeout,
    OutOfMemory,
};

pub const QuicConfig = struct {
    server_host: []const u8,
    server_port: u16,
    sni: ?[]const u8 = null,
    alpn: []const u8 = "brook-quic",
    ca_path: ?[]const u8 = null,
    insecure: bool = false,
    handshake_timeout_ms: u32 = 10_000,
    idle_timeout_ms: u32 = 300_000,
    keepalive_ms: u32 = 25_000,
    verbose: bool = false,
};

const STREAM_SEND_BUF_LIMIT: u64 = 2 * 1024 * 1024; // 2 MiB queued/in-flight cap per stream
const STREAM_SEND_CHUNK_MAX: usize = 32 * 1024;
const STREAM_RECV_WINDOW_INIT: u64 = 4 * 1024 * 1024; // 4 MiB per stream
const CONN_RECV_WINDOW_INIT: u64 = 16 * 1024 * 1024; // 16 MiB per connection
const WINDOW_UPDATE_THRESHOLD: usize = 64 * 1024;
const MAX_UDP_PKT: usize = 1500;
const MAX_RECV_PKT: usize = 65536;

/// Heap-allocated immutable chunk of stream send data.
/// Kept alive in-place until ngtcp2 acknowledges it via `on_acked_stream_data_offset`
/// (or closes the stream via `on_stream_close`) to honor ngtcp2's zero-copy retransmission contract.
const SendChunk = struct {
    next: ?*SendChunk = null,
    start_offset: u64,
    data: []u8,
};

pub const QuicStream = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    conn: *QuicConnection,
    stream_id: i64,
    ref_count: std.atomic.Value(u32),

    // Receive side (protected by conn.mutex)
    recv_buf: std.ArrayList(u8) = .empty,
    recv_head: usize = 0,
    pending_window_update: usize = 0,
    recv_fin: bool = false,
    recv_reset: bool = false,
    recv_reset_code: u64 = 0,
    read_timeout_ms: ?u32 = null,
    read_cond: std.Io.Condition = .init,

    // Send side (protected by conn.mutex)
    send_head: ?*SendChunk = null,
    send_tail: ?*SendChunk = null,
    send_cursor: ?*SendChunk = null,
    send_acked_offset: u64 = 0,
    send_sent_offset: u64 = 0,
    send_total_offset: u64 = 0,
    send_fin_queued: bool = false,
    send_fin_sent: bool = false,
    send_closed: bool = false,
    ngtcp2_closed: bool = false,
    caller_closed: bool = false,
    write_cond: std.Io.Condition = .init,

    fn retain(self: *QuicStream) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    fn release(self: *QuicStream) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.freeAllSendChunks();
            self.recv_buf.deinit(self.allocator);
            const conn = self.conn;
            const alloc = self.allocator;
            alloc.destroy(self);
            conn.release();
        }
    }

    fn freeAllSendChunks(self: *QuicStream) void {
        var cur = self.send_head;
        while (cur) |ch| {
            const nxt = ch.next;
            self.allocator.free(ch.data);
            self.allocator.destroy(ch);
            cur = nxt;
        }
        self.send_head = null;
        self.send_tail = null;
        self.send_cursor = null;
    }

    /// Reads up to `buf.len` bytes from the QUIC stream.
    /// Blocks until at least 1 byte is available, returns `0` on clean peer FIN (EOF),
    /// or returns an error on reset, connection loss, or read timeout.
    pub fn read(self: *QuicStream, buf: []u8) QuicError!usize {
        if (buf.len == 0) return 0;

        const conn = self.conn;
        conn.mutex.lockUncancelable(self.io);
        defer conn.mutex.unlock(self.io);

        const timeout_ms = self.read_timeout_ms;
        const deadline: ?std.Io.Timeout = if (timeout_ms) |ms| .{
            .deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{
                .raw = std.Io.Duration.fromMilliseconds(ms),
                .clock = .awake,
            }),
        } else null;

        while (true) {
            const avail = self.recv_buf.items.len - self.recv_head;
            if (avail > 0) {
                const take = @min(avail, buf.len);
                @memcpy(buf[0..take], self.recv_buf.items[self.recv_head .. self.recv_head + take]);
                self.recv_head += take;

                if (self.recv_head == self.recv_buf.items.len) {
                    self.recv_buf.clearRetainingCapacity();
                    self.recv_head = 0;
                } else if (self.recv_head >= 64 * 1024) {
                    const rem = self.recv_buf.items.len - self.recv_head;
                    std.mem.copyForwards(u8, self.recv_buf.items[0..rem], self.recv_buf.items[self.recv_head..]);
                    self.recv_buf.items.len = rem;
                    self.recv_head = 0;
                }

                self.pending_window_update += take;
                if (!self.ngtcp2_closed and !conn.dead and
                    (self.pending_window_update >= WINDOW_UPDATE_THRESHOLD or self.recv_buf.items.len == 0))
                {
                    c.qshim_conn_extend_stream_offset(conn.qconn, self.stream_id, self.pending_window_update);
                    self.pending_window_update = 0;
                    conn.wakeDriver();
                }

                return take;
            }

            if (self.recv_fin) return 0;
            if (self.recv_reset) return error.StreamReset;
            if (conn.dead) return error.ConnectionClosed;
            if (self.caller_closed) return error.StreamClosed;

            if (deadline) |dl| {
                self.read_cond.waitTimeout(self.io, &conn.mutex, dl) catch |err| switch (err) {
                    error.Timeout => return error.Timeout,
                    error.Canceled => return error.StreamClosed,
                };
            } else {
                self.read_cond.waitUncancelable(self.io, &conn.mutex);
            }
        }
    }

    /// Writes all bytes in `data` to the QUIC stream with flow-control backpressure.
    pub fn writeAll(self: *QuicStream, data: []const u8) QuicError!void {
        if (data.len == 0) return;

        const conn = self.conn;
        var offset: usize = 0;

        while (offset < data.len) {
            const chunk_len = @min(data.len - offset, STREAM_SEND_CHUNK_MAX);

            conn.mutex.lockUncancelable(self.io);
            while (self.send_total_offset - self.send_acked_offset >= STREAM_SEND_BUF_LIMIT and
                !self.send_closed and !self.send_fin_queued and !conn.dead and !self.caller_closed)
            {
                self.write_cond.waitUncancelable(self.io, &conn.mutex);
            }

            if (conn.dead) {
                conn.mutex.unlock(self.io);
                return error.ConnectionClosed;
            }
            if (self.send_closed or self.ngtcp2_closed) {
                conn.mutex.unlock(self.io);
                return error.StreamReset;
            }
            if (self.send_fin_queued or self.caller_closed) {
                conn.mutex.unlock(self.io);
                return error.WriteAfterFin;
            }

            const chunk_buf = self.allocator.alloc(u8, chunk_len) catch {
                conn.mutex.unlock(self.io);
                return error.OutOfMemory;
            };
            @memcpy(chunk_buf, data[offset .. offset + chunk_len]);

            const ch = self.allocator.create(SendChunk) catch {
                self.allocator.free(chunk_buf);
                conn.mutex.unlock(self.io);
                return error.OutOfMemory;
            };
            ch.* = .{
                .next = null,
                .start_offset = self.send_total_offset,
                .data = chunk_buf,
            };

            if (self.send_tail) |tail| {
                tail.next = ch;
            } else {
                self.send_head = ch;
            }
            self.send_tail = ch;
            if (self.send_cursor == null) {
                self.send_cursor = ch;
            }
            self.send_total_offset += chunk_len;

            conn.mutex.unlock(self.io);
            conn.wakeDriver();

            offset += chunk_len;
        }
    }

    /// Half-closes the write side of the stream (sends QUIC FIN). Idempotent; read side stays open.
    pub fn finishWrite(self: *QuicStream) QuicError!void {
        const conn = self.conn;
        conn.mutex.lockUncancelable(self.io);
        defer conn.mutex.unlock(self.io);

        if (self.send_fin_queued) return;
        if (conn.dead) return error.ConnectionClosed;
        if (self.send_closed or self.ngtcp2_closed) return;

        self.send_fin_queued = true;
        self.write_cond.broadcast(self.io);
        conn.wakeDriver();
    }

    /// Aborts both directions of the stream (`RESET_STREAM` + `STOP_SENDING`).
    pub fn reset(self: *QuicStream, error_code: u64) void {
        const conn = self.conn;
        conn.mutex.lockUncancelable(self.io);
        const should_shutdown = !self.ngtcp2_closed and !conn.dead;
        self.send_closed = true;
        if (!self.recv_fin) {
            self.recv_reset = true;
            self.recv_reset_code = error_code;
        }
        if (should_shutdown) {
            _ = c.qshim_conn_shutdown_stream(conn.qconn, self.stream_id, error_code);
        }
        self.read_cond.broadcast(self.io);
        self.write_cond.broadcast(self.io);
        conn.mutex.unlock(self.io);
        if (should_shutdown) {
            conn.wakeDriver();
        }
    }

    /// Sets optional per-`read` timeout in milliseconds (`null` disables timeout).
    pub fn setReadTimeout(self: *QuicStream, timeout_ms: ?u32) void {
        const conn = self.conn;
        conn.mutex.lockUncancelable(self.io);
        self.read_timeout_ms = timeout_ms;
        conn.mutex.unlock(self.io);
    }

    /// Releases the caller's ownership of this stream handle.
    /// Sends FIN if write side is still open, cancels unread peer data with `0x100` if needed,
    /// and frees the stream once ngtcp2 has also completed cleanup.
    pub fn close(self: *QuicStream) void {
        const conn = self.conn;
        conn.mutex.lockUncancelable(self.io);
        if (self.caller_closed) {
            conn.mutex.unlock(self.io);
            return;
        }
        self.caller_closed = true;

        var need_wake = false;
        if (!self.ngtcp2_closed and !conn.dead) {
            if (!self.send_fin_queued and !self.send_closed) {
                self.send_fin_queued = true;
                need_wake = true;
            }
            if (!self.recv_fin and !self.recv_reset) {
                _ = c.qshim_conn_shutdown_stream_read(conn.qconn, self.stream_id, 0x100);
                need_wake = true;
            }
        }

        self.read_cond.broadcast(self.io);
        self.write_cond.broadcast(self.io);
        conn.mutex.unlock(self.io);

        if (need_wake) {
            conn.wakeDriver();
        }

        self.release();
    }
};

const QuicConnection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    verbose: bool,
    ref_count: std.atomic.Value(u32),

    udp: c.qshim_udp_t,
    qconn: *c.qshim_conn_t,

    mutex: std.Io.Mutex = .init,
    handshake_cond: std.Io.Condition = .init,
    streams_cond: std.Io.Condition = .init,
    streams: std.AutoHashMapUnmanaged(i64, *QuicStream) = .empty,
    rr_cursor: usize = 0,

    handshake_done: bool = false,
    stopping: bool = false,
    dead: bool = false,
    driver_thread: ?std.Thread = null,

    fn create(allocator: std.mem.Allocator, io: std.Io, config: QuicConfig) QuicError!*QuicConnection {
        if (c.qshim_global_init() != 0) {
            return error.InitFailed;
        }

        const host_z = allocator.dupeSentinel(u8, config.server_host, 0) catch return error.OutOfMemory;
        defer allocator.free(host_z);

        const sni_z: ?[:0]u8 = if (config.sni) |s|
            (allocator.dupeSentinel(u8, s, 0) catch return error.OutOfMemory)
        else
            null;
        defer if (sni_z) |s| allocator.free(s);

        const alpn_z = allocator.dupeSentinel(u8, if (config.alpn.len > 0) config.alpn else "brook-quic", 0) catch return error.OutOfMemory;
        defer allocator.free(alpn_z);

        const ca_z: ?[:0]u8 = if (config.ca_path) |p|
            (allocator.dupeSentinel(u8, p, 0) catch return error.OutOfMemory)
        else
            null;
        defer if (ca_z) |p| allocator.free(p);

        const self = allocator.create(QuicConnection) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);

        var err_buf: [256]u8 = undefined;
        var udp: c.qshim_udp_t = undefined;
        if (c.qshim_udp_open(host_z.ptr, config.server_port, &udp, &err_buf, err_buf.len) != 0) {
            if (config.verbose) {
                std.debug.print("[quic] udp_open({s}:{d}) failed: {s}\n", .{
                    config.server_host,
                    config.server_port,
                    std.mem.sliceTo(&err_buf, 0),
                });
            }
            return error.ConnectFailed;
        }
        errdefer c.qshim_udp_close(&udp);

        const shim_cfg = c.qshim_conn_config_t{
            .server_host = host_z.ptr,
            .sni = if (sni_z) |s| s.ptr else null,
            .alpn = alpn_z.ptr,
            .ca_path = if (ca_z) |p| p.ptr else null,
            .insecure = if (config.insecure) 1 else 0,
            .handshake_timeout_ns = @as(u64, config.handshake_timeout_ms) * 1_000_000,
            .idle_timeout_ns = @as(u64, config.idle_timeout_ms) * 1_000_000,
            .keepalive_ns = @as(u64, config.keepalive_ms) * 1_000_000,
            .initial_max_stream_data = STREAM_RECV_WINDOW_INIT,
            .initial_max_data = CONN_RECV_WINDOW_INIT,
            .initial_max_streams_bidi = 128,
        };

        const cbs = c.qshim_callbacks_t{
            .on_handshake_completed = cbHandshakeCompleted,
            .on_recv_stream_data = cbRecvStreamData,
            .on_acked_stream_data_offset = cbAckedStreamDataOffset,
            .on_stream_close = cbStreamClose,
            .on_stream_reset = cbStreamReset,
            .on_stream_stop_sending = cbStreamStopSending,
            .on_extend_max_streams_bidi = cbExtendMaxStreamsBidi,
            .on_extend_max_stream_data = cbExtendMaxStreamData,
        };

        const qconn = c.qshim_conn_new(&shim_cfg, &udp, &cbs, self, &err_buf, err_buf.len) orelse {
            if (config.verbose) {
                std.debug.print("[quic] conn_new failed: {s}\n", .{std.mem.sliceTo(&err_buf, 0)});
            }
            return error.ConnectFailed;
        };
        errdefer c.qshim_conn_free(qconn);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .verbose = config.verbose,
            .ref_count = .init(2), // 1 for caller (QuicClient), 1 for driver thread
            .udp = udp,
            .qconn = qconn,
        };

        const thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, driverMain, .{self}) catch {
            // Undo driver ref; errdefer handles qconn, udp, self
            return error.InitFailed;
        };
        self.driver_thread = thread;

        // Wait for QUIC + TLS 1.3 handshake to complete
        self.waitHandshake(config.handshake_timeout_ms) catch |err| {
            self.requestStop();
            if (self.driver_thread) |t| {
                t.join();
                self.driver_thread = null;
            }
            self.release();
            return err;
        };

        return self;
    }

    fn retain(self: *QuicConnection) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    fn release(self: *QuicConnection) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.streams.deinit(self.allocator);
            c.qshim_conn_free(self.qconn);
            c.qshim_udp_close(&self.udp);
            const alloc = self.allocator;
            alloc.destroy(self);
        }
    }

    fn wakeDriver(self: *QuicConnection) void {
        c.qshim_udp_wake(&self.udp);
    }

    fn requestStop(self: *QuicConnection) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.handshake_cond.broadcast(self.io);
        self.streams_cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.wakeDriver();
    }

    fn shutdownAndJoin(self: *QuicConnection) void {
        self.requestStop();
        if (self.driver_thread) |t| {
            t.join();
            self.driver_thread = null;
        }
    }

    fn isDead(self: *QuicConnection) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.dead or self.stopping;
    }

    fn waitHandshake(self: *QuicConnection, timeout_ms: u32) QuicError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const dl = std.Io.Timeout{
            .deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{
                .raw = std.Io.Duration.fromMilliseconds(timeout_ms),
                .clock = .awake,
            }),
        };

        while (!self.handshake_done and !self.dead and !self.stopping) {
            self.handshake_cond.waitTimeout(self.io, &self.mutex, dl) catch |err| switch (err) {
                error.Timeout => return error.HandshakeTimeout,
                error.Canceled => return error.HandshakeFailed,
            };
        }

        if (!self.handshake_done) return error.HandshakeFailed;
    }

    fn openBidiStream(self: *QuicConnection) QuicError!*QuicStream {
        self.mutex.lockUncancelable(self.io);

        const dl = std.Io.Timeout{
            .deadline = std.Io.Clock.Timestamp.fromNow(self.io, .{
                .raw = std.Io.Duration.fromMilliseconds(10_000),
                .clock = .awake,
            }),
        };

        var stream_id: i64 = -1;
        while (true) {
            if (self.dead or self.stopping) {
                self.mutex.unlock(self.io);
                return error.ConnectionClosed;
            }

            if (c.qshim_conn_get_streams_bidi_left(self.qconn) > 0) {
                const rv = c.qshim_conn_open_bidi_stream(self.qconn, &stream_id, null);
                if (rv == 0) break;
                if (self.verbose) {
                    std.debug.print("[quic] open_bidi_stream failed: {s}\n", .{
                        std.mem.span(c.qshim_conn_strerror(rv)),
                    });
                }
                self.mutex.unlock(self.io);
                return error.StreamOpenFailed;
            }

            self.streams_cond.waitTimeout(self.io, &self.mutex, dl) catch |err| switch (err) {
                error.Timeout => {
                    self.mutex.unlock(self.io);
                    return error.Timeout;
                },
                error.Canceled => {
                    self.mutex.unlock(self.io);
                    return error.ConnectionClosed;
                },
            };
        }

        const st = self.allocator.create(QuicStream) catch {
            _ = c.qshim_conn_shutdown_stream(self.qconn, stream_id, 0x100);
            self.mutex.unlock(self.io);
            return error.OutOfMemory;
        };
        self.retain(); // stream holds a ref to connection
        st.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .conn = self,
            .stream_id = stream_id,
            .ref_count = .init(2), // 1 for caller, 1 for conn.streams map
        };

        self.streams.put(self.allocator, stream_id, st) catch {
            _ = c.qshim_conn_shutdown_stream(self.qconn, stream_id, 0x100);
            self.mutex.unlock(self.io);
            self.allocator.destroy(st);
            self.release();
            return error.OutOfMemory;
        };

        self.mutex.unlock(self.io);
        self.wakeDriver();
        return st;
    }

    // ========================================================================
    // Driver Thread (owns all UDP recv/send + ngtcp2 timer/packet pump)
    // ========================================================================

    fn driverMain(self: *QuicConnection) void {
        defer self.release();

        const recv_buf = self.allocator.alloc(u8, MAX_RECV_PKT) catch {
            self.markDeadAndDrain();
            return;
        };
        defer self.allocator.free(recv_buf);

        // Kick off QUIC ClientHello Initial packet immediately
        self.mutex.lockUncancelable(self.io);
        var init_cap = false;
        if (!self.flushAllWritesLocked(&init_cap)) {
            self.dead = true;
        }
        self.mutex.unlock(self.io);

        var need_immediate_poll = false;
        while (true) {
            // Compute next poll timeout under lock
            self.mutex.lockUncancelable(self.io);
            if (self.dead or self.stopping) {
                if (self.stopping and !self.dead) {
                    var close_pkt: [MAX_UDP_PKT]u8 = undefined;
                    const n = c.qshim_conn_write_close(self.qconn, &close_pkt, close_pkt.len, 0, c.qshim_now_ns());
                    if (n > 0) {
                        _ = c.qshim_udp_send(&self.udp, &close_pkt, @intCast(n));
                    }
                }
                self.mutex.unlock(self.io);
                break;
            }

            const now = c.qshim_now_ns();
            const expiry = c.qshim_conn_get_expiry(self.qconn);
            var timeout_ms: c_int = 50;
            if (need_immediate_poll) {
                timeout_ms = 0;
            } else if (expiry == std.math.maxInt(u64)) {
                timeout_ms = 250;
            } else if (expiry <= now) {
                timeout_ms = 0;
            } else {
                const diff_ms = (expiry - now) / 1_000_000;
                timeout_ms = @intCast(@min(@max(diff_ms, 1), 250));
            }
            need_immediate_poll = false;
            self.mutex.unlock(self.io);

            // Wait for UDP packet, wakeup signal, or timer expiry
            const poll_res = c.qshim_udp_poll(&self.udp, timeout_ms);
            if (poll_res < 0) {
                break;
            }

            self.mutex.lockUncancelable(self.io);
            if (self.stopping or self.dead) {
                self.mutex.unlock(self.io);
                continue;
            }

            // 1. Drain all available UDP datagrams
            if ((poll_res & c.QSHIM_POLL_UDP) != 0) {
                var pkts_read: usize = 0;
                while (pkts_read < 128) : (pkts_read += 1) {
                    const nread = c.qshim_udp_recv(&self.udp, recv_buf.ptr, recv_buf.len);
                    if (nread <= 0) break;

                    const rv = c.qshim_conn_read_pkt(self.qconn, &self.udp, recv_buf.ptr, @intCast(nread), c.qshim_now_ns());
                    if (rv != 0) {
                        if (self.verbose) {
                            std.debug.print("[quic] read_pkt error: {s}\n", .{
                                std.mem.span(c.qshim_conn_strerror(rv)),
                            });
                        }
                        self.dead = true;
                        break;
                    }
                }
                if (pkts_read >= 128) need_immediate_poll = true;
            }

            // 2. Handle ngtcp2 timers (loss detection, idle timeout, keepalive, handshake timeout)
            if (!self.dead) {
                const cur_ts = c.qshim_now_ns();
                const exp = c.qshim_conn_get_expiry(self.qconn);
                if (exp != std.math.maxInt(u64) and cur_ts >= exp) {
                    const rv = c.qshim_conn_handle_expiry(self.qconn, cur_ts);
                    if (rv != 0) {
                        if (self.verbose) {
                            std.debug.print("[quic] handle_expiry error: {s}\n", .{
                                std.mem.span(c.qshim_conn_strerror(rv)),
                            });
                        }
                        self.dead = true;
                    }
                }
            }

            // 3. Flush outgoing stream data, FINs, CRYPTO, ACKs, MAX_STREAM_DATA
            if (!self.dead) {
                var hit_cap = false;
                if (!self.flushAllWritesLocked(&hit_cap)) {
                    self.dead = true;
                }
                if (hit_cap) need_immediate_poll = true;
            }

            if (c.qshim_conn_in_closing_or_draining(self.qconn) != 0) {
                self.dead = true;
            }

            self.mutex.unlock(self.io);
        }

        self.markDeadAndDrain();
    }

    /// Writes pending stream frames (round-robin across streams) plus non-stream QUIC control frames.
    /// Must be called with `self.mutex` held. Returns `false` on fatal ngtcp2 error.
    fn flushAllWritesLocked(self: *QuicConnection, hit_cap: *bool) bool {
        hit_cap.* = false;
        var pkt_buf: [MAX_UDP_PKT]u8 = undefined;
        const max_pkt = @min(c.qshim_conn_get_max_tx_payload(self.qconn), pkt_buf.len);
        var total_pkts_sent: usize = 0;

        // Collect stream IDs with pending send data or FIN (avoid holding iterator across mutations)
        var pending_ids: [128]i64 = undefined;
        var pending_count: usize = 0;
        {
            var it = self.streams.iterator();
            while (it.next()) |entry| {
                const st = entry.value_ptr.*;
                if (st.send_closed or st.ngtcp2_closed) continue;
                const has_data = st.send_sent_offset < st.send_total_offset;
                const has_fin = st.send_fin_queued and !st.send_fin_sent;
                if ((has_data or has_fin) and pending_count < pending_ids.len) {
                    pending_ids[pending_count] = st.stream_id;
                    pending_count += 1;
                }
            }
        }

        // Fair round-robin write pass across active streams
        if (pending_count > 0 and self.handshake_done) {
            var rounds: usize = 0;
            while (rounds < 8 and total_pkts_sent < 64) : (rounds += 1) {
                var sent_in_round: usize = 0;
                var idx: usize = 0;
                while (idx < pending_count and total_pkts_sent < 64) : (idx += 1) {
                    const pos = (self.rr_cursor + idx) % pending_count;
                    const sid = pending_ids[pos];
                    const st = self.streams.get(sid) orelse continue;
                    if (st.send_closed or st.ngtcp2_closed) continue;

                    var burst: usize = 0;
                    while (burst < 4 and total_pkts_sent < 64) : (burst += 1) {
                        const has_data = st.send_sent_offset < st.send_total_offset;
                        const has_fin = st.send_fin_queued and !st.send_fin_sent;
                        if (!has_data and !has_fin) break;

                        var ptr: ?[*]const u8 = null;
                        var len: usize = 0;
                        var flags: u32 = c.QSHIM_WRITE_FLAG_NONE;

                        if (has_data) {
                            // Advance cursor to chunk containing send_sent_offset
                            while (st.send_cursor) |cur| {
                                if (st.send_sent_offset < cur.start_offset + cur.data.len) break;
                                st.send_cursor = cur.next;
                            }
                            if (st.send_cursor) |cur| {
                                const rel: usize = @intCast(st.send_sent_offset - cur.start_offset);
                                ptr = cur.data[rel..].ptr;
                                len = cur.data.len - rel;
                                if (st.send_fin_queued and cur.start_offset + cur.data.len == st.send_total_offset) {
                                    flags |= c.QSHIM_WRITE_FLAG_FIN;
                                }
                            } else {
                                break;
                            }
                        } else if (has_fin) {
                            flags |= c.QSHIM_WRITE_FLAG_FIN;
                        }

                        var wdatalen: i64 = -1;
                        const rv = c.qshim_conn_write_stream(
                            self.qconn,
                            &pkt_buf,
                            max_pkt,
                            flags,
                            sid,
                            ptr,
                            len,
                            &wdatalen,
                            c.qshim_now_ns(),
                        );

                        if (rv < 0) {
                            if (c.qshim_conn_is_write_more(rv) != 0) {
                                if (wdatalen > 0) {
                                    st.send_sent_offset += @intCast(wdatalen);
                                }
                                if ((flags & c.QSHIM_WRITE_FLAG_FIN) != 0 and
                                    wdatalen >= 0 and
                                    st.send_sent_offset == st.send_total_offset)
                                {
                                    st.send_fin_sent = true;
                                }
                                continue;
                            }
                            if (c.qshim_conn_is_stream_data_blocked(rv) != 0) {
                                break;
                            }
                            if (self.verbose) {
                                std.debug.print("[quic] write_stream(id={d}) err: {s}\n", .{
                                    sid,
                                    std.mem.span(c.qshim_conn_strerror(@intCast(rv))),
                                });
                            }
                            return false;
                        }

                        if (wdatalen > 0) {
                            st.send_sent_offset += @intCast(wdatalen);
                        }
                        if ((flags & c.QSHIM_WRITE_FLAG_FIN) != 0 and
                            wdatalen >= 0 and
                            st.send_sent_offset == st.send_total_offset)
                        {
                            st.send_fin_sent = true;
                        }

                        if (rv == 0) {
                            // Stream or connection CWND full right now
                            break;
                        }

                        const sent = c.qshim_udp_send(&self.udp, &pkt_buf, @intCast(rv));
                        if (sent < 0) {
                            return false;
                        }
                        sent_in_round += 1;
                        total_pkts_sent += 1;
                    }
                }
                self.rr_cursor = (self.rr_cursor + 1) % pending_count;
                if (sent_in_round == 0) break;
            }
        }

        if (total_pkts_sent >= 64) hit_cap.* = true;

        // Flush non-stream packets (Initial/Handshake CRYPTO, ACKs, MAX_STREAM_DATA, PING, RESET_STREAM)
        var ctrl_count: usize = 0;
        while (ctrl_count < 32) : (ctrl_count += 1) {
            var wdatalen: i64 = 0;
            const rv = c.qshim_conn_write_stream(
                self.qconn,
                &pkt_buf,
                max_pkt,
                c.QSHIM_WRITE_FLAG_NONE,
                -1,
                null,
                0,
                &wdatalen,
                c.qshim_now_ns(),
            );
            if (rv < 0) {
                if (self.verbose) {
                    std.debug.print("[quic] write_stream(ctrl) err: {s}\n", .{
                        std.mem.span(c.qshim_conn_strerror(@intCast(rv))),
                    });
                }
                return false;
            }
            if (rv == 0) break;

            const sent = c.qshim_udp_send(&self.udp, &pkt_buf, @intCast(rv));
            if (sent < 0) return false;
        }

        return true;
    }

    fn markDeadAndDrain(self: *QuicConnection) void {
        var to_release: std.ArrayList(*QuicStream) = .empty;
        defer to_release.deinit(self.allocator);

        self.mutex.lockUncancelable(self.io);
        self.dead = true;
        self.handshake_cond.broadcast(self.io);
        self.streams_cond.broadcast(self.io);

        var it = self.streams.valueIterator();
        while (it.next()) |sp| {
            const st = sp.*;
            st.ngtcp2_closed = true;
            st.send_closed = true;
            if (!st.recv_fin) st.recv_reset = true;
            st.freeAllSendChunks();
            st.read_cond.broadcast(self.io);
            st.write_cond.broadcast(self.io);
            to_release.append(self.allocator, st) catch {};
        }
        self.streams.clearRetainingCapacity();
        self.mutex.unlock(self.io);

        for (to_release.items) |st| {
            st.release();
        }
    }

    // ========================================================================
    // ngtcp2 C Callbacks (ALWAYS invoked on driver thread with self.mutex HELD)
    // ========================================================================

    fn cbHandshakeCompleted(user_ctx: ?*anyopaque) callconv(.c) void {
        const self: *QuicConnection = @ptrCast(@alignCast(user_ctx orelse return));
        self.handshake_done = true;
        self.handshake_cond.broadcast(self.io);
        self.streams_cond.broadcast(self.io);
    }

    fn cbRecvStreamData(
        user_ctx: ?*anyopaque,
        stream_id: i64,
        data: [*c]const u8,
        datalen: usize,
        fin: c_int,
    ) callconv(.c) void {
        const self: *QuicConnection = @ptrCast(@alignCast(user_ctx orelse return));
        const st = self.streams.get(stream_id) orelse {
            // Unexpected server-initiated or already-closed stream: advance conn offset
            if (datalen > 0) {
                c.qshim_conn_extend_stream_offset(self.qconn, stream_id, datalen);
            }
            return;
        };

        if (datalen > 0 and !st.caller_closed) {
            st.recv_buf.appendSlice(st.allocator, data[0..datalen]) catch {
                st.recv_reset = true;
            };
        } else if (datalen > 0) {
            // Caller already closed handle; free receive window so conn doesn't stall
            c.qshim_conn_extend_stream_offset(self.qconn, stream_id, datalen);
        }

        if (fin != 0) {
            st.recv_fin = true;
        }
        st.read_cond.broadcast(self.io);
    }

    fn cbAckedStreamDataOffset(
        user_ctx: ?*anyopaque,
        stream_id: i64,
        offset: u64,
        datalen: u64,
    ) callconv(.c) void {
        const self: *QuicConnection = @ptrCast(@alignCast(user_ctx orelse return));
        const st = self.streams.get(stream_id) orelse return;

        const new_acked = offset + datalen;
        if (new_acked > st.send_acked_offset) {
            st.send_acked_offset = new_acked;
        }

        while (st.send_head) |head| {
            if (head.start_offset + head.data.len > st.send_acked_offset) break;
            st.send_head = head.next;
            if (st.send_head == null) st.send_tail = null;
            if (st.send_cursor == head) st.send_cursor = head.next;
            st.allocator.free(head.data);
            st.allocator.destroy(head);
        }

        st.write_cond.broadcast(self.io);
    }

    fn cbStreamClose(
        user_ctx: ?*anyopaque,
        stream_id: i64,
        app_error_code: u64,
    ) callconv(.c) void {
        const self: *QuicConnection = @ptrCast(@alignCast(user_ctx orelse return));
        const removed = self.streams.fetchRemove(stream_id) orelse return;
        const st = removed.value;

        st.ngtcp2_closed = true;
        st.send_closed = true;
        if (!st.recv_fin) {
            st.recv_reset = true;
            st.recv_reset_code = app_error_code;
        }
        st.freeAllSendChunks();
        st.read_cond.broadcast(self.io);
        st.write_cond.broadcast(self.io);

        // Safe to release while conn.mutex is held: QuicStream.release() never locks conn.mutex,
        // and driver thread holds its own ref on `self` so `self` cannot be freed here.
        st.release();
    }

    fn cbStreamReset(
        user_ctx: ?*anyopaque,
        stream_id: i64,
        app_error_code: u64,
    ) callconv(.c) void {
        const self: *QuicConnection = @ptrCast(@alignCast(user_ctx orelse return));
        const st = self.streams.get(stream_id) orelse return;
        if (!st.recv_fin) {
            st.recv_reset = true;
            st.recv_reset_code = app_error_code;
        }
        st.read_cond.broadcast(self.io);
    }

    fn cbStreamStopSending(
        user_ctx: ?*anyopaque,
        stream_id: i64,
        app_error_code: u64,
    ) callconv(.c) void {
        const self: *QuicConnection = @ptrCast(@alignCast(user_ctx orelse return));
        const st = self.streams.get(stream_id) orelse return;
        _ = app_error_code;
        st.send_closed = true;
        st.write_cond.broadcast(self.io);
    }

    fn cbExtendMaxStreamsBidi(user_ctx: ?*anyopaque, max_streams: u64) callconv(.c) void {
        _ = max_streams;
        const self: *QuicConnection = @ptrCast(@alignCast(user_ctx orelse return));
        self.streams_cond.broadcast(self.io);
    }

    fn cbExtendMaxStreamData(user_ctx: ?*anyopaque, stream_id: i64, max_data: u64) callconv(.c) void {
        _ = stream_id;
        _ = max_data;
        const self: *QuicConnection = @ptrCast(@alignCast(user_ctx orelse return));
        self.wakeDriver();
    }
};

/// Pooled, auto-reconnecting QUIC client using ngtcp2 + wolfSSL.
pub const QuicClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: QuicConfig,
    owned_host: []u8,
    owned_sni: ?[]u8,
    owned_alpn: []u8,
    owned_ca: ?[]u8,

    mutex: std.Io.Mutex = .init,
    active_conn: ?*QuicConnection = null,
    closed: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: QuicConfig) QuicError!*QuicClient {
        if (c.qshim_global_init() != 0) {
            return error.InitFailed;
        }

        const owned_host = allocator.dupe(u8, config.server_host) catch return error.OutOfMemory;
        errdefer allocator.free(owned_host);

        const owned_sni: ?[]u8 = if (config.sni) |s|
            (allocator.dupe(u8, s) catch return error.OutOfMemory)
        else
            null;
        errdefer if (owned_sni) |s| allocator.free(s);

        const owned_alpn = allocator.dupe(u8, config.alpn) catch return error.OutOfMemory;
        errdefer allocator.free(owned_alpn);

        const owned_ca: ?[]u8 = if (config.ca_path) |p|
            (allocator.dupe(u8, p) catch return error.OutOfMemory)
        else
            null;
        errdefer if (owned_ca) |p| allocator.free(p);

        const client = allocator.create(QuicClient) catch return error.OutOfMemory;
        var cfg = config;
        cfg.server_host = owned_host;
        cfg.sni = owned_sni;
        cfg.alpn = owned_alpn;
        cfg.ca_path = owned_ca;

        client.* = .{
            .allocator = allocator,
            .io = io,
            .config = cfg,
            .owned_host = owned_host,
            .owned_sni = owned_sni,
            .owned_alpn = owned_alpn,
            .owned_ca = owned_ca,
        };
        return client;
    }

    pub fn close(self: *QuicClient) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        const old = self.active_conn;
        self.active_conn = null;
        self.mutex.unlock(self.io);

        if (old) |conn| {
            conn.shutdownAndJoin();
            conn.release();
        }
    }

    pub fn deinit(self: *QuicClient) void {
        self.close();
        const alloc = self.allocator;
        alloc.free(self.owned_host);
        if (self.owned_sni) |s| alloc.free(s);
        alloc.free(self.owned_alpn);
        if (self.owned_ca) |p| alloc.free(p);
        alloc.destroy(self);
    }

    /// Returns a new bidirectional QUIC stream, reusing the pooled connection or
    /// transparently establishing a new QUIC+TLS 1.3 connection on demand.
    pub fn openStream(self: *QuicClient) QuicError!*QuicStream {
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            const conn = try self.getOrConnect();
            defer conn.release();

            if (conn.openBidiStream()) |stream| {
                return stream;
            } else |err| {
                if (err == error.ConnectionClosed and attempt == 0) {
                    self.evictIfActive(conn);
                    continue;
                }
                return err;
            }
        }
        return error.ConnectionClosed;
    }

    fn getOrConnect(self: *QuicClient) QuicError!*QuicConnection {
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            return error.ConnectionClosed;
        }
        if (self.active_conn) |conn| {
            if (!conn.isDead()) {
                conn.retain();
                self.mutex.unlock(self.io);
                return conn;
            }
            // Drop stale dead connection
            self.active_conn = null;
            self.mutex.unlock(self.io);
            conn.shutdownAndJoin();
            conn.release();
        } else {
            self.mutex.unlock(self.io);
        }

        // Establish a fresh QUIC connection outside the client lock (or serialized via lock?
        // Actually serializing initial connect under mutex avoids thundering-herd duplicate handshakes
        // when 16 concurrent proxy connections arrive before the first handshake completes!)
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.closed) return error.ConnectionClosed;
        if (self.active_conn) |conn| {
            if (!conn.isDead()) {
                conn.retain();
                return conn;
            }
            self.active_conn = null;
            conn.shutdownAndJoin();
            conn.release();
        }

        const fresh = try QuicConnection.create(self.allocator, self.io, self.config);
        self.active_conn = fresh;
        fresh.retain(); // return retained ref to caller; active_conn holds the original ref
        return fresh;
    }

    fn evictIfActive(self: *QuicClient, dead_conn: *QuicConnection) void {
        self.mutex.lockUncancelable(self.io);
        const match = (self.active_conn == dead_conn);
        if (match) self.active_conn = null;
        self.mutex.unlock(self.io);

        if (match) {
            dead_conn.shutdownAndJoin();
            dead_conn.release();
        }
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "quic shim global init and monotonic clock" {
    try std.testing.expectEqual(@as(c_int, 0), c.qshim_global_init());
    const t1 = c.qshim_now_ns();
    const t2 = c.qshim_now_ns();
    try std.testing.expect(t2 >= t1);
}

test "QuicClient init and clean deinit without connecting" {
    const client = try QuicClient.init(std.testing.allocator, std.testing.io, .{
        .server_host = "127.0.0.1",
        .server_port = 4433,
        .alpn = "brook-quic",
        .insecure = true,
    });
    defer client.deinit();
    try std.testing.expectEqualStrings("127.0.0.1", client.config.server_host);
    try std.testing.expectEqual(@as(u16, 4433), client.config.server_port);
    try std.testing.expectEqualStrings("brook-quic", client.config.alpn);
}
