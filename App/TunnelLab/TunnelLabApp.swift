import SwiftUI

/// THROWAWAY SPIKE (docs/EXPERIMENTS.md Q15). A tiny app that activates the hello-world packet-tunnel
/// System Extension and drives its VPN configuration. Not part of the Nameless product.
@main
struct TunnelLabApp: App {
    @State private var lab = TunnelLab()

    var body: some Scene {
        Window("Nameless Tunnel Lab", id: "lab") {
            TunnelLabView(lab: lab)
                .frame(minWidth: 560, minHeight: 520)
                .task { await lab.refresh() }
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
