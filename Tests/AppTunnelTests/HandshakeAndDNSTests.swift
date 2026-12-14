import Foundation
import Testing
import WireGuardConfig
@testable import AppTunnel

@Suite("Private proxy handshake")
struct SOCKS5HandshakeTests {
    let credentials = SOCKS5Handshake.Credentials(username: "user", password: "secret")
    let greeting = Data([5, 2, 0, 2])
    func login(_ user: String = "user", _ password: String = "secret") -> Data {
        Data([1, UInt8(user.utf8.count)]) + Data(user.utf8) + Data([UInt8(password.utf8.count)]) + Data(password.utf8)
    }
    func request(_ host: String, port: UInt16 = 443, command: UInt8 = 1) -> Data {
        Data([5, command, 0, 3, UInt8(host.utf8.count)]) + Data(host.utf8) + Data([UInt8(port >> 8), UInt8(port & 0xFF)])
    }

    /// Feeds bytes and returns every step that needs action.
    func steps(_ chunks: [Data]) -> [SOCKS5Handshake.Step] {
        var handshake = SOCKS5Handshake(credentials: credentials)
        var result: [SOCKS5Handshake.Step] = []
        for chunk in chunks {
            var step = handshake.receive(chunk)
            while true {
                if step == .needMore { break }
                result.append(step)
                guard case .reply = step else { return result }
                step = handshake.next()
            }
        }
        return result
    }

    @Test func aCorrectLoginReachesTheDestination() {
        let all = greeting + login() + request("example.com") + Data("early".utf8)
        let expected: [SOCKS5Handshake.Step] = [.reply(Data([5, 2])), .reply(Data([1, 0])),
                                                .connect(.host("example.com"), port: 443, rest: Data("early".utf8))]
        #expect(steps([all]) == expected)
        // However the bytes are split.
        let bytewise = (greeting + login() + request("example.com")).map { Data([$0]) }
        #expect(steps(bytewise) == Array(expected.dropLast()) + [.connect(.host("example.com"), port: 443, rest: Data())])
    }

    @Test(arguments: [("user", "wrong!"), ("user", ""), ("user", "secre"), ("user", "secretsecret"), ("other", "secret"), ("", "")])
    func aWrongLoginIsRefused(user: String, password: String) {
        #expect(steps([greeting, login(user, password)]).last == .refuse(Data([1, 1])))
    }

    /// Another program on this Mac that finds the port must not get a free tunnel.
    @Test func loggingInIsNotOptional() {
        #expect(steps([Data([5, 1, 0])]) == [.refuse(Data([5, 0xFF]))])
        #expect(steps([Data("GET / HTTP/1.1\r\n".utf8)]) == [.refuse(Data())])
    }

    @Test(arguments: [UInt8(2), 3])
    func onlyConnectExists(command: UInt8) {
        #expect(steps([greeting, login(), request("example.com", command: command)]).last == .refuse(SOCKS5Handshake.Reply.commandNotSupported.message))
    }

    @Test func addressesAreRecognisedInEveryForm() {
        let v4 = IPAddress("192.168.1.1")!
        let raw = Data([5, 1, 0, 1, 192, 168, 1, 1, 0, 80])
        #expect(steps([greeting, login(), raw]).last == .connect(.address(v4), port: 80, rest: Data()))
        // Written as a name, it must not slip past the local-address check.
        #expect(steps([greeting, login(), request("192.168.1.1", port: 80)]).last == .connect(.address(v4), port: 80, rest: Data()))
        #expect(steps([greeting, login(), request("::1", port: 80)]).last == .connect(.address(IPAddress("::1")!), port: 80, rest: Data()))
    }

    @Test(arguments: ["", "bad host", "a..b", "x\u{0}.com", String(repeating: "a", count: 64) + ".com"])
    func impossibleNamesAreRefused(host: String) {
        guard case .refuse = steps([greeting, login(), request(host)]).last else { Issue.record("\(host) accepted"); return }
    }

    @Test func randomBytesNeverCrashOrConnect() {
        for _ in 0..<5000 {
            let junk = Data((0..<Int.random(in: 1...700)).map { _ in UInt8.random(in: .min ... .max) })
            for step in steps([junk]) { if case .connect = step { Issue.record("connected on junk") } }
            for step in steps([greeting, login(), junk]) { if case .reply = step { continue } }
        }
    }

    @Test func passwordsAreNewAndLong() {
        let a = SOCKS5Handshake.Credentials.random(), b = SOCKS5Handshake.Credentials.random()
        #expect(a != b && a.password.count == 32 && a.username != a.password)
    }
}

@Suite("DNS inside the tunnel")
struct DNSMessageTests {
    /// Header, question for example.com/A, then the given records.
    func response(id: UInt16 = 7, flags: UInt16 = 0x8180, answers: UInt16, _ records: [UInt8], host: String = "example.com") -> Data {
        var d = DNSMessage.query(id: id, host: host, type: .a)!
        d.removeLast(11)
        d[2] = UInt8(flags >> 8); d[3] = UInt8(flags & 0xFF); d[6] = UInt8(answers >> 8); d[7] = UInt8(answers & 0xFF); d[11] = 0
        return d + Data(records)
    }
    let a: [UInt8] = [0xC0, 12, 0, 1, 0, 1, 0, 0, 1, 0, 0, 4, 93, 184, 215, 14]
    let cname: [UInt8] = [0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 9, 0, 4, 1, 120, 0xC0, 12]

    @Test func addressesAreReadPastAliases() {
        #expect(DNSMessage.parse(response(answers: 2, cname + a), id: 7, host: "EXAMPLE.com.", type: .a)
                == .init(addresses: [IPAddress("93.184.215.14")!], ttl: 256))
    }

    @Test func answersToOtherQuestionsAreIgnored() {
        #expect(DNSMessage.parse(response(id: 8, answers: 1, a), id: 7, host: "example.com", type: .a) == nil)
        #expect(DNSMessage.parse(response(answers: 1, a), id: 7, host: "other.com", type: .a) == nil)
        #expect(DNSMessage.parse(response(answers: 1, a), id: 7, host: "example.com", type: .aaaa) == nil)
        #expect(DNSMessage.parse(response(flags: 0x0100, answers: 1, a), id: 7, host: "example.com", type: .a) == nil, "a query is not an answer")
    }

    @Test func noSuchNameIsAnAnswerAndServerFailureIsNot() {
        #expect(DNSMessage.parse(response(flags: 0x8183, answers: 0, []), id: 7, host: "example.com", type: .a) == .init(addresses: [], ttl: 0))
        #expect(DNSMessage.parse(response(flags: 0x8182, answers: 0, []), id: 7, host: "example.com", type: .a) == nil)
        #expect(DNSMessage.parse(response(flags: 0x8380, answers: 0, []), id: 7, host: "example.com", type: .a) == nil, "truncated and empty")
    }

    @Test func malformedAnswersAreRefusedNotCrashes() {
        let good = response(answers: 2, cname + a)
        for length in 0..<good.count { _ = DNSMessage.parse(good.prefix(length), id: 7, host: "example.com", type: .a) }
        // A name that points at itself.
        #expect(DNSMessage.parse(response(answers: 1, [0xC0, 29] + a.dropFirst(2)), id: 7, host: "example.com", type: .a) == nil)
        for _ in 0..<20_000 {
            var bad = good
            for _ in 0..<Int.random(in: 1...6) { bad[Int.random(in: 0..<bad.count)] = UInt8.random(in: .min ... .max) }
            _ = DNSMessage.parse(bad, id: 7, host: "example.com", type: .a)
        }
    }
}
