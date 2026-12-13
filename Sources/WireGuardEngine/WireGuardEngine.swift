public import Foundation
public import WireGuardConfig
import NamelessWGFFI

/// What the data plane must do with the engine's output.
public enum EngineAction: Sendable, Hashable {
    /// Send this UDP datagram to the relay.
    case sendToRelay(Data)
    /// Write this decrypted IP packet to the tunnel interface.
    case deliverToTunnel(Data)
}

/// The WireGuard state machine as the packet-tunnel provider sees it. Keeps engine-specific types
/// out of the provider (spec §17.3) and lets the data plane be tested with a fake.
///
/// Not thread-safe: call from one serial queue.
public protocol WireGuardEngine: AnyObject {
    /// Encrypts one IP packet from the tunnel interface.
    func outgoing(_ ipPacket: Data) -> [EngineAction]
    /// Handles one UDP datagram from the relay, including flushing packets queued during a handshake.
    func incoming(_ datagram: Data) -> [EngineAction]
    /// Runs timers (keepalive, rekey, retransmit). Call every 100–250 ms.
    func tick() -> [EngineAction]
    /// A handshake initiation to send now, if none is in flight.
    func forceHandshake() -> [EngineAction]
    /// Time since the last completed handshake, or `nil` with no session (NET-02 (c)).
    var handshakeAge: Duration? { get }
    /// Drops all sessions; the next packet starts a fresh handshake (used after wake).
    func reset()
    /// Datagrams or packets the engine rejected (bad MAC, replay, decryption failure).
    var rejectedCount: Int { get }
}

/// `WireGuardEngine` backed by GotaTun 0.11.0 through `Engine/nameless-wg-ffi`.
public final class GotaTunEngine: WireGuardEngine {
    private let handle: OpaquePointer
    private let mtu: UInt16
    /// Reused output buffer: large enough for any datagram at the supported MTUs.
    private var buffer = [UInt8](repeating: 0, count: 65_535)
    public private(set) var rejectedCount = 0

    /// Returns `nil` if the bridge refuses the keys.
    public init?(privateKey: WireGuardKey, peerPublicKey: WireGuardKey, presharedKey: WireGuardKey?,
                 persistentKeepalive: UInt16, mtu: Int) {
        let made: OpaquePointer? = privateKey.rawValue.withUnsafeBytes { priv in
            peerPublicKey.rawValue.withUnsafeBytes { peer in
                if let presharedKey {
                    return presharedKey.rawValue.withUnsafeBytes { psk in
                        nwg_tunnel_new(priv.bindMemory(to: UInt8.self).baseAddress,
                                       peer.bindMemory(to: UInt8.self).baseAddress,
                                       psk.bindMemory(to: UInt8.self).baseAddress, persistentKeepalive)
                    }
                }
                return nwg_tunnel_new(priv.bindMemory(to: UInt8.self).baseAddress,
                                      peer.bindMemory(to: UInt8.self).baseAddress, nil, persistentKeepalive)
            }
        }
        guard let made else { return nil }
        handle = made
        self.mtu = UInt16(clamping: mtu)
    }

    /// Convenience for a vetted configuration.
    public convenience init?(config: WireGuardConfiguration, plan: TunnelNetworkPlan) {
        self.init(privateKey: config.interface.privateKey, peerPublicKey: config.peer.publicKey,
                  presharedKey: config.peer.presharedKey, persistentKeepalive: plan.persistentKeepalive, mtu: plan.mtu)
    }

    deinit { nwg_tunnel_free(handle) }

    public func outgoing(_ ipPacket: Data) -> [EngineAction] {
        guard !ipPacket.isEmpty else { return [] }
        let result = ipPacket.withUnsafeBytes { input in
            buffer.withUnsafeMutableBufferPointer { out in
                nwg_tunnel_outgoing(handle, input.bindMemory(to: UInt8.self).baseAddress, input.count,
                                    mtu, out.baseAddress, out.count)
            }
        }
        return actions(from: result)
    }

    public func incoming(_ datagram: Data) -> [EngineAction] {
        guard !datagram.isEmpty else { return [] }
        let result = datagram.withUnsafeBytes { input in
            buffer.withUnsafeMutableBufferPointer { out in
                nwg_tunnel_incoming(handle, input.bindMemory(to: UInt8.self).baseAddress, input.count,
                                    mtu, out.baseAddress, out.count)
            }
        }
        var actions = actions(from: result)
        if result.kind == NWGResultKindWriteToNetwork {
            actions += drainQueued()
        }
        return actions
    }

    public func tick() -> [EngineAction] {
        let result = buffer.withUnsafeMutableBufferPointer { nwg_tunnel_tick(handle, $0.baseAddress, $0.count) }
        return actions(from: result)
    }

    public func forceHandshake() -> [EngineAction] {
        let result = buffer.withUnsafeMutableBufferPointer { nwg_tunnel_force_handshake(handle, $0.baseAddress, $0.count) }
        return actions(from: result)
    }

    public var handshakeAge: Duration? {
        let ms = nwg_tunnel_handshake_age_ms(handle)
        return ms < 0 ? nil : .milliseconds(ms)
    }

    public func reset() { nwg_tunnel_reset(handle) }

    private func drainQueued() -> [EngineAction] {
        var result: [EngineAction] = []
        while true {
            let next = buffer.withUnsafeMutableBufferPointer { nwg_tunnel_next_queued(handle, $0.baseAddress, $0.count) }
            let actions = actions(from: next)
            if actions.isEmpty { break }
            result += actions
        }
        return result
    }

    private func actions(from result: NWGResult) -> [EngineAction] {
        switch result.kind {
        case NWGResultKindWriteToNetwork:
            return [.sendToRelay(Data(buffer[0..<result.len]))]
        case NWGResultKindWriteToTunnel:
            return [.deliverToTunnel(Data(buffer[0..<result.len]))]
        case NWGResultKindError:
            rejectedCount += 1
            return []
        default:
            return []
        }
    }
}
