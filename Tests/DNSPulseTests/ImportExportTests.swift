import Foundation
import Testing
@testable import DNSPulse

@MainActor
@Suite("Import and export")
struct ImportExportTests {
    @Test("Servers can be written in all the usual ways")
    func servers() {
        let text = """
            Name,Address
            1.1.1.1
            Quad9, 9.9.9.9
            My DoT, tls://dns.example.com
            My DoH, https://dns.example.com/dns-query?token=abc=
            not a server
            """
        let found = Exporter.parseServers(Data(text.utf8))
        #expect(found.servers.map(\.name) == ["1.1.1.1", "Quad9", "My DoT", "My DoH"])
        #expect(found.servers.map(\.address) == ["1.1.1.1", "9.9.9.9", "dns.example.com", "https://dns.example.com/dns-query?token=abc="])
        #expect(found.servers.map(\.proto) == [.udp, .udp, .dot, .doh])
        #expect(found.skipped == ["not a server"])
    }

    @Test("An exported list of servers can be imported again")
    func roundTrip() {
        let servers = DefaultData.servers
        let found = Exporter.parseServers(Exporter.serversJSON(servers))
        #expect(found.servers.map(\.dedupeKey) == servers.map(\.dedupeKey))
        #expect(found.skipped.isEmpty)
    }

    @Test("Websites are found in any text, each once")
    func websites() {
        let found = Exporter.parseWebsites(Data("Website\nhttps://example.com/a\nexample.com; www.example.org\n???\n".utf8))
        #expect(found.domains == ["example.com", "www.example.org"])
        #expect(found.skipped == ["???"])
    }

    @Test("The exported results include the connection times once they're measured")
    func results() {
        var run = BenchmarkRun.made(Racer("Fast, but \"far\"", 10), Racer("Near", 20))
        let plain = Exporter.resultsCSV(run, metric: .score).split(separator: "\n")
        #expect(plain.count == 3)
        #expect(plain[0].hasSuffix(",Timeouts,Errors"))
        #expect(plain[1].hasPrefix("1,\"Fast, but \"\"far\"\"\","))

        run.destinationCheck = DestinationCheck(times: ["198.51.100.1": 60, "198.51.100.2": 10])
        let checked = Exporter.resultsCSV(run, metric: .lookupAndConnection).split(separator: "\n")
        #expect(checked[0].hasSuffix(",Lookup + connection (ms),Server distance (ms),Websites connected to,Nearest on,Farther on"))
        #expect(checked[1].hasPrefix("1,Near,"))
        #expect(checked[1].hasSuffix(",10.00,100,100,0"))
    }
}
