const std = @import("std");
const crypto = std.crypto;

pub const NONCE_LEN: usize = 12;
pub const KEY_LEN: usize = 32;
pub const TAG_LEN: usize = 16;
pub const LEN_FRAME_SIZE: usize = 2 + TAG_LEN; // 18 bytes
pub const FRAME_OVERHEAD: usize = LEN_FRAME_SIZE + TAG_LEN; // 34 bytes
pub const MAX_TCP_CHUNK: usize = 2014; // 2014 + 34 = 2048 bytes on wire (matches brook-quicserver.go)
pub const MAX_UDP_CHUNK: usize = 65473;
pub const MAX_FRAME_PAYLOAD: usize = 65520; // 65536 - 16 (matches brook-quicserver.go payloadChunk cap)
pub const MAX_HEADER_LEN: usize = 2048;
pub const MAX_DST_LEN: usize = 1 + 1 + 255 + 2; // 259 bytes (max domain address)
pub const BROOK_INFO: []const u8 = "brook";

pub const ATYP_IPV4: u8 = 0x01;
pub const ATYP_DOMAIN: u8 = 0x03;
pub const ATYP_IPV6: u8 = 0x04;

pub const Aes256Gcm = crypto.aead.aes_gcm.Aes256Gcm;
pub const HkdfSha256 = crypto.kdf.hkdf.HkdfSha256;
pub const Sha256 = crypto.hash.sha2.Sha256;

pub const Error = error{
    BufferTooSmall,
    PayloadTooLarge,
    InvalidFrameLength,
    InvalidHeader,
    InvalidDestination,
    InvalidPort,
    InvalidDomainLength,
    AuthenticationFailed,
};

/// Compute the 32-byte SHA-256 digest of `data`.
pub fn sha256(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(data, &out, .{});
    return out;
}

/// Generate a cryptographically random 12-byte nonce.
pub fn generateNonce(io: std.Io) [NONCE_LEN]u8 {
    var nonce: [NONCE_LEN]u8 = undefined;
    io.randomSecure(&nonce) catch {
        io.random(&nonce);
    };
    return nonce;
}

/// Increment the first 8 bytes of a 12-byte Brook nonce as a little-endian uint64 (wrapping mod 2^64).
/// Bytes 8..12 are left untouched. Matches `NextNonce` in brook-quicserver.go/crypto.go byte-for-byte.
pub fn nextNonce(nonce: *[NONCE_LEN]u8) void {
    const v = std.mem.readInt(u64, nonce[0..8], .little);
    std.mem.writeInt(u64, nonce[0..8], v +% 1, .little);
}

/// Derive a 32-byte AES-256-GCM key using HKDF-SHA256(ikm, salt=nonce, info=info).
/// When `without_brook` is true, `ikm = SHA256(password)` (unless password is already a 32-byte raw hash?
/// No — matches JS client & standard Brook: always hashes the password string with SHA-256).
/// When `without_brook` is false, `ikm = password`.
pub fn deriveKey(
    password: []const u8,
    nonce: [NONCE_LEN]u8,
    info: []const u8,
    without_brook: bool,
) [KEY_LEN]u8 {
    var pass_hash: [32]u8 = undefined;
    const ikm: []const u8 = if (without_brook) blk: {
        pass_hash = sha256(password);
        break :blk pass_hash[0..];
    } else password;

    const prk = HkdfSha256.extract(&nonce, ikm);
    var key: [KEY_LEN]u8 = undefined;
    HkdfSha256.expand(&key, info, prk);
    return key;
}

/// Convenience wrapper for Brook's standard HKDF info string `"brook"`.
pub fn deriveBrookKey(
    password: []const u8,
    nonce: [NONCE_LEN]u8,
    without_brook: bool,
) [KEY_LEN]u8 {
    return deriveKey(password, nonce, BROOK_INFO, without_brook);
}

