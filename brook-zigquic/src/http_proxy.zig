const std = @import("std");
const brook_crypto = @import("brook_crypto.zig");

pub const MAX_HEADER_BYTES: usize = 65536;

pub const Protocol = enum {
    socks5,
    http,
    unknown,
};

pub const Error = error{
    HeaderTooLarge,
    MalformedRequestLine,
    MissingHostHeader,
    InvalidHostPort,
    InvalidPort,
    UnexpectedEof,
    ReadFailed,
    WriteFailed,
    OutOfMemory,
};

pub const HandshakeResult = struct {
    dst_buf: [brook_crypto.MAX_DST_LEN]u8 = undefined,
    dst_len: usize = 0,
    target_buf: [300]u8 = undefined,
    target_len: usize = 0,
    /// For CONNECT: any bytes already read after `\r\n\r\n`.
    /// For plain HTTP: rewritten HTTP request (origin-form path, Proxy-* headers stripped) + any body bytes already read.
    leftover: []u8 = &.{},
    is_connect: bool = false,
    allocator: std.mem.Allocator,

    pub fn dstBytes(self: *const HandshakeResult) []const u8 {
        return self.dst_buf[0..self.dst_len];
    }

    pub fn targetStr(self: *const HandshakeResult) []const u8 {
        return self.target_buf[0..self.target_len];
    }

    pub fn deinit(self: *HandshakeResult) void {
        if (self.leftover.len > 0) {
            self.allocator.free(self.leftover);
            self.leftover = &.{};
        }
    }
};

/// Detect whether the initial bytes from a client connection are SOCKS5 or HTTP proxy traffic.
pub fn detectProtocol(initial_bytes: []const u8) Protocol {
    if (initial_bytes.len == 0) return .unknown;
    return switch (initial_bytes[0]) {
        0x05 => .socks5,
        'C', 'G', 'P', 'H', 'D', 'O', 'T' => .http,
        else => .unknown,
    };
}

pub const DetectStreamResult = struct {
    protocol: Protocol,
    initial_len: usize,
};

/// Read the initial chunk from `stream` into `peek_buf` and classify the client protocol.
pub fn detectFromStream(io: std.Io, stream: std.Io.net.Stream, peek_buf: []u8) !DetectStreamResult {
    var iov = [1][]u8{peek_buf};
    const n = try stream.read(io, &iov);
    if (n == 0) return error.UnexpectedEof;
    return .{
        .protocol = detectProtocol(peek_buf[0..n]),
        .initial_len = n,
    };
}

/// Write HTTP proxy success reply.
/// For `CONNECT`: sends `HTTP/1.1 200 Connection Established`.
/// For plain HTTP: no-op (origin server response flows directly).
pub fn writeSuccess(writer: *std.Io.Writer, is_connect: bool) !void {
    if (!is_connect) return;
    try writer.writeAll("HTTP/1.1 200 Connection Established\r\nProxy-Agent: Brook-ZigQUIC\r\n\r\n");
    try writer.flush();
}

/// Best-effort write HTTP error reply (e.g. 502 Bad Gateway, 504 Gateway Timeout, 400 Bad Request, 431).
pub fn writeFailure(writer: *std.Io.Writer, status_code: u16) void {
    const reason: []const u8 = switch (status_code) {
        400 => "Bad Request",
        431 => "Request Header Fields Too Large",
        504 => "Gateway Timeout",
        else => "Bad Gateway",
    };
    var buf: [256]u8 = undefined;
    const resp = std.fmt.bufPrint(
        &buf,
        "HTTP/1.1 {d} {s}\r\nProxy-Agent: Brook-ZigQUIC\r\nConnection: close\r\n\r\n",
        .{ status_code, reason },
    ) catch return;
    writer.writeAll(resp) catch return;
    writer.flush() catch {};
}

/// Send HTTP proxy success reply directly to `std.Io.net.Stream`.
pub fn sendSuccess(io: std.Io, stream: std.Io.net.Stream, is_connect: bool) !void {
    if (!is_connect) return;
    var wbuf: [128]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try writeSuccess(&w.interface, is_connect);
}

