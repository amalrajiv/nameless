//! Two bridges handshake with each other entirely through the C ABI, then carry IP packets.
use super::*;
use gotatun_crypto::x25519::{PublicKey, StaticSecret};

fn keypair() -> ([u8; 32], [u8; 32]) {
    let mut seed = [0u8; 32];
    for (i, b) in seed.iter_mut().enumerate() {
        *b = (i as u8).wrapping_mul(37).wrapping_add(std::process::id() as u8) | 1;
    }
    // Different per call: mix in a counter.
    static COUNTER: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(1);
    seed[0] ^= COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let secret = StaticSecret::from(seed);
    (seed, PublicKey::from(&secret).to_bytes())
}

/// Minimal IPv4/UDP packet: 20-byte header + 8-byte UDP header + payload.
fn ipv4_packet(payload: &[u8]) -> Vec<u8> {
    let total = 28 + payload.len();
    let mut p = vec![0u8; total];
    p[0] = 0x45;
    p[2..4].copy_from_slice(&(total as u16).to_be_bytes());
    p[8] = 64;
    p[9] = 17; // UDP
    p[12..16].copy_from_slice(&[10, 64, 0, 2]);
    p[16..20].copy_from_slice(&[10, 64, 0, 1]);
    p[20..22].copy_from_slice(&5000u16.to_be_bytes());
    p[22..24].copy_from_slice(&53u16.to_be_bytes());
    p[24..26].copy_from_slice(&((8 + payload.len()) as u16).to_be_bytes());
    p[28..].copy_from_slice(payload);
    p
}

struct Side(*mut NWGTunnel);
impl Drop for Side {
    fn drop(&mut self) { nwg_tunnel_free(self.0) }
}

const MTU: u16 = 1280;
const CAP: usize = 2048;

#[test]
fn rejects_null_keys() {
    let (k, p) = keypair();
    assert!(nwg_tunnel_new(std::ptr::null(), p.as_ptr(), std::ptr::null(), 0).is_null());
    assert!(nwg_tunnel_new(k.as_ptr(), std::ptr::null(), std::ptr::null(), 0).is_null());
}

#[test]
fn null_handle_and_buffers_are_errors_not_crashes() {
    let mut out = [0u8; CAP];
    let r = nwg_tunnel_outgoing(std::ptr::null_mut(), [1u8].as_ptr(), 1, MTU, out.as_mut_ptr(), CAP);
    assert_eq!(r.kind, NWGResultKind::Error);
    assert_eq!(nwg_tunnel_handshake_age_ms(std::ptr::null()), -1);
    nwg_tunnel_free(std::ptr::null_mut());
}

