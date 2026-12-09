/// Why the gate is closed. Several can apply at once; the UI lists all of them.
public enum GateFailure: String, Sendable, Hashable, CaseIterable, Comparable {
    case noEvidence
    case evidenceStale
    case configurationUnavailable
    case configurationMismatch
    case tunnelNotConnected
    case handshakeUnknown
    case handshakeStale
    case exitUnverified
    case exitNotMullvad
    case ipv6Unverified
    case ipv6NativeEgress
    case negativeProbeUnknown
    case negativeProbeReachedNetwork
    /// Set by `NetworkGuardian.invalidate` until a full re-verification completes.
    case invalidated

    public static func < (lhs: GateFailure, rhs: GateFailure) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

public enum GateDecision: Sendable, Hashable {
    case open
    case closed(Set<GateFailure>)

    public var isOpen: Bool { self == .open }
}

/// Thresholds from NET-02. Engineering proposals, kept in one place so tests pin them.
public struct GateThresholds: Sendable, Hashable {
    /// "Target age under 3 minutes while traffic is active."
    public var maxHandshakeAge: Duration
    /// Checks rerun every 60 s; evidence older than this is treated as unknown.
    public var maxEvidenceAge: Duration

    public init(maxHandshakeAge: Duration = .seconds(180), maxEvidenceAge: Duration = .seconds(90)) {
        self.maxHandshakeAge = maxHandshakeAge
        self.maxEvidenceAge = maxEvidenceAge
    }

    public static let `default` = GateThresholds()
}

/// The pure decision function behind NET-02. The gate opens only when all six checks
/// (a)–(f) pass on fresh evidence. Anything unknown, stale or inconsistent keeps it closed.
public enum GatePolicy {
    public static func evaluate(
        _ evidence: TunnelEvidence?,
        now: ContinuousClock.Instant,
        thresholds: GateThresholds = .default
    ) -> GateDecision {
        guard let evidence else { return .closed([.noEvidence]) }

        var failures = Set<GateFailure>()

        let age = evidence.collectedAt.duration(to: now)
        // Negative age means the evidence claims to come from the future: treat as stale.
        if age > thresholds.maxEvidenceAge || age < .zero {
            failures.insert(.evidenceStale)
        }

        switch evidence.configuration {
        case .matches: break
        case .mismatch: failures.insert(.configurationMismatch)
        case .unavailable: failures.insert(.configurationUnavailable)
        }

        if evidence.connectionStatus != .connected {
            failures.insert(.tunnelNotConnected)
        }

        switch evidence.handshakeAge {
        case nil:
            failures.insert(.handshakeUnknown)
        case let handshake? where handshake < .zero || handshake > thresholds.maxHandshakeAge:
            failures.insert(.handshakeStale)
        default:
            break
        }

        switch evidence.exit {
        case .mullvadExit: break
        case .notMullvadExit: failures.insert(.exitNotMullvad)
        case .unknown: failures.insert(.exitUnverified)
        }

        switch evidence.ipv6 {
        case .routedThroughMullvad, .noEgress: break
        case .nativeEgress: failures.insert(.ipv6NativeEgress)
        case .unknown: failures.insert(.ipv6Unverified)
        }

        switch evidence.negativeProbe {
        case .blockedAsExpected: break
        case .reachedNetwork: failures.insert(.negativeProbeReachedNetwork)
        case .unknown: failures.insert(.negativeProbeUnknown)
        }

        return failures.isEmpty ? .open : .closed(failures)
    }
}
