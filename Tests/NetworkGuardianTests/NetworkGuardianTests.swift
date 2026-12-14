import Testing
import GuardianTestSupport
@testable import NetworkGuardian

@Suite("NetworkGuardian (NET-02, NET-05, D-006)")
struct NetworkGuardianTests {
    @Test func productionWiringNeverOpens() async {
        let guardian = NetworkGuardian(
            tunnel: UnavailableTunnelStatusSource(),
            exitVerifier: UnavailableExitVerifier(),
            physicalProbe: UnavailablePhysicalInterfaceProbe()
        )
        let state = await guardian.refresh()
        #expect(state == .unconfigured)
        #expect(guardian.latch.currentPass() == nil)
    }

    /// After a wake several checks run at once. A page takes its pass when the first one opens the
    /// gate; the others must not void it, because nothing would tell the page (it stayed blank).
    @Test func overlappingChecksDoNotVoidAPass() async throws {
        var values = FakeTunnel.Values()
        values.exitDelay = .milliseconds(60)
        let fake = FakeTunnel(values)
        let guardian = NetworkGuardian.withFake(fake)
        let slow = (0..<4).map { _ in Task { await guardian.refresh() } }
        try await Task.sleep(for: .milliseconds(20))
        fake.update { $0.exitDelay = .zero }
        #expect(await guardian.refresh() == .protected)
        let pass = try #require(guardian.latch.currentPass())
        for task in slow { #expect(await task.value == .protected) }
        #expect(guardian.latch.isValid(pass), "the page's pass must survive the checks that finish later")
        #expect(await guardian.refresh() == .protected)
        #expect(guardian.latch.isValid(pass))
    }

    /// A check that began before the network was back must not close what a newer one opened.
    @Test func anOlderCheckCannotOverruleANewerOne() async throws {
        var values = FakeTunnel.Values()
        values.exitDelay = .milliseconds(100)
        values.handshakeAge = nil
        let fake = FakeTunnel(values)
        let guardian = NetworkGuardian.withFake(fake)
        let older = Task { await guardian.refresh() }
        try await Task.sleep(for: .milliseconds(30))
        fake.update { $0.exitDelay = .zero; $0.handshakeAge = .seconds(1) }
        #expect(await guardian.refresh() == .protected)
        let pass = try #require(guardian.latch.currentPass())
        #expect(await older.value == .protected)
        #expect(guardian.latch.isValid(pass))
        // But a newer failure always closes it.
        fake.update { $0.exit = .notMullvadExit }
        #expect(await guardian.refresh() != .protected)
        #expect(guardian.latch.currentPass() == nil)
    }

    /// A check interrupted by a network change starts over; meanwhile a newer one may have opened the
    /// gate, and that must stand.
    @Test func anInterruptedCheckDoesNotCloseWhatANewerOneOpened() async throws {
        var values = FakeTunnel.Values()
        values.exitDelay = .milliseconds(120)
        let fake = FakeTunnel(values)
        let guardian = NetworkGuardian.withFake(fake)
        let interrupted = Task { await guardian.refresh() }
        try await Task.sleep(for: .milliseconds(30))
        await guardian.invalidate(.networkPathChanged)
        #expect(guardian.latch.currentPass() == nil)
        fake.update { $0.exitDelay = .zero }
        #expect(await guardian.refresh() == .protected)
        let pass = try #require(guardian.latch.currentPass())
        #expect(await interrupted.value == .protected)
        #expect(guardian.latch.isValid(pass))
    }

    /// The gate expired unnoticed (checks delayed past its lifetime). Reopening voids every pass, so
    /// observers must see it close first.
    @Test(.timeLimit(.minutes(1))) func reopeningAfterExpiryIsAnnounced() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel(), thresholds: GateThresholds(maxEvidenceAge: .milliseconds(150)))
        var states: [GuardianState] = []
        let stream = await guardian.states()
        #expect(await guardian.refresh() == .protected)
        try await Task.sleep(for: .milliseconds(250))
        #expect(guardian.latch.currentPass() == nil, "expired")
        #expect(await guardian.refresh() == .protected)
        for await state in stream {
            states.append(state)
            if states.filter(\.isProtected).count == 2 { break }
        }
        let first = try #require(states.firstIndex(of: .protected))
        #expect(states[states.index(after: first)] == .blocked([.evidenceStale]))
    }

    @Test func aCheckWithoutAnswersIsRetriedButAFindingIsNot() async {
        var values = FakeTunnel.Values()
        values.exit = .unknown
        values.negative = .unknown
        let fake = FakeTunnel(values)
        let guardian = NetworkGuardian.withFake(fake)
        let settle = Task { await guardian.refreshUntilHandshake(attempts: 50, delay: .milliseconds(10)) }
        try? await Task.sleep(for: .milliseconds(60))
        fake.update { $0.exit = .mullvadExit; $0.negative = .blockedAsExpected }
        #expect(await settle.value == .protected)

        fake.update { $0.exit = .notMullvadExit }
        let before = fake.exitCheckCount
        _ = await guardian.refreshUntilHandshake(attempts: 50, delay: .milliseconds(10))
        #expect(fake.exitCheckCount == before + 1)
    }

    /// D-025: "connected" can arrive before the first handshake. The gate must open soon after the
    /// handshake completes, not at the next 60-second check, and must stay closed until then.
    @Test func gateOpensSoonAfterALateHandshake() async {
        var values = FakeTunnel.Values()
        values.handshakeAge = nil
        let fake = FakeTunnel(values)
        let guardian = NetworkGuardian.withFake(fake)
        let settle = Task { await guardian.refreshUntilHandshake(attempts: 20, delay: .milliseconds(20)) }
        try? await Task.sleep(for: .milliseconds(70))
        #expect(guardian.latch.currentPass() == nil, "no handshake yet: the gate must stay closed")
        fake.update { $0.handshakeAge = .seconds(1) }
        #expect(await settle.value == .protected)
        #expect(guardian.latch.currentPass() != nil)
    }

    @Test func aRelayThatNeverAnswersKeepsTheGateClosedAndStopsRetrying() async {
        var values = FakeTunnel.Values()
        values.handshakeAge = nil
        let guardian = NetworkGuardian.withFake(FakeTunnel(values))
        let state = await guardian.refreshUntilHandshake(attempts: 3, delay: .milliseconds(5))
        #expect(state == .blocked([.handshakeUnknown]))
        #expect(guardian.latch.currentPass() == nil)
    }

    @Test func healthyTunnelOpensTheLatch() async {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        #expect(await guardian.refresh() == .protected)
        #expect(guardian.latch.currentPass() != nil)
    }

    @Test func noProbeTrafficUnlessTunnelReportsConnected() async {
        var values = FakeTunnel.Values()
        values.status = .connecting
        let fake = FakeTunnel(values)
        let guardian = NetworkGuardian.withFake(fake)
        #expect(await guardian.refresh() == .connecting)
        #expect(fake.exitCheckCount == 0)
        #expect(guardian.latch.isOpen == false)
    }

    @Test func invalidateClosesGateImmediatelyAndKillsPasses() async {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let pass = try! #require(guardian.latch.currentPass())

        await guardian.invalidate(.networkPathChanged)
        #expect(guardian.latch.isOpen == false)
        #expect(guardian.latch.isValid(pass) == false)
        #expect(await guardian.state == .blocked([.invalidated]))

        // Re-verification opens a new period; the old pass stays dead.
        await guardian.refresh()
        #expect(guardian.latch.isOpen)
        #expect(guardian.latch.isValid(pass) == false)
    }

    @Test func tunnelFailureAfterProtectedCloses() async {
        let fake = FakeTunnel()
        let guardian = NetworkGuardian.withFake(fake)
        await guardian.refresh()
        fake.update { $0.exit = .notMullvadExit }
        #expect(await guardian.refresh() == .blocked([.exitNotMullvad]))
        #expect(guardian.latch.isOpen == false)
    }

    @Test func timedOutCheckCountsAsUnknown() async {
        var values = FakeTunnel.Values()
        values.exitDelay = .seconds(5)
        let guardian = NetworkGuardian.withFake(FakeTunnel(values), sourceTimeout: .milliseconds(100))
        #expect(await guardian.refresh() == .blocked([.exitUnverified]))
        #expect(guardian.latch.isOpen == false)
    }

    /// Evidence collected before a sleep or path change must not open the gate. The refresh
    /// re-collects instead, so the gate opens only on evidence gathered after the change.
    @Test func refreshRacingAnInvalidationRecollects() async {
        var values = FakeTunnel.Values()
        values.exitDelay = .milliseconds(300)
        let fake = FakeTunnel(values)
        let guardian = NetworkGuardian.withFake(fake)

        async let refreshed = guardian.refresh()
        try? await Task.sleep(for: .milliseconds(50))
        await guardian.invalidate(.systemWillSleep)
        let state = await refreshed

        #expect(fake.exitCheckCount == 2, "the pre-invalidation evidence was discarded and collected again")
        #expect(state == .protected)
    }

    /// A tunnel whose state keeps changing never opens the gate on stale evidence.
    @Test func endlessInvalidationsKeepTheGateClosed() async {
        var values = FakeTunnel.Values()
        values.exitDelay = .milliseconds(200)
        let fake = FakeTunnel(values)
        let guardian = NetworkGuardian.withFake(fake)

        let invalidator = Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(60))
                await guardian.invalidate(.networkPathChanged)
            }
        }
        let state = await guardian.refresh()
        invalidator.cancel()

        #expect(state == .blocked([.invalidated]))
        #expect(guardian.latch.isOpen == false)
        #expect(fake.exitCheckCount == NetworkGuardian.maxCollectionAttempts)
    }

    @Test func stateStreamReportsTransitions() async {
        let fake = FakeTunnel()
        let guardian = NetworkGuardian.withFake(fake)
        let stream = await guardian.states()
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == .unconfigured)
        await guardian.refresh()
        #expect(await iterator.next() == .verifying)
        #expect(await iterator.next() == .protected)
    }
}

