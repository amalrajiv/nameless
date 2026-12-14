//! Userspace TCP/IP stack (smoltcp) for the Nameless-only mode (docs/design/NAMELESS_ONLY_TUNNEL.md).
//!
//! The app terminates WebKit's proxy connections here: it opens TCP connections and sends DNS
//! datagrams *inside* the tunnel, and this stack turns them into IP packets for the WireGuard
//! state machine. Like the rest of the bridge it does no I/O: packets go in with `nwg_stack_input`
//! and come out of `nwg_stack_output`, and time is whatever the caller says it is.
//!
//! Threading and pointer rules are those of `lib.rs`: one serial queue per handle.

use std::collections::{HashMap, VecDeque};

use smoltcp::iface::{Config, Interface, SocketHandle, SocketSet};
use smoltcp::phy::{Device, DeviceCapabilities, Medium, RxToken, TxToken};
use smoltcp::socket::{tcp, udp};
use smoltcp::time::{Duration, Instant};
use smoltcp::wire::{HardwareAddress, IpAddress, IpCidr, IpEndpoint, IpListenEndpoint, Ipv4Address, Ipv6Address};

/// Receive window per connection: bounds one connection to 1 MiB per round trip. The memory is
/// zero pages until it is used.
const TCP_RX: usize = 1024 * 1024;
const TCP_TX: usize = 256 * 1024;
/// Packets waiting in either direction. Beyond this, packets are dropped, as a full link would.
const QUEUE_LIMIT: usize = 4096;
/// A peer that says nothing at all for this long is gone, and the connection ends.
const TCP_TIMEOUT: Duration = Duration::from_secs(30);
/// How often a quiet peer is asked whether it is still there. Needed with the timeout: smoltcp counts
/// it from the last packet received, also when nothing is owed, so without this every idle or paused
/// connection was cut after 30 s.
const TCP_KEEP_ALIVE: Duration = Duration::from_secs(10);
/// How long a closed connection may take to say goodbye before it is dropped.
const LINGER_MS: i64 = 15_000;

const FIRST_EPHEMERAL_PORT: u16 = 49152;

struct QueueDevice {
    rx: VecDeque<Vec<u8>>,
    tx: VecDeque<Vec<u8>>,
    mtu: usize,
}

struct Rx(Vec<u8>);
struct Tx<'a>(&'a mut VecDeque<Vec<u8>>);

impl RxToken for Rx {
    fn consume<R, F: FnOnce(&[u8]) -> R>(self, f: F) -> R {
        f(&self.0)
    }
}

impl TxToken for Tx<'_> {
    fn consume<R, F: FnOnce(&mut [u8]) -> R>(self, len: usize, f: F) -> R {
        let mut packet = vec![0u8; len];
        let result = f(&mut packet);
        self.0.push_back(packet);
        result
    }
}

impl Device for QueueDevice {
    type RxToken<'a> = Rx;
    type TxToken<'a> = Tx<'a>;

    fn receive(&mut self, _: Instant) -> Option<(Rx, Tx<'_>)> {
        let packet = self.rx.pop_front()?;
        Some((Rx(packet), Tx(&mut self.tx)))
    }

    fn transmit(&mut self, _: Instant) -> Option<Tx<'_>> {
        // A full queue stops the stack from producing more; it retries on the next poll.
        (self.tx.len() < QUEUE_LIMIT).then(|| Tx(&mut self.tx))
    }

    fn capabilities(&self) -> DeviceCapabilities {
        let mut caps = DeviceCapabilities::default();
        caps.medium = Medium::Ip;
        caps.max_transmission_unit = self.mtu;
        caps
    }
}

pub struct NWGStack {
    iface: Interface,
    device: QueueDevice,
    sockets: SocketSet<'static>,
    tcp: HashMap<u32, SocketHandle>,
    udp: HashMap<u32, SocketHandle>,
    /// Released connections, finishing their goodbye: handle and the time they are dropped.
    lingering: Vec<(SocketHandle, i64)>,
    next_id: u32,
    next_port: u16,
    now_ms: i64,
}

