import Foundation
import Testing
import WireGuardConfig
@testable import TunnelController

func randomKey() -> String { Data((0..<32).map { _ in UInt8.random(in: 1...255) }).base64EncodedString() }

func mullvadConfig() -> String {
    """
    [Interface]
    PrivateKey = \(randomKey())
    Address = 10.72.1.53/32,fc00:bbbb:bbbb:bb01::9:134/128
    DNS = 100.64.0.23
    [Peer]
    PublicKey = \(randomKey())
    AllowedIPs = 0.0.0.0/0,::0/0
    Endpoint = 193.32.127.71:51820
    """
}

func report(stored: Bool) -> TunnelStatusReport {
    TunnelStatusReport(handshakeAgeMs: 1000, packetsFromTunnel: 0, packetsToTunnel: 0, datagramsSent: 0, datagramsReceived: 0,
                       droppedIPv6: 0, droppedLocalDestination: 0, droppedMalformed: 0, rejectedByEngine: 0,
                       socketReconnects: 0, relayEndpoint: nil, hasStoredConfiguration: stored)
}

@Suite("TunnelManager key custody (NET-07)")
@MainActor
struct TunnelManagerCustodyTests {
    let expected = ExpectedTunnelConfiguration(providerBundleIdentifier: "app.nameless.NamelessBrowser.TunnelExtension")

    func freshDefaults() -> UserDefaults {
        let name = "nameless-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func importThenConfirmationKeepsOnlyAKeyFreeSummary() async throws {
        let defaults = freshDefaults()
        let manager = TunnelManager(expected: expected, defaults: defaults)
        let text = mullvadConfig()
        try manager.importConfiguration(text)
        #expect(manager.hasConfiguration)
        #expect(!manager.extensionHasConfiguration)

        await manager.adopt(report(stored: false))
        #expect(!manager.extensionHasConfiguration, "nothing changes until the extension confirms")

        await manager.adopt(report(stored: true))
        #expect(manager.extensionHasConfiguration)
        #expect(manager.hasConfiguration)

        // Everything persisted by the app is key-free.
        let privateKey = text.split(separator: "\n").first { $0.hasPrefix("PrivateKey") }!.split(separator: "=", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix("nameless.") {
            let blob = (value as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? "\(value)"
            #expect(!blob.contains(privateKey), "\(key) must not contain the private key")
        }

        // A relaunch remembers that the extension holds a configuration.
        let relaunched = TunnelManager(expected: expected, defaults: defaults)
        #expect(relaunched.extensionHasConfiguration)
        #expect(relaunched.importedSummary?.relayEndpoint == "193.32.127.71:51820")
    }

    @Test func forgetClearsEverythingTheAppKeeps() async throws {
        let defaults = freshDefaults()
        let manager = TunnelManager(expected: expected, defaults: defaults)
        try manager.importConfiguration(mullvadConfig())
        await manager.adopt(report(stored: true))
        let reachedExtension = await manager.forgetConfiguration()
        #expect(!reachedExtension, "no tunnel running in tests")
        #expect(!manager.hasConfiguration)
        #expect(TunnelManager(expected: expected, defaults: defaults).extensionHasConfiguration == false)
    }
}
