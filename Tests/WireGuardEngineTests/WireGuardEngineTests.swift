import CryptoKit
import Darwin
import Foundation
import Testing
import WireGuardConfig
@testable import WireGuardEngine

func keypair() -> (WireGuardKey, WireGuardKey) {
    let secret = Curve25519.KeyAgreement.PrivateKey()
    return (WireGuardKey(rawValue: secret.rawRepresentation)!, WireGuardKey(rawValue: secret.publicKey.rawRepresentation)!)
}

func ipv4(to destination: [UInt8], payload: [UInt8] = Array("hello".utf8)) -> Data {
    var p = [UInt8](repeating: 0, count: 28 + payload.count)
    p[0] = 0x45
    let total = UInt16(p.count)
    p[2] = UInt8(total >> 8); p[3] = UInt8(total & 0xFF)
    p[8] = 64; p[9] = 17
    p[12...15] = [10, 68, 12, 34]
    p[16...19] = ArraySlice(destination)
    p[28...] = ArraySlice(payload)
    return Data(p)
}

func ipv6(to destination: [UInt8]) -> Data {
    var p = [UInt8](repeating: 0, count: 48)
    p[0] = 0x60
    p[5] = 8 // payload length
    p[24..<40] = ArraySlice(destination)
    return Data(p)
}

@Suite("GotaTunEngine (Swift ↔ Rust bridge)")
struct GotaTunEngineTests {
    @Test func handshakeAndDataBetweenTwoEngines() throws {
        let (aPriv, aPub) = keypair()
        let (bPriv, bPub) = keypair()
        let a = try #require(GotaTunEngine(privateKey: aPriv, peerPublicKey: bPub, presharedKey: nil, persistentKeepalive: 25, mtu: 1280))
        let b = try #require(GotaTunEngine(privateKey: bPriv, peerPublicKey: aPub, presharedKey: nil, persistentKeepalive: 0, mtu: 1280))
        #expect(a.handshakeAge == nil)

        guard case .sendToRelay(let initiation)? = a.forceHandshake().first else { Issue.record("no initiation"); return }
        guard case .sendToRelay(let response)? = b.incoming(initiation).first else { Issue.record("no response"); return }
        _ = a.incoming(response)
        #expect(a.handshakeAge != nil)

        let packet = ipv4(to: [93, 184, 215, 14])
        guard case .sendToRelay(let encrypted)? = a.outgoing(packet).first else { Issue.record("not encrypted"); return }
        #expect(encrypted != packet)
        guard case .deliverToTunnel(let decrypted)? = b.incoming(encrypted).first else { Issue.record("not decrypted"); return }
        #expect(decrypted.prefix(packet.count) == packet)
        #expect(b.rejectedCount == 0)
    }

    @Test func presharedKeyMismatchPreventsSession() throws {
        let (aPriv, aPub) = keypair()
        let (bPriv, bPub) = keypair()
        let psk1 = WireGuardKey(rawValue: Data((0..<32).map { _ in UInt8.random(in: 1...255) }))!
        let psk2 = WireGuardKey(rawValue: Data((0..<32).map { _ in UInt8.random(in: 1...255) }))!
        let a = try #require(GotaTunEngine(privateKey: aPriv, peerPublicKey: bPub, presharedKey: psk1, persistentKeepalive: 0, mtu: 1280))
        let b = try #require(GotaTunEngine(privateKey: bPriv, peerPublicKey: aPub, presharedKey: psk2, persistentKeepalive: 0, mtu: 1280))
        guard case .sendToRelay(let initiation)? = a.forceHandshake().first else { Issue.record("no initiation"); return }
        if case .sendToRelay(let response)? = b.incoming(initiation).first {
            _ = a.incoming(response)
        }
        #expect(a.handshakeAge == nil, "a handshake with a mismatched preshared key must not complete")
    }
}

