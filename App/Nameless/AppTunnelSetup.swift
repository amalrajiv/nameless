import AppKit
import AppTunnel
import NetworkGuardian
import Observation
import SwiftUI
import TunnelController
import UniformTypeIdentifiers
import WebKit
import WireGuardConfig

/// What the VPN covers. Chosen in Settings; takes effect when Nameless reopens, because web views
/// keep the network path they were created with.
enum ProtectionMode: String, CaseIterable {
    /// D-024: the tunnel is inside Nameless. Other apps use the normal connection.
    case namelessOnly
    /// D-001...D-026: the system VPN. macOS enforces it, for every app.
    case wholeMac

    private static let key = "nameless.protection-mode.v1"

    static var current: ProtectionMode {
        get { UserDefaults.standard.string(forKey: key).flatMap(ProtectionMode.init) ?? .namelessOnly }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// App-side state for the in-app tunnel: the configuration, its keychain copy, and connecting.
@MainActor
@Observable
final class AppTunnelSetup {
    enum SetupError: Error { case proxyNotConfined }

    let tunnel = InAppTunnel()
    @ObservationIgnored private let vault = KeychainConfigurationVault(.appKeychain)
    /// Whether macOS still routes the whole Mac through the system VPN from the other mode.
    @ObservationIgnored private let wholeMac = TunnelManager(expected: ExpectedTunnelConfiguration(providerBundleIdentifier: TunnelSetup.extensionIdentifier))

    private(set) var summary: ConfigurationSummary?
    private(set) var status = InAppTunnel.Status()
    private(set) var wholeMacVPNIsOn = false
    private(set) var message: String?
    private(set) var busy = false
    /// The keychain has been read, so `summary` says whether a configuration exists.
    private(set) var hasLoaded = false
    @ObservationIgnored private var proxy: PrivateProxy?
    /// Keeps macOS from slowing the tunnel's timers while Nameless is in the background.
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored var onStatusChange: (() -> Void)?

    /// Opens the proxy and, if a configuration is stored, connects.
    func load() async {
        guard !loaded else { return }
        loaded = true
        tunnel.onChange { [weak self] in
            Task { @MainActor in
                await self?.refresh()
                self?.onStatusChange?()
            }
        }
        do {
            proxy = try await tunnel.openProxy()
            summary = try storedConfiguration()?.summary
            hasLoaded = true
            await connect()
        } catch is InAppTunnel.StartError {
            message = "Nameless could not open its private proxy, so nothing can be loaded. Quit and reopen Nameless."
        } catch {
            message = "The stored configuration could not be read. Choose it again."
        }
        hasLoaded = true
        await refresh()
    }

    private func storedConfiguration() throws -> VettedConfiguration? {
        try vault.load().map { try VettedConfiguration($0) }
    }

    /// Every web view's data store goes through here before it is used. Throws rather than let a
    /// store exist that could load anything outside the tunnel.
    func confine(_ store: WKWebsiteDataStore) throws {
        guard let proxy else { throw SetupError.proxyNotConfined }
        store.proxyConfigurations = [proxy.configuration()]
        guard PrivateProxy.isConfined(store.proxyConfigurations) else { throw SetupError.proxyNotConfined }
    }

    func importFile(_ url: URL) async {
        do {
            let vetted = try VettedConfiguration(fileAt: url)
            try vault.save(vetted.text)
            summary = vetted.summary
            message = nil
            await connect()
        } catch let error as ConfigurationImportError {
            switch error {
            case .invalid(let why): message = why
            case .policy(let violations): message = "Refused: \(violations.map(TunnelSetup.describe).joined(separator: " "))"
            case .unreadable: message = "The file could not be read."
            }
        } catch {
            message = "The configuration could not be saved in your keychain, so it was not used."
        }
    }

    func forget() async {
        await disconnect()
        do {
            try vault.delete()
            summary = nil
            message = nil
        } catch {
            message = "The configuration could not be removed from your keychain."
        }
    }

    func connect() async {
        guard proxy != nil, summary != nil else { return }
        busy = true
        defer { busy = false }
        do {
            guard let configuration = try storedConfiguration() else { return }
            try await tunnel.start(configuration.config)
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Carrying Nameless's traffic through its tunnel")
            }
            message = nil
        } catch {
            message = "Could not connect: the configuration was refused. Choose it again."
        }
        await refresh()
    }

    func disconnect() async {
        await tunnel.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        await refresh()
    }

    func refresh() async {
        status = await tunnel.status()
    }

    /// The same WireGuard key cannot serve two tunnels at once, and leaving the system VPN on would
    /// defeat this mode.
    func checkWholeMacVPN() async {
        try? await wholeMac.load()
        wholeMacVPNIsOn = wholeMac.status != .invalid && wholeMac.status != .disconnected
    }

    func turnOffWholeMacVPN() async {
        await wholeMac.disconnect()
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(250))
            if wholeMac.status == .disconnected || wholeMac.status == .invalid { break }
        }
        await checkWholeMacVPN()
        tunnel.wake() // the path to the relay just changed
    }
}

