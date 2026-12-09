/// Network Guardian states (spec §17.4):
/// `unconfigured → disconnected → connecting → verifying → protected`, and `blocked` or
/// `reconnecting` on any failure. Only `.protected` corresponds to an open gate.
public enum GuardianState: Sendable, Hashable {
    case unconfigured
    case disconnected
    case connecting
    case verifying
    case protected
    case reconnecting
    case blocked(Set<GateFailure>)

    public var isProtected: Bool { self == .protected }

    /// Derives the displayed state from the latest tunnel status and gate decision.
    /// An open decision is the only path to `.protected`.
    public static func derive(status: VPNConnectionStatus, decision: GateDecision) -> GuardianState {
        if case .open = decision { return .protected }
        let failures: Set<GateFailure>
        if case .closed(let set) = decision { failures = set } else { failures = [] }

        switch status {
        case .invalid: return .unconfigured
        case .disconnected, .disconnecting: return .disconnected
        case .connecting: return .connecting
        case .reasserting: return .reconnecting
        case .connected: return .blocked(failures)
        }
    }
}