/// Stateful AES-256-GCM Brook frame cipher tracking the evolving 12-byte nonce.
pub const FrameCipher = struct {
    key: [KEY_LEN]u8,
    nonce: [NONCE_LEN]u8,

    pub fn init(password: []const u8, nonce: [NONCE_LEN]u8, without_brook: bool) FrameCipher {
        return .{
            .key = deriveBrookKey(password, nonce, without_brook),
            .nonce = nonce,
        };
    }

    pub fn initWithKey(key: [KEY_LEN]u8, nonce: [NONCE_LEN]u8) FrameCipher {
        return .{
            .key = key,
            .nonce = nonce,
        };
    }

    /// Seal a single Brook frame into `out_buf`:
    /// - For `payload.len > 0`: `[2B enc len + 16B tag][enc payload + 16B tag]` (total `payload.len + 34` bytes),
    ///   advancing `self.nonce` twice.
    /// - For `payload.len == 0` (keepalive): `[2B enc 0 + 16B tag]` (18 bytes), advancing `self.nonce` once
    ///   (matching brook-quicserver.go `if l == 0 { continue }`).
    pub fn sealFrame(self: *FrameCipher, payload: []const u8, out_buf: []u8) Error![]u8 {
        if (payload.len > MAX_FRAME_PAYLOAD) return error.PayloadTooLarge;

        if (payload.len == 0) {
            if (out_buf.len < LEN_FRAME_SIZE) return error.BufferTooSmall;
            const len_plain = [2]u8{ 0, 0 };
            Aes256Gcm.encrypt(
                out_buf[0..2],
                out_buf[2..LEN_FRAME_SIZE],
                &len_plain,
                &.{},
                self.nonce,
                self.key,
            );
            nextNonce(&self.nonce);
            return out_buf[0..LEN_FRAME_SIZE];
        }

        const total_len = payload.len + FRAME_OVERHEAD;
        if (out_buf.len < total_len) return error.BufferTooSmall;

        var len_plain: [2]u8 = undefined;
        std.mem.writeInt(u16, &len_plain, @intCast(payload.len), .big);

        // 1. Seal 2-byte length -> 18 bytes
        Aes256Gcm.encrypt(
            out_buf[0..2],
            out_buf[2..LEN_FRAME_SIZE],
            &len_plain,
            &.{},
            self.nonce,
            self.key,
        );
        nextNonce(&self.nonce);

        // 2. Seal payload -> payload.len + 16 bytes
        const payload_ct = out_buf[LEN_FRAME_SIZE .. LEN_FRAME_SIZE + payload.len];
        const payload_tag = out_buf[LEN_FRAME_SIZE + payload.len ..][0..TAG_LEN];
        Aes256Gcm.encrypt(
            payload_ct,
            payload_tag,
            payload,
            &.{},
            self.nonce,
            self.key,
        );
        nextNonce(&self.nonce);

        return out_buf[0..total_len];
    }

    /// Decrypt and authenticate an 18-byte Brook length frame, advancing `self.nonce` once.
    pub fn openLength(self: *FrameCipher, len_frame: *const [LEN_FRAME_SIZE]u8) Error!u16 {
        var plain_len: [2]u8 = undefined;
        const tag: [TAG_LEN]u8 = len_frame[2..LEN_FRAME_SIZE].*;
        Aes256Gcm.decrypt(
            &plain_len,
            len_frame[0..2],
            tag,
            &.{},
            self.nonce,
            self.key,
        ) catch return error.AuthenticationFailed;
        nextNonce(&self.nonce);

        const payload_len = std.mem.readInt(u16, &plain_len, .big);
        if (payload_len > MAX_FRAME_PAYLOAD) return error.InvalidFrameLength;
        return payload_len;
    }

    /// Decrypt and authenticate a Brook payload frame (`L + 16` bytes), advancing `self.nonce` once.
    /// Writes `L` decrypted bytes into `out_plain[0..L]` and returns that slice.
    pub fn openPayload(self: *FrameCipher, sealed_payload: []const u8, out_plain: []u8) Error![]u8 {
        if (sealed_payload.len < TAG_LEN) return error.InvalidFrameLength;
        const payload_len = sealed_payload.len - TAG_LEN;
        if (payload_len > MAX_FRAME_PAYLOAD) return error.InvalidFrameLength;
        if (out_plain.len < payload_len) return error.BufferTooSmall;

        const ct = sealed_payload[0..payload_len];
        const tag: [TAG_LEN]u8 = sealed_payload[payload_len..][0..TAG_LEN].*;
        Aes256Gcm.decrypt(
            out_plain[0..payload_len],
            ct,
            tag,
            &.{},
            self.nonce,
            self.key,
        ) catch return error.AuthenticationFailed;
        nextNonce(&self.nonce);

        return out_plain[0..payload_len];
    }
};

