import Foundation
import Network
import NetworkExtension
import Security
import os

/// THROWAWAY SPIKE S3 (docs/design/NAMELESS_ONLY_TUNNEL.md). Answers one question: does macOS
/// attribute WebKit's network flows to the app that hosts the web view, so a content filter can
/// confine that app to loopback (its own proxy)?
///
/// Policy: a flow attributed to the lab app (by source app or source process) is dropped unless it
/// goes to a loopback address. Every other flow on the Mac is allowed. Interesting flows (the lab
/// app, or any WebKit process) are logged publicly so the run can be read with `log show`.
final class FilterDataProvider: NEFilterDataProvider {
    static let log = Logger(subsystem: "app.nameless.TunnelLab.Filter", category: "s3")
    static let confinedApp = "app.nameless.TunnelLab"

    override func startFilter(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        // No rules and a default of "filter": every socket flow comes to handleNewFlow.
        let settings = NEFilterSettings(rules: [], defaultAction: .filterData)
        apply(settings) { error in
            Self.log.notice("S3 filter started; settings error: \(String(describing: error), privacy: .public)")
            completionHandler(error)
        }
    }

    override func stopFilter(with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void) {
        Self.log.notice("S3 filter stopped: \(reason.rawValue, privacy: .public)")
        completionHandler()
    }

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        guard let socket = flow as? NEFilterSocketFlow else { return .allow() }
        let app = Self.signingIdentifier(flow.sourceAppAuditToken)
        let process = Self.signingIdentifier(flow.sourceProcessAuditToken)
        let remote = socket.remoteFlowEndpoint
        let confined = app == Self.confinedApp || process == Self.confinedApp
        let loopback = remote.map(Self.isLoopback) ?? false
        let drop = confined && !loopback
        let webKit = [app, process].contains { $0?.contains("WebKit") == true }
        if confined || webKit {
            Self.log.notice("""
            S3 flow app=\(app ?? "nil", privacy: .public) process=\(process ?? "nil", privacy: .public) \
            remote=\(remote.map { "\($0)" } ?? "nil", privacy: .public) \
            proto=\(socket.socketProtocol, privacy: .public) verdict=\(drop ? "DROP" : "allow", privacy: .public)
            """)
        }
        return drop ? .drop() : .allow()
    }

    static func isLoopback(_ endpoint: Network.NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }

    /// Code-signing identifier of the process behind an audit token, or nil.
    static func signingIdentifier(_ token: Data?) -> String? {
        guard let token else { return nil }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: token] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoIdentifier as String] as? String
    }
}
