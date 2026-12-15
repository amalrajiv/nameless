import SwiftUI
import BrowserCore
import ContentShield

/// Ad and tracker blocking for the page that is showing. WebKit does not tell what it blocked, so
/// there is no number here.
struct ShieldButton: View {
    let model: BrowserModel
    @State private var isOpen = false

    var body: some View {
        if let trackers = model.trackers {
            let isOff = model.siteExceptions.contains(model.activeController?.committedURL)
            Button { isOpen.toggle() } label: {
                Image(systemName: !trackers.isReady || isOff ? "shield.slash" : "shield.lefthalf.filled")
                    .foregroundStyle(!trackers.isReady || isOff ? Look.coral : Look.text)
            }
            .buttonStyle(.panel)
            .help("Ad and tracker blocking")
            .accessibilityLabel(isOff ? "Ad and tracker blocking, off for this site" : trackers.isReady ? "Ad and tracker blocking, on" : "Ad and tracker blocking, not ready")
            .popover(isPresented: $isOpen, arrowEdge: .bottom) { ShieldPanel(model: model, trackers: trackers).preferredColorScheme(.dark) }
        }
    }
}

struct ShieldPanel: View {
    let model: BrowserModel
    let trackers: TrackerShield

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Ad and tracker blocking").font(.headline)
            if let controller = model.activeController, let site = SiteExceptions.site(of: controller.committedURL), trackers.isReady {
                Toggle(isOn: Binding(
                    get: { !model.siteExceptions.contains(controller.committedURL) },
                    set: { controller.setBlocking($0) }
                )) { Text("Block on \(site)").lineLimit(1).truncationMode(.head) }
                    .toggleStyle(.switch)
                Text("Switch it off if this site does not work, then try again. It comes back on with a new session or when you quit.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ShieldStatus(trackers: trackers)
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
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
                Text("Not working yet: the lists have not arrived.").foregroundStyle(.orange)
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
                ForEach(FilterSource.all) { source in
                    Text("\(source.name): by \(source.authors), \(source.licence)").textSelection(.enabled)
                }
                .font(.caption).foregroundStyle(.secondary)
                Text("Fetched once a day through the VPN. The list's website sees the VPN's address and the time, and nothing about you or the sites you visit.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        }
    }
}
