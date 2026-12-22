import Foundation
import Testing
@testable import DNSPulse

@Suite("Encrypted DNS")
struct EncryptedDNSTests {
    @Test("With an encrypted DNS profile, that's the DNS in use and not the router")
    func currentDNS() {
        let profile = CurrentDNS.Encrypted(name: "DNS Pulse – Cloudflare DoT", proto: .dot, address: "one.one.one.one", serverAddresses: [])
        let withProfile = CurrentDNS(encrypted: profile, servers: ["192.0.2.1"])
        #expect(DefaultData.servers.filter(withProfile.uses).map(\.name) == ["Cloudflare DoT"])

        let without = CurrentDNS(servers: ["1.1.1.1"])
        #expect(DefaultData.servers.filter(without.uses).map(\.name) == ["Current System DNS", "Cloudflare"])
    }

    @Test("A saved profile has the chosen DNS in it")
    func profile() throws {
        let data = try #require(DNSProfile.make(name: "Cloudflare DoT", proto: .dot, address: "one.one.one.one", port: 853))
        let profile = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let payload = try #require((profile["PayloadContent"] as? [[String: Any]])?.first)
        #expect(payload["PayloadType"] as? String == "com.apple.dnsSettings.managed")
        let settings = try #require(payload["DNSSettings"] as? [String: Any])
        #expect(settings["DNSProtocol"] as? String == "TLS")
        #expect(settings["ServerName"] as? String == "one.one.one.one")
        #expect((settings["ServerAddresses"] as? [String])?.first == "1.1.1.1")
    }

    @Test("There's no profile for what macOS can't use: plain DNS, or DNS-over-TLS on another port")
    func noProfile() {
        #expect(DNSProfile.make(name: "Plain", proto: .udp, address: "1.1.1.1", port: 53) == nil)
        #expect(DNSProfile.make(name: "Other port", proto: .dot, address: "dns.example.com", port: 8853) == nil)
    }
}