/// Build a Brook stream plaintext header: `[uint32_be timestamp (4B)][dst_bytes]`.
/// Timestamp parity rule:
/// - TCP (`is_tcp = true`): forced even (`if now % 2 != 0: ts = now + 1`)
/// - UDP (`is_tcp = false`): forced odd (`if now % 2 == 0: ts = now + 1`)
pub fn buildBrookHeader(
    dst_bytes: []const u8,
    is_tcp: bool,
    now_sec: i64,
    out_buf: []u8,
) Error![]u8 {
    if (dst_bytes.len < 3) return error.InvalidDestination;
    const total = 4 + dst_bytes.len;
    if (total > MAX_HEADER_LEN) return error.InvalidHeader;
    if (out_buf.len < total) return error.BufferTooSmall;
    if (now_sec < 0) return error.InvalidHeader;

    var ts: i64 = now_sec;
    if (is_tcp) {
        if (@mod(ts, 2) != 0) ts += 1;
    } else {
        if (@mod(ts, 2) == 0) ts += 1;
    }
    if (ts < 0 or ts > std.math.maxInt(u32)) return error.InvalidHeader;

    std.mem.writeInt(u32, out_buf[0..4], @intCast(ts), .big);
    @memcpy(out_buf[4..total], dst_bytes);
    return out_buf[0..total];
}

/// Convenience helper using `std.Io.Clock.real.now(io).toSeconds()`.
pub fn buildBrookHeaderNow(
    io: std.Io,
    dst_bytes: []const u8,
    is_tcp: bool,
    out_buf: []u8,
) Error![]u8 {
    const now_sec = std.Io.Clock.real.now(io).toSeconds();
    return buildBrookHeader(dst_bytes, is_tcp, now_sec, out_buf);
}

/// Encode `host` (IPv4, IPv6 with or without brackets, or domain name) and `port` into Brook/SOCKS5
/// destination bytes:
/// - IPv4:   `[0x01, ip4(4B), port_be(2B)]` (7 bytes)
/// - Domain: `[0x03, len(1B), domain..., port_be(2B)]` (4 + len bytes)
/// - IPv6:   `[0x04, ip6(16B), port_be(2B)]` (19 bytes)
pub fn encodeDestination(host: []const u8, port: u16, out_buf: []u8) Error![]u8 {
    if (port == 0) return error.InvalidPort;

    var clean_host = std.mem.trim(u8, host, " \t\r\n");
    if (clean_host.len >= 2 and clean_host[0] == '[' and clean_host[clean_host.len - 1] == ']') {
        clean_host = clean_host[1 .. clean_host.len - 1];
    }
    if (clean_host.len == 0) return error.InvalidDestination;

    // 1. Try IPv4
    if (std.Io.net.Ip4Address.parse(clean_host, port)) |ip4| {
        if (out_buf.len < 7) return error.BufferTooSmall;
        out_buf[0] = ATYP_IPV4;
        @memcpy(out_buf[1..5], &ip4.bytes);
        std.mem.writeInt(u16, out_buf[5..7], port, .big);
        return out_buf[0..7];
    } else |_| {}

    // 2. Try IPv6
    if (std.Io.net.Ip6Address.parse(clean_host, port)) |ip6| {
        if (out_buf.len < 19) return error.BufferTooSmall;
        out_buf[0] = ATYP_IPV6;
        @memcpy(out_buf[1..17], &ip6.bytes);
        std.mem.writeInt(u16, out_buf[17..19], port, .big);
        return out_buf[0..19];
    } else |_| {}

    // 3. Domain name
    if (clean_host.len > 255) return error.InvalidDomainLength;
    const total = 1 + 1 + clean_host.len + 2;
    if (out_buf.len < total) return error.BufferTooSmall;
    out_buf[0] = ATYP_DOMAIN;
    out_buf[1] = @intCast(clean_host.len);
    @memcpy(out_buf[2 .. 2 + clean_host.len], clean_host);
    std.mem.writeInt(u16, out_buf[2 + clean_host.len ..][0..2], port, .big);
    return out_buf[0..total];
}

