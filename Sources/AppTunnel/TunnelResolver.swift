import Foundation
import WireGuardConfig
import WireGuardEngine

/// Looks host names up *inside* the tunnel, at Mullvad's resolver. Nothing here uses this Mac's
/// resolver, so the local network and the internet provider never see a name.
///
/// Confined to the tunnel's queue; `service` runs on every pump of the stack.
final class TunnelResolver {
    typealias Completion = ([IPAddress]) -> Void

    private static let retryAfterMilliseconds: Int64 = 1500
    private static let maxAttempts = 4
    /// Answers are kept in memory only, and never longer than this.
    private static let maxCacheMilliseconds: Int64 = 300_000
    private static let maxCacheEntries = 1000

    private final class Lookup {
        let host: String
        var pending: [DNSMessage.RecordType: UInt16]
        var found: [DNSMessage.RecordType: DNSMessage.Answer] = [:]
        var sockets: [UInt32] = []
        var attempts = 0
        var nextAttempt: Int64 = 0
        var completions: [Completion]

        init(host: String, types: [DNSMessage.RecordType], completion: @escaping Completion) {
            self.host = host
            pending = Dictionary(uniqueKeysWithValues: types.map { ($0, UInt16.random(in: .min ... .max)) })
            completions = [completion]
        }
    }

    private let stack: NetStack
    private let servers: [IPAddress]
    private let types: [DNSMessage.RecordType]
    private var lookups: [String: Lookup] = [:]
    private var cache: [String: (addresses: [IPAddress], expires: Int64)] = [:]

    init(stack: NetStack, servers: [IPAddress], ipv6: Bool) {
        self.stack = stack
        self.servers = servers
        types = ipv6 ? [.a, .aaaa] : [.a]
    }

    /// Calls back with the addresses (IPv4 first), or none if the name cannot be resolved.
    func resolve(_ host: String, now: Int64, completion: @escaping Completion) {
        let key = host.lowercased()
        if let hit = cache[key], hit.expires > now { return completion(hit.addresses) }
        if let running = lookups[key] { running.completions.append(completion); return }
        guard !servers.isEmpty, DNSMessage.labels(of: key) != nil else { return completion([]) }
        let lookup = Lookup(host: key, types: types, completion: completion)
        lookups[key] = lookup
        attempt(lookup, now: now)
    }

    func service(now: Int64) {
        for lookup in Array(lookups.values) {
            for socket in lookup.sockets {
                while let (data, from, port) = stack.receiveDatagram(on: socket) {
                    guard port == 53, servers.contains(from) else { continue }
                    for (type, id) in lookup.pending {
                        guard let answer = DNSMessage.parse(data, id: id, host: lookup.host, type: type) else { continue }
                        lookup.found[type] = answer
                        lookup.pending[type] = nil
                        break
                    }
                }
            }
            // IPv4 addresses are enough to start; IPv6 is only needed when there are none.
            let usable = lookup.found[.a]?.addresses.isEmpty == false
            if usable || lookup.pending.isEmpty {
                finish(lookup, now: now)
            } else if now >= lookup.nextAttempt {
                if lookup.attempts >= Self.maxAttempts { finish(lookup, now: now) } else { attempt(lookup, now: now) }
            }
        }
    }

    private func attempt(_ lookup: Lookup, now: Int64) {
        let server = servers[lookup.attempts % servers.count]
        lookup.attempts += 1
        lookup.nextAttempt = now + Self.retryAfterMilliseconds
        // A fresh random-numbered socket per attempt; earlier ones stay open for a late answer.
        guard let socket = stack.openUDP() else { return }
        lookup.sockets.append(socket)
        for (type, id) in lookup.pending {
            if let query = DNSMessage.query(id: id, host: lookup.host, type: type) {
                stack.send(query, on: socket, to: server, port: 53)
            }
        }
    }

    private func finish(_ lookup: Lookup, now: Int64) {
        lookup.sockets.forEach(stack.closeUDP)
        lookups[lookup.host] = nil
        let answers = DNSMessage.RecordType.allCases.compactMap { lookup.found[$0] }.filter { !$0.addresses.isEmpty }
        let addresses = answers.flatMap(\.addresses)
        if !addresses.isEmpty {
            let ttl = Int64(answers.map(\.ttl).min() ?? 0) * 1000
            if cache.count >= Self.maxCacheEntries { cache = cache.filter { $0.value.expires > now } }
            if cache.count < Self.maxCacheEntries { cache[lookup.host] = (addresses, now + min(ttl, Self.maxCacheMilliseconds)) }
        }
        lookup.completions.forEach { $0(addresses) }
    }
}
