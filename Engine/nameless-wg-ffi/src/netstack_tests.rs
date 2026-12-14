//! Two stacks talk to each other through the C ABI, over a link the test controls.
use super::*;

struct Net { a: *mut NWGStack, b: *mut NWGStack, now: i64, drop_every: usize, carried: usize }

const A: [u8; 4] = [10, 64, 0, 2];
const B: [u8; 4] = [93, 184, 215, 14];
const A6: [u8; 16] = [0xfc, 0, 0xbb, 0xbb, 0xbb, 0xbb, 0xbb, 1, 0, 0, 0, 0, 0, 0, 0, 2];
const B6: [u8; 16] = [0x26, 6, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];

impl Net {
    fn new() -> Net {
        let a = nwg_stack_new(A.as_ptr(), A6.as_ptr(), 1280, 0x1234_5678_9abc_def0);
        let b = nwg_stack_new(B.as_ptr(), B6.as_ptr(), 1280, 0x0fed_cba9_8765_4321);
        assert!(!a.is_null() && !b.is_null());
        Net { a, b, now: 0, drop_every: 0, carried: 0 }
    }
    fn carry(&mut self, from: *mut NWGStack, to: *mut NWGStack) {
        let mut buf = [0u8; 2000];
        loop {
            let n = nwg_stack_output(from, buf.as_mut_ptr(), buf.len());
            if n == 0 { return; }
            assert!(n <= 1280, "packet larger than the MTU");
            self.carried += 1;
            if self.drop_every != 0 && self.carried % self.drop_every == 0 { continue; }
            nwg_stack_input(to, buf.as_ptr(), n);
        }
    }
    fn step(&mut self) {
        self.now += 5;
        nwg_stack_poll(self.a, self.now);
        self.carry(self.a, self.b);
        nwg_stack_poll(self.b, self.now);
        self.carry(self.b, self.a);
    }
    fn run(&mut self, steps: usize) { for _ in 0..steps { self.step(); } }
}

impl Drop for Net {
    fn drop(&mut self) { nwg_stack_free(self.a); nwg_stack_free(self.b); }
}

/// Sends `total` patterned bytes A -> B and checks every one arrives in order.
fn transfer(net: &mut Net, client: u32, server: u32, total: usize, max_steps: usize) {
    let data: Vec<u8> = (0..total).map(|i| (i * 31 % 251) as u8).collect();
    let (mut sent, mut got) = (0, Vec::with_capacity(total));
    let mut buf = vec![0u8; 65536];
    for _ in 0..max_steps {
        if sent < total { sent += nwg_stack_tcp_send(net.a, client, data[sent..].as_ptr(), total - sent); }
        net.step();
        loop {
            let n = nwg_stack_tcp_recv(net.b, server, buf.as_mut_ptr(), buf.len());
            if n == 0 { break; }
            got.extend_from_slice(&buf[..n]);
        }
        if got.len() == total { break; }
    }
    assert_eq!(got.len(), total, "all bytes must arrive");
    assert!(got == data, "bytes must arrive in order and unchanged");
}

fn connected(net: &mut Net, ip: &[u8]) -> (u32, u32) {
    let server = nwg_stack_tcp_listen(net.b, 443);
    let client = nwg_stack_tcp_connect(net.a, ip.as_ptr(), ip.len(), 443);
    assert!(server != 0 && client != 0);
    assert_eq!(nwg_stack_tcp_state(net.a, client), NWG_TCP_CONNECTING);
    net.run(5);
    assert_eq!(nwg_stack_tcp_state(net.a, client), NWG_TCP_OPEN);
    (client, server)
}

#[test]
fn bad_arguments_are_errors_not_crashes() {
    assert!(nwg_stack_new(std::ptr::null(), std::ptr::null(), 1280, 1).is_null());
    assert!(nwg_stack_new(A.as_ptr(), std::ptr::null(), 500, 1).is_null());
    let null = std::ptr::null_mut();
    assert_eq!(nwg_stack_poll(null, 1), -1);
    assert_eq!(nwg_stack_tcp_state(null, 1), NWG_TCP_CLOSED);
    assert!(!nwg_stack_input(null, A.as_ptr(), 4));
    nwg_stack_free(null);
    let s = nwg_stack_new(A.as_ptr(), std::ptr::null(), 1280, 1);
    assert_eq!(nwg_stack_tcp_connect(s, B6.as_ptr(), 16, 443), 0, "no IPv6 address: no IPv6 connection");
    assert_eq!(nwg_stack_tcp_connect(s, B.as_ptr(), 5, 443), 0);
    // Garbage from the tunnel must be ignored.
    for len in 1..80usize { let junk = vec![0x45u8; len]; nwg_stack_input(s, junk.as_ptr(), len); }
    nwg_stack_poll(s, 1);
    nwg_stack_free(s);
}

#[test]
fn tcp_carries_data_over_ipv4_and_ipv6() {
    for ip in [&B[..], &B6[..]] {
        let mut net = Net::new();
        let (client, server) = connected(&mut net, ip);
        transfer(&mut net, client, server, 3_000_000, 20_000);
    }
}

#[test]
fn tcp_survives_packet_loss() {
    let mut net = Net::new();
    let (client, server) = connected(&mut net, &B);
    net.drop_every = 37;
    transfer(&mut net, client, server, 400_000, 60_000);
}