/// Records what the data plane asks the engine to do; no cryptography.
final class FakeEngine: WireGuardEngine {
    var outgoingPackets: [Data] = []
    var nextIncoming: [EngineAction] = []
    func outgoing(_ ipPacket: Data) -> [EngineAction] { outgoingPackets.append(ipPacket); return [.sendToRelay(Data([0xEE]) + ipPacket)] }
    func incoming(_ datagram: Data) -> [EngineAction] { nextIncoming }
    func tick() -> [EngineAction] { [] }
    func forceHandshake() -> [EngineAction] { [.sendToRelay(Data([0x01]))] }
    var handshakeAge: Duration? { .seconds(1) }
    func reset() {}
    var rejectedCount: Int { 0 }
}

@Suite("TunnelDataPlane (NET-03, CS-03 layer 3)")
struct TunnelDataPlaneTests {
    func plan(ipv6: Bool = true, dns: String = "10.64.0.1") throws -> TunnelNetworkPlan {
        let key = { Data((0..<32).map { _ in UInt8.random(in: 1...255) }).base64EncodedString() }
        let addresses = ipv6 ? "10.68.12.34/32,fc00:bbbb:bbbb:bb01::5:c22/128" : "10.68.12.34/32"
        let text = """
        [Interface]
        PrivateKey = \(key())
        Address = \(addresses)
        DNS = \(dns)
        [Peer]
        PublicKey = \(key())
        AllowedIPs = 0.0.0.0/0,::/0
        Endpoint = 185.65.135.1:51820
        """
        return TunnelNetworkPlan(config: try WireGuardConfigParser.parse(text))
    }

    func make(ipv6: Bool = true) throws -> (TunnelDataPlane, FakeEngine, Box) {
        let engine = FakeEngine()
        let box = Box()
        let plane = TunnelDataPlane(engine: engine, plan: try plan(ipv6: ipv6),
                                    sendToRelay: { box.sent.append($0) },
                                    writeToTunnel: { box.written += $0; box.families += $1.map(\.int32Value) })
        return (plane, engine, box)
    }

    final class Box { var sent: [Data] = []; var written: [Data] = []; var families: [Int32] = [] }

    @Test func publicDestinationsAreEncryptedAndSent() throws {
        let (plane, engine, box) = try make()
        plane.handleTunnelPackets([ipv4(to: [93, 184, 215, 14])])
        #expect(engine.outgoingPackets.count == 1)
        #expect(box.sent.count == 1)
    }

    @Test(arguments: [[192, 168, 1, 1], [10, 0, 0, 1], [127, 0, 0, 1], [169, 254, 169, 254], [172, 16, 0, 1],
                      [100, 64, 0, 99], [224, 0, 0, 251], [255, 255, 255, 255]] as [[UInt8]])
    func localDestinationsAreDroppedBeforeEncryption(dest: [UInt8]) throws {
        let (plane, engine, box) = try make()
        plane.handleTunnelPackets([ipv4(to: dest)])
        #expect(engine.outgoingPackets.isEmpty)
        #expect(box.sent.isEmpty)
        #expect(plane.counters.droppedLocalDestination == 1)
    }

    @Test func mullvadResolverIsAllowed() throws {
        let (plane, engine, _) = try make()
        plane.handleTunnelPackets([ipv4(to: [10, 64, 0, 1])])
        #expect(engine.outgoingPackets.count == 1)
    }

    /// Mullvad's DNS content blocking puts a 100.64.0.x resolver in the file. That address sits in the
    /// blocked 100.64.0.0/10 range, so the filter must let exactly that resolver through.
    @Test func mullvadContentBlockingResolverIsAllowed() throws {
        let engine = FakeEngine()
        let plane = TunnelDataPlane(engine: engine, plan: try plan(dns: "100.64.0.31"),
                                    sendToRelay: { _ in }, writeToTunnel: { _, _ in })
        plane.handleTunnelPackets([ipv4(to: [100, 64, 0, 31])])
        #expect(engine.outgoingPackets.count == 1, "configured blocking resolver passes")
        plane.handleTunnelPackets([ipv4(to: [100, 64, 0, 32])])
        #expect(engine.outgoingPackets.count == 1, "other 100.64 addresses stay blocked")
        #expect(plane.counters.droppedLocalDestination == 1)
    }

