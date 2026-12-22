#include "quic_shim.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <winsock2.h>
#  include <ws2tcpip.h>
#  include <mswsock.h>
#  include <windows.h>
#  ifndef SIO_UDP_CONNRESET
#    define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#  endif
typedef int qshim_socklen_t;
#else
#  include <arpa/inet.h>
#  include <fcntl.h>
#  include <netdb.h>
#  include <netinet/in.h>
#  include <poll.h>
#  include <sys/socket.h>
#  include <sys/types.h>
#  include <time.h>
#  include <unistd.h>
typedef socklen_t qshim_socklen_t;
#endif

#include <wolfssl/wolfcrypt/settings.h>
#include <wolfssl/ssl.h>
#include <wolfssl/quic.h>
#include <wolfssl/error-ssl.h>

#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_wolfssl.h>

static int g_initialized = 0;

static void set_err(char *buf, size_t cap, const char *msg) {
    if (!buf || cap == 0) return;
    snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

int qshim_global_init(void) {
    if (g_initialized) return 0;
#ifdef _WIN32
    WSADATA wsa;
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
        return -1;
    }
#endif
    if (wolfSSL_Init() != WOLFSSL_SUCCESS) {
        return -2;
    }
    g_initialized = 1;
    return 0;
}

uint64_t qshim_now_ns(void) {
#ifdef _WIN32
    static LARGE_INTEGER freq = {0};
    if (freq.QuadPart == 0) {
        QueryPerformanceFrequency(&freq);
    }
    LARGE_INTEGER counter;
    QueryPerformanceCounter(&counter);
    /* Avoid 64-bit overflow when converting to nanoseconds */
    uint64_t sec = (uint64_t)(counter.QuadPart / freq.QuadPart);
    uint64_t rem = (uint64_t)(counter.QuadPart % freq.QuadPart);
    return sec * 1000000000ULL + (rem * 1000000000ULL) / (uint64_t)freq.QuadPart;
#else
    struct timespec tp;
    if (clock_gettime(CLOCK_MONOTONIC, &tp) != 0) {
        return 0;
    }
    return (uint64_t)tp.tv_sec * 1000000000ULL + (uint64_t)tp.tv_nsec;
#endif
}

static int set_nonblocking(intptr_t s) {
#ifdef _WIN32
    u_long mode = 1;
    return ioctlsocket((SOCKET)s, FIONBIO, &mode) == 0 ? 0 : -1;
#else
    int flags = fcntl((int)s, F_GETFL, 0);
    if (flags < 0) return -1;
    return fcntl((int)s, F_SETFL, flags | O_NONBLOCK);
#endif
}

static void close_raw_socket(intptr_t s) {
#ifdef _WIN32
    if ((SOCKET)s != INVALID_SOCKET) {
        closesocket((SOCKET)s);
    }
#else
    if ((int)s >= 0) {
        close((int)s);
    }
#endif
}

static intptr_t invalid_sock(void) {
#ifdef _WIN32
    return (intptr_t)INVALID_SOCKET;
#else
    return (intptr_t)-1;
#endif
}

static int is_valid_sock(intptr_t s) {
#ifdef _WIN32
    return (SOCKET)s != INVALID_SOCKET;
#else
    return (int)s >= 0;
#endif
}

