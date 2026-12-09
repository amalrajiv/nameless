import NetworkGuardian

/// User-facing wording for Guardian states. Uses only the spec's allowed vocabulary
/// (configured, connected, verified, degraded, blocked) and never claims more than is verified.
enum GuardianText {
    static func title(for state: GuardianState) -> String {
        switch state {
        case .unconfigured: return "Blocked: VPN not configured"
        case .disconnected: return "Blocked: VPN disconnected"
        case .connecting: return "Blocked: VPN connecting"
        case .verifying: return "Blocked: verifying tunnel"
        case .reconnecting: return "Blocked: VPN reconnecting"
        case .blocked: return "Blocked: tunnel not verified"
        case .protected: return "Tunnel verified"
        }
    }

    static func explanation(for state: GuardianState) -> String {
        switch state {
        case .unconfigured:
            return "No VPN tunnel is configured. This development build does not include the Nameless packet-tunnel System Extension yet, so browsing stays blocked."
        case .disconnected:
            return "The VPN tunnel is disconnected. Nameless never uses your normal network connection."
        case .connecting, .reconnecting:
            return "The VPN tunnel is connecting. Browsing resumes only after the tunnel is verified."
        case .verifying:
            return "Nameless is checking the tunnel."
        case .blocked:
            return "The VPN reports a connection, but Nameless could not verify it."
        case .protected:
            return "The tunnel passed every check."
        }
    }

    static func failures(for state: GuardianState) -> [String] {
        guard case .blocked(let set) = state else { return [] }
        return set.sorted().map(describe)
    }

    static func describe(_ failure: GateFailure) -> String {
        switch failure {
        case .noEvidence: return "No tunnel checks have run yet."
        case .evidenceStale: return "The last tunnel check is too old."
        case .configurationUnavailable: return "The VPN configuration could not be read back."
        case .configurationMismatch: return "The VPN configuration does not match the required secure settings."
        case .tunnelNotConnected: return "The system does not report the tunnel as connected."
        case .handshakeUnknown: return "The time of the last WireGuard handshake is unknown."
        case .handshakeStale: return "The last WireGuard handshake is too old."
        case .exitUnverified: return "The Mullvad exit check did not complete."
        case .exitNotMullvad: return "The exit check did not confirm a Mullvad exit."
        case .ipv6Unverified: return "IPv6 behaviour has not been verified."
        case .ipv6NativeEgress: return "IPv6 traffic left outside the tunnel."
        case .negativeProbeUnknown: return "The direct-network leak probe did not complete."
        case .negativeProbeReachedNetwork: return "A direct-network probe reached the internet outside the tunnel."
        case .invalidated: return "Sleep, wake or a network change requires the tunnel to be checked again."
        }
    }
}
