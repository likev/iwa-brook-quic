const std = @import("std");
const brook_crypto = @import("brook_crypto.zig");

pub const VERSION: u8 = 0x05;
pub const AUTH_NO_AUTH: u8 = 0x00;
pub const AUTH_NO_ACCEPTABLE: u8 = 0xFF;

pub const CMD_CONNECT: u8 = 0x01;

pub const REP_SUCCEEDED: u8 = 0x00;
pub const REP_GENERAL_FAILURE: u8 = 0x01;
pub const REP_CONNECTION_REFUSED: u8 = 0x05;
pub const REP_COMMAND_NOT_SUPPORTED: u8 = 0x07;
pub const REP_ADDRESS_TYPE_NOT_SUPPORTED: u8 = 0x08;

const MAX_HANDSHAKE_BUF: usize = 1024;

pub const Error = error{
    InvalidSocksVersion,
    NoAcceptableAuthMethod,
    UnsupportedCommand,
    UnsupportedAddressType,
    InvalidDomainLength,
    InvalidPort,
    HandshakeTooLarge,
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
    leftover: []u8 = &.{},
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

/// Send RFC 1928 SOCKS5 success reply (`0x05 0x00 0x00 0x01 0.0.0.0:0`).
pub fn writeSuccess(writer: *std.Io.Writer) !void {
    const reply = [10]u8{ VERSION, REP_SUCCEEDED, 0x00, brook_crypto.ATYP_IPV4, 0, 0, 0, 0, 0, 0 };
    try writer.writeAll(&reply);
    try writer.flush();
}

/// Best-effort send RFC 1928 SOCKS5 failure reply with `reply_code` (default e.g. `REP_CONNECTION_REFUSED`).
pub fn writeFailure(writer: *std.Io.Writer, reply_code: u8) void {
    const reply = [10]u8{ VERSION, reply_code, 0x00, brook_crypto.ATYP_IPV4, 0, 0, 0, 0, 0, 0 };
    writer.writeAll(&reply) catch return;
    writer.flush() catch {};
}

/// Send SOCKS5 success reply directly to a `std.Io.net.Stream`.
pub fn sendSuccess(io: std.Io, stream: std.Io.net.Stream) !void {
    var wbuf: [32]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try writeSuccess(&w.interface);
}

/// Best-effort send SOCKS5 failure reply directly to a `std.Io.net.Stream`.
pub fn sendFailure(io: std.Io, stream: std.Io.net.Stream, reply_code: u8) void {
    var wbuf: [32]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    writeFailure(&w.interface, reply_code);
}

/// Perform RFC 1928 SOCKS5 TCP CONNECT handshake on a `std.Io.net.Stream`.
/// `initial_bytes` may contain bytes already read from the stream (e.g. during protocol auto-detection).
pub fn handshake(
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    initial_bytes: []const u8,
) !HandshakeResult {
    var rbuf: [1024]u8 = undefined;
    var wbuf: [64]u8 = undefined;
    var net_reader = stream.reader(io, &rbuf);
    var net_writer = stream.writer(io, &wbuf);
    return handshakeIo(allocator, &net_reader.interface, &net_writer.interface, initial_bytes);
}

/// Stream-agnostic RFC 1928 SOCKS5 TCP CONNECT handshake over `std.Io.Reader` and `std.Io.Writer`.
/// Preserves any pipelined client bytes (including bytes buffered inside `reader`) in `result.leftover`.
pub fn handshakeIo(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    initial_bytes: []const u8,
) !HandshakeResult {
    var buf: [MAX_HANDSHAKE_BUF]u8 = undefined;
    var buf_len: usize = 0;

    if (initial_bytes.len > 0) {
        if (initial_bytes.len > buf.len) return error.HandshakeTooLarge;
        @memcpy(buf[0..initial_bytes.len], initial_bytes);
        buf_len = initial_bytes.len;
    }

    // Ensure `buf[0..buf_len]` contains at least `min_len` bytes by reading from `reader`.
    const ensure = struct {
        fn call(r: *std.Io.Reader, b: *[MAX_HANDSHAKE_BUF]u8, len: *usize, min_len: usize) !void {
            if (min_len > MAX_HANDSHAKE_BUF) return error.HandshakeTooLarge;
            while (len.* < min_len) {
                const n = r.readSliceShort(b[len.*..min_len]) catch return error.ReadFailed;
                if (n == 0) return error.UnexpectedEof;
                len.* += n;
            }
        }
    }.call;

    // 1. Method Selection: [VER, NMETHODS, METHODS...]
    try ensure(reader, &buf, &buf_len, 2);
    if (buf[0] != VERSION) return error.InvalidSocksVersion;

    const nmethods: usize = buf[1];
    try ensure(reader, &buf, &buf_len, 2 + nmethods);

    var has_no_auth = false;
    for (buf[2 .. 2 + nmethods]) |m| {
        if (m == AUTH_NO_AUTH) {
            has_no_auth = true;
            break;
        }
    }
    if (!has_no_auth) {
        const reject_reply = [2]u8{ VERSION, AUTH_NO_ACCEPTABLE };
        writer.writeAll(&reject_reply) catch {};
        writer.flush() catch {};
        return error.NoAcceptableAuthMethod;
    }

    // Reply NO AUTH (0x05 0x00)
    const accept_reply = [2]u8{ VERSION, AUTH_NO_AUTH };
    writer.writeAll(&accept_reply) catch return error.WriteFailed;
    writer.flush() catch return error.WriteFailed;

    // Shift out consumed method selection bytes
    const consumed_auth = 2 + nmethods;
    const rem_after_auth = buf_len - consumed_auth;
    if (rem_after_auth > 0) {
        std.mem.copyForwards(u8, buf[0..rem_after_auth], buf[consumed_auth..buf_len]);
    }
    buf_len = rem_after_auth;

    // 2. CONNECT Request: [VER, CMD, RSV, ATYP, DST.ADDR..., DST.PORT(2)]
    try ensure(reader, &buf, &buf_len, 4);
    if (buf[0] != VERSION) return error.InvalidSocksVersion;
    if (buf[1] != CMD_CONNECT) {
        writeFailure(writer, REP_COMMAND_NOT_SUPPORTED);
        return error.UnsupportedCommand;
    }

    const atyp = buf[3];
    const dst_addr_len: usize = switch (atyp) {
        brook_crypto.ATYP_IPV4 => 4,
        brook_crypto.ATYP_DOMAIN => blk: {
            try ensure(reader, &buf, &buf_len, 5);
            const domain_len: usize = buf[4];
            if (domain_len == 0) {
                writeFailure(writer, REP_GENERAL_FAILURE);
                return error.InvalidDomainLength;
            }
            break :blk 1 + domain_len;
        },
        brook_crypto.ATYP_IPV6 => 16,
        else => {
            writeFailure(writer, REP_ADDRESS_TYPE_NOT_SUPPORTED);
            return error.UnsupportedAddressType;
        },
    };

    const total_req_len = 4 + dst_addr_len + 2;
    try ensure(reader, &buf, &buf_len, total_req_len);

    const port = std.mem.readInt(u16, buf[total_req_len - 2 ..][0..2], .big);
    if (port == 0) {
        writeFailure(writer, REP_GENERAL_FAILURE);
        return error.InvalidPort;
    }

    var res = HandshakeResult{ .allocator = allocator };
    const dst_slice = buf[3..total_req_len];
    @memcpy(res.dst_buf[0..dst_slice.len], dst_slice);
    res.dst_len = dst_slice.len;

    const target = brook_crypto.formatDestination(dst_slice, &res.target_buf) catch {
        return error.UnsupportedAddressType;
    };
    res.target_len = target.len;

    // Preserve any leftover bytes from both `buf` and `reader`'s internal buffer
    const buf_leftover = buf[total_req_len..buf_len];
    const reader_buffered = reader.buffered();
    const total_leftover = buf_leftover.len + reader_buffered.len;
    if (total_leftover > 0) {
        const out = try allocator.alloc(u8, total_leftover);
        @memcpy(out[0..buf_leftover.len], buf_leftover);
        @memcpy(out[buf_leftover.len..], reader_buffered);
        reader.toss(reader_buffered.len);
        res.leftover = out;
    }

    return res;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "SOCKS5 handshake IPv4 with pipelined leftover bytes" {
    const input = [_]u8{
        0x05, 0x02, 0x02, 0x00, // greeting: 2 methods (user/pass, no-auth)
        0x05, 0x01, 0x00, 0x01, // CONNECT IPv4
        93, 184, 216, 34, // 93.184.216.34
        0x01, 0xbb, // port 443
        'H', 'i', '!', // pipelined leftover payload
    };
    var r = std.Io.Reader.fixed(&input);
    var out_buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);

    var res = try handshakeIo(std.testing.allocator, &r, &w, &.{});
    defer res.deinit();

    try std.testing.expectEqualSlices(u8, &.{ 0x05, 0x00 }, w.buffered());
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 93, 184, 216, 34, 0x01, 0xbb }, res.dstBytes());
    try std.testing.expectEqualStrings("93.184.216.34:443", res.targetStr());
    try std.testing.expectEqualStrings("Hi!", res.leftover);

    // Test reply helpers
    try writeSuccess(&w);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x05, 0x00, 0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0 },
        w.buffered(),
    );
}

