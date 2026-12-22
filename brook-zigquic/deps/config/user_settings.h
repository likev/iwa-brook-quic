#ifndef BROOK_WOLFSSL_USER_SETTINGS_H
#define BROOK_WOLFSSL_USER_SETTINGS_H

/* Core TLS 1.3 + QUIC support for ngtcp2_crypto_wolfssl */
#define WOLFSSL_TLS13
#define WOLFSSL_QUIC
#define OPENSSL_EXTRA
#define OPENSSL_ALL
#define HAVE_TLS_EXTENSIONS
#define HAVE_SUPPORTED_CURVES
#define HAVE_SNI
#define HAVE_ALPN
#define HAVE_EXTENDED_MASTER
#define HAVE_SESSION_TICKET
#define HAVE_ENCRYPT_THEN_MAC
#define HAVE_TRUNCATED_HMAC
#define HAVE_MAX_FRAGMENT
#define WOLFSSL_POST_HANDSHAKE_AUTH
#define WOLFSSL_ALT_CERT_CHAINS
#define WOLFSSL_SYS_CA_CERTS

/* Symmetric & Hash algorithms */
#define HAVE_HKDF
#define HAVE_AESGCM
#define GCM_TABLE_4BIT
#define HAVE_AESCCM
#define HAVE_AES_ECB 1
#define WOLFSSL_AES_DIRECT
#define WOLFSSL_AES_COUNTER
#define HAVE_CHACHA
#define HAVE_POLY1305
#define HAVE_ONE_TIME_AUTH
#define WOLFSSL_SHA224
#define WOLFSSL_SHA384
#define WOLFSSL_SHA512
#define WOLFSSL_SHA3

/* Asymmetric algorithms (RSA, ECDSA, X25519, Ed25519, DH) */
#define WC_RSA_PSS
#define WOLFSSL_PSS_LONG_SALT
#define WC_RSA_BLINDING
#define HAVE_ECC
#define ECC_TIMING_RESISTANT
#define ECC_SHAMIR
#define HAVE_CURVE25519
#define HAVE_ED25519
#define HAVE_FFDHE_2048
#define HAVE_FFDHE_3072
#define HAVE_FFDHE_4096
#define HAVE_DH_DEFAULT_PARAMS

/* Portable constant-time SP math (no external assembler needed) */
#define WOLFSSL_SP_MATH_ALL
#define WOLFSSL_SP_INT_NEGATIVE
#ifdef _WIN32
#  define SP_WORD_SIZE 32
#else
#  define SP_WORD_SIZE 64
#  define HAVE___UINT128_T 1
#endif
#define NO_ASM

/* Hashing / encoding helpers needed by X.509 and OPENSSL_EXTRA */
#define WOLFSSL_BASE64_ENCODE
#define KEEP_PEER_CERT
#define KEEP_OUR_CERT
#define WOLFSSL_CERT_EXT
#define WOLFSSL_KEY_GEN

/* Disable legacy / unnecessary protocols */
#define NO_OLD_TLS
#define NO_MD4
#define NO_RC4
#define NO_RABBIT
#define NO_HC128
#define NO_PSK
#define NO_SRP
#define NO_DSA

/* Random & Threading */
#define HAVE_HASHDRBG
#define WC_NO_ASYNC_THREADING

/* Platform specifics */
#ifdef _WIN32
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  define WOLFSSL_USE_WIN32_THREAD
#  define HAVE_WINSOCK2
#else
#  define HAVE_PTHREAD
#  define HAVE_SYS_TIME_H 1
#  define HAVE_GETTIMEOFDAY 1
#  define _POSIX_C_SOURCE 200809L
#  include <sys/time.h>
#endif

/* Avoid needing unistd/sys/ioctl quirks when only using QUIC sans-IO */
#define WOLFSSL_IGNORE_FILE_WARN

#endif /* BROOK_WOLFSSL_USER_SETTINGS_H */