#[test]
fn handshake_then_data_both_ways() {
    let (a_priv, a_pub) = keypair();
    let (b_priv, b_pub) = keypair();
    let a = Side(nwg_tunnel_new(a_priv.as_ptr(), b_pub.as_ptr(), std::ptr::null(), 0));
    let b = Side(nwg_tunnel_new(b_priv.as_ptr(), a_pub.as_ptr(), std::ptr::null(), 0));
    assert!(!a.0.is_null() && !b.0.is_null());
    assert_eq!(nwg_tunnel_handshake_age_ms(a.0), -1, "no session yet");

    let mut buf = [0u8; CAP];
    let mut reply = [0u8; CAP];
    let first = ipv4_packet(b"hello through the tunnel");

    // A has no session: its first packet triggers a handshake initiation and is queued.
    let r = nwg_tunnel_outgoing(a.0, first.as_ptr(), first.len(), MTU, buf.as_mut_ptr(), CAP);
    assert_eq!(r.kind, NWGResultKind::WriteToNetwork, "handshake initiation");
    let init_len = r.len;

    // B answers with a handshake response.
    let r = nwg_tunnel_incoming(b.0, buf.as_ptr(), init_len, MTU, reply.as_mut_ptr(), CAP);
    assert_eq!(r.kind, NWGResultKind::WriteToNetwork, "handshake response");
    let resp_len = r.len;

    // A completes the handshake and flushes the queued packet.
    let r = nwg_tunnel_incoming(a.0, reply.as_ptr(), resp_len, MTU, buf.as_mut_ptr(), CAP);
    let mut to_b: Vec<Vec<u8>> = Vec::new();
    if r.kind == NWGResultKind::WriteToNetwork {
        to_b.push(buf[..r.len].to_vec());
    } else {
        assert_eq!(r.kind, NWGResultKind::Done);
    }
    loop {
        let q = nwg_tunnel_next_queued(a.0, buf.as_mut_ptr(), CAP);
        if q.kind == NWGResultKind::Done { break; }
        assert_eq!(q.kind, NWGResultKind::WriteToNetwork);
        to_b.push(buf[..q.len].to_vec());
    }
    assert!(nwg_tunnel_handshake_age_ms(a.0) >= 0, "A has a session");

    // B decrypts what A sent; the queued first packet must arrive intact.
    let mut delivered = Vec::new();
    for datagram in &to_b {
        let r = nwg_tunnel_incoming(b.0, datagram.as_ptr(), datagram.len(), MTU, reply.as_mut_ptr(), CAP);
        if r.kind == NWGResultKind::WriteToTunnel {
            delivered.push(reply[..r.len].to_vec());
        }
    }
    assert!(delivered.iter().any(|p| p.starts_with(&first)), "queued packet delivered to B");

    // Now B -> A with an established session.
    let back = ipv4_packet(b"and back again");
    let r = nwg_tunnel_outgoing(b.0, back.as_ptr(), back.len(), MTU, buf.as_mut_ptr(), CAP);
    assert_eq!(r.kind, NWGResultKind::WriteToNetwork);
    let r = nwg_tunnel_incoming(a.0, buf.as_ptr(), r.len, MTU, reply.as_mut_ptr(), CAP);
    assert_eq!(r.kind, NWGResultKind::WriteToTunnel);
    assert!(reply[..r.len].starts_with(&back));
}

/// Runs a full handshake between two fresh sides and returns them.
fn established() -> (Side, Side) {
    let (a_priv, a_pub) = keypair();
    let (b_priv, b_pub) = keypair();
    let a = Side(nwg_tunnel_new(a_priv.as_ptr(), b_pub.as_ptr(), std::ptr::null(), 0));
    let b = Side(nwg_tunnel_new(b_priv.as_ptr(), a_pub.as_ptr(), std::ptr::null(), 0));
    let mut buf = [0u8; CAP];
    let mut reply = [0u8; CAP];
    let p = ipv4_packet(b"setup");
    let init = nwg_tunnel_outgoing(a.0, p.as_ptr(), p.len(), MTU, buf.as_mut_ptr(), CAP);
    let resp = nwg_tunnel_incoming(b.0, buf.as_ptr(), init.len, MTU, reply.as_mut_ptr(), CAP);
    nwg_tunnel_incoming(a.0, reply.as_ptr(), resp.len, MTU, buf.as_mut_ptr(), CAP);
    while nwg_tunnel_next_queued(a.0, buf.as_mut_ptr(), CAP).kind != NWGResultKind::Done {}
    assert!(nwg_tunnel_handshake_age_ms(a.0) >= 0);
    (a, b)
}

#[test]
fn tampered_data_packet_is_rejected() {
    let (a, b) = established();
    let mut buf = [0u8; CAP];
    let mut out = [0u8; CAP];
    let p = ipv4_packet(b"integrity matters");
    let r = nwg_tunnel_outgoing(a.0, p.as_ptr(), p.len(), MTU, buf.as_mut_ptr(), CAP);
    assert_eq!(r.kind, NWGResultKind::WriteToNetwork);
    buf[r.len - 1] ^= 0xFF; // corrupt the Poly1305 tag
    let r = nwg_tunnel_incoming(b.0, buf.as_ptr(), r.len, MTU, out.as_mut_ptr(), CAP);
    assert_eq!(r.kind, NWGResultKind::Error, "tampered ciphertext must not decrypt");
}

