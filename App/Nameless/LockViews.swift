import AppKit
import LocalAuthentication
import SwiftUI

/// Touch ID, or the Mac's password, through macOS's own panel. Nameless never sees either.
enum PresenceCheck {
    @MainActor static func ask() async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "Keep Locked"
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "show your Nameless pages")) ?? false
    }
}

/// Over the whole window while the session is locked (ISO-05). The pages underneath are not drawn into it
/// and are hidden from accessibility, so nothing of them can be read until the user is back.
struct LockScreen: View {
    let model: BrowserModel
    @State private var isAsking = false

    var body: some View {
        ZStack {
            Backdrop()
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 26, weight: .semibold)).foregroundStyle(Look.yellow).accessibilityHidden(true)
                Text("Nameless is locked").font(.system(size: 28, weight: .bold))
                Text("Your pages are hidden because your Mac locked or went to sleep. Unlock with Touch ID or your Mac's password.")
                    .font(.system(size: 15)).fixedSize(horizontal: false, vertical: true)
                if let problem = model.lockProblem { Text(problem).font(.system(size: 13)).foregroundStyle(Look.coral) }
                HStack(spacing: 10) {
                    Button("Wipe and Start Over") { model.panicWipe() }.buttonStyle(QuietButtonStyle())
                    Spacer()
                    Button(isAsking ? "Waiting\u{2026}" : "Unlock") {
                        isAsking = true
                        Task { await model.unlock(); isAsking = false }
                    }
                    .buttonStyle(YellowButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(isAsking)
                }
                .padding(.top, 6)
            }
            .padding(36)
            .frame(width: 480, alignment: .leading)
            .glassPanel(.rect(cornerRadius: 24))
        }
        .foregroundStyle(Look.text)
        .environment(\.colorScheme, .dark)
    }
}