test "SOCKS5 handshake Domain (ATYP 0x03) with initial_bytes from auto-detect" {
    const initial = [_]u8{ 0x05, 0x01, 0x00 };
    const rest = [_]u8{
        0x05, 0x01, 0x00, 0x03, // CONNECT Domain
        11, 'e', 'x', 'a', 'm', 'p', 'l', 'e', '.', 'c', 'o', 'm',
        0x00, 0x50, // port 80
    };
    var r = std.Io.Reader.fixed(&rest);
    var out_buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);

    var res = try handshakeIo(std.testing.allocator, &r, &w, &initial);
    defer res.deinit();

    try std.testing.expectEqualStrings("example.com:80", res.targetStr());
    try std.testing.expectEqual(@as(u8, 0x03), res.dstBytes()[0]);
    try std.testing.expectEqual(@as(u8, 11), res.dstBytes()[1]);
    try std.testing.expectEqual(@as(usize, 0), res.leftover.len);
}

test "SOCKS5 handshake IPv6 (ATYP 0x04)" {
    const input = [_]u8{
        0x05, 0x01, 0x00,
        0x05, 0x01, 0x00, 0x04,
        0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1,
        0x1f, 0x90, // port 8080
    };
    var r = std.Io.Reader.fixed(&input);
    var out_buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);

    var res = try handshakeIo(std.testing.allocator, &r, &w, &.{});
    defer res.deinit();

    try std.testing.expectEqual(@as(usize, 19), res.dstBytes().len);
    try std.testing.expectEqual(@as(u8, 0x04), res.dstBytes()[0]);
    try std.testing.expectEqualStrings("[2001:db8:0:0:0:0:0:1]:8080", res.targetStr());
}

test "SOCKS5 rejects unsupported command and missing NO_AUTH" {
    // Missing NO_AUTH
    {
        const input = [_]u8{ 0x05, 0x01, 0x02 };
        var r = std.Io.Reader.fixed(&input);
        var out_buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&out_buf);
        try std.testing.expectError(error.NoAcceptableAuthMethod, handshakeIo(std.testing.allocator, &r, &w, &.{}));
        try std.testing.expectEqualSlices(u8, &.{ 0x05, 0xFF }, w.buffered());
    }

    // Unsupported UDP ASSOCIATE (0x03)
    {
        const input = [_]u8{
            0x05, 0x01, 0x00,
            0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0,
        };
        var r = std.Io.Reader.fixed(&input);
        var out_buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&out_buf);
        try std.testing.expectError(error.UnsupportedCommand, handshakeIo(std.testing.allocator, &r, &w, &.{}));
        try std.testing.expectEqualSlices(
            u8,
            &.{ 0x05, 0x00, 0x05, REP_COMMAND_NOT_SUPPORTED, 0x00, 0x01, 0, 0, 0, 0, 0, 0 },
            w.buffered(),
        );
    }
}
