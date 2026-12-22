const std = @import("std");
const http_proxy = @import("http_proxy.zig");

pub const DEFAULT_ALPN: []const u8 = "brook-quic";
pub const DEFAULT_LOCAL_HOST: []const u8 = "127.0.0.1";
pub const DEFAULT_SOCKS5_PORT: u16 = 10808;
pub const DEFAULT_TIMEOUT_SEC: u32 = 300;

pub const ListenAddr = struct {
    host: []const u8,
    port: u16,
};

pub const Config = struct {
    allocator: std.mem.Allocator,
    owned_strings: std.ArrayList([]u8) = .empty,

    server_host: []const u8 = "",
    server_port: u16 = 0,
    password: []const u8 = "",

    socks5_addr: ?ListenAddr = null,
    http_addr: ?ListenAddr = null,
    auto_detect: bool = false,

    /// Default `true` (WithoutBrook: SHA-256 pre-hashed password). `--with-brook` sets `false`.
    without_brook: bool = true,

    /// Optional TLS SNI override; use `effectiveSni()` to fall back to `server_host`.
    sni: ?[]const u8 = null,
    /// Optional custom CA PEM file path.
    ca_path: ?[]const u8 = null,
    /// Skip TLS certificate verification (e.g. self-signed local test server).
    insecure: bool = false,
    /// QUIC ALPN protocol string (default `"brook-quic"`).
    alpn: []const u8 = DEFAULT_ALPN,

    /// Stream idle timeout in seconds.
    timeout_sec: u32 = DEFAULT_TIMEOUT_SEC,
    verbose: bool = false,
    show_help: bool = false,

    pub fn deinit(self: *Config) void {
        for (self.owned_strings.items) |s| {
            self.allocator.free(s);
        }
        self.owned_strings.deinit(self.allocator);
    }

    pub fn effectiveSni(self: *const Config) []const u8 {
        return self.sni orelse self.server_host;
    }

    fn dupe(self: *Config, s: []const u8) ![]const u8 {
        const copy = try self.allocator.dupe(u8, s);
        errdefer self.allocator.free(copy);
        try self.owned_strings.append(self.allocator, copy);
        return copy;
    }
};

pub const ParseError = error{
    MissingValue,
    UnknownArgument,
    MissingServer,
    MissingPassword,
    InvalidServerAddress,
    InvalidListenAddress,
    InvalidTimeout,
    OutOfMemory,
};

/// Parse `std.process.Args` (Zig 0.17.1 `init.minimal.args`).
pub fn parseArgs(allocator: std.mem.Allocator, args: std.process.Args) ParseError!Config {
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(allocator);

    var it = std.process.Args.Iterator.initAllocator(args, allocator) catch return error.OutOfMemory;
    defer it.deinit();

    _ = it.next(); // skip argv[0]
    while (it.next()) |arg| {
        try list.append(allocator, arg);
    }
    return parseSlice(allocator, list.items);
}

/// Parse an argument slice (without argv[0]). Useful both for `parseArgs` and unit tests.
pub fn parseSlice(allocator: std.mem.Allocator, argv: []const []const u8) ParseError!Config {
    var cfg = Config{ .allocator = allocator };
    errdefer cfg.deinit();

    var server_raw: ?[]const u8 = null;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];

        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            cfg.show_help = true;
            return cfg;
        } else if (std.mem.eql(u8, arg, "--auto-detect")) {
            cfg.auto_detect = true;
        } else if (std.mem.eql(u8, arg, "--without-brook")) {
            cfg.without_brook = true;
        } else if (std.mem.eql(u8, arg, "--with-brook")) {
            cfg.without_brook = false;
        } else if (std.mem.eql(u8, arg, "--insecure") or std.mem.eql(u8, arg, "-k")) {
            cfg.insecure = true;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            cfg.verbose = true;
        } else if (matchValueFlag(argv, &i, "-s", "--server")) |val| {
            server_raw = val;
        } else if (matchValueFlag(argv, &i, "-p", "--password")) |val| {
            cfg.password = try cfg.dupe(val);
        } else if (matchValueFlag(argv, &i, null, "--socks5")) |val| {
            cfg.socks5_addr = try parseListenAddr(&cfg, val);
        } else if (matchValueFlag(argv, &i, null, "--http")) |val| {
            cfg.http_addr = try parseListenAddr(&cfg, val);
        } else if (matchValueFlag(argv, &i, null, "--sni")) |val| {
            cfg.sni = try cfg.dupe(val);
        } else if (matchValueFlag(argv, &i, null, "--ca")) |val| {
            cfg.ca_path = try cfg.dupe(val);
        } else if (matchValueFlag(argv, &i, null, "--alpn")) |val| {
            cfg.alpn = try cfg.dupe(val);
        } else if (matchValueFlag(argv, &i, null, "--timeout")) |val| {
            cfg.timeout_sec = std.fmt.parseInt(u32, val, 10) catch return error.InvalidTimeout;
        } else if (isKnownValueFlagMissingArg(arg)) {
            return error.MissingValue;
        } else {
            return error.UnknownArgument;
        }
    }

    const s_raw = server_raw orelse return error.MissingServer;
    const server_hp = parseServerAddr(s_raw) catch return error.InvalidServerAddress;
    cfg.server_host = try cfg.dupe(server_hp.host);
    cfg.server_port = server_hp.port;

    if (cfg.password.len == 0) return error.MissingPassword;

    // Default to 127.0.0.1:10808 if neither --socks5 nor --http was explicitly provided
    if (cfg.socks5_addr == null and cfg.http_addr == null) {
        cfg.socks5_addr = .{
            .host = DEFAULT_LOCAL_HOST,
            .port = DEFAULT_SOCKS5_PORT,
        };
    }

    return cfg;
}

