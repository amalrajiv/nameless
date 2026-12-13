import Foundation
import NetworkExtension
import Testing
import WireGuardConfig
@testable import TunnelProviderKit

func plan(addresses: String, dns: String = "100.64.0.23") throws -> TunnelNetworkPlan {
    let key = { Data((0..<32).map { _ in UInt8.random(in: 1...255) }).base64EncodedString() }
    let text = """
    [Interface]
    PrivateKey = \(key())
    Address = \(addresses)
    DNS = \(dns)
    [Peer]
    PublicKey = \(key())
    AllowedIPs = 0.0.0.0/0,::0/0
    Endpoint = 193.32.127.71:51820
    """
    return TunnelNetworkPlan(config: try WireGuardConfigParser.parse(text))
}

@Suite("Packet-tunnel network settings (NET-01, NET-03, D-016)")
struct NetworkSettingsTests {
    @Test func fullTunnelForBothFamilies() throws {
        let settings = WireGuardTunnelProvider.networkSettings(for: try plan(addresses: "10.72.1.53/32,fc00:bbbb:bbbb:bb01::9:134/128"))
        #expect(settings.tunnelRemoteAddress == "193.32.127.71")
        let v4 = try #require(settings.ipv4Settings)
        #expect(v4.addresses == ["10.72.1.53"])
        #expect(v4.includedRoutes?.contains { $0.destinationAddress == "0.0.0.0" && $0.destinationSubnetMask == "0.0.0.0" } == true)
        #expect(v4.excludedRoutes?.isEmpty ?? true, "no excluded routes (spec §8.5)")
        let v6 = try #require(settings.ipv6Settings)
        #expect(v6.addresses == ["fc00:bbbb:bbbb:bb01::9:134"])
        #expect(v6.networkPrefixLengths == [120], "/128 would leave IPv6 without routes")
        #expect(v6.includedRoutes?.contains { $0.destinationAddress == "::" && $0.destinationNetworkPrefixLength == 0 } == true)
        #expect(v6.excludedRoutes?.isEmpty ?? true)
    }

    @Test func dnsCoversEveryDomain() throws {
        let settings = WireGuardTunnelProvider.networkSettings(for: try plan(addresses: "10.72.1.53/32"))
        #expect(settings.dnsSettings?.servers == ["100.64.0.23"])
        #expect(settings.dnsSettings?.matchDomains == [""])
        #expect(settings.mtu == 1280)
    }

    @Test func ipv6IsStillClaimedWithoutATunnelAddress() throws {
        let settings = WireGuardTunnelProvider.networkSettings(for: try plan(addresses: "10.72.1.53/32"))
        let v6 = try #require(settings.ipv6Settings, "::/0 must be claimed so IPv6 cannot use the native path")
        #expect(v6.addresses.first?.hasPrefix("fd") == true, "unique-local placeholder")
        #expect(v6.includedRoutes?.contains { $0.destinationNetworkPrefixLength == 0 } == true)
    }
}

@Suite("Provider messages (APP-02)")
struct ProviderMessageTests {
    @Test func onlyExactRequestsAreAccepted() {
        #expect(ProviderRequest(data: Data("nameless.status.v1".utf8)) == .status)
        #expect(ProviderRequest(data: Data("status".utf8)) == nil)
        #expect(ProviderRequest(data: Data("nameless.status.v1 ".utf8)) == nil)
        #expect(ProviderRequest(data: Data(repeating: 0x41, count: 10_000)) == nil)
        #expect(ProviderRequest(data: Data([0xFF, 0xFE])) == nil)
    }

    @Test func statusReportRoundTripsWithoutKeys() throws {
        let report = TunnelStatusReport(handshakeAgeMs: 1500, packetsFromTunnel: 1, packetsToTunnel: 2, datagramsSent: 3,
                                        datagramsReceived: 4, droppedIPv6: 0, droppedLocalDestination: 5, droppedMalformed: 0,
                                        rejectedByEngine: 0, socketReconnects: 0, relayEndpoint: "193.32.127.71:51820")
        let decoded = try JSONDecoder().decode(TunnelStatusReport.self, from: JSONEncoder().encode(report))
        #expect(decoded == report)
    }
}

@Suite("Status report compatibility")
struct StatusReportCompatibilityTests {
    /// A report from an older extension (no newer fields) must still decode, or the Guardian would
    /// lose the handshake age and close the gate after every app update.
    @Test func olderReportsStillDecode() throws {
        let old = #"{"packetsFromTunnel":1,"packetsToTunnel":2,"datagramsSent":3,"datagramsReceived":4,"droppedIPv6":0,"droppedLocalDestination":0,"droppedMalformed":0,"rejectedByEngine":0,"socketReconnects":0,"handshakeAgeMs":1200,"hasStoredConfiguration":true}"#
        let report = try JSONDecoder().decode(TunnelStatusReport.self, from: Data(old.utf8))
        #expect(report.handshakeAgeMs == 1200)
        #expect(report.cleartextHTTPConnections == nil)
    }
}
