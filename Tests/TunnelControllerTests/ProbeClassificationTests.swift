import Foundation
import Network
import Testing
@testable import TunnelController

@Suite("Physical-interface exit probe (NET-02 (f))")
struct ProbeClassificationTests {
    func response(_ body: String, status: String = "200 OK") -> Data {
        Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\n\r\n\(body)".utf8)
    }

    @Test func capturedByTheTunnelIsNotALeak() {
        #expect(PhysicalInterfaceExitProbe.classify(response: response(#"{"ip":"x","mullvad_exit_ip":true}"#)) == .mullvad)
    }

    @Test func anyOtherExitIsALeak() {
        #expect(PhysicalInterfaceExitProbe.classify(response: response(#"{"ip":"x","mullvad_exit_ip":false}"#)) == .notMullvad)
    }

    @Test func noAnswerAndGarbage() {
        #expect(PhysicalInterfaceExitProbe.classify(response: Data()) == .noAnswer)
        #expect(PhysicalInterfaceExitProbe.classify(response: response("<html>captive portal</html>")) == .unreadable)
        #expect(PhysicalInterfaceExitProbe.classify(response: response(#"{"mullvad_exit_ip":true}"#, status: "302 Found")) == .unreadable)
        #expect(PhysicalInterfaceExitProbe.classify(response: Data("not http".utf8)) == .unreadable)
    }

    // MARK: - Failures (D-022: only a routing refusal is a pass)

    @Test func aRoutingRefusalIsTheStrongPass() {
        #expect(PhysicalInterfaceExitProbe.classify(failure: .posix(.ENETUNREACH)) == .blocked)
        #expect(PhysicalInterfaceExitProbe.classify(failure: .posix(.EHOSTUNREACH)) == .blocked)
        #expect(PhysicalInterfaceExitProbe.classify(failure: .posix(.ENETDOWN)) == .blocked)
    }

    @Test func aTimeoutOrRefusedConnectionIsUnknownNotAPass() {
        #expect(PhysicalInterfaceExitProbe.classify(failure: .posix(.ETIMEDOUT)) == .noAnswer)
        #expect(PhysicalInterfaceExitProbe.classify(failure: .posix(.ECONNREFUSED)) == .noAnswer)
        #expect(PhysicalInterfaceExitProbe.classify(failure: .posix(.ECONNRESET)) == .noAnswer)
        #expect(PhysicalInterfaceExitProbe.classify(failure: .tls(-9807)) == .noAnswer)
    }

    // MARK: - Round verdict (D-022)

    @Test func aMullvadAnswerOrARoutingRefusalOnEveryInterfaceIsThePass() {
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.mullvad]) == .blockedAsExpected)
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.mullvad, .mullvad]) == .blockedAsExpected)
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.mullvad, .blocked]) == .blockedAsExpected)
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.blocked, .blocked]) == .blockedAsExpected)
    }

    @Test func silenceOnAnyInterfaceIsUnknownNotPass() {
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.noAnswer]) == .unknown)
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.mullvad, .noAnswer]) == .unknown)
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.unreadable]) == .unknown)
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.blocked, .unreadable]) == .unknown)
    }

    /// Without a control that reached a Mullvad exit, a bound probe's silence may mean the network
    /// is down rather than blocked, so nothing in the round may count as a pass.
    @Test func withoutAControlNothingIsProven() {
        for control in [PhysicalInterfaceExitProbe.Exit.noAnswer, .unreadable, .blocked, .notMullvad] {
            #expect(PhysicalInterfaceExitProbe.decide(control: control, probes: [.mullvad]) == .unknown)
            #expect(PhysicalInterfaceExitProbe.decide(control: control, probes: [.noAnswer]) == .unknown)
            #expect(PhysicalInterfaceExitProbe.decide(control: control, probes: [.blocked]) == .unknown)
        }
    }

    @Test func aLeakWinsOverSilenceAndAFailedControl() {
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.notMullvad]) == .reachedNetwork)
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.mullvad, .notMullvad]) == .reachedNetwork)
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: [.notMullvad, .noAnswer]) == .reachedNetwork)
        // The answer is the evidence: a failed control cannot explain away a non-Mullvad exit.
        #expect(PhysicalInterfaceExitProbe.decide(control: .noAnswer, probes: [.notMullvad]) == .reachedNetwork)
    }

    @Test func aRoundWithNoProbeAtAllIsUnknown() {
        #expect(PhysicalInterfaceExitProbe.decide(control: .mullvad, probes: []) == .unknown)
    }
}
