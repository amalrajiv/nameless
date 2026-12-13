import Foundation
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
}
