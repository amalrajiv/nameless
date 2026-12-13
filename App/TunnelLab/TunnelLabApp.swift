import SwiftUI
import UniformTypeIdentifiers

/// THROWAWAY SPIKE (docs/EXPERIMENTS.md Q15). A tiny app that activates the hello-world packet-tunnel
/// System Extension and drives its VPN configuration. Not part of the Nameless product.
@main
struct TunnelLabApp: App {
    @State private var lab = TunnelLab()
    @State private var filterSpike = FilterSpike()

    var body: some Scene {
        Window("Nameless Tunnel Lab", id: "lab") {
            TunnelLabView(lab: lab)
                .frame(minWidth: 620, minHeight: 760)
                .task { await lab.refresh() }
        }
        .restorationBehavior(.disabled)

        Window("S3 Filter Spike", id: "filter") {
            FilterSpikeView(spike: filterSpike)
        }
        .restorationBehavior(.disabled)
    }
}

struct TunnelLabView: View {
    @Bindable var lab: TunnelLab

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Hello-world packet tunnel").font(.title2.weight(.semibold))
            Text("Routes only the test range 198.51.100.0/24 and drops it. Your normal internet is not affected. There is no VPN server and no WireGuard yet.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow { Text("System Extension").bold(); Text(lab.extensionState) }
                GridRow { Text("VPN configuration").bold(); Text(lab.configurationState) }
                GridRow { Text("Connection").bold(); Text(lab.connectionState) }
                GridRow { Text("Provider reply").bold(); Text(lab.providerReply) }
            }

            HStack {
                Button("1. Activate extension") { lab.activateExtension() }
                Button("2. Install configuration") { Task { await lab.installConfiguration() } }
                Button("3. Connect") { Task { await lab.connect() } }
            }
            HStack {
                Button("Ask provider") { Task { await lab.askProvider() } }
                Button("Send test packet") { lab.sendTestPacket() }
                Button("Disconnect") { lab.disconnect() }
            }
            HStack {
                Button("Remove configuration") { Task { await lab.removeConfiguration() } }
                Button("Deactivate extension") { lab.deactivateExtension() }
                Button("Refresh") { Task { await lab.refresh() } }
            }

            Divider()
            WireGuardSection(lab: lab)
            Divider()

            Text("Event log").font(.headline)
            ScrollView {
                Text(lab.events.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(minHeight: 160)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 6))
        }
        .padding(20)
    }
}

/// Paste a Mullvad WireGuard configuration. The text box is cleared on import; the configuration
/// stays in memory only until you quit the lab or press Forget.
struct WireGuardSection: View {
    @Bindable var lab: TunnelLab
    @State private var pasted = ""
    @State private var choosingFile = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("WireGuard (Mullvad)").font(.headline)
            Text("Choose the .conf file downloaded from mullvad.net → Account → WireGuard configuration (Generate key, pick a server, Download file). Choosing the file keeps the private key off the clipboard. It is checked, kept in memory only, and never saved. While connected, all of this Mac's traffic goes through the relay; if the tunnel fails, macOS falls back to your normal connection (the lab does not enforce fail-closed).")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if lab.hasImportedConfig {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lab.importedSummary, id: \.self) { Text($0).font(.callout.monospaced()) }
                }
                HStack {
                    Button("Connect over WireGuard") { Task { await lab.connectWireGuard() } }
                    Button("Disconnect") { lab.disconnect() }
                    Button("Forget configuration") { lab.forgetConfig() }
                }
            } else {
                TextEditor(text: $pasted)
                    .font(.caption.monospaced())
                    .frame(height: 110)
                    .autocorrectionDisabled()
                    .overlay(alignment: .topLeading) {
                        if pasted.isEmpty {
                            Text("[Interface]\nPrivateKey = …").font(.caption.monospaced()).foregroundStyle(.tertiary).padding(6)
                        }
                    }
                HStack(alignment: .top) {
                    Button("Choose .conf file…") { choosingFile = true }
                    Button("Import pasted text") {
                        lab.importConfig(pasted)
                        pasted = "" // never leave the key sitting in the text box
                    }
                    .disabled(pasted.isEmpty)
                    VStack(alignment: .leading) {
                        ForEach(lab.importProblems, id: \.self) {
                            Text($0).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data, .plainText], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            lab.importConfigFile(at: url)
        }
    }
}