    @Test func ipv6IsDroppedWhenConfigHasNoIPv6Address() throws {
        let (plane, engine, _) = try make(ipv6: false)
        plane.handleTunnelPackets([ipv6(to: [0x26, 0x06, 0x47, 0, 0x47, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x11, 0x11])])
        #expect(engine.outgoingPackets.isEmpty)
        #expect(plane.counters.droppedIPv6 == 1)
    }

    @Test func ipv6LocalDestinationsAreDropped() throws {
        let (plane, engine, _) = try make()
        plane.handleTunnelPackets([ipv6(to: [0xFE, 0x80] + [UInt8](repeating: 0, count: 13) + [1])])
        plane.handleTunnelPackets([ipv6(to: [0xFF, 0x02] + [UInt8](repeating: 0, count: 13) + [0xFB])])
        #expect(engine.outgoingPackets.isEmpty)
        #expect(plane.counters.droppedLocalDestination == 2)
    }

    @Test func malformedPacketsAreDropped() throws {
        let (plane, engine, _) = try make()
        plane.handleTunnelPackets([Data(), Data([0x45, 0, 0]), Data([0x20] + [UInt8](repeating: 0, count: 40))])
        #expect(engine.outgoingPackets.isEmpty)
        #expect(plane.counters.droppedMalformed == 3)
    }

    @Test func decryptedPacketsAreTrimmedAndTaggedWithFamily() throws {
        let (plane, engine, box) = try make()
        let packet = ipv4(to: [10, 68, 12, 34])
        engine.nextIncoming = [.deliverToTunnel(packet + Data(repeating: 0, count: 11))] // WireGuard padding
        plane.handleDatagram(Data([0x04]))
        #expect(box.written == [packet])
        #expect(box.families == [AF_INET])
    }

    @Test func handshakeIsSentAtStart() throws {
        let (plane, _, box) = try make()
        plane.startHandshake()
        #expect(box.sent == [Data([0x01])])
    }
}

@Suite("Cleartext HTTP counter (TLS-01/TLS-02 oracle)")
struct CleartextHTTPCounterTests {
    func tcp(to port: UInt16, flags: UInt8) -> Data {
        var p = [UInt8](repeating: 0, count: 40)
        p[0] = 0x45; p[3] = 40; p[8] = 64; p[9] = 6
        p[16...19] = [93, 184, 215, 14]
        p[22] = UInt8(port >> 8); p[23] = UInt8(port & 0xFF)
        p[33] = flags
        return Data(p)
    }

    func plane() throws -> (TunnelDataPlane, FakeEngine) {
        let engine = FakeEngine()
        let plane = TunnelDataPlane(engine: engine, plan: try TunnelDataPlaneTests().plan(), sendToRelay: { _ in }, writeToTunnel: { _, _ in })
        return (plane, engine)
    }

    @Test func countsOnlyNewConnectionsToPort80() throws {
        let (plane, engine) = try plane()
        plane.handleTunnelPackets([tcp(to: 80, flags: 0x02)])        // SYN to 80: counted
        plane.handleTunnelPackets([tcp(to: 80, flags: 0x12)])        // SYN-ACK: not an opening
        plane.handleTunnelPackets([tcp(to: 80, flags: 0x10)])        // data/ACK: not counted
        plane.handleTunnelPackets([tcp(to: 443, flags: 0x02)])       // HTTPS: not counted
        #expect(plane.counters.cleartextHTTPConnections == 1)
        #expect(engine.outgoingPackets.count == 4, "counting never blocks traffic")
    }
}
