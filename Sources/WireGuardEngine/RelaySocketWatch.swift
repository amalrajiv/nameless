/// Decides when the UDP socket to the relay must be replaced (NET-05). Pure, so the rule is testable
/// without a network. Shared by the tunnel extension and the in-app tunnel.
///
/// `NWConnection` does not report a dead UDP socket as `.failed`. When Wi-Fi went away, macOS closed
/// the socket underneath it and every send failed with "Broken pipe", but the connection stayed
/// `.ready` after Wi-Fi came back: the tunnel said "Connected" and carried nothing for 13 minutes
/// (docs/experiments/NET-05.md). So any sign of trouble asks for a new socket, and a missing or old
/// handshake asks for one even when there was no sign.
public struct RelaySocketWatch {
    /// At most one new socket per second, however many sends fail.
    public static let minimumInterval: Duration = .seconds(1)
    /// With no handshake at all, how long one socket may keep trying.
    public static let unansweredLimit: Duration = .seconds(15)
    /// WireGuard renews a session in use after 120 s, so an older handshake means the relay is not
    /// answering. Below the 180 s at which the app's gate closes (NET-02 (c)).
    public static let staleHandshake: Duration = .seconds(150)

    private var openedAt: ContinuousClock.Instant?
    private var unusable = false

    public init() {}

    /// A new socket was opened; earlier trouble belongs to the old one.
    public mutating func opened(at now: ContinuousClock.Instant) {
        openedAt = now
        unusable = false
    }

    /// The path went away, a send failed, the connection failed, or a better path appeared.
    public mutating func socketIsUnusable() { unusable = true }

    public func shouldReopen(now: ContinuousClock.Instant, handshakeAge: Duration?) -> Bool {
        guard let openedAt else { return false }
        let age = now - openedAt
        if unusable { return age >= Self.minimumInterval }
        guard age >= Self.unansweredLimit else { return false }
        return handshakeAge.map { $0 > Self.staleHandshake } ?? true
    }
}
