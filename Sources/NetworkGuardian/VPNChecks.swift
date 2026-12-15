/// The six checks a tunnel must pass before anything loads (NET-02), as the user sees them in setup.
public enum VPNCheck: CaseIterable, Sendable {
    case configuration, connected, handshake, exit, ipv6, noBypass

    public enum Result: Sendable, Equatable {
        case passed
        case waiting
        /// The check ran and the answer was wrong, which is worth knowing about, not waiting for.
        case failed
    }

    /// What `state` says about this check. Only an open gate passes them all.
    public func result(in state: GuardianState) -> Result {
        switch state {
        case .protected: return .passed
        case .blocked(let failures):
            if !failures.isDisjoint(with: [.noEvidence, .evidenceStale, .invalidated]) { return .waiting }
            if !failures.isDisjoint(with: wrongAnswers) { return .failed }
            return failures.isDisjoint(with: unknowns) ? .passed : .waiting
        default: return .waiting
        }
    }

    private var wrongAnswers: Set<GateFailure> {
        switch self {
        case .configuration: [.configurationMismatch]
        case .connected, .handshake: []
        case .exit: [.exitNotMullvad]
        case .ipv6: [.ipv6NativeEgress]
        case .noBypass: [.negativeProbeReachedNetwork]
        }
    }

    private var unknowns: Set<GateFailure> {
        switch self {
        case .configuration: [.configurationUnavailable]
        case .connected: [.tunnelNotConnected]
        case .handshake: [.handshakeUnknown, .handshakeStale]
        case .exit: [.exitUnverified]
        case .ipv6: [.ipv6Unverified]
        case .noBypass: [.negativeProbeUnknown]
        }
    }
}
