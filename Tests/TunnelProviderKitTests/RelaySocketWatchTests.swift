import Testing
@testable import TunnelProviderKit

@Suite("When to replace the relay socket (NET-05)")
struct RelaySocketWatchTests {
    let start = ContinuousClock.now

    private func opened() -> RelaySocketWatch {
        var watch = RelaySocketWatch()
        watch.opened(at: start)
        return watch
    }

    @Test func aWorkingSocketIsKept() {
        let watch = opened()
        #expect(!watch.shouldReopen(now: start + .seconds(1), handshakeAge: nil))
        #expect(!watch.shouldReopen(now: start + .seconds(3600), handshakeAge: .seconds(119)))
    }

    /// The bug: the socket died but `NWConnection` stayed ready. A failed send is enough, even
    /// though the last handshake is still recent.
    @Test func aDeadSocketIsReplacedDespiteARecentHandshake() {
        var watch = opened()
        watch.socketIsUnusable()
        #expect(watch.shouldReopen(now: start + .seconds(30), handshakeAge: .seconds(5)))
    }

    @Test func manyFailuresReplaceItAtMostOncePerSecond() {
        var watch = opened()
        for _ in 0..<100 { watch.socketIsUnusable() }
        #expect(!watch.shouldReopen(now: start + .milliseconds(500), handshakeAge: nil))
        #expect(watch.shouldReopen(now: start + .seconds(1), handshakeAge: nil))
        watch.opened(at: start + .seconds(1))
        #expect(!watch.shouldReopen(now: start + .seconds(3), handshakeAge: nil), "the new socket starts clean")
    }

    @Test func silenceFromTheRelayReplacesItEvenWithNoError() {
        let watch = opened()
        #expect(!watch.shouldReopen(now: start + .seconds(14), handshakeAge: nil))
        #expect(watch.shouldReopen(now: start + .seconds(15), handshakeAge: nil))
        #expect(watch.shouldReopen(now: start + .seconds(600), handshakeAge: .seconds(151)))
    }

    /// It must act before the gate closes for an old handshake (180 s), or every lost rekey would
    /// blank the browser.
    @Test func theStaleLimitIsBetweenTheRekeyAndTheGateLimit() {
        #expect(RelaySocketWatch.staleHandshake > .seconds(120))
        #expect(RelaySocketWatch.staleHandshake < .seconds(180))
    }

    @Test func nothingHappensBeforeTheFirstSocket() {
        #expect(!RelaySocketWatch().shouldReopen(now: start, handshakeAge: nil))
    }
}
