//! C-ABI bridge between the Nameless packet-tunnel provider (Swift) and GotaTun's WireGuard
//! state machine (`gotatun_noise::Tunn`).
//!
//! Design: Swift owns all I/O (the UDP socket to the relay and `NEPacketFlow`); this library only
//! encrypts, decrypts and runs WireGuard timers. No sockets, threads or files are created here.
//!
//! Threading: a tunnel handle is not thread-safe. Swift must call every function for one handle
//! from a single serial queue.
//!
//! Safety: every pointer is checked for null; lengths are bounded by the caller-supplied
//! capacities. A panic ends the process rather than unwinding into Swift: Rust aborts when one
//! reaches an `extern "C"` function. Only `filters` catches its own.

mod filters;
mod netstack;

use std::collections::VecDeque;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4};
use std::sync::Arc;

use bytes::BytesMut;
use gotatun_crypto::x25519::{PublicKey, StaticSecret};
use gotatun_noise::index_table::IndexTable;
use gotatun_noise::rate_limiter::RateLimiter;
use gotatun_noise::{PresharedKey, Tunn, TunnResult};
use gotatun_packet::{Packet, WgKind};

/// Handshake-initiation rate limit, matching GotaTun's device default.
const HANDSHAKE_RATE_LIMIT: u64 = 100;

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NWGResultKind {
    /// Nothing to send or deliver.
    Done = 0,
    /// `out[..len]` is a UDP datagram for the relay.
    WriteToNetwork = 1,
    /// `out[..len]` is a decrypted IP packet for the tunnel interface.
    WriteToTunnel = 2,
    /// See `error`.
    Error = 3,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct NWGResult {
    pub kind: NWGResultKind,
    pub len: usize,
    /// 0 unless `kind == Error`. 1 = invalid argument, 2 = output buffer too small,
    /// 3 = WireGuard protocol error (bad packet, decryption failure, expired session...).
    pub error: i32,
}

impl NWGResult {
    const DONE: NWGResult = NWGResult { kind: NWGResultKind::Done, len: 0, error: 0 };
    fn error(code: i32) -> Self {
        NWGResult { kind: NWGResultKind::Error, len: 0, error: code }
    }
}

pub struct NWGTunnel {
    tunn: Tunn,
    rate_limiter: Arc<RateLimiter>,
    /// Packets that were queued during a handshake, drained by `nwg_tunnel_next_queued`.
    pending: VecDeque<Vec<u8>>,
}

fn key(ptr: *const u8) -> Option<[u8; 32]> {
    if ptr.is_null() {
        return None;
    }
    let mut k = [0u8; 32];
    // SAFETY: the caller guarantees `ptr` points at 32 readable bytes.
    unsafe { std::ptr::copy_nonoverlapping(ptr, k.as_mut_ptr(), 32) };
    Some(k)
}

fn copy_out(bytes: &[u8], out: *mut u8, cap: usize, kind: NWGResultKind) -> NWGResult {
    if out.is_null() {
        return NWGResult::error(1);
    }
    if bytes.len() > cap {
        return NWGResult::error(2);
    }
    // SAFETY: `out` has room for `cap` bytes and `bytes.len() <= cap`.
    unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()) };
    NWGResult { kind, len: bytes.len(), error: 0 }
}

fn packet_from(ptr: *const u8, len: usize) -> Option<Packet> {
    if ptr.is_null() || len == 0 {
        return None;
    }
    // SAFETY: the caller guarantees `ptr` points at `len` readable bytes.
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    Some(Packet::from_bytes(BytesMut::from(slice)))
}

fn wg_bytes(kind: WgKind) -> Vec<u8> {
    let packet: Packet = kind.into();
    packet.as_ref().to_vec()
}

/// Creates a tunnel. Returns null on invalid keys. `psk` may be null. `keepalive` 0 = off.
/// The key bytes are copied; the caller should wipe its own copies afterwards.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_new(
    private_key: *const u8,
    peer_public_key: *const u8,
    preshared_key: *const u8,
    keepalive: u16,
) -> *mut NWGTunnel {
    let (Some(private), Some(peer)) = (key(private_key), key(peer_public_key)) else {
        return std::ptr::null_mut();
    };
    let static_private = StaticSecret::from(private);
    let static_public = PublicKey::from(&static_private);
    let psk = key(preshared_key).map(PresharedKey::new);
    let rate_limiter = Arc::new(RateLimiter::new(&static_public, HANDSHAKE_RATE_LIMIT));
    let tunn = Tunn::new(
        static_private,
        PublicKey::from(peer),
        psk,
        if keepalive == 0 { None } else { Some(keepalive) },
        IndexTable::from_os_rng(),
        rate_limiter.clone(),
    );
    Box::into_raw(Box::new(NWGTunnel { tunn, rate_limiter, pending: VecDeque::new() }))
}

/// Destroys a tunnel created by `nwg_tunnel_new`. Null is ignored.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_free(tunnel: *mut NWGTunnel) {
    if !tunnel.is_null() {
        // SAFETY: `tunnel` came from `Box::into_raw` in `nwg_tunnel_new` and is freed once.
        drop(unsafe { Box::from_raw(tunnel) });
    }
}

fn with<'a>(tunnel: *mut NWGTunnel) -> Option<&'a mut NWGTunnel> {
    // SAFETY: non-null handles come from `nwg_tunnel_new`; Swift serialises access.
    unsafe { tunnel.as_mut() }
}

