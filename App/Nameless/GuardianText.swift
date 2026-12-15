import BrowserCore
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

    /// For the address bar, where space is short.
    static func badge(for state: GuardianState) -> String {
        switch state {
        case .unconfigured: return "VPN not set up"
        case .disconnected: return "VPN is off"
        case .connecting: return "VPN connecting"
        case .verifying: return "Checking the VPN"
        case .reconnecting: return "VPN reconnecting"
        case .blocked: return "VPN not verified"
        case .protected: return "VPN verified"
        }
    }

    /// The six checks, as setup lists them.
    static func check(_ check: VPNCheck) -> String {
        switch check {
        case .configuration: return "The configuration is the one you chose"
        case .connected: return "Connected to your Mullvad server"
        case .handshake: return "The server answered moments ago"
        case .exit: return "Mullvad sees you as one of its users"
        case .ipv6: return "IPv6 cannot leave outside the tunnel"
        case .noBypass: return "Nothing gets out without the tunnel"
        }
    }

    static func explanation(for state: GuardianState) -> String {
        switch state {
        case .unconfigured:
            return "No VPN tunnel is set up yet. Follow the steps below to install the tunnel and connect to your Mullvad relay."
        case .disconnected:
            return "The VPN tunnel is disconnected. Nameless never uses your normal network connection."
        case .connecting, .reconnecting:
            return "The VPN tunnel is connecting. Browsing resumes only after the tunnel is verified."
        case .verifying:
            return "Nameless is checking the tunnel."
        case .blocked:
            return "The VPN reports a connection, but Nameless has not verified it. Browsing opens only after every check below passes."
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

/// Wording for native error pages. Never offers to bypass a security failure.
enum ErrorText {
    struct Text {
        let title: String
        let detail: String
        let symbol: String
        let canRetry: Bool
    }

    static func describe(_ failure: NavigationFailure) -> Text {
        switch failure {
        case .blocked(let reason):
            return Text(title: "Nameless blocked this page", detail: blockDetail(reason), symbol: "hand.raised.fill", canRetry: false)
        case .insecureConnection:
            return Text(title: "This connection isn't secure",
                        detail: "The site's certificate or encryption failed Nameless's checks. Someone may be intercepting the connection. There is no way to continue to this site.",
                        symbol: "lock.slash.fill", canRetry: true)
        case .httpsUnavailable:
            return Text(title: "This site doesn't support a secure connection",
                        detail: "Nameless only opens pages over HTTPS. This site could not be reached securely, so nothing was loaded over an unencrypted connection.",
                        symbol: "lock.slash", canRetry: true)
        case .unreachable:
            return Text(title: "Can't reach this site",
                        detail: "The site could not be found or did not respond through the tunnel.",
                        symbol: "wifi.exclamationmark", canRetry: true)
        case .contentProcessTerminated:
            return Text(title: "This page stopped unexpectedly",
                        detail: "The page's web content process ended. Nameless does not reload it automatically, because a crash can be the result of an attack.",
                        symbol: "exclamationmark.octagon", canRetry: true)
        case .other:
            return Text(title: "This page could not be loaded", detail: "Loading failed.", symbol: "exclamationmark.triangle", canRetry: true)
        }
    }

    static func blockDetail(_ reason: NavigationBlockReason) -> String {
        switch reason {
        case .gateClosed, .capsuleNotActive:
            return "The VPN tunnel is not verified, so nothing can load."
        case .disallowedScheme:
            return "This kind of address (for example data:, javascript: or file:) cannot be opened as a page."
        case .localNetworkHost:
            return "Web pages cannot reach your Mac, your router or other devices on your local network. Addresses written as IPv6 numbers are refused too, because one of them is your Mac's own."
        case .onionOutsideTorMode:
            return "Onion addresses only work in Tor mode, which Nameless does not have yet. Use Tor Browser instead."
        case .missingHost:
            return "The address has no host name."
        case .userInfoInURL:
            return "The address contains a user name or password, a common way to disguise where a link really goes."
        case .externalSchemeWithoutGesture:
            return "The page tried to open another app by itself. Nameless asks only when you click the link yourself."
        case .webDisabled:
            return "This test build cannot open web addresses."
        }
    }
}