#[test]
fn half_close_still_delivers_the_answer() {
    let mut net = Net::new();
    let (client, server) = connected(&mut net, &B);
    assert_eq!(nwg_stack_tcp_send(net.a, client, b"GET".as_ptr(), 3), 3);
    nwg_stack_tcp_finish(net.a, client);
    net.run(5);
    let mut buf = [0u8; 16];
    assert_eq!(nwg_stack_tcp_state(net.b, server), NWG_TCP_OPEN, "unread data comes before the end");
    assert_eq!(nwg_stack_tcp_recv(net.b, server, buf.as_mut_ptr(), 16), 3);
    assert_eq!(nwg_stack_tcp_state(net.b, server), NWG_TCP_PEER_FINISHED);
    assert_eq!(nwg_stack_tcp_send(net.b, server, b"answer".as_ptr(), 6), 6);
    nwg_stack_tcp_finish(net.b, server);
    net.run(5);
    assert_eq!(nwg_stack_tcp_recv(net.a, client, buf.as_mut_ptr(), 16), 6);
    assert_eq!(nwg_stack_tcp_state(net.a, client), NWG_TCP_CLOSED);
}

#[test]
fn refused_and_unanswered_connections_end() {
    let mut net = Net::new();
    let refused = nwg_stack_tcp_connect(net.a, B.as_ptr(), 4, 81);
    net.run(5);
    assert_eq!(nwg_stack_tcp_state(net.a, refused), NWG_TCP_CLOSED);
    net.drop_every = 1; // nothing gets through
    let silent = nwg_stack_tcp_connect(net.a, B.as_ptr(), 4, 443);
    net.run(7000);
    assert_eq!(nwg_stack_tcp_state(net.a, silent), NWG_TCP_CLOSED);
}

#[test]
fn released_connections_do_not_pile_up() {
    let mut net = Net::new();
    for reset in [false, true] {
        let (client, server) = connected(&mut net, &B);
        nwg_stack_tcp_send(net.a, client, b"bye".as_ptr(), 3);
        nwg_stack_tcp_release(net.a, client, reset);
        assert_eq!(nwg_stack_tcp_state(net.a, client), NWG_TCP_CLOSED, "the id is gone at once");
        net.run(5);
        if !reset {
            let mut buf = [0u8; 8];
            assert_eq!(nwg_stack_tcp_recv(net.b, server, buf.as_mut_ptr(), 8), 3, "queued data still arrives");
        }
        nwg_stack_tcp_release(net.b, server, false);
        net.run(4000);
        assert_eq!(nwg_stack_socket_count(net.a), 0);
        assert_eq!(nwg_stack_socket_count(net.b), 0);
    }
}

#[test]
fn udp_both_ways() {
    let mut net = Net::new();
    let server = nwg_stack_udp_open(net.b, 53);
    let client = nwg_stack_udp_open(net.a, 0);
    assert!(nwg_stack_udp_send(net.a, client, B.as_ptr(), 4, 53, b"question".as_ptr(), 8));
    net.run(2);
    let (mut buf, mut ip, mut ip_len, mut port) = ([0u8; 64], [0u8; 16], 0usize, 0u16);
    assert_eq!(nwg_stack_udp_recv(net.b, server, buf.as_mut_ptr(), 64, ip.as_mut_ptr(), &mut ip_len, &mut port), 8);
    assert_eq!((&ip[..ip_len], &buf[..8]), (&A[..], &b"question"[..]));
    assert!(nwg_stack_udp_send(net.b, server, ip.as_ptr(), ip_len, port, b"answer".as_ptr(), 6));
    net.run(2);
    assert_eq!(nwg_stack_udp_recv(net.a, client, buf.as_mut_ptr(), 64, std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut()), 6);
    nwg_stack_udp_close(net.a, client);
    assert_eq!(nwg_stack_socket_count(net.a), 0);
}

/// A quiet connection is not a dead one: a paused video, a download waiting for the user's answer,
/// or an idle connection kept for the next request (found 14 Dec 2026: cut after 30 s).
#[test]
fn quiet_connections_stay_open() {
    let mut net = Net::new();
    let (idle, idle_server) = connected(&mut net, &B);
    let (client, server) = connected(&mut net, &B);
    // The other end is the same stack, but here it plays a server that waits, as real ones do.
    for id in [idle_server, server] { tcp_socket(with(net.b).unwrap(), id).unwrap().set_timeout(None); }
    // More than the receive window, and the client does not read: the server has to wait.
    let data = vec![7u8; 1_500_000];
    let mut sent = 0;
    for _ in 0..26_000 { // 130 s
        if sent < data.len() { sent += nwg_stack_tcp_send(net.b, server, data[sent..].as_ptr(), data.len() - sent); }
        net.step();
    }
    assert_eq!(nwg_stack_tcp_state(net.a, client), NWG_TCP_OPEN);
    let (mut got, mut buf) = (0, vec![0u8; 65536]);
    for _ in 0..20_000 {
        if sent < data.len() { sent += nwg_stack_tcp_send(net.b, server, data[sent..].as_ptr(), data.len() - sent); }
        net.step();
        loop {
            let n = nwg_stack_tcp_recv(net.a, client, buf.as_mut_ptr(), buf.len());
            if n == 0 { break; }
            got += n;
        }
        if got == data.len() { break; }
    }
    assert_eq!(got, data.len(), "all of it arrives once the client reads again");
    assert_eq!(nwg_stack_tcp_state(net.a, idle), NWG_TCP_OPEN);
    transfer(&mut net, idle, idle_server, 10_000, 2_000);
}

/// ...but a server that is gone is still noticed, with nothing waiting to be sent.
#[test]
fn a_vanished_peer_ends_a_quiet_connection() {
    let mut net = Net::new();
    let (client, _) = connected(&mut net, &B);
    net.drop_every = 1;
    net.run(9_000); // 45 s
    assert_eq!(nwg_stack_tcp_state(net.a, client), NWG_TCP_CLOSED);
}
