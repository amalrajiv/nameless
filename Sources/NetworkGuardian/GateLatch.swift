import Synchronization

/// Proof that the Network Guardian's gate was open when the pass was issued.
///
/// There is no public initialiser: only `GateLatch` (opened only by `NetworkGuardian`) can mint one.
/// A pass stops being valid as soon as the latch closes, re-opens with a new generation, or expires.
public struct GatePass: Sendable, Hashable {
    let latchID: ObjectIdentifier
    public let generation: UInt64
}

/// Synchronous, thread-safe holder of the gate's open/closed state.
///
/// WebKit delegate callbacks are synchronous, so they need a non-async way to ask
/// "is the gate open right now?". The `NetworkGuardian` actor is the only writer.
public final class GateLatch: Sendable {
    private struct State {
        var isOpen = false
        var generation: UInt64 = 0
        var expiresAt: ContinuousClock.Instant?
    }

    private let state = Mutex(State())
    private let clock = ContinuousClock()

    public init() {}

    /// A pass for the current open period, or `nil` if the gate is closed or expired.
    public func currentPass() -> GatePass? {
        let now = clock.now
        return state.withLock { s in
            guard s.isOpen, let expiry = s.expiresAt, now < expiry else { return nil }
            return GatePass(latchID: ObjectIdentifier(self), generation: s.generation)
        }
    }

    /// Whether `pass` still describes the current open period of this latch.
    public func isValid(_ pass: GatePass) -> Bool {
        guard pass.latchID == ObjectIdentifier(self) else { return false }
        return currentPass()?.generation == pass.generation
    }

    public var isOpen: Bool { currentPass() != nil }

    /// Opens the gate until `expiresAt`. Each open starts a new generation, so passes from an
    /// earlier open period never become valid again.
    func open(until expiresAt: ContinuousClock.Instant) {
        state.withLock { s in
            s.generation &+= 1
            s.isOpen = true
            s.expiresAt = expiresAt
        }
    }

    /// Extends the current open period without changing generation (a periodic re-check passed).
    func extend(until expiresAt: ContinuousClock.Instant) {
        state.withLock { s in
            guard s.isOpen else { return }
            s.expiresAt = expiresAt
        }
    }

    func close() {
        state.withLock { s in
            if s.isOpen { s.generation &+= 1 }
            s.isOpen = false
            s.expiresAt = nil
        }
    }
}