/// Encrypts one IP packet read from the tunnel interface.
/// Returns `WriteToNetwork` (data or a handshake initiation) or `Done` if the packet was queued
/// behind a handshake already in progress.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_outgoing(
    tunnel: *mut NWGTunnel,
    packet: *const u8,
    len: usize,
    mtu: u16,
    out: *mut u8,
    out_cap: usize,
) -> NWGResult {
    let (Some(t), Some(packet)) = (with(tunnel), packet_from(packet, len)) else {
        return NWGResult::error(1);
    };
    match t.tunn.handle_outgoing_packet(packet, || mtu) {
        Some(kind) => copy_out(&wg_bytes(kind), out, out_cap, NWGResultKind::WriteToNetwork),
        None => NWGResult::DONE,
    }
}

/// Processes one UDP datagram received from the relay.
/// `WriteToNetwork` means a reply must be sent; afterwards call `nwg_tunnel_next_queued` until it
/// returns `Done` to flush packets queued during the handshake. `WriteToTunnel` is a decrypted
/// IP packet. Keepalives return `Done`.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_incoming(
    tunnel: *mut NWGTunnel,
    datagram: *const u8,
    len: usize,
    mtu: u16,
    out: *mut u8,
    out_cap: usize,
) -> NWGResult {
    let (Some(t), Some(packet)) = (with(tunnel), packet_from(datagram, len)) else {
        return NWGResult::error(1);
    };
    // The address only matters for cookie replies under load; a client has a single relay.
    let unspecified = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0));
    let parsed = match t.rate_limiter.verify_packet(unspecified, packet) {
        Ok(kind) => kind,
        Err(TunnResult::WriteToNetwork(reply)) => {
            return copy_out(&wg_bytes(reply), out, out_cap, NWGResultKind::WriteToNetwork);
        }
        Err(_) => return NWGResult::error(3),
    };
    match t.tunn.handle_incoming_packet(parsed) {
        TunnResult::Done => NWGResult::DONE,
        TunnResult::Err(_) => NWGResult::error(3),
        TunnResult::WriteToNetwork(reply) => {
            let queued: Vec<Vec<u8>> = t.tunn.get_queued_packets(|| mtu).map(wg_bytes).collect();
            t.pending.extend(queued);
            copy_out(&wg_bytes(reply), out, out_cap, NWGResultKind::WriteToNetwork)
        }
        TunnResult::WriteToTunnel(packet) => {
            if packet.is_empty() {
                NWGResult::DONE // keepalive
            } else {
                copy_out(packet.as_ref(), out, out_cap, NWGResultKind::WriteToTunnel)
            }
        }
    }
}

/// Returns the next packet queued during a handshake (`WriteToNetwork`), or `Done` when empty.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_next_queued(tunnel: *mut NWGTunnel, out: *mut u8, out_cap: usize) -> NWGResult {
    let Some(t) = with(tunnel) else { return NWGResult::error(1) };
    match t.pending.pop_front() {
        Some(bytes) => {
            let result = copy_out(&bytes, out, out_cap, NWGResultKind::WriteToNetwork);
            if result.kind == NWGResultKind::Error {
                t.pending.push_front(bytes);
            }
            result
        }
        None => NWGResult::DONE,
    }
}

/// Runs WireGuard timers. Call every 100–250 ms. May return a keepalive or handshake to send.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_tick(tunnel: *mut NWGTunnel, out: *mut u8, out_cap: usize) -> NWGResult {
    let Some(t) = with(tunnel) else { return NWGResult::error(1) };
    match t.tunn.update_timers() {
        Ok(Some(kind)) => copy_out(&wg_bytes(kind), out, out_cap, NWGResultKind::WriteToNetwork),
        Ok(None) => NWGResult::DONE,
        Err(_) => NWGResult::error(3),
    }
}

/// Returns a handshake initiation to send now (`WriteToNetwork`), or `Done` if one is already in
/// flight. Used at start-up so the provider can prove the tunnel works before applying network
/// settings (spec §8.4: do not call setTunnelNetworkSettings until packets can be forwarded).
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_force_handshake(tunnel: *mut NWGTunnel, out: *mut u8, out_cap: usize) -> NWGResult {
    let Some(t) = with(tunnel) else { return NWGResult::error(1) };
    match t.tunn.format_handshake_initiation(false) {
        Some(init) => copy_out(&wg_bytes(init.into()), out, out_cap, NWGResultKind::WriteToNetwork),
        None => NWGResult::DONE,
    }
}

/// Milliseconds since the last completed handshake, or -1 if no session exists (NET-02 (c)).
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_handshake_age_ms(tunnel: *const NWGTunnel) -> i64 {
    // SAFETY: as `with`, read-only.
    let Some(t) = (unsafe { tunnel.as_ref() }) else { return -1 };
    t.tunn.time_since_last_handshake().map_or(-1, |d| d.as_millis().min(i64::MAX as u128) as i64)
}

/// Drops all sessions (e.g. after wake); the next packet starts a new handshake.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_tunnel_reset(tunnel: *mut NWGTunnel) {
    if let Some(t) = with(tunnel) {
        t.tunn.reset();
        t.pending.clear();
    }
}

#[cfg(test)]
mod tests;
