public import Foundation
public import WireGuardConfig
import Darwin

/// Moves packets between the tunnel interface, the WireGuard engine and the relay socket.
///
/// I/O is injected as closures so this runs unchanged in the packet-tunnel provider and in unit
/// tests. Not thread-safe: the provider calls it from one serial queue.
///
/// Enforcement it adds before anything is encrypted:
/// - NET-03: IPv6 is dropped when the configuration has no IPv6 tunnel address.
/// - CS-03 layer 3: packets to loopback, private, link-local, CGNAT and multicast destinations are
///   dropped, except Mullvad's in-tunnel resolver and gateway, so nothing addressed to a local
///   network is ever sent.
public final class TunnelDataPlane {
    public struct Counters: Sendable, Hashable {
        public var packetsFromTunnel = 0
        public var packetsToTunnel = 0
        public var datagramsSent = 0
        public var datagramsReceived = 0
        public var droppedIPv6 = 0
        public var droppedLocalDestination = 0
        public var droppedMalformed = 0
        /// New TCP connections (SYN without ACK) to port 80 leaving through the tunnel: cleartext
        /// HTTP from anything on this Mac. A test oracle for TLS-01/TLS-02; counts, never contents.
        public var cleartextHTTPConnections = 0
        public init() {}
    }

    public private(set) var counters = Counters()
    public let engine: any WireGuardEngine

    private let plan: TunnelNetworkPlan
    private let sendToRelay: (Data) -> Void
    private let writeToTunnel: ([Data], [NSNumber]) -> Void
    private let destinationFilter: DestinationFilter

    public init(
        engine: any WireGuardEngine,
        plan: TunnelNetworkPlan,
        sendToRelay: @escaping (Data) -> Void,
        writeToTunnel: @escaping ([Data], [NSNumber]) -> Void
    ) {
        self.engine = engine
        self.plan = plan
        self.sendToRelay = sendToRelay
        self.writeToTunnel = writeToTunnel
        self.destinationFilter = DestinationFilter(allowed: plan.dnsServers.compactMap(IPAddress.init) + [TunnelPolicy.mullvadResolver])
    }

    /// Sends a handshake initiation now (used at start-up before network settings are applied).
    public func startHandshake() {
        perform(engine.forceHandshake())
    }

    /// Packets read from `NEPacketFlow`.
    public func handleTunnelPackets(_ packets: [Data]) {
        for packet in packets {
            counters.packetsFromTunnel += 1
            switch IPPacketInfo(packet) {
            case nil:
                counters.droppedMalformed += 1
            case let info? where info.version == 6 && plan.dropsIPv6:
                counters.droppedIPv6 += 1
            case let info? where destinationFilter.blocks(info.destination):
                counters.droppedLocalDestination += 1
            case let info?:
                if info.isTCPSYN(toPort: 80, in: packet) { counters.cleartextHTTPConnections += 1 }
                perform(engine.outgoing(packet))
            }
        }
    }

    /// A datagram received from the relay.
    public func handleDatagram(_ datagram: Data) {
        counters.datagramsReceived += 1
        perform(engine.incoming(datagram))
    }

    /// Call every 100–250 ms.
    public func tick() {
        perform(engine.tick())
    }

    private func perform(_ actions: [EngineAction]) {
        var packets: [Data] = []
        var families: [NSNumber] = []
        for action in actions {
            switch action {
            case .sendToRelay(let datagram):
                counters.datagramsSent += 1
                sendToRelay(datagram)
            case .deliverToTunnel(let packet):
                guard let info = IPPacketInfo(packet) else { counters.droppedMalformed += 1; continue }
                if info.version == 6 && plan.dropsIPv6 { counters.droppedIPv6 += 1; continue }
                packets.append(trimmed(packet, to: info))
                families.append(NSNumber(value: info.version == 4 ? AF_INET : AF_INET6))
            }
        }
        if !packets.isEmpty {
            counters.packetsToTunnel += packets.count
            writeToTunnel(packets, families)
        }
    }

    /// WireGuard pads plaintext to a multiple of 16 bytes; cut the packet to its IP total length.
    private func trimmed(_ packet: Data, to info: IPPacketInfo) -> Data {
        guard let length = info.totalLength, length > 0, length < packet.count else { return packet }
        return packet.prefix(length)
    }
}

/// The few header fields the data plane needs. `nil` for anything that is not IPv4/IPv6.
struct IPPacketInfo {
    let version: Int
    let destination: IPAddress
    let totalLength: Int?
    /// Offset of the transport header and its protocol number (IPv6 extension headers not followed).
    let transportOffset: Int
    let transportProtocol: UInt8

    /// A TCP segment opening a connection (SYN set, ACK clear) to `port`.
    func isTCPSYN(toPort port: UInt16, in packet: Data) -> Bool {
        guard transportProtocol == 6, packet.count >= transportOffset + 14 else { return false }
        let base = packet.startIndex + transportOffset
        let destinationPort = UInt16(packet[base + 2]) << 8 | UInt16(packet[base + 3])
        let flags = packet[base + 13]
        return destinationPort == port && flags & 0x02 != 0 && flags & 0x10 == 0
    }

    init?(_ packet: Data) {
        guard let first = packet.first else { return nil }
        let bytes = [UInt8](packet.prefix(40))
        switch first >> 4 {
        case 4:
            guard bytes.count >= 20 else { return nil }
            version = 4
            destination = IPAddress(family: .ipv4, bytes: Array(bytes[16..<20]))
            totalLength = Int(bytes[2]) << 8 | Int(bytes[3])
            transportOffset = Int(bytes[0] & 0x0F) * 4
            transportProtocol = bytes[9]
        case 6:
            guard bytes.count >= 40 else { return nil }
            version = 6
            destination = IPAddress(family: .ipv6, bytes: Array(bytes[24..<40]))
            totalLength = 40 + (Int(bytes[4]) << 8 | Int(bytes[5]))
            transportOffset = 40
            transportProtocol = bytes[6]
        default:
            return nil
        }
    }
}

/// CS-03 layer 3: destinations no web content (or anything else) may reach through Nameless's tunnel.
public struct DestinationFilter: Sendable {
    static let blockedRanges: [IPRange] = [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
        "192.168.0.0/16", "224.0.0.0/4", "240.0.0.0/4",
        "::/128", "::1/128", "::ffff:0.0.0.0/96", "64:ff9b::/96", "fc00::/7", "fe80::/10", "ff00::/8",
    ].compactMap(IPRange.init)

    /// In-tunnel services that live inside blocked ranges (Mullvad resolver and gateway).
    let allowed: Set<IPAddress>

    public init(allowed: [IPAddress]) {
        self.allowed = Set(allowed)
    }

    public func blocks(_ destination: IPAddress) -> Bool {
        if allowed.contains(destination) { return false }
        return Self.blockedRanges.contains { $0.contains(destination) }
    }
}