/// The VPN section of Settings and of the blocked screen: which mode, and that mode's setup.
struct ProtectionSetupView: View {
    let model: BrowserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ProtectionModeView(current: model.mode, wholeMacSetup: model.tunnelSetup)
            if let setup = model.appTunnelSetup { AppTunnelSetupView(setup: setup) }
            if let setup = model.tunnelSetup { TunnelSetupView(setup: setup) }
        }
    }
}

struct ProtectionModeView: View {
    let current: ProtectionMode
    let wholeMacSetup: TunnelSetup?
    @State private var chosen: ProtectionMode?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What the VPN covers").font(.headline)
            Picker("What the VPN covers", selection: Binding(get: { chosen ?? current }, set: { chosen = $0 })) {
                Text("Only Nameless").tag(ProtectionMode.namelessOnly)
                Text("This whole Mac").tag(ProtectionMode.wholeMac)
            }
            .pickerStyle(.segmented).labelsHidden()
            Text(Self.explain(chosen ?? current)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let chosen, chosen != current {
                HStack {
                    Text("Reopening Nameless closes every tab.").font(.callout)
                    Spacer()
                    Button("Switch and reopen") { Task { await switchMode(to: chosen) } }
                }
            }
        }
        .padding(16)
        .background(Look.fill, in: .rect(cornerRadius: 12))
    }

    static func explain(_ mode: ProtectionMode) -> String {
        switch mode {
        case .namelessOnly:
            return "Pages you open in Nameless go through Mullvad. Your other browsers and apps use your normal connection. Nameless enforces this itself: macOS does not stop a request that gets around it, and macOS's own certificate checks use your normal connection."
        case .wholeMac:
            return "Everything on this Mac goes through Mullvad, and macOS enforces it: if Nameless makes a mistake, the traffic still stays in the tunnel. While the tunnel is down, no app has internet."
        }
    }

    private func switchMode(to mode: ProtectionMode) async {
        // Leaving whole-Mac: turn the system VPN off first, or it would stay on without its controls.
        await wholeMacSetup?.disconnect()
        ProtectionMode.current = mode
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
        NSApp.terminate(nil)
    }
}

struct AppTunnelSetupView: View {
    @Bindable var setup: AppTunnelSetup
    @State private var choosingFile = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("VPN setup").font(.headline)

            if setup.wholeMacVPNIsOn {
                row("The whole-Mac VPN is still on", detail: "Turn it off so your other apps use your normal connection. Nameless connects by itself.") {
                    Button("Turn off") { Task { await setup.turnOffWholeMacVPN() } }
                }
            }

            row("Mullvad configuration", detail: setup.summary.map {
                "Relay \($0.relayEndpoint) · key \($0.relayKeyFingerprint)… · DNS \($0.dnsServers.joined(separator: ", ")) · IPv6 \($0.ipv6ThroughTunnel ? "through the tunnel" : "blocked")\nStored in your keychain, for Nameless only. You can delete the downloaded .conf file."
            } ?? "mullvad.net → Account → WireGuard configuration → Generate key → choose a server → Download file. Needed once.") {
                if setup.summary == nil {
                    Button("Choose .conf file…") { choosingFile = true }
                } else {
                    Button("Forget") { Task { await setup.forget() } }
                }
            }

            row("Connection", detail: Self.describe(setup.status)) {
                if setup.status.isRunning {
                    Button("Disconnect") { Task { await setup.disconnect() } }
                } else {
                    Button("Connect") { Task { await setup.connect() } }.disabled(setup.summary == nil || setup.busy)
                }
            }

            if let message = setup.message {
                Text(message).foregroundStyle(Look.coral).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(Look.fill, in: .rect(cornerRadius: 12))
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data, .plainText], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { Task { await setup.importFile(url) } }
        }
        .task {
            while !Task.isCancelled {
                await setup.checkWholeMacVPN()
                await setup.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func row<Action: View>(_ title: String, detail: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            action()
        }
    }

    static func describe(_ status: InAppTunnel.Status) -> String {
        guard status.isRunning else { return "Disconnected. Nameless loads nothing until it is connected." }
        guard let age = status.handshakeAge else { return "Connecting: no answer from the relay yet." }
        return "Connected · last handshake \(age.components.seconds) s ago · \(status.openConnections) open connections · \(status.cleartextHTTPConnections) cleartext HTTP connections"
    }
}