/// Format Brook/SOCKS5 destination bytes `[ATYP, ADDR..., PORT]` into a human-readable `host:port` string.
pub fn formatDestination(dst_bytes: []const u8, out_buf: []u8) Error![]u8 {
    if (dst_bytes.len < 3) return error.InvalidDestination;
    const atyp = dst_bytes[0];
    switch (atyp) {
        ATYP_IPV4 => {
            if (dst_bytes.len != 7) return error.InvalidDestination;
            const port = std.mem.readInt(u16, dst_bytes[5..7], .big);
            return std.fmt.bufPrint(out_buf, "{d}.{d}.{d}.{d}:{d}", .{
                dst_bytes[1], dst_bytes[2], dst_bytes[3], dst_bytes[4], port,
            }) catch return error.BufferTooSmall;
        },
        ATYP_DOMAIN => {
            if (dst_bytes.len < 5) return error.InvalidDestination;
            const dlen: usize = dst_bytes[1];
            if (dlen == 0 or dst_bytes.len != 1 + 1 + dlen + 2) return error.InvalidDestination;
            const domain = dst_bytes[2 .. 2 + dlen];
            const port = std.mem.readInt(u16, dst_bytes[2 + dlen ..][0..2], .big);
            return std.fmt.bufPrint(out_buf, "{s}:{d}", .{ domain, port }) catch return error.BufferTooSmall;
        },
        ATYP_IPV6 => {
            if (dst_bytes.len != 19) return error.InvalidDestination;
            const port = std.mem.readInt(u16, dst_bytes[17..19], .big);
            var w0: [8]u16 = undefined;
            for (0..8) |i| {
                w0[i] = std.mem.readInt(u16, dst_bytes[1 + i * 2 ..][0..2], .big);
            }
            return std.fmt.bufPrint(out_buf, "[{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}]:{d}", .{
                w0[0], w0[1], w0[2], w0[3], w0[4], w0[5], w0[6], w0[7], port,
            }) catch return error.BufferTooSmall;
        },
        else => return error.InvalidDestination,
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

test "nextNonce little-endian increment and u64 overflow wrap" {
    var n = [12]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b };
    nextNonce(&n);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b }, &n);

    // Overflow from 0xffff_ffff_ffff_ffff -> 0x0000_0000_0000_0000 without touching bytes 8..12
    var n_max = [12]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xde, 0xad, 0xbe, 0xef };
    nextNonce(&n_max);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xde, 0xad, 0xbe, 0xef }, &n_max);
}

