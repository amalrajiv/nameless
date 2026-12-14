import os

/// Fixed event names. APP-08: release builds log only these codes and coarse numeric details.
/// Never add a case that carries a URL, host, title, filename, IP address or free-form string.
public enum SecurityEvent: String, Sendable, CaseIterable {
    case appLaunched = "app.launched"
    case guardianStateChanged = "guardian.state_changed"
    case gateOpened = "gate.opened"
    case gateClosed = "gate.closed"
    case gateInvalidated = "gate.invalidated"
    case evidenceCollectionTimedOut = "guardian.evidence_timeout"
    case capsuleCreated = "capsule.created"
    case capsuleActivated = "capsule.activated"
    case capsuleSuspended = "capsule.suspended"
    case capsuleDestroyed = "capsule.destroyed"
    case capsuleTransitionRejected = "capsule.transition_rejected"
    case navigationBlocked = "navigation.blocked"
    case navigationCancelledGateClosed = "navigation.cancelled_gate_closed"
    case urlRejected = "intake.url_rejected"
    case urlQueued = "intake.url_queued"
    case trustEvaluationFailed = "tls.trust_failed"
    case deprecatedTLSRefused = "tls.deprecated_refused"
    case permissionDenied = "permission.denied"
    case popupRefused = "popup.refused"
    case downloadRefused = "download.refused"
    case downloadConfirmed = "download.confirmed"
    /// 0 saved, 1 cancelled or failed, 2 refused.
    case downloadEnded = "download.ended"
    case webViewCreationRefused = "webview.creation_refused"
}

/// The only logging entry point allowed in Nameless code (enforced by scripts/lint-logging.sh).
///
/// It accepts an event code and an optional integer detail code, nothing else, so it is
/// impossible to log browsing data by accident. Both are logged as public because they are
/// fixed, non-identifying values.
public enum SecurityLog {
    private static let logger = Logger(subsystem: "app.nameless", category: "security")

    public static func record(_ event: SecurityEvent, code: Int? = nil) {
        if let code {
            logger.log("\(event.rawValue, privacy: .public) code=\(code, privacy: .public)")
        } else {
            logger.log("\(event.rawValue, privacy: .public)")
        }
    }
}
