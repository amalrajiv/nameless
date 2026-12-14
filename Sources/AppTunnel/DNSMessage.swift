import Foundation
import WireGuardConfig

/// The small part of DNS the in-app tunnel needs: ask for A or AAAA records, read the addresses.
/// Answers are untrusted input: every read is bounds-checked and anything odd is refused.
enum DNSMessage {
    enum RecordType: UInt16, Sendable, CaseIterable { case a = 1, aaaa = 28 }

    struct Answer: Equatable, Sendable {
        /// Empty for "no such name" or "no record of this type".
        var addresses: [IPAddress]
        /// Smallest TTL among the addresses, in seconds.
        var ttl: UInt32
    }

    /// A host name as DNS labels, or `nil` if it is not a valid one. Accepts a trailing dot.
    static func labels(of host: String) -> [[UInt8]]? {
        var name = host
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.utf8.count <= 253 else { return nil }
        let labels = name.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false).map(Array.init)
        let valid = labels.allSatisfy { label in
            (1...63).contains(label.count) && label.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                     UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"): return true
                default: return false
                }
            }
        }
        return valid ? labels : nil
    }

    static func query(id: UInt16, host: String, type: RecordType) -> Data? {
        guard let labels = labels(of: host) else { return nil }
        var message = Data()
        // id, recursion desired, one question, no answers or authorities, one additional (EDNS).
        for value in [id, 0x0100, 1, 0, 0, 1] as [UInt16] { append(value, to: &message) }
        for label in labels { message.append(UInt8(label.count)); message.append(contentsOf: label) }
        message.append(0)
        append(type.rawValue, to: &message)
        append(1, to: &message) // class IN
        // EDNS0: accept answers up to 1232 bytes, so almost nothing is truncated.
        message.append(contentsOf: [0, 0, 41, 0x04, 0xD0, 0, 0, 0, 0, 0, 0])
        return message
    }

    /// Reads the answer to `query(id:host:type:)`. `nil` if it is not that answer, is malformed, or
    /// reports a server failure (so the caller asks again).
    static func parse(_ data: Data, id: UInt16, host: String, type: RecordType) -> Answer? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, u16(bytes, 0) == id else { return nil }
        let flags = u16(bytes, 2)!
        let code = flags & 0x000F
        // Must be a response, and succeed or say "no such name".
        guard flags & 0x8000 != 0, code == 0 || code == 3, u16(bytes, 4) == 1 else { return nil }
        guard let question = name(in: bytes, at: 12), let asked = labels(of: host),
              question.labels.map(lowercased) == asked.map(lowercased),
              u16(bytes, question.end) == type.rawValue, u16(bytes, question.end + 2) == 1 else { return nil }
        if code == 3 { return Answer(addresses: [], ttl: 0) }

        var offset = question.end + 4
        var answer = Answer(addresses: [], ttl: .max)
        for _ in 0..<u16(bytes, 6)! {
            guard let owner = name(in: bytes, at: offset), let recordType = u16(bytes, owner.end),
                  let recordClass = u16(bytes, owner.end + 2), let high = u16(bytes, owner.end + 4),
                  let low = u16(bytes, owner.end + 6), let length = u16(bytes, owner.end + 8) else { return nil }
            let start = owner.end + 10
            let end = start + Int(length)
            guard end <= bytes.count else { return nil }
            // CNAMEs are skipped: the in-tunnel resolver already followed them.
            if recordClass == 1, recordType == type.rawValue, length == (type == .a ? 4 : 16) {
                answer.addresses.append(IPAddress(family: type == .a ? .ipv4 : .ipv6, bytes: Array(bytes[start..<end])))
                answer.ttl = min(answer.ttl, UInt32(high) << 16 | UInt32(low))
            }
            offset = end
        }
        // Truncated with nothing usable: not an answer.
        if answer.addresses.isEmpty {
            if flags & 0x0200 != 0 { return nil }
            answer.ttl = 0
        }
        return answer
    }

    /// Reads a possibly compressed name. Pointers must point backwards, so this always ends.
    private static func name(in bytes: [UInt8], at start: Int) -> (labels: [[UInt8]], end: Int)? {
        var labels: [[UInt8]] = []
        var offset = start
        var end: Int?
        var limit = start
        while true {
            guard offset < bytes.count else { return nil }
            let length = Int(bytes[offset])
            if length == 0 { return (labels, end ?? offset + 1) }
            if length & 0xC0 == 0xC0 {
                guard offset + 1 < bytes.count else { return nil }
                let target = (length & 0x3F) << 8 | Int(bytes[offset + 1])
                guard target < limit else { return nil }
                end = end ?? offset + 2
                limit = target
                offset = target
                continue
            }
            guard length & 0xC0 == 0, offset + 1 + length <= bytes.count, labels.count < 128 else { return nil }
            labels.append(Array(bytes[offset + 1 ..< offset + 1 + length]))
            offset += 1 + length
        }
    }

    private static func lowercased(_ label: [UInt8]) -> [UInt8] {
        label.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 + 32 : $0 }
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 1 < bytes.count else { return nil }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private static func append(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value >> 8)); data.append(UInt8(value & 0xFF))
    }
}

/// Network has a protocol of the same name; in this module the word means Nameless's address type.
typealias IPAddress = WireGuardConfig.IPAddress