/// Best-effort send HTTP error reply directly to `std.Io.net.Stream`.
pub fn sendFailure(io: std.Io, stream: std.Io.net.Stream, status_code: u16) void {
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    writeFailure(&w.interface, status_code);
}

/// Perform HTTP/HTTPS proxy handshake on a `std.Io.net.Stream`.
pub fn handshake(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    initial_bytes: []const u8,
) !HandshakeResult {
    var rbuf: [4096]u8 = undefined;
    var wbuf: [256]u8 = undefined;
    var net_reader = stream.reader(io, &rbuf);
    var net_writer = stream.writer(io, &wbuf);
    return handshakeIo(allocator, &net_reader.interface, &net_writer.interface, initial_bytes);
}

/// Stream-agnostic HTTP/HTTPS proxy parser supporting both `CONNECT` and plain HTTP forward proxy.
pub fn handshakeIo(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    initial_bytes: []const u8,
) !HandshakeResult {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);

    if (initial_bytes.len > 0) {
        if (initial_bytes.len > MAX_HEADER_BYTES) {
            writeFailure(writer, 431);
            return error.HeaderTooLarge;
        }
        try raw.appendSlice(allocator, initial_bytes);
    }

    var header_end = findHeaderEnd(raw.items);
    while (header_end == null) {
        if (raw.items.len >= MAX_HEADER_BYTES) {
            writeFailure(writer, 431);
            return error.HeaderTooLarge;
        }
        const max_read = MAX_HEADER_BYTES - raw.items.len;
        if (reader.buffer.len > 0) {
            const chunk = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return error.UnexpectedEof,
                error.ReadFailed => return error.ReadFailed,
            };
            const take = @min(chunk.len, max_read);
            try raw.appendSlice(allocator, chunk[0..take]);
            reader.toss(take);
        } else {
            var tmp: [2048]u8 = undefined;
            var iov = [1][]u8{tmp[0..@min(tmp.len, max_read)]};
            const n = reader.readVec(&iov) catch |err| switch (err) {
                error.EndOfStream => return error.UnexpectedEof,
                error.ReadFailed => return error.ReadFailed,
            };
            if (n == 0) return error.UnexpectedEof;
            try raw.appendSlice(allocator, tmp[0..n]);
        }
        header_end = findHeaderEnd(raw.items);
    }

    const hdr_len = header_end.?;
    const header_bytes = raw.items[0..hdr_len];

    // Also grab any extra bytes buffered inside `reader` so nothing is lost
    const reader_buffered = reader.buffered();
    const raw_body = raw.items[hdr_len..];

    // Split first line
    const first_line_end = std.mem.indexOf(u8, header_bytes, "\r\n") orelse
        std.mem.indexOfScalar(u8, header_bytes, '\n') orelse {
        writeFailure(writer, 400);
        return error.MalformedRequestLine;
    };
    const request_line = std.mem.trim(u8, header_bytes[0..first_line_end], " \t\r\n");

    var tok_it = std.mem.tokenizeAny(u8, request_line, " \t");
    const method = tok_it.next() orelse {
        writeFailure(writer, 400);
        return error.MalformedRequestLine;
    };
    const uri = tok_it.next() orelse {
        writeFailure(writer, 400);
        return error.MalformedRequestLine;
    };
    const version = tok_it.next() orelse "HTTP/1.1";

    var res = HandshakeResult{ .allocator = allocator };
    errdefer res.deinit();

    var host: []const u8 = "";
    var port: u16 = 80;

    if (std.ascii.eqlIgnoreCase(method, "CONNECT")) {
        res.is_connect = true;
        const hp = parseHostPort(uri, 443) catch {
            writeFailure(writer, 400);
            return error.InvalidHostPort;
        };
        host = hp.host;
        port = hp.port;

        const leftover_len = raw_body.len + reader_buffered.len;
        if (leftover_len > 0) {
            const out = try allocator.alloc(u8, leftover_len);
            @memcpy(out[0..raw_body.len], raw_body);
            @memcpy(out[raw_body.len..], reader_buffered);
            reader.toss(reader_buffered.len);
            res.leftover = out;
        }
    } else {
        res.is_connect = false;
        var origin_path: []const u8 = uri;

        if (startsWithIgnoreCase(uri, "http://") or startsWithIgnoreCase(uri, "https://")) {
            const is_https = startsWithIgnoreCase(uri, "https://");
            const scheme_len: usize = if (is_https) 8 else 7;
            const after_scheme = uri[scheme_len..];
            const slash_or_q = std.mem.indexOfAny(u8, after_scheme, "/?");
            const authority = if (slash_or_q) |idx| after_scheme[0..idx] else after_scheme;
            origin_path = if (slash_or_q) |idx| blk: {
                if (after_scheme[idx] == '?') break :blk "/"; // rare `http://host?q=1`, handled below
                break :blk after_scheme[idx..];
            } else "/";

            // Strip optional userinfo (`user:pass@host:port`)
            const hostport_part = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at|
                authority[at + 1 ..]
            else
                authority;

            const hp = parseHostPort(hostport_part, if (is_https) 443 else 80) catch {
                writeFailure(writer, 400);
                return error.InvalidHostPort;
            };
            host = hp.host;
            port = hp.port;
        } else {
            const host_hdr = findHeaderValue(header_bytes[first_line_end..], "host") orelse {
                writeFailure(writer, 400);
                return error.MissingHostHeader;
            };
            const hp = parseHostPort(host_hdr, 80) catch {
                writeFailure(writer, 400);
                return error.InvalidHostPort;
            };
            host = hp.host;
            port = hp.port;
        }

        // Rewrite HTTP request: origin-form request line + filtered headers (strip Proxy-*) + body leftover
        var rewritten: std.ArrayList(u8) = .empty;
        errdefer rewritten.deinit(allocator);

        // If uri was `http://host?query`, preserve `/?query`
        try rewritten.appendSlice(allocator, method);
        try rewritten.append(allocator, ' ');
        if (startsWithIgnoreCase(uri, "http://") or startsWithIgnoreCase(uri, "https://")) {
            const scheme_len: usize = if (startsWithIgnoreCase(uri, "https://")) 8 else 7;
            const after_scheme = uri[scheme_len..];
            if (std.mem.indexOfAny(u8, after_scheme, "/?")) |idx| {
                if (after_scheme[idx] == '?') {
                    try rewritten.append(allocator, '/');
                    try rewritten.appendSlice(allocator, after_scheme[idx..]);
                } else {
                    try rewritten.appendSlice(allocator, after_scheme[idx..]);
                }
            } else {
                try rewritten.append(allocator, '/');
            }
        } else {
            try rewritten.appendSlice(allocator, origin_path);
        }
        try rewritten.append(allocator, ' ');
        try rewritten.appendSlice(allocator, version);
        try rewritten.appendSlice(allocator, "\r\n");

        var has_host_header = false;
        const rest_headers = header_bytes[first_line_end..];
        var lines = std.mem.splitScalar(u8, rest_headers, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            if (startsWithIgnoreCase(line, "proxy-")) continue;
            if (startsWithIgnoreCase(line, "host:")) {
                has_host_header = true;
            }
            try rewritten.appendSlice(allocator, line);
            try rewritten.appendSlice(allocator, "\r\n");
        }

        if (!has_host_header) {
            try rewritten.appendSlice(allocator, "Host: ");
            const is_ipv6 = std.mem.indexOfScalar(u8, host, ':') != null;
            if (is_ipv6) try rewritten.append(allocator, '[');
            try rewritten.appendSlice(allocator, host);
            if (is_ipv6) try rewritten.append(allocator, ']');
            if (port != 80) {
                var pbuf: [16]u8 = undefined;
                const ps = std.fmt.bufPrint(&pbuf, ":{d}", .{port}) catch unreachable;
                try rewritten.appendSlice(allocator, ps);
            }
            try rewritten.appendSlice(allocator, "\r\n");
        }

        try rewritten.appendSlice(allocator, "\r\n");
        if (raw_body.len > 0) try rewritten.appendSlice(allocator, raw_body);
        if (reader_buffered.len > 0) {
            try rewritten.appendSlice(allocator, reader_buffered);
            reader.toss(reader_buffered.len);
        }

        res.leftover = try rewritten.toOwnedSlice(allocator);
    }

    const encoded_dst = brook_crypto.encodeDestination(host, port, &res.dst_buf) catch {
        writeFailure(writer, 400);
        return error.InvalidHostPort;
    };
    res.dst_len = encoded_dst.len;

    const target = brook_crypto.formatDestination(encoded_dst, &res.target_buf) catch {
        return error.InvalidHostPort;
    };
    res.target_len = target.len;

    return res;
}

