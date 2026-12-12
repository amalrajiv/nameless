public import Foundation

/// Why a top-level navigation did not complete, for the native error page.
/// There is never a "proceed anyway" for any of these (TLS-03).
public enum NavigationFailure: Sendable, Hashable {
    /// Nameless policy refused the navigation.
    case blocked(NavigationBlockReason)
    /// Certificate or TLS failure. Hard fail.
    case insecureConnection
    /// The user asked for `http://`, HTTPS-only upgraded it, and HTTPS failed (TLS-01).
    case httpsUnavailable
    /// The host could not be found or reached.
    case unreachable(code: Int)
    /// The page's WebContent process crashed or was killed. Never reloaded automatically.
    case contentProcessTerminated
    /// Any other loading error.
    case other(code: Int)

    /// URL-loading error codes that mean a TLS or certificate problem.
    static let tlsErrorCodes: Set<Int> = [
        NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
        NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
        NSURLErrorClientCertificateRequired,
    ]

    static let unreachableCodes: Set<Int> = [
        NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
        NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
    ]

    /// WebKit's "frame load interrupted by policy change": the result of our own `.cancel`.
    static let webKitPolicyInterruption = 102

    /// Classifies a provisional or committed navigation error.
    /// Returns `nil` for errors that are not failures worth showing (user or policy cancellation,
    /// which `NavigationPolicy` reports separately).
    ///
    /// - Parameters:
    ///   - requestedHTTP: the user asked for `http://`, so an HTTPS failure means the upgrade failed.
    ///   - trustFailureSeen: Nameless cancelled a server-trust challenge during this navigation.
    ///     Cancelling a challenge can surface as a plain cancellation, so this flag wins.
    public static func classify(_ error: NSError, requestedHTTP: Bool, trustFailureSeen: Bool) -> NavigationFailure? {
        if trustFailureSeen { return .insecureConnection }
        if error.domain == NSURLErrorDomain {
            if error.code == NSURLErrorCancelled { return nil }
            if tlsErrorCodes.contains(error.code) { return .insecureConnection }
            if requestedHTTP { return .httpsUnavailable }
            if unreachableCodes.contains(error.code) { return .unreachable(code: error.code) }
            return .other(code: error.code)
        }
        if error.domain == "WebKitErrorDomain", error.code == webKitPolicyInterruption { return nil }
        if requestedHTTP { return .httpsUnavailable }
        return .other(code: error.code)
    }
}
