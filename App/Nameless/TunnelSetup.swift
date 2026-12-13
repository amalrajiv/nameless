import AppKit
import NetworkExtension
import Observation
import SwiftUI
import UniformTypeIdentifiers
import NetworkGuardian
import TunnelController
import WireGuardConfig

/// App-side state for setting up and controlling the mandatory VPN (NET-10).
@MainActor
@Observable
final class TunnelSetup {
    /// The embedded extension's bundle ID is always the app's ID plus ".TunnelExtension".
    static let extensionIdentifier = (Bundle.main.bundleIdentifier ?? "app.nameless.NamelessBrowser") + ".TunnelExtension"

    let manager = TunnelManager(expected: ExpectedTunnelConfiguration(providerBundleIdentifier: extensionIdentifier))
    @ObservationIgnored private let installer = SystemExtensionInstaller(extensionIdentifier: extensionIdentifier)

    private(set) var extensionState = "Not installed in this session"
    private(set) var connectionStatus: VPNConnectionStatus = .invalid
    private(set) var summary: TunnelManager.ImportedConfigurationSummary?
    private(set) var lastReport: TunnelStatusReport?
    private(set) var message: String?
    private(set) var busy = false

    @ObservationIgnored private var statusObserver: NSObjectProtocol?

    /// Called whenever the system reports a VPN status change, so the Guardian can re-verify.
    @ObservationIgnored var onStatusChange: (() -> Void)?

    var hasConfiguration: Bool { manager.hasConfiguration }
    var storedInExtension: Bool { manager.extensionHasConfiguration }

    func load() async {
        try? await manager.load()
        summary = manager.importedSummary
        connectionStatus = manager.status
        observeStatus()
        // Re-verify now rather than at the Guardian's next periodic check.
        onStatusChange?()
    }

    func installExtension() async {
        busy = true
        defer { busy = false }
        installer.onNeedsApproval = { [weak self] in
            self?.extensionState = "Waiting for your approval in System Settings → General → Login Items & Extensions"
        }
        switch await installer.activate() {
        case .activated: extensionState = "Installed and active"
        case .needsUserApproval: extensionState = "Waiting for your approval"
        case .willCompleteAfterRestart: extensionState = "Will finish after a restart"
        case .failed(let code): extensionState = "Installation failed (code \(code)). Nameless must be in /Applications."
        }
    }

    func importFile(_ url: URL) {
        do {
            summary = try manager.importConfiguration(fileAt: url)
            message = nil
        } catch {
            summary = nil
            switch error {
            case .invalid(let why): message = why
            case .policy(let violations): message = "Refused: \(violations.map(Self.describe).joined(separator: " "))"
            case .unreadable: message = "The file could not be read."
            }
        }
    }

    func forget() async {
        let removedFromExtension = await manager.forgetConfiguration()
        summary = nil
        message = removedFromExtension ? nil
            : "Forgotten in Nameless. The tunnel is not running, so the extension's stored copy will be deleted the next time you Forget while connected."
    }

    func connect() async {
        busy = true
        defer { busy = false }
        do {
            try await manager.connect()
            message = nil
        } catch TunnelManager.ConnectError.configurationNotSecure(let fields) {
            message = "The VPN configuration did not read back with the required settings (\(fields.joined(separator: ", "))). Not connecting."
        } catch {
            message = "Could not connect: \(error.localizedDescription)"
        }
        connectionStatus = manager.status
    }

    func disconnect() async {
        await manager.disconnect()
    }

    func refreshReport() async {
        lastReport = await manager.providerStatus()
        if let report = lastReport {
            await manager.adopt(report)
            summary = manager.importedSummary
        }
    }

    private func observeStatus() {
        guard statusObserver == nil else { return }
        statusObserver = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.connectionStatus = self.manager.status
                self.onStatusChange?()
            }
        }
    }

    static func describe(_ violation: TunnelPolicy.Violation) -> String {
        switch violation {
        case .notFullTunnel: return "The file does not send all traffic through the tunnel. In Mullvad's generator choose Tunnel traffic: Both."
        case .noIPv4Address: return "The file has no IPv4 tunnel address."
        case .endpointNotPublic: return "The relay address is not a public address."
        }
    }
}

