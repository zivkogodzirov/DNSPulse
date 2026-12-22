import Testing
@testable import DNSPulse

@Suite("DNS packets")
struct PacketTests {
    @Test("A question is written byte for byte as the DNS standard says")
    func question() throws {
        let packet = try #require(DNSPacket.makeQuery(id: 0x1234, name: "example.com", type: .aaaa))
        #expect(packet == [
            0x12, 0x34, 0x01, 0x00, // ID, recursion desired
            0, 1, 0, 0, 0, 0, 0, 1, // one question, one extra record
            7, 0x65, 0x78, 0x61, 0x6D, 0x70, 0x6C, 0x65, // "example"
            3, 0x63, 0x6F, 0x6D, 0, // "com"
            0, 28, 0, 1, // type AAAA, class internet
            0, 0, 41, 0x04, 0xD0, 0, 0, 0, 0, 0, 0, // EDNS(0): answers of up to 1,232 bytes
        ])
    }

    @Test("Names that don't fit in a question are refused", arguments: [
        "",
        "two..dots.com",
        String(repeating: "a", count: 64) + ".com",
        Array(repeating: "abcdefg", count: 32).joined(separator: "."),
    ])
    func impossibleName(name: String) {
        #expect(DNSPacket.makeQuery(id: 1, name: name, type: .a) == nil)
    }

    @Test("Addresses are found behind an alias, with shortened names")
    func answer() throws {
        let response = try #require(DNSPacket.parseResponse(Self.aliasAnswer))
        #expect(response.header.id == 0x1234)
        #expect(response.header.isResponse)
        #expect(response.answers.map(\.name) == ["www.example.com", "example.net", "example.net"])
        #expect(response.answers.map(\.displayValue) == ["example.net", "192.0.2.1", "2001:db8::1"])
    }

    @Test("A damaged answer never crashes the app")
    func damagedAnswers() {
        for length in 0..<Self.aliasAnswer.count {
            let response = DNSPacket.parseResponse(Array(Self.aliasAnswer.prefix(length)))
            #expect((response?.answers.count ?? 0) < 3)
        }
        var random = FixedRandom()
        for _ in 1...20_000 {
            var damaged = Self.aliasAnswer
            for _ in 1...Int.random(in: 1...6, using: &random) {
                damaged[Int.random(in: damaged.indices, using: &random)] = UInt8.random(in: 0...255, using: &random)
            }
            #expect((DNSPacket.parseResponse(damaged)?.answers.count ?? 0) <= damaged.count)
        }
    }

    /// www.example.com is an alias of example.net, which has an IPv4 and an IPv6 address.
    private static let aliasAnswer: [UInt8] = {
        func name(_ text: String) -> [UInt8] {
            text.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) } + [0]
        }
        func record(at name: UInt8, type: UInt8, _ data: [UInt8]) -> [UInt8] {
            [0xC0, name, 0, type, 0, 1, 0, 0, 0, 60, 0, UInt8(data.count)] + data
        }
        var bytes: [UInt8] = [0x12, 0x34, 0x81, 0x80, 0, 1, 0, 3, 0, 0, 0, 0]
        let question = UInt8(bytes.count)
        bytes += name("www.example.com") + [0, 1, 0, 1]
        let alias = UInt8(bytes.count + 12)
        bytes += record(at: question, type: 5, name("example.net"))
        bytes += record(at: alias, type: 1, [192, 0, 2, 1])
        bytes += record(at: alias, type: 28, [0x20, 0x01, 0x0D, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
        return bytes
    }()
}
