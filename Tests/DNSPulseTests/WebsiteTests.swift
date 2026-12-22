import Testing
@testable import DNSPulse

@Suite("Websites")
struct WebsiteTests {
    @Test("A website is recognised however it's typed", arguments: [
        ("https://www.Example.com/path?q=1", "www.example.com"),
        ("someone@example.com:8080", "example.com"),
        ("*.example.com.", "example.com"),
        ("müller.de", "xn--mller-kva.de"),
        ("пример.мкд", "xn--e1afmkfd.xn--d1alf"),
    ])
    func typed(text: String, website: String) {
        #expect(DomainParser.normalize(text) == website)
    }

    @Test("Text that isn't a website is refused", arguments: ["", "localhost", "192.0.2.1", "-example.com", "two words.com"])
    func notAWebsite(text: String) {
        #expect(DomainParser.normalize(text) == nil)
    }

    @Test("The built-in lists have 100 websites and 48 servers, none of them twice")
    func builtInLists() {
        let websites = DefaultData.websites.map(\.domain)
        #expect(websites.count == 100)
        #expect(Set(websites).count == 100)
        #expect(websites.allSatisfy { DomainParser.normalize($0) == $0 })

        let servers = DefaultData.servers.filter { !$0.isSystem }
        #expect(servers.count == 48)
        #expect(Set(servers.map(\.dedupeKey)).count == 48)
        #expect(servers.allSatisfy { $0.hasUsableAddress })
    }
}
