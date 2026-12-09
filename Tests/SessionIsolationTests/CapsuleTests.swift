import Testing
import WebKit
import GuardianTestSupport
import NetworkGuardian
@testable import SessionIsolation

@Suite("Capsule lifecycle (ISO-01, NET-02)")
@MainActor
struct CapsuleTests {
    @Test func legalTransitions() {
        #expect(CapsuleState.created.canTransition(to: .waitingForNetworkVerification))
        #expect(CapsuleState.waitingForNetworkVerification.canTransition(to: .active))
        #expect(CapsuleState.active.canTransition(to: .suspended))
        #expect(CapsuleState.suspended.canTransition(to: .waitingForNetworkVerification))
        #expect(CapsuleState.active.canTransition(to: .destroyed))
    }

    @Test func illegalTransitions() {
        #expect(!CapsuleState.created.canTransition(to: .active))
        #expect(!CapsuleState.suspended.canTransition(to: .active))  // must re-verify first
        #expect(!CapsuleState.destroyed.canTransition(to: .waitingForNetworkVerification))
        #expect(!CapsuleState.destroyed.canTransition(to: .destroyed))
        #expect(CapsuleState.allCasesExceptActive.allSatisfy { !$0.canLoadContent })
    }

    @Test func noDataStoreWhileGateClosed() {
        let registry = CapsuleRegistry(latch: GateLatch())
        let capsule = registry.makeCapsule()
        #expect(capsule.state == .waitingForNetworkVerification)
        #expect(throws: CapsuleError.gateClosed) { try capsule.activate() }
        #expect(capsule.dataStore == nil)
        #expect(capsule.mayLoadContent == false)
    }

    @Test func activatesWithOpenGateUsingNonPersistentStore() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let registry = CapsuleRegistry(latch: guardian.latch)
        let capsule = registry.makeCapsule()
        let store = try capsule.activate()
        #expect(store.isPersistent == false)
        #expect(capsule.mayLoadContent)
    }

    @Test func separateCapsulesGetSeparateStores() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let registry = CapsuleRegistry(latch: guardian.latch)
        let a = try registry.makeCapsule().activate()
        let b = try registry.makeCapsule().activate()
        #expect(a !== b)
        #expect(a !== WKWebsiteDataStore.default())
    }

    @Test func gateLossSuspendsEveryCapsule() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let registry = CapsuleRegistry(latch: guardian.latch)
        let capsule = registry.makeCapsule()
        try capsule.activate()
        var suspendedCount = 0
        capsule.onSuspend { suspendedCount += 1 }

        await guardian.invalidate(.networkPathChanged)
        // Even before the registry hears about it, the capsule may no longer load content.
        #expect(capsule.mayLoadContent == false)

        registry.apply(await guardian.state)
        #expect(capsule.state == .suspended)
        #expect(suspendedCount == 1)

        // Resuming needs re-verification and a fresh pass.
        #expect(throws: CapsuleError.self) { try capsule.activate() }
        await guardian.refresh()
        capsule.requireReverification()
        try capsule.activate()
        #expect(capsule.mayLoadContent)
    }

    @Test func destroyReleasesStoreAndRunsHandlers() async throws {
        let guardian = NetworkGuardian.withFake(FakeTunnel())
        await guardian.refresh()
        let registry = CapsuleRegistry(latch: guardian.latch)
        let capsule = registry.makeCapsule()
        try capsule.activate()
        var destroyed = false
        capsule.onDestroy { destroyed = true }

        registry.destroyAll()
        #expect(destroyed)
        #expect(capsule.state == .destroyed)
        #expect(capsule.dataStore == nil)
        #expect(registry.capsules.isEmpty)
        #expect(throws: CapsuleError.self) { try capsule.activate() }
    }
}

extension CapsuleState {
    static let allCasesExceptActive: [CapsuleState] = [.created, .waitingForNetworkVerification, .suspended, .destroyed]
}