static intptr_t create_wakeup_socket(void) {
    intptr_t s;
    struct sockaddr_in addr;
    qshim_socklen_t len = sizeof(addr);

#ifdef _WIN32
    s = (intptr_t)socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
#else
    s = (intptr_t)socket(AF_INET, SOCK_DGRAM, 0);
#endif
    if (!is_valid_sock(s)) return invalid_sock();

    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;

    if (bind(
#ifdef _WIN32
            (SOCKET)s,
#else
            (int)s,
#endif
            (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close_raw_socket(s);
        return invalid_sock();
    }

    if (getsockname(
#ifdef _WIN32
            (SOCKET)s,
#else
            (int)s,
#endif
            (struct sockaddr *)&addr, &len) != 0) {
        close_raw_socket(s);
        return invalid_sock();
    }

    if (connect(
#ifdef _WIN32
            (SOCKET)s,
#else
            (int)s,
#endif
            (struct sockaddr *)&addr, len) != 0) {
        close_raw_socket(s);
        return invalid_sock();
    }

    if (set_nonblocking(s) != 0) {
        close_raw_socket(s);
        return invalid_sock();
    }

    return s;
}

int qshim_udp_open(const char *host, uint16_t port, qshim_udp_t *out,
                   char *err_buf, size_t err_cap) {
    struct addrinfo hints;
    struct addrinfo *res = NULL;
    struct addrinfo *rp = NULL;
    char port_str[16];
    int rv;
    intptr_t sock = invalid_sock();

    memset(out, 0, sizeof(*out));
    out->sock = invalid_sock();
    out->wake_sock = invalid_sock();

    snprintf(port_str, sizeof(port_str), "%u", (unsigned)port);
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;

    rv = getaddrinfo(host, port_str, &hints, &res);
    if (rv != 0 || !res) {
        set_err(err_buf, err_cap, "DNS resolution failed");
        return -1;
    }

    for (rp = res; rp != NULL; rp = rp->ai_next) {
#ifdef _WIN32
        sock = (intptr_t)socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
#else
        sock = (intptr_t)socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
#endif
        if (!is_valid_sock(sock)) continue;

        if (connect(
#ifdef _WIN32
                (SOCKET)sock,
#else
                (int)sock,
#endif
                rp->ai_addr, (qshim_socklen_t)rp->ai_addrlen) == 0) {
            break;
        }
        close_raw_socket(sock);
        sock = invalid_sock();
    }

    if (!is_valid_sock(sock) || !rp) {
        freeaddrinfo(res);
        set_err(err_buf, err_cap, "UDP socket connect failed");
        return -1;
    }

    if (rp->ai_addrlen > sizeof(out->remote_addr)) {
        close_raw_socket(sock);
        freeaddrinfo(res);
        set_err(err_buf, err_cap, "Remote address too large");
        return -1;
    }

    memcpy(out->remote_addr, rp->ai_addr, rp->ai_addrlen);
    out->remote_addrlen = (uint32_t)rp->ai_addrlen;
    out->family = rp->ai_family;
    freeaddrinfo(res);

    qshim_socklen_t local_len = (qshim_socklen_t)sizeof(out->local_addr);
    if (getsockname(
#ifdef _WIN32
            (SOCKET)sock,
#else
            (int)sock,
#endif
            (struct sockaddr *)out->local_addr, &local_len) != 0) {
        close_raw_socket(sock);
        set_err(err_buf, err_cap, "getsockname failed");
        return -1;
    }
    out->local_addrlen = (uint32_t)local_len;

    /* Tune UDP socket buffers for high throughput (best-effort) */
    int buf_sz = 2 * 1024 * 1024;
    (void)setsockopt(
#ifdef _WIN32
        (SOCKET)sock,
#else
        (int)sock,
#endif
        SOL_SOCKET, SO_RCVBUF, (const char *)&buf_sz, sizeof(buf_sz));
    (void)setsockopt(
#ifdef _WIN32
        (SOCKET)sock,
#else
        (int)sock,
#endif
        SOL_SOCKET, SO_SNDBUF, (const char *)&buf_sz, sizeof(buf_sz));

#ifdef _WIN32
    /* Prevent ICMP port-unreachable from causing spurious WSAECONNRESET on UDP recv */
    BOOL new_behavior = FALSE;
    DWORD bytes_returned = 0;
    (void)WSAIoctl((SOCKET)sock, SIO_UDP_CONNRESET, &new_behavior, sizeof(new_behavior),
                   NULL, 0, &bytes_returned, NULL, NULL);
#endif

    if (set_nonblocking(sock) != 0) {
        close_raw_socket(sock);
        set_err(err_buf, err_cap, "set nonblocking failed");
        return -1;
    }

    intptr_t wake = create_wakeup_socket();
    if (!is_valid_sock(wake)) {
        close_raw_socket(sock);
        set_err(err_buf, err_cap, "create wakeup socket failed");
        return -1;
    }

    out->sock = sock;
    out->wake_sock = wake;
    return 0;
}

void qshim_udp_close(qshim_udp_t *udp) {
    if (!udp) return;
    if (is_valid_sock(udp->sock)) {
        close_raw_socket(udp->sock);
        udp->sock = invalid_sock();
    }
    if (is_valid_sock(udp->wake_sock)) {
        close_raw_socket(udp->wake_sock);
        udp->wake_sock = invalid_sock();
    }
}

void qshim_udp_wake(qshim_udp_t *udp) {
    if (!udp || !is_valid_sock(udp->wake_sock)) return;
    char b = 1;
#ifdef _WIN32
    (void)send((SOCKET)udp->wake_sock, &b, 1, 0);
#else
    (void)send((int)udp->wake_sock, &b, 1, MSG_DONTWAIT);
#endif
}

static void drain_wake_sock(qshim_udp_t *udp) {
    char drain[64];
    for (;;) {
#ifdef _WIN32
        int n = recv((SOCKET)udp->wake_sock, drain, sizeof(drain), 0);
        if (n <= 0) break;
#else
        ssize_t n = recv((int)udp->wake_sock, drain, sizeof(drain), MSG_DONTWAIT);
        if (n <= 0) break;
#endif
    }
}

int qshim_udp_poll(qshim_udp_t *udp, int timeout_ms) {
    if (!udp || !is_valid_sock(udp->sock) || !is_valid_sock(udp->wake_sock)) {
        return -1;
    }
    if (timeout_ms < 0) timeout_ms = 0;

#ifdef _WIN32
    fd_set rfds;
    FD_ZERO(&rfds);
    FD_SET((SOCKET)udp->sock, &rfds);
    FD_SET((SOCKET)udp->wake_sock, &rfds);

    struct timeval tv;
    tv.tv_sec = timeout_ms / 1000;
    tv.tv_usec = (timeout_ms % 1000) * 1000;

    int rv = select(0, &rfds, NULL, NULL, &tv);
    if (rv < 0) return -1;
    if (rv == 0) return 0;

    int mask = 0;
    if (FD_ISSET((SOCKET)udp->sock, &rfds)) mask |= QSHIM_POLL_UDP;
    if (FD_ISSET((SOCKET)udp->wake_sock, &rfds)) {
        drain_wake_sock(udp);
        mask |= QSHIM_POLL_WAKE;
    }
    return mask;
#else
    struct pollfd pfds[2];
    pfds[0].fd = (int)udp->sock;
    pfds[0].events = POLLIN;
    pfds[0].revents = 0;
    pfds[1].fd = (int)udp->wake_sock;
    pfds[1].events = POLLIN;
    pfds[1].revents = 0;

    int rv;
    do {
        rv = poll(pfds, 2, timeout_ms);
    } while (rv < 0 && errno == EINTR);

    if (rv < 0) return -1;
    if (rv == 0) return 0;

    int mask = 0;
    if (pfds[0].revents & (POLLIN | POLLERR | POLLHUP)) mask |= QSHIM_POLL_UDP;
    if (pfds[1].revents & POLLIN) {
        drain_wake_sock(udp);
        mask |= QSHIM_POLL_WAKE;
    }
    return mask;
#endif
}

int qshim_udp_recv(qshim_udp_t *udp, uint8_t *buf, size_t cap) {
#ifdef _WIN32
    int n = recv((SOCKET)udp->sock, (char *)buf, (int)cap, 0);
    if (n < 0) {
        int e = WSAGetLastError();
        if (e == WSAEWOULDBLOCK || e == WSAEINTR || e == WSAECONNRESET) return 0;
        return -1;
    }
    return n;
#else
    ssize_t n = recv((int)udp->sock, buf, cap, MSG_DONTWAIT);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR || errno == ECONNREFUSED) {
            return 0;
        }
        return -1;
    }
    return (int)n;
#endif
}