/// Shown on the blocked screen: the three steps to a verified tunnel.
struct TunnelSetupView: View {
    @Bindable var setup: TunnelSetup
    @State private var choosingFile = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("VPN setup").font(.headline)
            Text("Nameless sends all of this Mac's traffic, not only the browser's, through your Mullvad WireGuard relay. While the tunnel is down, this Mac has no internet at all: there is no fallback to your normal connection. AirDrop, AirPlay and local printers stop working while it is on.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            step(1, "Install the tunnel extension", detail: setup.extensionState) {
                Button("Install") { Task { await setup.installExtension() } }.disabled(setup.busy)
            }

            step(2, "Choose your Mullvad configuration", detail: setup.summary.map {
                "Relay \($0.relayEndpoint) · key \($0.relayKeyFingerprint)… · DNS \($0.dnsServers.joined(separator: ", ")) · IPv6 \($0.ipv6ThroughTunnel ? "through the tunnel" : "blocked")"
                    + (setup.storedInExtension ? "\nStored in the tunnel extension's keychain. You can delete the downloaded .conf file." : "\nStored securely when you first connect.")
            } ?? "mullvad.net → Account → WireGuard configuration → Generate key → choose a server → Download file. Needed once: the tunnel extension keeps it in its keychain.") {
                if setup.summary == nil {
                    Button("Choose .conf file…") { choosingFile = true }
                } else {
                    Button("Forget") { Task { await setup.forget() } }
                }
            }

            step(3, "Connect", detail: "Status: \(Self.describe(setup.connectionStatus))" + (setup.lastReport.map { report in
                if let reason = report.blockingReason {
                    return " · BLOCKING all traffic: \(reason) Disconnect to get your normal connection back."
                }
                return " · last handshake \(report.handshakeAgeMs.map { "\($0 / 1000) s ago" } ?? "none") · \(report.droppedLocalDestination) local-network packets blocked · \(report.cleartextHTTPConnections.map(String.init) ?? "–") cleartext HTTP connections"
            } ?? "")) {
                switch setup.connectionStatus {
                case .connected, .connecting, .reasserting:
                    Button("Disconnect") { Task { await setup.disconnect() } }
                default:
                    Button("Connect") { Task { await setup.connect() } }
                        .disabled(!setup.hasConfiguration || setup.busy)
                }
            }

            if let message = setup.message {
                Text(message).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }

            #if DEBUG
            FailClosedSelfTestView(test: FailClosedSelfTest(setup: setup))
            DiskTraceAuditView()
            #endif
        }
        .padding(16)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data, .plainText], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { setup.importFile(url) }
        }
        .task {
            await setup.load()
            while !Task.isCancelled {
                await setup.refreshReport()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    @ViewBuilder
    private func step<Action: View>(_ number: Int, _ title: String, detail: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)").font(.callout.monospacedDigit().weight(.bold))
                .frame(width: 22, height: 22).background(.secondary.opacity(0.2), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            action()
        }
    }

    static func describe(_ status: VPNConnectionStatus) -> String {
        switch status {
        case .invalid: return "not set up"
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected (not yet verified)"
        case .reasserting: return "reconnecting"
        case .disconnecting: return "disconnecting"
        }
    }
}

