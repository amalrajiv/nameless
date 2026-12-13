import Foundation
import Network
import NetworkExtension
import Observation
import SwiftUI
import SystemExtensions
import WebKit
import os

/// THROWAWAY SPIKE S3 (docs/experiments/S3.md). Installs the lab's content filter, which drops every
/// flow attributed to this app unless it goes to loopback, then runs probes:
/// - the app's own URLSession, direct: must be dropped (sanity check of the filter);
/// - a WKWebView, direct: must be dropped. If it loads, WebKit's flows are not attributed to the app;
/// - a WKWebView through a SOCKS5 proxy on loopback: must load (the proxy is another process);
/// - after disabling the filter, the direct web view must load again (control).
@MainActor
@Observable
final class FilterSpike: NSObject {
    static let extensionID = "app.nameless.TunnelLab.Filter"
    static let log = Logger(subsystem: "app.nameless.TunnelLab", category: "s3")

    var lines: [String] = []
    var proxyPort = "18090"
    var proxyUser = ""
    var proxyPassword = ""
    private var webViews: [WKWebView] = []

    // MARK: Install

    func activate() {
        record("Requesting activation of \(Self.extensionID)")
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func deactivate() {
        record("Requesting deactivation of \(Self.extensionID)")
        let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func enableFilter() async {
        let manager = NEFilterManager.shared()
        do {
            try await manager.loadFromPreferences()
            let configuration = NEFilterProviderConfiguration()
            configuration.filterSockets = true
            configuration.filterPackets = false
            manager.providerConfiguration = configuration
            manager.localizedDescription = "Nameless filter spike (S3)"
            manager.isEnabled = true
            try await manager.saveToPreferences()
            record("Filter enabled")
        } catch {
            record("Enable failed: \(error.localizedDescription)")
        }
    }

    func setFilter(enabled: Bool) async {
        let manager = NEFilterManager.shared()
        do {
            try await manager.loadFromPreferences()
            manager.isEnabled = enabled
            try await manager.saveToPreferences()
            record("Filter \(enabled ? "enabled" : "disabled")")
        } catch {
            record("Change failed: \(error.localizedDescription)")
        }
    }

    func removeFilter() async {
        let manager = NEFilterManager.shared()
        do {
            try await manager.loadFromPreferences()
            try await manager.removeFromPreferences()
            record("Filter configuration removed")
        } catch {
            record("Remove failed: \(error.localizedDescription)")
        }
    }

    func status() async {
        let manager = NEFilterManager.shared()
        try? await manager.loadFromPreferences()
        record("Filter configured: \(manager.providerConfiguration != nil), enabled: \(manager.isEnabled)")
    }

    // MARK: Probes

    func runProbes() async {
        record("— probes —")
        await urlSessionProbe()
        await webProbe(name: "web view, direct", proxied: false)
        await webProbe(name: "web view, via loopback proxy", proxied: true)
        record("— done —")
    }

    private func urlSessionProbe() async {
        let session = URLSession(configuration: .ephemeral)
        do {
            let (_, response) = try await session.data(from: URL(string: "https://example.com/?s3=\(UUID().uuidString.prefix(6))")!)
            record("app URLSession, direct: LOADED (\((response as? HTTPURLResponse)?.statusCode ?? 0))")
        } catch {
            record("app URLSession, direct: failed (\((error as NSError).code))")
        }
    }

    private func webProbe(name: String, proxied: Bool) async {
        let store = WKWebsiteDataStore.nonPersistent()
        if proxied, let port = NWEndpoint.Port(proxyPort) {
            var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: port))
            proxy.allowFailover = false
            proxy.applyCredential(username: proxyUser, password: proxyPassword)
            store.proxyConfigurations = [proxy]
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        webViews.append(webView)
        webView.load(URLRequest(url: URL(string: "https://example.org/?s3=\(UUID().uuidString.prefix(6))")!))
        try? await Task.sleep(for: .milliseconds(500))
        for _ in 0..<60 where webView.isLoading { try? await Task.sleep(for: .milliseconds(250)) }
        let title = (try? await webView.evaluateJavaScript("document.title") as? String) ?? ""
        record("\(name): \(title.isEmpty ? "failed (no page)" : "LOADED (\(title))")")
    }

    private func record(_ line: String) {
        lines.append(line)
        Self.log.notice("S3 lab: \(line, privacy: .public)")
    }
}

extension FilterSpike: OSSystemExtensionRequestDelegate {
    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in self.record("Needs approval: System Settings → General → Login Items & Extensions → Network Extensions") }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in self.record("Extension request finished: \(result == .completed ? "completed" : "after restart")") }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: any Error) {
        let ns = error as NSError
        Task { @MainActor in self.record("Extension request failed: \(ns.domain) \(ns.code) \(ns.localizedDescription)") }
    }
}

struct FilterSpikeView: View {
    @Bindable var spike: FilterSpike

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("S3: content filter attribution").font(.title2.weight(.semibold))
            Text("Drops every connection this app makes unless it goes to this Mac (loopback). Other apps are not affected. Remove it when done.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("1. Activate filter extension") { spike.activate() }
                Button("2. Enable filter") { Task { await spike.enableFilter() } }
                Button("Status") { Task { await spike.status() } }
            }
            HStack {
                Text("Proxy port"); TextField("port", text: $spike.proxyPort).frame(width: 70)
                Text("User"); TextField("user", text: $spike.proxyUser).frame(width: 110)
                Text("Password"); TextField("password", text: $spike.proxyPassword).frame(width: 160)
            }
            HStack {
                Button("3. Run probes") { Task { await spike.runProbes() } }
                Button("Disable filter") { Task { await spike.setFilter(enabled: false) } }
                Button("Re-enable filter") { Task { await spike.setFilter(enabled: true) } }
            }
            HStack {
                Button("Remove filter") { Task { await spike.removeFilter() } }
                Button("Deactivate filter extension") { spike.deactivate() }
            }
            ScrollView {
                Text(spike.lines.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 6))
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 420)
    }
}