impl NWGStack {
    fn new(v4: Option<Ipv4Address>, v6: Option<Ipv6Address>, mtu: usize, seed: u64) -> Option<NWGStack> {
        if v4.is_none() && v6.is_none() || !(1280..=9000).contains(&mtu) {
            return None;
        }
        let mut device = QueueDevice { rx: VecDeque::new(), tx: VecDeque::new(), mtu };
        let mut config = Config::new(HardwareAddress::Ip);
        // Makes TCP initial sequence numbers unpredictable.
        config.random_seed = seed;
        let mut iface = Interface::new(config, &mut device, Instant::ZERO);
        iface.update_ip_addrs(|addresses| {
            // Two addresses at most, which is the capacity smoltcp is built with.
            if let Some(a) = v4 { let _ = addresses.push(IpCidr::new(IpAddress::Ipv4(a), 32)); }
            if let Some(a) = v6 { let _ = addresses.push(IpCidr::new(IpAddress::Ipv6(a), 128)); }
        });
        // A point-to-point link: the next hop is only a formality.
        if let Some(a) = v4 { iface.routes_mut().add_default_ipv4_route(a).ok()?; }
        if let Some(a) = v6 { iface.routes_mut().add_default_ipv6_route(a).ok()?; }
        let span = u16::MAX - FIRST_EPHEMERAL_PORT;
        Some(NWGStack {
            iface, device, sockets: SocketSet::new(vec![]), tcp: HashMap::new(), udp: HashMap::new(),
            lingering: Vec::new(), next_id: 1, next_port: FIRST_EPHEMERAL_PORT + (seed >> 32) as u16 % span, now_ms: 0,
        })
    }

    fn take_id(&mut self) -> u32 {
        loop {
            let id = self.next_id;
            self.next_id = self.next_id.checked_add(1).unwrap_or(1);
            if !self.tcp.contains_key(&id) && !self.udp.contains_key(&id) { return id; }
        }
    }

    fn take_port(&mut self) -> u16 {
        let port = self.next_port;
        self.next_port = if port == u16::MAX { FIRST_EPHEMERAL_PORT } else { port + 1 };
        port
    }

    fn new_tcp_socket() -> tcp::Socket<'static> {
        let mut socket = tcp::Socket::new(tcp::SocketBuffer::new(vec![0; TCP_RX]), tcp::SocketBuffer::new(vec![0; TCP_TX]));
        socket.set_nagle_enabled(false);
        socket.set_timeout(Some(TCP_TIMEOUT));
        socket.set_keep_alive(Some(TCP_KEEP_ALIVE));
        socket.set_congestion_control(tcp::CongestionControl::Cubic);
        socket
    }

    fn poll(&mut self, now_ms: i64) -> i64 {
        self.now_ms = self.now_ms.max(now_ms); // smoltcp must never see time go backwards
        let now = Instant::from_millis(self.now_ms);
        self.iface.poll(now, &mut self.device, &mut self.sockets);

        let now_ms = self.now_ms;
        let sockets = &mut self.sockets;
        let mut aborted = false;
        self.lingering.retain(|&(handle, deadline)| {
            let socket = sockets.get_mut::<tcp::Socket>(handle);
            if matches!(socket.state(), tcp::State::Closed | tcp::State::TimeWait) {
                sockets.remove(handle);
                return false;
            }
            if now_ms >= deadline { socket.abort(); aborted = true; } // sends RST, then Closed
            true
        });
        if aborted { self.iface.poll(now, &mut self.device, &mut self.sockets); }

        match self.iface.poll_delay(now, &self.sockets) {
            Some(delay) => delay.total_millis().min(i64::MAX as u64) as i64,
            None => if self.lingering.is_empty() { -1 } else { 1000 },
        }
    }
}

