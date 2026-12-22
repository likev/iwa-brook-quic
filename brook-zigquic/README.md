# brook-zigquic

Standalone native Zig Brook QUIC proxy client — single self-contained static executables for **Linux x86_64 (musl)** and **Windows 10+ x86_64 (gnu)** with **zero browser** and **zero external runtime DLL/SO dependencies**.

## Architecture

- **QUIC + TLS 1.3 Transport (`src/quic_transport.zig`, `deps/`)**: Vendored C `ngtcp2` v1.27.0 + `ngtcp2_crypto_wolfssl` + `wolfSSL` v5.9.6 compiled directly via Zig's C compiler in `build.zig` into a static library. Supports connection pooling, transparent auto-reconnection, SNI, ALPN (`brook-quic` default, `brook`, `h3` with datagrams disabled), custom CA PEM files (`--ca`), OS system CA verification, and `--insecure` mode for self-signed servers.
- **Brook Protocol & Crypto (`src/brook_crypto.zig`, `src/brook_stream.zig`)**: Pure Zig (`std.crypto`) HKDF-SHA256 + AES-256-GCM Brook encryption and framing, 100% wire-compatible with `brook-quicserver.go` in both `WithoutBrook` (default, SHA-256 pre-hashed password) and standard Brook (`--with-brook`) modes.
- **Local Proxies (`src/socks5.zig`, `src/http_proxy.zig`)**: RFC 1928 SOCKS5 TCP CONNECT (IPv4, Domain, IPv6), HTTP/HTTPS `CONNECT` and plain HTTP forward proxy, plus unified `--auto-detect` mode accepting both SOCKS5 and HTTP on the same port.

## Building

Requires **Zig 0.17.1**.

```bash
# Run all unit tests
zig build test

# Build for host platform
zig build

# Cross-compile standalone release binaries for Linux x86_64 (musl) AND Windows 10 x86_64
zig build release-all
```

Release outputs:
- `zig-out/release/brook-zigquic-linux-x86_64` — statically linked Linux musl ELF
- `zig-out/release/brook-zigquic-windows-x86_64.exe` — standalone Windows 10+ PE32+ executable (imports only standard Windows system DLLs)

## Usage

```bash
# Connect with SOCKS5 proxy on 127.0.0.1:10808 (default)
./zig-out/release/brook-zigquic-linux-x86_64 -s example.com:4433 -p mysecret

# Local self-signed server with both SOCKS5 and HTTP proxies
./zig-out/release/brook-zigquic-linux-x86_64 \
  -s 127.0.0.1:4433 -p mysecret --insecure \
  --socks5 127.0.0.1:10808 --http 127.0.0.1:8080

# Unified single-port auto-detect (SOCKS5 + HTTP on one port)
./zig-out/release/brook-zigquic-linux-x86_64 \
  -s 127.0.0.1:4433 -p mysecret --insecure \
  --socks5 127.0.0.1:10808 --auto-detect

# Standard Brook raw password mode with custom CA and SNI
./zig-out/release/brook-zigquic-linux-x86_64 \
  -s 127.0.0.1:4433 -p mysecret --with-brook \
  --sni proxy.example.com --ca /path/to/ca.pem
```

### CLI Options

| Flag | Description |
|------|-------------|
| `-s, --server <host:port>` | Brook QUIC server address (required) |
| `-p, --password <password>` | Brook server password (required) |
| `--socks5 <host:port>` | Local SOCKS5 listen address (default `127.0.0.1:10808` if neither listener is given) |
| `--http <host:port>` | Local HTTP/HTTPS proxy listen address |
| `--auto-detect` | Accept both SOCKS5 and HTTP traffic on the same listener port(s) |
| `--without-brook` | Use SHA-256 pre-hashed password mode (default) |
| `--with-brook` | Use standard Brook raw password mode |
| `--sni <host>` | TLS SNI hostname override (defaults to server host) |
| `--ca <path>` | Custom PEM CA certificate file |
| `--insecure, -k` | Skip TLS certificate verification |
| `--alpn <proto>` | QUIC ALPN protocol string (default `brook-quic`) |
| `--timeout <seconds>` | Idle stream timeout in seconds (default `300`) |
| `-v, --verbose` | Verbose diagnostic logging |
| `-h, --help` | Print help message |