#[test]
fn replayed_data_packet_is_rejected() {
    let (a, b) = established();
    let mut buf = [0u8; CAP];
    let mut out = [0u8; CAP];
    let p = ipv4_packet(b"once only");
    let r = nwg_tunnel_outgoing(a.0, p.as_ptr(), p.len(), MTU, buf.as_mut_ptr(), CAP);
    let len = r.len;
    let first = nwg_tunnel_incoming(b.0, buf.as_ptr(), len, MTU, out.as_mut_ptr(), CAP);
    assert_eq!(first.kind, NWGResultKind::WriteToTunnel);
    let replay = nwg_tunnel_incoming(b.0, buf.as_ptr(), len, MTU, out.as_mut_ptr(), CAP);
    assert_eq!(replay.kind, NWGResultKind::Error, "replayed counter must be rejected");
}

#[test]
fn reset_drops_the_session() {
    let (a, _b) = established();
    nwg_tunnel_reset(a.0);
    assert_eq!(nwg_tunnel_handshake_age_ms(a.0), -1);
}

#[test]
fn wrong_peer_key_never_completes_a_handshake() {
    let (a_priv, _a_pub) = keypair();
    let (b_priv, b_pub) = keypair();
    let (_, stranger_pub) = keypair();
    // B expects a stranger, not A.
    let a = Side(nwg_tunnel_new(a_priv.as_ptr(), b_pub.as_ptr(), std::ptr::null(), 0));
    let b = Side(nwg_tunnel_new(b_priv.as_ptr(), stranger_pub.as_ptr(), std::ptr::null(), 0));
    let mut buf = [0u8; CAP];
    let mut out = [0u8; CAP];
    let p = ipv4_packet(b"x");
    let r = nwg_tunnel_outgoing(a.0, p.as_ptr(), p.len(), MTU, buf.as_mut_ptr(), CAP);
    let r = nwg_tunnel_incoming(b.0, buf.as_ptr(), r.len, MTU, out.as_mut_ptr(), CAP);
    assert_ne!(r.kind, NWGResultKind::WriteToNetwork, "B must not answer an unknown peer");
    assert_eq!(nwg_tunnel_handshake_age_ms(b.0), -1);
}

#[test]
fn output_buffer_too_small_is_reported() {
    let (a_priv, _) = keypair();
    let (_, b_pub) = keypair();
    let a = Side(nwg_tunnel_new(a_priv.as_ptr(), b_pub.as_ptr(), std::ptr::null(), 0));
    let mut tiny = [0u8; 8];
    let p = ipv4_packet(b"x");
    let r = nwg_tunnel_outgoing(a.0, p.as_ptr(), p.len(), MTU, tiny.as_mut_ptr(), tiny.len());
    assert_eq!((r.kind, r.error), (NWGResultKind::Error, 2));
}

#[test]
fn forced_handshake_completes_without_traffic() {
    let (a_priv, a_pub) = keypair();
    let (b_priv, b_pub) = keypair();
    let a = Side(nwg_tunnel_new(a_priv.as_ptr(), b_pub.as_ptr(), std::ptr::null(), 25));
    let b = Side(nwg_tunnel_new(b_priv.as_ptr(), a_pub.as_ptr(), std::ptr::null(), 0));
    let mut buf = [0u8; CAP];
    let mut reply = [0u8; CAP];
    let init = nwg_tunnel_force_handshake(a.0, buf.as_mut_ptr(), CAP);
    assert_eq!(init.kind, NWGResultKind::WriteToNetwork);
    let resp = nwg_tunnel_incoming(b.0, buf.as_ptr(), init.len, MTU, reply.as_mut_ptr(), CAP);
    assert_eq!(resp.kind, NWGResultKind::WriteToNetwork);
    nwg_tunnel_incoming(a.0, reply.as_ptr(), resp.len, MTU, buf.as_mut_ptr(), CAP);
    assert!(nwg_tunnel_handshake_age_ms(a.0) >= 0, "session established with no user traffic");
}
