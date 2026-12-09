public import Foundation
import Security
import Diagnostics

/// Hard-fail TLS decisions (TLS-03). There is no "proceed anyway" path anywhere in Nameless.
public enum TrustDecision {
    /// Decides an authentication challenge for a page load or a download.
    ///
    /// - Server trust: evaluated with `SecTrustEvaluateWithError`. Failure cancels. Success falls
    ///   through to WebKit's default handling, so WebKit still applies its own checks; Nameless never
    ///   returns `.useCredential` for server trust.
    /// - Client certificates: rejected, so no identity certificate is ever offered to a site.
    /// - HTTP authentication: default handling (no stored credentials exist in Nameless).
    public static func disposition(for challenge: URLAuthenticationChallenge) -> URLSession.AuthChallengeDisposition {
        let method = challenge.protectionSpace.authenticationMethod
        switch method {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust else {
                SecurityLog.record(.trustEvaluationFailed, code: 1)
                return .cancelAuthenticationChallenge
            }
            return serverTrustDisposition(evaluationPassed: evaluate(trust))
        case NSURLAuthenticationMethodClientCertificate:
            return .rejectProtectionSpace
        default:
            return .performDefaultHandling
        }
    }

    /// The decision rule, separated so it can be tested without a live TLS handshake.
    public static func serverTrustDisposition(evaluationPassed: Bool) -> URLSession.AuthChallengeDisposition {
        if evaluationPassed { return .performDefaultHandling }
        SecurityLog.record(.trustEvaluationFailed, code: 2)
        return .cancelAuthenticationChallenge
    }

    static func evaluate(_ trust: SecTrust) -> Bool {
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    /// TLS 1.0 and 1.1 are always refused.
    public static let allowsDeprecatedTLS = false
}
