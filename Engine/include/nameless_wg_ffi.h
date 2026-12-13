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

#endif
