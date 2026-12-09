public import Foundation
import NetworkGuardian
public import WebKit
import Diagnostics

/// A disposable browsing context with its own memory-only website data store (ISO-01, spec §6A).
///
/// The data store is created lazily, and only with a valid `GatePass`, so no network-capable
/// WebKit object exists before the Network Guardian has verified the tunnel (NET-02).
/// `WKWebsiteDataStore.default()` is never referenced anywhere in Nameless.
@MainActor
public final class Capsule: Identifiable {
    public nonisolated let id: UUID
    public private(set) var state: CapsuleState = .created
    public private(set) var dataStore: WKWebsiteDataStore?

    private let latch: GateLatch
    private var activePass: GatePass?
    private var suspendHandlers: [() -> Void] = []
    private var destroyHandlers: [() -> Void] = []

    init(id: UUID = UUID(), latch: GateLatch) {
        self.id = id
        self.latch = latch
        SecurityLog.record(.capsuleCreated)
        try? transition(to: .waitingForNetworkVerification)
    }

    /// Activates the capsule. Creates the non-persistent store on first activation.
    /// Throws `.gateClosed` unless the latch currently issues a valid pass.
    @discardableResult
    public func activate() throws -> WKWebsiteDataStore {
        guard let pass = latch.currentPass() else { throw CapsuleError.gateClosed }
        try transition(to: .active)
        activePass = pass
        if let dataStore { return dataStore }
        let store = WKWebsiteDataStore.nonPersistent()
        dataStore = store
        SecurityLog.record(.capsuleActivated)
        return store
    }

    /// True only while active and the pass used to activate is still valid.
    /// WebKit glue calls this before every navigation decision.
    public var mayLoadContent: Bool {
        guard state == .active, let activePass else { return false }
        return latch.isValid(activePass)
    }

    /// Stops content loading (tunnel loss). Content handlers must stop loads and blank views.
    public func suspend() {
        guard state == .active || state == .waitingForNetworkVerification else { return }
        try? transition(to: .suspended)
        activePass = nil
        SecurityLog.record(.capsuleSuspended)
        for handler in suspendHandlers { handler() }
    }

    /// Moves a suspended capsule back to waiting; it needs `activate()` with a fresh pass to resume.
    public func requireReverification() {
        guard state == .suspended else { return }
        try? transition(to: .waitingForNetworkVerification)
    }

    /// Releases the data store and runs destroy handlers (close web views). Irreversible.
    public func destroy() {
        guard state != .destroyed else { return }
        try? transition(to: .destroyed)
        activePass = nil
        for handler in destroyHandlers { handler() }
        suspendHandlers.removeAll()
        destroyHandlers.removeAll()
        dataStore = nil
        SecurityLog.record(.capsuleDestroyed)
    }

    public func onSuspend(_ handler: @escaping () -> Void) { suspendHandlers.append(handler) }
    public func onDestroy(_ handler: @escaping () -> Void) { destroyHandlers.append(handler) }

    private func transition(to next: CapsuleState) throws {
        guard state.canTransition(to: next) else {
            SecurityLog.record(.capsuleTransitionRejected)
            throw CapsuleError.invalidTransition(from: state, to: next)
        }
        state = next
    }
}
