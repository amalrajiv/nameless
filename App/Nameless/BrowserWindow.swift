import SwiftUI
import WebKit
import NetworkGuardian

struct BrowserWindow: View {
    @Bindable var model: BrowserModel
    @State private var address = ""

    var body: some View {
        VStack(spacing: 0) {
            TabStrip(model: model)
            Divider()
            content
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                GuardianBadge(state: model.guardianState)
            }
            ToolbarItem(placement: .principal) {
                AddressField(text: $address) { model.submitAddress(address) }
                    .frame(minWidth: 360, idealWidth: 560)
            }
        }
        .navigationTitle("Nameless") // Generic title: no page title in window lists or previews.
    }

    @ViewBuilder private var content: some View {
        if model.isProtected, let tab = model.selectedTab, let controller = tab.controller, !controller.isSuspended {
            WebViewHost(webView: controller.webView)
        } else {
            GateBlockedView(state: model.guardianState, feedback: model.addressFeedback)
        }
    }
}

/// UI-01 groundwork: plain text field, no suggestions, no network on keystrokes (APP-03).
struct AddressField: View {
    @Binding var text: String
    var onSubmit: () -> Void

    var body: some View {
        TextField("Address", text: $text)
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            .textContentType(nil)
            .onSubmit(onSubmit)
    }
}

struct TabStrip: View {
    @Bindable var model: BrowserModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(model.tabs) { tab in
                    TabButton(title: tab.title, isSelected: tab.id == model.selectedTabID,
                              select: { model.selectedTabID = tab.id },
                              close: { model.close(tab) })
                }
                Button { model.newTab() } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("New Tab")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
    }
}

struct TabButton: View {
    let title: String
    let isSelected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1).frame(maxWidth: 160, alignment: .leading)
            Button(action: close) { Image(systemName: "xmark").imageScale(.small) }
                .buttonStyle(.borderless)
                .help("Close Tab")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(isSelected ? Color.secondary.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
        .contentShape(.rect)
        .onTapGesture(perform: select)
    }
}

/// Truthful status label (spec §17.2 rule 10): configured / connected / verified / blocked.
/// "Protected" appears only when the Guardian's gate is open.
struct GuardianBadge: View {
    let state: GuardianState

    var body: some View {
        Label(GuardianText.title(for: state), systemImage: state.isProtected ? "checkmark.shield" : "xmark.shield")
            .foregroundStyle(state.isProtected ? .green : .red)
            .help(GuardianText.title(for: state))
    }
}

struct GateBlockedView: View {
    let state: GuardianState
    let feedback: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Browsing is blocked", systemImage: "lock.shield")
                    .font(.title2.weight(.semibold))
                Text(GuardianText.explanation(for: state))
                    .fixedSize(horizontal: false, vertical: true)

                let failures = GuardianText.failures(for: state)
                if !failures.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Checks that have not passed").font(.headline)
                        ForEach(failures, id: \.self) { Text("• " + $0) }
                    }
                }

                if let feedback {
                    Text(feedback).foregroundStyle(.secondary)
                }

                Divider()
                Text("Nameless does not load any web content, create any website storage, or fall back to your normal network until the VPN tunnel is connected and independently verified.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(32)
            .frame(maxWidth: 640, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