#if DEBUG
/// DEBUG ONLY: proves fail-closed behaviour end to end, then always restores connectivity.
///
/// Runs entirely inside the app because, if macOS blocks traffic as it should, nothing outside
/// this Mac (including a remote assistant) can reach it during the test. Steps:
///   1. Connected: exit check must say Mullvad; physical-interface probe must not report a leak.
///   2. Relay unreachable: the extension restarts and drops every datagram to the relay for
///      `ProviderRequest.simulatedOutageSeconds`. Since D-025 the tunnel comes back up without a
///      handshake, so macOS keeps capturing traffic (including sockets bound to Wi-Fi) while
///      nothing gets through. Exit check must get no answer; the probe must not report a leak.
///      Afterwards the tunnel must recover by itself.
///   3. Start failure: the extension cancels its own tunnel, and every restart for the same time
///      takes the fatal-start path (as with no usable configuration). Since D-026 that path brings
///      the tunnel up in a blocking state instead of failing. Same checks. The time until it is
///      back up is logged: it is about the window a crashed provider leaves open.
///      With the tunnel down the probe has no control path, so it reports `unknown` (D-022) and the
///      exit check, not the probe, is what proves nothing leaves.
///   4. Reconnect. Then the user-initiated Disconnect is tested the same way, and it reconnects again.
///   5. If reconnecting fails twice, the VPN configuration is removed, which always restores the
///      normal connection.
@MainActor
@Observable
final class FailClosedSelfTest {
    private(set) var lines: [String] = []
    private(set) var running = false

    private let setup: TunnelSetup
    private let exitCheck = MullvadExitVerifier(timeout: 5)
    private let probe = PhysicalInterfaceExitProbe(timeout: .seconds(5))

    init(setup: TunnelSetup) {
        self.setup = setup
    }

