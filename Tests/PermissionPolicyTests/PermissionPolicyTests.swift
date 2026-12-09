import Foundation
import Testing
@testable import PermissionPolicy

@Suite("PermissionPolicy (PD-01)")
struct PermissionPolicyTests {
    let capsule = UUID()
    let site = SecurityOriginKey(scheme: "https", host: "example.com", port: 443)
    let other = SecurityOriginKey(scheme: "https", host: "ads.example.net", port: 443)
    let clock = ContinuousClock()

    func request(_ cap: Capability, top: SecurityOriginKey? = nil, from: SecurityOriginKey? = nil) -> PermissionRequest {
        PermissionRequest(capsuleID: capsule, capability: cap, topLevelOrigin: top ?? site, requestingOrigin: from ?? top ?? site)
    }

    @Test(arguments: [Capability.notifications, .screenCapture, .deviceMotion])
    func unmediatedCapabilitiesAreUnavailable(cap: Capability) {
        var policy = PermissionPolicy()
        #expect(policy.decide(request(cap), now: clock.now) == .deny(.unavailableCapability))
    }

    @Test(arguments: [Capability.camera, .microphone, .cameraAndMicrophone, .geolocation])
    func promptableCapabilitiesPromptFirst(cap: Capability) {
        var policy = PermissionPolicy()
        #expect(policy.decide(request(cap), now: clock.now) == .prompt)
    }

    @Test func crossOriginFrameIsDenied() {
        var policy = PermissionPolicy()
        #expect(policy.decide(request(.camera, from: other), now: clock.now) == .deny(.crossOriginFrame))
    }

    @Test func insecureTopLevelIsDenied() {
        var policy = PermissionPolicy()
        let http = SecurityOriginKey(scheme: "http", host: "example.com", port: 80)
        #expect(policy.decide(request(.camera, top: http), now: clock.now) == .deny(.insecureOrigin))
    }

    @Test func rateLimitsPrompts() {
        var policy = PermissionPolicy(maxPromptsPerWindow: 1, promptWindow: .seconds(1))
        let now = clock.now
        #expect(policy.decide(request(.camera), now: now) == .prompt)
        #expect(policy.decide(request(.microphone), now: now.advanced(by: .milliseconds(100))) == .deny(.rateLimited))
        #expect(policy.decide(request(.microphone), now: now.advanced(by: .milliseconds(1100))) == .prompt)
    }

    @Test func answersLastForTheCapsuleOnly() {
        var policy = PermissionPolicy()
        let r = request(.camera)
        policy.record(true, for: r)
        #expect(policy.decide(r, now: clock.now) == .grant)

        let otherCapsule = PermissionRequest(capsuleID: UUID(), capability: .camera, topLevelOrigin: site, requestingOrigin: site)
        #expect(policy.decide(otherCapsule, now: clock.now) == .prompt)

        policy.clear(capsuleID: capsule)
        #expect(policy.decide(r, now: clock.now.advanced(by: .seconds(5))) == .prompt)
    }

    @Test func denialIsRemembered() {
        var policy = PermissionPolicy()
        let r = request(.geolocation)
        policy.record(false, for: r)
        #expect(policy.decide(r, now: clock.now) == .deny(.previouslyDenied))
    }

    @Test func activationDelayIsAtLeast500ms() {
        #expect(PermissionPolicy.promptActivationDelay >= .milliseconds(500))
    }
}