fn matchValueFlag(
    argv: []const []const u8,
    idx: *usize,
    short: ?[]const u8,
    long: []const u8,
) ?[]const u8 {
    const arg = argv[idx.*];
    if (short) |s| {
        if (std.mem.eql(u8, arg, s)) {
            if (idx.* + 1 >= argv.len) return null;
            idx.* += 1;
            return argv[idx.*];
        }
    }
    if (std.mem.eql(u8, arg, long)) {
        if (idx.* + 1 >= argv.len) return null;
        idx.* += 1;
        return argv[idx.*];
    }
    // Support `--flag=value`
    if (std.mem.startsWith(u8, arg, long) and arg.len > long.len and arg[long.len] == '=') {
        return arg[long.len + 1 ..];
    }
    return null;
}

fn isKnownValueFlagMissingArg(arg: []const u8) bool {
    const flags = [_][]const u8{
        "-s", "--server", "-p", "--password", "--socks5", "--http", "--sni", "--ca", "--alpn", "--timeout",
    };
    for (flags) |f| {
        if (std.mem.eql(u8, arg, f)) return true;
    }
    return false;
}

fn parseServerAddr(raw: []const u8) !http_proxy.HostPort {
    var trimmed = std.mem.trim(u8, raw, " \t");
    // Gracefully strip optional scheme (`quic://`, `https://`, `brook://`) and trailing path
    if (std.mem.indexOf(u8, trimmed, "://")) |sep| {
        trimmed = trimmed[sep + 3 ..];
        if (std.mem.indexOfScalar(u8, trimmed, '/')) |slash| {
            trimmed = trimmed[0..slash];
        }
    }
    // Require explicit port for server (default_port = 0 rejects missing port)
    return http_proxy.parseHostPort(trimmed, 0);
}

fn parseListenAddr(cfg: *Config, raw: []const u8) ParseError!ListenAddr {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return error.InvalidListenAddress;

    // Allow shorthand port-only form like `--socks5 10808` -> `127.0.0.1:10808`
    if (std.fmt.parseInt(u16, trimmed, 10)) |port_only| {
        return .{ .host = DEFAULT_LOCAL_HOST, .port = port_only };
    } else |_| {}

    // Allow `:10808` -> `127.0.0.1:10808`
    if (trimmed[0] == ':') {
        const port = std.fmt.parseInt(u16, trimmed[1..], 10) catch return error.InvalidListenAddress;
        return .{ .host = DEFAULT_LOCAL_HOST, .port = port };
    }

    // Standard `host:port` or `[ipv6]:port` (port 0 is allowed for OS-assigned ephemeral listen port!)
    if (trimmed[0] == '[') {
        const close = std.mem.indexOfScalar(u8, trimmed, ']') orelse return error.InvalidListenAddress;
        const host = trimmed[1..close];
        if (host.len == 0) return error.InvalidListenAddress;
        const rest = trimmed[close + 1 ..];
        if (rest.len < 2 or rest[0] != ':') return error.InvalidListenAddress;
        const port = std.fmt.parseInt(u16, rest[1..], 10) catch return error.InvalidListenAddress;
        return .{ .host = try cfg.dupe(host), .port = port };
    }

    const colon = std.mem.lastIndexOfScalar(u8, trimmed, ':') orelse return error.InvalidListenAddress;
    const host = trimmed[0..colon];
    if (host.len == 0) return error.InvalidListenAddress;
    const port = std.fmt.parseInt(u16, trimmed[colon + 1 ..], 10) catch return error.InvalidListenAddress;
    return .{ .host = try cfg.dupe(host), .port = port };
}