test "deriveBrookKey and FrameCipher match cross-language Node/Go golden vectors" {
    const n0 = [12]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b };

    // Golden HKDF-SHA256 keys for password="271828brook", salt=n0, info="brook"
    const k_without = deriveBrookKey("271828brook", n0, true);
    const k_with = deriveBrookKey("271828brook", n0, false);

    const k_without_hex = std.fmt.bytesToHex(k_without, .lower);
    const k_with_hex = std.fmt.bytesToHex(k_with, .lower);

    try std.testing.expectEqualStrings(
        "839bea73bbc203b17f9ae99c4abd32467bef7a1ae028f3ca7209dd63a9521e7b",
        &k_without_hex,
    );
    try std.testing.expectEqualStrings(
        "f2d3bf20ad28d09215e666779d4cb8cfca529225bc5fd8b377a9eaf3090cd7f4",
        &k_with_hex,
    );

    // Golden header + payload frames
    var dst_buf: [MAX_DST_LEN]u8 = undefined;
    const dst = try encodeDestination("example.com", 443, &dst_buf);

    var hdr_buf: [MAX_HEADER_LEN]u8 = undefined;
    const hdr = try buildBrookHeader(dst, true, 1700000000, &hdr_buf);

    var enc_cipher = FrameCipher.init("271828brook", n0, true);
    var frame_buf: [256]u8 = undefined;

    const f1 = try enc_cipher.sealFrame(hdr, &frame_buf);
    var f1_hex_buf: [512]u8 = undefined;
    const f1_hex = std.fmt.bufPrint(&f1_hex_buf, "{x}", .{f1}) catch unreachable;
    try std.testing.expectEqualStrings(
        "777472ba880e86617aacc2307691d202a505a73672fd62aea23f4cccf3d0e02923141d342c9a799981a76e74e2a5027ca0b3c284ea",
        f1_hex,
    );

    const f2 = try enc_cipher.sealFrame("Hello, Brook QUIC!", &frame_buf);
    var f2_hex_buf: [512]u8 = undefined;
    const f2_hex = std.fmt.bufPrint(&f2_hex_buf, "{x}", .{f2}) catch unreachable;
    try std.testing.expectEqualStrings(
        "10a9934536913c89e2e33104cdd4335cbfb26cb7dac86e09e4c6ce98967345a3565e490c9c412b4d7b7edf591b96e0ada425fa8a",
        f2_hex,
    );

    const end_nonce_hex = std.fmt.bytesToHex(enc_cipher.nonce, .lower);
    try std.testing.expectEqualStrings("040102030405060708090a0b", &end_nonce_hex);

    // Round-trip decrypt with fresh FrameCipher
    var dec_cipher = FrameCipher.init("271828brook", n0, true);
    var enc_again = FrameCipher.init("271828brook", n0, true);
    var wire1: [256]u8 = undefined;
    var wire2: [256]u8 = undefined;
    const s1 = try enc_again.sealFrame(hdr, &wire1);
    const s2 = try enc_again.sealFrame("Hello, Brook QUIC!", &wire2);

    const dec_len1 = try dec_cipher.openLength(s1[0..LEN_FRAME_SIZE]);
    try std.testing.expectEqual(@as(u16, @intCast(hdr.len)), dec_len1);
    var plain1: [256]u8 = undefined;
    const p1 = try dec_cipher.openPayload(s1[LEN_FRAME_SIZE..], &plain1);
    try std.testing.expectEqualSlices(u8, hdr, p1);

    const dec_len2 = try dec_cipher.openLength(s2[0..LEN_FRAME_SIZE]);
    try std.testing.expectEqual(@as(u16, 18), dec_len2);
    var plain2: [256]u8 = undefined;
    const p2 = try dec_cipher.openPayload(s2[LEN_FRAME_SIZE..], &plain2);
    try std.testing.expectEqualStrings("Hello, Brook QUIC!", p2);
}

