import SwiftUI
import NetworkGuardian
import UniformTypeIdentifiers

/// First run (D-039): what Nameless is, the Mullvad file, then the checks, one screen each.
struct FirstRunSetup: View {
    let model: BrowserModel
    let setup: AppTunnelSetup

    var body: some View {
        let step = model.setupStep ?? 0
        ZStack {
            Backdrop()
            VStack(spacing: 26) {
                StepDots(at: step)
                Group {
                    switch step {
                    case 0: Welcome { model.setupStep = 1 }
                    case 1: MullvadFile(setup: setup) { model.setupStep = 0 }
                    default: Checks(state: model.guardianState, message: setup.message, start: model.finishSetup) { model.setupStep = 1 }
                    }
                }
                .padding(40)
                .frame(width: 560, alignment: .leading)
                .glassPanel(.rect(cornerRadius: 24))
                .id(step)
                .transition(.opacity)
            }
            .padding(40)
        }
        .foregroundStyle(Look.text)
        .environment(\.colorScheme, .dark)
        .animation(.easeOut(duration: 0.2), value: step)
        // A configuration has been accepted: on to the checks.
        .onChange(of: setup.summary != nil) { _, added in if added, step == 1 { model.setupStep = 2 } }
    }
}

private struct StepDots: View {
    let at: Int

    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { index in
                Capsule().fill(index == at ? Look.yellow : index < at ? Look.dim : Look.fill).frame(width: index == at ? 26 : 8, height: 8)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Step \(at + 1) of 3")
    }
}

private struct Welcome: View {
    let next: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Blanks(width: 22, height: 6, gap: 7, color: Look.yellow)
            Text("Welcome to Nameless").font(.system(size: 30, weight: .bold))
            Text("A browser that only works through your VPN.").font(.system(size: 16)).foregroundStyle(Look.dim)
            VStack(alignment: .leading, spacing: 12) {
                point("lock.shield", "Every page goes through Mullvad. If the VPN drops, Nameless stops instead of using your normal connection.")
                point("eye.slash", "No history, and no cookies or sign-ins once you quit. Only your bookmarks are kept, encrypted.")
                point("shield.lefthalf.filled", "Ads and trackers are blocked, and risky web features are off.")
            }
            .padding(.top, 4)
            HStack {
                Spacer()
                Button("Set Up", action: next).buttonStyle(YellowButtonStyle()).keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
        }
    }

    private func point(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(Look.yellow).frame(width: 22).accessibilityHidden(true)
            Text(text).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct MullvadFile: View {
    let setup: AppTunnelSetup
    let back: () -> Void
    @State private var isChoosing = false
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add your Mullvad configuration").font(.system(size: 24, weight: .bold))
            Text("Nameless needs a Mullvad account. You do this once.").font(.system(size: 14)).foregroundStyle(Look.dim)
            VStack(alignment: .leading, spacing: 10) {
                numbered(1, "Sign in at mullvad.net")
                numbered(2, "Open WireGuard configuration in your account")
                numbered(3, "Generate a key and choose a server")
                numbered(4, "Download the file, then choose it here")
            }
            Button { isChoosing = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "doc.badge.plus").font(.system(size: 16)).foregroundStyle(Look.yellow)
                    Text(setup.busy ? "Connecting\u{2026}" : "Choose .conf File\u{2026}").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("or drop it here").font(.system(size: 12)).foregroundStyle(Look.dim)
                }
                .padding(16)
                .background(isTargeted ? Look.yellow.opacity(0.18) : Look.fill, in: .rect(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Look.yellow.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [5, 4])) }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(setup.busy)
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first else { return false }
                Task { await setup.importFile(url) }
                return true
            } isTargeted: { isTargeted = $0 }
            if let message = setup.message {
                Label(message, systemImage: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(Look.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("The key is stored in your keychain, for Nameless only. You can delete the downloaded file afterwards.")
                .font(.system(size: 12)).foregroundStyle(Look.dim).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Back", action: back).buttonStyle(QuietButtonStyle())
                Spacer()
                Text("Only Nameless uses the VPN. You can change that in Settings.").font(.system(size: 12)).foregroundStyle(Look.dim)
            }
        }
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.data, .plainText], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { Task { await setup.importFile(url) } }
        }
    }

    private func numbered(_ number: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text(number, format: .number).font(.system(size: 12, weight: .bold, design: .rounded)).foregroundStyle(Look.onYellow)
                .frame(width: 22, height: 22).background(Look.yellow, in: .circle).accessibilityHidden(true)
            Text(text).font(.system(size: 14))
        }
    }
}

/// The real checks, as they run. Start Browsing waits for all six.
private struct Checks: View {
    let state: GuardianState
    let message: String?
    let start: () -> Void
    let back: () -> Void

    var body: some View {
        let results = VPNCheck.allCases.map { ($0, $0.result(in: state)) }
        let hasFailed = results.contains { $0.1 == .failed }
        VStack(alignment: .leading, spacing: 14) {
            Text(state.isProtected ? "The VPN is verified" : "Checking the VPN").font(.system(size: 24, weight: .bold))
            Text(hasFailed ? "A check failed, so nothing will load. Try another server, or check your Mullvad account."
                 : state.isProtected ? "Every check passed. Nameless checks again every minute, and after sleep or a network change."
                 : "Nothing loads until every check passes.")
                .font(.system(size: 14)).foregroundStyle(hasFailed ? Look.coral : Look.dim).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 9) {
                ForEach(results, id: \.0) { check, result in CheckRow(text: GuardianText.check(check), result: result) }
            }
            if let message { Text(message).font(.system(size: 13)).foregroundStyle(Look.coral).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if hasFailed || message != nil { Button("Back", action: back).buttonStyle(QuietButtonStyle()) }
                Spacer()
                Button("Start Browsing", action: start).buttonStyle(YellowButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(!state.isProtected)
            }
            .padding(.top, 4)
        }
    }
}

private struct CheckRow: View {
    let text: String
    let result: VPNCheck.Result
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch result {
                case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(red: 0.49, green: 0.84, blue: 0.64))
                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(Look.coral)
                case .waiting:
                    TimelineView(.animation(paused: reduceMotion)) { time in
                        Circle().trim(from: 0, to: 0.7).stroke(Look.dim, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .frame(width: 13, height: 13)
                            .rotationEffect(.degrees(time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360))
                    }
                }
            }
            .font(.system(size: 16))
            .frame(width: 20)
            Text(text).font(.system(size: 14)).foregroundStyle(result == .waiting ? Look.dim : Look.text)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(result == .passed ? "passed" : result == .failed ? "failed" : "checking")
    }
}

struct YellowButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Look.onYellow)
            .padding(.horizontal, 22)
            .frame(height: 36)
            .background(Look.yellow.opacity(configuration.isPressed ? 0.8 : 1), in: .capsule)
            .opacity(isEnabled ? 1 : 0.4)
    }
}

struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Look.text)
            .padding(.horizontal, 16)
            .frame(height: 32)
            .background(Color.white.opacity(configuration.isPressed ? 0.2 : 0.1), in: .capsule)
    }
}