pub const HostPort = struct {
    host: []const u8,
    port: u16,
};

/// Parse `host:port`, `[ipv6]:port`, `[ipv6]`, or `host` (applying `default_port` when omitted).
pub fn parseHostPort(input: []const u8, default_port: u16) !HostPort {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidHostPort;

    if (trimmed[0] == '[') {
        const close = std.mem.indexOfScalar(u8, trimmed, ']') orelse return error.InvalidHostPort;
        const host = trimmed[1..close];
        if (host.len == 0) return error.InvalidHostPort;
        const rest = trimmed[close + 1 ..];
        if (rest.len == 0) {
            if (default_port == 0) return error.InvalidPort;
            return .{ .host = host, .port = default_port };
        }
        if (rest[0] != ':') return error.InvalidHostPort;
        const port = std.fmt.parseInt(u16, rest[1..], 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
        return .{ .host = host, .port = port };
    }

    // If multiple colons without brackets, treat as bare IPv6 literal with default_port
    const first_colon = std.mem.indexOfScalar(u8, trimmed, ':');
    const last_colon = std.mem.lastIndexOfScalar(u8, trimmed, ':');
    if (first_colon != null and first_colon.? != last_colon.?) {
        if (default_port == 0) return error.InvalidPort;
        return .{ .host = trimmed, .port = default_port };
    }

    if (last_colon) |colon| {
        const host = trimmed[0..colon];
        if (host.len == 0) return error.InvalidHostPort;
        const port = std.fmt.parseInt(u16, trimmed[colon + 1 ..], 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
        return .{ .host = host, .port = port };
    }

    if (default_port == 0) return error.InvalidPort;
    return .{ .host = trimmed, .port = default_port };
}

fn findHeaderEnd(buf: []const u8) ?usize {
    if (buf.len < 2) return null;
    var i: usize = 0;
    while (i + 1 < buf.len) : (i += 1) {
        if (buf[i] == '\n' and buf[i + 1] == '\n') return i + 2;
        if (i + 3 < buf.len and buf[i] == '\r' and buf[i + 1] == '\n' and buf[i + 2] == '\r' and buf[i + 3] == '\n') {
            return i + 4;
        }
    }
    return null;
}

fn findHeaderValue(headers: []const u8, name_lower: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, headers, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, name_lower)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "detectProtocol distinguishes SOCKS5, HTTP methods, and unknown" {
    try std.testing.expectEqual(Protocol.socks5, detectProtocol(&.{ 0x05, 0x01, 0x00 }));
    try std.testing.expectEqual(Protocol.http, detectProtocol("CONNECT example.com:443 HTTP/1.1\r\n"));
    try std.testing.expectEqual(Protocol.http, detectProtocol("GET http://example.com/ HTTP/1.1\r\n"));
    try std.testing.expectEqual(Protocol.http, detectProtocol("POST http://example.com/api HTTP/1.1\r\n"));
    try std.testing.expectEqual(Protocol.unknown, detectProtocol(&.{}));
    try std.testing.expectEqual(Protocol.unknown, detectProtocol(&.{ 0x04, 0x01 }));
}

test "HTTP CONNECT handshake with pipelined TLS ClientHello bytes" {
    const req = "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\nProxy-Connection: keep-alive\r\n\r\n\x16\x03\x01hello";
    var r = std.Io.Reader.fixed(req);
    var out_buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);

    var res = try handshakeIo(std.testing.allocator, &r, &w, &.{});
    defer res.deinit();

    try std.testing.expect(res.is_connect);
    try std.testing.expectEqualStrings("example.com:443", res.targetStr());
    try std.testing.expectEqual(@as(u8, brook_crypto.ATYP_DOMAIN), res.dstBytes()[0]);
    try std.testing.expectEqualStrings("\x16\x03\x01hello", res.leftover);

    try writeSuccess(&w, res.is_connect);
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "HTTP/1.1 200 Connection Established\r\n"));
}

