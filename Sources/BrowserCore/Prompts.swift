public import Foundation
public import PermissionPolicy

/// A permission request waiting for the user (PD-01). Names the top-level origin only.
public struct PermissionPrompt: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let capability: Capability
    /// The top-level origin, in display form (scheme and ASCII host).
    public let origin: String
}

/// A page asked to open another app (PD-05). Nothing launches unless the user confirms.
public struct ExternalSchemePrompt: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let scheme: String
    public let url: URL
    /// The app macOS would open, or `nil` if none is registered for the scheme.
    public let appName: String?
    /// The origin of the page that asked, in display form.
    public let requestingOrigin: String
}

/// Keeps a prompt's buttons disabled for a short time after it appears and after every focus
/// change, so a click aimed at the page (or a double-click bait) cannot land on "Allow" (PD-01).
public struct PromptActivationGate: Sendable, Hashable {
    public let delay: Duration
    private var enabledAt: ContinuousClock.Instant

    public init(shownAt: ContinuousClock.Instant, delay: Duration = PermissionPolicy.promptActivationDelay) {
        self.delay = delay
        self.enabledAt = shownAt.advanced(by: delay)
    }

    public func isEnabled(at now: ContinuousClock.Instant) -> Bool {
        now >= enabledAt
    }

    /// Call when the window gains or loses focus while the prompt is visible.
    public mutating func focusChanged(at now: ContinuousClock.Instant) {
        enabledAt = max(enabledAt, now.advanced(by: delay))
    }

    /// How long until the buttons enable, for scheduling a UI refresh.
    public func remaining(at now: ContinuousClock.Instant) -> Duration {
        max(.zero, now.duration(to: enabledAt))
    }
}

extension Capability {
    /// Plain-language name for prompts.
    public var displayName: String {
        switch self {
        case .camera: return "use your camera"
        case .microphone: return "use your microphone"
        case .cameraAndMicrophone: return "use your camera and microphone"
        case .geolocation: return "know your location"
        case .notifications: return "show notifications"
        case .screenCapture: return "record your screen"
        case .deviceMotion: return "use motion sensors"
        }
    }
}
