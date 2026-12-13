import Foundation

/// A parsed `wg-quick` style configuration with one interface and one peer, as produced by
/// Mullvad's WireGuard configuration generator (NET-10 import path).
public struct WireGuardConfiguration: Sendable, Hashable, CustomStringConvertible {
    public struct Interface: Sendable, Hashable {
        public var privateKey: WireGuardKey
        public var addresses: [IPRange]
        public var dns: [IPAddress]
        public var mtu: Int?
    }

    public struct Peer: Sendable, Hashable {
        public var publicKey: WireGuardKey
        public var presharedKey: WireGuardKey?
        public var allowedIPs: [IPRange]
        public var endpoint: Endpoint
        public var persistentKeepalive: UInt16?
    }

    public struct Endpoint: Sendable, Hashable, CustomStringConvertible {
        public var address: IPAddress
        public var port: UInt16
        public var description: String {
            address.family == .ipv6 ? "[\(address.text)]:\(port)" : "\(address.text):\(port)"
        }
    }

    public var interface: Interface
    public var peer: Peer

    /// Safe to log or display: no key material.
    public var description: String {
        "WireGuardConfiguration(endpoint: \(peer.endpoint), peer key: \(peer.publicKey.publicFingerprint)…, "
            + "addresses: \(interface.addresses.count), allowedIPs: \(peer.allowedIPs.count))"
    }
}

public enum WireGuardConfigError: Error, Sendable, Hashable {
    case empty
    case tooLarge
    case malformedLine(line: Int)
    case keyOutsideSection(line: Int)
    case unknownSection(line: Int)
    /// Keys Nameless refuses outright: shell hooks and routing overrides.
    case forbiddenKey(String, line: Int)
    case unknownKey(String, line: Int)
    case duplicateKey(String, line: Int)
    case invalidValue(String, line: Int)
    case missingInterface
    case missingKey(String)
    case wrongPeerCount(Int)
    /// The text is a single WireGuard key, not a configuration file.
    case bareKey
    /// No `[Interface]` / `[Peer]` sections at all.
    case notAConfigurationFile

    /// Plain-language explanation for the import screen. Never contains configuration values.
    public var userMessage: String {
        switch self {
        case .empty:
            return "Nothing was pasted."
        case .tooLarge:
            return "That is far larger than a WireGuard configuration."
        case .bareKey:
            return "That looks like a single key. Paste the whole configuration file instead: open the .conf file from Mullvad in a text editor, select everything (it starts with [Interface]) and paste it."
        case .notAConfigurationFile:
            return "That is not a WireGuard configuration. Paste the whole .conf file from Mullvad, starting with [Interface] and including the [Peer] section."
        case .malformedLine(let line):
            return "Line \(line) is not a setting (expected Name = value)."
        case .keyOutsideSection(let line):
            return "Line \(line) comes before [Interface]. Paste the file from its first line."
        case .unknownSection(let line):
            return "Line \(line) has an unknown section. Only [Interface] and [Peer] are allowed."
        case .forbiddenKey(let key, let line):
            return "Line \(line): \(key) is refused. Nameless never runs scripts or changes routing from a configuration file."
        case .unknownKey(let key, let line):
            return "Line \(line): unknown setting \(key)."
        case .duplicateKey(let key, let line):
            return "Line \(line): \(key) appears twice."
        case .invalidValue(let key, let line):
            return key == "Endpoint"
                ? "Line \(line): the Endpoint must be an IP address and port. Nameless refuses host names because looking them up would happen outside the tunnel."
                : "Line \(line): the value of \(key) is not valid."
        case .missingInterface:
            return "The configuration needs exactly one [Interface] section."
        case .missingKey(let key):
            return "The configuration has no \(key)."
        case .wrongPeerCount(let count):
            return "The configuration needs exactly one [Peer] section; it has \(count)."
        }
    }
}

/// Parses `wg-quick` configuration text. Strict: anything unexpected is an error, not ignored.
public enum WireGuardConfigParser {
    public static let maxSize = 16 * 1024

    /// Keys that run commands or change host routing. They have no meaning inside a Network
    /// Extension and would be dangerous if they did, so their presence rejects the file.
    static let forbiddenKeys: Set<String> = ["preup", "postup", "predown", "postdown", "saveconfig", "table", "fwmark"]