test "Plain HTTP forward proxy rewrites absolute URI, strips Proxy-* headers, preserves body" {
    const initial = "POST http://127.0.0.1:8080/submit?a=1 HTTP/1.1\r\n";
    const rest =
        "Host: 127.0.0.1:8080\r\n" ++
        "Proxy-Connection: keep-alive\r\n" ++
        "Proxy-Authorization: Basic dGVzdA==\r\n" ++
        "Content-Length: 5\r\n" ++
        "\r\n" ++
        "hello";
    var r = std.Io.Reader.fixed(rest);
    var out_buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);

    var res = try handshakeIo(std.testing.allocator, &r, &w, initial);
    defer res.deinit();

    try std.testing.expect(!res.is_connect);
    try std.testing.expectEqualStrings("127.0.0.1:8080", res.targetStr());
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 127, 0, 0, 1, 0x1f, 0x90 }, res.dstBytes());

    const expected_leftover =
        "POST /submit?a=1 HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:8080\r\n" ++
        "Content-Length: 5\r\n" ++
        "\r\n" ++
        "hello";
    try std.testing.expectEqualStrings(expected_leftover, res.leftover);

    // writeSuccess is a no-op for plain HTTP
    try writeSuccess(&w, res.is_connect);
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);
}

test "Plain HTTP with IPv6 literal and Host header fallback" {
    const req = "GET /status HTTP/1.1\r\nHost: [::1]:9000\r\n\r\n";
    var r = std.Io.Reader.fixed(req);
    var out_buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);

    var res = try handshakeIo(std.testing.allocator, &r, &w, &.{});
    defer res.deinit();

    try std.testing.expect(!res.is_connect);
    try std.testing.expectEqual(@as(u8, brook_crypto.ATYP_IPV6), res.dstBytes()[0]);
    try std.testing.expectEqualStrings("[0:0:0:0:0:0:0:1]:9000", res.targetStr());
    try std.testing.expectEqualStrings("GET /status HTTP/1.1\r\nHost: [::1]:9000\r\n\r\n", res.leftover);
}