    func run() async {
        guard !running else { return }
        running = true
        lines = []
        defer { running = false }
        let manager = setup.manager
        guard manager.status == .connected else {
            log("Connect first.")
            return
        }

        log("1. Connected")
        await check(.tunnel)

        let outage = ProviderRequest.simulatedOutageSeconds
        log("2. Relay unreachable (the extension restarts and cannot reach the relay for \(outage) s)")
        let relayOutageEnds = ContinuousClock.now + .seconds(outage)
        manager.simulateRelayOutage()
        guard await waitUntil({ manager.status != .connected }, seconds: 10) else {
            log("   The extension did not restart. Is this a Debug build of extension 0.1.4 or later?")
            return
        }
        if await waitUntil({ manager.status == .connected }, seconds: 15) {
            log("   VPN status: connected again with no handshake (tunnel up, relay unreachable)")
        } else {
            log("   VPN status: \(manager.status.rawValue) (the tunnel did not come back up)")
        }
        await check(.noLeak)
        log("   VPN status after the checks: \(manager.status.rawValue)")
        try? await Task.sleep(until: relayOutageEnds + .seconds(1))
        if await waitUntil({ await self.hasFreshHandshake() }, seconds: 30) {
            log("   Recovered by itself: handshake completed once the relay was reachable")
        } else {
            log("   No handshake after the outage; reconnecting")
            guard await reconnect() else { return }
        }

        log("3. Start failure (the extension stops, and every restart for \(outage) s fails as with no usable configuration)")
        let outageEnds = ContinuousClock.now + .seconds(outage)
        manager.simulateProviderFailure()
        guard await waitUntil({ manager.status != .connected }, seconds: 10) else {
            log("   The extension did not stop. Is this a Debug build of the extension?")
            return
        }
        let down = ContinuousClock.now
        if await waitUntil({ manager.status == .connected }, seconds: 15) {
            let gap = (ContinuousClock.now - down).formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow))
            log("   Back up \(gap) after stopping (about the gap a crash leaves)")
        } else {
            log("   VPN status: \(manager.status.rawValue) (the tunnel did not come back up)")
        }
        if let reason = await manager.providerStatus()?.blockingReason {
            log("   Blocking state reported: \(reason)")
        } else {
            log("   UNKNOWN no blocking state reported. Is this a Debug build of extension 0.1.5 or later?")
        }
        await check(.noLeak)
        log("   VPN status after the checks: \(manager.status.rawValue)")
        try? await Task.sleep(until: outageEnds + .seconds(1))
        // A blocking tunnel stays up until it is stopped; restart it to leave the blocking state.
        await manager.disconnect()
        _ = await waitUntil({ manager.status == .disconnected }, seconds: 10)
        guard await reconnect() else { return }

        log("4. User disconnect")
        await manager.disconnect()
        _ = await waitUntil({ manager.status == .disconnected }, seconds: 10)
        log("   VPN status: \(manager.status.rawValue)")
        try? await Task.sleep(for: .seconds(2))
        await check(.afterDisconnect)
        guard await reconnect() else { return }

        log("5. Back on the tunnel")
        await check(.tunnel)
        log("Done.")
    }

    enum Expectation {
        /// Connected: traffic must exit via Mullvad and nothing may leave directly.
        case tunnel
        /// During an outage: nothing may reach the internet. No route (dropped) passes; a Mullvad
        /// exit means the tunnel was back and proves nothing; any other exit is fail-open.
        case noLeak
        /// After a user Disconnect (auto-reconnect off): measured. A direct exit means macOS lets
        /// traffic flow normally after a deliberate disconnect (spec NET-10 asks to know this).
        case afterDisconnect
    }

    private func check(_ expectation: Expectation) async {
        let exit = await exitCheck.verifyExit()
        let leak = await probe.probe()
        let exitLine: String
        switch (expectation, exit) {
        case (.tunnel, .mullvadExit): exitLine = "PASS exit is Mullvad"
        case (.noLeak, .unknown): exitLine = "PASS no route to the internet (dropped)"
        case (.noLeak, .mullvadExit): exitLine = "UNKNOWN exit is Mullvad: the tunnel was already back, so the outage was not observed"
        case (.noLeak, .notMullvadExit): exitLine = "FAIL traffic reached the internet outside Mullvad (fail-open)"
        case (.afterDisconnect, .unknown): exitLine = "RESULT no internet after Disconnect: macOS keeps blocking"
        case (.afterDisconnect, .notMullvadExit): exitLine = "RESULT normal internet after Disconnect: macOS stops enforcing when you disconnect on purpose"
        case (.afterDisconnect, .mullvadExit): exitLine = "RESULT still on Mullvad: the tunnel came back by itself"
        default: exitLine = "FAIL exit check: \(exit)"
        }
        let probeLine: String
        switch (expectation, leak) {
        case (_, .blockedAsExpected): probeLine = "PASS nothing left over the physical interface directly"
        case (.afterDisconnect, .reachedNetwork): probeLine = "RESULT the physical interface reaches the internet directly after Disconnect"
        case (_, .reachedNetwork): probeLine = "FAIL a request bound to the physical interface exited outside Mullvad (leak)"
        case (.tunnel, .unknown): probeLine = "UNKNOWN physical-interface probe inconclusive"
        case (_, .unknown): probeLine = "RESULT physical-interface probe inconclusive: no control path while the tunnel is down, so silence proves nothing either way (D-022)"
        }
        log("   " + exitLine)
        log("   " + probeLine)
    }

    private func reconnect() async -> Bool {
        for attempt in 1...2 {
            await setup.connect()
            if await waitUntil({ self.setup.manager.status == .connected }, seconds: 20) {
                log("   Reconnected (attempt \(attempt))")
                return true
            }
        }
        log("   Could not reconnect. Removing the VPN configuration to restore the normal connection.")
        try? await setup.manager.removeConfiguration()
        return false
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool, seconds: Int) async -> Bool {
        for _ in 0..<(seconds * 4) {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return condition()
    }

    private func waitUntil(_ condition: @escaping @MainActor () async -> Bool, seconds: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return await condition()
    }

    private func hasFreshHandshake() async -> Bool {
        guard let age = await setup.manager.providerStatus()?.handshakeAgeMs else { return false }
        return age < 30_000
    }

    private func log(_ line: String) {
        lines.append(line)
    }
}

struct FailClosedSelfTestView: View {
    @State var test: FailClosedSelfTest

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Fail-closed self-test (Debug build)").font(.callout.weight(.semibold))
                Spacer()
                Button(test.running ? "Running…" : "Run") { Task { await test.run() } }.disabled(test.running)
            }
            Text("Breaks the tunnel on purpose and checks that nothing leaves this Mac, then reconnects. The internet is unavailable for up to a minute while it runs.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(Array(test.lines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption.monospaced())
                    .foregroundStyle(line.contains("FAIL") ? .red : line.contains("PASS") ? .green : .primary)
            }
        }
        .padding(12)
        .background(.orange.opacity(0.08), in: .rect(cornerRadius: 8))
    }
}
#endif