test "FrameCipher rejects tampered ciphertext and wrong password" {
    const n0 = [12]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    var enc = FrameCipher.init("secret", n0, false);
    var wire: [128]u8 = undefined;
    const sealed = try enc.sealFrame("payload data", &wire);

    // Wrong password fails on length frame
    var wrong_dec = FrameCipher.init("wrong", n0, false);
    try std.testing.expectError(error.AuthenticationFailed, wrong_dec.openLength(sealed[0..LEN_FRAME_SIZE]));

    // Wrong without_brook mode fails on length frame
    var wrong_mode = FrameCipher.init("secret", n0, true);
    try std.testing.expectError(error.AuthenticationFailed, wrong_mode.openLength(sealed[0..LEN_FRAME_SIZE]));

    // Tampered payload tag fails on payload open
    var dec = FrameCipher.init("secret", n0, false);
    const plen = try dec.openLength(sealed[0..LEN_FRAME_SIZE]);
    try std.testing.expectEqual(@as(u16, 12), plen);
    wire[LEN_FRAME_SIZE] ^= 0x01;
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.AuthenticationFailed, dec.openPayload(wire[LEN_FRAME_SIZE..sealed.len], &out));
}

test "buildBrookHeader timestamp parity for TCP and UDP" {
    var dst_buf: [MAX_DST_LEN]u8 = undefined;
    const dst = try encodeDestination("127.0.0.1", 8080, &dst_buf);
    var hdr_buf: [64]u8 = undefined;

    // Odd input -> TCP forces even (+1)
    const h_tcp_from_odd = try buildBrookHeader(dst, true, 1700000001, &hdr_buf);
    try std.testing.expectEqual(@as(u32, 1700000002), std.mem.readInt(u32, h_tcp_from_odd[0..4], .big));

    // Even input -> TCP keeps even
    const h_tcp_from_even = try buildBrookHeader(dst, true, 1700000002, &hdr_buf);
    try std.testing.expectEqual(@as(u32, 1700000002), std.mem.readInt(u32, h_tcp_from_even[0..4], .big));

    // Even input -> UDP forces odd (+1)
    const h_udp_from_even = try buildBrookHeader(dst, false, 1700000002, &hdr_buf);
    try std.testing.expectEqual(@as(u32, 1700000003), std.mem.readInt(u32, h_udp_from_even[0..4], .big));

    // Odd input -> UDP keeps odd
    const h_udp_from_odd = try buildBrookHeader(dst, false, 1700000003, &hdr_buf);
    try std.testing.expectEqual(@as(u32, 1700000003), std.mem.readInt(u32, h_udp_from_odd[0..4], .big));
}

test "encodeDestination and formatDestination for IPv4, Domain, IPv6" {
    var dst_buf: [MAX_DST_LEN]u8 = undefined;
    var fmt_buf: [300]u8 = undefined;

    // IPv4
    const d4 = try encodeDestination("1.2.3.4", 80, &dst_buf);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 1, 2, 3, 4, 0x00, 0x50 }, d4);
    try std.testing.expectEqualStrings("1.2.3.4:80", try formatDestination(d4, &fmt_buf));

    // Domain
    const d_dom = try encodeDestination("example.com", 443, &dst_buf);
    try std.testing.expectEqual(@as(u8, 0x03), d_dom[0]);
    try std.testing.expectEqual(@as(u8, 11), d_dom[1]);
    try std.testing.expectEqualStrings("example.com", d_dom[2..13]);
    try std.testing.expectEqual(@as(u16, 443), std.mem.readInt(u16, d_dom[13..15], .big));
    try std.testing.expectEqualStrings("example.com:443", try formatDestination(d_dom, &fmt_buf));

    // IPv6 (with and without brackets)
    const d6 = try encodeDestination("[::1]", 8443, &dst_buf);
    try std.testing.expectEqual(@as(usize, 19), d6.len);
    try std.testing.expectEqual(@as(u8, 0x04), d6[0]);
    try std.testing.expectEqual(@as(u8, 1), d6[16]);
    try std.testing.expectEqual(@as(u16, 8443), std.mem.readInt(u16, d6[17..19], .big));
    try std.testing.expectEqualStrings("[0:0:0:0:0:0:0:1]:8443", try formatDestination(d6, &fmt_buf));
}
