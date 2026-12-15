import AppKit
import SwiftUI
import BrowserCore
import ContentShield
import SessionIsolation

/// Nameless → Settings… (⌘,): tabs along the top, as Mac apps do (D-039).
struct NamelessSettings: View {
    let model: BrowserModel

    var body: some View {
        TabView {
            SwiftUI.Tab("VPN", systemImage: "lock.shield") { pane { ProtectionSetupView(model: model) } }
            SwiftUI.Tab("Protection", systemImage: "shield.lefthalf.filled") { pane { ProtectionPane(model: model) } }
            SwiftUI.Tab("Privacy", systemImage: "eye.slash") { pane { PrivacyPane(model: model) } }
            SwiftUI.Tab("About", systemImage: "info.circle") { pane { AboutPane() } }
        }
        .frame(width: 640, height: 600)
        .tint(Look.yellow)
        .preferredColorScheme(.dark)
    }

    private func pane(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content() }
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background { Backdrop() }
    }
}

/// A titled group on a Settings tab.
struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        // The same as the cards the VPN and blocking views draw themselves.
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Look.fill, in: .rect(cornerRadius: 12))
    }
}

struct ProtectionPane: View {
    let model: BrowserModel

    var body: some View {
        ShieldSettings(model: model)
        SettingsCard(title: "Changed for this session") {
            let relaxed = model.relaxedSites.sites.sorted(), unblocked = model.siteExceptions.sites.sorted(), scriptless = model.scriptlessSites.sites.sorted()
            if relaxed.isEmpty && unblocked.isEmpty && scriptless.isEmpty {
                Text("Every site is strict, has ads and trackers blocked and runs JavaScript. Change one in its shield panel.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(relaxed, id: \.self) { row($0, what: "Strict mode off", undo: "Make Strict") { model.restore($0, in: model.relaxedSites) } }
            ForEach(unblocked, id: \.self) { row($0, what: "Blocking off", undo: "Block Again") { model.restore($0, in: model.siteExceptions) } }
            ForEach(scriptless, id: \.self) { row($0, what: "JavaScript off", undo: "Turn On") { model.restore($0, in: model.scriptlessSites) } }
        }
        SettingsCard(title: "On every site") {
            Text("Tracking tags such as utm_source, fbclid and gclid are removed from addresses before they load, and every site is told you do not want your data sold or shared (Global Privacy Control). No Do Not Track header is sent: it is ignored, and it makes a browser easier to recognise.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        SettingsCard(title: "Strict mode") {
            Text("On by default for every site. It turns off features that attacks often use: WebAssembly, 3D, peer-to-peer connections, the web database, file previews, web audio and service workers. Turning it off for a site brings them back, with JavaScript still slower than in Safari.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("Video calls never work in Nameless: they would reveal your real address past the VPN.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ site: String, what: String, undo: String, action: @escaping (String) -> Void) -> some View {
        HStack {
            Text(site).fontWeight(.medium).lineLimit(1).truncationMode(.head)
            Spacer()
            Text(what).font(.callout).foregroundStyle(Look.coral)
            Button(undo) { action(site) }
        }
    }
}

struct PrivacyPane: View {
    @Bindable var model: BrowserModel

    var body: some View {
        SearchSettings(model: model)
        SettingsCard(title: "Names of tabs and bookmarks") {
            Toggle("Hide them", isOn: $model.hidesNames).toggleStyle(.switch)
            Text("Other tabs and your bookmarks show as blanks until you point at them, for when someone can see your screen. Also with \u{21E7}\u{2318}H.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        SettingsCard(title: "When you leave your Mac") {
            Toggle("Lock when the Mac locks or sleeps", isOn: $model.locksWhenMacLocks).toggleStyle(.switch)
            Picker("Wipe everything after", selection: $model.wipeAfterMinutes) {
                ForEach(IdleWipe.choices, id: \.self) { minutes in Text(minutes == 0 ? "Never" : "\(minutes) minutes away").tag(minutes) }
            }
            .fixedSize()
            Text("Away means no keyboard, mouse or trackpad use anywhere on your Mac. Nothing is wiped while sound or video plays. Bookmarks always stay.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("In a hurry, with Nameless in front: \u{2325}\u{21E7}\u{2318}\u{232B} wipes everything at once and hides Nameless, without asking.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        SettingsCard(title: "What Nameless keeps on this Mac") {
            VStack(alignment: .leading, spacing: 6) {
                Text("\u{2022} Your bookmarks, encrypted, with the key in your keychain")
                Text("\u{2022} Your Mullvad configuration, in your keychain")
                Text("\u{2022} The ad and tracker lists")
                Text("\u{2022} These settings, and the window's size")
            }
            .font(.callout)
            Text("Never: history, cookies, sign-ins, website data, the cache or the list of downloads. Tabs are forgotten when you quit or start a New Session.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        #if DEBUG
        DiskTraceAuditView()
        #endif
    }
}

struct AboutPane: View {
    var body: some View {
        HStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Nameless").font(.system(size: 22, weight: .bold))
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")").foregroundStyle(.secondary)
                Text("Early version for testing. It has not had an independent security review.").font(.callout).foregroundStyle(Look.coral)
            }
        }
        SettingsCard(title: "Built with") {
            credit("GotaTun", "Mullvad's WireGuard, MPL-2.0")
            credit("ring", "cryptography for GotaTun, ISC-style licence")
            credit("smoltcp", "TCP/IP for the in-app tunnel, 0BSD")
            credit("adblock-rust", "Brave's filter engine, MPL-2.0")
            credit("Public Suffix List", "publicsuffix.org, MPL-2.0")
            Text("And smaller Rust packages they use, each under its own licence.").font(.callout).foregroundStyle(.secondary)
        }
        SettingsCard(title: "Fetched while you use it, not included") {
            ForEach(FilterSource.all) { source in credit(source.name, "by \(source.authors), \(source.licence)") }
        }
    }

    private func credit(_ name: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name).fontWeight(.medium).frame(width: 150, alignment: .leading)
            Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
