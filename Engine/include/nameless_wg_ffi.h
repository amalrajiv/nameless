// C interface to Engine/nameless-wg-ffi (Rust, GotaTun 0.11.0 WireGuard state machine).
// Must match src/lib.rs. A tunnel handle is NOT thread-safe: use one serial queue per handle.
#ifndef NAMELESS_WG_FFI_H
#define NAMELESS_WG_FFI_H

#include <stddef.h>
#include <stdint.h>

typedef struct NWGTunnel NWGTunnel;

typedef enum {
    NWGResultKindDone = 0,            // nothing to send or deliver
    NWGResultKindWriteToNetwork = 1,  // out[0..len] is a UDP datagram for the relay
    NWGResultKindWriteToTunnel = 2,   // out[0..len] is a decrypted IP packet
    NWGResultKindError = 3,           // see error: 1 bad argument, 2 buffer too small, 3 protocol
} NWGResultKind;

typedef struct {
    NWGResultKind kind;
    size_t len;
    int32_t error;
} NWGResult;

// Keys are 32 raw bytes. preshared_key may be NULL. keepalive 0 = off. Returns NULL on bad input.
NWGTunnel *_Nullable nwg_tunnel_new(const uint8_t *_Nullable private_key,
                                    const uint8_t *_Nullable peer_public_key,
                                    const uint8_t *_Nullable preshared_key,
                                    uint16_t keepalive);
void nwg_tunnel_free(NWGTunnel *_Nullable tunnel);

NWGResult nwg_tunnel_outgoing(NWGTunnel *_Nullable tunnel, const uint8_t *_Nullable packet, size_t len,
                              uint16_t mtu, uint8_t *_Nullable out, size_t out_cap);
NWGResult nwg_tunnel_incoming(NWGTunnel *_Nullable tunnel, const uint8_t *_Nullable datagram, size_t len,
                              uint16_t mtu, uint8_t *_Nullable out, size_t out_cap);
NWGResult nwg_tunnel_next_queued(NWGTunnel *_Nullable tunnel, uint8_t *_Nullable out, size_t out_cap);
NWGResult nwg_tunnel_tick(NWGTunnel *_Nullable tunnel, uint8_t *_Nullable out, size_t out_cap);
NWGResult nwg_tunnel_force_handshake(NWGTunnel *_Nullable tunnel, uint8_t *_Nullable out, size_t out_cap);
int64_t nwg_tunnel_handshake_age_ms(const NWGTunnel *_Nullable tunnel);
void nwg_tunnel_reset(NWGTunnel *_Nullable tunnel);

// ---- Userspace TCP/IP stack (src/netstack.rs), for the Nameless-only mode. Same threading rule. ----
#include <stdbool.h>

typedef struct NWGStack NWGStack;

enum {
    NWG_TCP_CONNECTING = 0,
    NWG_TCP_OPEN = 1,           // includes data still to be read
    NWG_TCP_PEER_FINISHED = 2,  // the peer sent everything and it has been read
    NWG_TCP_CLOSED = 3,         // refused, reset, timed out, finished on both sides, or unknown id
};

// v4: 4 raw bytes, v6: 16 raw bytes; one may be NULL. seed must be random. NULL on bad input.
NWGStack *_Nullable nwg_stack_new(const uint8_t *_Nullable v4, const uint8_t *_Nullable v6, uint16_t mtu, uint64_t seed);
void nwg_stack_free(NWGStack *_Nullable stack);
bool nwg_stack_input(NWGStack *_Nullable stack, const uint8_t *_Nullable packet, size_t len);
int64_t nwg_stack_poll(NWGStack *_Nullable stack, int64_t now_ms);  // ms until the next call, -1 = only on new work
size_t nwg_stack_output(NWGStack *_Nullable stack, uint8_t *_Nullable out, size_t cap);
uint32_t nwg_stack_tcp_connect(NWGStack *_Nullable stack, const uint8_t *_Nullable ip, size_t ip_len, uint16_t port);
uint32_t nwg_stack_tcp_listen(NWGStack *_Nullable stack, uint16_t port);  // tests only
uint32_t nwg_stack_tcp_state(NWGStack *_Nullable stack, uint32_t id);
size_t nwg_stack_tcp_send(NWGStack *_Nullable stack, uint32_t id, const uint8_t *_Nullable data, size_t len);
size_t nwg_stack_tcp_recv(NWGStack *_Nullable stack, uint32_t id, uint8_t *_Nullable out, size_t cap);
void nwg_stack_tcp_finish(NWGStack *_Nullable stack, uint32_t id);
void nwg_stack_tcp_release(NWGStack *_Nullable stack, uint32_t id, bool reset);
uint32_t nwg_stack_udp_open(NWGStack *_Nullable stack, uint16_t port);  // 0 = a fresh port
bool nwg_stack_udp_send(NWGStack *_Nullable stack, uint32_t id, const uint8_t *_Nullable ip, size_t ip_len,
                        uint16_t port, const uint8_t *_Nullable data, size_t len);
size_t nwg_stack_udp_recv(NWGStack *_Nullable stack, uint32_t id, uint8_t *_Nullable out, size_t cap,
                          uint8_t *_Nullable from_ip, size_t *_Nullable from_ip_len, uint16_t *_Nullable from_port);
void nwg_stack_udp_close(NWGStack *_Nullable stack, uint32_t id);
size_t nwg_stack_socket_count(NWGStack *_Nullable stack);

// ---- Ad and tracker lists to WebKit content rules (src/filters.rs). Any thread. ----
// JSON {"lists": [rule list as text...], "used": n, "skipped": n}, or NULL. Give it back to nwg_filters_free.
uint8_t *_Nullable nwg_filters_convert(const uint8_t *_Nullable text, size_t len, size_t max_rules, size_t *_Nullable out_len);
void nwg_filters_free(uint8_t *_Nullable json, size_t len);

#endif