fn address(ptr: *const u8, len: usize) -> Option<IpAddress> {
    if ptr.is_null() { return None; }
    match len {
        4 => {
            let mut b = [0u8; 4];
            // SAFETY: the caller guarantees `ptr` points at `len` readable bytes.
            unsafe { std::ptr::copy_nonoverlapping(ptr, b.as_mut_ptr(), 4) };
            Some(IpAddress::Ipv4(Ipv4Address::from(b)))
        }
        16 => {
            let mut b = [0u8; 16];
            // SAFETY: as above.
            unsafe { std::ptr::copy_nonoverlapping(ptr, b.as_mut_ptr(), 16) };
            Some(IpAddress::Ipv6(Ipv6Address::from(b)))
        }
        _ => None,
    }
}

fn with<'a>(stack: *mut NWGStack) -> Option<&'a mut NWGStack> {
    // SAFETY: non-null handles come from `nwg_stack_new`; Swift serialises access.
    unsafe { stack.as_mut() }
}

fn tcp_socket(stack: &mut NWGStack, id: u32) -> Option<&mut tcp::Socket<'static>> {
    let handle = *stack.tcp.get(&id)?;
    Some(stack.sockets.get_mut::<tcp::Socket>(handle))
}

/// Creates a stack with one IPv4 and/or one IPv6 address (4 and 16 raw bytes, either may be null).
/// `seed` must be random. Returns null with no address or an MTU outside 1280...9000.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_new(v4: *const u8, v6: *const u8, mtu: u16, seed: u64) -> *mut NWGStack {
    let v4 = match address(v4, 4) { Some(IpAddress::Ipv4(a)) => Some(a), _ => None };
    let v6 = match address(v6, 16) { Some(IpAddress::Ipv6(a)) => Some(a), _ => None };
    match NWGStack::new(v4, v6, mtu as usize, seed) {
        Some(stack) => Box::into_raw(Box::new(stack)),
        None => std::ptr::null_mut(),
    }
}

/// Destroys a stack. Null is ignored.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_free(stack: *mut NWGStack) {
    if !stack.is_null() {
        // SAFETY: from `Box::into_raw` in `nwg_stack_new`, freed once.
        drop(unsafe { Box::from_raw(stack) });
    }
}

/// Queues one IP packet that arrived through the tunnel. Returns false if it was dropped.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_input(stack: *mut NWGStack, packet: *const u8, len: usize) -> bool {
    let Some(s) = with(stack) else { return false };
    if packet.is_null() || len == 0 || len > s.device.mtu || s.device.rx.len() >= QUEUE_LIMIT { return false; }
    // SAFETY: the caller guarantees `packet` points at `len` readable bytes.
    s.device.rx.push_back(unsafe { std::slice::from_raw_parts(packet, len) }.to_vec());
    true
}

/// Processes queued packets and timers at `now_ms` (any monotonic clock). Returns the milliseconds
/// until it must be called again, or -1 if only new work can make it useful.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_poll(stack: *mut NWGStack, now_ms: i64) -> i64 {
    with(stack).map_or(-1, |s| s.poll(now_ms))
}

/// Copies the next IP packet for the tunnel to `out`. Returns its length, or 0 if there is none.
/// A packet larger than `cap` is dropped (the MTU bounds every packet, so this is a caller error).
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_output(stack: *mut NWGStack, out: *mut u8, cap: usize) -> usize {
    let Some(s) = with(stack) else { return 0 };
    if out.is_null() { return 0; }
    while let Some(packet) = s.device.tx.pop_front() {
        if packet.is_empty() || packet.len() > cap { continue; }
        // SAFETY: `out` has room for `cap` bytes and `packet.len() <= cap`.
        unsafe { std::ptr::copy_nonoverlapping(packet.as_ptr(), out, packet.len()) };
        return packet.len();
    }
    0
}