    /// Invisible characters that editors and web pages add when copying text (byte-order mark,
    /// zero-width spaces, non-breaking space). Removed or normalised before parsing.
    static func clean(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\u{FEFF}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}": continue
            case "\u{00A0}", "\u{2007}", "\u{202F}": scalars.append(" ")
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    public static func parse(_ rawText: String) throws(WireGuardConfigError) -> WireGuardConfiguration {
        guard rawText.utf8.count <= maxSize else { throw .tooLarge }
        let text = clean(rawText)
        let trimmedAll = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAll.isEmpty else { throw .empty }
        let hasSection = text.split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") }
        if !hasSection {
            if WireGuardKey(base64: trimmedAll) != nil { throw .bareKey }
            throw .notAConfigurationFile
        }

        enum Section { case interface, peer }
        var section: Section?
        var interfaceSeen = 0
        var interfaceValues: [String: (String, Int)] = [:]
        var interfaceLists: [String: [(String, Int)]] = [:]
        var peers: [([String: (String, Int)], [String: [(String, Int)]])] = []

        let listKeys: Set<String> = ["address", "dns", "allowedips"]
        let interfaceKeys: Set<String> = ["privatekey", "address", "dns", "mtu", "listenport"]
        let peerKeys: Set<String> = ["publickey", "presharedkey", "allowedips", "endpoint", "persistentkeepalive"]

        for (index, rawLine) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let lineNumber = index + 1
            var line = Substring(rawLine)
            if let hash = line.firstIndex(where: { $0 == "#" || $0 == ";" }) { line = line[..<hash] }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("[") {
                switch trimmed.lowercased() {
                case "[interface]":
                    section = .interface
                    interfaceSeen += 1
                case "[peer]":
                    section = .peer
                    peers.append(([:], [:]))
                default:
                    throw .unknownSection(line: lineNumber)
                }
                continue
            }

            guard let equals = trimmed.firstIndex(of: "=") else { throw .malformedLine(line: lineNumber) }
            let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !value.isEmpty else { throw .malformedLine(line: lineNumber) }
            if forbiddenKeys.contains(key) { throw .forbiddenKey(key, line: lineNumber) }

            switch section {
            case nil:
                throw .keyOutsideSection(line: lineNumber)
            case .interface:
                guard interfaceKeys.contains(key) else { throw .unknownKey(key, line: lineNumber) }
                if listKeys.contains(key) {
                    interfaceLists[key, default: []].append((value, lineNumber))
                } else {
                    guard interfaceValues[key] == nil else { throw .duplicateKey(key, line: lineNumber) }
                    interfaceValues[key] = (value, lineNumber)
                }
            case .peer:
                guard peerKeys.contains(key) else { throw .unknownKey(key, line: lineNumber) }
                if listKeys.contains(key) {
                    peers[peers.count - 1].1[key, default: []].append((value, lineNumber))
                } else {
                    guard peers[peers.count - 1].0[key] == nil else { throw .duplicateKey(key, line: lineNumber) }
                    peers[peers.count - 1].0[key] = (value, lineNumber)
                }
            }
        }

        guard interfaceSeen == 1 else { throw .missingInterface }
        guard peers.count == 1, let (peerValues, peerLists) = peers.first else { throw .wrongPeerCount(peers.count) }

        // Interface
        guard let (privateText, privateLine) = interfaceValues["privatekey"] else { throw .missingKey("PrivateKey") }
        guard let privateKey = WireGuardKey(base64: privateText) else { throw .invalidValue("PrivateKey", line: privateLine) }
        let addresses = try ranges(interfaceLists["address"], name: "Address")
        guard !addresses.isEmpty else { throw .missingKey("Address") }
        var dns: [IPAddress] = []
        for (value, line) in interfaceLists["dns"] ?? [] {
            for item in value.split(separator: ",") {
                guard let ip = IPAddress(String(item)) else { throw .invalidValue("DNS", line: line) }
                dns.append(ip)
            }
        }
        var mtu: Int?
        if let (mtuText, mtuLine) = interfaceValues["mtu"] {
            guard let value = Int(mtuText), (576...65535).contains(value) else { throw .invalidValue("MTU", line: mtuLine) }
            mtu = value
        }

        // Peer
        guard let (publicText, publicLine) = peerValues["publickey"] else { throw .missingKey("PublicKey") }
        guard let publicKey = WireGuardKey(base64: publicText) else { throw .invalidValue("PublicKey", line: publicLine) }
        var presharedKey: WireGuardKey?
        if let (pskText, pskLine) = peerValues["presharedkey"] {
            guard let psk = WireGuardKey(base64: pskText) else { throw .invalidValue("PresharedKey", line: pskLine) }
            presharedKey = psk
        }
        let allowedIPs = try ranges(peerLists["allowedips"], name: "AllowedIPs")
        guard !allowedIPs.isEmpty else { throw .missingKey("AllowedIPs") }
        guard let (endpointText, endpointLine) = peerValues["endpoint"] else { throw .missingKey("Endpoint") }
        guard let endpoint = parseEndpoint(endpointText) else { throw .invalidValue("Endpoint", line: endpointLine) }
        var keepalive: UInt16?
        if let (keepaliveText, keepaliveLine) = peerValues["persistentkeepalive"] {
            if keepaliveText.lowercased() == "off" {
                keepalive = nil
            } else {
                guard let value = UInt16(keepaliveText) else { throw .invalidValue("PersistentKeepalive", line: keepaliveLine) }
                keepalive = value == 0 ? nil : value
            }
        }

        return WireGuardConfiguration(
            interface: .init(privateKey: privateKey, addresses: addresses, dns: dns, mtu: mtu),
            peer: .init(publicKey: publicKey, presharedKey: presharedKey, allowedIPs: allowedIPs,
                        endpoint: endpoint, persistentKeepalive: keepalive)
        )
    }

    static func ranges(_ entries: [(String, Int)]?, name: String) throws(WireGuardConfigError) -> [IPRange] {
        var result: [IPRange] = []
        for (value, line) in entries ?? [] {
            for item in value.split(separator: ",") {
                guard let range = IPRange(String(item)) else { throw .invalidValue(name, line: line) }
                result.append(range)
            }
        }
        return result
    }

    /// `1.2.3.4:51820` or `[2001:db8::1]:51820`. Hostnames are rejected (see policy).
    static func parseEndpoint(_ text: String) -> WireGuardConfiguration.Endpoint? {
        let hostPart: Substring
        let portPart: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]"), text[text.index(after: close)...].hasPrefix(":") else { return nil }
            hostPart = text[text.index(after: text.startIndex)..<close]
            portPart = text[text.index(close, offsetBy: 2)...]
        } else {
            guard let colon = text.lastIndex(of: ":"), text.filter({ $0 == ":" }).count == 1 else { return nil }
            hostPart = text[..<colon]
            portPart = text[text.index(after: colon)...]
        }
        guard let address = IPAddress(String(hostPart)),
              portPart.allSatisfy(\.isNumber), let port = UInt16(portPart), port > 0 else { return nil }
        return .init(address: address, port: port)
    }
}
