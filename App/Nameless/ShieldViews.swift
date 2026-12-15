import SwiftUI
import BrowserCore
import ContentShield

/// This site's protections: ad and tracker blocking, and strict mode. WebKit does not tell what it
/// blocked, so there is no number here.
struct ShieldButton: View {
    let model: BrowserModel
    @State private var isOpen = false

    var body: some View {
        let controller = model.activeController
        if model.trackers != nil || SiteExceptions.site(of: controller?.committedURL) != nil {
            let isWeaker = !(model.trackers?.isReady ?? true) || model.siteExceptions.contains(controller?.committedURL) || controller?.isRelaxed == true
            Button { isOpen.toggle() } label: {
                Image(systemName: isWeaker ? "shield.slash" : "shield.lefthalf.filled").foregroundStyle(isWeaker ? Look.coral : Look.text)
            }
            .buttonStyle(.panel)
            .help("This site's protections")
            .accessibilityLabel(isWeaker ? "This site's protections, some off" : "This site's protections, all on")
            .popover(isPresented: $isOpen, arrowEdge: .bottom) { ShieldPanel(model: model).preferredColorScheme(.dark) }
        }
    }
}

struct ShieldPanel: View {
    let model: BrowserModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let controller = model.activeController, let site = SiteExceptions.site(of: controller.committedURL) {
                Text(site).font(.headline).lineLimit(1).truncationMode(.head)
                Toggle(isOn: Binding(get: { !controller.isRelaxed }, set: { controller.setStrict($0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Strict mode")
                        Text(controller.isRelaxed
                             ? "Off. Storage, maps, 3D, audio and file previews work, with slower JavaScript. Video calls stay off, so your IP cannot leak."
                             : "Turns off features attacks often use. If this site does not work, switch it off for this site.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                Toggle(isOn: Binding(get: { controller.runsScripts }, set: { controller.setScripts($0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("JavaScript")
                        if !controller.runsScripts {
                            Text("Off. The page is quieter and harder to track, but parts of it may not work.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .toggleStyle(.switch)
                let blocks = model.trackers?.isReady == true
                if blocks {
                    Toggle(isOn: Binding(get: { !model.siteExceptions.contains(controller.committedURL) }, set: { controller.setBlocking($0) })) {
                        Text("Block ads and trackers")
                    }
                    .toggleStyle(.switch)
                }
                Text("Everything here comes back on with a new session or when you quit.")
                    .font(.callout).foregroundStyle(.secondary)
                Divider()
            }
            if let trackers = model.trackers { ShieldStatus(trackers: trackers) }
        }
        .padding(16)
        .frame(width: 330, alignment: .leading)
    }
}

/// Beside the address while the site is out of strict mode, so that is never forgotten.
struct RelaxedBadge: View {
    let controller: BrowserTabController?

    var body: some View {
        if controller?.isRelaxed == true {
            Text("Relaxed")
                .font(.caption2.weight(.bold))
                .foregroundStyle(Look.onYellow)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Look.coral, in: .capsule)
                .fixedSize()
                .help("Strict mode is off for this site until New Session or quit.")
        }
    }
}

struct ShieldStatus: View {
    let trackers: TrackerShield

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if trackers.isReady, let updated = trackers.updated {
                Text("\(trackers.filters.formatted()) rules, updated \(updated.formatted(date: .abbreviated, time: .shortened)).")
            } else if trackers.isUpdating {
                Text("Getting the lists for the first time\u{2026}")
            } else {
                Text("Not working yet: the lists have not arrived.").foregroundStyle(Look.coral)
            }
            switch trackers.problem {
            case .notFetched?: Text("The last update could not be fetched. Nameless will try again.")
            case .notAList?: Text("The last update was not usable and was thrown away. Nameless will try again.")
            case .notCompiled?: Text("WebKit did not accept the last update. Nameless will try again.")
            case nil: EmptyView()
            }
        }
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct ShieldSettings: View {
    let model: BrowserModel

    var body: some View {
        if let trackers = model.trackers {
            VStack(alignment: .leading, spacing: 8) {
                Text("Ad and tracker blocking").font(.headline)
                ShieldStatus(trackers: trackers)
                Button(trackers.isUpdating ? "Updating\u{2026}" : "Update Now") { model.updateTrackersNow() }
                    .disabled(trackers.isUpdating || !model.isProtected)
                Text("Fetched once a day through the VPN. The list's website sees the VPN's address and the time, and nothing about you or the sites you visit.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Look.fill, in: .rect(cornerRadius: 12))
        }
    }
}
