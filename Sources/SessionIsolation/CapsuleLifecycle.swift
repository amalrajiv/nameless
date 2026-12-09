/// Capsule states (spec §6A, §17.4):
/// `created → waitingForNetworkVerification → active → suspended → destroyed`.
/// Only `active` may load external content.
public enum CapsuleState: String, Sendable, Hashable {
    case created
    case waitingForNetworkVerification
    case active
    case suspended
    case destroyed

    public var canLoadContent: Bool { self == .active }

    /// Allowed transitions. `destroyed` is terminal; any live state may be destroyed.
    /// A suspended capsule must go back through verification before it is active again.
    public func canTransition(to next: CapsuleState) -> Bool {
        switch (self, next) {
        case (.destroyed, _): return false
        case (_, .destroyed): return true
        case (.created, .waitingForNetworkVerification): return true
        case (.waitingForNetworkVerification, .active): return true
        case (.waitingForNetworkVerification, .suspended): return true
        case (.active, .suspended): return true
        case (.suspended, .waitingForNetworkVerification): return true
        default: return false
        }
    }
}

public enum CapsuleError: Error, Sendable, Equatable {
    case gateClosed
    case invalidTransition(from: CapsuleState, to: CapsuleState)
}
