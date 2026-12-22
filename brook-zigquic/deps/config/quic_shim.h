#ifndef BROOK_QUIC_SHIM_H
#define BROOK_QUIC_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define QSHIM_POLL_UDP  1
#define QSHIM_POLL_WAKE 2

#define QSHIM_WRITE_FLAG_NONE 0u
#define QSHIM_WRITE_FLAG_FIN  1u
#define QSHIM_WRITE_FLAG_MORE 2u

typedef struct qshim_udp_s {
    intptr_t sock;
    intptr_t wake_sock;
    uint8_t local_addr[128];
    uint32_t local_addrlen;
    uint8_t remote_addr[128];
    uint32_t remote_addrlen;
    int family;
} qshim_udp_t;

typedef struct qshim_conn_config_s {
    const char *server_host;
    const char *sni;           /* optional, NULL or "" falls back to server_host */
    const char *alpn;          /* e.g. "brook-quic", "brook", "h3" */
    const char *ca_path;       /* optional PEM CA file path, NULL or "" for system CAs */
    int insecure;              /* non-zero skips TLS certificate verification */
    uint64_t handshake_timeout_ns;
    uint64_t idle_timeout_ns;
    uint64_t keepalive_ns;
    uint64_t initial_max_stream_data;
    uint64_t initial_max_data;
    uint64_t initial_max_streams_bidi;
} qshim_conn_config_t;

typedef struct qshim_callbacks_s {
    void (*on_handshake_completed)(void *user_ctx);
    void (*on_recv_stream_data)(void *user_ctx, int64_t stream_id,
                                const uint8_t *data, size_t datalen, int fin);
    void (*on_acked_stream_data_offset)(void *user_ctx, int64_t stream_id,
                                        uint64_t offset, uint64_t datalen);
    void (*on_stream_close)(void *user_ctx, int64_t stream_id, uint64_t app_error_code);
    void (*on_stream_reset)(void *user_ctx, int64_t stream_id, uint64_t app_error_code);
    void (*on_stream_stop_sending)(void *user_ctx, int64_t stream_id, uint64_t app_error_code);
    void (*on_extend_max_streams_bidi)(void *user_ctx, uint64_t max_streams);
    void (*on_extend_max_stream_data)(void *user_ctx, int64_t stream_id, uint64_t max_data);
} qshim_callbacks_t;

typedef struct qshim_conn_s qshim_conn_t;

/* Global one-time init for Winsock + wolfSSL + ngtcp2_crypto_wolfssl */
int qshim_global_init(void);

/* Monotonic clock in nanoseconds */
uint64_t qshim_now_ns(void);

/* Cross-platform UDP + wakeup socket */
int qshim_udp_open(const char *host, uint16_t port, qshim_udp_t *out,
                   char *err_buf, size_t err_cap);
void qshim_udp_close(qshim_udp_t *udp);
void qshim_udp_wake(qshim_udp_t *udp);
int qshim_udp_poll(qshim_udp_t *udp, int timeout_ms);
/* Returns >0 bytes received, 0 if would-block, -1 on error */
int qshim_udp_recv(qshim_udp_t *udp, uint8_t *buf, size_t cap);
/* Returns >0 bytes sent, 0 if would-block, -1 on error */
int qshim_udp_send(qshim_udp_t *udp, const uint8_t *buf, size_t len);

/* ngtcp2 + wolfSSL QUIC connection wrapper */
qshim_conn_t *qshim_conn_new(const qshim_conn_config_t *cfg,
                             const qshim_udp_t *udp,
                             const qshim_callbacks_t *cbs,
                             void *user_ctx,
                             char *err_buf, size_t err_cap);
void qshim_conn_free(qshim_conn_t *c);

int qshim_conn_read_pkt(qshim_conn_t *c, const qshim_udp_t *udp,
                        const uint8_t *data, size_t datalen, uint64_t ts);

/* Returns >0 packet len, 0 nothing to write, -1000 for ERR_WRITE_MORE, <0 ngtcp2 err */
int64_t qshim_conn_write_stream(qshim_conn_t *c,
                                uint8_t *pkt_buf, size_t pkt_cap,
                                uint32_t flags, int64_t stream_id,
                                const uint8_t *data, size_t data_len,
                                int64_t *out_wdatalen, uint64_t ts);

int qshim_conn_open_bidi_stream(qshim_conn_t *c, int64_t *out_stream_id, void *stream_user_data);
void qshim_conn_extend_stream_offset(qshim_conn_t *c, int64_t stream_id, size_t count);
int qshim_conn_shutdown_stream(qshim_conn_t *c, int64_t stream_id, uint64_t app_error_code);
int qshim_conn_shutdown_stream_read(qshim_conn_t *c, int64_t stream_id, uint64_t app_error_code);

uint64_t qshim_conn_get_expiry(qshim_conn_t *c);
int qshim_conn_handle_expiry(qshim_conn_t *c, uint64_t ts);
int qshim_conn_is_handshake_completed(qshim_conn_t *c);
int qshim_conn_in_closing_or_draining(qshim_conn_t *c);
int64_t qshim_conn_write_close(qshim_conn_t *c, uint8_t *pkt_buf, size_t pkt_cap,
                               uint64_t app_error_code, uint64_t ts);
uint64_t qshim_conn_get_streams_bidi_left(qshim_conn_t *c);
size_t qshim_conn_get_max_tx_payload(qshim_conn_t *c);
int qshim_conn_is_write_more(int64_t rv);
int qshim_conn_is_stream_data_blocked(int64_t rv);
const char *qshim_conn_strerror(int err);

#ifdef __cplusplus
}
#endif

#endif /* BROOK_QUIC_SHIM_H */