int qshim_udp_send(qshim_udp_t *udp, const uint8_t *buf, size_t len) {
#ifdef _WIN32
    int n = send((SOCKET)udp->sock, (const char *)buf, (int)len, 0);
    if (n < 0) {
        int e = WSAGetLastError();
        if (e == WSAEWOULDBLOCK || e == WSAEINTR) return 0;
        return -1;
    }
    return n;
#else
    ssize_t n;
    do {
        n = send((int)udp->sock, buf, len, MSG_DONTWAIT);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
        return -1;
    }
    return (int)n;
#endif
}

/* ========================================================================= */
/* ngtcp2 + wolfSSL wrapper                                                  */
/* ========================================================================= */

struct qshim_conn_s {
    ngtcp2_crypto_conn_ref conn_ref;
    WOLFSSL_CTX *ssl_ctx;
    WOLFSSL *ssl;
    ngtcp2_conn *conn;
    ngtcp2_ccerr last_error;
    qshim_callbacks_t cbs;
    void *user_ctx;
};

static int is_numeric_host(const char *host) {
    uint8_t dst[16];
    if (!host || !host[0]) return 0;
    if (inet_pton(AF_INET, host, dst) == 1) return 1;
    if (inet_pton(AF_INET6, host, dst) == 1) return 1;
    return 0;
}

