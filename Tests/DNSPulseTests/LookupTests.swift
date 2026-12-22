import Foundation
import Testing
@testable import DNSPulse

/// Real tests, against DNS servers that run on this Mac.
@Suite("Running a test", .serialized, .timeLimit(.minutes(2)))
struct LookupTests {
    @Test("Every server gets every website in every round, and none always goes first")
    func order() throws {
        var settings = AppSettings()
        settings.rounds = 3
        let websites = (1...100).map { "site\($0).example" }
        let targets = try (1...5).map { try DNSProber.prepare(DNSServer(name: "\($0)", address: "192.0.2.\($0)")).get() }
        let turns = BenchmarkCore.makeTurns(domains: websites, targets: targets, config: BenchmarkConfig(settings: settings))

        #expect(turns.count == 300)
        for round in 1...3 {
            #expect(Set(turns.filter { $0.round == round }.flatMap(\.lookups).map(\.domain)) == Set(websites))
        }
        for turn in turns {
            #expect(Set(turn.lookups.map(\.target.serverID)) == Set(targets.map(\.serverID)))
            #expect(Set(turn.lookups.map(\.domain)).count == 1)
        }
        // On average each server goes first 60 times. Fewer than 20 by chance alone would happen once in billions of runs.
        let first = turns.map { $0.lookups[0].target.serverID }
        for target in targets {
            #expect(first.filter { $0 == target.serverID }.count >= 20)
        }
    }

    @Test("A server that's gone doesn't slow the test down or change the others' results")
    func goneServer() async throws {
        let servers = try [LocalDNSServer("Slow", delay: 0.03), LocalDNSServer("Gone", isSilent: true), LocalDNSServer("Quick")]
        let start = Date()
        let run = try await race(servers, websites: 40)
        // Every website makes room for the next after half a second, so this takes about 7 seconds, or a little longer on
        // a busy Mac. Waiting 2 seconds for each answer that never comes would take at least 20.
        #expect(Date().timeIntervalSince(start) < 19)
        #expect(run.results.map(\.successes) == [40, 0, 40])
        #expect(run.results.map(\.timeouts) == [0, 40, 0])
        #expect(run.ranked(by: .score).map(\.name) == ["Quick", "Slow", "Gone"])
        #expect(run.results[0].stats.minimum >= 30)
        #expect(run.destinationAddresses == ["192.0.2.1"])
    }

    @Test("A short network drop costs no server a lookup")
    func networkDrop() async throws {
        let servers = try [LocalDNSServer("One"), LocalDNSServer("Two")]
        async let test = race(servers, websites: 100, pauseMs: 20)
        try await Task.sleep(for: .seconds(0.5))
        servers.forEach { $0.setSilent(true) }
        try await Task.sleep(for: .seconds(1.5))
        servers.forEach { $0.setSilent(false) }
        let run = try await test
        #expect(run.results.map(\.successes) == [100, 100])
        #expect(run.failedLookups == 0)
    }

    private func race(_ servers: [LocalDNSServer], websites: Int, pauseMs: Int = 0) async throws -> BenchmarkRun {
        var settings = AppSettings()
        settings.rounds = 1
        settings.delayMs = pauseMs
        let config = BenchmarkConfig(settings: settings)
        var run = BenchmarkRun(rounds: 1, mode: .realWorld, recordType: .a, timeoutMs: settings.timeoutMs, domains: (1...websites).map { "site\($0).example" })
        var targets: [ProbeTarget] = []
        for server in servers {
            let entry = DNSServer(name: server.name, address: "127.0.0.1", port: server.port)
            targets.append(try DNSProber.prepare(entry).get())
            run.add(ServerResult(server: entry, address: entry.displayAddress, timeoutMs: run.timeoutMs))
        }
        let turns = BenchmarkCore.makeTurns(domains: run.domains, targets: targets, config: config)
        for await event in LookupRunner.run(turns, config: config, isPlainIntercepted: false) {
            guard case .finished(let samples) = event else { continue }
            for sample in samples {
                let index = try #require(targets.firstIndex { $0.serverID == sample.serverID })
                run.record(sample, at: index)
            }
        }
        return run
    }
}
