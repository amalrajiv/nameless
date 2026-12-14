public import Foundation
public import WireGuardConfig
import NamelessWGFFI

/// The userspace TCP/IP stack of the Nameless-only mode (smoltcp through `Engine/nameless-wg-ffi`).
/// Opens TCP connections and sends UDP datagrams *inside* the tunnel: IP packets go in with
/// `input(_:)` and come out of `output()`. Does no I/O and never touches this Mac's network.
///
/// Not thread-safe: call from one serial queue.
public final class NetStack {
    public enum TCPState: Sendable, Hashable {
        case connecting
        /// Connected. Also while received data is still waiting to be read.
        case open
        /// The peer sent everything and it has been read.
        case peerFinished
        /// Refused, reset, timed out, or finished on both sides.
        case closed
    }

    private let handle: OpaquePointer
    private var packet = [UInt8](repeating: 0, count: 9000)
    private var data = [UInt8](repeating: 0, count: 256 * 1024)

    /// `nil` without a usable address or MTU.
    public init?(ipv4: IPAddress?, ipv6: IPAddress?, mtu: Int) {
        let v4 = ipv4?.family == .ipv4 ? ipv4?.bytes : nil
        let v6 = ipv6?.family == .ipv6 ? ipv6?.bytes : nil
        // `[UInt8]?` bridges to a null pointer when nil.
        let made = Self.withOptional(v4) { p4 in
            Self.withOptional(v6) { p6 in nwg_stack_new(p4, p6, UInt16(clamping: mtu), UInt64.random(in: .min ... .max)) }
        }
        guard let made else { return nil }
        handle = made
    }

    deinit { nwg_stack_free(handle) }

    private static func withOptional<R>(_ bytes: [UInt8]?, _ body: (UnsafePointer<UInt8>?) -> R) -> R {
        guard let bytes else { return body(nil) }
        return bytes.withUnsafeBufferPointer { body($0.baseAddress) }
    }

    // MARK: Packets

    /// An IP packet that arrived through the tunnel.
    public func input(_ ipPacket: Data) {
        _ = ipPacket.withUnsafeBytes { nwg_stack_input(handle, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    /// The next IP packet to send through the tunnel.
    public func output() -> Data? {
        let count = packet.withUnsafeMutableBufferPointer { nwg_stack_output(handle, $0.baseAddress, $0.count) }
        return count == 0 ? nil : Data(packet[0..<count])
    }

    /// Runs the stack. Returns the milliseconds until it must run again, or `nil` if only new
    /// packets or data can make that useful.
    public func poll(atMilliseconds now: Int64) -> Int64? {
        let next = nwg_stack_poll(handle, now)
        return next < 0 ? nil : next
    }

    // MARK: TCP

    /// Starts connecting. `nil` if the tunnel has no address of that family.
    public func connect(to address: IPAddress, port: UInt16) -> UInt32? {
        let id = address.bytes.withUnsafeBufferPointer { nwg_stack_tcp_connect(handle, $0.baseAddress, $0.count, port) }
        return id == 0 ? nil : id
    }

    /// Accepts one connection. Only the tests use this, to play the internet's side.
    public func listen(port: UInt16) -> UInt32? {
        let id = nwg_stack_tcp_listen(handle, port)
        return id == 0 ? nil : id
    }

    public func state(of id: UInt32) -> TCPState {
        switch Int(nwg_stack_tcp_state(handle, id)) {
        case NWG_TCP_CONNECTING: return .connecting
        case NWG_TCP_OPEN: return .open
        case NWG_TCP_PEER_FINISHED: return .peerFinished
        default: return .closed
        }
    }

    /// Queues data to send and returns how many bytes were taken (possibly 0).
    public func send(_ bytes: Data, on id: UInt32) -> Int {
        bytes.withUnsafeBytes { nwg_stack_tcp_send(handle, id, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    /// Received data, at most 256 KiB at a time.
    public func receive(on id: UInt32) -> Data? {
        let count = data.withUnsafeMutableBufferPointer { nwg_stack_tcp_recv(handle, id, $0.baseAddress, $0.count) }
        return count == 0 ? nil : Data(data[0..<count])
    }

    /// Nothing more will be sent; receiving continues.
    public func finish(_ id: UInt32) { nwg_stack_tcp_finish(handle, id) }

    /// Gives the connection up. The id is invalid afterwards.
    public func release(_ id: UInt32, reset: Bool) { nwg_stack_tcp_release(handle, id, reset) }

    // MARK: UDP

    public func openUDP(port: UInt16 = 0) -> UInt32? {
        let id = nwg_stack_udp_open(handle, port)
        return id == 0 ? nil : id
    }

    @discardableResult
    public func send(_ datagram: Data, on id: UInt32, to address: IPAddress, port: UInt16) -> Bool {
        datagram.withUnsafeBytes { bytes in
            address.bytes.withUnsafeBufferPointer { ip in
                nwg_stack_udp_send(handle, id, ip.baseAddress, ip.count, port, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
        }
    }

    public func receiveDatagram(on id: UInt32) -> (data: Data, from: IPAddress, port: UInt16)? {
        var ip = [UInt8](repeating: 0, count: 16)
        var ipLength = 0
        var port: UInt16 = 0
        let count = data.withUnsafeMutableBufferPointer { nwg_stack_udp_recv(handle, id, $0.baseAddress, $0.count, &ip, &ipLength, &port) }
        guard count > 0 else { return nil }
        return (Data(data[0..<count]), IPAddress(family: ipLength == 4 ? .ipv4 : .ipv6, bytes: Array(ip[0..<ipLength])), port)
    }

    public func closeUDP(_ id: UInt32) { nwg_stack_udp_close(handle, id) }

    public var socketCount: Int { nwg_stack_socket_count(handle) }
}
