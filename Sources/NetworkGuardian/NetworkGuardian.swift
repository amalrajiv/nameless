import Diagnostics

/// Events that close the gate at once and force a full re-verification (NET-02, NET-05).
public enum InvalidationReason: Int, Sendable {
    case systemWillSleep = 1
    case systemDidWake = 2
    case networkPathChanged = 3
    case tunnelStatusChanged = 4
    case userRequested = 5
}

/// Verifies the tunnel and opens or closes the navigation gate (NET-02).
///
/// This is a verifier and a gate, not a kill switch: it cannot stop packets. Enforcement is the
/// OS-level `includeAllNetworks` tunnel (spec §8.1). What it guarantees is that Nameless creates no
/// WebKit objects and starts no loads unless every check passes on fresh evidence.
public actor NetworkGuardian {
    public nonisolated let latch: GateLatch

    public private(set) var state: GuardianState = .unconfigured
    public private(set) var lastEvidence: TunnelEvidence?

    private let tunnel: any TunnelStatusSource
    private let exitVerifier: any ExitVerifier
    private let physicalProbe: any PhysicalInterfaceProbe
    private let thresholds: GateThresholds
    private let sourceTimeout: Duration
    private let clock = ContinuousClock()

    /// Bumped by every invalidation. A refresh that started before an invalidation is discarded,
    /// so evidence gathered before a sleep or path change can never open the gate afterwards.
    private var epoch: UInt64 = 0
    private var observers: [Int: AsyncStream<GuardianState>.Continuation] = [:]
    private var nextObserverID = 0

    public init(
        tunnel: any TunnelStatusSource,
        exitVerifier: any ExitVerifier,
        physicalProbe: any PhysicalInterfaceProbe,
        thresholds: GateThresholds = .default,
        sourceTimeout: Duration = .seconds(10),
        latch: GateLatch = GateLatch()
    ) {
        self.tunnel = tunnel
        self.exitVerifier = exitVerifier
        self.physicalProbe = physicalProbe
        self.thresholds = thresholds
        self.sourceTimeout = sourceTimeout
        self.latch = latch
    }

    /// A stream of state changes, starting with the current state.
    public func states() -> AsyncStream<GuardianState> {
        let (stream, continuation) = AsyncStream<GuardianState>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let id = nextObserverID
        nextObserverID += 1
        observers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    /// Failures that only mean "no answer yet".
    static let passing: Set<GateFailure> = [.handshakeUnknown, .exitUnverified, .ipv6Unverified, .negativeProbeUnknown, .invalidated]

    private var nextTicket: UInt64 = 0
    private var lastDecidedTicket: UInt64 = 0

    /// How many times a refresh re-collects when an invalidation lands mid-collection.
    static let maxCollectionAttempts = 3

    /// Collects fresh evidence and opens or closes the gate.
    @discardableResult
    public func refresh() async -> GuardianState {
        // Checks overlap (a wake causes several). Each takes a number when it starts collecting.
        var ticket = takeTicket()
        if !state.isProtected { publish(.verifying) }

        var startEpoch = epoch
        var evidence = await collectEvidence()
        var attempts = 1
        // An invalidation happened while we were collecting: that evidence predates it and is
        // discarded. Collect again (bounded) instead of waiting for the next periodic check.
        // (The invalidation closed the gate itself. If it is open now, a newer check opened it, and
        // closing it here would void the passes that pages took from that one.)
        while epoch != startEpoch {
            guard attempts < Self.maxCollectionAttempts else {
                guard ticket > lastDecidedTicket else { return state }
                publish(.blocked([.invalidated]))
                return state
            }
            attempts += 1
            ticket = takeTicket()
            startEpoch = epoch
            evidence = await collectEvidence()
        }

        // A check that started later has already decided: this evidence is older, whatever it says.
        guard ticket > lastDecidedTicket else { return state }
        lastDecidedTicket = ticket

        lastEvidence = evidence
        let decision = GatePolicy.evaluate(evidence, now: clock.now, thresholds: thresholds)

        switch decision {
        case .open:
            let expiry = evidence.collectedAt.advanced(by: thresholds.maxEvidenceAge)
            if latch.isOpen {
                // Judged now, not when this check started: another one may have opened the gate
                // since. Opening it again would void the passes that pages hold, and they would
                // stay blank without being told (found after waking, 14 Dec 2026).
                latch.extend(until: expiry)
            } else {
                // The evidence expired while the state still said "protected": observers must see
                // the gate close, or they would not know to take a new pass.
                if state.isProtected { publish(.blocked([.evidenceStale])) }
                latch.open(until: expiry)
                SecurityLog.record(.gateOpened)
            }
        case .closed:
            if latch.isOpen || state.isProtected { SecurityLog.record(.gateClosed) }
            latch.close()
        }

        publish(GuardianState.derive(status: evidence.connectionStatus, decision: decision))
        return state
    }

    private func takeTicket() -> UInt64 {
        nextTicket += 1
        return nextTicket
    }

    /// Closes the gate immediately. Call on sleep, wake, path change or tunnel status change,
    /// then call `refresh()` to re-verify.
    public func invalidate(_ reason: InvalidationReason) {
        epoch &+= 1
        latch.close()
        SecurityLog.record(.gateInvalidated, code: reason.rawValue)
        publish(.blocked([.invalidated]))
    }

    /// Re-verifies, and keeps re-verifying every `delay` (at most `attempts` times) while the tunnel
    /// is up but has not completed its first handshake. Since D-025 macOS reports "connected" before
    /// the relay has answered, so a single check right after a status change finds no handshake and
    /// the gate would otherwise wait for the next periodic check.
    ///
    /// The same goes for checks that got no answer yet (a network that is still coming up after a
    /// wake). Anything that is a finding rather than silence is not retried here.
    @discardableResult
    public func refreshUntilHandshake(attempts: Int = 15, delay: Duration = .seconds(2)) async -> GuardianState {
        var state = await refresh()
        var remaining = attempts
        while remaining > 0, case .blocked(let failures) = state, failures.isSubset(of: Self.passing), !Task.isCancelled {
            remaining -= 1
            try? await Task.sleep(for: delay)
            state = await refresh()
        }
        return state
    }

    /// Re-verifies every `interval` until the calling task is cancelled (NET-02: every 60 s).
    public func runPeriodicVerification(every interval: Duration = .seconds(60)) async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: interval)
        }
    }

    // MARK: - Private

    private func collectEvidence() async -> TunnelEvidence {
        let timeout = sourceTimeout
        let tunnel = self.tunnel
        let status = await withTimeout(timeout, fallback: .invalid) { await tunnel.connectionStatus() }
        let configuration = await withTimeout(timeout, fallback: .unavailable) { await tunnel.configurationReadBack() }

        // Do not send any app-owned probe traffic unless the OS reports the tunnel connected
        // (APP-03: every app-initiated request goes through the verified tunnel).
        guard status == .connected else {
            return TunnelEvidence(
                configuration: configuration, connectionStatus: status, handshakeAge: nil,
                exit: .unknown, ipv6: .unknown, negativeProbe: .unknown, collectedAt: clock.now
            )
        }

        let exitVerifier = self.exitVerifier
        let physicalProbe = self.physicalProbe
        async let handshake = withTimeout(timeout, fallback: nil) { await tunnel.handshakeAge() }
        async let exit = withTimeout(timeout, fallback: .unknown) { await exitVerifier.verifyExit() }
        async let ipv6 = withTimeout(timeout, fallback: .unknown) { await exitVerifier.verifyIPv6() }
        async let negative = withTimeout(timeout, fallback: .unknown) { await physicalProbe.probe() }

        return TunnelEvidence(
            configuration: configuration,
            connectionStatus: status,
            handshakeAge: await handshake,
            exit: await exit,
            ipv6: await ipv6,
            negativeProbe: await negative,
            collectedAt: clock.now
        )
    }

    private func publish(_ newState: GuardianState) {
        guard newState != state else { return }
        state = newState
        SecurityLog.record(.guardianStateChanged)
        for continuation in observers.values { continuation.yield(newState) }
    }

    private func removeObserver(_ id: Int) {
        observers[id] = nil
    }
}

/// Runs `operation`, returning `fallback` if it does not finish within `timeout`.
/// A timed-out check therefore reads as "unknown", which keeps the gate closed.
func withTimeout<T: Sendable>(
    _ timeout: Duration,
    fallback: T,
    operation: @escaping @Sendable () async -> T
) async -> T {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        if first == nil { SecurityLog.record(.evidenceCollectionTimedOut) }
        return first ?? fallback
    }
}
