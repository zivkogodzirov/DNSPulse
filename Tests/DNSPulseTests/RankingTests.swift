import Testing
@testable import DNSPulse

@Suite("Who wins")
struct RankingTests {
    @Test("The fastest server wins")
    func fastest() {
        let run = BenchmarkRun.made(Racer("Slow", 30), Racer("Fast", 10), Racer("Middle", 20))
        #expect(run.ranked(by: .score).map(\.name) == ["Fast", "Middle", "Slow"])
        #expect(run.tiedWithWinner(by: .score).isEmpty)
    }

    @Test("Two equally fast servers are tied")
    func tie() {
        let run = BenchmarkRun.made(Racer("One", 10), Racer("Slow", 30), Racer("Two", 10))
        #expect(run.tiedWithWinner(by: .score).count == 1)
        #expect(run.ranked(by: .score).last?.name == "Slow")
    }

    @Test("Two lost lookups of 500 are bad luck and don't cost first place")
    func badLuck() {
        let run = BenchmarkRun.made(Racer("Fast", 10, lost: 2), Racer("Two", 13), Racer("Three", 15), Racer("Four", 17), Racer("Five", 19))
        #expect(run.winner(by: .score)?.name == "Fast")
    }

    @Test("A fast server that often doesn't answer can't win")
    func unreliable() {
        let run = BenchmarkRun.made(Racer("Unreliable", 10, lost: 25), Racer("Steady", 20), Racer("Steady too", 25), Racer("Gone", 5, lost: 500))
        #expect(run.ranked(by: .score).map(\.name) == ["Steady", "Steady too", "Unreliable", "Gone"])
    }

    @Test("After a retest, a problem that has passed no longer counts")
    func passingProblem() throws {
        var run = BenchmarkRun.made(Racer("Fast", 10, lost: 25), Racer("Slower", 20), Racer("Slowest", 25))
        #expect(run.winner(by: .score)?.name == "Slower")
        try retest(&run) { _ in true }
        #expect(run.winner(by: .score)?.name == "Fast")
        #expect(run.failedLookups == 0)
    }

    @Test("A retest doesn't help a server that goes on losing lookups")
    func lastingProblem() throws {
        var run = BenchmarkRun.made(Racer("Unreliable", 10, lost: 25), Racer("Steady", 20), Racer("Steady too", 25))
        try retest(&run) { number in number % 20 != 0 }
        #expect(run.winner(by: .score)?.name == "Steady")
        #expect(run.failedLookups == 25)
    }

    @Test("A DNS that sends you to nearer servers can beat one that answers sooner")
    func nearerServers() throws {
        var run = BenchmarkRun.made(Racer("Quick but far", 10), Racer("Slower but near", 20))
        run.destinationCheck = DestinationCheck(times: ["198.51.100.1": 60, "198.51.100.2": 10])
        #expect(run.winner(by: .score)?.name == "Quick but far")
        let winner = try #require(run.winner(by: .lookupAndConnection))
        #expect(winner.name == "Slower but near")
        // One lookup, then three trips to the website's server.
        #expect(abs(winner.value(for: .lookupAndConnection) - (winner.score + 3 * 10)) < 0.001)
        #expect(run.destinations.summaries.values.map(\.farther).sorted() == [0, 100])
    }

    @Test("When no connection could be measured, the lookups decide")
    func noConnections() throws {
        // "A slow one" comes first in the alphabet, which decides between servers with the same result.
        var run = BenchmarkRun.made(Racer("A slow one", 45), Racer("Fast", 13))
        run.destinationCheck = DestinationCheck(unreachable: ["198.51.100.1", "198.51.100.2"])
        let winner = try #require(run.winner(by: .lookupAndConnection))
        #expect(winner.name == "Fast")
        #expect(winner.value(for: .lookupAndConnection) == winner.score)
        #expect(run.tiedWithWinner(by: .lookupAndConnection).isEmpty)
    }

    @Test("Only a server that answered everything shows 100%")
    func percent() {
        #expect(Format.percent(1) == "100%")
        #expect(Format.percent(0.9999) == "99.9%")
        #expect(Format.percent(0.5) == "50.0%")
    }

    /// Asks again for every failed lookup, as often as the app does. `isAnswered` says for each try whether it works.
    private func retest(_ run: inout BenchmarkRun, isAnswered: (Int) -> Bool) throws {
        let servers = run.results.map { DNSServer(id: $0.id, name: $0.name, address: $0.address) }
        let targets = try servers.map { try DNSProber.prepare($0).get() }
        let lookups = RetestPlan(run: run, servers: servers).turns(on: targets).flatMap(\.lookups)
        #expect(lookups.count >= run.failedLookups)
        run.apply(retest: lookups.enumerated().map { number, lookup in
            BenchmarkSample(serverID: lookup.target.serverID, round: 1, domain: lookup.domain,
                            result: isAnswered(number) ? .answered(rcode: 0, latencyMs: 10) : .failure(.timeout))
        })
    }
}