test "HTTP CONNECT over live TCP socket returns immediately without waiting for EOF" {
    const io = std.testing.io;
    const bind_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try bind_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    const ClientCtx = struct {
        io: std.Io,
        addr: std.Io.net.IpAddress,
        got_200: bool = false,
        err: ?anyerror = null,
    };
    var cctx = ClientCtx{
        .io = io,
        .addr = server.socket.address,
    };

    const client_thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: *ClientCtx) void {
            runImpl(ctx) catch |e| {
                ctx.err = e;
            };
        }
        fn runImpl(ctx: *ClientCtx) !void {
            const stream = try ctx.addr.connect(ctx.io, .{ .mode = .stream });
            defer stream.close(ctx.io);

            // Send short CONNECT request and keep write side OPEN waiting for 200 response
            var wbuf: [128]u8 = undefined;
            var w = stream.writer(ctx.io, &wbuf);
            try w.interface.writeAll("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n");
            try w.interface.flush();

            var resp_buf: [256]u8 = undefined;
            var iov = [1][]u8{&resp_buf};
            const n = try stream.read(ctx.io, &iov);
            if (n > 0 and std.mem.startsWith(u8, resp_buf[0..n], "HTTP/1.1 200 Connection Established")) {
                ctx.got_200 = true;
            }
        }
    }.run, .{&cctx});

    const accepted = try server.accept(io);
    defer accepted.close(io);

    var res = try handshake(std.testing.allocator, io, accepted, &.{});
    defer res.deinit();

    try std.testing.expect(res.is_connect);
    try std.testing.expectEqualStrings("example.com:443", res.targetStr());
    try sendSuccess(io, accepted, res.is_connect);

    client_thread.join();
    try std.testing.expect(cctx.err == null);
    try std.testing.expect(cctx.got_200);
}