@Suite("GateLatch")
struct GateLatchTests {
    @Test func closedByDefault() {
        let latch = GateLatch()
        #expect(latch.currentPass() == nil)
        #expect(latch.isOpen == false)
    }

    @Test func expiresWithoutRefresh() async throws {
        let latch = GateLatch()
        latch.open(until: ContinuousClock.now.advanced(by: .milliseconds(50)))
        #expect(latch.isOpen)
        try await Task.sleep(for: .milliseconds(80))
        #expect(latch.isOpen == false)
    }

    @Test func passFromAnotherLatchIsInvalid() {
        let a = GateLatch(), b = GateLatch()
        let until = ContinuousClock.now.advanced(by: .seconds(30))
        a.open(until: until)
        b.open(until: until)
        let pass = a.currentPass()!
        #expect(a.isValid(pass))
        #expect(b.isValid(pass) == false)
    }

    @Test func extendKeepsGeneration() {
        let latch = GateLatch()
        latch.open(until: ContinuousClock.now.advanced(by: .seconds(30)))
        let pass = latch.currentPass()!
        latch.extend(until: ContinuousClock.now.advanced(by: .seconds(60)))
        #expect(latch.isValid(pass))
        latch.close()
        latch.extend(until: ContinuousClock.now.advanced(by: .seconds(60)))
        #expect(latch.isOpen == false)
    }
}