/// Opens a TCP connection. Returns its id, or 0 if the address family has no tunnel address.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_tcp_connect(stack: *mut NWGStack, ip: *const u8, ip_len: usize, port: u16) -> u32 {
    let (Some(s), Some(remote)) = (with(stack), address(ip, ip_len)) else { return 0 };
    let local = s.iface.ip_addrs().iter().map(|c| c.address())
        .find(|a| matches!((a, &remote), (IpAddress::Ipv4(_), IpAddress::Ipv4(_)) | (IpAddress::Ipv6(_), IpAddress::Ipv6(_))));
    let Some(local) = local else { return 0 };
    let local_port = s.take_port();
    let mut socket = NWGStack::new_tcp_socket();
    if socket.connect(s.iface.context(), IpEndpoint::new(remote, port), IpEndpoint::new(local, local_port)).is_err() {
        return 0;
    }
    let id = s.take_id();
    let handle = s.sockets.add(socket);
    s.tcp.insert(id, handle);
    id
}

/// Accepts one TCP connection on `port`. Used by the tests, which play the internet's side.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_tcp_listen(stack: *mut NWGStack, port: u16) -> u32 {
    let Some(s) = with(stack) else { return 0 };
    let mut socket = NWGStack::new_tcp_socket();
    if socket.listen(port).is_err() { return 0; }
    let id = s.take_id();
    let handle = s.sockets.add(socket);
    s.tcp.insert(id, handle);
    id
}

pub const NWG_TCP_CONNECTING: u32 = 0;
pub const NWG_TCP_OPEN: u32 = 1;
/// The peer has finished sending and everything it sent has been read.
pub const NWG_TCP_PEER_FINISHED: u32 = 2;
/// Refused, reset, timed out, or finished on both sides.
pub const NWG_TCP_CLOSED: u32 = 3;

/// One of the `NWG_TCP_*` values. An unknown id is closed.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_tcp_state(stack: *mut NWGStack, id: u32) -> u32 {
    let Some(socket) = with(stack).and_then(|s| tcp_socket(s, id)) else { return NWG_TCP_CLOSED };
    match socket.state() {
        tcp::State::SynSent | tcp::State::SynReceived | tcp::State::Listen => NWG_TCP_CONNECTING,
        _ if socket.may_recv() => NWG_TCP_OPEN, // includes data still to be read
        tcp::State::Closed | tcp::State::TimeWait | tcp::State::LastAck | tcp::State::Closing => NWG_TCP_CLOSED,
        _ => NWG_TCP_PEER_FINISHED,
    }
}

/// Queues data to send. Returns how many bytes were taken (0 when the buffer is full or closed).
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_tcp_send(stack: *mut NWGStack, id: u32, data: *const u8, len: usize) -> usize {
    if data.is_null() || len == 0 { return 0; }
    let Some(socket) = with(stack).and_then(|s| tcp_socket(s, id)) else { return 0 };
    // SAFETY: the caller guarantees `data` points at `len` readable bytes.
    socket.send_slice(unsafe { std::slice::from_raw_parts(data, len) }).unwrap_or(0)
}

/// Copies received data to `out`. Returns the number of bytes (0 when there is none yet).
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_tcp_recv(stack: *mut NWGStack, id: u32, out: *mut u8, cap: usize) -> usize {
    if out.is_null() || cap == 0 { return 0; }
    let Some(socket) = with(stack).and_then(|s| tcp_socket(s, id)) else { return 0 };
    if !socket.can_recv() { return 0; }
    // SAFETY: `out` has room for `cap` bytes.
    socket.recv_slice(unsafe { std::slice::from_raw_parts_mut(out, cap) }).unwrap_or(0)
}

/// No more data will be sent: queued data goes out, then FIN. Receiving continues.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_tcp_finish(stack: *mut NWGStack, id: u32) {
    if let Some(socket) = with(stack).and_then(|s| tcp_socket(s, id)) { socket.close(); }
}

