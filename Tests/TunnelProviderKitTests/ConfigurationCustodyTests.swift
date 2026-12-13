import Foundation
import Testing
import WireGuardConfig
@testable import TunnelProviderKit

final class MemoryStore: ConfigurationStore, @unchecked Sendable {
    var value: String?
    var failLoad = false
    func load() throws -> String? {
        if failLoad { throw KeychainConfigurationVault.VaultError.status(-25293) }
        return value
    }
    func save(_ configuration: String) throws { value = configuration }
    func delete() throws { value = nil }
}

@Suite("Configuration custody in the extension (NET-07)")
struct ConfigurationCustodyTests {
    @Test func suppliedConfigurationWins() {
        let store = MemoryStore()
        store.value = "old"
        let (source, error) = StartConfigurationResolver.resolve(
            options: [TunnelStartOption.wireGuardConfiguration: "new" as NSString], store: store)
        #expect(source == .supplied("new"))
        #expect(error == nil)
    }

    @Test func storedConfigurationIsUsedWhenNoneSupplied() {
        let store = MemoryStore()
        store.value = "stored"
        #expect(StartConfigurationResolver.resolve(options: nil, store: store).0 == .stored("stored"))
        #expect(StartConfigurationResolver.resolve(options: [:], store: store).0 == .stored("stored"))
    }

    @Test func nothingStoredMeansNoStart() {
        let (source, error) = StartConfigurationResolver.resolve(options: nil, store: MemoryStore())
        #expect(source == .none)
        #expect(error == nil)
    }

    @Test func unreadableStoreIsReportedNotIgnored() {
        let store = MemoryStore()
        store.failLoad = true
        let (source, error) = StartConfigurationResolver.resolve(options: nil, store: store)
        #expect(source == .none)
        #expect(error != nil)
    }

    @Test func wrongOptionTypeIsNotAConfiguration() {
        let (source, _) = StartConfigurationResolver.resolve(
            options: [TunnelStartOption.wireGuardConfiguration: NSNumber(value: 1)], store: MemoryStore())
        #expect(source == .none)
    }
}
