public import Foundation
public import SystemExtensions

/// Activates the packet-tunnel System Extension embedded in the app (spec §8.3).
/// The app must be in /Applications, and the user approves it once in System Settings.
@MainActor
public final class SystemExtensionInstaller: NSObject {
    public enum Outcome: Sendable, Equatable {
        case activated
        case needsUserApproval
        case willCompleteAfterRestart
        case failed(code: Int)
    }

    public let extensionIdentifier: String
    private var continuation: CheckedContinuation<Outcome, Never>?
    /// Called when the user still has to approve the extension in System Settings.
    public var onNeedsApproval: (() -> Void)?

    public init(extensionIdentifier: String) {
        self.extensionIdentifier = extensionIdentifier
    }

    /// Submits an activation request and waits for its result. Replaces an older installed version.
    public func activate() async -> Outcome {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: extensionIdentifier, queue: .main)
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    private func finish(_ outcome: Outcome) {
        continuation?.resume(returning: outcome)
        continuation = nil
    }
}

extension SystemExtensionInstaller: OSSystemExtensionRequestDelegate {
    nonisolated public func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    nonisolated public func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        MainActor.assumeIsolated { onNeedsApproval?() }
    }

    nonisolated public func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        let outcome: Outcome = result == .completed ? .activated : .willCompleteAfterRestart
        MainActor.assumeIsolated { finish(outcome) }
    }

    nonisolated public func request(_ request: OSSystemExtensionRequest, didFailWithError error: any Error) {
        let code = (error as NSError).code
        MainActor.assumeIsolated { finish(.failed(code: code)) }
    }
}
