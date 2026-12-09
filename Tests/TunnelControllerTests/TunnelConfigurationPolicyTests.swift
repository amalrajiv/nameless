import Testing
import NetworkGuardian
@testable import TunnelController

@Suite("Tunnel configuration read-back (NET-01, NET-03, NET-04)")
struct TunnelConfigurationPolicyTests {
    let expected = ExpectedTunnelConfiguration(providerBundleIdentifier: "app.nameless.Nameless.TunnelExtension")

    @Test func secureSnapshotMatches() {
        #expect(expected.check(expected.secureSnapshot) == .matches)
    }

    @Test func missingSnapshotIsUnavailable() {
        #expect(expected.check(nil) == .unavailable)
    }

    @Test func strictFlagsArePinned() {
        let s = expected.secureSnapshot
        #expect(s.includeAllNetworks)
        #expect(!s.excludeLocalNetworks)
        #expect(!s.excludeAPNs)
        #expect(!s.excludeCellularServices)
        #expect(!s.excludeDeviceCommunication)
        #expect(s.isOnDemandEnabled)
        #expect(s.includedRoutes == ["0.0.0.0/0", "::/0"])
        #expect(s.excludedRoutes.isEmpty)
    }

    static func weaken(_ field: String, _ s: inout TunnelConfigurationSnapshot) {
        switch field {
        case "includeAllNetworks": s.includeAllNetworks = false
        case "excludeLocalNetworks": s.excludeLocalNetworks = true
        case "excludeAPNs": s.excludeAPNs = true
        case "excludeCellularServices": s.excludeCellularServices = true
        case "excludeDeviceCommunication": s.excludeDeviceCommunication = true
        case "isOnDemandEnabled": s.isOnDemandEnabled = false
        case "isEnabled": s.isEnabled = false
        case "disconnectOnSleep": s.disconnectOnSleep = true
        case "providerBundleIdentifier": s.providerBundleIdentifier = "com.evil.provider"
        case "includedRoutes": s.includedRoutes = ["0.0.0.0/0"]
        case "excludedRoutes": s.excludedRoutes = ["192.168.0.0/16"]
        default: Issue.record("unknown field \(field)")
        }
    }

    @Test(arguments: [
        "includeAllNetworks", "excludeLocalNetworks", "excludeAPNs", "excludeCellularServices",
        "excludeDeviceCommunication", "isOnDemandEnabled", "isEnabled", "disconnectOnSleep",
        "providerBundleIdentifier", "includedRoutes", "excludedRoutes",
    ])
    func eachWeakenedFieldIsReported(field: String) {
        var snapshot = expected.secureSnapshot
        Self.weaken(field, &snapshot)
        #expect(expected.check(snapshot) == .mismatch(fields: [field]))
    }

    @Test func extraIncludedRoutesAreFine() {
        var snapshot = expected.secureSnapshot
        snapshot.includedRoutes.insert("10.64.0.1/32")
        #expect(expected.check(snapshot) == .matches)
    }
}
