// TEST DOUBLES ONLY. This target is not a product and must never be linked into the app.
import Synchronization
public import NetworkGuardian

/// A controllable fake tunnel. Defaults describe a fully healthy, verified tunnel.
public final class FakeTunnel: TunnelStatusSource, ExitVerifier, PhysicalInterfaceProbe, Sendable {
    public struct Values: Sendable {
        public var status: VPNConnectionStatus = .connected
        public var configuration: ConfigurationCheck = .matches
        public var handshakeAge: Duration? = .seconds(5)
        public var exit: ExitVerification = .mullvadExit
        public var ipv6: IPv6Verification = .routedThroughMullvad
        public var negative: NegativeProbeResult = .blockedAsExpected
        /// Delay before the exit check answers, to simulate a slow or hung probe.
        public var exitDelay: Duration = .zero
        public init() {}
    }

    private let values: Mutex<Values>
    private let exitCalls = Atomic<Int>(0)

    public init(_ values: Values = Values()) {
        self.values = Mutex(values)
    }

    public func update(_ change: (inout Values) -> Void) {
        values.withLock { change(&$0) }
    }

    public var exitCheckCount: Int { exitCalls.load(ordering: .relaxed) }

    public func connectionStatus() async -> VPNConnectionStatus { values.withLock { $0.status } }
    public func configurationReadBack() async -> ConfigurationCheck { values.withLock { $0.configuration } }
    public func handshakeAge() async -> Duration? { values.withLock { $0.handshakeAge } }

    public func verifyExit() async -> ExitVerification {
        exitCalls.add(1, ordering: .relaxed)
        let (delay, result) = values.withLock { ($0.exitDelay, $0.exit) }
        if delay > .zero { try? await Task.sleep(for: delay) }
        return result
    }

    public func verifyIPv6() async -> IPv6Verification { values.withLock { $0.ipv6 } }
    public func probe() async -> NegativeProbeResult { values.withLock { $0.negative } }
}

extension NetworkGuardian {
    /// A guardian wired entirely to one fake tunnel.
    public static func withFake(_ fake: FakeTunnel, sourceTimeout: Duration = .seconds(2), latch: GateLatch = GateLatch(),
                                thresholds: GateThresholds = .default) -> NetworkGuardian {
        NetworkGuardian(tunnel: fake, exitVerifier: fake, physicalProbe: fake, thresholds: thresholds, sourceTimeout: sourceTimeout, latch: latch)
    }
}