static ngtcp2_conn *get_conn_cb(ngtcp2_crypto_conn_ref *conn_ref) {
    qshim_conn_t *c = (qshim_conn_t *)conn_ref->user_data;
    return c->conn;
}

static void rand_cb(uint8_t *dest, size_t destlen, const ngtcp2_rand_ctx *rand_ctx) {
    (void)rand_ctx;
    if (wolfSSL_RAND_bytes(dest, (int)destlen) != 1) {
        memset(dest, 0xA5, destlen);
    }
}

static int get_new_connection_id_cb(ngtcp2_conn *conn, ngtcp2_cid *cid,
                                    ngtcp2_stateless_reset_token *token,
                                    size_t cidlen, void *user_data) {
    (void)conn;
    (void)user_data;
    if (wolfSSL_RAND_bytes(cid->data, (int)cidlen) != 1) {
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    cid->datalen = cidlen;
    if (wolfSSL_RAND_bytes(token->data, (int)sizeof(token->data)) != 1) {
        return NGTCP2_ERR_CALLBACK_FAILURE;
    }
    return 0;
}

static int handshake_completed_cb(ngtcp2_conn *conn, void *user_data) {
    (void)conn;
    qshim_conn_t *c = (qshim_conn_t *)user_data;
    if (c->cbs.on_handshake_completed) {
        c->cbs.on_handshake_completed(c->user_ctx);
    }
    return 0;
}

static int recv_stream_data_cb(ngtcp2_conn *conn, uint32_t flags,
                               int64_t stream_id, uint64_t offset,
                               const uint8_t *data, size_t datalen,
                               void *user_data, void *stream_user_data) {
    (void)conn;
    (void)offset;
    (void)stream_user_data;
    qshim_conn_t *c = (qshim_conn_t *)user_data;
    int fin = (flags & NGTCP2_STREAM_DATA_FLAG_FIN) ? 1 : 0;
    if (c->cbs.on_recv_stream_data) {
        c->cbs.on_recv_stream_data(c->user_ctx, stream_id, data, datalen, fin);
    }
    return 0;
}

static int acked_stream_data_offset_cb(ngtcp2_conn *conn, int64_t stream_id,
                                       uint64_t offset, uint64_t datalen,
                                       void *user_data, void *stream_user_data) {
    (void)conn;
    (void)stream_user_data;
    qshim_conn_t *c = (qshim_conn_t *)user_data;
    if (c->cbs.on_acked_stream_data_offset) {
        c->cbs.on_acked_stream_data_offset(c->user_ctx, stream_id, offset, datalen);
    }
    return 0;
}

static int stream_close_cb(ngtcp2_conn *conn, uint32_t flags, int64_t stream_id,
                           uint64_t app_error_code, void *user_data,
                           void *stream_user_data) {
    (void)conn;
    (void)flags;
    (void)stream_user_data;
    qshim_conn_t *c = (qshim_conn_t *)user_data;
    if (c->cbs.on_stream_close) {
        c->cbs.on_stream_close(c->user_ctx, stream_id, app_error_code);
    }
    return 0;
}

static int stream_reset_cb(ngtcp2_conn *conn, int64_t stream_id,
                           uint64_t final_size, uint64_t app_error_code,
                           void *user_data, void *stream_user_data) {
    (void)conn;
    (void)final_size;
    (void)stream_user_data;
    qshim_conn_t *c = (qshim_conn_t *)user_data;
    if (c->cbs.on_stream_reset) {
        c->cbs.on_stream_reset(c->user_ctx, stream_id, app_error_code);
    }
    return 0;
}

static int stream_stop_sending_cb(ngtcp2_conn *conn, int64_t stream_id,
                                  uint64_t app_error_code, void *user_data,
                                  void *stream_user_data) {
    (void)conn;
    (void)stream_user_data;
    qshim_conn_t *c = (qshim_conn_t *)user_data;
    if (c->cbs.on_stream_stop_sending) {
        c->cbs.on_stream_stop_sending(c->user_ctx, stream_id, app_error_code);
    }
    return 0;
}

static int extend_max_local_streams_bidi_cb(ngtcp2_conn *conn,
                                            uint64_t max_streams,
                                            void *user_data) {
    (void)conn;
    qshim_conn_t *c = (qshim_conn_t *)user_data;
    if (c->cbs.on_extend_max_streams_bidi) {
        c->cbs.on_extend_max_streams_bidi(c->user_ctx, max_streams);
    }
    return 0;
}

static int extend_max_stream_data_cb(ngtcp2_conn *conn, int64_t stream_id,
                                     uint64_t max_data, void *user_data,
                                     void *stream_user_data) {
    (void)conn;
    (void)stream_user_data;
    qshim_conn_t *c = (qshim_conn_t *)user_data;
    if (c->cbs.on_extend_max_stream_data) {
        c->cbs.on_extend_max_stream_data(c->user_ctx, stream_id, max_data);
    }
    return 0;
}

static int load_system_cas(WOLFSSL_CTX *ctx) {
#ifdef WOLFSSL_SYS_CA_CERTS
    if (wolfSSL_CTX_load_system_CA_certs(ctx) == WOLFSSL_SUCCESS) {
        return 0;
    }
#endif
#ifndef _WIN32
    static const char *const ca_files[] = {
        "/etc/ssl/certs/ca-certificates.crt",
        "/etc/pki/tls/certs/ca-bundle.crt",
        "/etc/ssl/ca-bundle.pem",
        "/etc/ssl/cert.pem",
        NULL
    };
    for (int i = 0; ca_files[i] != NULL; ++i) {
        if (wolfSSL_CTX_load_verify_locations(ctx, ca_files[i], NULL) == WOLFSSL_SUCCESS) {
            return 0;
        }
    }
    if (wolfSSL_CTX_load_verify_locations(ctx, NULL, "/etc/ssl/certs") == WOLFSSL_SUCCESS) {
        return 0;
    }
#endif
    return -1;
}

qshim_conn_t *qshim_conn_new(const qshim_conn_config_t *cfg,
                             const qshim_udp_t *udp,
                             const qshim_callbacks_t *cbs,
                             void *user_ctx,
                             char *err_buf, size_t err_cap) {
    if (qshim_global_init() != 0) {
        set_err(err_buf, err_cap, "qshim_global_init failed");
        return NULL;
    }

    qshim_conn_t *c = (qshim_conn_t *)calloc(1, sizeof(qshim_conn_t));
    if (!c) {
        set_err(err_buf, err_cap, "out of memory");
        return NULL;
    }

    if (cbs) c->cbs = *cbs;
    c->user_ctx = user_ctx;
    ngtcp2_ccerr_default(&c->last_error);

    c->ssl_ctx = wolfSSL_CTX_new(wolfTLSv1_3_client_method());
    if (!c->ssl_ctx) {
        set_err(err_buf, err_cap, "wolfSSL_CTX_new failed");
        qshim_conn_free(c);
        return NULL;
    }

    if (ngtcp2_crypto_wolfssl_configure_client_context(c->ssl_ctx) != 0) {
        set_err(err_buf, err_cap, "ngtcp2_crypto_wolfssl_configure_client_context failed");
        qshim_conn_free(c);
        return NULL;
    }

    if (cfg->insecure) {
        wolfSSL_CTX_set_verify(c->ssl_ctx, WOLFSSL_VERIFY_NONE, NULL);
    } else {
        wolfSSL_CTX_set_verify(c->ssl_ctx, WOLFSSL_VERIFY_PEER, NULL);
        if (cfg->ca_path && cfg->ca_path[0]) {
            if (wolfSSL_CTX_load_verify_locations(c->ssl_ctx, cfg->ca_path, NULL) != WOLFSSL_SUCCESS) {
                set_err(err_buf, err_cap, "failed to load CA certificate file");
                qshim_conn_free(c);
                return NULL;
            }
        } else {
            if (load_system_cas(c->ssl_ctx) != 0) {
                set_err(err_buf, err_cap, "failed to load system CA certificates");
                qshim_conn_free(c);
                return NULL;
            }
        }
    }

    c->ssl = wolfSSL_new(c->ssl_ctx);
    if (!c->ssl) {
        set_err(err_buf, err_cap, "wolfSSL_new failed");
        qshim_conn_free(c);
        return NULL;
    }

    c->conn_ref.get_conn = get_conn_cb;
    c->conn_ref.user_data = c;

    wolfSSL_set_app_data(c->ssl, &c->conn_ref);
    wolfSSL_set_connect_state(c->ssl);
    wolfSSL_set_quic_transport_version(c->ssl, 0x39);

    /* Configure ALPN (wire format: 1-byte length prefix + bytes) */
    const char *alpn = (cfg->alpn && cfg->alpn[0]) ? cfg->alpn : "brook-quic";
    size_t alpn_len = strlen(alpn);
    if (alpn_len > 255) alpn_len = 255;
    uint8_t alpn_wire[256];
    alpn_wire[0] = (uint8_t)alpn_len;
    memcpy(alpn_wire + 1, alpn, alpn_len);
    wolfSSL_set_alpn_protos(c->ssl, alpn_wire, (unsigned int)(alpn_len + 1));

    /* Configure SNI and hostname verification */
    const char *explicit_sni = (cfg->sni && cfg->sni[0]) ? cfg->sni : NULL;
    const char *verify_host = explicit_sni ? explicit_sni : cfg->server_host;
    if (explicit_sni && !is_numeric_host(explicit_sni)) {
        wolfSSL_UseSNI(c->ssl, WOLFSSL_SNI_HOST_NAME, explicit_sni, (unsigned short)strlen(explicit_sni));
    } else if (cfg->server_host && !is_numeric_host(cfg->server_host)) {
        wolfSSL_UseSNI(c->ssl, WOLFSSL_SNI_HOST_NAME, cfg->server_host, (unsigned short)strlen(cfg->server_host));
    } else {
        wolfSSL_UseSNI(c->ssl, WOLFSSL_SNI_HOST_NAME, "localhost", 9);
    }

    if (!cfg->insecure && verify_host && verify_host[0]) {
        if (wolfSSL_check_domain_name(c->ssl, verify_host) != WOLFSSL_SUCCESS) {
            set_err(err_buf, err_cap, "wolfSSL_check_domain_name failed");
            qshim_conn_free(c);
            return NULL;
        }
    }

    ngtcp2_path path;
    path.local.addr = (struct sockaddr *)udp->local_addr;
    path.local.addrlen = (ngtcp2_socklen)udp->local_addrlen;
    path.remote.addr = (struct sockaddr *)udp->remote_addr;
    path.remote.addrlen = (ngtcp2_socklen)udp->remote_addrlen;
    path.user_data = NULL;

    ngtcp2_callbacks callbacks;
    memset(&callbacks, 0, sizeof(callbacks));
    callbacks.client_initial = ngtcp2_crypto_client_initial_cb;
    callbacks.recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb;
    callbacks.encrypt = ngtcp2_crypto_encrypt_cb;
    callbacks.decrypt = ngtcp2_crypto_decrypt_cb;
    callbacks.hp_mask = ngtcp2_crypto_hp_mask_cb;
    callbacks.recv_retry = ngtcp2_crypto_recv_retry_cb;
    callbacks.rand = rand_cb;
    callbacks.update_key = ngtcp2_crypto_update_key_cb;
    callbacks.delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb;
    callbacks.delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb;
    callbacks.version_negotiation = ngtcp2_crypto_version_negotiation_cb;
    callbacks.get_new_connection_id2 = get_new_connection_id_cb;
    callbacks.get_path_challenge_data2 = ngtcp2_crypto_get_path_challenge_data2_cb;
    callbacks.handshake_completed = handshake_completed_cb;
    callbacks.recv_stream_data = recv_stream_data_cb;
    callbacks.acked_stream_data_offset = acked_stream_data_offset_cb;
    callbacks.stream_close = stream_close_cb;
    callbacks.stream_reset = stream_reset_cb;
    callbacks.stream_stop_sending = stream_stop_sending_cb;
    callbacks.extend_max_local_streams_bidi = extend_max_local_streams_bidi_cb;
    callbacks.extend_max_stream_data = extend_max_stream_data_cb;

    ngtcp2_cid dcid, scid;
    dcid.datalen = NGTCP2_MIN_INITIAL_DCIDLEN;
    scid.datalen = 8;
    if (wolfSSL_RAND_bytes(dcid.data, (int)dcid.datalen) != 1 ||
        wolfSSL_RAND_bytes(scid.data, (int)scid.datalen) != 1) {
        set_err(err_buf, err_cap, "failed to generate QUIC CIDs");
        qshim_conn_free(c);
        return NULL;
    }

    ngtcp2_settings settings;
    ngtcp2_settings_default(&settings);
    settings.initial_ts = qshim_now_ns();
    settings.max_tx_udp_payload_size = 1200;
    settings.handshake_timeout = cfg->handshake_timeout_ns ? cfg->handshake_timeout_ns : (10ULL * NGTCP2_SECONDS);
    settings.cc_algo = NGTCP2_CC_ALGO_CUBIC;

    ngtcp2_transport_params params;
    ngtcp2_transport_params_default(&params);
    params.initial_max_streams_bidi = cfg->initial_max_streams_bidi ? cfg->initial_max_streams_bidi : 128;
    params.initial_max_streams_uni = 16;
    params.initial_max_stream_data_bidi_local = cfg->initial_max_stream_data ? cfg->initial_max_stream_data : (4ULL * 1024 * 1024);
    params.initial_max_stream_data_bidi_remote = 256 * 1024;
    params.initial_max_stream_data_uni = 256 * 1024;
    params.initial_max_data = cfg->initial_max_data ? cfg->initial_max_data : (16ULL * 1024 * 1024);
    params.max_idle_timeout = cfg->idle_timeout_ns ? cfg->idle_timeout_ns : (300ULL * NGTCP2_SECONDS);
    /* Explicitly disable QUIC datagrams so ALPN "h3" routes to Raw Brook QUIC on brook-quicserver.go */
    params.max_datagram_frame_size = 0;

    int rv = ngtcp2_conn_client_new(&c->conn, &dcid, &scid, &path,
                                    NGTCP2_PROTO_VER_V1, &callbacks,
                                    &settings, &params, NULL, c);
    if (rv != 0) {
        snprintf(err_buf, err_cap, "ngtcp2_conn_client_new: %s", ngtcp2_strerror(rv));
        qshim_conn_free(c);
        return NULL;
    }

    ngtcp2_conn_set_tls_native_handle(c->conn, c->ssl);
    if (cfg->keepalive_ns > 0) {
        ngtcp2_conn_set_keep_alive_timeout(c->conn, cfg->keepalive_ns);
    }
    return c;
}

void qshim_conn_free(qshim_conn_t *c) {
    if (!c) return;
    if (c->conn) {
        ngtcp2_conn_del(c->conn);
        c->conn = NULL;
    }
    if (c->ssl) {
        wolfSSL_free(c->ssl);
        c->ssl = NULL;
    }
    if (c->ssl_ctx) {
        wolfSSL_CTX_free(c->ssl_ctx);
        c->ssl_ctx = NULL;
    }
    free(c);
}

int qshim_conn_read_pkt(qshim_conn_t *c, const qshim_udp_t *udp,
                        const uint8_t *data, size_t datalen, uint64_t ts) {
    ngtcp2_path path;
    path.local.addr = (struct sockaddr *)udp->local_addr;
    path.local.addrlen = (ngtcp2_socklen)udp->local_addrlen;
    path.remote.addr = (struct sockaddr *)udp->remote_addr;
    path.remote.addrlen = (ngtcp2_socklen)udp->remote_addrlen;
    path.user_data = NULL;

    ngtcp2_pkt_info pi;
    memset(&pi, 0, sizeof(pi));

    int rv = ngtcp2_conn_read_pkt(c->conn, &path, &pi, data, datalen, ts);
    if (rv != 0 && !c->last_error.error_code) {
        if (rv == NGTCP2_ERR_CRYPTO) {
            ngtcp2_ccerr_set_tls_alert(&c->last_error, ngtcp2_conn_get_tls_alert2(c->conn), NULL, 0);
        } else {
            ngtcp2_ccerr_set_liberr(&c->last_error, rv, NULL, 0);
        }
    }
    return rv;
}

int64_t qshim_conn_write_stream(qshim_conn_t *c,
                                uint8_t *pkt_buf, size_t pkt_cap,
                                uint32_t flags, int64_t stream_id,
                                const uint8_t *data, size_t data_len,
                                int64_t *out_wdatalen, uint64_t ts) {
    ngtcp2_path_storage ps;
    ngtcp2_path_storage_zero(&ps);
    ngtcp2_pkt_info pi;
    memset(&pi, 0, sizeof(pi));

    uint32_t nflags = NGTCP2_WRITE_STREAM_FLAG_NONE;
    if (flags & QSHIM_WRITE_FLAG_FIN) nflags |= NGTCP2_WRITE_STREAM_FLAG_FIN;
    if (flags & QSHIM_WRITE_FLAG_MORE) nflags |= NGTCP2_WRITE_STREAM_FLAG_MORE;

    ngtcp2_vec vec;
    vec.base = (uint8_t *)data;
    vec.len = data_len;
    size_t vcnt = (stream_id >= 0 && (data_len > 0 || (flags & QSHIM_WRITE_FLAG_FIN))) ? 1 : 0;

    ngtcp2_ssize wdatalen = 0;
    ngtcp2_ssize rv = ngtcp2_conn_writev_stream(
        c->conn, &ps.path, &pi, pkt_buf, pkt_cap,
        &wdatalen, nflags, stream_id,
        vcnt ? &vec : NULL, vcnt, ts);

    if (out_wdatalen) *out_wdatalen = (int64_t)wdatalen;
    return (int64_t)rv;
}

int qshim_conn_open_bidi_stream(qshim_conn_t *c, int64_t *out_stream_id, void *stream_user_data) {
    return ngtcp2_conn_open_bidi_stream(c->conn, out_stream_id, stream_user_data);
}

void qshim_conn_extend_stream_offset(qshim_conn_t *c, int64_t stream_id, size_t count) {
    if (count == 0) return;
    (void)ngtcp2_conn_extend_max_stream_offset(c->conn, stream_id, count);
    ngtcp2_conn_extend_max_offset(c->conn, count);
}

int qshim_conn_shutdown_stream(qshim_conn_t *c, int64_t stream_id, uint64_t app_error_code) {
    return ngtcp2_conn_shutdown_stream(c->conn, 0, stream_id, app_error_code);
}

int qshim_conn_shutdown_stream_read(qshim_conn_t *c, int64_t stream_id, uint64_t app_error_code) {
    return ngtcp2_conn_shutdown_stream_read(c->conn, 0, stream_id, app_error_code);
}

uint64_t qshim_conn_get_expiry(qshim_conn_t *c) {
    return ngtcp2_conn_get_expiry2(c->conn);
}

int qshim_conn_handle_expiry(qshim_conn_t *c, uint64_t ts) {
    return ngtcp2_conn_handle_expiry(c->conn, ts);
}

int qshim_conn_is_handshake_completed(qshim_conn_t *c) {
    return ngtcp2_conn_get_handshake_completed2(c->conn) ? 1 : 0;
}

int qshim_conn_in_closing_or_draining(qshim_conn_t *c) {
    return (ngtcp2_conn_in_closing_period2(c->conn) ||
            ngtcp2_conn_in_draining_period2(c->conn)) ? 1 : 0;
}

int64_t qshim_conn_write_close(qshim_conn_t *c, uint8_t *pkt_buf, size_t pkt_cap,
                               uint64_t app_error_code, uint64_t ts) {
    if (qshim_conn_in_closing_or_draining(c)) return 0;
    ngtcp2_path_storage ps;
    ngtcp2_path_storage_zero(&ps);
    ngtcp2_pkt_info pi;
    memset(&pi, 0, sizeof(pi));

    ngtcp2_ccerr ccerr;
    ngtcp2_ccerr_default(&ccerr);
    ngtcp2_ccerr_set_application_error(&ccerr, app_error_code, NULL, 0);

    return (int64_t)ngtcp2_conn_write_connection_close(
        c->conn, &ps.path, &pi, pkt_buf, pkt_cap, &ccerr, ts);
}

uint64_t qshim_conn_get_streams_bidi_left(qshim_conn_t *c) {
    return ngtcp2_conn_get_streams_bidi_left(c->conn);
}

size_t qshim_conn_get_max_tx_payload(qshim_conn_t *c) {
    size_t sz = ngtcp2_conn_get_path_max_tx_udp_payload_size(c->conn);
    return sz >= 1200 ? sz : 1200;
}

int qshim_conn_is_write_more(int64_t rv) {
    return rv == NGTCP2_ERR_WRITE_MORE ? 1 : 0;
}

int qshim_conn_is_stream_data_blocked(int64_t rv) {
    return rv == NGTCP2_ERR_STREAM_DATA_BLOCKED ? 1 : 0;
}

const char *qshim_conn_strerror(int err) {
    return ngtcp2_strerror(err);
}
