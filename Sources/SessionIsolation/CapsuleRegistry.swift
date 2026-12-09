public import Foundation
public import NetworkGuardian

/// The central session registry (ISO-01, ISO-05). Owns every capsule and reacts to the
/// Network Guardian: any state other than `.protected` suspends every live capsule.
@MainActor
public final class CapsuleRegistry {
    public private(set) var capsules: [UUID: Capsule] = [:]
    private let latch: GateLatch

    public init(latch: GateLatch) {
        self.latch = latch
    }

    /// Creates a fresh capsule in `waitingForNetworkVerification`. It holds no data store yet.
    public func makeCapsule() -> Capsule {
        let capsule = Capsule(latch: latch)
        capsules[capsule.id] = capsule
        return capsule
    }

    public func destroy(_ id: UUID) {
        capsules.removeValue(forKey: id)?.destroy()
    }

    /// New Session: destroy every capsule and release every store (ISO-05).
    public func destroyAll() {
        let all = capsules.values
        capsules.removeAll()
        for capsule in all { capsule.destroy() }
    }

    /// Applies a Guardian state. Leaving `.protected` suspends every capsule immediately.
    /// Returning to `.protected` does not auto-resume; each capsule is re-activated explicitly
    /// so it picks up a fresh pass.
    public func apply(_ state: GuardianState) {
        guard !state.isProtected else { return }
        for capsule in capsules.values where capsule.state == .active {
            capsule.suspend()
        }
    }
}