/// Gives the connection up; the id is invalid afterwards. With `reset` the peer gets a RST,
/// otherwise queued data and a FIN are still delivered in the background.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_tcp_release(stack: *mut NWGStack, id: u32, reset: bool) {
    let Some(s) = with(stack) else { return };
    let Some(handle) = s.tcp.remove(&id) else { return };
    let socket = s.sockets.get_mut::<tcp::Socket>(handle);
    if reset { socket.abort() } else { socket.close() }
    s.lingering.push((handle, s.now_ms + LINGER_MS));
}

/// Opens a UDP socket: on `port`, or on a fresh ephemeral port when 0. Returns its id, or 0.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_udp_open(stack: *mut NWGStack, port: u16) -> u32 {
    let Some(s) = with(stack) else { return 0 };
    let port = if port == 0 { s.take_port() } else { port };
    let buffer = || udp::PacketBuffer::new(vec![udp::PacketMetadata::EMPTY; 16], vec![0; 16 * 1024]);
    let mut socket = udp::Socket::new(buffer(), buffer());
    if socket.bind(IpListenEndpoint { addr: None, port }).is_err() { return 0; }
    let id = s.take_id();
    let handle = s.sockets.add(socket);
    s.udp.insert(id, handle);
    id
}

#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_udp_send(
    stack: *mut NWGStack, id: u32, ip: *const u8, ip_len: usize, port: u16, data: *const u8, len: usize,
) -> bool {
    let (Some(s), Some(remote)) = (with(stack), address(ip, ip_len)) else { return false };
    let Some(&handle) = s.udp.get(&id) else { return false };
    if data.is_null() || len == 0 { return false; }
    // SAFETY: the caller guarantees `data` points at `len` readable bytes.
    let payload = unsafe { std::slice::from_raw_parts(data, len) };
    s.sockets.get_mut::<udp::Socket>(handle).send_slice(payload, IpEndpoint::new(remote, port)).is_ok()
}

/// Copies the next datagram to `out` and its sender to `from_ip` (16 bytes), `from_ip_len` and
/// `from_port` (each may be null). Returns the length, or 0 if there is none. Longer datagrams than
/// `cap` are dropped.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_udp_recv(
    stack: *mut NWGStack, id: u32, out: *mut u8, cap: usize,
    from_ip: *mut u8, from_ip_len: *mut usize, from_port: *mut u16,
) -> usize {
    let Some(s) = with(stack) else { return 0 };
    let Some(&handle) = s.udp.get(&id) else { return 0 };
    if out.is_null() { return 0; }
    let socket = s.sockets.get_mut::<udp::Socket>(handle);
    while let Ok((data, meta)) = socket.recv() {
        if data.is_empty() || data.len() > cap { continue; }
        // SAFETY: `out` has room for `cap` bytes; the optional outputs are valid when not null.
        unsafe {
            std::ptr::copy_nonoverlapping(data.as_ptr(), out, data.len());
            let mut ip = [0u8; 16];
            let n = match meta.endpoint.addr {
                IpAddress::Ipv4(a) => { ip[..4].copy_from_slice(&a.octets()); 4 }
                IpAddress::Ipv6(a) => { ip.copy_from_slice(&a.octets()); 16 }
            };
            if !from_ip.is_null() { std::ptr::copy_nonoverlapping(ip.as_ptr(), from_ip, 16); }
            if !from_ip_len.is_null() { *from_ip_len = n; }
            if !from_port.is_null() { *from_port = meta.endpoint.port; }
        }
        return data.len();
    }
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_udp_close(stack: *mut NWGStack, id: u32) {
    let Some(s) = with(stack) else { return };
    if let Some(handle) = s.udp.remove(&id) { s.sockets.remove(handle); }
}

/// Open sockets, for leak checks in tests and the status display.
#[unsafe(no_mangle)]
pub extern "C" fn nwg_stack_socket_count(stack: *mut NWGStack) -> usize {
    with(stack).map_or(0, |s| s.sockets.iter().count())
}

#[cfg(test)]
#[path = "netstack_tests.rs"]
mod tests;
