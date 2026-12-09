public import Foundation

/// Powerful features a page can ask for (PD-01).
public enum Capability: String, Sendable, Hashable, CaseIterable {
    case camera
    case microphone
    case cameraAndMicrophone
    case geolocation
    case notifications
    case screenCapture
    case deviceMotion

    /// Features with a public WebKit delegate that Nameless can mediate with a native prompt.
    /// Everything else is unavailable: no public API to mediate it means no access.
    public var isPromptable: Bool {
        switch self {
        case .camera, .microphone, .cameraAndMicrophone, .geolocation: return true
        case .notifications, .screenCapture, .deviceMotion: return false
        }
    }
}

/// An origin as `scheme://host:port`, compared exactly.
public struct SecurityOriginKey: Sendable, Hashable {
    public let scheme: String
    public let host: String
    public let port: Int

    public init(scheme: String, host: String, port: Int) {
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        self.port = port
    }
}

public struct PermissionRequest: Sendable, Hashable {
    public let capsuleID: UUID
    public let capability: Capability
    /// Origin of the top-level document. The prompt must name this origin.
    public let topLevelOrigin: SecurityOriginKey
    /// Origin of the frame that asked.
    public let requestingOrigin: SecurityOriginKey

    public init(capsuleID: UUID, capability: Capability, topLevelOrigin: SecurityOriginKey, requestingOrigin: SecurityOriginKey) {
        self.capsuleID = capsuleID
        self.capability = capability
        self.topLevelOrigin = topLevelOrigin
        self.requestingOrigin = requestingOrigin
    }
}

public enum PermissionDenialReason: Int, Sendable, Hashable {
    case unavailableCapability = 1
    case crossOriginFrame = 2
    case rateLimited = 3
    case insecureOrigin = 4
    case previouslyDenied = 5
}

public enum PermissionDecision: Sendable, Hashable {
    case grant
    case deny(PermissionDenialReason)
    /// Show a native prompt naming `topLevelOrigin`. Its buttons must stay disabled for
    /// `PermissionPolicy.promptActivationDelay` after display and after any focus change.
    case prompt
}

/// Default-deny permission decisions with session-only grants (PD-01).
///
/// All state is in memory and keyed by capsule and top-level origin. Nothing is persisted, so a
/// relaunch or a closed capsule forgets every grant.
public struct PermissionPolicy: Sendable {
    public static let promptActivationDelay: Duration = .milliseconds(500)

    /// At most this many prompts per capsule inside `promptWindow`; extra requests are denied.
    public var maxPromptsPerWindow: Int
    public var promptWindow: Duration

    private struct GrantKey: Hashable {
        let capsuleID: UUID
        let origin: SecurityOriginKey
        let capability: Capability
    }

    private var grants: [GrantKey: Bool] = [:]
    private var promptTimes: [UUID: [ContinuousClock.Instant]] = [:]

    public init(maxPromptsPerWindow: Int = 1, promptWindow: Duration = .seconds(1)) {
        self.maxPromptsPerWindow = maxPromptsPerWindow
        self.promptWindow = promptWindow
    }

    public mutating func decide(_ request: PermissionRequest, now: ContinuousClock.Instant) -> PermissionDecision {
        guard request.capability.isPromptable else { return .deny(.unavailableCapability) }
        // Only secure top-level origins can ask. (Onion handling arrives with Tor mode.)
        guard request.topLevelOrigin.scheme == "https" else { return .deny(.insecureOrigin) }
        // Cross-origin frames never get powerful features in v1: the prompt could only name the
        // top-level origin, which would mislead the user about who receives access.
        guard request.requestingOrigin == request.topLevelOrigin else { return .deny(.crossOriginFrame) }

        let key = GrantKey(capsuleID: request.capsuleID, origin: request.topLevelOrigin, capability: request.capability)
        if let decided = grants[key] {
            return decided ? .grant : .deny(.previouslyDenied)
        }

        var times = promptTimes[request.capsuleID, default: []].filter { $0.duration(to: now) < promptWindow }
        guard times.count < maxPromptsPerWindow else {
            promptTimes[request.capsuleID] = times
            return .deny(.rateLimited)
        }
        times.append(now)
        promptTimes[request.capsuleID] = times
        return .prompt
    }

    /// Records the user's answer to a prompt, for the rest of this capsule's life.
    public mutating func record(_ granted: Bool, for request: PermissionRequest) {
        let key = GrantKey(capsuleID: request.capsuleID, origin: request.topLevelOrigin, capability: request.capability)
        grants[key] = granted
    }

    /// Forgets every grant and denial for a capsule (capsule closed or New Session).
    public mutating func clear(capsuleID: UUID) {
        grants = grants.filter { $0.key.capsuleID != capsuleID }
        promptTimes[capsuleID] = nil
    }

    public mutating func clearAll() {
        grants.removeAll()
        promptTimes.removeAll()
    }
}
