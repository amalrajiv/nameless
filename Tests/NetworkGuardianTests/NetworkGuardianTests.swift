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

    /// Evidence collected before a sleep or path change must not open the gate afterwards.
    @Test func refreshRacingAnInvalidationIsDiscarded() async {
        var values = FakeTunnel.Values()
        values.exitDelay = .milliseconds(300)
        let guardian = NetworkGuardian.withFake(FakeTunnel(values))

        async let refreshed = guardian.refresh()
        try? await Task.sleep(for: .milliseconds(50))
        await guardian.invalidate(.systemWillSleep)
        let state = await refreshed

        #expect(state == .blocked([.invalidated]))
        #expect(guardian.latch.isOpen == false)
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
