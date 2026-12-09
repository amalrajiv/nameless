import Testing
@testable import NetworkGuardian

/// NET-02: the gate opens only when all six checks pass on fresh evidence.
@Suite("GatePolicy (NET-02)")
struct GatePolicyTests {
    let clock = ContinuousClock()

    func healthy(at instant: ContinuousClock.Instant) -> TunnelEvidence {
        TunnelEvidence(
            configuration: .matches, connectionStatus: .connected, handshakeAge: .seconds(10),
            exit: .mullvadExit, ipv6: .routedThroughMullvad, negativeProbe: .blockedAsExpected,
            collectedAt: instant
        )
    }

    @Test func opensOnlyWhenEveryCheckPasses() {
        let now = clock.now
        #expect(GatePolicy.evaluate(healthy(at: now), now: now) == .open)
    }

    @Test func noEvidenceIsClosed() {
        #expect(GatePolicy.evaluate(nil, now: clock.now) == .closed([.noEvidence]))
    }

    @Test func ipv6NoEgressIsAcceptable() {
        let now = clock.now
        var e = healthy(at: now)
        e.ipv6 = .noEgress
        #expect(GatePolicy.evaluate(e, now: now) == .open)
    }

    @Test func configurationFailures() {
        let now = clock.now
        var e = healthy(at: now)
        e.configuration = .unavailable
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.configurationUnavailable]))
        e.configuration = .mismatch(fields: ["includeAllNetworks"])
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.configurationMismatch]))
    }

    @Test(arguments: [VPNConnectionStatus.invalid, .disconnected, .connecting, .reasserting, .disconnecting])
    func anyStatusOtherThanConnectedCloses(status: VPNConnectionStatus) {
        let now = clock.now
        var e = healthy(at: now)
        e.connectionStatus = status
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.tunnelNotConnected]))
    }

    @Test func handshakeUnknownOrStaleCloses() {
        let now = clock.now
        var e = healthy(at: now)
        e.handshakeAge = nil
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.handshakeUnknown]))
        e.handshakeAge = .seconds(181)
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.handshakeStale]))
        e.handshakeAge = .seconds(-1)
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.handshakeStale]))
        e.handshakeAge = .seconds(180)
        #expect(GatePolicy.evaluate(e, now: now) == .open)
    }

    @Test func exitChecks() {
        let now = clock.now
        var e = healthy(at: now)
        e.exit = .notMullvadExit
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.exitNotMullvad]))
        e.exit = .unknown
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.exitUnverified]))
    }

    @Test func ipv6NativeEgressOrUnknownCloses() {
        let now = clock.now
        var e = healthy(at: now)
        e.ipv6 = .nativeEgress
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.ipv6NativeEgress]))
        e.ipv6 = .unknown
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.ipv6Unverified]))
    }

    @Test func negativeProbeThatReachesTheNetworkCloses() {
        let now = clock.now
        var e = healthy(at: now)
        e.negativeProbe = .reachedNetwork
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.negativeProbeReachedNetwork]))
        e.negativeProbe = .unknown
        #expect(GatePolicy.evaluate(e, now: now) == .closed([.negativeProbeUnknown]))
    }

    @Test func staleOrFutureEvidenceCloses() {
        let now = clock.now
        let old = healthy(at: now.advanced(by: .seconds(-91)))
        #expect(GatePolicy.evaluate(old, now: now) == .closed([.evidenceStale]))
        let future = healthy(at: now.advanced(by: .seconds(5)))
        #expect(GatePolicy.evaluate(future, now: now) == .closed([.evidenceStale]))
    }

    @Test func reportsEveryFailureAtOnce() {
        let now = clock.now
        let e = TunnelEvidence(
            configuration: .unavailable, connectionStatus: .invalid, handshakeAge: nil,
            exit: .unknown, ipv6: .unknown, negativeProbe: .unknown, collectedAt: now
        )
        #expect(GatePolicy.evaluate(e, now: now) == .closed([
            .configurationUnavailable, .tunnelNotConnected, .handshakeUnknown,
            .exitUnverified, .ipv6Unverified, .negativeProbeUnknown,
        ]))
    }

    @Test func onlyAnOpenDecisionDerivesProtected() {
        #expect(GuardianState.derive(status: .connected, decision: .open) == .protected)
        #expect(GuardianState.derive(status: .connected, decision: .closed([.exitUnverified])) == .blocked([.exitUnverified]))
        #expect(GuardianState.derive(status: .invalid, decision: .closed([])) == .unconfigured)
        #expect(GuardianState.derive(status: .reasserting, decision: .closed([])) == .reconnecting)
        #expect(GuardianState.derive(status: .connecting, decision: .closed([])) == .connecting)
        #expect(GuardianState.derive(status: .disconnecting, decision: .closed([])) == .disconnected)
    }
}
