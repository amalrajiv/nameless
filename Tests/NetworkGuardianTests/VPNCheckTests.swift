import Testing
@testable import NetworkGuardian

@Suite("The checks shown in setup")
struct VPNCheckTests {
    @Test func allPassOnlyWhenTheGateIsOpen() {
        #expect(VPNCheck.allCases.allSatisfy { $0.result(in: .protected) == .passed })
        for state in [GuardianState.unconfigured, .disconnected, .connecting, .verifying, .reconnecting] {
            #expect(VPNCheck.allCases.allSatisfy { $0.result(in: state) == .waiting })
        }
    }

    @Test func eachCheckFollowsItsOwnFailures() {
        let state = GuardianState.blocked([.exitUnverified, .ipv6Unverified])
        #expect(VPNCheck.configuration.result(in: state) == .passed)
        #expect(VPNCheck.handshake.result(in: state) == .passed)
        #expect(VPNCheck.exit.result(in: state) == .waiting)
        #expect(VPNCheck.ipv6.result(in: state) == .waiting)
    }

    @Test func aWrongAnswerIsAFailureNotAWait() {
        let state = GuardianState.blocked([.negativeProbeReachedNetwork, .exitNotMullvad])
        #expect(VPNCheck.noBypass.result(in: state) == .failed)
        #expect(VPNCheck.exit.result(in: state) == .failed)
        #expect(VPNCheck.ipv6.result(in: state) == .passed)
    }

    @Test func oldOrMissingEvidenceProvesNothing() {
        for failure in [GateFailure.noEvidence, .evidenceStale, .invalidated] {
            #expect(VPNCheck.allCases.allSatisfy { $0.result(in: .blocked([failure])) == .waiting })
        }
    }
}