pub const HELP_TEXT: []const u8 =
    \\brook-zigquic — Standalone Native Zig Brook QUIC Proxy Client
    \\
    \\Usage:
    \\  brook-zigquic -s <host:port> -p <password> [options]
    \\
    \\Required:
    \\  -s, --server <host:port>   Brook QUIC server address (e.g. 127.0.0.1:4433 or example.com:443)
    \\  -p, --password <password>  Brook server password
    \\
    \\Local Proxy Listeners:
    \\      --socks5 <host:port>   SOCKS5 proxy listen address (default: 127.0.0.1:10808 if none given)
    \\      --http <host:port>     HTTP/HTTPS proxy listen address (e.g. 127.0.0.1:8080)
    \\      --auto-detect          Accept both SOCKS5 and HTTP proxy traffic on the same listen port(s)
    \\
    \\Protocol & TLS Options:
    \\      --without-brook        Use SHA-256 password mode (default)
    \\      --with-brook           Use standard Brook raw password mode
    \\      --sni <host>           TLS SNI hostname override (defaults to server host)
    \\      --ca <path>            Custom CA certificate PEM file path
    \\      --insecure             Skip TLS certificate verification (for self-signed servers)
    \\      --alpn <proto>         QUIC ALPN protocol (default: brook-quic)
    \\      --timeout <seconds>    Idle stream timeout in seconds (default: 300)
    \\  -v, --verbose              Enable verbose logging
    \\  -h, --help                 Show this help message
    \\
;

pub fn printHelp() void {
    std.debug.print("{s}", .{HELP_TEXT});
}

// ============================================================================
// Unit Tests
// ============================================================================

test "CLI parses full option set and --flag=value forms" {
    const argv = [_][]const u8{
        "-s", "proxy.example.com:4433",
        "-p", "mysecret",
        "--socks5", "127.0.0.1:10808",
        "--http=0.0.0.0:8080",
        "--auto-detect",
        "--with-brook",
        "--sni", "cdn.example.com",
        "--ca=/etc/ssl/ca.pem",
        "--insecure",
        "--alpn", "brook",
        "--timeout", "120",
        "-v",
    };

    var cfg = try parseSlice(std.testing.allocator, &argv);
    defer cfg.deinit();

    try std.testing.expectEqualStrings("proxy.example.com", cfg.server_host);
    try std.testing.expectEqual(@as(u16, 4433), cfg.server_port);
    try std.testing.expectEqualStrings("mysecret", cfg.password);
    try std.testing.expectEqualStrings("127.0.0.1", cfg.socks5_addr.?.host);
    try std.testing.expectEqual(@as(u16, 10808), cfg.socks5_addr.?.port);
    try std.testing.expectEqualStrings("0.0.0.0", cfg.http_addr.?.host);
    try std.testing.expectEqual(@as(u16, 8080), cfg.http_addr.?.port);
    try std.testing.expect(cfg.auto_detect);
    try std.testing.expect(!cfg.without_brook);
    try std.testing.expectEqualStrings("cdn.example.com", cfg.effectiveSni());
    try std.testing.expectEqualStrings("/etc/ssl/ca.pem", cfg.ca_path.?);
    try std.testing.expect(cfg.insecure);
    try std.testing.expectEqualStrings("brook", cfg.alpn);
    try std.testing.expectEqual(@as(u32, 120), cfg.timeout_sec);
    try std.testing.expect(cfg.verbose);
}

test "CLI defaults, IPv6 server, scheme stripping, and port-only listeners" {
    const argv = [_][]const u8{
        "--server", "quic://[::1]:4433/brook",
        "--password", "pass",
        "--http", "8888",
    };

    var cfg = try parseSlice(std.testing.allocator, &argv);
    defer cfg.deinit();

    try std.testing.expectEqualStrings("::1", cfg.server_host);
    try std.testing.expectEqual(@as(u16, 4433), cfg.server_port);
    try std.testing.expectEqualStrings("::1", cfg.effectiveSni());
    try std.testing.expect(cfg.socks5_addr == null);
    try std.testing.expectEqualStrings("127.0.0.1", cfg.http_addr.?.host);
    try std.testing.expectEqual(@as(u16, 8888), cfg.http_addr.?.port);
    try std.testing.expect(cfg.without_brook);
    try std.testing.expectEqualStrings("brook-quic", cfg.alpn);
}

test "CLI help flag and error cases" {
    {
        var cfg = try parseSlice(std.testing.allocator, &.{"--help"});
        defer cfg.deinit();
        try std.testing.expect(cfg.show_help);
    }
    try std.testing.expectError(error.MissingServer, parseSlice(std.testing.allocator, &.{ "-p", "x" }));
    try std.testing.expectError(error.MissingPassword, parseSlice(std.testing.allocator, &.{ "-s", "127.0.0.1:443" }));
    try std.testing.expectError(error.InvalidServerAddress, parseSlice(std.testing.allocator, &.{ "-s", "no-port", "-p", "x" }));
    try std.testing.expectError(error.MissingValue, parseSlice(std.testing.allocator, &.{"--server"}));
    try std.testing.expectError(error.UnknownArgument, parseSlice(std.testing.allocator, &.{"--bogus"}));
}
