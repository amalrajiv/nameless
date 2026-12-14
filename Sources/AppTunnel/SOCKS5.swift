import Foundation
import WireGuardConfig

/// SOCKS5 with a required user name and password (RFC 1928, RFC 1929), as a pure state machine:
/// bytes in, steps out. Only CONNECT exists: no BIND, and no UDP, so nothing can ask for a UDP relay.
struct SOCKS5Handshake {
    struct Credentials: Sendable, Equatable {
        let username: String
        let password: String

        /// 128 random bits each, new for every launch.
        static func random() -> Credentials {
            func token() -> String { (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined() }
            return Credentials(username: token(), password: token())
        }
    }

    enum Destination: Sendable, Hashable {
        case host(String)
        case address(IPAddress)
    }

    enum Step: Equatable {
        case needMore
        case reply(Data)
        /// Handshake done; `rest` is data the client already sent for the destination.
        case connect(Destination, port: UInt16, rest: Data)
        /// Send this (may be empty) and close.
        case refuse(Data)
    }

    enum Reply: UInt8 {
        case succeeded = 0, failed = 1, notAllowed = 2, hostUnreachable = 4, refused = 5
        case commandNotSupported = 7, addressNotSupported = 8

        var message: Data { Data([5, rawValue, 0, 1, 0, 0, 0, 0, 0, 0]) }
    }

    private enum Stage { case greeting, authentication, request, done }

    private let credentials: Credentials
    private var stage = Stage.greeting
    private var buffer: [UInt8] = []

    init(credentials: Credentials) { self.credentials = credentials }

    mutating func receive(_ data: Data) -> Step {
        buffer.append(contentsOf: data)
        // The longest legal message is 513 bytes; data for the destination can follow a request.
        if stage != .request, buffer.count > 1024 { return .refuse(Data()) }
        return next()
    }

    /// Call again after sending a `.reply`: the client may have sent the next message already.
    mutating func next() -> Step {
        switch stage {
        case .greeting:
            guard buffer.count >= 2 else { return .needMore }
            guard buffer[0] == 5 else { return .refuse(Data()) }
            let end = 2 + Int(buffer[1])
            guard buffer.count >= end else { return .needMore }
            let offered = buffer[2..<end].contains(2)
            buffer.removeFirst(end)
            guard offered else { return .refuse(Data([5, 0xFF])) }
            stage = .authentication
            return .reply(Data([5, 2]))

        case .authentication:
            guard buffer.count >= 2 else { return .needMore }
            guard buffer[0] == 1 else { return .refuse(Data()) }
            let userEnd = 2 + Int(buffer[1])
            guard buffer.count > userEnd else { return .needMore }
            let end = userEnd + 1 + Int(buffer[userEnd])
            guard buffer.count >= end else { return .needMore }
            // Both are always compared in full, so timing says nothing about either.
            let userOK = Self.equal(buffer[2..<userEnd], credentials.username)
            let passwordOK = Self.equal(buffer[(userEnd + 1)..<end], credentials.password)
            buffer.removeFirst(end)
            guard userOK && passwordOK else { return .refuse(Data([1, 1])) }
            stage = .request
            return .reply(Data([1, 0]))

        case .request:
            guard buffer.count >= 5 else { return .needMore }
            guard buffer[0] == 5 else { return .refuse(Data()) }
            guard buffer[1] == 1 else { return .refuse(Reply.commandNotSupported.message) }
            let start: Int, length: Int
            switch buffer[3] {
            case 1: (start, length) = (4, 4)
            case 3: (start, length) = (5, Int(buffer[4]))
            case 4: (start, length) = (4, 16)
            default: return .refuse(Reply.addressNotSupported.message)
            }
            let end = start + length
            guard buffer.count >= end + 2 else { return .needMore }
            let raw = Array(buffer[start..<end])
            let port = UInt16(buffer[end]) << 8 | UInt16(buffer[end + 1])
            let rest = Data(buffer[(end + 2)...])
            let isName = buffer[3] == 3
            stage = .done
            buffer = []
            guard port != 0 else { return .refuse(Reply.failed.message) }
            guard isName else {
                return .connect(.address(IPAddress(family: length == 4 ? .ipv4 : .ipv6, bytes: raw)), port: port, rest: rest)
            }
            let name = String(decoding: raw, as: UTF8.self)
            // An address written as a name must meet the same rules as an address.
            if let address = IPAddress(name) { return .connect(.address(address), port: port, rest: rest) }
            guard DNSMessage.labels(of: name) != nil else { return .refuse(Reply.hostUnreachable.message) }
            return .connect(.host(name), port: port, rest: rest)

        case .done:
            return .needMore
        }
    }

    private static func equal(_ given: ArraySlice<UInt8>, _ expected: String) -> Bool {
        let expected = Array(expected.utf8)
        var difference = given.count ^ expected.count
        for (index, byte) in given.enumerated() { difference |= Int(byte ^ expected[index % expected.count]) }
        return difference == 0
    }
}
